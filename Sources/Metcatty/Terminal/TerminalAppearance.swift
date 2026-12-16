// Metcatty — GPL-3.0-or-later.
import AppKit
import MetcattyCore
import Observation
import SwiftTerm

struct TerminalTheme: Identifiable, Hashable, Codable {
    var id: String
    var name: String
    var isDark: Bool
    /// background, foreground, cursor, selection, then 16 ANSI colors.
    var hex: [String]

    var background: NSColor { NSColor(hexString: hex[0]) }
    var foreground: NSColor { NSColor(hexString: hex[1]) }
    var cursor: NSColor { NSColor(hexString: hex[2]) }
    var selection: NSColor { NSColor(hexString: hex[3]) }
    var ansi: [SwiftTerm.Color] { hex[4..<20].map(SwiftTerm.Color.init(hexString:)) }

    var isCustom: Bool { id.hasPrefix("custom-") }

    /// User themes (kept in sync by `AppSettings`).
    nonisolated(unsafe) static var custom: [TerminalTheme] = []
    static var all: [TerminalTheme] { custom + builtin }

    static func byId(_ id: String?) -> TerminalTheme {
        custom.first { $0.id == id } ?? builtin.first { $0.id == id } ?? builtin[0]
    }

    /// Editable copy of this theme.
    func duplicated(name: String? = nil) -> TerminalTheme {
        TerminalTheme(id: "custom-\(UUID().uuidString.prefix(8))", name: name ?? "\(self.name) Copy", isDark: isDark, hex: hex)
    }

    static let slotNames: [String] = [
        "Background", "Foreground", "Cursor", "Selection",
        "Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White",
        "Bright Black", "Bright Red", "Bright Green", "Bright Yellow", "Bright Blue", "Bright Magenta", "Bright Cyan", "Bright White",
    ]
}

extension NSColor {
    convenience init(hexString: String) {
        let (r, g, b) = parseHex(hexString)
        self.init(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }

    var hexString: String {
        guard let c = usingColorSpace(.sRGB) else { return "#000000" }
        return String(format: "#%02X%02X%02X", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
    }
}

extension SwiftTerm.Color {
    convenience init(hexString: String) {
        let (r, g, b) = parseHex(hexString)
        self.init(red: UInt16(r) * 257, green: UInt16(g) * 257, blue: UInt16(b) * 257)
    }
}

private func parseHex(_ s: String) -> (Int, Int, Int) {
    var h = s.trimmingCharacters(in: .whitespaces)
    if h.hasPrefix("#") { h.removeFirst() }
    if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
    let v = Int(h.prefix(6), radix: 16) ?? 0
    return ((v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff)
}

enum CursorShape: String, CaseIterable, Identifiable {
    case block, underline, bar
    var id: String { rawValue }
    var title: LocalizedStringResource {
        switch self {
        case .block: "Block"
        case .underline: "Underline"
        case .bar: "Bar"
        }
    }

    func style(blink: Bool) -> CursorStyle {
        switch self {
        case .block: blink ? .blinkBlock : .steadyBlock
        case .underline: blink ? .blinkUnderline : .steadyUnderline
        case .bar: blink ? .blinkBar : .steadyBar
        }
    }
}

struct TerminalAppearance {
    var theme: TerminalTheme
    var fontName: String
    var fontSize: CGFloat
    var optionAsMeta: Bool
    var cursor: CursorShape = .block
    var cursorBlink = true
    var scrollback = 10_000

    var font: NSFont {
        NSFont(name: fontName, size: fontSize) ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
    }
}

/// App-wide preferences persisted in UserDefaults (no secrets here).
@MainActor
@Observable
final class AppSettings {
    private let defaults = UserDefaults.standard

    // MARK: Terminal appearance
    var themeId: String { didSet { defaults.set(themeId, forKey: "terminal.themeId"); bump() } }
    var fontName: String { didSet { defaults.set(fontName, forKey: "terminal.fontName"); bump() } }
    var fontSize: Double { didSet { defaults.set(fontSize, forKey: "terminal.fontSize"); bump() } }
    var optionAsMeta: Bool { didSet { defaults.set(optionAsMeta, forKey: "terminal.optionAsMeta"); bump() } }
    var cursorShape: CursorShape { didSet { defaults.set(cursorShape.rawValue, forKey: "terminal.cursorShape"); bump() } }
    var cursorBlink: Bool { didSet { defaults.set(cursorBlink, forKey: "terminal.cursorBlink"); bump() } }
    var scrollback: Int { didSet { defaults.set(scrollback, forKey: "terminal.scrollback"); bump() } }
    /// Whole-window opacity (Netcatty "window opacity"), 0.3…1.
    var windowOpacity: Double { didSet { defaults.set(windowOpacity, forKey: "window.opacity") } }
    var customThemes: [TerminalTheme] {
        didSet {
            TerminalTheme.custom = customThemes
            defaults.set(try? JSONEncoder().encode(customThemes), forKey: "terminal.customThemes")
            bump()
        }
    }
    var keywordHighlightEnabled: Bool { didSet { defaults.set(keywordHighlightEnabled, forKey: "terminal.keywordHighlight"); bump() } }
    var keywordRules: [KeywordHighlightRule] {
        didSet { defaults.set(try? JSONEncoder().encode(keywordRules), forKey: "terminal.keywordRules"); bump() }
    }
    /// Incremented whenever something that affects open terminals changes.
    private(set) var appearanceRevision = 0
    private func bump() { appearanceRevision &+= 1 }

    // MARK: Terminal behaviour
    var copyOnSelect: Bool { didSet { defaults.set(copyOnSelect, forKey: "terminal.copyOnSelect") } }
    var confirmMultilinePaste: Bool { didSet { defaults.set(confirmMultilinePaste, forKey: "terminal.confirmMultilinePaste") } }
    var showComposeBar: Bool { didSet { defaults.set(showComposeBar, forKey: "terminal.showComposeBar") } }

    // MARK: Session logs
    /// Where the save panel starts. Empty = ``defaultSessionLogDirectory``
    /// (`~/Documents/Metcatty Logs`).
    var sessionLogDirectory: String { didSet { defaults.set(sessionLogDirectory, forKey: "sessionLog.directory") } }
    /// File format of a new session log (Netcatty `settings.sessionLogs.format`).
    var sessionLogFormat: SessionLogFormat {
        didSet { defaults.set(sessionLogFormat.rawValue, forKey: "sessionLog.format") }
    }
    /// Prefix every txt/html line with its local arrival time.
    var sessionLogTimestamps: Bool { didSet { defaults.set(sessionLogTimestamps, forKey: "sessionLog.timestamps") } }
    /// Bundle path of the application chosen with “Open With…” (nil = system default).
    var sessionLogApplicationPath: String? {
        didSet { defaults.set(sessionLogApplicationPath, forKey: "sessionLog.applicationPath") }
    }

    /// Folder the save panel offers when ``sessionLogDirectory`` is empty.
    static var defaultSessionLogDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("Metcatty Logs", isDirectory: true)
    }

    /// Resolved log folder: the configured one, else the default, creating it
    /// when needed. Falls back to the home folder if it cannot be created.
    static func resolvedSessionLogDirectory(_ configured: String) -> URL {
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let fallback = defaultSessionLogDirectory
            try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
            return FileManager.default.fileExists(atPath: fallback.path)
                ? fallback
                : FileManager.default.homeDirectoryForCurrentUser
        }
        let url = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return url
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// The folder the save panel starts in.
    var sessionLogDirectoryURL: URL { Self.resolvedSessionLogDirectory(sessionLogDirectory) }

    // MARK: Connection
    var connectTimeout: Int { didSet { defaults.set(connectTimeout, forKey: "ssh.connectTimeout") } }
    var keepaliveInterval: Int { didSet { defaults.set(keepaliveInterval, forKey: "ssh.keepaliveInterval") } }
    var autoReconnect: Bool { didSet { defaults.set(autoReconnect, forKey: "ssh.autoReconnect") } }
    var autoReconnectAttempts: Int { didSet { defaults.set(autoReconnectAttempts, forKey: "ssh.autoReconnectAttempts") } }
    var restoreSessions: Bool { didSet { defaults.set(restoreSessions, forKey: "app.restoreSessions") } }

    var appLockEnabled: Bool { didSet { defaults.set(appLockEnabled, forKey: "security.appLock") } }

    // MARK: Catty Agent provider
    /// One configuration per provider preset (id = provider id); secrets live in the Keychain.
    var aiProviders: [String: ProviderConfig] {
        didSet { defaults.set(try? JSONEncoder().encode(aiProviders), forKey: "ai.providers") }
    }
    var aiActiveProvider: AIProviderId { didSet { defaults.set(aiActiveProvider.rawValue, forKey: "ai.activeProvider") } }

    /// The active provider configuration (created from its preset on first use).
    var aiProvider: ProviderConfig {
        get { aiProviders[aiActiveProvider.rawValue] ?? ProviderConfig(id: aiActiveProvider.rawValue, providerId: aiActiveProvider) }
        set { aiProviders[newValue.id] = newValue }
    }

    /// Migrates the stage-1 single endpoint (ai.baseURL / ai.model) into a "custom" provider.
    private static func loadAIProviders(_ d: UserDefaults) -> ([String: ProviderConfig], AIProviderId) {
        if let data = d.data(forKey: "ai.providers"),
           let saved = try? JSONDecoder().decode([String: ProviderConfig].self, from: data) {
            let active = d.string(forKey: "ai.activeProvider").flatMap(AIProviderId.init(rawValue:)) ?? .openai
            return (saved, active)
        }
        if let legacyURL = d.string(forKey: "ai.baseURL") {
            var custom = ProviderConfig(id: AIProviderId.custom.rawValue, providerId: .custom, style: .openai,
                                        baseURL: legacyURL, defaultModel: d.string(forKey: "ai.model") ?? "gpt-4o-mini")
            custom.openaiApi = .chat
            return ([custom.id: custom], .custom)
        }
        return ([:], .openai)
    }

    /// "system", "zh-Hans" or "en". Stored as the app-level `AppleLanguages`
    /// override so Bundle / String(localized:) pick it up on next launch;
    /// SwiftUI views follow immediately through `\.locale`.
    var language: String {
        didSet {
            defaults.set(language, forKey: "app.language")
            if language == "system" {
                defaults.removeObject(forKey: "AppleLanguages")
            } else {
                defaults.set([language], forKey: "AppleLanguages")
            }
            languageChangedSinceLaunch = language != launchLanguage
        }
    }
    private(set) var languageChangedSinceLaunch = false
    @ObservationIgnored private let launchLanguage: String

    /// Locale for SwiftUI's environment (nil = system).
    var locale: Locale? { language == "system" ? nil : Locale(identifier: language) }

    static let languages: [(id: String, name: String)] = [
        ("system", "System / 跟随系统"),
        ("zh-Hans", "简体中文"),
        ("en", "English"),
    ]

    init() {
        let d = UserDefaults.standard
        themeId = d.string(forKey: "terminal.themeId") ?? "netcatty-dark"
        fontName = d.string(forKey: "terminal.fontName") ?? "SF Mono"
        let size = d.double(forKey: "terminal.fontSize")
        fontSize = size > 0 ? size : 13
        optionAsMeta = d.object(forKey: "terminal.optionAsMeta") as? Bool ?? true
        cursorShape = d.string(forKey: "terminal.cursorShape").flatMap(CursorShape.init(rawValue:)) ?? .block
        cursorBlink = d.object(forKey: "terminal.cursorBlink") as? Bool ?? true
        let sb = d.integer(forKey: "terminal.scrollback")
        scrollback = sb > 0 ? sb : 10_000
        let op = d.double(forKey: "window.opacity")
        windowOpacity = op >= 0.3 ? min(op, 1) : 1
        let themes = d.data(forKey: "terminal.customThemes").flatMap { try? JSONDecoder().decode([TerminalTheme].self, from: $0) } ?? []
        customThemes = themes
        TerminalTheme.custom = themes
        keywordHighlightEnabled = d.object(forKey: "terminal.keywordHighlight") as? Bool ?? true
        keywordRules = KeywordHighlightRule.normalize(
            d.data(forKey: "terminal.keywordRules").flatMap { try? JSONDecoder().decode([KeywordHighlightRule].self, from: $0) })
        copyOnSelect = d.bool(forKey: "terminal.copyOnSelect")
        confirmMultilinePaste = d.object(forKey: "terminal.confirmMultilinePaste") as? Bool ?? true
        showComposeBar = d.bool(forKey: "terminal.showComposeBar")
        sessionLogDirectory = d.string(forKey: "sessionLog.directory") ?? ""
        sessionLogFormat = d.string(forKey: "sessionLog.format").flatMap(SessionLogFormat.init(rawValue:)) ?? .txt
        sessionLogTimestamps = d.bool(forKey: "sessionLog.timestamps")
        sessionLogApplicationPath = d.string(forKey: "sessionLog.applicationPath")
        let ct = d.integer(forKey: "ssh.connectTimeout")
        connectTimeout = ct > 0 ? ct : 20
        keepaliveInterval = d.object(forKey: "ssh.keepaliveInterval") as? Int ?? 30
        autoReconnect = d.object(forKey: "ssh.autoReconnect") as? Bool ?? true
        let ra = d.integer(forKey: "ssh.autoReconnectAttempts")
        autoReconnectAttempts = ra > 0 ? ra : 5
        restoreSessions = d.object(forKey: "app.restoreSessions") as? Bool ?? true
        appLockEnabled = d.bool(forKey: "security.appLock")
        let ai = Self.loadAIProviders(d)
        aiProviders = ai.0
        aiActiveProvider = ai.1
        let lang = d.string(forKey: "app.language") ?? "system"
        language = lang
        launchLanguage = lang
    }

    /// Relaunches the app bundle (used after switching language).
    func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    func appearance(for host: Host?) -> TerminalAppearance {
        TerminalAppearance(
            theme: TerminalTheme.byId(host?.theme ?? themeId),
            fontName: host?.fontFamily ?? fontName,
            fontSize: CGFloat(host?.fontSize ?? fontSize),
            optionAsMeta: optionAsMeta,
            cursor: cursorShape,
            cursorBlink: cursorBlink,
            scrollback: scrollback
        )
    }

    /// nil when highlighting is off or no rule is enabled.
    func makeHighlighter() -> KeywordHighlighter? {
        guard keywordHighlightEnabled else { return nil }
        let h = KeywordHighlighter(rules: keywordRules)
        return h.isEmpty ? nil : h
    }

    func upsertCustomTheme(_ theme: TerminalTheme) {
        if let i = customThemes.firstIndex(where: { $0.id == theme.id }) { customThemes[i] = theme } else { customThemes.append(theme) }
    }

    func deleteCustomTheme(id: String) {
        customThemes.removeAll { $0.id == id }
        if themeId == id { themeId = "netcatty-dark" }
    }

    static let monospacedFonts: [String] = {
        let names = NSFontManager.shared.availableFontFamilies.filter { family in
            guard let f = NSFont(name: family, size: 12) else { return false }
            return f.isFixedPitch || family.localizedCaseInsensitiveContains("mono") || family.localizedCaseInsensitiveContains("code")
        }
        return Array(Set(names + ["SF Mono", "Menlo"])).sorted()
    }()
}
