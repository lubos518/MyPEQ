//  LiquidGlass.swift
//  Crimson Canvas design tokens and native iOS 27 Liquid Glass surfaces.

import SwiftUI

public enum CrimsonTheme {
    /// Pure OLED black canvas with zero background tinting or shading.
    public static let canvas = Color.black

    /// Stark recessed hardware tile surface (also used for Reduce Transparency fallback).
    public static let surface = Color(red: 0.045, green: 0.045, blue: 0.055)

    /// Elevated dark control surface for non-glass inner wells.
    public static let recessedWell = Color(red: 0.025, green: 0.025, blue: 0.032)

    /// Crisp 1px-feel architectural hairline rules.
    public static let hairline = Color.white.opacity(0.11)
    public static let hairlineStrong = Color.white.opacity(0.24)

    /// Surgical crimson signal accent (#FF2430).
    public static let crimson = Color(red: 1.0, green: 0.141, blue: 0.188)
    public static let crimsonSoft = Color(red: 1.0, green: 0.141, blue: 0.188).opacity(0.18)

    public static let textPrimary = Color.white
    public static let textSecondary = Color.white.opacity(0.64)
    public static let textTertiary = Color.white.opacity(0.36)
}

public struct LiquidGlassBackground: View {
    public init() {}

    public var body: some View {
        CrimsonTheme.canvas
            .ignoresSafeArea()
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
                    shape.fill(tintColor != nil ? CrimsonTheme.crimsonSoft : CrimsonTheme.surface)
                )
                .overlay(
                    shape.strokeBorder(
                        tintColor ?? CrimsonTheme.hairlineStrong,
                        lineWidth: tintColor != nil ? 1.0 : 0.6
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

public extension View {
    func nativeGlassCapsule(tint: Color? = nil, interactive: Bool = true) -> some View {
        modifier(NativeGlassShapeModifier(shape: Capsule(), tintColor: tint, isInteractive: interactive))
    }

    func nativeGlassCircle(tint: Color? = nil, interactive: Bool = true) -> some View {
        modifier(NativeGlassShapeModifier(shape: Circle(), tintColor: tint, isInteractive: interactive))
    }

    func nativeGlassPanel(
        cornerRadius: CGFloat = 26,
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
