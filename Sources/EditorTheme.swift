import AppKit

enum EditorTheme: String, CaseIterable {
    case darkBackground = "dark-background"
    case lightBackground = "light-background"
    case smoooooth
    case solarizedDark = "solarized-dark"
    case solarizedLight = "solarized-light"
    case tangoDark = "tango-dark"
    case tangoLight = "tango-light"

    var title: String {
        switch self {
        case .darkBackground: "Dark Background"
        case .lightBackground: "Light Background"
        case .smoooooth: "Smoooooth"
        case .solarizedDark: "Solarized Dark"
        case .solarizedLight: "Solarized Light"
        case .tangoDark: "Tango Dark"
        case .tangoLight: "Tango Light"
        }
    }

    var appearance: NSAppearance? {
        switch self {
        case .darkBackground, .smoooooth, .solarizedDark, .tangoDark: NSAppearance(named: .darkAqua)
        case .lightBackground, .solarizedLight, .tangoLight: NSAppearance(named: .aqua)
        }
    }

    // Editor colors follow MarkdownRE's iTerm2 presets.
    var palette: EditorPalette {
        switch self {
        case .darkBackground:
            EditorPalette(background: 0x000000, foreground: 0xBBBBBB, cursor: 0xBBBBBB,
                          selection: 0xB5D5FF, selectedText: 0x000000, accent: 0x5555FF, error: 0xFF5555)
        case .lightBackground:
            EditorPalette(background: 0xFFFFFF, foreground: 0x000000, cursor: 0x000000,
                          selection: 0xB5D5FF, selectedText: 0x000000, accent: 0x0000BB, error: 0xBB0000)
        case .smoooooth:
            EditorPalette(background: 0x15191F, foreground: 0xDCDCDC, cursor: 0xFFFFFF,
                          selection: 0xB3D7FF, selectedText: 0x000000, accent: 0xA7ABF2, error: 0xDD7975)
        case .solarizedDark:
            EditorPalette(background: 0x002B36, foreground: 0x839496, cursor: 0x839496,
                          selection: 0x073642, selectedText: 0x93A1A1, accent: 0x268BD2, error: 0xDC322F,
                          chrome: 0x073642, border: 0x586E75)
        case .solarizedLight:
            EditorPalette(background: 0xFDF6E3, foreground: 0x657B83, cursor: 0x657B83,
                          selection: 0xEEE8D5, selectedText: 0x586E75, accent: 0x268BD2, error: 0xDC322F,
                          chrome: 0xEEE8D5, border: 0x93A1A1)
        case .tangoDark:
            EditorPalette(background: 0x000000, foreground: 0xFFFFFF, cursor: 0xFFFFFF,
                          selection: 0xB5D5FF, selectedText: 0x000000, accent: 0x729FCF, error: 0xEF2929)
        case .tangoLight:
            EditorPalette(background: 0xFFFFFF, foreground: 0x000000, cursor: 0x000000,
                          selection: 0xB5D5FF, selectedText: 0x000000, accent: 0x3465A4, error: 0xCC0000)
        }
    }
}

struct EditorPalette {
    let background: NSColor
    let foreground: NSColor
    let cursor: NSColor
    let selection: NSColor
    let selectedText: NSColor
    let accent: NSColor
    let error: NSColor
    let chrome: NSColor
    let divider: NSColor
    let secondaryText: NSColor

    init(background: UInt32, foreground: UInt32, cursor: UInt32,
         selection: UInt32, selectedText: UInt32, accent: UInt32, error: UInt32,
         chrome: UInt32? = nil, border: UInt32? = nil) {
        self.background = Self.color(background)
        self.foreground = Self.color(foreground)
        self.cursor = Self.color(cursor)
        self.selection = Self.color(selection)
        self.selectedText = Self.color(selectedText)
        self.accent = Self.color(accent)
        self.error = Self.color(error)

        let chromeColor = chrome.map(Self.color)
            ?? self.background.blended(withFraction: 0.10, of: self.foreground) ?? self.background
        self.chrome = chromeColor
        let borderColor = border.map(Self.color) ?? self.foreground
        divider = chromeColor.blended(withFraction: border == nil ? 0.20 : 0.62, of: borderColor) ?? borderColor
        secondaryText = chrome == nil
            ? self.foreground.blended(withFraction: 0.15, of: chromeColor) ?? self.foreground
            : self.selectedText
    }

    private static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}
