import SwiftUI

struct EQView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        EQScreen(app: app, player: app.player)
    }
}

/// Observes the audio engine directly: EQ gains, preamp and balance change
/// many times per second while dragging and must not invalidate other pages.
private struct EQScreen: View {
    @ObservedObject var app: AppState
    @ObservedObject var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss

    @State private var showMenu = false
    @State private var showCreate = false
    @State private var showPicker = false
    @State private var showDelete = false
    @State private var presetName = ""
    @State private var currentPresetID: UUID?

    private var currentPreset: EQPreset? {
        guard let currentPresetID else { return nil }
        return app.presets.presets.first { $0.id == currentPresetID }
    }

    private var presetNameText: String {
        currentPreset?.name ?? "По умолчанию"
    }

    var body: some View {
        ZStack {
            AmbientBackdrop(data: app.current?.artworkData, seed: app.current?.title ?? "Эквалайзер")

            VStack(spacing: 0) {
                header

                // Preamp, the AIMP-style drawable 31-band curve and output
                // controls (scrolls only if the screen is too short for all).
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 12) {
                        preampSection

                        EQBandBank(player: player)
                            .glass(18)
                            .padding(.horizontal, 8)
                            .padding(.top, 2)

                        bottomSection
                    }
                    .padding(.bottom, 30)
                }
            }

            if showMenu {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { showMenu = false }

                eqMenu
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.top, 54)
                    .padding(.trailing, 12)
            }
        }
        .onAppear(perform: syncPreset)
        .alert("Создать пресет", isPresented: $showCreate) {
            TextField("Название", text: $presetName)
            Button("Создать") {
                let preset = app.presets.create(
                    name: presetName,
                    gains: player.eqGains,
                    preamp: player.preamp
                )
                currentPresetID = preset.id
                presetName = ""
            }
            Button("Отмена", role: .cancel) {
                presetName = ""
            }
        } message: {
            Text("Текущие настройки эквалайзера сохранятся как пресет.")
        }
        .alert("Удалить пресет «\(currentPreset?.name ?? "")»?", isPresented: $showDelete) {
            Button("Удалить", role: .destructive) {
                if let preset = currentPreset {
                    app.presets.delete(preset)
                }
                currentPresetID = nil
                player.resetEQ()
            }
            Button("Отмена", role: .cancel) {}
        }
        .sheet(isPresented: $showPicker) {
            EQPresetPicker(currentPresetID: $currentPresetID)
                .environmentObject(app)
                .preferredColorScheme(.dark)
        }
    }

    private func syncPreset() {
        if let match = app.presets.presets.first(where: {
            $0.gains == player.eqGains && abs($0.preamp - player.preamp) < 0.01
        }) {
            currentPresetID = match.id
        } else {
            currentPresetID = nil
        }
    }

    // MARK: - Header

    private var header: some View {
        ZStack {
            VStack(spacing: 1) {
                Text("Эквалайзер")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.pink)
                Text(presetNameText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }

            HStack {
                GlassIconButton(symbol: "arrow.left", size: 38, iconSize: 18) {
                    dismiss()
                }
                Spacer()
                GlassIconButton(symbol: "ellipsis", size: 38, iconSize: 18) {
                    withAnimation(.easeOut(duration: 0.16)) {
                        showMenu.toggle()
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 58)
    }

    private var eqMenu: some View {
        VStack(spacing: 0) {
            eqMenuRow(symbol: "plus", title: "Создать пресет", enabled: true) {
                showMenu = false
                showCreate = true
            }
            eqMenuRow(symbol: "trash", title: "Удалить пресет", enabled: currentPreset != nil) {
                showMenu = false
                showDelete = true
            }
            eqMenuRow(symbol: "list.bullet", title: "Выбрать пресет", enabled: true) {
                showMenu = false
                showPicker = true
            }
        }
        .padding(6)
        .frame(width: 212)
        .glass(18)
    }

    private func eqMenuRow(symbol: String, title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20)
                Text(title)
                    .font(.system(size: 13))
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white.opacity(enabled ? 0.94 : 0.35))
            .padding(.horizontal, 10)
            .frame(height: 42)
            .contentShape(Rectangle())
        }
        .buttonStyle(ObeliskButtonStyle(scale: 0.98, opacity: 0.62))
        .disabled(!enabled)
    }

    // MARK: - Preamp

    private var preampSection: some View {
        VStack(spacing: 4) {
            Text(preampLabel)
                .font(.system(size: 13).monospacedDigit())
                .foregroundStyle(.white)

            HStack(spacing: 10) {
                Text("−15 dB")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.dim)
                    .frame(width: 44, alignment: .leading)

                Slider(
                    value: Binding(
                        get: { Double(player.preamp) },
                        set: { player.setPreamp(Float($0)) }
                    ),
                    in: -15...15
                )
                .tint(Theme.pink)

                Text("+15 dB")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.dim)
                    .frame(width: 44, alignment: .trailing)
            }

            Text("Preamp")
                .font(.system(size: 11.5))
                .foregroundStyle(Color(hex: 0xDCDCDC))
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
    }

    private var preampLabel: String {
        let value = player.preamp
        let sign = value > 0 ? "+" : ""
        return "\(sign)\(String(format: "%.1f", value).replacingOccurrences(of: ".", with: ",")) dB"
    }

    // MARK: - Bottom

    private var bottomSection: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Text("Эквалайзер")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white)
                Spacer()
                Toggle(
                    "",
                    isOn: Binding(
                        get: { player.eqEnabled },
                        set: { player.setEQEnabled($0) }
                    )
                )
                .labelsHidden()
                .tint(Theme.pink)
            }

            VStack(spacing: 7) {
                HStack(spacing: 10) {
                    Text("L")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(hex: 0xD4D4D4))
                    Slider(
                        value: Binding(
                            get: { Double(player.balance) },
                            set: { player.setBalance(Float($0)) }
                        ),
                        in: -1...1
                    )
                    .tint(Theme.pink)
                    Text("R")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(hex: 0xD4D4D4))
                }
                Text("Баланс")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(hex: 0xDCDCDC))
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 20)
    }
}

// MARK: - 31-band AIMP-style drawable curve

/// AIMP-style 31-band equalizer: one solid graph ("canvas") with the whole
/// 1/3-octave curve visible at once. Touch and drag across the graph to draw
/// the curve: every band under the finger is set at once (and interpolated
/// between touch samples), so shaping the sound is a single stroke instead of
/// moving 31 separate sliders.
struct EQBandBank: View {
    @ObservedObject var player: PlayerEngine
    @State private var activeBand: Int?

    private let labels = PlayerEngine.controlLabels

    private var readout: String {
        if let index = activeBand, labels.indices.contains(index) {
            let gain = index < player.eqGains.count ? player.eqGains[index] : 0
            return "\(labels[index]) Гц · \(Self.gainText(gain)) дБ"
        }
        return "31 полоса · рисуйте кривую пальцем"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(readout)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(activeBand == nil ? Color(hex: 0xA8A8A8) : Theme.pink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Text("±15 дБ")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(Color(hex: 0x8F8F8F))
                Button("Сброс") {
                    activeBand = nil
                    player.resetEQ()
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.pink)
                .contentShape(Rectangle())
                .buttonStyle(ObeliskButtonStyle(scale: 0.92, opacity: 0.6))
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(height: 1)

            EQCurveCanvas(player: player, activeBand: $activeBand)
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
                .frame(height: 306)
        }
    }

    static func gainText(_ gain: Float) -> String {
        if abs(gain) < 0.05 { return "0" }
        return String(format: "%+.1f", gain).replacingOccurrences(of: ".", with: ",")
    }
}

private struct PaintPoint {
    var pos: Float
    var gain: Float
}

private struct EQCurveCanvas: View {
    @ObservedObject var player: PlayerEngine
    @Binding var activeBand: Int?

    /// Last painted point in band-index space (0...30) and its gain.
    @State private var lastPoint: PaintPoint?

    private let bandCount = PlayerEngine.controlFrequencies.count
    private let range: Float = 15

    /// The labelled major bands (31 Hz, 63 Hz, 125 Hz, … 16 kHz) sit every
    /// third band starting at index 2 of the 31-band grid.
    private static let majorStart = 2
    private static let majorEvery = 3

    private static let dbLabels: [(value: Float, text: String)] = [
        (15, "+15"), (10, "+10"), (5, "+5"), (0, "0"), (-5, "−5"), (-10, "−10"), (-15, "−15")
    ]

    /// One label per major octave band: 31, 63, 125 … 16k Hz, matching the
    /// band indices `majorStart + k * majorEvery`.
    private static let majorLabels: [String] = [
        "31", "63", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"
    ]

    var body: some View {
        GeometryReader { geo in
            let plot = Self.plotRect(in: geo.size)
            Canvas { context, canvasSize in
                let rect = Self.plotRect(in: canvasSize)
                draw(in: &context, size: canvasSize, plot: rect)
            }
            .contentShape(Rectangle())
            // Drawing the curve must win over the page's vertical scroll
            // gesture whenever the finger starts on the graph.
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        paint(at: value.location, plot: plot)
                    }
                    .onEnded { value in
                        paint(at: value.location, plot: plot)
                        lastPoint = nil
                    }
            )
        }
    }

    // MARK: Geometry

    private static func plotRect(in size: CGSize) -> CGRect {
        let left: CGFloat = 34
        let right: CGFloat = 12
        let top: CGFloat = 12
        let bottom: CGFloat = 24
        return CGRect(
            x: left,
            y: top,
            width: max(size.width - left - right, 1),
            height: max(size.height - top - bottom, 1)
        )
    }

    private static func xPosition(for index: Int, in plot: CGRect, count: Int) -> CGFloat {
        guard count > 1 else { return plot.midX }
        return plot.minX + plot.width * CGFloat(index) / CGFloat(count - 1)
    }

    private static func yPosition(for gain: Float, in plot: CGRect) -> CGFloat {
        let clamped = min(max(CGFloat(gain), -15), 15)
        return plot.midY - (clamped / 15) * (plot.height / 2)
    }

    private static func snappedGain(_ value: Float) -> Float {
        min(max((value * 10).rounded() / 10, -15), 15)
    }

    // MARK: Drawing

    private func draw(in context: inout GraphicsContext, size: CGSize, plot: CGRect) {
        let count = bandCount

        // Graph background.
        let panel = Path(roundedRect: plot.insetBy(dx: -2, dy: -2), cornerRadius: 12, style: .continuous)
        context.fill(panel, with: .color(Color.black.opacity(0.26)))

        // Horizontal dB grid and labels.
        for step in Self.dbLabels {
            let y = Self.yPosition(for: step.value, in: plot)
            var line = Path()
            line.move(to: CGPoint(x: plot.minX, y: y))
            line.addLine(to: CGPoint(x: plot.maxX, y: y))
            if step.value == 0 {
                context.stroke(
                    line,
                    with: .color(Color.white.opacity(0.24)),
                    style: StrokeStyle(lineWidth: 1, dash: [4, 4])
                )
            } else {
                context.stroke(line, with: .color(Color.white.opacity(0.07)), lineWidth: 0.7)
            }
            context.draw(
                Text(step.text)
                    .font(.system(size: 8.5, weight: step.value == 0 ? .semibold : .regular).monospacedDigit())
                    .foregroundColor(step.value == 0 ? Color.white.opacity(0.62) : Color(hex: 0x8A8A8A)),
                at: CGPoint(x: 15, y: y),
                anchor: .center
            )
        }

        // Vertical guides for the labelled major bands.
        for index in stride(from: Self.majorStart, to: count, by: Self.majorEvery) {
            let x = Self.xPosition(for: index, in: plot, count: count)
            var line = Path()
            line.move(to: CGPoint(x: x, y: plot.minY))
            line.addLine(to: CGPoint(x: x, y: plot.maxY))
            context.stroke(line, with: .color(Color.white.opacity(0.055)), lineWidth: 0.7)
        }

        let gains: [Float] = (0..<count).map { index in
            index < player.eqGains.count ? player.eqGains[index] : 0
        }
        let points: [CGPoint] = (0..<count).map { index in
            CGPoint(
                x: Self.xPosition(for: index, in: plot, count: count),
                y: Self.yPosition(for: gains[index], in: plot)
            )
        }
        guard let first = points.first else { return }

        // Smooth curve passing through all 31 band points (Catmull-Rom).
        var curve = Path()
        curve.move(to: first)
        if points.count > 2 {
            for index in 0..<(points.count - 1) {
                let p0 = points[max(index - 1, 0)]
                let p1 = points[index]
                let p2 = points[index + 1]
                let p3 = points[min(index + 2, points.count - 1)]
                let control1 = CGPoint(
                    x: p1.x + (p2.x - p0.x) / 6,
                    y: p1.y + (p2.y - p0.y) / 6
                )
                let control2 = CGPoint(
                    x: p2.x - (p3.x - p1.x) / 6,
                    y: p2.y - (p3.y - p1.y) / 6
                )
                curve.addCurve(to: p2, control1: control1, control2: control2)
            }
        } else if points.count == 2, let last = points.last {
            curve.addLine(to: last)
        }

        // Filled area under the curve.
        var area = curve
        area.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
        area.addLine(to: CGPoint(x: plot.minX, y: plot.maxY))
        area.closeSubpath()
        context.fill(
            area,
            with: .linearGradient(
                Gradient(colors: [Theme.pink.opacity(0.34), Theme.pink.opacity(0.04)]),
                startPoint: CGPoint(x: plot.midX, y: plot.minY),
                endPoint: CGPoint(x: plot.midX, y: plot.maxY)
            )
        )

        // Soft glow + main stroke.
        context.stroke(
            curve,
            with: .color(Theme.pink.opacity(0.32)),
            style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round)
        )
        context.stroke(
            curve,
            with: .color(Theme.pink),
            style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
        )

        // Band nodes.
        for index in points.indices {
            let point = points[index]
            let isActive = activeBand == index
            let radius: CGFloat = isActive ? 5.2 : 2.4
            let rect = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
            let dot = Path(ellipseIn: rect)
            if isActive {
                context.fill(dot, with: .color(Color.white))
                context.stroke(dot, with: .color(Theme.pink), lineWidth: 2)
            } else {
                context.fill(dot, with: .color(Theme.pink))
            }
        }

        // Frequency labels under the labelled major bands.
        for (offset, label) in Self.majorLabels.enumerated() {
            let index = Self.majorStart + offset * Self.majorEvery
            guard index < count else { break }
            let x = Self.xPosition(for: index, in: plot, count: count)
            context.draw(
                Text(label)
                    .font(.system(size: 8.5, weight: .medium).monospacedDigit())
                    .foregroundColor(activeBand == index ? Theme.pink : Color(hex: 0x8E8E8E)),
                at: CGPoint(x: x, y: size.height - 10),
                anchor: .center
            )
        }
    }

    // MARK: Drawing gesture

    /// Converts a touch position to a gain and paints every band between the
    /// previous and the current touch sample, so fast strokes never leave gaps.
    private func paint(at location: CGPoint, plot: CGRect) {
        let count = bandCount
        guard count > 1 else { return }
        let x = min(max(location.x, plot.minX), plot.maxX)
        let y = min(max(location.y, plot.minY), plot.maxY)
        let pos = Float((x - plot.minX) / max(plot.width, 1)) * Float(count - 1)
        let normalizedY = Float((y - plot.minY) / max(plot.height, 1))
        let gain = Self.snappedGain((0.5 - normalizedY) * 2 * range)

        var gains = player.eqGains
        if gains.count != count {
            gains = Array(repeating: 0, count: count)
        }
        var targets: [Int: Float] = [:]

        if let last = lastPoint {
            let a = min(last.pos, pos)
            let b = max(last.pos, pos)
            let lowIndex = max(0, Int((a - 0.0001).rounded(.up)))
            let highIndex = min(count - 1, Int((b + 0.0001).rounded(.down)))
            if lowIndex <= highIndex {
                let denom = pos - last.pos
                for index in lowIndex...highIndex {
                    let t: Float = abs(denom) > 0.0001 ? (Float(index) - last.pos) / denom : 1
                    let clampedT = min(max(t, 0), 1)
                    targets[index] = Self.snappedGain(last.gain + (gain - last.gain) * clampedT)
                }
            }
        }

        let nearest = max(0, min(count - 1, Int(pos.rounded())))
        targets[nearest] = gain

        var changed = false
        for (index, value) in targets where gains.indices.contains(index) {
            if abs(gains[index] - value) > 0.001 {
                gains[index] = value
                changed = true
            }
        }
        if activeBand != nearest { activeBand = nearest }
        if changed { player.setGains(gains) }
        lastPoint = PaintPoint(pos: pos, gain: gain)
    }
}

// MARK: - Preset picker

struct EQPresetPicker: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Binding var currentPresetID: UUID?

    var body: some View {
        ZStack {
            AmbientBackdrop(data: app.current?.artworkData, seed: app.current?.title ?? "Пресеты")

            VStack(spacing: 0) {
                HStack {
                    Text("Выбрать пресет")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button("Готово") { dismiss() }
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.pink)
                }
                .padding(.horizontal, 18)
                .padding(.top, 18)
                .padding(.bottom, 10)

                ScrollView {
                    VStack(spacing: 8) {
                        presetRow(name: "По умолчанию", selected: currentPresetID == nil) {
                            currentPresetID = nil
                            app.player.resetEQ()
                            dismiss()
                        }

                        ForEach(app.presets.presets) { preset in
                            presetRow(name: preset.name, selected: currentPresetID == preset.id) {
                                currentPresetID = preset.id
                                app.player.applyPreset(gains: preset.gains, preamp: preset.preamp)
                                dismiss()
                            }
                        }

                        if app.presets.presets.isEmpty {
                            Text("Своих пресетов пока нет. Создайте их в меню ⋮ на экране эквалайзера.")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.dim)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 26)
                                .padding(.top, 24)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 30)
                }
            }
        }
    }

    private func presetRow(name: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(name)
                    .font(.system(size: 14, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.pink : .white)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.pink)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .glass(14)
            .contentShape(Rectangle())
        }
        .buttonStyle(ObeliskButtonStyle(scale: 0.98, opacity: 0.65))
    }
}
