//  FrequencyResponseGraph.swift
//  Nothing OS / Nothing X logarithmic frequency response visualizer (20 Hz – 20 kHz, ±18 dB).

import SwiftUI

public struct FrequencyResponseGraph: View {
    public let profile: EQProfile
    public let sampleRate: Double
    public let editableBands: [EQBand]
    public let selectedBandID: UUID?
    public let isInteractive: Bool
    public let compact: Bool
    public let onSelectBand: ((UUID) -> Void)?
    public let onDragBand: ((UUID, Float, Float, Bool) -> Void)?

    @State private var draggingBandID: UUID?

    private static let minFreq: Double = 20.0
    private static let maxFreq: Double = 20000.0
    private static let minDB: Double = -18.0
    private static let maxDB: Double = 18.0

    private static let freqGridLines: [(hz: Double, label: String)] = [
        (20, "20"),
        (50, "50"),
        (100, "100"),
        (200, "200"),
        (500, "500"),
        (1000, "1k"),
        (2000, "2k"),
        (5000, "5k"),
        (10000, "10k"),
        (20000, "20k")
    ]

    private static let dbGridLines: [Double] = [-18, -12, -6, 0, 6, 12, 18]

    public init(
        profile: EQProfile,
        sampleRate: Double = 48000.0,
        editableBands: [EQBand] = [],
        selectedBandID: UUID? = nil,
        isInteractive: Bool = false,
        compact: Bool = false,
        onSelectBand: ((UUID) -> Void)? = nil,
        onDragBand: ((UUID, Float, Float, Bool) -> Void)? = nil
    ) {
        self.profile = profile
        self.sampleRate = sampleRate
        self.editableBands = editableBands
        self.selectedBandID = selectedBandID
        self.isInteractive = isInteractive
        self.compact = compact
        self.onSelectBand = onSelectBand
        self.onDragBand = onDragBand
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !compact {
                hudHeader
                    .padding(.horizontal, 10)
                    .padding(.top, 4)
                    .padding(.bottom, 4)
            }

            GeometryReader { geometry in
                graphCanvas(plotRect: plotBounds(for: geometry.size))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    @ViewBuilder
    private func graphCanvas(plotRect: CGRect) -> some View {
        let baseCanvas = Canvas { context, _ in
            drawGrid(in: &context, plotRect: plotRect)
            drawPreampLine(in: &context, plotRect: plotRect)
            drawCurve(in: &context, plotRect: plotRect)
            if isInteractive {
                drawSelectedCrosshair(in: &context, plotRect: plotRect)
            }
            drawBandNodes(in: &context, plotRect: plotRect)
        }

        if isInteractive {
            baseCanvas
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            handleDragChanged(value, in: plotRect)
                        }
                        .onEnded { value in
                            handleDragEnded(value, in: plotRect)
                        }
                )
        } else {
            baseCanvas
        }
    }

    // MARK: - HUD Header

    private var hudHeader: some View {
        HStack(spacing: 8) {
            if let activeID = draggingBandID ?? selectedBandID,
               let index = editableBands.firstIndex(where: { $0.id == activeID }) {
                let band = editableBands[index]
                HStack(spacing: 6) {
                    Circle()
                        .fill(band.isEnabled ? NothingTheme.red : NothingTheme.inkSubtle)
                        .frame(width: 6, height: 6)

                    Text("B\(index + 1) \(band.type.shortLabel)")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(NothingTheme.ink)

                    Text("•")
                        .foregroundStyle(NothingTheme.inkSubtle)

                    Text(formatHz(band.frequency))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(NothingTheme.ink)

                    Text("•")
                        .foregroundStyle(NothingTheme.inkSubtle)

                    Text(String(format: "%+.1f dB", band.gain))
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(band.isEnabled ? NothingTheme.red : NothingTheme.inkMuted)
                }
            } else {
                Text("20 HZ – 20 KHZ")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(NothingTheme.inkMuted)
            }

            Spacer(minLength: 8)

            Text(String(format: "PRE %+.1f dB", profile.preampDB))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(abs(profile.preampDB) > 0.05 ? NothingTheme.ink : NothingTheme.inkMuted)
        }
        .lineLimit(1)
    }

    // MARK: - Coordinate Mapping

    private func plotBounds(for size: CGSize) -> CGRect {
        let left: CGFloat = compact ? 22 : 28
        let right: CGFloat = 8
        let top: CGFloat = compact ? 6 : 10
        let bottom: CGFloat = 18
        return CGRect(
            x: left,
            y: top,
            width: max(size.width - left - right, 10),
            height: max(size.height - top - bottom, 10)
        )
    }

    private func xPosition(forFrequency hz: Double, in rect: CGRect) -> CGFloat {
        let clamped = min(max(hz, Self.minFreq), Self.maxFreq)
        let logMin = log10(Self.minFreq)
        let logMax = log10(Self.maxFreq)
        let ratio = (log10(clamped) - logMin) / (logMax - logMin)
        return rect.minX + CGFloat(ratio) * rect.width
    }

    private func frequency(forX x: CGFloat, in rect: CGRect) -> Float {
        let ratio = min(max(Double((x - rect.minX) / max(rect.width, 1)), 0.0), 1.0)
        let logMin = log10(Self.minFreq)
        let logMax = log10(Self.maxFreq)
        let hz = pow(10.0, logMin + ratio * (logMax - logMin))
        return EQBand.clampFrequency(Float(hz))
    }

    private func yPosition(forDB db: Double, in rect: CGRect) -> CGFloat {
        let clamped = min(max(db, Self.minDB), Self.maxDB)
        let ratio = (Self.maxDB - clamped) / (Self.maxDB - Self.minDB)
        return rect.minY + CGFloat(ratio) * rect.height
    }

    private func db(forY y: CGFloat, in rect: CGRect) -> Float {
        let ratio = min(max(Double((y - rect.minY) / max(rect.height, 1)), 0.0), 1.0)
        let rawDB = Self.maxDB - ratio * (Self.maxDB - Self.minDB)
        let stepped = (rawDB * 10.0).rounded() / 10.0
        return EQBand.clampGain(Float(stepped))
    }

    // MARK: - Canvas Drawing

    private func drawGrid(in context: inout GraphicsContext, plotRect: CGRect) {
        let lines = compact ? [-12.0, 0.0, 12.0] : Self.dbGridLines

        for db in lines {
            let y = yPosition(forDB: db, in: plotRect)
            var path = Path()
            path.move(to: CGPoint(x: plotRect.minX, y: y))
            path.addLine(to: CGPoint(x: plotRect.maxX, y: y))

            let isZero = db == 0
            context.stroke(
                path,
                with: .color(isZero ? NothingTheme.hairlineStrong : NothingTheme.hairline),
                style: isZero ? StrokeStyle(lineWidth: 0.9, dash: [3, 3]) : StrokeStyle(lineWidth: 0.5)
            )

            if db == 18 || db == 0 || db == -18 || db == 12 || db == -12 {
                let label = db > 0 ? "+\(Int(db))" : "\(Int(db))"
                let text = Text(label)
                    .font(.system(size: 8, weight: isZero ? .bold : .medium, design: .monospaced))
                    .foregroundColor(isZero ? NothingTheme.inkMuted : NothingTheme.inkSubtle)
                context.draw(
                    text,
                    at: CGPoint(x: plotRect.minX - 4, y: y),
                    anchor: .trailing
                )
            }
        }

        let freqTicks: [(hz: Double, label: String)] = compact
            ? [(20, "20"), (100, "100"), (1000, "1k"), (10000, "10k"), (20000, "20k")]
            : Self.freqGridLines

        for tick in freqTicks {
            let x = xPosition(forFrequency: tick.hz, in: plotRect)
            var path = Path()
            path.move(to: CGPoint(x: x, y: plotRect.minY))
            path.addLine(to: CGPoint(x: x, y: plotRect.maxY))

            context.stroke(
                path,
                with: .color(NothingTheme.hairline),
                lineWidth: 0.5
            )

            let anchor: UnitPoint = tick.hz == 20 ? .leading : (tick.hz == 20000 ? .trailing : .center)
            let labelX: CGFloat = tick.hz == 20 ? max(x, plotRect.minX) : (tick.hz == 20000 ? min(x, plotRect.maxX) : x)
            let text = Text(tick.label)
                .font(.system(size: 8, weight: .medium, design: .monospaced))
                .foregroundColor(NothingTheme.inkSubtle)
            context.draw(
                text,
                at: CGPoint(x: labelX, y: plotRect.maxY + 9),
                anchor: anchor
            )
        }
    }

    private func drawPreampLine(in context: inout GraphicsContext, plotRect: CGRect) {
        let preamp = Double(profile.preampDB)
        guard abs(preamp) > 0.05 else { return }

        let y = yPosition(forDB: preamp, in: plotRect)
        var path = Path()
        path.move(to: CGPoint(x: plotRect.minX, y: y))
        path.addLine(to: CGPoint(x: plotRect.maxX, y: y))

        context.stroke(
            path,
            with: .color(NothingTheme.inkMuted.opacity(0.6)),
            style: StrokeStyle(lineWidth: 0.8, dash: [4, 4])
        )
    }

    private func drawCurve(in context: inout GraphicsContext, plotRect: CGRect) {
        let steps = max(Int(plotRect.width / 2), 120)
        let logMin = log10(Self.minFreq)
        let logMax = log10(Self.maxFreq)

        var path = Path()
        for step in 0...steps {
            let ratio = Double(step) / Double(steps)
            let freq = pow(10.0, logMin + ratio * (logMax - logMin))
            let responseDB = APOParser.magnitudeResponseDB(
                profile: profile,
                atFrequency: freq,
                sampleRate: sampleRate,
                includePreamp: true
            )
            let x = plotRect.minX + CGFloat(ratio) * plotRect.width
            let y = yPosition(forDB: responseDB, in: plotRect)

            if step == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }

        context.stroke(
            path,
            with: .color(NothingTheme.red),
            style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round)
        )
    }

    private func drawSelectedCrosshair(in context: inout GraphicsContext, plotRect: CGRect) {
        let activeID = draggingBandID ?? selectedBandID
        guard let activeID,
              let band = editableBands.prefix(APOParser.maxHardwareBands).first(where: { $0.id == activeID }) else {
            return
        }

        let x = xPosition(forFrequency: Double(band.frequency), in: plotRect)
        let y = yPosition(forDB: Double(band.gain), in: plotRect)

        var vPath = Path()
        vPath.move(to: CGPoint(x: x, y: plotRect.minY))
        vPath.addLine(to: CGPoint(x: x, y: plotRect.maxY))
        context.stroke(vPath, with: .color(NothingTheme.hairlineStrong), lineWidth: 0.6)

        var hPath = Path()
        hPath.move(to: CGPoint(x: plotRect.minX, y: y))
        hPath.addLine(to: CGPoint(x: plotRect.maxX, y: y))
        context.stroke(hPath, with: .color(NothingTheme.hairlineStrong), lineWidth: 0.6)
    }

    private func drawBandNodes(in context: inout GraphicsContext, plotRect: CGRect) {
        let visibleBands = Array(editableBands.prefix(APOParser.maxHardwareBands))
        let activeID = draggingBandID ?? selectedBandID

        for (index, band) in visibleBands.enumerated() where band.id != activeID {
            drawNode(band: band, number: index + 1, isSelected: false, in: &context, plotRect: plotRect)
        }
        if let activeID, let selectedIdx = visibleBands.firstIndex(where: { $0.id == activeID }) {
            drawNode(
                band: visibleBands[selectedIdx],
                number: selectedIdx + 1,
                isSelected: true,
                in: &context,
                plotRect: plotRect
            )
        }
    }

    private func drawNode(
        band: EQBand,
        number: Int,
        isSelected: Bool,
        in context: inout GraphicsContext,
        plotRect: CGRect
    ) {
        let x = xPosition(forFrequency: Double(band.frequency), in: plotRect)
        let y = yPosition(forDB: Double(band.gain), in: plotRect)

        if !isInteractive {
            let d: CGFloat = isSelected ? 8 : 6
            let rect = CGRect(x: x - d / 2, y: y - d / 2, width: d, height: d)
            let circle = Path(ellipseIn: rect)
            context.fill(circle, with: .color(isSelected ? NothingTheme.red : NothingTheme.card))
            context.stroke(
                circle,
                with: .color(band.isEnabled ? (isSelected ? NothingTheme.card : NothingTheme.ink) : NothingTheme.inkSubtle),
                lineWidth: 1.4
            )
            return
        }

        let diameter: CGFloat = isSelected ? 20 : 16
        let nodeRect = CGRect(
            x: x - diameter / 2,
            y: y - diameter / 2,
            width: diameter,
            height: diameter
        )
        let circle = Path(ellipseIn: nodeRect)

        if isSelected {
            context.fill(circle, with: .color(band.isEnabled ? NothingTheme.red : NothingTheme.inkSubtle))
            context.stroke(circle, with: .color(NothingTheme.ink), lineWidth: 1.4)
        } else {
            context.fill(circle, with: .color(NothingTheme.card))
            context.stroke(
                circle,
                with: .color(band.isEnabled ? NothingTheme.ink : NothingTheme.inkSubtle),
                lineWidth: 1.2
            )
        }

        let label = Text("\(number)")
            .font(.system(size: isSelected ? 9.5 : 8.5, weight: .bold, design: .monospaced))
            .foregroundColor(isSelected ? Color.white : (band.isEnabled ? NothingTheme.ink : NothingTheme.inkSubtle))
        context.draw(label, at: CGPoint(x: x, y: y), anchor: .center)
    }

    // MARK: - Gestures

    private func handleDragChanged(_ value: DragGesture.Value, in plotRect: CGRect) {
        let visibleBands = Array(editableBands.prefix(APOParser.maxHardwareBands))
        guard !visibleBands.isEmpty else { return }

        if draggingBandID == nil {
            let touch = value.startLocation
            var bestID: UUID?
            var bestDist: CGFloat = 38.0

            for band in visibleBands {
                let bx = xPosition(forFrequency: Double(band.frequency), in: plotRect)
                let by = yPosition(forDB: Double(band.gain), in: plotRect)
                let dist = hypot(touch.x - bx, touch.y - by)
                let bias: CGFloat = (band.id == selectedBandID) ? -4.0 : 0.0
                if dist <= 38.0 && (dist + bias) < bestDist {
                    bestDist = dist + bias
                    bestID = band.id
                }
            }

            guard let matchedID = bestID else { return }
            draggingBandID = matchedID
            onSelectBand?(matchedID)
        }

        guard let activeID = draggingBandID else { return }
        let newFreq = frequency(forX: value.location.x, in: plotRect)
        let newGain = db(forY: value.location.y, in: plotRect)
        onDragBand?(activeID, newFreq, newGain, false)
    }

    private func handleDragEnded(_ value: DragGesture.Value, in plotRect: CGRect) {
        guard let activeID = draggingBandID else { return }
        let newFreq = frequency(forX: value.location.x, in: plotRect)
        let newGain = db(forY: value.location.y, in: plotRect)
        draggingBandID = nil
        onDragBand?(activeID, newFreq, newGain, true)
    }

    // MARK: - Formatting & Accessibility

    private func formatHz(_ hz: Float) -> String {
        if hz >= 1000 {
            return String(format: "%.2f kHz", hz / 1000.0)
        }
        return String(format: "%.0f Hz", hz)
    }

    private var accessibilitySummary: String {
        "Parametric EQ frequency response graph, 20 hertz to 20 kilohertz, preamp \(String(format: "%+.1f", profile.preampDB)) dB, \(profile.enabledBandCount) active bands."
    }
}
