import SwiftUI

enum Space {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let margin: CGFloat = 20
}

enum Radius {
    static let small: CGFloat = 7
    static let medium: CGFloat = 14
    static let large: CGFloat = 22
}

extension Color {
    static let surface = Color(0xF2F3F5, 0x1E1F22)
    static let raised = Color(0xFFFFFF, 0x2B2D31)
    static let fill = Color(0xE3E5E8, 0x35373C)
    #if os(macOS)
    static let ink = Color(0x111214, 0xF2F3F5)
    static let muted = Color(0x3A3C42, 0xCDD1D6)
    static let faint = Color(0x5C5F66, 0xA4AAB3)
    #else
    static let ink = Color(0x313338, 0xDBDEE1)
    static let muted = Color(0x4E5058, 0xB5BAC1)
    static let faint = Color(0x6D6F78, 0x949BA4)
    #endif
    static let accent = Color(0x1E1F22, 0xFFFFFF)
    static let danger = Color(0xD22D39, 0xF98A8D)
    static let success = Color(0x1C7C45, 0x3BBF73)
    static let brand = Color(0xFF6333, 0xFF6333)

    init(_ light: UInt32, _ dark: UInt32) {
        func rgb(_ v: UInt32) -> (CGFloat, CGFloat, CGFloat) { (CGFloat(v >> 16 & 255) / 255, CGFloat(v >> 8 & 255) / 255, CGFloat(v & 255) / 255) }
        let (l, d) = (rgb(light), rgb(dark))
        #if os(iOS)
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: d.0, green: d.1, blue: d.2, alpha: 1) : UIColor(red: l.0, green: l.1, blue: l.2, alpha: 1) })
        #else
        self.init(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(srgbRed: d.0, green: d.1, blue: d.2, alpha: 1) : NSColor(srgbRed: l.0, green: l.1, blue: l.2, alpha: 1) })
        #endif
    }
}

extension View {
    func themed() -> some View {
        tint(Color.accent).foregroundStyle(Color.ink, Color.muted, Color.faint).background { Color.surface.ignoresSafeArea() }
    }
}
