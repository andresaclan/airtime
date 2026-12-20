import AirtimeKit
import AirtimePlayer
import SwiftUI

// MARK: - Timeline

/// The scrub bar: a drag scrubs (exact frame, chased), marks sit on it as pins that can be
/// dragged to another frame, and seconds are ticked underneath.
///
/// Only `Playhead` reads the player's frame and time. The track, ticks, flights and pins
/// redraw when the marks change, not on every frame of playback.
struct TimelineView: View {
	@Environment(\.colorSchemeContrast) private var contrast
	let workspace: Workspace
	/// What the drag in progress is doing: scrubbing, or moving a pin (a click on a pin that
	/// doesn't move goes to its mark).
	private enum Drag: Equatable { case scrub, pin(Mark, moved: Bool) }
	@State private var drag: Drag?
	@State private var dragFrame: Int?

	private var duration: Double { max(workspace.info.duration, 0.001) }

	var body: some View {
		let flights = workspace.analysis.intervals.filter { $0.kind == .flight }
		let marks = workspace.sortedMarks
		let timing = workspace.timing
		let duration = duration
		let draggingId: String? = if case .pin(let mark, true) = drag { mark.id } else { nil }
		GeometryReader { geo in
			let width = geo.size.width
			let x = { (t: Double) -> CGFloat in CGFloat(t / duration) * width }
			// A fixed set of children: nothing here is added or removed as the playhead moves,
			// so crossing a mark never relays out the bar.
			ZStack(alignment: .topLeading) {
				Canvas { context, size in
					let track = CGRect(x: 0, y: 9, width: size.width, height: 6)
					context.fill(Path(roundedRect: track, cornerRadius: 3), with: .color(Theme.fg.opacity(contrast == .increased ? 0.35 : 0.17)))
				}
				PlayheadLayer(part: .progress, player: workspace.player, timing: timing, duration: duration,
					increasedContrast: contrast == .increased)
				Canvas { context, size in
					// Flights as brighter spans.
					for interval in flights {
						let a = x(interval.from.time), b = x(interval.to.time)
						context.fill(Path(CGRect(x: a, y: 9, width: max(1, b - a), height: 6)), with: .color(Color.blue))
					}
					let step = tickStep(width: size.width)
					var t = step
					while t < duration {
						let px = x(t)
						context.fill(Path(CGRect(x: px, y: 17, width: 1, height: 4)), with: .color(Theme.fg.opacity(0.25)))
						let label = step >= 1 ? "\(Int(t))s" : String(format: step == 0.25 ? "%.2fs" : "%.1fs", t)
						context.draw(Text(label).font(.system(size: 10)).foregroundStyle(Theme.fgMuted), at: CGPoint(x: px, y: 28))
						t += step
					}
					// Pins, drawn rather than one view each: 60 pin views made every layout of
					// the bar walk 60 children.
					for mark in marks {
						let frame = draggingId == mark.id ? (dragFrame ?? timing.frame(ofMarkTime: mark.time)) : timing.frame(ofMarkTime: mark.time)
						drawPin(mark.type, at: x(timing.startTime(ofFrame: frame)), current: false, in: &context)
					}
				}
				.allowsHitTesting(false)
				CurrentPin(workspace: workspace, x: x, hidden: draggingId != nil)
				PlayheadLayer(part: .knob, player: workspace.player, timing: timing, duration: duration,
					increasedContrast: contrast == .increased)
			}
			.contentShape(Rectangle())
			.gesture(
				DragGesture(minimumDistance: 0)
					.onChanged { value in
						let t = Double(max(0, min(width, value.location.x)) / width) * duration
						if drag == nil {
							// A press on a pin picks it up; anywhere else scrubs.
							let hit = value.startLocation.y < 20
								? marks.min { abs(x($0.time) - value.startLocation.x) < abs(x($1.time) - value.startLocation.x) }
									.flatMap { abs(x($0.time) - value.startLocation.x) <= 7 ? $0 : nil }
								: nil
							drag = hit.map { .pin($0, moved: false) } ?? .scrub
						}
						switch drag {
						case .pin(let mark, let moved):
							guard moved || abs(value.translation.width) >= 2 else { return }
							if !moved { drag = .pin(mark, moved: true) }
							let f = timing.clamp(timing.frame(at: t), duration: duration)
							if !workspace.frameTaken(f, except: mark.id) {
								dragFrame = f
								workspace.player.scrub(to: timing.startTime(ofFrame: f))
							}
						default:
							workspace.player.scrub(to: t)
						}
					}
					.onEnded { _ in
						if case .pin(let mark, let moved) = drag {
							if moved, let f = dragFrame { workspace.move(mark, toFrame: f) } else if !moved { workspace.seek(to: mark) }
						}
						workspace.player.endScrub()
						drag = nil
						dragFrame = nil
					}
			)
			.accessibilityHidden(true)
			.overlay { TimelineAccessibility(player: workspace.player) }
		}
	}

	private func tickStep(width: CGFloat) -> Double {
		for step in [0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300] where width / CGFloat(duration / step) >= 60 {
			return step
		}
		return 600
	}
}

/// The timeline as VoiceOver sees it. Kept apart because its value follows the playhead; it
/// only reads the playhead while VoiceOver is on, so playback doesn't redraw it otherwise.
private struct TimelineAccessibility: View {
	let player: VideoPlayer

	var body: some View {
		Color.clear
			.allowsHitTesting(false)
			.accessibilityElement()
			.accessibilityLabel("Video timeline")
			.accessibilityValue(NSWorkspace.shared.isVoiceOverEnabled ? formatClock(player.time) : "")
			.accessibilityAdjustableAction { player.step($0 == .increment ? 1 : -1) }
	}
}

/// The mark under the playhead, drawn larger over its pin. Its own view, always present, so
/// landing on or leaving a mark redraws this alone.
private struct CurrentPin: View {
	let workspace: Workspace
	let x: (Double) -> CGFloat
	var hidden: Bool

	var body: some View {
		let mark = workspace.markOnFrame
		Pin(type: mark?.type ?? .takeoff, current: true)
			.position(x: mark.map { x(workspace.timing.startTime(ofFrame: workspace.timing.frame(ofMarkTime: $0.time))) } ?? 0, y: 6)
			.opacity(mark == nil || hidden ? 0 : 1)
			.allowsHitTesting(false)
	}
}

private func drawPin(_ type: MarkType, at x: CGFloat, current: Bool, in context: inout GraphicsContext) {
	let color = type == .takeoff ? Theme.takeoff : Theme.landing
	var head = Path()
	if type == .takeoff {
		head.move(to: CGPoint(x: x, y: 0)); head.addLine(to: CGPoint(x: x + 6, y: 7)); head.addLine(to: CGPoint(x: x - 6, y: 7))
	} else {
		head.move(to: CGPoint(x: x - 6, y: 0)); head.addLine(to: CGPoint(x: x + 6, y: 0)); head.addLine(to: CGPoint(x: x, y: 7))
	}
	head.closeSubpath()
	context.fill(head, with: .color(color))
	context.fill(Path(CGRect(x: x - 0.75, y: 6, width: 1.5, height: 12)), with: .color(color))
}

private struct Pin: View {
	var type: MarkType
	var current: Bool

	var body: some View {
		let color = type == .takeoff ? Theme.takeoff : Theme.landing
		ZStack {
			Path { p in
				if type == .takeoff {
					p.move(to: CGPoint(x: 6, y: 0)); p.addLine(to: CGPoint(x: 12, y: 7)); p.addLine(to: CGPoint(x: 0, y: 7)); p.closeSubpath()
				} else {
					p.move(to: CGPoint(x: 0, y: 0)); p.addLine(to: CGPoint(x: 12, y: 0)); p.addLine(to: CGPoint(x: 6, y: 7)); p.closeSubpath()
				}
			}
			.fill(color)
			.frame(width: 12, height: 7)
			.offset(y: -2)
			Rectangle().fill(color).frame(width: current ? 2 : 1.5, height: 12).offset(y: 6)
		}
		.scaleEffect(current ? 1.25 : 1)
		.frame(width: 18, height: 24)
		.contentShape(Rectangle())
	}
}
