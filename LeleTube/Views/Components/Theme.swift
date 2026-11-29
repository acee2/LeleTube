import SwiftUI
import UIKit

// MARK: - Liquid Glass

extension View {
    /// Liquid Glass on iOS 26, translucent material before.
    @ViewBuilder
    func glass<S: Shape>(in shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.glassEffect(Self.glassStyle(interactive: interactive, tint: tint), in: shape)
        } else {
            self.legacyGlass(in: shape, tint: tint)
        }
        #else
        self.legacyGlass(in: shape, tint: tint)
        #endif
    }

    func glassCapsule(interactive: Bool = false, tint: Color? = nil) -> some View {
        glass(in: Capsule(), interactive: interactive, tint: tint)
    }

    func glassCircle(interactive: Bool = true) -> some View {
        glass(in: Circle(), interactive: interactive)
    }

    func glassCard(radius: CGFloat = 22) -> some View {
        glass(in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private static func glassStyle(interactive: Bool, tint: Color?) -> Glass {
        var g = Glass.regular
        if let tint { g = g.tint(tint) }
        if interactive { g = g.interactive() }
        return g
    }
    #endif

    private func legacyGlass<S: Shape>(in shape: S, tint: Color?) -> some View {
        self
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    if let tint { shape.fill(tint.opacity(0.55)) }
                    shape.fill(
                        LinearGradient(colors: [.white.opacity(0.14), .white.opacity(0.02)],
                                       startPoint: .top, endPoint: .bottom)
                    )
                    shape.strokeBorderCompat(Color.white.opacity(0.16), lineWidth: 0.7)
                }
            }
            .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
    }
}

private extension Shape {
    func strokeBorderCompat(_ color: Color, lineWidth: CGFloat) -> some View {
        self.stroke(color, lineWidth: lineWidth)
    }
}

// MARK: - Motion

extension Animation {
    static let lele = Animation.spring(response: 0.38, dampingFraction: 0.86)
    static let leleSnappy = Animation.spring(response: 0.26, dampingFraction: 0.82)
}

/// Gentle press feedback used by every tappable card/button.
struct PressableStyle: ButtonStyle {
    var scale: CGFloat = 0.965
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(.leleSnappy, value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == PressableStyle {
    static var pressable: PressableStyle { PressableStyle() }
}

enum Haptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func soft() { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
}

// MARK: - Background

/// Deep, slightly coloured backdrop that makes the glass read well.
struct LeleBackground: View {
    var body: some View {
        ZStack {
            Color(red: 0.035, green: 0.035, blue: 0.045)
            RadialGradient(colors: [Color(red: 0.32, green: 0.30, blue: 0.42).opacity(0.35), .clear],
                           center: .topLeading, startRadius: 10, endRadius: 520)
            RadialGradient(colors: [Color(red: 0.18, green: 0.26, blue: 0.40).opacity(0.28), .clear],
                           center: .bottomTrailing, startRadius: 10, endRadius: 560)
        }
        .ignoresSafeArea()
    }
}

/// Blurred, colour-rich glow from a thumbnail (YouTube "ambient mode"-like).
struct AmbientGlow: View {
    let url: URL?
    var body: some View {
        Thumb(url: url)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .blur(radius: 60, opaque: true)
            .saturation(1.4)
            .opacity(0.45)
            .overlay(LinearGradient(colors: [.clear, Color.black.opacity(0.9)], startPoint: .top, endPoint: .bottom))
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

/// Glass icon button (search, close, etc.).
struct GlassIconButton: View {
    let systemName: String
    var size: CGFloat = 40
    let action: () -> Void
    var body: some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: size * 0.42, weight: .semibold))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .glassCircle()
    }
}

extension View {
    /// Translucent sheet background where available (iOS 16.4+).
    @ViewBuilder
    func sheetGlass() -> some View {
        if #available(iOS 16.4, *) {
            self.presentationBackground(.ultraThinMaterial)
                .presentationCornerRadius(32)
        } else {
            self
        }
    }
}
