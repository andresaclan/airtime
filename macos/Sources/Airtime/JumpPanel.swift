import AVFoundation
import AirtimeKit
import SwiftUI

enum Hint {
	static let defaults: UserDefaults = {
		guard ProcessInfo.processInfo.environment["AIRTIME_SCRIPT"] != nil else { return .standard }
		let suite = "app.airtime.script.hints"
		let defaults = UserDefaults(suiteName: suite) ?? .standard
		defaults.removePersistentDomain(forName: suite)
		return defaults
	}()

	static let hiddenKey = "markingGuideHidden"
	static let measuredKey = "measuredJumps"

	/// Counts a newly measured jump; the hint retires after three.
	static func noteMeasuredJump() {
		let count = defaults.integer(forKey: measuredKey) + 1
		defaults.set(count, forKey: measuredKey)
		if count >= hintRetiresAfter { defaults.set(true, forKey: hiddenKey) }
	}

	static func show() {
		defaults.set(false, forKey: hiddenKey)
		defaults.set(0, forKey: measuredKey)
	}
}

extension JumpUnit {
	var reactiveStrength: String {
		guard let takeoff, let value = rsi(Jump(takeoff: takeoff, landing: landing, contact: contact, flight: flight)) else { return "—" }
		return String(format: "%.2f", value)
	}
}

struct JumpReadout: View {
	let workspace: Workspace
	@Binding var reviewing: Bool

	var body: some View {
		HStack(spacing: 14) {
			FlightReadout(workspace: workspace, reviewing: $reviewing)
			JumpList(workspace: workspace)
			UndoButtons(workspace: workspace)
		}
		.labelStyle(.iconOnly).buttonStyle(.plain)
	}
}

/// The jump at the playhead and its flight. The only part of the readout that changes as the
/// playhead moves between jumps.
private struct FlightReadout: View {
	let workspace: Workspace
	@Binding var reviewing: Bool

	var body: some View {
		let active = workspace.activeUnit
		let number = (workspace.activeUnitIndex ?? 0) + 1
		Button {
			reviewing.toggle()
		} label: {
			VStack(alignment: .leading, spacing: 0) {
				HStack(spacing: 5) {
					Text("Jump \(number) · Flight").font(.callout.weight(.medium))
					Image(systemName: reviewing ? "chevron.down" : "chevron.up").font(.caption.bold())
				}
				.foregroundStyle(.secondary).fixedSize()
				if let flight = active?.flight {
					Measure(value: ms(flight.realSeconds), size: 38, weight: .bold)
				} else {
					Measure(value: "—", size: 38)
				}
			}
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain).help("Show or hide jump details (J)")
	}
}

/// Every jump, to go to one. Its menu is rebuilt only when the marks change: rebuilding a
/// menu is costly, and the playhead moving must never do it.
private struct JumpList: View {
	let workspace: Workspace

	var body: some View {
		let units = workspace.units
		let unpaired = workspace.unpaired
		Menu {
			let completed = units.filter { $0.flight != nil }
			let best = bestUnit(units)
			ForEach(Array(units.enumerated()), id: \.element.id) { i, unit in
				let label = bestFlightLabel(unit, completed: completed, best: best)
				let flight = unit.flight.map { "\(ms($0.realSeconds)) ms" } ?? "Incomplete"
				Button("Jump \(i + 1) · \(flight)  \(label)") {
					if let mark = unit.takeoff ?? unit.plant { workspace.seek(to: mark) }
				}
			}
			if !unpaired.isEmpty {
				Section("Unpaired Marks") {
					ForEach(unpaired) { mark in
						Button("\(workspace.markName(mark)) · \(formatClock(mark.time))") { workspace.seek(to: mark) }
					}
				}
			}
		} label: {
			Image(systemName: unpaired.isEmpty ? "list.bullet" : "exclamationmark.triangle")
		}
		.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(workspace.marks.isEmpty)
		.help(unpaired.isEmpty ? "Go to jump" : "\(unpaired.count) unpaired marks")
	}
}

private struct UndoButtons: View {
	let workspace: Workspace

	var body: some View {
		Button("Undo", systemImage: "arrow.uturn.backward") { workspace.undo() }
			.disabled(workspace.history.isEmpty).help("Undo (⌘Z)")
		if !workspace.future.isEmpty {
			Button("Redo", systemImage: "arrow.uturn.forward") { workspace.redo() }.help("Redo (⇧⌘Z)")
		}
	}
}

/// Optional comparison strip. Only the expanded strip requests stills, never the playback path.
struct JumpPanel: View {
	let workspace: Workspace

	var body: some View {
		let units = workspace.units
		let active = workspace.activeUnit
		let completed = units.filter { $0.flight != nil }
		HStack(spacing: 26) {
			VStack(alignment: .leading, spacing: 6) {
				if let active, completed.count > 1 {
					let label = bestFlightLabel(active, completed: completed, best: bestUnit(units))
					if !label.isEmpty { Label(label, systemImage: "trophy.fill").font(.headline) }
				}
				if let contact = active?.contact {
					Text("Contact  \(ms(contact.realSeconds)) ms")
					Text("RSI  \(active?.reactiveStrength ?? "—")")
				} else {
					Text("Mark a \(plantLabel(workspace.jumpType).lowercased()) before takeoff to measure contact.")
						.fixedSize(horizontal: false, vertical: true)
				}
			}
			.foregroundStyle(.secondary).monospacedDigit().frame(width: 155, alignment: .leading)
			ForEach(MarkStep.allCases, id: \.self) { step in
				let mark = step == .plant ? active?.plant : step == .takeoff ? active?.takeoff : active?.landing
				Button {
					if let mark { workspace.seek(to: mark) }
				} label: {
					VStack(alignment: .leading, spacing: 6) {
						MarkStill(workspace: workspace, mark: mark)
							.frame(height: 92)
							.overlay {
								if let mark, workspace.markOnFrame?.id == mark.id {
									RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3)
								}
							}
						HStack {
							Label(step.label(workspace.jumpType), systemImage: step.symbol).font(.headline)
							Spacer()
							Text(mark.map { workspace.timing.clock(ofFrame: workspace.timing.frame(ofMarkTime: $0.time)) } ?? "Not marked")
								.monospacedDigit().foregroundStyle(.secondary)
						}
					}
					.contentShape(Rectangle())
				}
				.buttonStyle(.plain).disabled(mark == nil).help(step.definition(workspace.jumpType))
			}
		}
		.frame(maxWidth: 1000)
	}
}

private struct MarkStill: View {
	let workspace: Workspace
	let mark: Mark?
	@State private var image: CGImage?

	var body: some View {
		Rectangle().fill(Color.primary.opacity(0.06))
			.overlay {
				if let image {
					Image(decorative: image, scale: 1).resizable().scaledToFit()
				} else {
					Image(systemName: "film").foregroundStyle(.secondary)
				}
			}
			.clipShape(RoundedRectangle(cornerRadius: 10))
			.task(id: mark) {
				image = nil
				guard let mark else { return }
				// Skip jumps swept over in a drag. Use a separate reader and the same frame
				// midpoint and edit gap as playback, without seeking the live player.
				do {
					try await Task.sleep(for: .milliseconds(120))
					let timing = workspace.timing
					let frame = timing.frame(ofMarkTime: mark.time)
					let time = timing.seekTime(ofFrame: frame, duration: workspace.info.duration) + timing.editGap
					let generator = AVAssetImageGenerator(asset: AVURLAsset(url: workspace.info.url))
					generator.appliesPreferredTrackTransform = true
					generator.maximumSize = CGSize(width: 520, height: 260)
					generator.requestedTimeToleranceBefore = .zero
					generator.requestedTimeToleranceAfter = .zero
					let still = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600_000)).image
					try Task.checkCancellation()
					image = still
				} catch {
					// The timestamp remains a working seek target even without a still.
				}
			}
	}
}
