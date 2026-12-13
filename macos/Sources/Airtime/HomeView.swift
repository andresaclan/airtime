import AirtimeKit
import Charts
import SwiftUI

struct LibraryView: View {
	@Environment(AppModel.self) private var app

	var body: some View {
		NavigationSplitView {
			List(selection: Binding<Screen?>(get: { app.screen }, set: { if let screen = $0 { app.screen = screen } })) {
				Section("Library") {
					Label("Overview", systemImage: "house").tag(Screen.home)
					Label("Sessions", systemImage: "film.stack").badge(app.sessions.count).tag(Screen.sessions)
					Label("Trends", systemImage: "chart.xyaxis.line").tag(Screen.trends)
				}
				if let workspace = app.workspace {
					Section("Open Video") {
						Button { app.screen = .player } label: {
							Label(workspace.info.url.lastPathComponent, systemImage: "play.circle").lineLimit(1)
						}
						.help(workspace.info.url.path)
					}
				}
				if !app.drafts.isEmpty {
					Section("Drafts") {
						ForEach(app.drafts, id: \.fingerprint) { draft in
							Button { app.resume(draft) } label: {
								Label(draft.session.title, systemImage: "pencil.line").lineLimit(1)
							}
							.contextMenu {
								Button("Resume") { app.resume(draft) }
								Button("Discard", role: .destructive) { app.discard(draft) }
							}
						}
					}
				}
			}
			.listStyle(.sidebar)
			.navigationSplitViewColumnWidth(min: 175, ideal: 218, max: 290)
			.safeAreaInset(edge: .bottom) {
				VStack(alignment: .leading, spacing: 15) {
					Button("Import Backup…", systemImage: "square.and.arrow.down") { app.importBackup() }
					Button("Keyboard Shortcuts", systemImage: "keyboard") { app.showKeybinds = true }
				}
				.buttonStyle(.plain).foregroundStyle(.secondary)
				.frame(maxWidth: .infinity, alignment: .leading).padding(20)
			}
		} detail: {
			Group {
				switch app.screen {
				case .sessions: SessionsView()
				case .trends: TrendsView()
				default: HomeView()
				}
			}
			.navigationTitle(app.screen == .sessions ? "Sessions" : app.screen == .trends ? "Trends" : "Airtime")
			.toolbar {
				ToolbarItem {
					Menu("Library Options", systemImage: "ellipsis") {
						Button("Import Backup…") { app.importBackup() }
						Button("Export All Sessions…") { app.export(app.sessions) }.disabled(app.sessions.isEmpty)
						Button("Show Sessions in Finder") { NSWorkspace.shared.activateFileViewerSelecting([app.store.root]) }
					}
				}
				if app.screen != .home || !app.sessions.isEmpty || !app.drafts.isEmpty {
					ToolbarItem {
						Button("Open Video…", systemImage: "plus") { app.chooseVideo() }
							.labelStyle(.titleAndIcon).buttonStyle(.glassProminent)
							.help("Open a video (⌘O) or drag one into this window")
					}
				}
			}
		}
	}
}

struct HomeView: View {
	@Environment(AppModel.self) private var app

	var body: some View {
		if app.sessions.isEmpty && app.drafts.isEmpty {
			welcome
		} else {
			ScrollView {
				VStack(alignment: .leading, spacing: 34) {
					if !app.drafts.isEmpty {
						VStack(alignment: .leading, spacing: 12) {
							Text("Continue Marking").font(.title2.bold())
							ForEach(app.drafts, id: \.fingerprint) { draft in
								HStack {
									VStack(alignment: .leading, spacing: 3) {
										Text(draft.session.title).font(.headline)
										Text("\(draft.session.marks.count) marks · Edited \(isoDate(draft.updatedAt)?.dateTime ?? "")")
											.foregroundStyle(.secondary)
									}
									Spacer()
									Button("Discard", role: .destructive) { app.discard(draft) }.buttonStyle(.borderless)
									Button("Resume") { app.resume(draft) }
								}
							}
						}
					}
					if let group = latestGroup(trendGroups(app.sessions)), let latest = group.points.last {
						FlightOverview(group: group, latest: latest)
					}
					if !app.sessions.isEmpty {
						VStack(alignment: .leading, spacing: 8) {
							HStack {
								Text("Recent Sessions").font(.title2.bold())
								Spacer()
								Button("Show All") { app.screen = .sessions }.buttonStyle(.link)
							}
							SessionRows(sessions: Array(app.sessions.sorted { $0.recordedAt > $1.recordedAt }.prefix(4)))
						}
					}
				}
				.libraryMargins()
			}
		}
	}

	private var welcome: some View {
		VStack(spacing: 22) {
			FlightDiagram().frame(width: 330, height: 106).accessibilityHidden(true)
			VStack(spacing: 8) {
				Text("Time Your Jumps").font(.largeTitle.bold())
				Text("Drag a video here, then step through it frame by frame.").foregroundStyle(.secondary)
			}
			Button("Open Video…", systemImage: "folder") { app.chooseVideo() }
				.buttonStyle(.glassProminent).controlSize(.extraLarge)
			VStack(alignment: .leading, spacing: 13) {
				ForEach(MarkStep.allCases, id: \.self) { step in
					HStack {
						Image(systemName: step.symbol).foregroundStyle(Color.accentColor).frame(width: 22)
						Text(step.label(.approach)).font(.headline).frame(width: 82, alignment: .leading)
						Text(step.definition(.approach)).foregroundStyle(.secondary)
					}
				}
				Text("Takeoff and landing measure flight time. Add the plant step for contact time and RSI.")
					.foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
			}
			.frame(width: 422, alignment: .leading).padding(.top, 16)
			Label("Videos stay on your Mac", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity)
	}
}

extension View {
	func libraryMargins() -> some View {
		frame(maxWidth: 904, alignment: .leading)
			.padding(.horizontal, 44).padding(.vertical, 36)
			.frame(maxWidth: .infinity)
	}
}

extension MarkStep {
	var symbol: String {
		switch self {
		case .plant: "shoeprints.fill"
		case .takeoff: "arrow.up.forward"
		case .landing: "arrow.down.forward"
		}
	}
}

private struct FlightDiagram: View {
	var body: some View {
		Canvas { context, size in
			let y = size.height - 10
			let width = size.width
			let takeoff = width * 0.26
			var path = Path()
			path.move(to: CGPoint(x: 8, y: y))
			path.addLine(to: CGPoint(x: takeoff, y: y))
			path.addQuadCurve(to: CGPoint(x: width - 8, y: y), control: CGPoint(x: (takeoff + width - 8) / 2, y: -y + 28))
			context.stroke(path, with: .linearGradient(Gradient(colors: [.orange, .blue, .cyan]), startPoint: .zero,
				endPoint: CGPoint(x: width, y: 0)), lineWidth: 4)
			for x in [8, takeoff, width - 8] {
				context.fill(Path(ellipseIn: CGRect(x: x - 7, y: y - 7, width: 14, height: 14)), with: .color(x == takeoff ? .blue : .orange))
			}
		}
	}
}

private struct FlightOverview: View {
	@Environment(AppModel.self) private var app
	let group: TrendGroup
	let latest: TrendPoint

	var body: some View {
		VStack(alignment: .leading, spacing: 12) {
			HStack {
				Text("Flight Time").font(.title2.bold())
				Text(group.label).foregroundStyle(.secondary)
				Spacer()
				Button("View Trends") { app.screen = .trends }.buttonStyle(.link)
			}
			Measure(value: String(Int(latest.best.flightMs.rounded())), size: 64, weight: .bold)
			HStack {
				Text("Best on \(latest.date.mediumDate)").foregroundStyle(.secondary)
				if let first = group.points.first, first.id != latest.id {
					let delta = Int((latest.best.flightMs - first.best.flightMs).rounded())
					Text("\(delta >= 0 ? "+" : "−")\(abs(delta)) ms since \(first.date.mediumDate)").fontWeight(.medium)
				}
			}
			if group.points.count > 1 {
				let values = group.points.map { $0.best.flightMs }
				let lower = max(0, (values.min() ?? 0) - 24)
				let upper = (values.max() ?? 0) + 24
				Chart(group.points) { point in
					let x = PlottableValue.value("Recorded", point.date)
					let y = PlottableValue.value("Best flight (ms)", point.best.flightMs)
					AreaMark(x: x, yStart: .value("Minimum", lower), yEnd: y).interpolationMethod(.monotone)
						.foregroundStyle(LinearGradient(colors: [.blue.opacity(0.24), .blue.opacity(0)], startPoint: .top, endPoint: .bottom))
					LineMark(x: x, y: y).interpolationMethod(.monotone).lineStyle(.init(lineWidth: 3)).foregroundStyle(.blue)
					PointMark(x: x, y: y).foregroundStyle(.blue).symbolSize(point.id == latest.id ? 85 : 26)
				}
				.chartXScale(range: .plotDimension(startPadding: 6, endPadding: 12))
				.chartYScale(domain: lower...upper)
				.chartXAxis { AxisMarks(values: .automatic(desiredCount: 6)) { AxisValueLabel(format: .dateTime.month(.abbreviated).day()) } }
				.frame(height: 158).padding(.top, 10)
			}
		}
	}
}
