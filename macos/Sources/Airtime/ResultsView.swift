import AirtimeKit
import SwiftUI

struct ResultsView: View {
	@Environment(AppModel.self) private var app
	var workspace: Workspace?
	var sessionId: String?

	var body: some View {
		if let workspace {
			ResultsBody(marks: workspace.marks, timing: workspace.timing, fields: SessionFields(workspace), saved: false) { mark in
				app.screen = .player
				workspace.seek(to: mark)
			}
		} else if let sessionId, let session = app.session(id: sessionId) {
			SavedResults(session: session)
		} else {
			ContentUnavailableView("Session Deleted", systemImage: "film")
		}
	}
}

private struct SavedResults: View {
	@Environment(AppModel.self) private var app
	@State var session: Session

	var body: some View {
		@Bindable var app = app
		let fields = SessionFields(title: binding(\.title), jumpType: binding(\.jumpType), timeScale: binding(\.timeScale),
			recordedAt: binding(\.recordedAt), notes: binding(\.notes))
		ResultsBody(marks: session.marks, timing: session.savedTiming, fields: fields, saved: true) { mark in
			Task { await app.openVideo(for: session, atMark: mark.time) }
		}
		.sheet(isPresented: $app.showInfo) { SessionForm(fields: fields) }
	}

	private func binding<T: Equatable>(_ path: WritableKeyPath<Session, T>) -> Binding<T> {
		Binding(get: { session[keyPath: path] }, set: { value in
			guard session[keyPath: path] != value else { return }
			session[keyPath: path] = value
			app.update(session)
		})
	}
}

struct SessionFields {
	var title: Binding<String>
	var jumpType: Binding<JumpType?>
	var timeScale: Binding<Double>
	var recordedAt: Binding<String>
	var notes: Binding<String>
}

extension SessionFields {
	@MainActor init(_ workspace: Workspace) {
		@Bindable var workspace = workspace
		self.init(title: $workspace.title, jumpType: $workspace.jumpType, timeScale: $workspace.timeScale,
			recordedAt: $workspace.recordedAt, notes: $workspace.notes)
	}
}

private struct ResultsBody: View {
	@Environment(AppModel.self) private var app
	let marks: [Mark]
	let timing: Timing
	let fields: SessionFields
	let saved: Bool
	let openJump: (Mark) -> Void

	var body: some View {
		let sorted = sortMarks(marks)
		let analysis = analyzeMarks(sorted, timing: timing, timeScale: fields.timeScale.wrappedValue, jumpType: fields.jumpType.wrappedValue)
		let units = jumpUnits(sorted, analysis)
		let completed = units.filter { $0.flight != nil }
		let best = bestUnit(units)
		let date = isoDate(fields.recordedAt.wrappedValue)
		ScrollView {
			VStack(alignment: .leading, spacing: 32) {
				HStack {
					VStack(alignment: .leading, spacing: 6) {
						Text(fields.title.wrappedValue.isEmpty ? "Untitled" : fields.title.wrappedValue)
							.font(.largeTitle.bold()).lineLimit(2)
						Text([date?.mediumDate, fields.jumpType.wrappedValue?.label,
							"\(completed.count) jump\(completed.count == 1 ? "" : "s")"].compactMap { $0 }.joined(separator: " · "))
							.foregroundStyle(.secondary)
					}
					Spacer()
					Button("Edit Session", systemImage: "pencil") { app.showInfo = true }.buttonStyle(.glass)
				}
				if let best, let flight = best.flight {
					HStack(alignment: .lastTextBaseline, spacing: 40) {
						VStack(alignment: .leading, spacing: 4) {
							Text("Best Flight").font(.title3.weight(.semibold))
							Measure(value: ms(flight.realSeconds), size: 80, weight: .bold, color: .blue)
						}
						if completed.count > 1, let average = averageFlight(units) {
							VStack(alignment: .leading, spacing: 4) {
								Text("Average Flight").foregroundStyle(.secondary)
								Measure(value: ms(average), size: 32)
							}
						}
					}
				} else {
					Text("Mark a takeoff and landing to measure flight time.").font(.title3)
				}
				if !units.isEmpty {
					comparison(units, completed: completed, best: best)
				}
				if !fields.notes.wrappedValue.isEmpty {
					VStack(alignment: .leading, spacing: 8) {
						Text("Notes").font(.headline)
						Text(fields.notes.wrappedValue).textSelection(.enabled)
					}
				}
			}
			.libraryMargins()
		}
	}

	private func comparison(_ units: [JumpUnit], completed: [JumpUnit], best: JumpUnit?) -> some View {
		let frame = String(format: "%.1f", 1000 / timing.fps * fields.timeScale.wrappedValue)
		return LazyVStack(alignment: .leading, spacing: 0) {
			HStack(spacing: 24) {
				Text("Jump").frame(maxWidth: .infinity, alignment: .leading)
				Text("Flight").frame(width: 96, alignment: .trailing)
				Text("Contact").frame(width: 90, alignment: .trailing)
				Text("RSI").frame(width: 60, alignment: .trailing).help("Reactive strength index")
				Spacer().frame(width: 20)
			}
			.foregroundStyle(.secondary).padding(.bottom, 8)
			ForEach(Array(units.enumerated()), id: \.element.id) { index, unit in
				let label = bestFlightLabel(unit, completed: completed, best: best)
				Divider()
				Button {
					if let mark = unit.takeoff ?? unit.plant { openJump(mark) }
				} label: {
					HStack(spacing: 24) {
						HStack {
							Text("Jump \(index + 1)").font(.headline)
							if !label.isEmpty { Text(label).foregroundStyle(.secondary) }
						}
						.frame(width: 144, alignment: .leading)
						GeometryReader { geo in
							if let flight = unit.flight, let longest = best?.flight, longest.realSeconds > 0 {
								Capsule().fill(label.isEmpty ? Color.secondary.opacity(0.5) : Color.blue)
									.frame(width: geo.size.width * flight.realSeconds / longest.realSeconds)
							}
						}
						.frame(height: 9)
						Group {
							if let flight = unit.flight { Measure(value: ms(flight.realSeconds), size: 20) }
							else { Text("Incomplete").foregroundStyle(.secondary) }
						}
						.frame(width: 96, alignment: .trailing)
						Text(unit.contact.map { "\(ms($0.realSeconds)) ms" } ?? "—").frame(width: 90, alignment: .trailing)
						Text(unit.reactiveStrength).frame(width: 60, alignment: .trailing)
						Image(systemName: "play.circle").font(.title3).foregroundStyle(.secondary).frame(width: 20)
					}
					.monospacedDigit().frame(height: 57).contentShape(Rectangle())
				}
				.buttonStyle(.plain).help("Review jump \(index + 1) in the video")
			}
			Divider()
			Text(saved ? "Estimated from the saved frame rate, ±\(frame) ms per frame." : "Read from video frames, ±\(frame) ms per frame.")
				.font(.callout).foregroundStyle(.secondary).padding(.top, 12)
		}
	}
}

struct SessionForm: View {
	@Environment(\.dismiss) private var dismiss
	let fields: SessionFields

	var body: some View {
		VStack(spacing: 0) {
			HStack {
				Text("Session Info").font(.title2.bold())
				Spacer()
				Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
			}
			.padding(.horizontal, 22).padding(.top, 18)
			Form {
				Section {
					TextField("Title", text: fields.title)
					Picker("Jump type", selection: fields.jumpType) {
						ForEach(JumpType.allCases) { Text($0.label).tag(Optional($0)) }
						if fields.jumpType.wrappedValue == nil { Text("Not set").tag(JumpType?.none) }
					}
					Picker("Footage", selection: fields.timeScale) {
						ForEach(timeScales) { Text($0.label).tag($0.value) }
					}
					DatePicker("Recorded", selection: Binding(
						get: { isoDate(fields.recordedAt.wrappedValue) ?? Date() },
						set: { fields.recordedAt.wrappedValue = ISODate.string($0) }))
				} footer: {
					Text("Recorded starts with the camera or file date. Choose the slow-motion factor used when recording to measure in real time.")
				}
				Section("Notes") {
					TextEditor(text: fields.notes).scrollContentBackground(.hidden).frame(height: 92)
				}
			}
			.formStyle(.grouped)
		}
		.frame(width: 480, height: 460)
	}
}
