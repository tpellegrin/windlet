import AppKit
import SwiftUI

/// SwiftUI's `State` is also a macro in current SDKs, and only Xcode ships the plugin that macro
/// needs. The property wrapper behind it works everywhere, including the Command Line Tools.
typealias ViewState = SwiftUI.State

/// Series colors, checked for color blindness and contrast in light and dark mode. A color belongs
/// to one thing everywhere, and always comes with that thing's name.
enum Palette {
    static let temperature = color(light: 0xF47230, dark: 0xE76624)
    private static let fans = [color(light: 0x257DE0, dark: 0x338CED), color(light: 0x00B894, dark: 0x00A888)]

    static func fan(_ index: Int) -> Color { fans[index % fans.count] }

    private static func color(light: Int, dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let value = isDark ? dark : light
            return NSColor(
                srgbRed: Double(value >> 16 & 0xFF) / 255,
                green: Double(value >> 8 & 0xFF) / 255,
                blue: Double(value & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}

extension Presentation.Tone {
    var color: Color {
        switch self {
        case .calm: .secondary
        case .active: .accentColor
        case .attention: .primary
        case .fault: .red
        }
    }
}
