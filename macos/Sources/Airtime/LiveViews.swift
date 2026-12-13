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

@MainActor
private func playheadTime(_ player: VideoPlayer, _ timing: Timing) -> Double {
	player.isPlaying ? player.time : timing.startTime(ofFrame: player.frame)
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
	private var watcher: Watcher?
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
		watcher?.cancel()
		watcher = Watcher { [weak self] in
			guard let self, let player = self.player else { return }
			self.fraction = playheadTime(player, self.timing) / self.duration
			self.place()
		}
	}

	func stop() { watcher?.cancel() }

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
	let text: @MainActor (VideoPlayer) -> String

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
	private var watcher: Watcher?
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

	func watch(_ player: VideoPlayer, _ make: @escaping @MainActor (VideoPlayer) -> String) {
		guard self.player !== player else { return }
		self.player = player
		watcher?.cancel()
		watcher = Watcher { [weak self] in
			guard let self, let player = self.player else { return }
			let next = make(player)
			if next != self.text {
				self.text = next
				self.needsDisplay = true
				self.setAccessibilityValue(next)
			}
		}
	}

	func stop() { watcher?.cancel() }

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
