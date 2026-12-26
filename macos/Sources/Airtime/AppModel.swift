import AirtimeKit
import AirtimePlayer
import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

enum Screen: Hashable {
	case home, sessions, trends
	case player
	/// Results of the open video's session.
	case results
	/// Results of a saved session whose video isn't open.
	case savedResults(String)
}

/// Navigation, saved sessions and the open video.
@MainActor @Observable
final class AppModel {
	let store: Store
	var screen: Screen = .home {
		didSet {
			if oldValue == .player && screen != .player { workspace?.player.pause() }
		}
	}
	private(set) var workspace: Workspace?
	private(set) var sessions: [Session] = []
	private(set) var trendGroups: [TrendGroup] = []
	private(set) var drafts: [Draft] = []
	private(set) var unreadable = 0
	var showInfo = false
	var dockControls = false
	var showKeybinds = false
	var notice: String?
	/// A video being opened (fingerprinting, reading its frame table).
	private(set) var opening: String?
	var problem: String?
	@ObservationIgnored private var summaries: [String: (jumps: Int, bestFlightMs: Double?)] = [:]
	@ObservationIgnored private var parsedDates: [String: Date] = [:]
	@ObservationIgnored private var pendingWrites: [String: Session] = [:]
	@ObservationIgnored private var writeTask: Task<Void, Never>?
	@ObservationIgnored private var noticeTask: Task<Void, Never>?
	/// The latest open request; an older one that finishes later does nothing.
	@ObservationIgnored private var request = 0

	private func beginRequest() -> Int {
		request += 1
		return request
	}

	init(store: Store = Store()) {
		self.store = store
		reload()
	}

	private func rebuildDerived() {
		trendGroups = AirtimeKit.trendGroups(sessions)
		var nextSummaries: [String: (jumps: Int, bestFlightMs: Double?)] = [:]
		nextSummaries.reserveCapacity(sessions.count)
		var nextDates: [String: Date] = [:]
		nextDates.reserveCapacity(sessions.count * 2)
		for session in sessions {
			nextSummaries[session.id] = sessionSummary(session)
			if nextDates[session.recordedAt] == nil, let d = parsedDates[session.recordedAt] ?? ISODate.date(session.recordedAt) {
				nextDates[session.recordedAt] = d
			}
			if nextDates[session.updatedAt] == nil, let d = parsedDates[session.updatedAt] ?? ISODate.date(session.updatedAt) {
				nextDates[session.updatedAt] = d
			}
		}
		summaries = nextSummaries
		parsedDates = nextDates
	}

	func summary(for session: Session) -> (jumps: Int, bestFlightMs: Double?) {
		summaries[session.id] ?? sessionSummary(session)
	}

	func parsedDate(_ iso: String) -> Date? {
		if let cached = parsedDates[iso] { return cached }
		guard let date = ISODate.date(iso) else { return nil }
		parsedDates[iso] = date
		return date
	}

	@discardableResult
	func flushPendingWrites() -> Bool {
		writeTask?.cancel()
		writeTask = nil
		guard !pendingWrites.isEmpty else { return true }
		let batch = pendingWrites
		var lastError: Error?
		for (id, session) in batch {
			do {
				try store.put(session)
				if pendingWrites[id]?.updatedAt == session.updatedAt {
					pendingWrites.removeValue(forKey: id)
				}
			} catch {
				lastError = error
			}
		}
		if let lastError {
			show("Couldn't save changes: \(lastError.localizedDescription)")
			return false
		}
		return true
	}

	func reload() {
		let flushed = flushPendingWrites()
		let read = store.readSessions()
		var loaded = read.sessions
		if !flushed, !pendingWrites.isEmpty {
			// Keep unsaved in-memory edits visible if disk flush failed.
			for session in pendingWrites.values {
				if let idx = loaded.firstIndex(where: { $0.id == session.id }) {
					loaded[idx] = session
				} else {
					loaded.append(session)
				}
			}
			loaded.sort { $0.updatedAt > $1.updatedAt }
		}
		sessions = loaded
		unreadable = read.unreadable.count
		rebuildDerived()
		// The open video's own draft too: Home is where it's resumed from.
		drafts = store.drafts().filter(\.holdsWork)
	}

	private func reloadDrafts() {
		drafts = store.drafts().filter(\.holdsWork)
	}

	func show(_ text: String) {
		notice = text
		noticeTask?.cancel()
		noticeTask = Task {
			try? await Task.sleep(for: .seconds(3.5))
			if !Task.isCancelled { notice = nil }
		}
	}

	func session(id: String) -> Session? { sessions.first { $0.id == id } }

	// MARK: Opening videos

	func chooseVideo() {
		let panel = NSOpenPanel()
		panel.allowedContentTypes = [.movie, .video, .quickTimeMovie, .mpeg4Movie]
		panel.message = "Choose a jump video"
		guard panel.runModal() == .OK, let url = panel.url else { return }
		Task { await open(url) }
	}

	/// Opens a video, bringing back its saved session or unsaved draft. With `expected`, only
	/// that session's video is accepted.
	func open(_ url: URL, expected: Session? = nil, atMark: Double? = nil) async {
		let id = beginRequest()
		problem = nil
		opening = url.lastPathComponent
		defer { if id == request { opening = nil } }
		let fingerprint: String
		do {
			fingerprint = try await Task.detached { try fingerprintFile(url) }.value
		} catch {
			if id == request { problem = "\(url.lastPathComponent) could not be read." }
			return
		}
		guard id == request else { return }
		if let expected, expected.media.fingerprint != fingerprint {
			problem = "That's a different video. Choose the original file: \(expected.media.fileName)"
			return
		}
		// The open video stays until the new one has proven it plays.
		let player = VideoPlayer()
		let info: VideoInfo
		do {
			info = try await player.open(url)
		} catch {
			if id == request { problem = error.localizedDescription }
			return
		}
		guard id == request else {
			player.close()
			return
		}
		// Always flushed, clean or not: a clean workspace's flush deletes a draft it made obsolete.
		if let current = workspace, !current.flushDraft(), current.isDirty {
			player.close()
			problem = "Your unsaved marks on \(current.info.url.lastPathComponent) couldn't be written to disk. Save them before opening another video."
			return
		}
		workspace?.player.close()
		flushPendingWrites()
		let workspace = Workspace(store: store, player: player, info: info, fingerprint: fingerprint)
		// The session asked for, as stored now; otherwise the one saved for this video.
		let saved = expected.flatMap { e in sessions.first { $0.id == e.id } } ?? sessions.first { $0.media.fingerprint == fingerprint }
		// A draft only belongs to that session if it's new work or edits to the same one.
		let draft = store.draft(fingerprint: fingerprint).flatMap { $0.isNew || saved == nil || $0.session.id == saved?.id ? $0 : nil }
		let pick = pickRestore(saved: saved, draft: draft)
		if pick.staleDraft { store.setDraft(nil, fingerprint: fingerprint) }
		workspace.restore(pick.restore)
		store.remember(url, fingerprint: fingerprint, sizeBytes: info.fileSize)
		self.workspace = workspace
		screen = .player
		reloadDrafts()
		if case .draft = pick.restore { show("Unsaved changes restored") }
		if let atMark { await workspace.player.seek(toFrame: info.timing.frame(ofMarkTime: atMark)) }
	}

	/// Opens a saved session's video wherever it is now, asking only when it can't be found.
	/// Whether the open workspace already is this saved session. An unsaved workspace on the
	/// same video isn't: opening the session brings its saved marks in.
	private func holds(_ workspace: Workspace, _ session: Session) -> Bool {
		workspace.fingerprint == session.media.fingerprint && workspace.saved?.id == session.id
	}

	func openVideo(for session: Session, atMark: Double? = nil) async {
		if let workspace, holds(workspace, session) {
			screen = .player
			if let atMark { await workspace.player.seek(toFrame: workspace.timing.frame(ofMarkTime: atMark)) }
			return
		}
		let id = beginRequest()
		opening = session.media.fileName
		let fingerprint = session.media.fingerprint
		let size = session.media.sizeBytes
		let store = self.store
		let found = await Task.detached { store.locateVideo(fingerprint: fingerprint, sizeBytes: size) }.value
		guard id == request else { return }
		opening = nil
		if let found {
			await open(found, expected: session, atMark: atMark)
		} else {
			await locate(session, atMark: atMark)
		}
	}

	/// Asks where a session's video is, starting in the folder it was last seen in.
	func locate(_ session: Session, atMark: Double? = nil) async {
		let panel = NSOpenPanel()
		panel.allowedContentTypes = [.movie, .video, .quickTimeMovie, .mpeg4Movie]
		panel.message = "Where is \(session.media.fileName)? Airtime will remember it."
		panel.prompt = "Open"
		if let last = store.library().locations[session.media.fingerprint] {
			panel.directoryURL = URL(fileURLWithPath: last.path).deletingLastPathComponent()
		}
		guard panel.runModal() == .OK, let url = panel.url else { return }
		await open(url, expected: session, atMark: atMark)
	}

	func openSession(_ session: Session) {
		if let workspace, holds(workspace, session) {
			screen = .player
			return
		}
		Task {
			let id = beginRequest()
			let fingerprint = session.media.fingerprint
			let size = session.media.sizeBytes
			let store = self.store
			opening = session.media.fileName
			let found = await Task.detached { store.locateVideo(fingerprint: fingerprint, sizeBytes: size) }.value
			guard id == request else { return }
			opening = nil
			if let found { await open(found, expected: session) } else { screen = .savedResults(session.id) }
		}
	}

	/// A session's results. The open video's session is edited through its workspace, so its
	/// saved copy and the edits on screen never diverge.
	func showResults(_ session: Session) {
		if let workspace, workspace.saved?.id == session.id { screen = .results } else { screen = .savedResults(session.id) }
	}

	func resume(_ draft: Draft) {
		let session = draft.session
		Task { await openVideo(for: session) }
	}

	func discard(_ draft: Draft) {
		if let workspace, workspace.fingerprint == draft.fingerprint { workspace.revert() }
		store.setDraft(nil, fingerprint: draft.fingerprint)
		reloadDrafts()
	}

	func goHome(_ destination: Screen = .home) {
		workspace?.player.pause()
		workspace?.flushDraft()
		flushPendingWrites()
		screen = destination
		reloadDrafts()
	}

	func closeVideo() {
		if let current = workspace, !current.flushDraft(), current.isDirty {
			problem = "Your unsaved marks couldn't be written to disk. Save them before closing the video."
			return
		}
		workspace?.player.close()
		workspace = nil
		screen = .home
		reloadDrafts()
	}

	// MARK: Saving

	func save() {
		guard let workspace, workspace.isDirty || !workspace.isSaved else { return }
		do {
			flushPendingWrites()
			let saved = try workspace.save()
			pendingWrites.removeValue(forKey: saved.id)
			upsertSessionInMemory(saved)
			reloadDrafts()
			show("Saved")
		} catch {
			show("Couldn't save: \(error.localizedDescription)")
		}
	}

	private func upsertSessionInMemory(_ session: Session) {
		if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
			sessions[idx] = session
		} else {
			sessions.append(session)
		}
		sessions.sort { $0.updatedAt > $1.updatedAt }
		rebuildDerived()
	}

	/// Edits to a saved session whose video isn't open update in memory immediately and
	/// debounce disk writes so typing never stalls on full-directory reloads.
	func update(_ session: Session) {
		var session = session
		session.updatedAt = ISODate.now()
		upsertSessionInMemory(session)
		pendingWrites[session.id] = session
		writeTask?.cancel()
		writeTask = Task { [weak self] in
			try? await Task.sleep(for: .milliseconds(250))
			guard !Task.isCancelled else { return }
			self?.flushPendingWrites()
		}
	}

	func delete(_ session: Session) {
		do {
			try store.delete(sessionId: session.id)
		} catch {
			show("Couldn't delete \(session.title): \(error.localizedDescription)")
			return
		}
		pendingWrites.removeValue(forKey: session.id)
		if let workspace, workspace.saved?.id == session.id { workspace.forgetSaved() }
		if screen == .savedResults(session.id) { screen = .home }
		sessions.removeAll { $0.id == session.id }
		rebuildDerived()
		reloadDrafts()
		show("Deleted \(session.title)")
	}

	// MARK: Backups

	func importBackup() {
		let panel = NSOpenPanel()
		panel.allowedContentTypes = [.json]
		panel.message = "Choose an Airtime export, from this app or the web app"
		guard panel.runModal() == .OK, let url = panel.url else { return }
		guard flushPendingWrites() else { return }
		do {
			let result = try store.importBackup(try Data(contentsOf: url))
			reload()
			show("Imported \(result.imported) session\(result.imported == 1 ? "" : "s")" + (result.skipped > 0 ? " · skipped \(result.skipped) already up to date" : ""))
		} catch {
			reload()
			show("Import failed: \(error.localizedDescription)")
		}
	}

	func export(_ sessions: [Session]) {
		guard !sessions.isEmpty else { return }
		let panel = NSSavePanel()
		panel.allowedContentTypes = [.json]
		panel.nameFieldStringValue = exportFileName(sessions)
		guard panel.runModal() == .OK, let url = panel.url else { return }
		do {
			try buildExport(sessions).write(to: url, options: .atomic)
			show("Exported \(sessions.count) session\(sessions.count == 1 ? "" : "s")")
		} catch {
			show("Export failed: \(error.localizedDescription)")
		}
	}

	// MARK: Video folders

	var videoFolders: [URL] { store.library().folders.map { URL(fileURLWithPath: $0) } }

	func addVideoFolder() {
		let panel = NSOpenPanel()
		panel.canChooseDirectories = true
		panel.canChooseFiles = false
		panel.allowsMultipleSelection = true
		panel.message = "Airtime looks in these folders for a session's video when it has moved."
		guard panel.runModal() == .OK else { return }
		store.updateLibrary { library in
			for url in panel.urls where !library.folders.contains(url.path) { library.folders.append(url.path) }
		}
	}

	func removeVideoFolder(_ url: URL) {
		store.updateLibrary { $0.folders.removeAll { $0 == url.path } }
	}
}
