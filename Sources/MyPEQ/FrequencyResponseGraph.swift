//  FrequencyResponseGraph.swift
//  Stark OLED #000000 interactive logarithmic frequency response visualizer (20 Hz – 20 kHz, ±18 dB).

import SwiftUI

public struct FrequencyResponseGraph: View {
    public let profile: EQProfile
    public let sampleRate: Double
    public let editableBands: [EQBand]
    public let selectedBandID: UUID?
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
        onSelectBand: ((UUID) -> Void)? = nil,
        onDragBand: ((UUID, Float, Float, Bool) -> Void)? = nil
    ) {
        self.profile = profile
        self.sampleRate = sampleRate
        self.editableBands = editableBands
        self.selectedBandID = selectedBandID
        self.onSelectBand = onSelectBand
        self.onDragBand = onDragBand
    }

    public var body: some View {
        VStack(spacing: 0) {
            hudHeader
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 4)

            GeometryReader { geometry in
                let plotRect = plotBounds(for: geometry.size)

                Canvas { context, _ in
                    drawGrid(in: &context, plotRect: plotRect)
                    drawPreampLine(in: &context, plotRect: plotRect)
                    drawCurve(in: &context, plotRect: plotRect)
                    drawSelectedCrosshair(in: &context, plotRect: plotRect)
                    drawBandNodes(in: &context, plotRect: plotRect)
                }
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
            }
        }
        .background(CrimsonTheme.canvas)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    // MARK: - HUD Header

    private var hudHeader: some View {
        HStack(spacing: 8) {
            if let activeID = draggingBandID ?? selectedBandID,
               let index = editableBands.firstIndex(where: { $0.id == activeID }) {
                let band = editableBands[index]
                HStack(spacing: 6) {
                    Circle()
                        .fill(band.isEnabled ? CrimsonTheme.crimson : CrimsonTheme.textTertiary)
                        .frame(width: 6, height: 6)

                    Text("B\(index + 1) \(band.type.shortLabel)")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(CrimsonTheme.textPrimary)

                    Text("•")
                        .foregroundStyle(CrimsonTheme.textTertiary)

                    Text(formatHz(band.frequency))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(CrimsonTheme.textPrimary)

                    Text("•")
                        .foregroundStyle(CrimsonTheme.textTertiary)

                    Text(String(format: "%+.1f dB", band.gain))
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(band.isEnabled ? CrimsonTheme.crimson : CrimsonTheme.textSecondary)

                    Text("•")
                        .foregroundStyle(CrimsonTheme.textTertiary)

                    Text(String(format: "Q %.2f", band.q))
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(CrimsonTheme.textSecondary)
                }
            } else {
                Text("20 HZ – 20 KHZ")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(CrimsonTheme.textTertiary)
            }

            Spacer(minLength: 8)

            Text(String(format: "PRE %+.1f dB", profile.preampDB))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(abs(profile.preampDB) > 0.05 ? CrimsonTheme.textSecondary : CrimsonTheme.textTertiary)
        }
        .lineLimit(1)
    }

    // MARK: - Coordinate Mapping

    private func plotBounds(for size: CGSize) -> CGRect {
        let left: CGFloat = 28
        let right: CGFloat = 10
        let top: CGFloat = 10
        let bottom: CGFloat = 20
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
        // Horizontal dB lines
        for db in Self.dbGridLines {
            let y = yPosition(forDB: db, in: plotRect)
            var path = Path()
            path.move(to: CGPoint(x: plotRect.minX, y: y))
            path.addLine(to: CGPoint(x: plotRect.maxX, y: y))

            let isZero = db == 0
            context.stroke(
                path,
                with: .color(isZero ? Color.white.opacity(0.24) : CrimsonTheme.hairline),
                lineWidth: isZero ? 0.9 : 0.5
            )

            if db == 18 || db == 0 || db == -18 || db == 12 || db == -12 {
                let label = db > 0 ? "+\(Int(db))" : "\(Int(db))"
                let text = Text(label)
                    .font(.system(size: 8.5, weight: isZero ? .bold : .medium, design: .monospaced))
                    .foregroundColor(isZero ? Color.white.opacity(0.58) : Color.white.opacity(0.32))
                context.draw(
                    text,
                    at: CGPoint(x: plotRect.minX - 4, y: y),
                    anchor: .trailing
                )
            }
        }

        // Vertical logarithmic frequency lines
        for tick in Self.freqGridLines {
            let x = xPosition(forFrequency: tick.hz, in: plotRect)
            var path = Path()
            path.move(to: CGPoint(x: x, y: plotRect.minY))
            path.addLine(to: CGPoint(x: x, y: plotRect.maxY))

            let isMajor = tick.hz == 100 || tick.hz == 1000 || tick.hz == 10000
            context.stroke(
                path,
                with: .color(isMajor ? Color.white.opacity(0.14) : CrimsonTheme.hairline),
                lineWidth: 0.5
            )

            let anchor: UnitPoint = tick.hz == 20 ? .leading : (tick.hz == 20000 ? .trailing : .center)
            let labelX: CGFloat = tick.hz == 20 ? max(x, plotRect.minX) : (tick.hz == 20000 ? min(x, plotRect.maxX) : x)
            let text = Text(tick.label)
                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                .foregroundColor(Color.white.opacity(0.36))
            context.draw(
                text,
                at: CGPoint(x: labelX, y: plotRect.maxY + 10),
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
            with: .color(Color.white.opacity(0.34)),
            style: StrokeStyle(lineWidth: 0.8, dash: [4, 4])
        )
    }

    private func drawCurve(in context: inout GraphicsContext, plotRect: CGRect) {
        let steps = max(Int(plotRect.width / 2), 140)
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

        // Pure surgical crimson line with zero area shading beneath
        context.stroke(
            path,
            with: .color(CrimsonTheme.crimson),
            style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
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
        context.stroke(vPath, with: .color(Color.white.opacity(0.20)), lineWidth: 0.6)

        var hPath = Path()
        hPath.move(to: CGPoint(x: plotRect.minX, y: y))
        hPath.addLine(to: CGPoint(x: plotRect.maxX, y: y))
        context.stroke(hPath, with: .color(Color.white.opacity(0.20)), lineWidth: 0.6)
    }

    private func drawBandNodes(in context: inout GraphicsContext, plotRect: CGRect) {
        let visibleBands = Array(editableBands.prefix(APOParser.maxHardwareBands))
        let activeID = draggingBandID ?? selectedBandID

        // Draw unselected nodes first so selected node renders on top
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
        let diameter: CGFloat = isSelected ? 20 : 16
        let nodeRect = CGRect(
            x: x - diameter / 2,
            y: y - diameter / 2,
            width: diameter,
            height: diameter
        )
        let circle = Path(ellipseIn: nodeRect)

        if isSelected {
            context.fill(circle, with: .color(band.isEnabled ? CrimsonTheme.crimson : Color(white: 0.22)))
            context.stroke(circle, with: .color(Color.white), lineWidth: 1.5)
        } else {
            context.fill(circle, with: .color(Color.black))
            context.stroke(
                circle,
                with: .color(band.isEnabled ? Color.white.opacity(0.88) : Color.white.opacity(0.32)),
                lineWidth: 1.2
            )
        }

        let label = Text("\(number)")
            .font(.system(size: isSelected ? 9.5 : 8.5, weight: .bold, design: .monospaced))
            .foregroundColor(band.isEnabled || isSelected ? Color.white : Color.white.opacity(0.45))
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
