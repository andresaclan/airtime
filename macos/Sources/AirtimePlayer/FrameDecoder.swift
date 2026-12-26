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

/// Thread-safe boolean box for VideoToolbox async output callbacks.
private final class LockedFlag: @unchecked Sendable {
	private let lock = NSLock()
	private var value = false

	func set() {
		lock.lock()
		value = true
		lock.unlock()
	}

	var isSet: Bool {
		lock.lock()
		defer { lock.unlock() }
		return value
	}
}

/// Resources accessed exclusively on `decodeQueue`. Captured strongly on teardown so `deinit`
/// always invalidates `VTDecompressionSession` and closes the file descriptor even after `self`
/// is deallocated.
private final class DecodeQueueState: @unchecked Sendable {
	var session: VTDecompressionSession?
	var fileDescriptor: Int32
	var fileSize: UInt64
	var streamGop = -1
	var streamNextSample = -1
	var streamRandomAccessGop = -1
	var needsDecoderReset = false
	var windowStart: UInt64 = 0
	var windowBytes = Data()
	var failures = 0
	var tornDown = false

	init(fileDescriptor: Int32, fileSize: UInt64) {
		self.fileDescriptor = fileDescriptor
		self.fileSize = fileSize
	}

	func invalidateSession() {
		if let existing = session {
			VTDecompressionSessionInvalidate(existing)
			session = nil
		}
		streamGop = -1
		streamNextSample = -1
		streamRandomAccessGop = -1
		needsDecoderReset = false
	}

	func clearWindow() {
		windowStart = 0
		windowBytes = Data()
	}

	func teardown() {
		guard !tornDown else { return }
		tornDown = true
		invalidateSession()
		clearWindow()
		if fileDescriptor >= 0 {
			Darwin.close(fileDescriptor)
			fileDescriptor = -1
		}
	}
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
///   on the top temporal layer when chasing across a GOP, handle open-GOP HEVC CRA/RASL leading
///   pictures cleanly, and look ahead one GOP when scrubbing backward.
public final class FrameDecoder: @unchecked Sendable {
	private static let readWindowBytes = 4 * 1024 * 1024
	private static let maxDecoderFailures = 3

	public let frameCount: Int
	public let transform: CGAffineTransform
	public let displaySize: CGSize

	private let index: VideoTrackIndex
	private let formatDescription: CMVideoFormatDescription
	private let capacity: Int
	private let decodeQueue = DispatchQueue(label: "com.airtime.frame-decoder", qos: .userInteractive)
	private let queueState: DecodeQueueState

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
	private var explicitDecodeDepth = 0
	private var onFrame: (@Sendable (PreviewFrame) -> Void)?
	private var onUnsupported: (@Sendable () -> Void)?
	private var refineWork: DispatchWorkItem?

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
		self.capacity = capacity
		self.queueState = DecodeQueueState(fileDescriptor: fileDescriptor, fileSize: fileSize)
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
		guard let index = VideoTrackIndex.parse(moov: moov) else { return nil }
		return await open(url: url, track: track, index: index, transform: transform, displaySize: displaySize)
	}

	/// Creates an on-demand decoder from an already-parsed `VideoTrackIndex` and video track.
	public static func open(
		url: URL,
		track: AVAssetTrack,
		index: VideoTrackIndex,
		transform: CGAffineTransform,
		displaySize: CGSize
	) async -> FrameDecoder? {
		guard index.frameCount > 0, !index.samples.isEmpty else { return nil }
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
		let fileSize = UInt64(st.st_size)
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
			fileSize: fileSize,
			capacity: capacity
		)
		// Verify VideoToolbox can create a session for this format description up front.
		let created = decoder.decodeQueue.sync { decoder.createSessionOnQueue() != nil }
		guard created else {
			decoder.close()
			return nil
		}
		return decoder
	}

	/// Sets handlers for decoded frames and permanent decoder failure fallback.
	public func setHandlers(
		onFrame: @escaping @Sendable (PreviewFrame) -> Void,
		onUnsupported: @escaping @Sendable () -> Void = {}
	) {
		lock.lock()
		self.onFrame = onFrame
		self.onUnsupported = onUnsupported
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

		// 3. Schedule on-demand decode for `clamped` (preempted in-GOP jobs skip waiting for
		//    async frames and the next job continues sequentially via `canContinue`).
		enqueueLocked(frame: clamped, fast: fast, isLookahead: false)
		lock.unlock()
		return immediate
	}

	/// Decodes `frame` on demand and awaits its exact `PreviewFrame` (used by `frame-check` and benchmarks).
	public func decode(_ frame: Int) async -> PreviewFrame? {
		let clamped = max(0, min(frameCount - 1, frame))
		if let hit = prepareExplicitDecodeLookup(clamped) { return hit }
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
				self.explicitDecodeDepth += 1
				self.lock.unlock()
				self.runJobOnQueue(frame: clamped, fast: false, isLookahead: false, gen: gen, emit: false)
				self.lock.lock()
				self.explicitDecodeDepth -= 1
				self.lock.unlock()
				continuation.resume(returning: self.cachedFrame(clamped))
			}
		}
	}

	private func prepareExplicitDecodeLookup(_ clamped: Int) -> PreviewFrame? {
		lock.lock()
		defer { lock.unlock() }
		if lastRequested >= 0 && clamped != lastRequested {
			direction = clamped > lastRequested ? 1 : -1
		}
		lastRequested = clamped
		return ring[clamped]
	}

	/// Cancels pending preview decode work once AVPlayer has landed on the target frame.
	public func cancelPending() {
		lock.lock()
		refineWork?.cancel()
		refineWork = nil
		pendingJob = nil
		if explicitDecodeDepth == 0 {
			currentTarget = nil
			generation &+= 1
		}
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
		let state = queueState
		decodeQueue.async { state.clearWindow() }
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
		onUnsupported = nil
		generation &+= 1
		ring.removeAll()
		lock.unlock()
		// Capture `queueState` strongly so teardown still invalidates the session and closes
		// the file descriptor when `close()` is called from `deinit`.
		let state = queueState
		decodeQueue.async { state.teardown() }
	}

	private func failPermanently() {
		lock.lock()
		let unsupported = onUnsupported
		lock.unlock()
		close()
		unsupported?()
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

	private func createSessionOnQueue() -> VTDecompressionSession? {
		guard !queueState.tornDown else { return nil }
		queueState.invalidateSession()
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
		queueState.session = created
		return created
	}

	private func ensureSessionOnQueue() -> VTDecompressionSession? {
		queueState.session ?? createSessionOnQueue()
	}

	/// Ensures `[minOffset, maxEnd)` is buffered in `queueState.windowBytes` in one `pread`.
	/// Returns false if out of bounds (e.g. a truncated file) or on I/O error.
	private func ensureRangeOnQueue(minOffset: UInt64, maxEnd: UInt64, biasBackward: Bool) -> Bool {
		let state = queueState
		guard !state.tornDown, state.fileDescriptor >= 0 else { return false }
		guard maxEnd >= minOffset, maxEnd <= state.fileSize else { return false }
		let curEnd = state.windowStart + UInt64(state.windowBytes.count)
		if minOffset >= state.windowStart && maxEnd <= curEnd { return true }

		let rangeLen = maxEnd - minOffset
		let span = max(rangeLen, UInt64(Self.readWindowBytes))
		var winStart = biasBackward ? (maxEnd > span ? maxEnd - span : 0) : minOffset
		let winEnd = min(state.fileSize, max(maxEnd, winStart + span))
		if winEnd > span { winStart = min(minOffset, winEnd - span) } else { winStart = 0 }
		let length = Int(winEnd - winStart)
		guard length > 0, minOffset >= winStart, maxEnd <= winEnd else { return false }

		var buf = Data(count: length)
		var totalRead = 0
		let ok = buf.withUnsafeMutableBytes { raw -> Bool in
			guard let base = raw.baseAddress else { return false }
			while totalRead < length {
				let n = Darwin.pread(state.fileDescriptor, base + totalRead, length - totalRead, off_t(winStart) + off_t(totalRead))
				if n <= 0 { return false }
				totalRead += n
			}
			return true
		}
		guard ok else { return false }
		state.windowStart = winStart
		state.windowBytes = buf
		return true
	}

	/// Byte range inside `queueState.windowBytes` for a sample, validating against `fileSize`.
	private func sampleWindowRange(offset: UInt64, size: Int) -> Range<Int>? {
		let state = queueState
		guard size > 0, offset <= state.fileSize, UInt64(size) <= state.fileSize - offset else { return nil }
		let end = offset + UInt64(size)
		let curEnd = state.windowStart + UInt64(state.windowBytes.count)
		if offset < state.windowStart || end > curEnd {
			// Per-sample fallback read always biases forward since GOP decoding iterates forward.
			guard ensureRangeOnQueue(minOffset: offset, maxEnd: end, biasBackward: false) else { return nil }
		}
		let start = Int(offset - state.windowStart)
		guard start >= 0, start + size <= state.windowBytes.count else { return nil }
		return start..<(start + size)
	}

	private func isCurrentGeneration(_ gen: UInt64) -> Bool {
		lock.lock()
		defer { lock.unlock() }
		return !closed && generation == gen
	}

	private func runJobOnQueue(frame: Int, fast: Bool, isLookahead: Bool, gen: UInt64, emit: Bool) {
		guard !queueState.tornDown, frame >= 0, frame < index.frameCount else { return }
		guard isCurrentGeneration(gen) else { return }
		let initialTargetSample = index.frameToSample[frame]
		let targetGopId = index.frameToGop[frame]
		guard initialTargetSample >= 0, targetGopId >= 0 else { return }

		let gop = index.gops[targetGopId]
		// Open-GOP leading pictures (HEVC RASL after a CRA keyframe) depend on the preceding GOP.
		let isLeading = targetGopId > 0 && gop.keyFrame >= 0 && frame < gop.keyFrame
		let startGopId = isLeading ? targetGopId - 1 : targetGopId
		let startGop = index.gops[startGopId]

		let canContinue =
			!(isLeading && queueState.streamRandomAccessGop == targetGopId) &&
			(queueState.streamGop == targetGopId || queueState.streamGop == startGopId) &&
			queueState.streamNextSample >= startGop.start &&
			queueState.streamNextSample <= initialTargetSample

		let startSample: Int
		if canContinue {
			startSample = queueState.streamNextSample
		} else {
			let consecutiveForward =
				!isLeading &&
				queueState.streamGop == targetGopId - 1 &&
				queueState.streamNextSample == gop.start
			if !consecutiveForward && queueState.streamGop != -1 {
				// Reuse the hardware VTDecompressionSession across GOP jumps instead of tearing
				// down and recreating it over XPC (~16-21 ms saved per non-sequential jump).
				queueState.needsDecoderReset = true
			}
			startSample = startGop.start
			queueState.streamGop = startGopId
			queueState.streamNextSample = startSample
			queueState.streamRandomAccessGop = consecutiveForward ? -1 : startGopId
		}

		guard let vtSession = ensureSessionOnQueue() else { return }

		lock.lock()
		if closed || generation != gen {
			lock.unlock()
			return
		}
		let dir = direction
		let vel = velocity
		let gopLen = gop.end - gop.start
		// During multi-GOP drags where consecutive pointer ticks skip entire GOPs, decode
		// just the keyframe first (~4 ms vs ~83-109 ms) and let the 35 ms refine timer chase
		// into the GOP once the pointer slows or stops.
		let keyframeOnly =
			fast && !isLookahead && !canContinue && !isLeading &&
			gop.keyFrame >= 0 &&
			gopLen >= 30 &&
			initialTargetSample - startGop.start > 12 &&
			vel >= gopLen
		let jobFrame = keyframeOnly ? gop.keyFrame : frame
		let jobTargetSample = keyframeOnly ? startGop.start : initialTargetSample
		let jobFast = fast
		if keyframeOnly, currentTarget == frame {
			let exactFrame = frame
			let work = DispatchWorkItem { [weak self] in
				guard let self else { return }
				self.lock.lock()
				guard !self.closed, self.currentTarget == exactFrame, self.ring[exactFrame] == nil else {
					self.lock.unlock()
					return
				}
				self.velocity = 1
				self.enqueueLocked(frame: exactFrame, fast: false, isLookahead: false)
				self.lock.unlock()
			}
			refineWork?.cancel()
			refineWork = work
			DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(35), execute: work)
		}
		lock.unlock()

		// Pre-buffer the job's byte range once via `pread` (safe against in-place file truncation).
		let firstSample = index.samples[startSample]
		let lastSample = index.samples[jobTargetSample]
		let minOff = min(firstSample.offset, lastSample.offset)
		let maxEnd = max(
			firstSample.offset &+ UInt64(max(0, firstSample.size)),
			lastSample.offset &+ UInt64(max(0, lastSample.size))
		)
		if maxEnd <= queueState.fileSize {
			_ = ensureRangeOnQueue(minOffset: minOff, maxEnd: maxEnd, biasBackward: dir < 0)
		}

		let decodeFailed = LockedFlag()
		var i = startSample
		var preempted = false
		while i <= jobTargetSample {
			guard isCurrentGeneration(gen) else {
				preempted = true
				break
			}

			let sample = index.samples[i]

			if sample.size <= 0 {
				i += 1
				queueState.streamNextSample = i
				continue
			}

			// Skip undecodable open-GOP leading (RASL) frames in the GOP we random-accessed.
			if queueState.streamRandomAccessGop >= 0, !sample.key, sample.frame >= 0 {
				let raGop = index.gops[queueState.streamRandomAccessGop]
				if i >= raGop.start, i < raGop.end, raGop.keyFrame >= 0, sample.frame < raGop.keyFrame {
					i += 1
					queueState.streamNextSample = i
					continue
				}
			}

			guard let byteRange = sampleWindowRange(offset: sample.offset, size: sample.size) else {
				break
			}

			let isTargetSample = sample.frame == jobFrame
			let beforeContiguous = !jobFast && sample.frame >= 0 && sample.frame < jobFrame - capacity
			let skipCandidate = !sample.key && !isTargetSample && i < jobTargetSample && (jobFast || beforeContiguous)
			if skipCandidate {
				let isNonRef = queueState.windowBytes.withUnsafeBytes { raw -> Bool in
					let base = raw.bindMemory(to: UInt8.self).baseAddress!
					let slice = UnsafeBufferPointer(start: base + byteRange.lowerBound, count: byteRange.count)
					return VideoTrackIndex.isNonReferenceSample(
						codecKind: index.codecKind,
						lengthSize: index.nalLengthSize,
						numTemporalLayers: index.numTemporalLayers,
						bytes: slice
					)
				}
				if isNonRef {
					i += 1
					queueState.streamNextSample = i
					continue
				}
			}

			guard let sampleBuffer = makeSampleBuffer(
				windowBytes: queueState.windowBytes,
				range: byteRange,
				sample: sample,
				resetDecoder: queueState.needsDecoderReset
			) else {
				i += 1
				queueState.streamNextSample = i
				continue
			}

			let sampleFrame = sample.frame
			let sampleGop = sampleFrame >= 0 ? index.frameToGop[sampleFrame] : targetGopId
			let anchor = (isLookahead && jobFast) ? (dir < 0 ? gop.maxFrame : gop.minFrame) : jobFrame
			let keep = sampleFrame >= 0 && VideoTrackIndex.shouldKeepDecoded(
				frame: sampleFrame,
				target: anchor,
				gopMin: index.gops[sampleGop].minFrame,
				gopMax: index.gops[sampleGop].maxFrame,
				fast: jobFast,
				capacity: capacity,
				direction: dir
			)

			var flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
			if !keep && !isTargetSample {
				flags.insert(._DoNotOutputFrame)
			}

			let expectedFrame = jobFrame
			let isFastJob = jobFast
			let status = VTDecompressionSessionDecodeFrame(
				vtSession,
				sampleBuffer: sampleBuffer,
				flags: flags,
				infoFlagsOut: nil
			) { [weak self] cbStatus, _, imageBuffer, _, _ in
				guard let self else { return }
				if cbStatus != noErr {
					decodeFailed.set()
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
				// Don't refill the ring after cancelPending()/releaseFrames().
				if self.currentTarget == nil && (!isLookahead || self.generation != gen) {
					self.lock.unlock()
					return
				}
				if keep || sampleFrame == expectedFrame || sampleFrame == self.currentTarget {
					self.storeFrameLocked(sampleFrame, preview)
				}
				let handler = self.onFrame
				let activeTarget = self.currentTarget
				let shouldDeliver: Bool
				if emit, activeTarget != nil, self.generation == gen {
					if sampleFrame == activeTarget {
						shouldDeliver = true
					} else if isFastJob, self.ring[activeTarget!] == nil {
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
				decodeFailed.set()
				break
			}
			queueState.needsDecoderReset = false
			if i == gop.start {
				queueState.streamGop = targetGopId
				if queueState.streamRandomAccessGop != targetGopId {
					queueState.streamRandomAccessGop = -1
				}
			}
			i += 1
			queueState.streamNextSample = i
		}

		// Wait for queued frames when the job ran to completion; if preempted for a jump
		// to another GOP, let the next job's ResetDecoderBeforeDecoding flush asynchronously.
		if !preempted {
			VTDecompressionSessionWaitForAsynchronousFrames(vtSession)
		}

		if decodeFailed.isSet {
			queueState.failures += 1
			if queueState.failures >= Self.maxDecoderFailures {
				failPermanently()
			} else {
				_ = createSessionOnQueue()
			}
		} else if !preempted {
			queueState.failures = 0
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

	private func attachResetIfNeeded(_ sampleBuffer: CMSampleBuffer, resetDecoder: Bool) {
		guard resetDecoder else { return }
		// Buffer-level CMAttachment per Apple QA1957 (not the per-sample attachments array).
		CMSetAttachment(
			sampleBuffer,
			key: kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding,
			value: kCFBooleanTrue,
			attachmentMode: kCMAttachmentMode_ShouldPropagate
		)
	}

	private func makeSampleBuffer(windowBytes: Data, range: Range<Int>, sample: VideoSample, resetDecoder: Bool) -> CMSampleBuffer? {
		let count = range.count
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

		// Copy straight from the read window into CMBlockBuffer (single copy, no intermediate Data).
		let copyStatus = windowBytes.withUnsafeBytes { raw -> OSStatus in
			guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
			return CMBlockBufferReplaceDataBytes(
				with: base + range.lowerBound,
				blockBuffer: blockBuffer,
				offsetIntoDestination: 0,
				dataLength: count
			)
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
		) == noErr, let sampleBuffer else { return nil }
		attachResetIfNeeded(sampleBuffer, resetDecoder: resetDecoder)
		return sampleBuffer
	}
}
