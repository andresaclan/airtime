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
	@State private var draggingMark: String?
	@State private var dragFrame: Int?

	private var duration: Double { max(workspace.info.duration, 0.001) }

	var body: some View {
		let flights = workspace.analysis.intervals.filter { $0.kind == .flight }
		let timing = workspace.timing
		let duration = duration
		GeometryReader { geo in
			let width = geo.size.width
			let x = { (t: Double) -> CGFloat in CGFloat(t / duration) * width }
			let current = workspace.markOnFrame?.id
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
				}
				.allowsHitTesting(false)
				ForEach(workspace.sortedMarks) { mark in
					let original = timing.frame(ofMarkTime: mark.time)
					let frame = draggingMark == mark.id ? (dragFrame ?? original) : original
					Pin(type: mark.type, current: current == mark.id)
						.position(x: x(timing.startTime(ofFrame: frame)), y: 6)
						.help("\(workspace.markName(mark)) · drag to move")
						.gesture(
							DragGesture(minimumDistance: 2, coordinateSpace: .named("timeline"))
								.onChanged { value in
									draggingMark = mark.id
									let t = Double(max(0, min(width, value.location.x)) / width) * duration
									let f = timing.clamp(timing.frame(at: t), duration: duration)
									if !workspace.frameTaken(f, except: mark.id) {
										dragFrame = f
										workspace.player.scrub(to: timing.startTime(ofFrame: f))
									}
								}
								.onEnded { _ in
									if let f = dragFrame { workspace.move(mark, toFrame: f) }
									draggingMark = nil
									dragFrame = nil
								}
						)
						.onTapGesture { workspace.seek(to: mark) }
				}
				PlayheadLayer(part: .knob, player: workspace.player, timing: timing, duration: duration,
					increasedContrast: contrast == .increased)
			}
			.contentShape(Rectangle())
			.coordinateSpace(name: "timeline")
			.gesture(
				DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline"))
					.onChanged { value in
						let t = Double(max(0, min(width, value.location.x)) / width) * duration
						workspace.player.scrub(to: t)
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
