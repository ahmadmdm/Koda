import SwiftUI
import UIKit

/// The app's visual identity. `standard` is the app's own Liquid Glass language; `expressive` is
/// Koda for Android's Material 3 Expressive look: a full tonal colour system, Material typography,
/// expressive shapes that morph under the finger, and Material's spring motion.
nonisolated enum VisualStyle: String, CaseIterable, Identifiable, Sendable {
    case standard, expressive

    static let storageKey = "visualStyle"

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .standard: "A! (Default)"
        case .expressive: "Material 3 Expressive"
        }
    }
}

/// Material 3 Expressive's complete colour scheme, built the way Android's `SchemeExpressive`
/// builds it: key colours come from OKLCH tonal palettes generated from the palette's seed, roles
/// follow Material's tone assignments, and pages carry Material's tinted surfaces (matching the
/// Android app's `withTintedPages` / `toAmoled` behaviour).
nonisolated struct M3Scheme: Equatable, Sendable {
    let dark: Bool
    /// True when the pure-black (AMOLED) dark surfaces are in effect.
    let amoled: Bool

    // Primary
    let primary, onPrimary, primaryContainer, onPrimaryContainer, inversePrimary, surfaceTint: Color
    // Secondary
    let secondary, onSecondary, secondaryContainer, onSecondaryContainer: Color
    // Tertiary
    let tertiary, onTertiary, tertiaryContainer, onTertiaryContainer: Color
    // Error
    let error, onError, errorContainer, onErrorContainer: Color
    // Surfaces
    let background, onBackground, surface, onSurface, surfaceVariant, onSurfaceVariant: Color
    let surfaceDim, surfaceBright: Color
    let surfaceContainerLowest, surfaceContainerLow, surfaceContainer, surfaceContainerHigh, surfaceContainerHighest: Color
    // Utility
    let outline, outlineVariant, inverseSurface, inverseOnSurface, scrim: Color
    // Fixed accent roles: the same in light and dark, for content whose colour must not flip.
    let primaryFixed, primaryFixedDim, onPrimaryFixed, onPrimaryFixedVariant: Color
    let secondaryFixed, secondaryFixedDim, onSecondaryFixed, onSecondaryFixedVariant: Color
    let tertiaryFixed, tertiaryFixedDim, onTertiaryFixed, onTertiaryFixedVariant: Color

    static let amoledKey = "m3Amoled"

    init(seed: (r: Double, g: Double, b: Double), dark: Bool, amoled: Bool = false) {
        self.dark = dark
        self.amoled = amoled && dark
        let p = MaterialPalettes(seed: seed)
        func tone(_ palette: MaterialTonalPalette, _ value: Double) -> Color { palette.color(tone: value) }

        if dark {
            primary = tone(p.primary, 80); onPrimary = tone(p.primary, 20)
            primaryContainer = tone(p.primary, 30); onPrimaryContainer = tone(p.primary, 90)
            inversePrimary = tone(p.primary, 40); surfaceTint = tone(p.primary, 80)
            secondary = tone(p.secondary, 80); onSecondary = tone(p.secondary, 20)
            secondaryContainer = tone(p.secondary, 30); onSecondaryContainer = tone(p.secondary, 90)
            tertiary = tone(p.tertiary, 80); onTertiary = tone(p.tertiary, 20)
            tertiaryContainer = tone(p.tertiary, 30); onTertiaryContainer = tone(p.tertiary, 90)
            error = tone(p.error, 80); onError = tone(p.error, 20)
            errorContainer = tone(p.error, 30); onErrorContainer = tone(p.error, 90)
            onBackground = tone(p.neutral, 90); onSurface = tone(p.neutral, 90)
            surfaceVariant = tone(p.neutralVariant, 30); onSurfaceVariant = tone(p.neutralVariant, 80)
            inverseSurface = tone(p.neutral, 90); inverseOnSurface = tone(p.neutral, 20)
            outline = tone(p.neutralVariant, 60); outlineVariant = tone(p.neutralVariant, 30)
        } else {
            primary = tone(p.primary, 40); onPrimary = tone(p.primary, 100)
            primaryContainer = tone(p.primary, 90); onPrimaryContainer = tone(p.primary, 10)
            inversePrimary = tone(p.primary, 80); surfaceTint = tone(p.primary, 40)
            secondary = tone(p.secondary, 40); onSecondary = tone(p.secondary, 100)
            secondaryContainer = tone(p.secondary, 90); onSecondaryContainer = tone(p.secondary, 10)
            tertiary = tone(p.tertiary, 40); onTertiary = tone(p.tertiary, 100)
            tertiaryContainer = tone(p.tertiary, 90); onTertiaryContainer = tone(p.tertiary, 10)
            error = tone(p.error, 40); onError = tone(p.error, 100)
            errorContainer = tone(p.error, 90); onErrorContainer = tone(p.error, 10)
            onBackground = tone(p.neutral, 10); onSurface = tone(p.neutral, 10)
            surfaceVariant = tone(p.neutralVariant, 90); onSurfaceVariant = tone(p.neutralVariant, 30)
            inverseSurface = tone(p.neutral, 20); inverseOnSurface = tone(p.neutral, 95)
            outline = tone(p.neutralVariant, 50); outlineVariant = tone(p.neutralVariant, 80)
        }
        scrim = .black

        primaryFixed = tone(p.primary, 90); primaryFixedDim = tone(p.primary, 80)
        onPrimaryFixed = tone(p.primary, 10); onPrimaryFixedVariant = tone(p.primary, 30)
        secondaryFixed = tone(p.secondary, 90); secondaryFixedDim = tone(p.secondary, 80)
        onSecondaryFixed = tone(p.secondary, 10); onSecondaryFixedVariant = tone(p.secondary, 30)
        tertiaryFixed = tone(p.tertiary, 90); tertiaryFixedDim = tone(p.tertiary, 80)
        onTertiaryFixed = tone(p.tertiary, 10); onTertiaryFixedVariant = tone(p.tertiary, 30)

        // Tinted pages: light mode's page sits below the (brighter) cards, while dark mode keeps
        // Material's deep surface as the page so cards and system list cells read as raised tonal
        // surfaces above it. Dark AMOLED swaps the page to true black, like Android's `toAmoled`.
        let bg: Color, surf: Color, sDim: Color, sBright: Color
        let lowest: Color, low: Color, container: Color, high: Color, highest: Color
        if self.amoled {
            bg = .black; surf = .black; sDim = .black; sBright = tone(p.neutral, 24)
            lowest = .black
            low = M3Scheme.rgb(0x0A0A0A); container = M3Scheme.rgb(0x101010)
            high = M3Scheme.rgb(0x181818); highest = M3Scheme.rgb(0x202020)
        } else {
            let page = tone(p.neutral, dark ? 6 : 94)
            let card = tone(p.neutral, dark ? 24 : 98)
            bg = page; surf = page; sDim = tone(p.neutral, dark ? 6 : 87); sBright = card
            lowest = tone(p.neutral, dark ? 4 : 100)
            low = M3Scheme.mix(page, card, 0.5)
            container = card
            if dark {
                high = M3Scheme.mix(card, onSurface, 0.06)
                highest = M3Scheme.mix(card, onSurface, 0.12)
            } else {
                high = M3Scheme.mix(tone(p.neutral, 92), onSurface, 0.05)
                highest = M3Scheme.mix(tone(p.neutral, 90), onSurface, 0.07)
            }
        }
        background = bg; surface = surf; surfaceDim = sDim; surfaceBright = sBright
        surfaceContainerLowest = lowest; surfaceContainerLow = low; surfaceContainer = container
        surfaceContainerHigh = high; surfaceContainerHighest = highest
    }

    /// Mixes two colours in linear light, like Material interpolating tonal swatches.
    nonisolated static func mix(_ a: Color, _ b: Color, _ t: Double) -> Color {
        let ua = UIColor(a), ub = UIColor(b)
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        ua.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        ub.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        func linear(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        func gamma(_ c: CGFloat) -> CGFloat { c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055 }
        let f = CGFloat(max(0, min(1, t)))
        let r = gamma(linear(ar) * (1 - f) + linear(br) * f)
        let g = gamma(linear(ag) * (1 - f) + linear(bg) * f)
        let bl = gamma(linear(ab) * (1 - f) + linear(bb) * f)
        return Color(UIColor(red: r, green: g, blue: bl, alpha: 1))
    }

    private static func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 0xFF) / 255,
              green: Double((hex >> 8) & 0xFF) / 255,
              blue: Double(hex & 0xFF) / 255)
    }
}

/// Caches generated Material schemes. `AppScene` re-evaluates its body for unrelated state, and
/// the artwork palette supplies a new seed with every cover: quantizing the seed to 8-bit sRGB and
/// keeping the last generated schemes avoids rebuilding dozens of gamut-mapped tonal colours each time.
@MainActor final class M3SchemeCache {
    static let shared = M3SchemeCache()

    private struct Key: Hashable {
        let r: UInt8, g: UInt8, b: UInt8
        let dark: Bool
        let amoled: Bool
    }

    private var values: [Key: M3Scheme] = [:]
    private var order: [Key] = []
    private let limit: Int

    init(limit: Int = 24) { self.limit = max(1, limit) }

    var cachedCount: Int { values.count }

    func scheme(seed: (r: Double, g: Double, b: Double), dark: Bool, amoled: Bool = false) -> M3Scheme {
        let key = Key(r: Self.quantize(seed.r), g: Self.quantize(seed.g), b: Self.quantize(seed.b),
                      dark: dark, amoled: amoled && dark)
        if let cached = values[key] { return cached }
        let quantized = (Double(key.r) / 255, Double(key.g) / 255, Double(key.b) / 255)
        let scheme = M3Scheme(seed: quantized, dark: dark, amoled: amoled)
        values[key] = scheme
        order.append(key)
        while order.count > limit {
            values[order.removeFirst()] = nil
        }
        return scheme
    }

    func removeAll() {
        values.removeAll()
        order.removeAll()
    }

    private static func quantize(_ component: Double) -> UInt8 {
        UInt8(max(0, min(255, (component * 255).rounded())))
    }
}

extension EnvironmentValues {
    /// Non-nil while the Material 3 Expressive style is on; components read it to swap their
    /// Liquid Glass surface for tonal Material shapes and colours.
    @Entry var m3: M3Scheme? = nil
}

// MARK: - Shapes

/// Material 3 Expressive's shape scale, matching the Android app's `ExpressiveShapes`.
enum M3Shapes {
    static let extraSmall: CGFloat = 8
    static let small: CGFloat = 12
    static let medium: CGFloat = 20
    static let large: CGFloat = 28
    static let extraLarge: CGFloat = 36
}

nonisolated enum M3ShapeKind: Equatable, Sendable {
    case circle, capsule
    case rounded(CGFloat)

    /// The corner radius at rest. 24 clamps to a full pill/circle on typical 40–48pt controls.
    var restCornerRadius: CGFloat {
        switch self {
        case .circle, .capsule: 24
        case .rounded(let radius): radius
        }
    }

    /// The tighter corner the control morphs into while pressed (Material's shape morph).
    var pressedCornerRadius: CGFloat {
        switch self {
        case .circle: 12
        case .capsule: 14
        case .rounded(let radius): max(8, radius * 0.72)
        }
    }
}

// MARK: - Motion

/// A spring spec used by the Material motion scheme: stiffness (k) and damping coefficient (c).
nonisolated struct M3Spring: Equatable, Sendable {
    var stiffness: Double
    var damping: Double
    var dampingRatio: Double { damping / (2 * sqrt(stiffness)) }
    var animation: Animation { .interpolatingSpring(mass: 1, stiffness: stiffness, damping: damping) }
}

/// Koda's Material 3 Expressive motion scheme (Compose's `MotionScheme.expressive`): bouncy
/// spatial springs (damping ratio 0.6) and critically damped effects springs (1.0).
enum M3Motion {
    enum Speed { case fast, standard, slow }

    static let fastSpatialSpec = M3Spring(stiffness: 800, damping: 33.94)
    static let defaultSpatialSpec = M3Spring(stiffness: 380, damping: 23.39)
    static let slowSpatialSpec = M3Spring(stiffness: 200, damping: 16.97)
    static let fastEffectsSpec = M3Spring(stiffness: 3800, damping: 123.29)
    static let defaultEffectsSpec = M3Spring(stiffness: 1600, damping: 80)
    static let slowEffectsSpec = M3Spring(stiffness: 800, damping: 56.57)

    static let fastSpatial = fastSpatialSpec.animation
    static let defaultSpatial = defaultSpatialSpec.animation
    static let slowSpatial = slowSpatialSpec.animation
    static let fastEffects = fastEffectsSpec.animation
    static let defaultEffects = defaultEffectsSpec.animation
    static let slowEffects = slowEffectsSpec.animation

    static func spatial(_ speed: Speed = .standard) -> Animation {
        switch speed {
        case .fast: fastSpatial
        case .standard: defaultSpatial
        case .slow: slowSpatial
        }
    }

    static func effects(_ speed: Speed = .standard) -> Animation {
        switch speed {
        case .fast: fastEffects
        case .standard: defaultEffects
        case .slow: slowEffects
        }
    }
}

// MARK: - Typography

/// One role of Material's type scale: size, weight, tracking and line height. The app's Thmanyah
/// Sans carries Material's scale so the theme keeps Koda's reading face.
struct M3TypeRole {
    let size: CGFloat
    let weight: Font.Weight
    let textStyle: Font.TextStyle
    let tracking: CGFloat
    let lineHeight: CGFloat

    var font: Font { KodaFont.sans(size, weight, textStyle) }
    /// Extra leading so wrapped lines sit on Material's line height.
    var lineSpacing: CGFloat { max(0, lineHeight - size * 1.2) }
}

/// Material 3 Expressive's emphasized type scale.
enum M3Type {
    static let displayLarge = M3TypeRole(size: 57, weight: .bold, textStyle: .largeTitle, tracking: -0.25, lineHeight: 64)
    static let displayMedium = M3TypeRole(size: 45, weight: .bold, textStyle: .largeTitle, tracking: 0, lineHeight: 52)
    static let displaySmall = M3TypeRole(size: 36, weight: .bold, textStyle: .largeTitle, tracking: 0, lineHeight: 44)
    static let headlineLarge = M3TypeRole(size: 32, weight: .bold, textStyle: .title, tracking: 0, lineHeight: 40)
    static let headlineMedium = M3TypeRole(size: 28, weight: .bold, textStyle: .title, tracking: 0, lineHeight: 36)
    static let headlineSmall = M3TypeRole(size: 24, weight: .bold, textStyle: .title2, tracking: 0, lineHeight: 32)
    static let titleLarge = M3TypeRole(size: 22, weight: .bold, textStyle: .title2, tracking: 0, lineHeight: 28)
    static let titleMedium = M3TypeRole(size: 16, weight: .semibold, textStyle: .headline, tracking: 0.15, lineHeight: 24)
    static let titleSmall = M3TypeRole(size: 14, weight: .semibold, textStyle: .subheadline, tracking: 0.1, lineHeight: 20)
    static let bodyLarge = M3TypeRole(size: 16, weight: .regular, textStyle: .body, tracking: 0.5, lineHeight: 24)
    static let bodyMedium = M3TypeRole(size: 14, weight: .regular, textStyle: .subheadline, tracking: 0.25, lineHeight: 20)
    static let bodySmall = M3TypeRole(size: 12, weight: .regular, textStyle: .caption, tracking: 0.4, lineHeight: 16)
    static let labelLarge = M3TypeRole(size: 14, weight: .semibold, textStyle: .subheadline, tracking: 0.1, lineHeight: 20)
    static let labelMedium = M3TypeRole(size: 12, weight: .semibold, textStyle: .caption, tracking: 0.5, lineHeight: 16)
    static let labelSmall = M3TypeRole(size: 11, weight: .semibold, textStyle: .caption2, tracking: 0.5, lineHeight: 16)

    static let all: [M3TypeRole] = [
        displayLarge, displayMedium, displaySmall,
        headlineLarge, headlineMedium, headlineSmall,
        titleLarge, titleMedium, titleSmall,
        bodyLarge, bodyMedium, bodySmall,
        labelLarge, labelMedium, labelSmall,
    ]
}

extension View {
    /// Applies a Material type role while the Expressive style is active; leaves the view untouched
    /// in the app's default style.
    @ViewBuilder func m3Font(_ role: M3TypeRole) -> some View {
        modifier(OptionalM3Font(role: role))
    }
}

private struct OptionalM3Font: ViewModifier {
    var role: M3TypeRole
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if m3 != nil {
            content.font(role.font).tracking(role.tracking)
        } else {
            content
        }
    }
}

// MARK: - Buttons and chips

/// Material's filled / tonal / outlined / elevated button, with the Expressive press response:
/// a spring shrink and a corner-radius shape morph toward the finger instead of a colour flash.
/// It reads SwiftUI's `controlSize` and `isEnabled`, so converted call sites keep their small /
/// large sizes and disabled dimming without per-button code.
struct M3ButtonStyle: ButtonStyle {
    enum Prominence { case filled, tonal, outlined, elevated }

    var m3: M3Scheme
    var kind: M3ShapeKind = .capsule
    var prominence: Prominence = .filled
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        M3ButtonBody(configuration: configuration, m3: m3, kind: kind, prominence: prominence, compact: compact)
    }
}

private struct M3ButtonBody: View {
    let configuration: ButtonStyleConfiguration
    var m3: M3Scheme
    var kind: M3ShapeKind
    var prominence: M3ButtonStyle.Prominence
    var compact: Bool
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled

    private var isCompact: Bool { compact || controlSize == .small || controlSize == .mini }
    private var isLarge: Bool { controlSize == .large || controlSize == .extraLarge }

    var body: some View {
        let pressed = configuration.isPressed
        let radius = pressed ? kind.pressedCornerRadius : kind.restCornerRadius
        let shape = RoundedRectangle(cornerRadius: radius, style: .circular)
        let minHeight: CGFloat = kind == .circle ? 44 : (isLarge ? 52 : (isCompact ? 36 : 40))
        configuration.label
            .font(isLarge ? M3Type.titleMedium.font : (isCompact ? M3Type.labelMedium.font : M3Type.labelLarge.font))
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, kind == .circle ? 0 : (isLarge ? 24 : (isCompact ? 14 : 20)))
            .padding(.vertical, kind == .circle ? 0 : (isLarge ? 14 : (isCompact ? 7 : 10)))
            .frame(minWidth: kind == .circle ? 44 : nil, minHeight: minHeight)
            .background(background, in: shape)
            .overlay {
                if prominence == .outlined { shape.strokeBorder(m3.outlineVariant, lineWidth: 1) }
            }
            .shadow(color: prominence == .elevated ? .black.opacity(0.18) : .clear, radius: 3, x: 0, y: 1)
            .scaleEffect(pressed ? 0.96 : 1)
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.38)
            .animation(M3Motion.fastSpatial, value: pressed)
    }

    private var background: Color {
        switch prominence {
        case .filled: m3.primary
        case .tonal: m3.secondaryContainer
        case .outlined: m3.surface
        case .elevated: m3.surfaceContainerHigh
        }
    }

    private var foreground: Color {
        switch prominence {
        case .filled: m3.onPrimary
        case .tonal: m3.onSecondaryContainer
        case .outlined: m3.onSurface
        case .elevated: m3.primary
        }
    }
}

/// Material's filter/choice chip: the chosen chip is a filled secondary container with a check, the
/// others are quiet tonal pills with a hairline outline. Pressing morphs the pill and scales it.
struct M3ChipButtonStyle: ButtonStyle {
    var m3: M3Scheme
    var selected: Bool
    var showsCheck = true

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: pressed ? 10 : 24, style: .circular)
        HStack(spacing: 6) {
            if selected, showsCheck {
                Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
            }
            configuration.label
        }
        .font(M3Type.labelLarge.font)
        .lineLimit(1)
        .foregroundStyle(selected ? m3.onSecondaryContainer : m3.onSurfaceVariant)
        .padding(.horizontal, 14)
        .frame(minHeight: 36)
        .background(selected ? m3.secondaryContainer : m3.surfaceContainerLow, in: shape)
        .overlay {
            if !selected { shape.strokeBorder(m3.outlineVariant, lineWidth: 1) }
        }
        .scaleEffect(pressed ? 0.95 : 1)
        .contentShape(shape)
        .animation(M3Motion.fastSpatial, value: pressed)
    }
}

/// Material's connected button group / segmented control. Selected options are filled tonal
/// containers with a check, unselected options outlined pills; the whole row springs between states.
struct M3SegmentedButtons<Value: Hashable>: View {
    var options: [(value: Value, title: LocalizedStringKey)]
    @Binding var selection: Value
    @Environment(\.m3) private var m3
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let m3 {
            HStack(spacing: 4) {
                ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                    let selected = option.value == selection
                    Button {
                        withAnimation(reduceMotion ? nil : M3Motion.fastSpatial) { selection = option.value }
                    } label: {
                        HStack(spacing: 5) {
                            if selected { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)) }
                            Text(option.title).lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(M3SegmentButtonStyle(m3: m3, selected: selected))
                    .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
                }
            }
            .padding(.vertical, 2)
        }
    }
}

private struct M3SegmentButtonStyle: ButtonStyle {
    var m3: M3Scheme
    var selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: pressed ? 12 : 22, style: .circular)
        configuration.label
            .font(M3Type.labelLarge.font)
            .foregroundStyle(selected ? m3.onSecondaryContainer : m3.onSurfaceVariant)
            .padding(.horizontal, 8)
            .frame(minHeight: 40)
            .background(selected ? m3.secondaryContainer : Color.clear, in: shape)
            .overlay {
                if !selected { shape.strokeBorder(m3.outlineVariant, lineWidth: 1) }
            }
            .scaleEffect(pressed ? 0.97 : 1)
            .contentShape(shape)
            .animation(M3Motion.fastSpatial, value: pressed)
    }
}

// MARK: - Progress and loading

/// A wavy line whose length is `progress` of the width: Material 3 Expressive's wave progress shape.
nonisolated struct M3WaveShape: Shape {
    var progress: CGFloat
    var phase: CGFloat
    var amplitude: CGFloat
    var wavelength: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(progress, phase) }
        set { progress = newValue.first; phase = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let width = rect.width * min(max(progress, 0), 1)
        var path = Path()
        guard width > 0.5 else { return path }
        let steps = max(2, Int(width / 1.5))
        let midY = rect.midY
        for i in 0...steps {
            let x = width * CGFloat(i) / CGFloat(steps)
            let angle = Double(x / max(1, wavelength) * .pi * 2 + phase)
            let y = midY + amplitude * CGFloat(sin(angle))
            if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
        }
        return path
    }
}

/// Material's wavy linear progress indicator, for in-progress media and download rows. The wave
/// only animates while it is on screen and Reduce Motion is off, so background cards and scrolled
/// previews don't keep a redraw loop alive.
struct M3WavyProgress: View {
    var fraction: Double
    var m3: M3Scheme
    var lineWidth: CGFloat = 5
    var amplitude: CGFloat = 2
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = 0
    @State private var isVisible = false

    var body: some View {
        GeometryReader { _ in
            ZStack(alignment: .leading) {
                M3WaveShape(progress: 1, phase: phase, amplitude: amplitude, wavelength: 22)
                    .stroke(m3.secondaryContainer, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
                M3WaveShape(progress: CGFloat(min(max(fraction, 0), 1)), phase: phase, amplitude: amplitude, wavelength: 22)
                    .stroke(m3.primary, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
                    .animation(reduceMotion ? nil : M3Motion.defaultSpatial, value: fraction)
            }
        }
        .onAppear {
            isVisible = true
            updateAnimation()
        }
        .onDisappear {
            isVisible = false
            stopAnimation()
        }
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            guard isVisible != visible else { return }
            isVisible = visible
            updateAnimation()
        }
        .onChange(of: reduceMotion) { _, _ in updateAnimation() }
        .accessibilityHidden(true)
    }

    private func updateAnimation() {
        if isVisible && !reduceMotion {
            phase = 0
            withAnimation(.linear(duration: 2.6).repeatForever(autoreverses: false)) { phase = .pi * 2 }
        } else {
            stopAnimation()
        }
    }

    private func stopAnimation() {
        withAnimation(.linear(duration: 0)) { phase = 0 }
    }
}

/// Material 3 Expressive's morphing loading indicator: one shape that springs between a circle, a
/// rounded square and colour containers instead of a system spinner.
struct M3LoadingIndicator: View {
    var m3: M3Scheme
    var size: CGFloat = 38
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Phase: Identifiable, Equatable {
        let id: Int
        let radius: CGFloat
        let color: Color
        let degrees: Double
        let scale: CGFloat
    }

    private var phases: [Phase] {
        [
            Phase(id: 0, radius: size * 0.5, color: m3.primary, degrees: 0, scale: 0.86),
            Phase(id: 1, radius: size * 0.22, color: m3.tertiary, degrees: 90, scale: 1.05),
            Phase(id: 2, radius: size * 0.44, color: m3.secondary, degrees: 180, scale: 0.90),
            Phase(id: 3, radius: size * 0.16, color: m3.primaryContainer, degrees: 270, scale: 1.02),
        ]
    }

    var body: some View {
        Group {
            if reduceMotion {
                // Still emblem instead of a morphing loop when Reduce Motion is on.
                RoundedRectangle(cornerRadius: size * 0.32, style: .circular)
                    .fill(m3.primary)
                    .frame(width: size, height: size)
                    .overlay {
                        Circle().fill(m3.tertiary).frame(width: size * 0.34, height: size * 0.34)
                    }
            } else {
                PhaseAnimator(phases) { phase in
                    RoundedRectangle(cornerRadius: phase.radius, style: .circular)
                        .fill(phase.color)
                        .frame(width: size, height: size)
                        .rotationEffect(.degrees(phase.degrees))
                        .scaleEffect(phase.scale)
                } animation: { phase in
                    phase.id == 0 ? M3Motion.fastSpatial : M3Motion.slowSpatial
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(Text("Loading"))
    }
}

// MARK: - Root and adaptive surfaces

/// Applies the Material 3 Expressive identity to the whole app: the scheme in the environment,
/// Material primary tint, page background, default type, UIKit bar chrome and shared components.
struct ExpressiveRootModifier: ViewModifier {
    var m3: M3Scheme?

    func body(content: Content) -> some View {
        if let m3 {
            content
                .environment(\.m3, m3)
                .tint(m3.primary)
                .background(m3.background.ignoresSafeArea())
                .onAppear { M3Appearance.apply(m3) }
                .onChange(of: m3) { _, new in M3Appearance.apply(new) }
                .onDisappear { M3Appearance.apply(nil) }
        } else {
            content
                .onAppear { M3Appearance.apply(nil) }
                .onChange(of: m3) { _, new in M3Appearance.apply(new) }
                .onDisappear { M3Appearance.apply(nil) }
        }
    }
}

extension View {
    func expressiveRoot(_ m3: M3Scheme?) -> some View { modifier(ExpressiveRootModifier(m3: m3)) }
}

/// Round icon buttons over artwork (`glassIconButton`): a tonal Material circle in Expressive that
/// morphs toward a rounded square as it is pressed.
struct AdaptiveGlassIconButton: ViewModifier {
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if let m3 {
            content
                .buttonStyle(M3ButtonStyle(m3: m3, kind: .circle, prominence: .tonal))
                .tint(m3.onSecondaryContainer)
        } else {
            content
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .tint(.primary)
        }
    }
}

/// A primary action button (`prominentButton`): glass in the default style, Material filled in
/// Expressive.
struct AdaptiveProminentButton: ViewModifier {
    @Environment(\.m3) private var m3
    var compact = false

    func body(content: Content) -> some View {
        if let m3 {
            content.buttonStyle(M3ButtonStyle(m3: m3, kind: .capsule, prominence: .filled, compact: compact))
        } else {
            content.buttonStyle(.glassProminent)
        }
    }
}

/// A chip in a row of filters (`filterChip`): the familiar glass pill, or Material's choice chip.
struct AdaptiveFilterChip: ViewModifier {
    var selected: Bool
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if let m3 {
            content.buttonStyle(M3ChipButtonStyle(m3: m3, selected: selected))
                .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            content.buttonStyle(selected ? AnyPrimitiveButtonStyle(.glassProminent) : AnyPrimitiveButtonStyle(.glass))
                .tint(selected ? nil : Color.primary)
                .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

/// A tonal secondary button: glass in the default style, Material's tonal container in Expressive.
struct AdaptiveTonalButton: ViewModifier {
    @Environment(\.m3) private var m3
    var compact = false

    func body(content: Content) -> some View {
        if let m3 {
            content.buttonStyle(M3ButtonStyle(m3: m3, kind: .capsule, prominence: .tonal, compact: compact))
        } else {
            content.buttonStyle(.glass)
        }
    }
}

/// A filled round action (the player's play/pause): glass in the default style, a Material filled
/// circle in Expressive that morphs to a rounded square while held.
struct AdaptiveFilledIconButton: ViewModifier {
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if let m3 {
            content.buttonStyle(M3ButtonStyle(m3: m3, kind: .circle, prominence: .filled))
        } else {
            content.buttonStyle(.glassProminent).buttonBorderShape(.circle)
        }
    }
}

/// Filled when prominent (Subscribe, Next, an unselected onboarding chip), tonal otherwise:
/// matches the app's selected/unselected glass buttons in Expressive.
struct AdaptiveProminentChoiceButton: ViewModifier {
    var prominent: Bool
    var compact = false
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if let m3 {
            content.buttonStyle(M3ButtonStyle(m3: m3, kind: .capsule,
                                              prominence: prominent ? .filled : .tonal, compact: compact))
        } else {
            content.buttonStyle(prominent ? AnyPrimitiveButtonStyle(.glassProminent) : AnyPrimitiveButtonStyle(.glass))
        }
    }
}

/// The capsule treatment used on floating notes and badges: Liquid Glass normally, a tonal Material
/// surface in Expressive.
struct AdaptiveCapsuleSurface: ViewModifier {
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if let m3 {
            content
                .background(m3.surfaceContainerHigh, in: Capsule())
                .overlay(Capsule().strokeBorder(m3.outlineVariant, lineWidth: 0.75))
        } else {
            content.glassEffect(.regular, in: .capsule)
        }
    }
}

/// A generic Liquid Glass surface — panels, round media buttons, pills — that becomes a tonal
/// Material surface in Expressive. `mediaOverlay` keeps the contents' white foreground readable by
/// putting a Material scrim (black at 38%) under it instead of a light page surface.
struct AdaptiveGlassSurface<S: InsettableShape>: ViewModifier {
    var shape: S
    var interactive = false
    var mediaOverlay = false
    var tint: Color? = nil
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if let m3 {
            material(content, m3: m3)
        } else {
            glass(content)
        }
    }

    @ViewBuilder private func material(_ content: Content, m3: M3Scheme) -> some View {
        if mediaOverlay {
            content
                .background { shape.fill(Color.black.opacity(0.38)) }
                .overlay { shape.strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75) }
                .contentShape(shape)
        } else {
            content
                .background { shape.fill(m3.surfaceContainerHigh) }
                .overlay { shape.strokeBorder(m3.outlineVariant.opacity(0.85), lineWidth: 0.75) }
                .contentShape(shape)
        }
    }

    @ViewBuilder private func glass(_ content: Content) -> some View {
        if let tint {
            if interactive {
                content.glassEffect(.regular.tint(tint).interactive(), in: shape)
            } else {
                content.glassEffect(.regular.tint(tint), in: shape)
            }
        } else if interactive {
            content.glassEffect(.regular.interactive(), in: shape)
        } else {
            content.glassEffect(.regular, in: shape)
        }
    }
}

extension View {
    func capsuleSurface() -> some View { modifier(AdaptiveCapsuleSurface()) }
    func prominentButton(compact: Bool = false) -> some View { modifier(AdaptiveProminentButton(compact: compact)) }
    func tonalButton(compact: Bool = false) -> some View { modifier(AdaptiveTonalButton(compact: compact)) }
    func filledIconButton() -> some View { modifier(AdaptiveFilledIconButton()) }
    func prominentButton(prominent: Bool, compact: Bool = false) -> some View {
        modifier(AdaptiveProminentChoiceButton(prominent: prominent, compact: compact))
    }
    func adaptiveGlass<S: InsettableShape>(in shape: S, interactive: Bool = false, mediaOverlay: Bool = false, tint: Color? = nil) -> some View {
        modifier(AdaptiveGlassSurface(shape: shape, interactive: interactive, mediaOverlay: mediaOverlay, tint: tint))
    }
}

/// Secondary text colour: Material's `onSurfaceVariant` in Expressive, the system secondary otherwise.
func m3SecondaryStyle(_ m3: M3Scheme?) -> AnyShapeStyle {
    if let m3 { AnyShapeStyle(m3.onSurfaceVariant) } else { AnyShapeStyle(.secondary) }
}

/// A list or form page background in Expressive: the system grouped background is hidden so the
/// tonal Material page colour shows through.
struct M3ListBackground: ViewModifier {
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if let m3 {
            content
                .scrollContentBackground(.hidden)
                .background(m3.background.ignoresSafeArea())
        } else {
            content
        }
    }
}

/// A sheet's background in Expressive: a raised tonal surface instead of the system grouped sheet.
struct M3SheetBackground: ViewModifier {
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if let m3 {
            content.presentationBackground(m3.surfaceContainerLow)
        } else {
            content
        }
    }
}

extension View {
    func m3ListBackground() -> some View { modifier(M3ListBackground()) }
    func m3SheetBackground() -> some View { modifier(M3SheetBackground()) }
    func m3PageBackground() -> some View { modifier(M3PageBackground()) }
}

/// Paints the Material page behind a scrollable screen whose container would otherwise show the
/// system background underneath it.
struct M3PageBackground: ViewModifier {
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if let m3 {
            content.background(m3.background.ignoresSafeArea())
        } else {
            content
        }
    }
}

// MARK: - UIKit chrome

/// Styles the navigation bar, tab bar and toolbar through UIKit's appearance proxies so the system
/// chrome takes Material's colours and Thmanyah's type, and restores the stock look when the
/// style is switched back off. Applied by `ExpressiveRootModifier`.
@MainActor enum M3Appearance {
    static func apply(_ m3: M3Scheme?) {
        let nav = UINavigationBar.appearance()
        let tab = UITabBar.appearance()
        let toolbar = UIToolbar.appearance()

        guard let m3 else {
            let stockNav = UINavigationBarAppearance()
            stockNav.configureWithDefaultBackground()
            nav.standardAppearance = stockNav
            nav.compactAppearance = stockNav
            nav.scrollEdgeAppearance = stockNav
            let stockTab = UITabBarAppearance()
            stockTab.configureWithDefaultBackground()
            tab.standardAppearance = stockTab
            tab.scrollEdgeAppearance = stockTab
            let stockBar = UIToolbarAppearance()
            stockBar.configureWithDefaultBackground()
            toolbar.standardAppearance = stockBar
            toolbar.scrollEdgeAppearance = stockBar
            return
        }

        let navAppearance = UINavigationBarAppearance()
        navAppearance.configureWithOpaqueBackground()
        navAppearance.backgroundColor = UIColor(m3.background)
        navAppearance.shadowColor = .clear
        navAppearance.titleTextAttributes = [
            .font: font(20, .semibold),
            .foregroundColor: UIColor(m3.onSurface),
        ]
        navAppearance.largeTitleTextAttributes = [
            .font: font(32, .bold),
            .foregroundColor: UIColor(m3.onSurface),
        ]
        let barButton = UIBarButtonItemAppearance(style: .plain)
        barButton.normal.titleTextAttributes = [.font: font(16, .semibold), .foregroundColor: UIColor(m3.primary)]
        barButton.highlighted.titleTextAttributes = [.font: font(16, .semibold), .foregroundColor: UIColor(m3.primary).withAlphaComponent(0.7)]
        navAppearance.buttonAppearance = barButton
        navAppearance.backButtonAppearance = barButton
        nav.standardAppearance = navAppearance
        nav.compactAppearance = navAppearance
        nav.scrollEdgeAppearance = navAppearance

        let tabAppearance = UITabBarAppearance()
        tabAppearance.configureWithOpaqueBackground()
        tabAppearance.backgroundColor = UIColor(m3.surfaceContainer)
        tabAppearance.shadowColor = UIColor(m3.outlineVariant).withAlphaComponent(0.5)
        for item in [tabAppearance.stackedLayoutAppearance, tabAppearance.inlineLayoutAppearance, tabAppearance.compactInlineLayoutAppearance] {
            item.normal.iconColor = UIColor(m3.onSurfaceVariant)
            item.normal.titleTextAttributes = [.font: font(11, .semibold), .foregroundColor: UIColor(m3.onSurfaceVariant)]
            item.selected.iconColor = UIColor(m3.primary)
            item.selected.titleTextAttributes = [.font: font(11, .bold), .foregroundColor: UIColor(m3.primary)]
            item.normal.badgeBackgroundColor = UIColor(m3.error)
            item.normal.badgeTextAttributes = [.font: font(11, .bold), .foregroundColor: UIColor(m3.onError)]
        }
        tab.standardAppearance = tabAppearance
        tab.scrollEdgeAppearance = tabAppearance
        tab.unselectedItemTintColor = UIColor(m3.onSurfaceVariant)
        tab.tintColor = UIColor(m3.primary)

        let barAppearance = UIToolbarAppearance()
        barAppearance.configureWithOpaqueBackground()
        barAppearance.backgroundColor = UIColor(m3.surfaceContainer)
        barAppearance.shadowColor = UIColor(m3.outlineVariant).withAlphaComponent(0.5)
        toolbar.standardAppearance = barAppearance
        toolbar.scrollEdgeAppearance = barAppearance
    }

    /// Thmanyah Sans at a UIKit size, falling back to the system face if the family is not loaded.
    private static func font(_ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
        let stem: String
        switch weight {
        case .bold, .heavy, .black: stem = "Bold"
        case .semibold: stem = "Bold"
        case .medium: stem = "Medium"
        default: stem = "Regular"
        }
        return UIFont(name: "thmanyahsans-\(stem)", size: size) ?? .systemFont(ofSize: size, weight: weight)
    }
}

// MARK: - Theme preview

/// A live specimen of the active Material scheme, shown in Settings › Appearance: tonal card,
/// wavy progress, type and the key colour swatches.
struct M3ThemePreview: View {
    var m3: M3Scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 12, style: .circular)
                    .fill(LinearGradient(colors: [m3.primary, m3.tertiary], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 44, height: 44)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(m3.onPrimary)
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Expressive preview")
                        .font(M3Type.titleMedium.font)
                        .foregroundStyle(m3.onSurface)
                    Text("Tonal colour, shapes and motion")
                        .font(M3Type.bodySmall.font)
                        .foregroundStyle(m3.onSurfaceVariant)
                }
                Spacer(minLength: 0)
            }
            M3WavyProgress(fraction: 0.62, m3: m3, lineWidth: 4, amplitude: 1.5)
                .frame(height: 8)
            HStack(spacing: 8) {
                swatch(m3.primary)
                swatch(m3.primaryContainer)
                swatch(m3.secondaryContainer)
                swatch(m3.tertiaryContainer)
                swatch(m3.surfaceContainerHighest)
                Spacer(minLength: 0)
                Image(systemName: "waveform")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(m3.onSecondaryContainer)
                    .frame(width: 32, height: 32)
                    .background(m3.secondaryContainer, in: Circle())
            }
        }
        .padding(14)
        .background(m3.surfaceContainer, in: RoundedRectangle(cornerRadius: M3Shapes.large, style: .circular))
        .overlay(RoundedRectangle(cornerRadius: M3Shapes.large, style: .circular).strokeBorder(m3.outlineVariant, lineWidth: 1))
        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
        .listRowBackground(Color.clear)
    }

    private func swatch(_ color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: 18, height: 18)
            .overlay(Circle().strokeBorder(m3.outlineVariant.opacity(0.6), lineWidth: 0.5))
    }
}

// MARK: - Video screen adaptations

struct VideoPageBackground: ViewModifier {
    var theme: VideoTheme
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if theme.isClassic {
            content.background(ClassicPalette.background.ignoresSafeArea())
        } else if let m3 {
            content.background(m3.background.ignoresSafeArea())
        } else {
            content
        }
    }
}

struct VideoListBackground: ViewModifier {
    var theme: VideoTheme
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if theme.isClassic {
            content.scrollContentBackground(.hidden).background(ClassicPalette.background.ignoresSafeArea())
        } else if let m3 {
            content.scrollContentBackground(.hidden).background(m3.background.ignoresSafeArea())
        } else {
            content
        }
    }
}

/// The video screens' chip (`videoChip`): Classic's flat pill, Material's choice chip in Expressive,
/// or the app's glass chips otherwise.
struct VideoChipStyle: ViewModifier {
    var selected: Bool
    var theme: VideoTheme
    @Environment(\.m3) private var m3

    func body(content: Content) -> some View {
        if theme.isClassic {
            content.buttonStyle(ClassicPillStyle(selected: selected, compact: true))
        } else if let m3 {
            content.buttonStyle(M3ChipButtonStyle(m3: m3, selected: selected))
                .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            content.filterChip(selected: selected)
        }
    }
}
