import AirtimeKit
import SwiftUI

enum Theme {
	static let takeoff = Color.blue
	static let landing = Color.orange
	static let fg = Color.primary
	static let fgMuted = Color.secondary

	static func number(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
		.system(size: size, weight: weight, design: .rounded).monospacedDigit()
	}
}

func ms(_ seconds: Double) -> String { String(Int((seconds * 1000).rounded())) }

/// Keep the unit attached while the number changes.
struct Measure: View {
	var value: String
	var size: CGFloat
	var unit = "ms"
	var weight: Font.Weight = .semibold
	var color = Theme.fg

	var body: some View {
		HStack(alignment: .firstTextBaseline, spacing: size * 0.11) {
			Text(value).font(Theme.number(size, weight: weight)).foregroundStyle(color)
			Text(unit).font(.system(size: max(11, size * 0.43), weight: .regular)).foregroundStyle(Theme.fgMuted)
		}
		.fixedSize()
		.accessibilityElement(children: .combine)
	}
}

extension Date {
	var mediumDate: String { formatted(.dateTime.month(.abbreviated).day().year()) }
	var dateTime: String { formatted(.dateTime.month(.abbreviated).day().year().hour().minute()) }
}

func isoDate(_ iso: String) -> Date? { ISODate.date(iso) }

/// Keep white transport symbols legible against any frame. The opaque alternative
/// also avoids a backdrop sample when transparency is reduced.
private struct VideoGlass: ViewModifier {
	@Environment(\.accessibilityReduceTransparency) private var reduceTransparency
	@Environment(\.colorSchemeContrast) private var contrast
	@Environment(\.accessibilityReduceMotion) private var reduceMotion
	var tint: Color?
	var interactive: Bool

	func body(content: Content) -> some View {
		Group {
			if reduceTransparency || contrast == .increased {
				content.background(tint == nil ? Color.black : Color(red: 0, green: 0.23, blue: 0.64), in: Capsule())
					.overlay(Capsule().strokeBorder(.white, lineWidth: contrast == .increased ? 2 : 1))
			} else {
				// The glass is its own view behind the content, not an effect on it: then a
				// label changing (Mark → Edit at every mark) leaves the glass alone instead of
				// rebuilding it.
				content.background { VideoGlassCapsule(tint: tint, interactive: interactive && !reduceMotion) }
			}
		}
		.foregroundStyle(.white)
		.environment(\.colorScheme, .dark)
	}
}

/// Clear glass samples the actual picture. Its tint is suppressed in inactive windows, so a
/// fill above it provides a contrast floor for the symbols too. The glass itself depends on
/// nothing that changes, so a new tint (Mark → Edit) repaints only the fill.
private struct VideoGlassCapsule: View {
	var tint: Color?
	var interactive: Bool

	var body: some View {
		ZStack {
			GlassLayer(interactive: interactive)
			Capsule().fill(tint ?? .black.opacity(0.56))
			GlassSheen()
		}
		.environment(\.colorScheme, .dark)
	}
}

private struct GlassLayer: View {
	var interactive: Bool

	var body: some View {
		Color.clear.glassEffect(.clear.interactive(interactive), in: Capsule())
	}
}

private struct GlassSheen: View {
	var body: some View {
		Capsule().fill(LinearGradient(colors: [.white.opacity(0.16), .clear, .white.opacity(0.045)],
			startPoint: .top, endPoint: .bottom))
			.overlay {
				// Preserve the edge of the glass against pure black letterboxing.
				Capsule().strokeBorder(
					LinearGradient(colors: [.white.opacity(0.64), .white.opacity(0.12), .white.opacity(0.42)],
						startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
			}
	}
}

extension View {
	func videoGlass(tint: Color? = nil, interactive: Bool = false) -> some View {
		modifier(VideoGlass(tint: tint, interactive: interactive))
	}
}

/// The floating control bar under the video: one Liquid Glass platter, as in the system
/// player. Everything inside it is drawn plainly, so glass never sits on glass.
private struct ControlBarGlass: ViewModifier {
	@Environment(\.accessibilityReduceTransparency) private var reduceTransparency
	@Environment(\.colorSchemeContrast) private var contrast

	func body(content: Content) -> some View {
		let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
		if reduceTransparency || contrast == .increased {
			content.background(Color(nsColor: .windowBackgroundColor), in: shape)
				.overlay(shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.6 : 0.15), lineWidth: 1))
		} else {
			content.glassEffect(.regular, in: shape)
				.shadow(color: .black.opacity(0.12), radius: 14, y: 4)
		}
	}
}

extension View {
	func controlBarGlass() -> some View { modifier(ControlBarGlass()) }
}
