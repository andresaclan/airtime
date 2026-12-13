import AirtimeKit
import AirtimePlayer
import SwiftUI

extension Notification.Name {
	static let airtimeEditMark = Notification.Name("airtime.editMark")
	static let airtimeJumpDetail = Notification.Name("airtime.jumpDetail")
}

struct PlayerScreen: View {
	@Environment(AppModel.self) private var app
	@AppStorage(Hint.hiddenKey) private var hintHidden = false
	let workspace: Workspace
	@State private var zoom: CGFloat = 1
	@State private var reviewing = false
	@Environment(\.accessibilityReduceMotion) private var reduceMotion

	var body: some View {
		VStack(spacing: 0) {
			VideoSurface(player: workspace.player, zoom: $zoom)
				.frame(maxWidth: .infinity, maxHeight: .infinity)
				// Black only behind the picture: under the toolbar the window shows through, so
				// the title stays legible in light mode.
				.background(Color.black, ignoresSafeAreaEdges: [])
				.overlay(alignment: .bottom) {
					if !app.dockControls {
						Transport(workspace: workspace).padding(.bottom, 22)
					}
				}
			if app.dockControls {
				Transport(workspace: workspace).padding(.top, 14)
			}
			VStack(spacing: 10) {
				HStack(spacing: 24) {
					// A changing number or volume slider must never move the timeline during a drag.
					JumpReadout(workspace: workspace, reviewing: $reviewing)
						.frame(width: 220, alignment: .leading)
					VStack(spacing: 6) {
						TimelineView(workspace: workspace).frame(height: 35)
						if !hintHidden { MarkHint(workspace: workspace, hidden: $hintHidden) }
					}
					PlaybackInfo(workspace: workspace, zoom: $zoom)
						.frame(width: 230, alignment: .trailing)
				}
				.frame(minHeight: 60)
				if reviewing {
					Divider()
					JumpPanel(workspace: workspace)
				}
			}
			.padding(.horizontal, 22).padding(.vertical, 12)
			.controlBarGlass()
			.padding(.horizontal, 12).padding(.bottom, 12).padding(.top, app.dockControls ? 10 : 12)
		}
		.animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: reviewing)
		.onReceive(NotificationCenter.default.publisher(for: .airtimeJumpDetail)) { _ in reviewing.toggle() }
		.onChange(of: reviewing) { if reviewing { workspace.player.pause() } }
		.onChange(of: workspace.player.isPlaying) { if workspace.player.isPlaying { reviewing = false } }
	}
}

private struct Transport: View {
	let workspace: Workspace
	@State private var editing = false
	@Environment(\.accessibilityReduceMotion) private var reduceMotion

	var body: some View {
		// No GlassEffectContainer: the two capsules never merge.
		Group {
			HStack(spacing: 12) {
				HStack(spacing: 4) {
					control("Previous frame (,)", "backward.frame.fill") { workspace.player.step(-1) }
					control(workspace.player.isPlaying ? "Pause (Space)" : "Play (Space)",
						workspace.player.isPlaying ? "pause.fill" : "play.fill") { workspace.player.togglePlay() }
						.font(.title)
					control("Next frame (.)", "forward.frame.fill") { workspace.player.step(1) }
				}
				.font(.title3).padding(.horizontal, 10).frame(height: 48)
				.videoGlass()
				MarkControls(workspace: workspace, editing: $editing)
			}
		}
		.shadow(color: .black.opacity(0.2), radius: 8, y: 3)
		.animation(reduceMotion ? nil : .snappy(duration: 0.18), value: editing)
		.onReceive(NotificationCenter.default.publisher(for: .airtimeEditMark)) { _ in editing = true }
		.help("Move controls below the video with V")
	}

	private func control(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			Image(systemName: symbol).frame(width: 42, height: 42).contentShape(Rectangle())
		}
		.buttonStyle(.plain).help(title).accessibilityLabel(title)
	}
}

private struct MarkHint: View {
	let workspace: Workspace
	@Binding var hidden: Bool

	var body: some View {
		HStack {
			switch workspace.action {
			case .onFrame(let step, _), .add(let step): Text(step.definition(workspace.jumpType))
			case .choose: Text("Choose the mark that belongs on this frame.")
			}
			Button("Hide marking hints", systemImage: "xmark.circle.fill") { hidden = true }
				.labelStyle(.iconOnly).buttonStyle(.plain)
		}
		.font(.callout).foregroundStyle(.secondary)
	}
}

private struct MarkControls: View {
	let workspace: Workspace
	@Binding var editing: Bool

	var body: some View {
		let action = workspace.action
		let prominent = if case .add = action { true } else { false }
		// One glass capsule whatever it holds: crossing a mark swaps the contents and tint, not
		// the glass (building a glass view and its backdrop is the costly part).
		controls(action)
			// One width for Mark and Edit, so the capsule doesn't resize (and redraw) at a mark.
			.frame(minWidth: 236, minHeight: 48, maxHeight: 48)
			.videoGlass(tint: prominent ? Color(red: 0.0, green: 0.28, blue: 0.76).opacity(0.83) : nil, interactive: !editing)
			// Here rather than on Transport, so crossing a mark redraws only these controls.
			.onChange(of: workspace.markOnFrame?.id) { editing = false }
	}

	@ViewBuilder private func controls(_ action: MarkAction) -> some View {
		if case .onFrame(_, let mark) = action, editing {
			edit(mark).padding(.horizontal, 18)
		} else {
			// Mark, Edit and the choice of two marks are one view whose icons, text and actions
			// change: crossing a mark must not build new views inside the glass, which is costly.
			let parts = parts(action)
			HStack(spacing: 0) {
				part(parts.0, leading: true)
				Divider().frame(height: 19).overlay(.white.opacity(0.4))
				part(parts.1, leading: false)
			}
			.padding(.trailing, 4)
		}
	}

	private struct Part {
		var symbol: String
		var symbolColor: Color = .white
		var title: String
		var shortcut: String = ""
		var help: String
		var accessibility: String? = nil
		var perform: () -> Void
	}

	private func parts(_ action: MarkAction) -> (Part, Part) {
		let type = workspace.jumpType
		switch action {
		case .add(let step):
			let other = step == .takeoff ? landingStep : .takeoff
			return (
				Part(symbol: step.symbol, title: "Mark \(step.label(type))", shortcut: "M", help: "Mark this frame (M)") {
					workspace.pressMark()
				},
				Part(symbol: "chevron.down", title: "", help: "Choose a different mark", accessibility: "Other Marks") {
					// Built when clicked: a SwiftUI Menu here was rebuilt at every mark crossed.
					popUpMenu([("Mark \(other.label(type)) (\(other == .takeoff ? "T" : "L"))", {
						workspace.place(other.markType)
					})])
				}
			)
		case .onFrame(let step, _):
			return (
				Part(symbol: "checkmark.circle.fill", symbolColor: Color(red: 0.4, green: 1, blue: 0.83),
					title: step.label(type), shortcut: "M", help: "Edit this mark (M)") { editing = true },
				Part(symbol: "pencil", title: "Edit", help: "Edit this mark (M)") { editing = true }
			)
		case .choose:
			return (
				Part(symbol: landingStep.symbol, title: "Mark \(landingStep.label(type))", shortcut: "L",
					help: "Mark this frame as \(landingStep.label(type).lowercased()) (L)") { workspace.place(.landing) },
				Part(symbol: MarkStep.takeoff.symbol, title: "Mark \(MarkStep.takeoff.label(type))", shortcut: "T",
					help: "Mark this frame as takeoff (T)") { workspace.place(.takeoff) }
			)
		}
	}

	private func part(_ part: Part, leading: Bool) -> some View {
		Button(action: part.perform) {
			HStack(spacing: 9) {
				Image(systemName: part.symbol).foregroundStyle(part.symbolColor)
				Text(part.title).fontWeight(leading ? .semibold : .regular).fixedSize()
				Text(part.shortcut).font(.caption.bold()).padding(part.shortcut.isEmpty ? 0 : 4)
					.overlay(RoundedRectangle(cornerRadius: 4).stroke(.white.opacity(part.shortcut.isEmpty ? 0 : 0.55)))
			}
			.font(.title3).padding(.leading, leading ? 16 : 12).padding(.trailing, 12)
			.frame(minHeight: 48).contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.help(part.help)
		.accessibilityLabel(part.accessibility ?? part.title)
	}

	private func edit(_ mark: Mark) -> some View {
		HStack(spacing: 12) {
			ForEach([-1, 1], id: \.self) { direction in
				let blocked = workspace.nudgeBlocked(mark, by: direction)
				Button(direction < 0 ? "−1" : "+1") { workspace.nudge(mark, by: direction) }
					.disabled(blocked != nil)
					.help(blocked ?? (direction < 0 ? "One frame earlier" : "One frame later"))
			}
			let other = mark.type == .takeoff ? landingStep : .takeoff
			Button("Change to \(other.label(workspace.jumpType))", systemImage: "arrow.left.arrow.right") {
				workspace.place(other.markType)
			}
			.labelStyle(.iconOnly).help("Change to \(other.label(workspace.jumpType))")
			Button("Remove Mark", systemImage: "trash", role: .destructive) { workspace.remove(mark) }
				.labelStyle(.iconOnly).help("Remove mark (Delete)")
			Button("Done") { editing = false }.fontWeight(.semibold)
		}
		.buttonStyle(.plain)
	}

	private var landingStep: MarkStep { workspace.landingStep }
}

private struct PlaybackInfo: View {
	let workspace: Workspace
	@Binding var zoom: CGFloat
	@State private var adjustingVolume = false

	var body: some View {
		let player = workspace.player
		let timing = workspace.timing
		VStack(alignment: .trailing, spacing: 8) {
			HStack(spacing: 12) {
				if !adjustingVolume {
					let total = timing.durationClock(duration: workspace.info.duration)
					LiveText(player: player, template: digitsTemplate("\(total) / \(total)")) {
						"\(timing.clock(ofFrame: $0)) / \(total)"
					}
				}
				Button {
					let speeds: [Float] = [1, 0.5, 0.25]
					player.speed = speeds[((speeds.firstIndex(of: player.speed) ?? 0) + 1) % speeds.count]
				} label: {
					Text(player.speed == 1 ? "1×" : player.speed == 0.5 ? "½×" : "¼×").fontWeight(.semibold)
				}
				.help("Playback speed (R). Does not change timings.")
				if workspace.info.hasAudio { VolumeControl(player: player, hovering: $adjustingVolume) }
			}
			HStack(spacing: 10) {
				if zoom > 1.01 {
					Button("Reset \(Int((zoom * 100).rounded()))%") { zoom = 1 }
				}
				LiveText(player: player, template: digitsTemplate("Frame \(player.lastFrame + 1)"), secondary: true,
					size: NSFont.preferredFont(forTextStyle: .callout).pointSize) {
					"Frame \(timing.label(ofFrame: $0) + 1)"
				}
				Text(fpsLabel).help(fpsHelp)
				if workspace.timeScale != 1 {
					Text("\(Int(1 / workspace.timeScale))× slow motion").help("Change the slow-motion factor in Session Info.")
				}
			}
			.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
		}
		.buttonStyle(.plain)
	}

	private var fpsLabel: String {
		let fps = workspace.timing.fps
		let text = fps == fps.rounded() ? "\(Int(fps)) fps" : String(format: "%.2f fps", fps)
		return workspace.info.variableFrameRate ? text + " · variable" : text
	}

	private var fpsHelp: String {
		switch workspace.info.frameRateSource {
		case .container: workspace.info.variableFrameRate
			? "Read from the file. Frames aren't evenly spaced; stepping follows the real frames."
			: "Read from the file."
		default: "Estimated from the video track."
		}
	}
}

/// Shows a menu at the pointer, built now. For a menu whose button redraws often.
@MainActor
func popUpMenu(_ items: [(String, () -> Void)]) {
	guard let event = NSApp.currentEvent, let view = event.window?.contentView else { return }
	let menu = NSMenu()
	for (title, action) in items {
		let item = NSMenuItem(title: title, action: #selector(MenuAction.run), keyEquivalent: "")
		let target = MenuAction(action)
		item.target = target
		item.representedObject = target  // the item keeps its target alive
		menu.addItem(item)
	}
	NSMenu.popUpContextMenu(menu, with: event, for: view)
}

private final class MenuAction: NSObject {
	let action: () -> Void
	init(_ action: @escaping () -> Void) { self.action = action }
	@objc func run() { action() }
}

/// The widest a changing number can be: every digit an 8.
private func digitsTemplate(_ text: String) -> String {
	String(text.map { $0.isNumber ? "8" : $0 })
}

struct VolumeControl: View {
	var player: VideoPlayer
	@Binding var hovering: Bool

	var body: some View {
		HStack(spacing: 6) {
			if hovering {
				Slider(value: Binding(get: { Double(player.volume) }, set: { player.volume = Float($0); player.isMuted = false }), in: 0...1)
					.frame(width: 80)
					.controlSize(.mini)
			}
			Button {
				player.isMuted.toggle()
			} label: {
				Image(systemName: player.isMuted || player.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 20)
			}
			.buttonStyle(.plain)
			.help("Mute (Shift M)")
		}
		.onHover { hovering = $0 }
	}
}

