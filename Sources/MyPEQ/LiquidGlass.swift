//  LiquidGlass.swift
//  Nothing OS / Nothing X adaptive design tokens, matte bento cards, dot-matrix wordmark, and native Liquid Glass.

import SwiftUI
import UIKit

public enum NothingTheme {
    private static func adaptive(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }

    /// Main canvas: matte Nothing X light grey (#EBEBED) or pure OLED black (#000000).
    public static let canvas = adaptive(
        light: UIColor(red: 0.922, green: 0.922, blue: 0.929, alpha: 1.0),
        dark: UIColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
    )

    /// Elevated sheet / tray background (#F6F6F7 light, #0E0E10 dark).
    public static let sheet = adaptive(
        light: UIColor(red: 0.965, green: 0.965, blue: 0.969, alpha: 1.0),
        dark: UIColor(red: 0.055, green: 0.055, blue: 0.063, alpha: 1.0)
    )

    /// Primary matte bento card fill (#FFFFFF light, #151518 dark).
    public static let card = adaptive(
        light: UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
        dark: UIColor(red: 0.082, green: 0.082, blue: 0.094, alpha: 1.0)
    )

    /// Recessed inner control well (#E3E3E7 light, #101013 dark).
    public static let well = adaptive(
        light: UIColor(red: 0.890, green: 0.890, blue: 0.906, alpha: 1.0),
        dark: UIColor(red: 0.063, green: 0.063, blue: 0.075, alpha: 1.0)
    )

    /// Subtle architectural hairline border.
    public static let hairline = adaptive(
        light: UIColor.black.withAlphaComponent(0.08),
        dark: UIColor.white.withAlphaComponent(0.11)
    )

    public static let hairlineStrong = adaptive(
        light: UIColor.black.withAlphaComponent(0.16),
        dark: UIColor.white.withAlphaComponent(0.24)
    )

    /// Primary & secondary inks.
    public static let ink = adaptive(
        light: UIColor(red: 0.067, green: 0.067, blue: 0.075, alpha: 1.0),
        dark: UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    )

    public static let inkMuted = adaptive(
        light: UIColor(red: 0.424, green: 0.424, blue: 0.447, alpha: 1.0),
        dark: UIColor(red: 0.576, green: 0.576, blue: 0.604, alpha: 1.0)
    )

    public static let inkSubtle = adaptive(
        light: UIColor(red: 0.604, green: 0.604, blue: 0.627, alpha: 1.0),
        dark: UIColor(red: 0.376, green: 0.376, blue: 0.408, alpha: 1.0)
    )

    /// Inverted ink for active solid pills (white on black in Light, black on white in Dark).
    public static let invertedInk = adaptive(
        light: UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
        dark: UIColor(red: 0.067, green: 0.067, blue: 0.075, alpha: 1.0)
    )

    /// Surgical Nothing Red (#D71921).
    public static let red = Color(red: 0.843, green: 0.098, blue: 0.129)
    public static let redSoft = Color(red: 0.843, green: 0.098, blue: 0.129).opacity(0.13)

    /// Soft card drop shadow in Light mode only.
    public static let cardShadow = adaptive(
        light: UIColor.black.withAlphaComponent(0.045),
        dark: UIColor.clear
    )
}

public struct LiquidGlassBackground: View {
    public init() {}

    public var body: some View {
        NothingTheme.canvas
            .ignoresSafeArea()
    }
}

public struct NothingBentoCardModifier: ViewModifier {
    private let cornerRadius: CGFloat
    private let isHighlighted: Bool

    public init(cornerRadius: CGFloat = 22, isHighlighted: Bool = false) {
        self.cornerRadius = cornerRadius
        self.isHighlighted = isHighlighted
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(shape.fill(NothingTheme.card))
            .overlay(
                shape.strokeBorder(
                    isHighlighted ? NothingTheme.red.opacity(0.65) : NothingTheme.hairline,
                    lineWidth: isHighlighted ? 1.1 : 0.8
                )
            )
            .shadow(color: NothingTheme.cardShadow, radius: 8, x: 0, y: 2)
    }
}

public struct NativeGlassShapeModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let shape: S
    private let tintColor: Color?
    private let isInteractive: Bool

    public init(shape: S, tintColor: Color? = nil, isInteractive: Bool = false) {
        self.shape = shape
        self.tintColor = tintColor
        self.isInteractive = isInteractive
    }

    public func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    shape.fill(tintColor != nil ? NothingTheme.redSoft : NothingTheme.card)
                )
                .overlay(
                    shape.strokeBorder(
                        tintColor ?? NothingTheme.hairlineStrong,
                        lineWidth: tintColor != nil ? 1.0 : 0.8
                    )
                )
        } else {
            content
                .glassEffect(resolvedGlass, in: shape)
        }
    }

    private var resolvedGlass: Glass {
        switch (tintColor, isInteractive) {
        case (let color?, true):
            return Glass.regular.tint(color).interactive()
        case (let color?, false):
            return Glass.regular.tint(color)
        case (nil, true):
            return Glass.regular.interactive()
        case (nil, false):
            return Glass.regular
        }
    }
}

/// Crisp 5x5 dot-matrix "MY·PEQ" wordmark with Nothing Red center separator dot.
public struct NothingDotLogo: View {
    public init() {}

    private static let glyphs: [[String]] = [
        // M
        ["10001", "11011", "10101", "10001", "10001"],
        // Y
        ["10001", "01010", "00100", "00100", "00100"],
        // · (red center dot marker)
        ["00", "00", "22", "22", "00"],
        // P
        ["11110", "10001", "11110", "10000", "10000"],
        // E
        ["11111", "10000", "11110", "10000", "11111"],
        // Q
        ["01110", "10001", "10101", "10010", "01101"]
    ]

    public var body: some View {
        Canvas { context, size in
            let dotPitch: CGFloat = min(size.height / 5.0, 3.2)
            let dotDiameter: CGFloat = dotPitch * 0.72
            var cursorX: CGFloat = 0

            for glyph in Self.glyphs {
                let cols = glyph.first?.count ?? 0
                for (rowIdx, row) in glyph.enumerated() {
                    for (colIdx, ch) in row.enumerated() where ch != "0" {
                        let x = cursorX + CGFloat(colIdx) * dotPitch
                        let y = CGFloat(rowIdx) * dotPitch
                        let rect = CGRect(x: x, y: y, width: dotDiameter, height: dotDiameter)
                        let color: Color = (ch == "2") ? NothingTheme.red : NothingTheme.ink
                        context.fill(Path(ellipseIn: rect), with: .color(color))
                    }
                }
                cursorX += CGFloat(cols) * dotPitch + dotPitch * 0.85
            }
        }
        .frame(width: 96, height: 16)
        .accessibilityLabel("MyPEQ")
    }
}

public extension View {
    func nothingBentoCard(cornerRadius: CGFloat = 22, isHighlighted: Bool = false) -> some View {
        modifier(NothingBentoCardModifier(cornerRadius: cornerRadius, isHighlighted: isHighlighted))
    }

    func nativeGlassCapsule(tint: Color? = nil, interactive: Bool = true) -> some View {
        modifier(NativeGlassShapeModifier(shape: Capsule(), tintColor: tint, isInteractive: interactive))
    }

    func nativeGlassCircle(tint: Color? = nil, interactive: Bool = true) -> some View {
        modifier(NativeGlassShapeModifier(shape: Circle(), tintColor: tint, isInteractive: interactive))
    }

    func nativeGlassPanel(
        cornerRadius: CGFloat = 24,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(
            NativeGlassShapeModifier(
                shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                tintColor: tint,
                isInteractive: interactive
            )
        )
    }
}
