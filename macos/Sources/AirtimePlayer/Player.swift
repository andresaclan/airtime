import AVFoundation
import AirtimeKit
import CoreMedia
import Foundation
import Observation

/// What opening a video found out about it.
public struct VideoInfo: Sendable {
	public var url: URL
	public var timing: Timing
	public var frameRateSource: FrameRateSource
	public var variableFrameRate: Bool
	public var duration: Double
	/// The picture as displayed: rotation applied.
	public var displaySize: CGSize
	public var fileSize: Double
	public var lastModified: Date
	/// When the camera says it was filmed (QuickTime creation date), if the file has one.
	public var creationDate: Date?
	public var mimeType: String
	public var hasAudio: Bool
}

public enum OpenError: LocalizedError {
	case unplayable(String)
	case noVideo(String)
	case noFrameTimes(String)
	public var errorDescription: String? {
		switch self {
		case .unplayable(let name): "Unable to play \(name). The video may be unsupported or damaged."
		case .noVideo(let name): "\(name) has no video track."
		case .noFrameTimes(let name): "The frame times of \(name) couldn't be read, so its frames can't be marked. If it's a screen recording or an edit, export it again (QuickTime Player: File › Export As)."
		}
	}
}

/// One video, played and stepped with AVFoundation.
///
/// Every frame shown while paused is the result of an exact seek (zero tolerance either side)
/// to the middle of a frame in the file's own frame table, so the picture is always the frame
/// Airtime records, including variable frame rate and slow-motion pre-rolls.
///
/// Steps and scrubs never queue up: while a seek is decoding, new requests only replace its
/// successor ("chase" seeking, as in Apple's QA1820), so holding a step key or dragging the
/// timeline always lands on the latest target without a backlog.
///
/// Times outside this class are canonical media time, the timeline the web app stores marks on.
/// AVFoundation keeps the gap before a partial-frame edit's first complete frame (as Safari
/// does), so native time = canonical time + `editGap`.
@MainActor @Observable
public final class VideoPlayer {
	/// The largest move, in frames, made by stepping rather than seeking.
	let maxStep = 12
	public let player = AVPlayer()
	public private(set) var info: VideoInfo?
	/// The frame on screen, or being sought to. Steps move from here.
	public private(set) var frame = 0
	/// The frame the last finished seek presented; differs from `frame` while a seek decodes.
	public private(set) var presentedFrame = 0
	/// Canonical media time of the playhead, updated during playback.
	public private(set) var time = 0.0
	public private(set) var isPlaying = false
	public private(set) var isSeeking = false
	/// Playback speed: a viewing aid only.
	public var speed: Float = 1 {
		didSet { if isPlaying { player.rate = speed } }
	}
	public var volume: Float = 1 { didSet { player.volume = volume } }
	public var isMuted = false { didSet { player.isMuted = isMuted } }

	/// Full-resolution hardware-decoded frame shown zero-copy over `AVPlayerLayer` during
	/// drags and jumps while AVPlayer's exact seek settles. Nil once the real frame is on screen.
	public private(set) var previewFrame: PreviewFrame?
	/// Display-oriented CGImage of `previewFrame` (rendered on demand for diagnostics/tests).
	public var preview: CGImage? { previewFrame?.cgImage() }
	public private(set) var frameDecoder: FrameDecoder?
	@ObservationIgnored private var previewClear: Task<Void, Never>?
	@ObservationIgnored private var deferredScrubFrame: Int?
	@ObservationIgnored private var deferredScrubTask: Task<Void, Never>?

	/// Frame and time readback for the decoded-frame checker.
	public private(set) var videoOutput: AVPlayerItemVideoOutput?

	@ObservationIgnored private var timeObserver: Any?
	@ObservationIgnored private var endObserver: NSObjectProtocol?
	@ObservationIgnored private var seekInFlight = false
	@ObservationIgnored private var pendingFrame: Int?
	@ObservationIgnored private var seekWaiters: [CheckedContinuation<Void, Never>] = []
	/// Frames that must be shown before any later target, in order (a mark's frame), with who
	/// is waiting for each.
	@ObservationIgnored private var stops: [(token: Int, frame: Int)] = []
	@ObservationIgnored private var stopWaiters: [Int: CheckedContinuation<Bool, Never>] = [:]
	@ObservationIgnored private var stopResults: [Int: Bool] = [:]
	@ObservationIgnored private var stopCount = 0
	/// Called as each frame is presented, before the next move starts (for frame-check).
	@ObservationIgnored public var onPresent: ((Int) -> Void)?
	@ObservationIgnored private var generation = 0

	public init() {
		player.actionAtItemEnd = .pause
		player.automaticallyWaitsToMinimizeStalling = false
		// Exact seeks are what stepping is for; nothing should snap them to keyframes.
		player.preventsDisplaySleepDuringVideoPlayback = true
	}

	public var timing: Timing? { info?.timing }
	public var lastFrame: Int { info.map { $0.timing.lastFrame(duration: $0.duration) } ?? 0 }

	// MARK: Opening

	public func open(_ url: URL, readback: Bool = false) async throws -> VideoInfo {
		close()
		generation += 1
		let generation = self.generation
		// Parse `moov` off MainActor in one pass (timing + track sample index) in parallel
		// with AVURLAsset metadata loading.
		let parsedTask = Task.detached { () -> (timing: VideoTiming, index: VideoTrackIndex?)? in
			guard let moov = VideoTiming.readMoov(url) else { return nil }
			return VideoTrackIndex.parseTimingAndTrack(moov: moov)
		}
		let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
		let name = url.lastPathComponent
		guard try await asset.load(.isPlayable) else { throw OpenError.unplayable(name) }
		guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw OpenError.noVideo(name) }
		let (natural, transform, nominal) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
		let duration = try await asset.load(.duration).seconds
		let hasAudio = !(try await asset.loadTracks(withMediaType: .audio)).isEmpty
		var creationDate: Date?
		if let item = try? await asset.load(.creationDate) { creationDate = try? await item.load(.dateValue) }
		let rect = CGRect(origin: .zero, size: natural).applying(transform)
		let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .typeIdentifierKey])

		_ = nominal
		// The file's own sample tables, or no marking: Airtime won't guess frame times. That
		// includes fragmented MP4s, where AVFoundation's seeks themselves were seen to show
		// the wrong picture (frame-check --as on remuxed fixtures).
		guard let parsedResult = await parsedTask.value else {
			throw OpenError.noFrameTimes(name)
		}
		let parsed = parsedResult.timing
		let timing = parsed.timing
		let source = FrameRateSource.container
		guard generation == self.generation else { throw CancellationError() }

		let item = AVPlayerItem(asset: asset)
		if readback {
			let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
			item.add(output)
			videoOutput = output
		}
		player.replaceCurrentItem(with: item)
		player.volume = volume
		player.isMuted = isMuted
		info = VideoInfo(
			url: url, timing: timing, frameRateSource: source, variableFrameRate: parsed.analysis.variableFrameRate,
			duration: duration.isFinite ? duration : 0, displaySize: CGSize(width: abs(rect.width), height: abs(rect.height)),
			fileSize: Double(values?.fileSize ?? 0), lastModified: values?.contentModificationDate ?? Date(),
			creationDate: creationDate, mimeType: mimeType(url), hasAudio: hasAudio)
		observe()
		let displaySize = CGSize(width: abs(rect.width), height: abs(rect.height))
		if let trackIndex = parsedResult.index,
			let decoder = await FrameDecoder.open(url: url, track: track, index: trackIndex, transform: transform, displaySize: displaySize),
			generation == self.generation
		{
			decoder.setHandlers(
				onFrame: { [weak self] decoded in
					Task { @MainActor [weak self] in
						self?.receivePreview(decoded, generation: generation)
					}
				},
				onUnsupported: { [weak self] in
					Task { @MainActor [weak self] in
						guard let self, self.generation == generation else { return }
						self.frameDecoder = nil
						self.previewFrame = nil
						self.commitDeferredScrub()
					}
				}
			)
			frameDecoder = decoder
		}
		guard generation == self.generation else { throw CancellationError() }
		let opened = info!
		while item.status == .unknown, generation == self.generation { try await Task.sleep(for: .milliseconds(5)) }
		guard generation == self.generation else { throw CancellationError() }
		if item.status == .failed { throw OpenError.unplayable(name) }
		frame = 0
		presentedFrame = -1
		await seek(toFrame: 0)
		guard generation == self.generation else { throw CancellationError() }
		return opened
	}

	public func close() {
		generation += 1
		pause()
		if let timeObserver { player.removeTimeObserver(timeObserver) }
		if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
		timeObserver = nil
		endObserver = nil
		player.replaceCurrentItem(with: nil)
		info = nil
		videoOutput = nil
		deferredScrubTask?.cancel()
		deferredScrubTask = nil
		deferredScrubFrame = nil
		frameDecoder?.close()
		frameDecoder = nil
		previewClear?.cancel()
		previewFrame = nil
		pendingFrame = nil
		seekInFlight = false
		isSeeking = false
		let waiters = seekWaiters
		seekWaiters = []
		for waiter in waiters { waiter.resume() }
		resumeStops(nil)
		frame = 0
		presentedFrame = 0
		time = 0
	}

	/// Makes `target` a stop: it's shown before anything asked for after it, so a mark's frame
	/// is always one the athlete saw, even when more steps follow before the decoder catches
	/// up. Registered at once, when the mark is asked for; `waitForStop` then waits for it.
	public func addStop(_ target: Int) -> Int {
		let deferred = deferredScrubFrame
		cancelDeferredScrub()
		if let deferred {
			pendingFrame = deferred != target ? deferred : nil
		}
		stopCount += 1
		let token = stopCount
		if info == nil {
			stopResults[token] = false
		} else if presentedFrame == target, !seekInFlight, pendingFrame == nil, stops.isEmpty {
			stopResults[token] = true
		} else {
			stops.append((token, target))
			if !seekInFlight { requestSeek(target) }
		}
		return token
	}

	/// True once the stop's frame has been presented; false if the video closed first.
	public func waitForStop(_ token: Int) async -> Bool {
		if let result = stopResults.removeValue(forKey: token) { return result }
		return await withCheckedContinuation { stopWaiters[token] = $0 }
	}

	public func present(_ target: Int) async -> Bool { await waitForStop(addStop(target)) }

	/// Settles the stops at the front of the queue that are on `frame` (in order: a later stop on
	/// the same frame waits for the ones before it), or every stop when nil (closing).
	private func resumeStops(_ frame: Int?) {
		let count = frame.map { f in stops.prefix { $0.frame == f }.count } ?? stops.count
		let done = Array(stops.prefix(count))
		stops.removeFirst(count)
		for stop in done {
			if let waiter = stopWaiters.removeValue(forKey: stop.token) { waiter.resume(returning: frame != nil) } else { stopResults[stop.token] = frame != nil }
		}
		if frame == nil {
			for (_, waiter) in stopWaiters { waiter.resume(returning: false) }
			stopWaiters = [:]
		}
	}

	private func observe() {
		// 30 a second (of media time) is plenty for what watches these during playback. Views
		// that move with the picture follow `liveTime` on the display's own clock instead, and
		// pausing or stepping reads AVFoundation's time directly, so nothing here limits accuracy.
		let interval = CMTime(value: 1, timescale: 30)
		timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] native in
			MainActor.assumeIsolated {
				guard let self, self.isPlaying, let timing = self.timing else { return }
				self.time = self.canonical(native.seconds)
				// Assigned only on a change: each assignment notifies every observer.
				let frame = timing.frame(at: self.time)
				if frame != self.frame { self.frame = frame }
				if frame != self.presentedFrame { self.presentedFrame = frame }
			}
		}
		endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.finishPlaying() }
		}
	}

	private func canonical(_ native: Double) -> Double { native - (info?.timing.editGap ?? 0) }
	private func native(_ canonical: Double) -> Double { canonical + (info?.timing.editGap ?? 0) }

	// MARK: Playback

	/// Bumped by every play and pause, so a play still waiting on a seek can be called off.
	@ObservationIgnored private var playRequest = 0
	/// A play waiting for the latest seek before it starts.
	public private(set) var playPending = false

	public func play() {
		guard info != nil, !isPlaying, !playPending else { return }
		commitDeferredScrub()
		playRequest += 1
		let request = playRequest
		playPending = true
		Task {
			// Start from the latest target the playhead was asked for, on its real picture.
			await settled()
			if frame >= lastFrame, request == playRequest { await seek(toFrame: 0) }
			guard request == playRequest else { return }
			playPending = false
			guard info != nil, !isPlaying else { return }
			startPlaying()
		}
	}

	private func startPlaying() {
		cancelDeferredScrub()
		previewClear?.cancel()
		previewFrame = nil
		frameDecoder?.releaseFrames()
		isPlaying = true
		player.rate = speed
	}

	public func pause() {
		playRequest += 1
		playPending = false
		guard isPlaying else { return }
		isPlaying = false
		player.pause()
		snapToFrame()
	}

	public func togglePlay() { isPlaying || playPending ? pause() : play() }

	private func finishPlaying() {
		isPlaying = false
		player.pause()
		Task { await seek(toFrame: lastFrame) }
	}

	/// After a pause the playhead sits somewhere inside a frame; settle on that frame's middle so
	/// the readout, the picture and a mark placed now agree.
	private func snapToFrame() {
		guard let timing else { return }
		let now = canonical(player.currentTime().seconds)
		frame = timing.clamp(timing.frame(at: now), duration: info?.duration ?? .infinity)
		requestSeek(frame)
	}

	// MARK: Stepping and seeking

	public func step(_ count: Int) {
		guard info != nil else { return }
		cancelDeferredScrub()
		if isPlaying {
			isPlaying = false
			player.pause()
			if let timing { frame = timing.frame(at: canonical(player.currentTime().seconds)) }
		}
		frame = max(0, min(lastFrame, frame + count))
		if abs(count) > maxStep || seekInFlight {
			requestPreview(frame)
		} else if stops.isEmpty, let hit = frameDecoder?.cachedFrame(frame) {
			previewClear?.cancel()
			previewFrame = hit
		}
		requestSeek(frame)
	}

	/// Shows frame `target` exactly. Returns once it, or a later target, is presented.
	public func seek(toFrame target: Int) async {
		guard info != nil else { return }
		cancelDeferredScrub()
		if isPlaying {
			isPlaying = false
			player.pause()
		}
		frame = max(0, min(lastFrame, target))
		if abs(frame - presentedFrame) > maxStep || seekInFlight, frame != presentedFrame, stops.isEmpty,
			let hit = frameDecoder?.cachedFrame(frame)
		{
			previewClear?.cancel()
			previewFrame = hit
		}
		requestSeek(frame)
		await settled()
	}

	/// Moves to the frame at canonical `time`, for scrubbing.
	public func scrub(to time: Double) {
		guard let timing, let info else { return }
		if isPlaying {
			isPlaying = false
			player.pause()
		}
		let target = timing.clamp(timing.frame(at: time), duration: info.duration)
		if target == frame && (presentedFrame == target || seekInFlight || deferredScrubFrame == target) {
			return
		}
		frame = target
		requestPreview(target)
		if frameDecoder != nil {
			scheduleDeferredScrub(target)
		} else {
			requestSeek(target)
		}
	}

	/// Commits any deferred scrub seek to AVPlayer immediately (called when a drag ends).
	public func endScrub() {
		commitDeferredScrub()
	}

	private func scheduleDeferredScrub(_ target: Int) {
		deferredScrubFrame = target
		deferredScrubTask?.cancel()
		let generation = self.generation
		deferredScrubTask = Task { @MainActor [weak self] in
			try? await Task.sleep(for: .milliseconds(80))
			guard !Task.isCancelled, let self, self.generation == generation else { return }
			self.commitDeferredScrub()
		}
	}

	private func cancelDeferredScrub() {
		deferredScrubTask?.cancel()
		deferredScrubTask = nil
		deferredScrubFrame = nil
	}

	private func commitDeferredScrub() {
		guard let target = deferredScrubFrame else { return }
		cancelDeferredScrub()
		requestSeek(target)
	}

	/// Requests an instant hardware-decoded preview frame from `FrameDecoder`.
	private func requestPreview(_ target: Int) {
		guard let decoder = frameDecoder, stops.isEmpty else { return }
		if target == presentedFrame, !seekInFlight, deferredScrubFrame == nil {
			previewClear?.cancel()
			previewFrame = nil
			decoder.cancelPending()
			return
		}
		let onScreenDist = previewFrame.map { abs($0.frame - target) }
			?? (presentedFrame >= 0 ? abs(presentedFrame - target) : Int.max)
		if let immediate = decoder.request(target, within: onScreenDist) {
			guard abs(immediate.frame - target) <= onScreenDist else { return }
			previewClear?.cancel()
			previewFrame = immediate
		}
	}

	private func receivePreview(_ decoded: PreviewFrame, generation: Int) {
		guard generation == self.generation, !isPlaying, stops.isEmpty else { return }
		if presentedFrame == frame, !seekInFlight, deferredScrubFrame == nil { return }
		let onScreenDist = previewFrame.map { abs($0.frame - frame) }
			?? (presentedFrame >= 0 ? abs(presentedFrame - frame) : Int.max)
		guard abs(decoded.frame - frame) <= onScreenDist else { return }
		previewClear?.cancel()
		previewFrame = decoded
	}

	/// Resolves when no seek is in flight or pending.
	public func settled() async {
		commitDeferredScrub()
		if !seekInFlight && pendingFrame == nil { return }
		await withCheckedContinuation { seekWaiters.append($0) }
	}

	/// Shows `target`. Small moves from the presented frame use AVFoundation's own frame
	/// stepping, which keeps recently decoded frames: stepping back through long-GOP HEVC takes
	/// ~1 ms instead of decoding from the previous keyframe (~60–90 ms). Anything else, and any
	/// step that doesn't land exactly on `target`, is an exact seek.
	private func requestSeek(_ target: Int, allowStep: Bool = true) {
		if seekInFlight {
			pendingFrame = target
			return
		}
		guard let timing, let info, let item = player.currentItem else { return }
		seekInFlight = true
		isSeeking = true
		let generation = self.generation
		let delta = target - presentedFrame
		if allowStep, presentedFrame >= 0, delta < 0, -delta <= maxStep,
			item.canStepBackward
		{
			let before = item.currentTime()
			item.step(byCount: delta)
			Task { @MainActor in
				await Self.timeChange(of: item, from: before, timeout: 0.25)
				guard generation == self.generation else { return }
				let landed = timing.frame(at: self.canonical(item.currentTime().seconds))
				self.seekInFlight = false
				if landed == target {
					self.finishMove(target, finished: true, timing: timing)
				} else {
					// The step landed elsewhere (or not at all): settle it with an exact seek.
					self.presentedFrame = landed
					if self.pendingFrame == nil { self.pendingFrame = target }
					self.drainPending(after: landed, finished: false)
				}
			}
			return
		}
		let at = native(timing.seekTime(ofFrame: target, duration: info.duration))
		let time = CMTime(seconds: at, preferredTimescale: 600_000)
		player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
			Task { @MainActor in
				guard let self, generation == self.generation else { return }
				self.seekInFlight = false
				self.finishMove(target, finished: finished, timing: timing)
			}
		}
	}

	/// Resolves once `item`'s time is no longer `before`, or after `timeout`. Waits on the
	/// timebase's time-jumped notification, which a step posts, rather than polling: polling
	/// every 250 µs cost more main-thread time than the step itself.
	private static func timeChange(of item: AVPlayerItem, from before: CMTime, timeout: Double) async {
		guard item.currentTime() == before else { return }
		guard let timebase = item.timebase else {
			let deadline = Date().addingTimeInterval(timeout)
			while item.currentTime() == before, Date() < deadline { try? await Task.sleep(for: .microseconds(250)) }
			return
		}
		let wait = TimeChangeWait()
		await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
			wait.continuation = continuation
			wait.token = NotificationCenter.default.addObserver(
				forName: Notification.Name(kCMTimebaseNotification_TimeJumped as String), object: timebase, queue: .main
			) { _ in
				MainActor.assumeIsolated { if item.currentTime() != before { wait.finish() } }
			}
			wait.timer = Task { @MainActor in
				try? await Task.sleep(for: .seconds(timeout))
				wait.finish()
			}
			// It may have landed before the observer was added.
			if item.currentTime() != before { wait.finish() }
		}
	}

	private func finishMove(_ target: Int, finished: Bool, timing: Timing) {
		if finished {
			presentedFrame = target
			time = timing.startTime(ofFrame: target)
			// Whatever covers the video shows the frame just presented, never another: a stop is
			// a frame the athlete must see, and the final target's preview is held a moment
			// (below) only as a picture of that same frame.
			if previewFrame != nil {
				previewClear?.cancel()
				if let exact = frameDecoder?.cachedFrame(target) {
					previewFrame = exact
				} else if previewFrame?.frame != target {
					// Never cover a presented frame with a different frame's preview.
					previewFrame = nil
				}
			}
			onPresent?(target)
			resumeStops(target)
			if target == frame, previewFrame != nil, deferredScrubFrame == nil {
				// The layer paints the sought frame on its next refresh or two; keep the
				// preview up until then so nothing older flashes between them.
				previewClear?.cancel()
				previewClear = Task { @MainActor in
					try? await Task.sleep(for: .milliseconds(34))
					if !Task.isCancelled, self.presentedFrame == self.frame, self.deferredScrubFrame == nil {
						self.previewFrame = nil
						if self.frameDecoder?.cachedFrame(self.frame) == nil {
							self.frameDecoder?.cancelPending()
						}
					}
				}
			}
		}
		drainPending(after: target, finished: finished)
	}

	private func drainPending(after target: Int, finished: Bool) {
		// A stop goes before the latest target; the latest stays pending behind it.
		if let stop = stops.first?.frame {
			if pendingFrame == nil { pendingFrame = frame }
			// A preview of a later target mustn't cover the stop while it's shown.
			if previewFrame != nil {
				previewClear?.cancel()
				previewFrame = frameDecoder?.cachedFrame(stop)
			}
			requestSeek(stop, allowStep: finished)
			return
		}
		if let next = pendingFrame {
			pendingFrame = nil
			if next != target || !finished {
				requestSeek(next, allowStep: finished)
				return
			}
		}
		isSeeking = false
		let waiters = seekWaiters
		seekWaiters = []
		for waiter in waiters { waiter.resume() }
	}

	/// The playhead's canonical time now: AVFoundation's clock while playing, otherwise the start
	/// of the frame on screen or being sought to. For views that follow playback on the
	/// display's clock; read it outside observation tracking.
	public var liveTime: Double {
		guard let timing else { return 0 }
		return isPlaying ? canonical(player.currentTime().seconds) : timing.startTime(ofFrame: frame)
	}

	/// The frame at `liveTime`.
	public var liveFrame: Int {
		guard isPlaying, let timing, let info else { return frame }
		return timing.clamp(timing.frame(at: liveTime), duration: info.duration)
	}

	/// The canonical start time of the frame on screen: where a mark placed now goes.
	public var frameStartTime: Double { timing?.startTime(ofFrame: frame) ?? 0 }
}

@MainActor
private final class TimeChangeWait {
	var continuation: CheckedContinuation<Void, Never>?
	var token: NSObjectProtocol?
	var timer: Task<Void, Never>?

	func finish() {
		guard let continuation else { return }
		self.continuation = nil
		if let token { NotificationCenter.default.removeObserver(token) }
		timer?.cancel()
		continuation.resume()
	}
}

private func mimeType(_ url: URL) -> String {
	switch url.pathExtension.lowercased() {
	case "mov", "qt": "video/quicktime"
	case "m4v": "video/x-m4v"
	case "3gp": "video/3gpp"
	default: "video/mp4"
	}
}
