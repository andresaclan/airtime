import AirtimeKit
import AirtimePlayer
import AppKit
import Observation
import SwiftUI

// Views that follow the playhead. They change up to 240 times a second while a clip plays, so
// they update their layers directly when the player changes instead of going through a
// SwiftUI view update and layout pass each time.

/// Runs `body` now and again whenever something it read from an @Observable changes.
@MainActor
final class Watcher {
	private var active = true
	private let body: @MainActor () -> Void

	init(_ body: @escaping @MainActor () -> Void) {
		self.body = body
		run()
	}

	private func run() {
		guard active else { return }
		withObservationTracking { body() } onChange: { [weak self] in
			// Called before the change lands; read it once it has.
			Task { @MainActor in self?.run() }
		}
	}

	func cancel() { active = false }
}

/// Keeps a view in step with the playhead. While paused it follows the player's frame as it
/// changes. While playing it follows a display link that reads AVFoundation's clock directly,
/// so playback notifies nothing and costs one cheap callback per screen refresh.
@MainActor
final class Follower {
	/// Whose follower this is; once it's gone, so is the follower.
	fileprivate weak var owner: AnyObject?
	fileprivate weak var view: NSView?
	fileprivate let update: @MainActor (_ playing: Bool) -> Void
	private let hub: PlayheadHub

	/// `view` hosts the display link; pass nil when the owner isn't a view.
	init(owner: AnyObject, view: NSView?, player: VideoPlayer, update: @escaping @MainActor (_ playing: Bool) -> Void) {
		self.owner = owner
		self.view = view
		self.update = update
		hub = PlayheadHub.shared(for: player)
		hub.add(self)
	}

	func cancel() { hub.remove(self) }
}

/// One per player: a single observation and a single display link for every follower, so a
/// frame step wakes everything that shows the playhead in one pass.
@MainActor
private final class PlayheadHub: NSObject {
	private static var hubs: [ObjectIdentifier: PlayheadHub] = [:]

	static func shared(for player: VideoPlayer) -> PlayheadHub {
		if let hub = hubs[ObjectIdentifier(player)] { return hub }
		let hub = PlayheadHub(player: player)
		hubs[ObjectIdentifier(player)] = hub
		return hub
	}

	private let player: VideoPlayer
	private var followers: [Follower] = []
	private var watcher: Watcher?
	private var link: CADisplayLink?

	private init(player: VideoPlayer) {
		self.player = player
		super.init()
	}

	func add(_ follower: Follower) {
		followers.append(follower)
		if watcher == nil {
			watcher = Watcher { [weak self] in self?.changed() }
		} else {
			follower.update(player.isPlaying)
		}
	}

	func remove(_ follower: Follower) {
		followers.removeAll { $0 === follower }
		guard followers.isEmpty else { return }
		watcher?.cancel()
		watcher = nil
		stopLink()
		Self.hubs[ObjectIdentifier(player)] = nil
	}

	private func changed() {
		followers.removeAll { $0.owner == nil }
		if player.isPlaying {
			// Tracks only isPlaying: playback's own changes don't wake this.
			startLink()
		} else {
			stopLink()
			_ = player.frame
			for follower in followers { follower.update(false) }
		}
	}

	private func startLink() {
		guard link == nil, let view = followers.lazy.compactMap(\.view).first(where: { $0.window != nil }) ?? followers.lazy.compactMap(\.view).first else { return }
		let link = view.displayLink(target: self, selector: #selector(tick))
		link.add(to: .main, forMode: .common)
		self.link = link
		tick()
	}

	private func stopLink() {
		link?.invalidate()
		link = nil
	}

	@objc private func tick() {
		let playing = player.isPlaying
		for follower in followers { follower.update(playing) }
	}
}

// MARK: - Playhead

/// The timeline's filled track and capsule knob.
struct PlayheadLayer: NSViewRepresentable {
	enum Part { case progress, knob }
	var part: Part
	let player: VideoPlayer
	let timing: Timing
	let duration: Double
	var increasedContrast: Bool

	func makeNSView(context: Context) -> PlayheadView {
		let view = PlayheadView(part: part)
		view.configure(player: player, timing: timing, duration: duration)
		return view
	}

	func updateNSView(_ view: PlayheadView, context: Context) {
		view.increasedContrast = increasedContrast
		view.configure(player: player, timing: timing, duration: duration)
	}

	static func dismantleNSView(_ view: PlayheadView, coordinator: ()) { view.stop() }
}

final class PlayheadView: NSView {
	private let progress = CALayer()
	private let knob = CALayer()
	private var follower: Follower?
	private var player: VideoPlayer?
	private var timing = Timing(fps: 30)
	private var duration = 1.0
	private var fraction = 0.0
	var increasedContrast = false {
		didSet { if increasedContrast != oldValue { applyColors() } }
	}

	init(part: PlayheadLayer.Part) {
		super.init(frame: .zero)
		wantsLayer = true
		layer?.addSublayer(part == .progress ? progress : knob)
		progress.cornerRadius = 3
		knob.cornerRadius = 3.5
		knob.borderWidth = 0.5
		knob.shadowOpacity = 0.3
		knob.shadowRadius = 2
		knob.shadowOffset = CGSize(width: 0, height: -1)
		let none: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "backgroundColor": NSNull()]
		progress.actions = none
		knob.actions = none
		applyColors()
	}

	required init?(coder: NSCoder) { fatalError() }

	override var isFlipped: Bool { true }
	override func hitTest(_ point: NSPoint) -> NSView? { nil }

	func configure(player: VideoPlayer, timing: Timing, duration: Double) {
		self.timing = timing
		self.duration = max(duration, 0.001)
		guard self.player !== player else { return place() }
		self.player = player
		follower?.cancel()
		follower = Follower(owner: self, view: self, player: player) { [weak self] _ in
			guard let self, let player = self.player else { return }
			let fraction = player.liveTime / self.duration
			guard fraction != self.fraction else { return }
			self.fraction = fraction
			self.place()
		}
	}

	func stop() { follower?.cancel() }

	override func layout() {
		super.layout()
		place()
	}

	override func viewDidChangeEffectiveAppearance() {
		super.viewDidChangeEffectiveAppearance()
		applyColors()
	}

	private func place() {
		let x = CGFloat(min(max(fraction, 0), 1)) * bounds.width
		CATransaction.begin()
		CATransaction.setDisableActions(true)
		progress.frame = CGRect(x: 0, y: 9, width: max(0, x), height: 6)
		knob.frame = CGRect(x: x - 3.5, y: 2, width: 7, height: 20)
		CATransaction.commit()
	}

	private func applyColors() {
		effectiveAppearance.performAsCurrentDrawingAppearance {
			progress.backgroundColor = NSColor.labelColor.withAlphaComponent(increasedContrast ? 0.75 : 0.32).cgColor
			knob.backgroundColor = NSColor.white.cgColor
			knob.borderColor = NSColor.black.withAlphaComponent(0.18).cgColor
			knob.shadowColor = NSColor.black.cgColor
		}
	}
}

// MARK: - Text

/// A line of text that follows the playhead, drawn without relaying out what's around it. Its
/// size comes from `template`, so give it the widest text it will show.
struct LiveText: NSViewRepresentable {
	let player: VideoPlayer
	var template: String
	var secondary = false
	var size: CGFloat = NSFont.systemFontSize
	/// The text for a frame.
	let text: @MainActor (Int) -> String

	func makeNSView(context: Context) -> LiveTextView {
		let view = LiveTextView()
		update(view)
		return view
	}

	func updateNSView(_ view: LiveTextView, context: Context) { update(view) }

	// Always the template's size: the text changing never relays out the bar.
	func sizeThatFits(_ proposal: ProposedViewSize, nsView: LiveTextView, context: Context) -> CGSize? {
		nsView.intrinsicContentSize
	}

	static func dismantleNSView(_ view: LiveTextView, coordinator: ()) { view.stop() }

	private func update(_ view: LiveTextView) {
		view.style(template: template, secondary: secondary, size: size)
		view.watch(player, text)
	}
}

final class LiveTextView: NSView {
	private var follower: Follower?
	/// While playing, text redraws at most this often: faster than this can't be read anyway.
	private let playingInterval = 1.0 / 30
	private var lastDraw = 0.0
	private var player: VideoPlayer?
	private var text = ""
	private var font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
	private var secondary = false
	private var templateSize = NSSize.zero

	override var isFlipped: Bool { true }
	override var intrinsicContentSize: NSSize { templateSize }
	override func hitTest(_ point: NSPoint) -> NSView? { nil }

	func style(template: String, secondary: Bool, size: CGFloat) {
		let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
		let measured = (template as NSString).size(withAttributes: [.font: font])
		let next = NSSize(width: ceil(measured.width) + 1, height: ceil(measured.height))
		self.font = font
		self.secondary = secondary
		if next != templateSize {
			templateSize = next
			invalidateIntrinsicContentSize()
		}
		needsDisplay = true
	}

	func watch(_ player: VideoPlayer, _ make: @escaping @MainActor (Int) -> String) {
		guard self.player !== player else { return }
		self.player = player
		follower?.cancel()
		follower = Follower(owner: self, view: self, player: player) { [weak self] playing in
			guard let self, let player = self.player else { return }
			let now = CACurrentMediaTime()
			if playing, now - self.lastDraw < self.playingInterval { return }
			let next = make(player.liveFrame)
			if next != self.text {
				self.lastDraw = now
				self.text = next
				self.needsDisplay = true
				self.setAccessibilityValue(next)
			}
		}
	}

	func stop() { follower?.cancel() }

	override func isAccessibilityElement() -> Bool { true }
	override func accessibilityRole() -> NSAccessibility.Role? { .staticText }

	override func draw(_ dirtyRect: NSRect) {
		let color: NSColor = secondary ? .secondaryLabelColor : .labelColor
		let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
		let size = (text as NSString).size(withAttributes: attributes)
		// Right-aligned, as the bar lays these out against its trailing edge.
		(text as NSString).draw(at: NSPoint(x: bounds.width - size.width, y: (bounds.height - size.height) / 2), withAttributes: attributes)
	}
}
