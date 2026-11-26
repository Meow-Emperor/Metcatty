// Metcatty — derived from Netcatty (electron/bridges/sessionLogsBridge.cjs),
// GPL-3.0-or-later.
//
// HTML document template for session logs: a light/dark aware page that hosts
// the renderer's per-line `<span style="…">` output.
import Foundation

/// Wraps rendered HTML fragments in the standalone session-log document used by
/// Netcatty (`wrapTerminalHtmlContent`).
public enum SessionLogHTML {
    /// Escapes `& < > " '` so remote output can never inject markup.
    public static func escape(_ text: String) -> String {
        var out = String()
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#039;"
            default: out.append(ch)
            }
        }
        return out
    }

    /// Builds the full document around `htmlContent` (already-escaped spans).
    /// `startTime` is shown in the header next to the host label.
    public static func wrap(htmlContent: String, hostLabel: String, startTime: Date) -> String {
        let palette = extendedPalette(htmlContent)
        let safeHost = escape(hostLabel.isEmpty ? "Unknown" : hostLabel)
        let safeDate = escape(DateFormatter.localizedString(
            from: startTime, dateStyle: .medium, timeStyle: .medium
        ))

        return """
        <!DOCTYPE html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta name="color-scheme" content="light dark">
          <title>Session Log - \(safeHost)</title>
          <style>
            :root {
              color-scheme: light dark;
              /* Day palette (default): readable on light browser/OS themes. */
              --term-default-bg: #ffffff;
              --term-default-fg: #24292f;
              --term-header-fg: #6a737d;
              --term-border: #d0d7de;
              /* ANSI palette (basic 0-7, bright 8-15) tuned for the light background. */
              --ansi-0: #000000;
              --ansi-1: #cd3131;
              --ansi-2: #008000;
              --ansi-3: #747700;
              --ansi-4: #0451a5;
              --ansi-5: #bc05bc;
              --ansi-6: #007c9b;
              --ansi-7: #555555;
              --ansi-8: #666666;
              --ansi-9: #cd3131;
              --ansi-10: #008500;
              --ansi-11: #797600;
              --ansi-12: #0451a5;
              --ansi-13: #bc05bc;
              --ansi-14: #007c9b;
              --ansi-15: #767676;
              \(palette.light)
            }
            @media (prefers-color-scheme: dark) {
              :root {
                --term-default-bg: #1e1e1e;
                --term-default-fg: #d4d4d4;
                --term-header-fg: #888888;
                --term-border: #444444;
                --ansi-0: #000000;
                --ansi-1: #cd3131;
                --ansi-2: #0dbc79;
                --ansi-3: #e5e510;
                --ansi-4: #2472c8;
                --ansi-5: #bc3fbc;
                --ansi-6: #11a8cd;
                --ansi-7: #e5e5e5;
                --ansi-8: #666666;
                --ansi-9: #f14c4c;
                --ansi-10: #23d18b;
                --ansi-11: #f5f543;
                --ansi-12: #3b8eea;
                --ansi-13: #d670d6;
                --ansi-14: #29b8db;
                --ansi-15: #ffffff;
                \(palette.dark)
              }
            }
            body {
              background: var(--term-default-bg);
              color: var(--term-default-fg);
              font-family: ui-monospace, 'Cascadia Mono', 'JetBrains Mono', 'SF Mono',
                Consolas, Monaco, Menlo, monospace;
              font-size: 13px;
              line-height: 1.5;
              padding: 20px;
              white-space: pre-wrap;
              word-wrap: break-word;
            }
            .header {
              border-bottom: 1px solid var(--term-border);
              padding-bottom: 10px;
              margin-bottom: 20px;
              color: var(--term-header-fg);
            }
          </style>
        </head>
        <body>
          <div class="header">
            Host: \(safeHost)<br>
            Date: \(safeDate)
          </div>
          <div class="content">\(htmlContent)</div>
        </body>
        </html>
        """
    }

    // MARK: Extended truecolor palette

    /// Collects `var(--term-custom-RRGGBB, #rrggbb)` colors emitted for 256/RGB
    /// SGR and defines a light-theme variant that keeps a usable contrast ratio.
    private static func extendedPalette(_ htmlContent: String) -> (light: String, dark: String) {
        var seen = Set<String>()
        var order: [String] = []
        let pattern = try? NSRegularExpression(pattern: "var\\(--term-custom-([a-f0-9]{6}), #[a-f0-9]{6}\\)")
        let range = NSRange(htmlContent.startIndex..., in: htmlContent)
        for match in pattern?.matches(in: htmlContent, range: range) ?? [] {
            guard let hexRange = Range(match.range(at: 1), in: htmlContent) else { continue }
            let hex = String(htmlContent[hexRange]).lowercased()
            if seen.insert(hex).inserted { order.append(hex) }
        }

        var light: [String] = []
        var dark: [String] = []
        for hex in order {
            let channels = stride(from: 0, to: 6, by: 2).map { offset -> Double in
                let start = hex.index(hex.startIndex, offsetBy: offset)
                let end = hex.index(start, offsetBy: 2)
                return Double(UInt32(hex[start..<end], radix: 16) ?? 0)
            }
            let linear = channels.map { channel -> Double in
                let value = channel / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            let luminance = linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722
            let maxLuminance = 1.05 / 4.5 - 0.05
            var adjusted = channels
            if luminance > maxLuminance {
                let scale = maxLuminance / luminance
                adjusted = linear.map { channel -> Double in
                    let value = channel * scale
                    let srgb = value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
                    return (srgb * 255).rounded(.down)
                }
            }
            let lightHex = adjusted.map { hex2(Int($0)) }.joined()
            light.append("--term-custom-\(hex): #\(lightHex);")
            dark.append("--term-custom-\(hex): #\(hex);")
        }

        return (light.joined(separator: "\n      "), dark.joined(separator: "\n        "))
    }

    private static func hex2(_ value: Int) -> String {
        let clamped = max(0, min(255, value))
        let text = String(clamped, radix: 16)
        return text.count < 2 ? "0" + text : text
    }
}
