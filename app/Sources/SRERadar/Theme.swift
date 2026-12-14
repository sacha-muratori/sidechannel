import SwiftUI

/// A colour theme for the whole panel. Add one by adding a line to `Theme.all`.
struct Theme: Identifiable, Equatable {
    let name: String
    let isDark: Bool
    /// Background gradient, top to bottom.
    let bgTop: Color
    let bgBottom: Color
    /// Main text, and secondary text.
    let ink: Color
    let dim: Color
    /// Status colours: raised, debating, answered, quiet, reopened.
    let raised: Color
    let debating: Color
    let answered: Color
    let quiet: Color
    let reopened: Color
    /// Recovered alerts: the answered colour, toned down, so they read as "fine, nobody acted".
    var recovered: Color { answered.opacity(0.55) }
    /// true draws the text in a monospaced font (the Matrix look).
    var mono = false

    var id: String { name }

    private init(_ name: String, dark: Bool = true, bg: (UInt32, UInt32), ink: UInt32, dim: UInt32,
                 raised: UInt32, debating: UInt32, answered: UInt32, quiet: UInt32, reopened: UInt32,
                 mono: Bool = false) {
        self.name = name
        isDark = dark
        bgTop = Color(hex: bg.0)
        bgBottom = Color(hex: bg.1)
        self.ink = Color(hex: ink)
        self.dim = Color(hex: dim)
        self.raised = Color(hex: raised)
        self.debating = Color(hex: debating)
        self.answered = Color(hex: answered)
        self.quiet = Color(hex: quiet)
        self.reopened = Color(hex: reopened)
        self.mono = mono
    }

    static let all: [Theme] = [
        Theme("Dark", bg: (0x12141C, 0x1A1724), ink: 0xEDF0F5, dim: 0x8C8C8C,
              raised: 0xFF6B4A, debating: 0xFFC247, answered: 0x4DD98C, quiet: 0x808080, reopened: 0xCC73FF),
        Theme("Light", dark: false, bg: (0xF6F7F9, 0xECEEF2), ink: 0x1D1F24, dim: 0x6B7280,
              raised: 0xE5482D, debating: 0xC98A00, answered: 0x1E9E5A, quiet: 0x9AA0A8, reopened: 0x8B45D6),
        Theme("Matrix", bg: (0x000000, 0x001A06), ink: 0x00FF41, dim: 0x00A82B,
              raised: 0xE8FFE8, debating: 0xB6FF00, answered: 0x00C853, quiet: 0x1F7A2E, reopened: 0x7CFFCB,
              mono: true),
        Theme("One Dark", bg: (0x282C34, 0x21252B), ink: 0xD7DAE0, dim: 0x7F848E,
              raised: 0xE06C75, debating: 0xE5C07B, answered: 0x98C379, quiet: 0x5C6370, reopened: 0xC678DD),
        Theme("GitHub Dark", bg: (0x0D1117, 0x161B22), ink: 0xE6EDF3, dim: 0x8B949E,
              raised: 0xF85149, debating: 0xD29922, answered: 0x3FB950, quiet: 0x6E7681, reopened: 0xA371F7),
        Theme("Dracula", bg: (0x282A36, 0x21222C), ink: 0xF8F8F2, dim: 0x8791B8,
              raised: 0xFF5555, debating: 0xF1FA8C, answered: 0x50FA7B, quiet: 0x6272A4, reopened: 0xBD93F9),
        Theme("Monokai", bg: (0x272822, 0x1E1F1C), ink: 0xF8F8F2, dim: 0x90908A,
              raised: 0xF92672, debating: 0xE6DB74, answered: 0xA6E22E, quiet: 0x75715E, reopened: 0xAE81FF),
        Theme("Catppuccin", bg: (0x1E1E2E, 0x181825), ink: 0xCDD6F4, dim: 0x9399B2,
              raised: 0xF38BA8, debating: 0xF9E2AF, answered: 0xA6E3A1, quiet: 0x6C7086, reopened: 0xCBA6F7),
        Theme("Tokyo Night", bg: (0x1A1B26, 0x16161E), ink: 0xC0CAF5, dim: 0x737AA2,
              raised: 0xF7768E, debating: 0xE0AF68, answered: 0x9ECE6A, quiet: 0x565F89, reopened: 0xBB9AF7),
        Theme("Nord", bg: (0x2E3440, 0x3B4252), ink: 0xECEFF4, dim: 0x8F9AB0,
              raised: 0xBF616A, debating: 0xEBCB8B, answered: 0xA3BE8C, quiet: 0x616E88, reopened: 0xB48EAD),
        Theme("Gruvbox", bg: (0x282828, 0x1D2021), ink: 0xEBDBB2, dim: 0xA89984,
              raised: 0xFB4934, debating: 0xFABD2F, answered: 0xB8BB26, quiet: 0x7C6F64, reopened: 0xD3869B),
        Theme("Solarized Dark", bg: (0x002B36, 0x073642), ink: 0xEEE8D5, dim: 0x93A1A1,
              raised: 0xDC322F, debating: 0xB58900, answered: 0x859900, quiet: 0x586E75, reopened: 0x6C71C4),
        Theme("Solarized Light", dark: false, bg: (0xFDF6E3, 0xEEE8D5), ink: 0x073642, dim: 0x657B83,
              raised: 0xDC322F, debating: 0xB58900, answered: 0x859900, quiet: 0x93A1A1, reopened: 0x6C71C4),
    ]

    static func named(_ name: String?) -> Theme {
        all.first { $0.name == name } ?? all[0]
    }

    /// The theme in use. Views read their colours from here; TopicStore.themeName sets it
    /// and, being published, makes the views draw again.
    static var current = Theme.named(TopicStore.savedThemeName())
}

extension Color {
    /// 0xRRGGBB
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}
