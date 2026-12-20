import AVFoundation
import AirtimeKit
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import VideoToolbox

/// A hardware-decoded video frame backed by an `IOSurface` for zero-copy `CALayer` display.
public final class PreviewFrame: @unchecked Sendable {
	public let frame: Int
	public let buffer: CVPixelBuffer
	/// The video track's `preferredTransform` (QuickTime y-down coordinates).
	public let transform: CGAffineTransform
	public let displaySize: CGSize

	public init(frame: Int, buffer: CVPixelBuffer, transform: CGAffineTransform, displaySize: CGSize) {
		self.frame = frame
		self.buffer = buffer
		self.transform = transform
		self.displaySize = displaySize
	}

	/// Zero-copy `IOSurface` suitable for assigning directly to `CALayer.contents`.
	public var ioSurface: IOSurfaceRef? {
		CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
	}

	/// Display-oriented `CGImage`, rendered on demand (used by `frame-check` oracle, not UI hot paths).
	public func cgImage() -> CGImage? {
		let isUpright = abs(transform.a - 1) < 1e-4 && abs(transform.b) < 1e-4 && abs(transform.c) < 1e-4 && abs(transform.d - 1) < 1e-4
		if isUpright {
			var image: CGImage?
			if VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr, let image {
				return image
			}
		}
		var ci = CIImage(cvPixelBuffer: buffer)
		if !isUpright {
			let oriented = ci.transformed(by: CGAffineTransform(a: transform.a, b: -transform.b, c: -transform.c, d: transform.d, tx: 0, ty: 0))
			ci = oriented.transformed(by: CGAffineTransform(translationX: -oriented.extent.minX, y: -oriented.extent.minY))
		}
		return Self.ciContext.createCGImage(ci, from: ci.extent)
	}

	private static let ciContext = CIContext(options: [.cacheIntermediates: false])
}

/// On-demand hardware VideoToolbox frame decoder for instant scrubbing and stepping,
/// without a background scrub cache or whole-video transcode.
///
/// - Zero pre-build, zero JPEG encoding, zero whole-video memory; full native resolution
///   from millisecond 0 on clips of any length.
/// - Forward stepping and scrubs stream sequentially through the open `VTDecompressionSession`
///   without resetting or re-decoding from keyframes.
/// - Backward stepping and scrubs keep a bounded active-playhead `CVPixelBuffer` ring
///   (cleared immediately on playback or close), skip strictly non-reference H.264/HEVC B-frames
///   when chasing across a GOP, handle open-GOP HEVC CRA/RASL leading pictures cleanly, and
///   look ahead one GOP when scrubbing backward.
public final class FrameDecoder: @unchecked Sendable {
	private static let readWindowBytes = 4 * 1024 * 1024

	public let frameCount: Int
	public let transform: CGAffineTransform
	public let displaySize: CGSize

	private let index: VideoTrackIndex
	private let formatDescription: CMVideoFormatDescription
	private let fileDescriptor: Int32
	private let fileSize: UInt64
	private let capacity: Int
	private let decodeQueue = DispatchQueue(label: "com.airtime.frame-decoder", qos: .userInteractive)

	// Guarded by `lock` (read synchronously on MainActor for <0.05 ms ring hits, written on `decodeQueue`).
	private let lock = NSLock()
	private var ring: [Int: PreviewFrame] = [:]
	private var generation: UInt64 = 0
	private var currentTarget: Int?
	private var lastRequested = -1
	private var lastDrawn = -1
	private var direction = 1
	private var velocity = 1
	private var lastRequestTime: CFAbsoluteTime = 0
	private var closed = false
	private var pendingJob: (frame: Int, fast: Bool, isLookahead: Bool, gen: UInt64)?
	private var workerRunning = false
	private var onFrame: (@Sendable (PreviewFrame) -> Void)?
	private var refineWork: DispatchWorkItem?

	// Exclusively accessed on `decodeQueue`.
	private var session: VTDecompressionSession?
	private var streamGop = -1
	private var streamNextSample = -1
	private var windowStart: UInt64 = 0
	private var windowBytes = Data()

	private init(
		index: VideoTrackIndex,
		formatDescription: CMVideoFormatDescription,
		transform: CGAffineTransform,
		displaySize: CGSize,
		fileDescriptor: Int32,
		fileSize: UInt64,
		capacity: Int
	) {
		self.index = index
		self.frameCount = index.frameCount
		self.formatDescription = formatDescription
		self.transform = transform
		self.displaySize = displaySize
		self.fileDescriptor = fileDescriptor
		self.fileSize = fileSize
		self.capacity = capacity
	}

	deinit {
		close()
	}

	/// Creates an on-demand decoder from an already-parsed `moov` box and video track.
	public static func open(
		url: URL,
		track: AVAssetTrack,
		moov: [UInt8],
		transform: CGAffineTransform,
		displaySize: CGSize
	) async -> FrameDecoder? {
		guard let index = VideoTrackIndex.parse(moov: moov), index.frameCount > 0, !index.samples.isEmpty else {
			return nil
		}
		guard let descriptions = try? await track.load(.formatDescriptions),
			let first = descriptions.first
		else { return nil }
		let fd = Darwin.open(url.path, O_RDONLY)
		guard fd >= 0 else { return nil }
		var st = stat()
		guard fstat(fd, &st) == 0, st.st_size > 0 else {
			Darwin.close(fd)
			return nil
		}
		let coded = CMVideoFormatDescriptionGetDimensions(first)
		let pixels = Int(coded.width) * Int(coded.height)
		// 24 frames up to 1080p (~74 MB NV12), 16 frames at 4K (~199 MB NV12); freed immediately on play/close.
		let capacity = pixels > 2_500_000 ? 16 : 24
		let decoder = FrameDecoder(
			index: index,
			formatDescription: first,
			transform: transform,
			displaySize: displaySize,
			fileDescriptor: fd,
			fileSize: UInt64(st.st_size),
			capacity: capacity
		)
		// Verify VideoToolbox can create a session for this format description up front.
		guard decoder.createSession() != nil else {
			decoder.close()
			return nil
		}
		return decoder
	}

	/// Sets the callback invoked whenever a requested frame is decoded.
	public func setOutputHandler(_ handler: @escaping @Sendable (PreviewFrame) -> Void) {
		lock.lock()
		onFrame = handler
		lock.unlock()
	}

	/// Synchronous lookup in the active playhead ring (<0.05 ms).
	public func cachedFrame(_ frame: Int) -> PreviewFrame? {
		lock.lock()
		defer { lock.unlock() }
		return ring[frame]
	}

	/// Requests `frame` to be decoded and delivered. Returns immediately with a cached
	/// `PreviewFrame` on ring hit (or close fast-scrub neighbor), and schedules on-demand
	/// VideoToolbox decode + lookahead in the background as needed.
	@discardableResult
	public func request(_ frame: Int, within: Int = Int.max) -> PreviewFrame? {
		let clamped = max(0, min(frameCount - 1, frame))
		let now = CFAbsoluteTimeGetCurrent()

		lock.lock()
		guard !closed else {
			lock.unlock()
			return nil
		}
		refineWork?.cancel()
		refineWork = nil

		if lastRequested >= 0 && clamped != lastRequested {
			direction = clamped > lastRequested ? 1 : -1
			let dt = now - lastRequestTime
			let delta = abs(clamped - lastRequested)
			velocity = dt < 0.12 ? delta : 1
		} else if now - lastRequestTime >= 0.12 {
			velocity = 1
		}
		lastRequested = clamped
		lastRequestTime = now
		currentTarget = clamped

		// 1. Instant synchronous hit in active playhead ring.
		if let hit = ring[clamped] {
			lastDrawn = clamped
			let dir = direction
			let vel = velocity
			let running = workerRunning
			lock.unlock()
			if !running { scheduleLookahead(anchor: clamped, direction: dir, velocity: vel) }
			return hit
		}

		let fast = velocity > 2
		let targetGopId = index.frameToGop[clamped]

		// 2. Fast scrub: return a close neighbor synchronously so the picture advances on
		//    this refresh, then refine to the exact frame once the pointer slows/stops.
		var immediate: PreviewFrame?
		if fast, let nearest = VideoTrackIndex.nearestRingFrame(frames: ring.keys, target: clamped, within: within),
			let nearestFrame = ring[nearest]
		{
			let advances = nearest != lastDrawn
			if advances {
				lastDrawn = nearest
				immediate = nearestFrame
			}
			let threshold = advances ? max(2, Int(Double(velocity) * 0.6)) : 1
			if abs(nearest - clamped) <= threshold && index.frameToGop[nearest] == targetGopId {
				let dir = direction
				let vel = velocity
				let running = workerRunning
				let work = DispatchWorkItem { [weak self] in
					guard let self else { return }
					self.lock.lock()
					guard !self.closed, self.currentTarget == clamped, self.ring[clamped] == nil else {
						self.lock.unlock()
						return
					}
					self.velocity = 1
					self.enqueueLocked(frame: clamped, fast: false, isLookahead: false)
					self.lock.unlock()
				}
				refineWork = work
				lock.unlock()
				DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(35), execute: work)
				if !running { scheduleLookahead(anchor: clamped, direction: dir, velocity: vel) }
				return immediate
			}
		}

		// 3. Schedule on-demand decode for `clamped` (cancelling any stale GOP work).
		enqueueLocked(frame: clamped, fast: fast, isLookahead: false)
		lock.unlock()
		return immediate
	}

	/// Decodes `frame` on demand and awaits its exact `PreviewFrame` (used by `frame-check` and benchmarks).
	public func decode(_ frame: Int) async -> PreviewFrame? {
		let clamped = max(0, min(frameCount - 1, frame))
		if let hit = cachedFrame(clamped) { return hit }
		return await withCheckedContinuation { continuation in
			decodeQueue.async { [weak self] in
				guard let self else {
					continuation.resume(returning: nil)
					return
				}
				self.lock.lock()
				guard !self.closed else {
					self.lock.unlock()
					continuation.resume(returning: nil)
					return
				}
				self.generation &+= 1
				let gen = self.generation
				self.currentTarget = clamped
				self.lock.unlock()
				self.runJobOnQueue(frame: clamped, fast: false, isLookahead: false, gen: gen, emit: false)
				continuation.resume(returning: self.cachedFrame(clamped))
			}
		}
	}

	/// Cancels pending decode work once AVPlayer has landed on the target frame.
	public func cancelPending() {
		lock.lock()
		refineWork?.cancel()
		refineWork = nil
		currentTarget = nil
		pendingJob = nil
		generation &+= 1
		lock.unlock()
	}

	/// Releases all cached `CVPixelBuffer`s immediately (called on playback start so memory drops to 0).
	public func releaseFrames() {
		lock.lock()
		refineWork?.cancel()
		refineWork = nil
		currentTarget = nil
		pendingJob = nil
		generation &+= 1
		ring.removeAll()
		lastDrawn = -1
		lock.unlock()
		decodeQueue.async { [weak self] in
			self?.windowBytes = Data()
			self?.windowStart = 0
		}
	}

	public func close() {
		lock.lock()
		if closed {
			lock.unlock()
			return
		}
		closed = true
		refineWork?.cancel()
		refineWork = nil
		currentTarget = nil
		pendingJob = nil
		onFrame = nil
		generation &+= 1
		ring.removeAll()
		let fd = fileDescriptor
		lock.unlock()
		decodeQueue.async { [weak self] in
			if let s = self?.session {
				VTDecompressionSessionInvalidate(s)
				self?.session = nil
			}
			self?.windowBytes = Data()
			Darwin.close(fd)
		}
	}

	// MARK: - Scheduling

	private func enqueueLocked(frame: Int, fast: Bool, isLookahead: Bool) {
		generation &+= 1
		let gen = generation
		pendingJob = (frame, fast, isLookahead, gen)
		guard !workerRunning else { return }
		workerRunning = true
		decodeQueue.async { [weak self] in
			self?.drainJobsOnQueue()
		}
	}

	private func scheduleLookahead(anchor: Int, direction: Int, velocity: Int) {
		let gopId = index.frameToGop[anchor]
		guard gopId >= 0 else { return }

		lock.lock()
		guard !closed, !workerRunning, pendingJob == nil else {
			lock.unlock()
			return
		}
		if direction > 0 {
			let next = anchor + 1
			if next < frameCount, ring[next] == nil, index.frameToGop[next] == gopId {
				enqueueLocked(frame: next, fast: false, isLookahead: true)
			}
			lock.unlock()
			return
		}

		// Backward: prepare the previous GOP during fast flicks, or the preceding window while stepping.
		if velocity > 2, gopId > 0 {
			let prevGop = index.gops[gopId - 1]
			let hasAny = ring.keys.contains { $0 >= prevGop.minFrame && $0 <= prevGop.maxFrame }
			if !hasAny, prevGop.maxFrame >= 0 {
				enqueueLocked(frame: prevGop.maxFrame, fast: true, isLookahead: true)
				lock.unlock()
				return
			}
		}
		let lookFrame = anchor - min(4, capacity / 2)
		if lookFrame >= 0, ring[lookFrame] == nil, velocity <= 2 {
			enqueueLocked(frame: lookFrame, fast: false, isLookahead: true)
		}
		lock.unlock()
	}

	private func drainJobsOnQueue() {
		while true {
			lock.lock()
			guard !closed, let job = pendingJob else {
				workerRunning = false
				lock.unlock()
				return
			}
			pendingJob = nil
			lock.unlock()

			runJobOnQueue(frame: job.frame, fast: job.fast, isLookahead: job.isLookahead, gen: job.gen, emit: !job.isLookahead)

			// After completing a foreground job, trigger lookahead if no newer job arrived.
			if !job.isLookahead {
				lock.lock()
				let idle = !closed && pendingJob == nil
				let target = currentTarget
				let dir = direction
				let vel = velocity
				let hasTarget = target.map { ring[$0] != nil } ?? false
				if idle { workerRunning = false }
				lock.unlock()
				if idle, let target, hasTarget {
					scheduleLookahead(anchor: target, direction: dir, velocity: vel)
				}
				if idle { return }
			}
		}
	}

	// MARK: - VideoToolbox Decoding (runs exclusively on `decodeQueue`)

	private func createSession() -> VTDecompressionSession? {
		if let existing = session {
			VTDecompressionSessionInvalidate(existing)
			session = nil
		}
		streamGop = -1
		streamNextSample = -1
		let decoderSpec: [CFString: Any] = [
			kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: kCFBooleanTrue!
		]
		let pixelAttrs: [CFString: Any] = [
			kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
			kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
		]
		var created: VTDecompressionSession?
		let status = VTDecompressionSessionCreate(
			allocator: kCFAllocatorDefault,
			formatDescription: formatDescription,
			decoderSpecification: decoderSpec as CFDictionary,
			imageBufferAttributes: pixelAttrs as CFDictionary,
			outputCallback: nil,
			decompressionSessionOut: &created
		)
		guard status == noErr, let created else { return nil }
		VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
		session = created
		return created
	}

	private func ensureSession() -> VTDecompressionSession? {
		session ?? createSession()
	}

	private func readSampleData(offset: UInt64, size: Int, biasBackward: Bool) -> Data? {
		let end = offset + UInt64(size)
		if offset >= windowStart && end <= windowStart + UInt64(windowBytes.count) {
			let start = Int(offset - windowStart)
			return windowBytes.subdata(in: start..<(start + size))
		}
		let span = UInt64(max(size, Self.readWindowBytes))
		var winStart = biasBackward ? (end > span ? end - span : 0) : offset
		let winEnd = min(fileSize, max(end, winStart + span))
		if winEnd > span { winStart = min(offset, winEnd - span) } else { winStart = 0 }
		let length = Int(winEnd - winStart)
		guard length > 0 else { return nil }

		var buf = Data(count: length)
		var totalRead = 0
		let ok = buf.withUnsafeMutableBytes { raw -> Bool in
			guard let base = raw.baseAddress else { return false }
			while totalRead < length {
				let n = Darwin.pread(fileDescriptor, base + totalRead, length - totalRead, off_t(winStart) + off_t(totalRead))
				if n <= 0 { return false }
				totalRead += n
			}
			return true
		}
		guard ok else { return nil }
		windowStart = winStart
		windowBytes = buf
		let start = Int(offset - windowStart)
		return windowBytes.subdata(in: start..<(start + size))
	}

	private func isCurrentGeneration(_ gen: UInt64) -> Bool {
		lock.lock()
		defer { lock.unlock() }
		return !closed && generation == gen
	}

	private func runJobOnQueue(frame: Int, fast: Bool, isLookahead: Bool, gen: UInt64, emit: Bool) {
		guard frame >= 0, frame < index.frameCount else { return }
		let targetSample = index.frameToSample[frame]
		let targetGopId = index.frameToGop[frame]
		guard targetSample >= 0, targetGopId >= 0 else { return }

		let gop = index.gops[targetGopId]
		// Open-GOP leading pictures (HEVC RASL after a CRA keyframe) depend on the preceding GOP.
		let isLeading = targetGopId > 0 && gop.keyFrame >= 0 && frame < gop.keyFrame
		let startGopId = isLeading ? targetGopId - 1 : targetGopId
		let startGop = index.gops[startGopId]

		let canContinue =
			(streamGop == targetGopId || streamGop == startGopId) &&
			streamNextSample >= startGop.start &&
			streamNextSample <= targetSample

		var randomAccessGop = -1
		let startSample: Int
		if canContinue {
			startSample = streamNextSample
		} else {
			let consecutiveForward =
				!isLeading &&
				streamGop == targetGopId - 1 &&
				streamNextSample == gop.start
			if !consecutiveForward && streamGop != -1 {
				guard createSession() != nil else { return }
			}
			startSample = startGop.start
			streamGop = startGopId
			streamNextSample = startSample
			if !consecutiveForward && !isLeading {
				randomAccessGop = targetGopId
			}
		}

		guard let vtSession = ensureSession() else { return }

		lock.lock()
		let dir = direction
		lock.unlock()
		let biasBackward = dir < 0

		var decodeFailed = false
		var i = startSample
		while i <= targetSample {
			guard isCurrentGeneration(gen) else {
				// Abort stale decode cleanly; reset stream state since we stopped mid-GOP.
				VTDecompressionSessionWaitForAsynchronousFrames(vtSession)
				return
			}
			let sample = index.samples[i]

			// Skip undecodable open-GOP leading (RASL) frames after a random-access CRA keyframe.
			if randomAccessGop == targetGopId, !sample.key, gop.keyFrame >= 0, sample.frame >= 0, sample.frame < gop.keyFrame {
				i += 1
				streamNextSample = i
				continue
			}

			guard let data = readSampleData(offset: sample.offset, size: sample.size, biasBackward: biasBackward) else {
				break
			}

			let isTargetSample = sample.frame == frame
			let beforeContiguous = !fast && sample.frame >= 0 && sample.frame < frame - capacity
			let skipCandidate = !sample.key && !isTargetSample && i < targetSample && (fast || beforeContiguous)
			if skipCandidate {
				let isNonRef = data.withUnsafeBytes { raw -> Bool in
					VideoTrackIndex.isNonReferenceSample(
						codecKind: index.codecKind,
						lengthSize: index.nalLengthSize,
						bytes: raw.bindMemory(to: UInt8.self)
					)
				}
				if isNonRef {
					i += 1
					streamNextSample = i
					continue
				}
			}

			guard let sampleBuffer = makeSampleBuffer(data: data, sample: sample) else {
				i += 1
				streamNextSample = i
				continue
			}

			let sampleFrame = sample.frame
			let sampleGop = sampleFrame >= 0 ? index.frameToGop[sampleFrame] : targetGopId
			let anchor = isLookahead ? (dir < 0 ? gop.maxFrame : gop.minFrame) : frame
			let keep = sampleFrame >= 0 && VideoTrackIndex.shouldKeepDecoded(
				frame: sampleFrame,
				target: anchor,
				gopMin: index.gops[sampleGop].minFrame,
				gopMax: index.gops[sampleGop].maxFrame,
				fast: fast,
				capacity: capacity,
				direction: dir
			)

			// Tell VideoToolbox it may drop output pixel buffer creation when we only need the
			// sample to update reference DPB state and won't display or cache it.
			var flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
			if !keep && !isTargetSample {
				flags.insert(._DoNotOutputFrame)
			}

			let status = VTDecompressionSessionDecodeFrame(
				vtSession,
				sampleBuffer: sampleBuffer,
				flags: flags,
				infoFlagsOut: nil
			) { [weak self] cbStatus, _, imageBuffer, _, _ in
				guard let self else { return }
				if cbStatus != noErr {
					decodeFailed = true
					return
				}
				guard let buffer = imageBuffer, sampleFrame >= 0 else { return }
				let preview = PreviewFrame(
					frame: sampleFrame,
					buffer: buffer,
					transform: self.transform,
					displaySize: self.displaySize
				)
				self.lock.lock()
				guard !self.closed else {
					self.lock.unlock()
					return
				}
				if keep || sampleFrame == frame {
					self.storeFrameLocked(sampleFrame, preview)
				}
				let handler = self.onFrame
				let activeTarget = self.currentTarget
				let shouldDeliver: Bool
				if emit, activeTarget != nil, self.generation == gen {
					if sampleFrame == activeTarget {
						shouldDeliver = true
					} else if fast, self.ring[activeTarget!] == nil {
						shouldDeliver = true
					} else {
						shouldDeliver = false
					}
				} else {
					shouldDeliver = false
				}
				if shouldDeliver { self.lastDrawn = sampleFrame }
				self.lock.unlock()
				if shouldDeliver { handler?(preview) }
			}

			if status != noErr {
				decodeFailed = true
				break
			}
			if i == gop.start { streamGop = targetGopId }
			i += 1
			streamNextSample = i
		}

		// Wait for queued frames to finish decoding without flushing/destroying the DPB.
		VTDecompressionSessionWaitForAsynchronousFrames(vtSession)

		if decodeFailed {
			// Recreate a clean session on error so future seeks recover immediately.
			_ = createSession()
		}
	}

	private func storeFrameLocked(_ frame: Int, _ preview: PreviewFrame) {
		if ring[frame] != nil {
			ring[frame] = preview
			return
		}
		let anchor = currentTarget ?? frame
		while ring.count >= capacity {
			guard let victim = VideoTrackIndex.pickEvictFrame(frames: ring.keys, target: anchor, direction: direction) else { break }
			ring.removeValue(forKey: victim)
		}
		ring[frame] = preview
	}

	private func makeSampleBuffer(data: Data, sample: VideoSample) -> CMSampleBuffer? {
		let count = data.count
		guard count > 0 else { return nil }
		var blockBuffer: CMBlockBuffer?
		guard CMBlockBufferCreateWithMemoryBlock(
			allocator: kCFAllocatorDefault,
			memoryBlock: nil,
			blockLength: count,
			blockAllocator: kCFAllocatorDefault,
			customBlockSource: nil,
			offsetToData: 0,
			dataLength: count,
			flags: 0,
			blockBufferOut: &blockBuffer
		) == noErr, let blockBuffer else { return nil }

		let copyStatus = data.withUnsafeBytes { raw -> OSStatus in
			guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
			return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: count)
		}
		guard copyStatus == noErr else { return nil }

		var timing = CMSampleTimingInfo(
			duration: .invalid,
			presentationTimeStamp: CMTime(value: Int64(sample.cts.rounded()), timescale: Int32(max(1, index.timescale.rounded()))),
			decodeTimeStamp: .invalid
		)
		var sampleSize = count
		var sampleBuffer: CMSampleBuffer?
		guard CMSampleBufferCreateReady(
			allocator: kCFAllocatorDefault,
			dataBuffer: blockBuffer,
			formatDescription: formatDescription,
			sampleCount: 1,
			sampleTimingEntryCount: 1,
			sampleTimingArray: &timing,
			sampleSizeEntryCount: 1,
			sampleSizeArray: &sampleSize,
			sampleBufferOut: &sampleBuffer
		) == noErr else { return nil }
		return sampleBuffer
	}
}
