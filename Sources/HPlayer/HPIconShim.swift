// HPIconShim.swift — xtool build overlay (no asset catalog available on Linux).
//
// HPlayer ships its 170 custom SF Symbols as an .xcassets symbolset catalog, which
// needs Xcode's actool. For the xtool/Linux build we compiled the same symbol SVGs
// into the `HPlayerIcons.ttf` icon font (HPlayerIcons-Regular) and draw them as text
// glyphs instead of `Image(name)`.
import CoreText
import Foundation
import SwiftUI
import UIKit

enum HPIconFont {
    static let fontName = "HPlayerIcons"

    static func character(for name: String) -> String? {
        HPIconFontMap.glyphs[name]
    }

    static func uiFont(size: CGFloat) -> UIFont {
        UIFont(name: fontName, size: size)
            ?? UIFontMetrics.default.scaledFont(for: UIFont(name: fontName, size: size) ?? UIFont.systemFont(ofSize: size))
    }

    /// 光栅化一个图标（按字体大小，颜色烘进图里）。
    static func image(named name: String, pointSize: CGFloat, color: UIColor) -> UIImage? {
        guard let ch = character(for: name) else { return nil }
        let font = uiFont(size: pointSize)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let str = NSAttributedString(string: ch, attributes: attrs)
        let bounds = str.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        let size = CGSize(width: ceil(bounds.width), height: ceil(bounds.height))
        guard size.width > 0, size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            str.draw(at: CGPoint(x: -bounds.origin.x, y: -bounds.origin.y))
        }
    }

    /// NavigationIconCache 用的 22×22 画布位图（参考原始 SF Symbol 光栅化逻辑）。
    static func bitmap(named name: String, pointSize: CGFloat, color: UIColor, scale: CGFloat, template: Bool) -> UIImage? {
        guard let ch = character(for: name) else { return nil }
        let resolvedScale = max(scale, 1)
        let font = uiFont(size: pointSize)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let str = NSAttributedString(string: ch, attributes: attrs)
        let textSize = str.size()
        guard textSize.width > 0, textSize.height > 0 else { return nil }

        let canvasSide: CGFloat = 22
        let maxGlyph: CGFloat = 20
        let maxDim = max(textSize.width, textSize.height)
        let factor = maxDim > maxGlyph ? (maxGlyph / maxDim) : 1
        let drawn = CGSize(width: textSize.width * factor, height: textSize.height * factor)
        let origin = CGPoint(x: (canvasSide - drawn.width) / 2, y: (canvasSide - drawn.height) / 2)

        let format = UIGraphicsImageRendererFormat()
        format.scale = resolvedScale
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: canvasSide, height: canvasSide), format: format).image { _ in
            str.draw(in: CGRect(origin: origin, size: drawn))
        }
        return rendered.withRenderingMode(template ? .alwaysTemplate : .alwaysOriginal)
    }

    /// 简化后的字号读取：不再通过 Mirror 反射扫 SwiftUI.Font 内部结构。
    static func pointSize(from font: Font?) -> CGFloat? {
        nil
    }
}

struct HPIconSizeKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var hpIconSize: CGFloat? {
        get { self[HPIconSizeKey.self] }
        set { self[HPIconSizeKey.self] = newValue }
    }
}

/// 替代 `Image(icon:)` / `Image(appIconNamed:)` 的图标视图。
struct HPIcon: View {
    let assetName: String
    var explicitSize: CGFloat?

    init(icon: AppIcon, active: Bool = false, size: CGFloat? = nil) {
        self.assetName = active ? icon.activeName : icon.name
        self.explicitSize = size
    }

    init(assetName: String, size: CGFloat? = nil) {
        self.assetName = assetName
        self.explicitSize = size
    }

    @Environment(\.hpIconSize) private var envIconSize

    var body: some View {
        Text(verbatim: HPIconFontMap.glyphs[assetName] ?? "")
            .font(.custom(HPIconFont.fontName, fixedSize: resolvedSize))
            .lineLimit(1)
            .fixedSize()
            .accessibilityLabel(Text(accessibilityText))
            .accessibilityHidden(AppIcon.byAssetName[assetName] == nil)
    }

    private var resolvedSize: CGFloat {
        if let explicitSize, explicitSize > 0 { return explicitSize }
        if let envIconSize, envIconSize > 0 { return envIconSize }
        return 17
    }

    private var accessibilityText: String {
        AppIcon.byAssetName[assetName]?.spokenName ?? ""
    }
}

/// `Label(title, image:)` 的替代（字体图标来自 HPlayerIcons 字体）。
func HPIconLabel(_ title: Text, image name: String) -> SwiftUI.Label<Text, HPIcon> {
    SwiftUI.Label { title } icon: { HPIcon(assetName: name) }
}
