import AirtimeKit
import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct AirtimeApp: App {
	@NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
	@State private var app = AppModel()

	var body: some Scene {
		Window("Airtime", id: "main") {
			RootView()
				.environment(app)
				.defaultAppStorage(Hint.defaults)
				.transformEnvironment(\.appearsActive) { active in
					// Render active SwiftUI controls in scripted captures without activating the app.
					if ProcessInfo.processInfo.environment["AIRTIME_SCRIPT"] != nil { active = true }
				}
				.frame(minWidth: 980, minHeight: 640)
				.onAppear {
					delegate.app = app
					DebugScript.runIfRequested(app: app)
				}
		}
		.windowToolbarStyle(.unified)
		.defaultSize(width: 1360, height: 860)
		.commands {
			CommandGroup(replacing: .newItem) {
				Button("Open Video…") { app.chooseVideo() }.keyboardShortcut("o")
				Button("Close Video") { app.closeVideo() }.keyboardShortcut("w", modifiers: [.command, .shift]).disabled(app.workspace == nil)
			}
			CommandGroup(replacing: .saveItem) {
				Button("Save Session") { app.save() }.keyboardShortcut("s").disabled(app.workspace == nil)
			}
			CommandGroup(replacing: .importExport) {
				Button("Import Backup…") { app.importBackup() }
				Button("Export All Sessions…") { app.export(app.sessions) }.disabled(app.sessions.isEmpty)
			}
			CommandMenu("Session") {
				Button("Saved Sessions") {
					app.goHome(.sessions)
				}
				.keyboardShortcut("e")
				Button("Trends") {
					app.goHome(.trends)
				}
				Divider()
				Button(app.screen == .results ? "Back to Video" : "Results") {
					app.screen = app.screen == .results ? .player : .results
				}
				.disabled(app.workspace == nil)
				Button("Home") { app.goHome() }.keyboardShortcut("h", modifiers: [.command, .shift])
			}
			CommandGroup(replacing: .help) {
				Button("Keyboard Shortcuts") { app.showKeybinds = true }.keyboardShortcut("/", modifiers: [.command])
			}
		}
		Settings {
			SettingsView().environment(app)
		}
	}
}

final class AppDelegate: NSObject, NSApplicationDelegate {
	weak var app: AppModel?
	private var monitor: Any?

	func applicationDidFinishLaunching(_ notification: Notification) {
		monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
			let handled = MainActor.assumeIsolated {
				guard let app = self?.app else { return false }
				return Keys.handle(event, app: app)
			}
			return handled ? nil : event
		}
		// `swift run` launches a bare executable; make it a regular app with a Dock icon.
		NSApp.setActivationPolicy(.regular)
		if let icon = Bundle.main.image(forResource: "AppIcon") { NSApp.applicationIconImage = icon }
		let arguments = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
		if let path = arguments.first {
			Task { @MainActor in
				while self.app == nil { try? await Task.sleep(for: .milliseconds(20)) }
				await self.app?.open(URL(fileURLWithPath: path))
			}
		}
	}

	func application(_ application: NSApplication, open urls: [URL]) {
		guard let url = urls.first else { return }
		Task { @MainActor in
			while self.app == nil { try? await Task.sleep(for: .milliseconds(20)) }
			await self.app?.open(url)
		}
	}

	/// Unsaved edits live in their draft (or pending session queue). If any can't be written, say so before quitting.
	func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
		MainActor.assumeIsolated {
			let pendingSaved = app?.flushPendingWrites() ?? true
			let draftFailed = app?.workspace.map { $0.isDirty && !$0.flushDraft() } ?? false
			guard !pendingSaved || draftFailed else { return .terminateNow }
			let alert = NSAlert()
			alert.messageText = pendingSaved ? "Your unsaved marks couldn't be kept" : "Your session edits couldn't be saved"
			alert.informativeText = "Airtime couldn't write them to disk. Save the session first, or quit and lose them."
			alert.addButton(withTitle: "Cancel")
			alert.addButton(withTitle: "Quit Anyway")
			return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
		}
	}

	func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Single-key shortcuts, as in the web app. They never fire while typing in a field.
@MainActor
enum Keys {
	static func handle(_ event: NSEvent, app: AppModel) -> Bool {
		if let responder = event.window?.firstResponder, responder is NSText || responder is NSTextView { return false }
		if event.window?.sheetParent != nil && !app.showKeybinds { return false }
		let flags = event.modifierFlags.intersection([.command, .control, .option])
		// ⌘Z undoes marks on the player; in a text field it stays the field's own undo.
		if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "z", app.screen == .player,
			!app.showInfo, !app.showKeybinds, let workspace = app.workspace
		{
			if event.modifierFlags.contains(.shift) { workspace.redo() } else { workspace.undo() }
			return true
		}
		guard flags.isEmpty else { return false }
		let key = event.charactersIgnoringModifiers ?? ""
		if app.showInfo { return false }
		if key == "?" {
			app.showKeybinds.toggle()
			return true
		}
		if app.showKeybinds { return false }
		if case .savedResults = app.screen, event.keyCode == 53 {
			app.goHome()
			return true
		}
		guard let workspace = app.workspace else { return false }
		if app.screen == .results {
			if key.lowercased() == "a" || event.keyCode == 53 {
				app.screen = .player
				return true
			}
			return false
		}
		guard app.screen == .player else { return false }
		let player = workspace.player
		let shift = event.modifierFlags.contains(.shift)
		switch event.keyCode {
		case 49: player.togglePlay(); return true  // space
		case 123: player.step(-1); return true  // ←
		case 124: player.step(1); return true  // →
		case 126: player.volume = min(1, player.volume + 0.1); player.isMuted = false; return true
		case 125: player.volume = max(0, player.volume - 0.1); return true
		case 115: Task { await player.seek(toFrame: 0) }; return true  // Home
		case 119: Task { await player.seek(toFrame: player.lastFrame) }; return true  // End
		case 51, 117:  // delete, forward delete
			if let mark = workspace.markAtPlayhead() { workspace.remove(mark) }
			return true
		default: break
		}
		switch key.lowercased() {
		case "k": player.togglePlay()
		case ",", "<": player.step(-1)
		case ".", ">": player.step(1)
		case "r":
			let speeds: [Float] = [1, 0.5, 0.25]
			player.speed = speeds[((speeds.firstIndex(of: player.speed) ?? 0) + 1) % speeds.count]
		case "m":
			if shift {
				player.isMuted.toggle()
			} else {
				workspace.pressMark { NotificationCenter.default.post(name: .airtimeEditMark, object: nil) }
			}
		case "v": app.dockControls.toggle()
		case "j": NotificationCenter.default.post(name: .airtimeJumpDetail, object: nil)
		case "t": workspace.place(.takeoff)
		case "l": workspace.place(.landing)
		case "[": workspace.seekAdjacentMark(-1)
		case "]": workspace.seekAdjacentMark(1)
		case "a":
			player.pause()
			app.screen = .results
		default: return false
		}
		return true
	}
}

struct RootView: View {
	@Environment(AppModel.self) private var app
	@Environment(\.accessibilityReduceMotion) private var reduceMotion
	@State private var dropping = false

	var body: some View {
		@Bindable var app = app
		Group {
			switch app.screen {
			case .home, .sessions, .trends: LibraryView()
			case .savedResults(let id):
				ResultsView(workspace: nil, sessionId: id)
					.id(id)
					.navigationTitle(app.session(id: id)?.title ?? "Results")
					.toolbar {
						ToolbarItem(placement: .navigation) { libraryButton }
						ToolbarItem {
							Button("Session Info", systemImage: "info.circle") { app.showInfo = true }
						}
						ToolbarItem {
							Button("Open Video") {
								if let session = app.session(id: id) { Task { await app.openVideo(for: session) } }
							}
							.buttonStyle(.glassProminent)
						}
					}
			case .player, .results:
				if let workspace = app.workspace {
					editor(workspace).id(ObjectIdentifier(workspace))
				}
			}
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity)
		.overlay(alignment: .top) {
			if let problem = app.problem {
				HStack {
					Image(systemName: "exclamationmark.triangle.fill")
					Text(problem)
					Button("Choose Another Video…") { app.chooseVideo() }
					Button("Dismiss", systemImage: "xmark") { app.problem = nil }.labelStyle(.iconOnly)
				}
				.padding().background(.background, in: RoundedRectangle(cornerRadius: 16)).shadow(radius: 5)
			} else if let opening = app.opening {
				HStack {
					ProgressView().controlSize(.small)
					Text("Opening \(opening)…")
				}
				.padding().videoGlass()
			} else if let notice = app.notice {
				Text(notice).font(.headline).padding(.horizontal, 18).padding(.vertical, 10)
					.videoGlass().allowsHitTesting(false)
			}
		}
		.animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: app.notice)
		.overlay {
			if dropping {
				ContentUnavailableView("Drop to Open", systemImage: "film")
					.background(.background).allowsHitTesting(false)
			}
		}
		.onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
			guard let provider = providers.first else { return false }
			_ = provider.loadObject(ofClass: URL.self) { url, _ in
				guard let url else { return }
				Task { @MainActor in
					if videoExtensions.contains(url.pathExtension.lowercased()) || UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true {
						await app.open(url)
					} else {
						app.problem = "\(url.lastPathComponent) isn't a video Airtime can open."
					}
				}
			}
			return true
		}
		.sheet(isPresented: $app.showKeybinds) { KeybindsSheet() }
	}

	private var libraryButton: some View {
		Button("Library", systemImage: "chevron.backward") { app.goHome() }
			.help("Back to Library (⇧⌘H)")
	}

	private func editor(_ workspace: Workspace) -> some View {
		@Bindable var app = app
		return Group {
			if app.screen == .player {
				PlayerScreen(workspace: workspace)
			} else {
				ResultsView(workspace: workspace)
			}
		}
		.navigationTitle(workspace.title.isEmpty ? workspace.info.url.lastPathComponent : workspace.title)
		.navigationSubtitle(workspace.jumpType?.label ?? "")
		.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
		.toolbar {
			ToolbarItem(placement: .navigation) { libraryButton }
			ToolbarItem(placement: .principal) {
				Picker("View", selection: $app.screen) {
					Text("Video").tag(Screen.player)
					Text("Results").tag(Screen.results)
				}
				.labelsHidden().pickerStyle(.segmented).frame(width: 182)
				.help("Switch between video and results (A)")
			}
			// Save appears only when there's something to save, so a saved session's bar
			// is just the back button, the view switch and one menu.
			if workspace.isDirty {
				ToolbarItem {
					Button("Save") { app.save() }
						.buttonStyle(.glassProminent)
						.help("Save session (⌘S)")
				}
				ToolbarSpacer(.fixed)
			}
			ToolbarItem {
				Menu("More", systemImage: "ellipsis") {
					Button("Session Info…", systemImage: "info.circle") { app.showInfo = true }
						.keyboardShortcut("i")
					if app.screen == .player {
						Toggle("Controls Below Video (V)", isOn: $app.dockControls)
					}
					Divider()
					Button("Open Video…", systemImage: "folder") { app.chooseVideo() }
					Button("Saved Sessions", systemImage: "film.stack") { app.goHome(.sessions) }
					Button("Trends", systemImage: "chart.xyaxis.line") { app.goHome(.trends) }
					Divider()
					Button("Keyboard Shortcuts", systemImage: "keyboard") { app.showKeybinds = true }
				}
				.menuIndicator(.hidden)
				.help("Session info, view options and more")
			}
		}
		.sheet(isPresented: $app.showInfo) { SessionForm(fields: SessionFields(workspace)) }
	}
}
