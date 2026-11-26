import AppKit
import SwiftUI
import PressTransCore

/// Centralized visual tokens for the region selector and 1:1 overlay.
/// Future aesthetic redesigns only need to modify tokens here and view compositions in RegionOverlayView.
enum RegionDesignTokens {
    // Selection overlay scrim
    static let scrimAlpha: CGFloat = 0.24
    static let selectionBorderWidth: CGFloat = 1.5
    static let selectionCornerBracketWidth: CGFloat = 2.5

    // Floating overlay geometry
    static let toolbarHeight: CGFloat = 32
    static let toolbarGap: CGFloat = 6
    static let toolbarMinWidth: CGFloat = 240
    static let toolbarCornerRadius: CGFloat = 10
    static let canvasCornerRadius: CGFloat = 8
    static let blockPatchCornerRadius: CGFloat = 4
    static let blockPillCornerRadius: CGFloat = 6

    // Shadows & borders
    static let toolbarShadowRadius: CGFloat = 8
    static let toolbarShadowY: CGFloat = 3
    static let canvasShadowRadius: CGFloat = 10
    static let canvasShadowY: CGFloat = 3
    static let canvasBorderWidth: CGFloat = 0.75

    // Motion
    static let fadeInDuration: TimeInterval = 0.14
    static let fadeOutDuration: TimeInterval = 0.10

    // Semantic colors & fonts
    static func canvasBorderColor(showOriginal: Bool) -> Color {
        showOriginal ? Color.orange.opacity(0.55) : Color.primary.opacity(0.14)
    }

    static func blockFont(size: CGFloat, weight: LayoutTextBlock.FontWeight) -> Font {
        let resolved: Font.Weight = switch weight {
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        }
        return .system(size: size, weight: resolved, design: PopupAppearance.design)
    }

    static func richBlockText(_ raw: String, size: CGFloat, baseWeight: LayoutTextBlock.FontWeight) -> Text {
        let parts = raw.components(separatedBy: "**")
        guard parts.count >= 3 else {
            return Text(raw).font(blockFont(size: size, weight: baseWeight))
        }
        let hasUnclosed = (parts.count % 2 == 0)
        var result = Text("")
        for (idx, part) in parts.enumerated() {
            guard !part.isEmpty else { continue }
            let isBoldSpan = (idx % 2 == 1) && !(hasUnclosed && idx == parts.count - 1)
            let piece = Text(part).font(blockFont(size: size, weight: isBoldSpan ? .bold : baseWeight))
            result = result + piece
        }
        return result
    }

    static func documentBackdropColor(document: RegionTranslationDocument) -> Color {
        if let hex = document.canvasBgHex, let rgb = RegionBlockMerger.parseHexRGB(hex) {
            return Color(red: Double(rgb.r) / 255, green: Double(rgb.g) / 255, blue: Double(rgb.b) / 255)
        }
        return document.theme == .dark ? Color(white: 0.14) : Color(white: 0.99)
    }

    static func patchColor(for block: LayoutTextBlock, theme: RegionTranslationDocument.SurfaceTheme) -> Color {
        if let hex = block.bgHex, let rgb = RegionBlockMerger.parseHexRGB(hex) {
            return Color(red: Double(rgb.r) / 255, green: Double(rgb.g) / 255, blue: Double(rgb.b) / 255)
        }
        return theme == .dark ? Color(white: 0.15) : Color(white: 0.98)
    }

    static func inkColor(
        for block: LayoutTextBlock,
        theme: RegionTranslationDocument.SurfaceTheme,
        useAppearanceInk: Bool,
        darkSurface: Bool
    ) -> Color {
        if useAppearanceInk && block.role != .button && block.role != .badge {
            return PopupAppearance.ink(dark: darkSurface)
        }
        if let hex = block.fgHex, let rgb = RegionBlockMerger.parseHexRGB(hex) {
            return Color(red: Double(rgb.r) / 255, green: Double(rgb.g) / 255, blue: Double(rgb.b) / 255)
        }
        if let bgHex = block.bgHex, let bg = RegionBlockMerger.parseHexRGB(bgHex) {
            let lum = 0.299 * Double(bg.r) + 0.587 * Double(bg.g) + 0.114 * Double(bg.b)
            return lum < 138 ? .white : Color(white: 0.1)
        }
        return theme == .dark ? .white : .primary
    }

    static func color(fromHex hex: String?, fallback: Color) -> Color {
        guard let hex, let rgb = RegionBlockMerger.parseHexRGB(hex) else { return fallback }
        return Color(red: Double(rgb.r) / 255, green: Double(rgb.g) / 255, blue: Double(rgb.b) / 255)
    }
}
