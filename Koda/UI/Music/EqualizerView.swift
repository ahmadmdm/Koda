import SwiftUI

struct EqualizerView: View {
    var store: EqualizerStore = .shared
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var confirmReset = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.l) {
                ResponseCard(settings: store.settings)
                if store.isActive && (store.currentStreamUnsupported || CastManager.shared.isCastingMusic) {
                    Label("This stream plays without equalization.", systemImage: "info.circle")
                        .font(KodaFont.subheadline).foregroundStyle(.secondary)
                }
                presets
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text("Fine tuning").font(KodaFont.title3Bold).accessibilityAddTraits(.isHeader)
                    Text("Adjusting a slider saves the current curve as Custom.")
                        .font(KodaFont.subheadline).foregroundStyle(.secondary)
                    VStack(spacing: Spacing.xxs) {
                        control(Text("Preamp"), value: Binding(get: { store.preamp }, set: store.setPreamp),
                                range: EqualizerBands.preampRange, wide: true)
                        Divider().padding(.vertical, Spacing.xs)
                        ForEach(EqualizerBands.frequencies.indices, id: \.self) { index in
                            let hz = EqualizerBands.frequencies[index]
                            control(Text("\(LocaleDigits.localize(EqualizerBands.label(hz))) Hz"),
                                    value: Binding(get: { store.gains[index] }, set: { store.setGain($0, band: index) }),
                                    range: EqualizerBands.gainRange)
                        }
                    }
                    .padding(Spacing.m)
                    .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: Radius.large))
                }
            }
            .padding(Spacing.m)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Equalizer")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Reset", systemImage: "arrow.counterclockwise") { confirmReset = true }
                    .disabled(store.settings == EqualizerSettings())
                    .confirmationDialog("Reset the equalizer and erase your custom curve?", isPresented: $confirmReset, titleVisibility: .visible) {
                        Button("Reset", role: .destructive) { store.reset() }
                    }
            }
        }
    }

    private var presets: some View {
        VStack(spacing: Spacing.xs) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 280 : 150), spacing: Spacing.xs)], spacing: Spacing.xs) {
                ForEach(EqualizerPreset.allCases.filter { $0 != .custom }) { preset in
                    presetButton(preset)
                }
            }
            presetButton(.custom)
        }
    }

    private func presetButton(_ preset: EqualizerPreset) -> some View {
        let selected = store.preset == preset
        return Button {
            store.select(preset)
        } label: {
            HStack(spacing: Spacing.xs) {
                Image(systemName: selected ? "checkmark.circle.fill" : preset.icon)
                    .frame(width: 22).accessibilityHidden(true)
                Text(preset.title).multilineTextAlignment(.leading)
            }
            .font(KodaFont.sans(15, .semibold, .subheadline))
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, Spacing.xs)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .foregroundStyle(selected ? Color(.systemBackground) : .primary)
            .background(selected ? Color.primary : Color(.secondarySystemGroupedBackground),
                        in: .rect(cornerRadius: Radius.medium))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func control(_ title: Text, value: Binding<Double>, range: ClosedRange<Double>, wide: Bool = false) -> some View {
        let stacked = wide || typeSize >= .xxLarge
        let number = value.wrappedValue.formatted(.number.precision(.fractionLength(0...1)).sign(strategy: .always(includingZero: false)))
        let reading = Text("\(number) dB")
        let snapped = Binding(get: { value.wrappedValue }, set: { value.wrappedValue = ($0 * 2).rounded() / 2 })
        let slider = Slider(value: snapped, in: range, neutralValue: 0) { title }
            .labelsHidden().accessibilityLabel(title).accessibilityValue(reading)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: value.wrappedValue += 0.5
                case .decrement: value.wrappedValue -= 0.5
                @unknown default: break
                }
            }
        return VStack(spacing: 0) {
            HStack(spacing: Spacing.s) {
                title.font(wide ? KodaFont.headline : KodaFont.subheadline)
                    .frame(minWidth: stacked ? nil : 58, alignment: .leading)
                    .accessibilityHidden(true)
                if stacked { Spacer() } else { slider }
                reading.font(KodaFont.footnote).monospacedDigit().foregroundStyle(.secondary)
                    .frame(minWidth: 68, alignment: .trailing).accessibilityHidden(true)
            }
            if stacked { slider }
        }
        .frame(minHeight: 44)
    }
}

private extension EqualizerPreset {
    var icon: String {
        switch self {
        case .flat: "minus"
        case .bassBoost: "speaker.wave.3.fill"
        case .vocal: "music.mic"
        case .car: "car.fill"
        case .night: "moon.stars.fill"
        case .treble: "waveform"
        case .custom: "slider.horizontal.3"
        }
    }
}

/// The plotted response includes the preamp. Frequencies always rise from left to right.
private struct ResponseCard: View {
    let settings: EqualizerSettings
    private let mint = Color(red: 0.39, green: 0.97, blue: 0.81)

    var body: some View {
        let curve = EqualizerResponse.curve(gains: settings.gains, preamp: settings.preamp)
        let extent = max(12, ceil((curve.map(abs).max() ?? 0) / 6) * 6)
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack {
                Image(systemName: settings.preset.icon).foregroundStyle(mint)
                Text(settings.preset.title).font(KodaFont.title2)
            }
            VStack(spacing: Spacing.xs) {
                HStack(spacing: Spacing.xs) {
                    VStack(alignment: .trailing) {
                        Text(verbatim: "+" + LocaleDigits.localize(String(Int(extent))))
                        Spacer()
                        Text(verbatim: LocaleDigits.localize("0"))
                        Spacer()
                        Text(verbatim: "−" + LocaleDigits.localize(String(Int(extent))))
                    }
                    GeometryReader { geo in
                        let w = geo.size.width, h = geo.size.height
                        let line = Path { path in
                            for (i, db) in curve.enumerated() {
                                let point = CGPoint(x: w * Double(i) / Double(curve.count - 1), y: h * (1 - db / extent) / 2)
                                if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                            }
                        }
                        Path { path in
                            for i in 0...6 {
                                let x = w * CGFloat(i) / 6
                                path.move(to: CGPoint(x: x, y: 0))
                                path.addLine(to: CGPoint(x: x, y: h))
                            }
                            for i in 0...4 {
                                let y = h * CGFloat(i) / 4
                                path.move(to: CGPoint(x: 0, y: y))
                                path.addLine(to: CGPoint(x: w, y: y))
                            }
                        }.stroke(.white.opacity(0.16), lineWidth: 0.75)
                        Path { area in
                            area.addPath(line)
                            area.addLine(to: CGPoint(x: w, y: h))
                            area.addLine(to: CGPoint(x: 0, y: h))
                            area.closeSubpath()
                        }.fill(.linearGradient(colors: [mint.opacity(0.35), mint.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                        line.stroke(mint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                            .shadow(color: mint.opacity(0.6), radius: 5)
                    }
                    .padding(.vertical, 7)
                }
                .frame(height: 112)
                HStack {
                    Text(verbatim: "Hz")
                    ForEach(["20", "200", "2k", "20k"], id: \.self) { label in
                        Text(verbatim: LocaleDigits.localize(label))
                        if label != "20k" { Spacer() }
                    }
                }
            }
            .environment(\.layoutDirection, .leftToRight)
            .font(.caption.monospacedDigit())
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .foregroundStyle(.white.opacity(0.8))
            .accessibilityHidden(true)
        }
        .foregroundStyle(.white)
        .padding(Spacing.l)
        .background(LinearGradient(colors: [Color(red: 0.08, green: 0.25, blue: 0.29), Color(red: 0.04, green: 0.08, blue: 0.16)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing), in: .rect(cornerRadius: Radius.large))
        .accessibilityElement(children: .combine)
    }
}
