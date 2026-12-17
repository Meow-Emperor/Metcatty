// Metcatty — GPL-3.0-or-later.
// Block-level Markdown rendering for AI chat replies (D-12). Parsing lives in
// MetcattyCore (`MarkdownBlockParser` / `MarkdownStreamingParser`).
import AppKit
import MetcattyCore
import SwiftUI

struct MarkdownView: View {
    let blocks: [MarkdownBlock]
    /// Shown only for shell code blocks when non-nil.
    var onTypeIntoTerminal: ((String) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                blockView(block)
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            (url.scheme == "http" || url.scheme == "https") ? .systemAction : .discarded
        })
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block.kind {
        case .paragraph:
            textBlock(Text(block.text))
        case .heading(let level):
            textBlock(Text(block.text).font(Self.headingFont(level)))
        case .codeBlock(let language):
            CodeBlockView(code: block.plain, language: language, onTypeIntoTerminal: onTypeIntoTerminal)
        case .listItem(let ordered, let ordinal, let depth):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: ordered ? "\(ordinal)." : "•")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                textBlock(Text(block.text))
            }
            .padding(.leading, CGFloat(depth) * 14)
        case .blockQuote(let depth):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(.secondary)
                    .frame(width: 3)
                textBlock(Text(block.text).foregroundStyle(.secondary))
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, CGFloat(depth) * 14)
        case .table(let rows, let headerRowCount):
            MarkdownTableView(rows: rows, headerRowCount: headerRowCount)
        case .thematicBreak:
            Divider()
        }
    }

    private func textBlock(_ text: Text) -> some View {
        text
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title3.bold()
        case 2: return .headline
        default: return .subheadline.bold()
        }
    }
}

/// A fenced code block: never wraps, scrolls horizontally, with Copy and
/// (for shell languages) Type into Terminal actions.
struct CodeBlockView: View {
    let code: String
    let language: String?
    var onTypeIntoTerminal: ((String) -> Void)? = nil

    @ViewState private var copied = false
    @ViewState private var copyToken = 0

    private static let shellLanguages: Set<String> = ["bash", "sh", "zsh", "shell", "console", "fish"]

    private var languageLabel: String { language ?? "text" }

    private var isShell: Bool {
        guard let language else { return false }
        return Self.shellLanguages.contains(language.lowercased())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(verbatim: languageLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if let onTypeIntoTerminal, isShell {
                    Button {
                        onTypeIntoTerminal(code)
                    } label: {
                        Label("Type into Terminal", systemImage: "terminal")
                    }
                    .help("Type into Terminal")
                    .accessibilityLabel("Type into Terminal")
                }
                Button(action: copy) {
                    if copied {
                        Label("Copied", systemImage: "checkmark")
                    } else {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                }
                .help("Copy")
                .accessibilityLabel("Copy")
            }
            .buttonStyle(.borderless)
            .font(.caption)

            ScrollView(.horizontal) {
                Text(code)
                    .font(.system(.callout, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: false)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Code, language \(languageLabel)"))
    }

    private func copy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(code, forType: .string)
        copied = true
        copyToken += 1
        let token = copyToken
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if copyToken == token { copied = false }
        }
    }
}

/// A GFM table; scrolls horizontally when wider than the panel.
private struct MarkdownTableView: View {
    let rows: [[AttributedString]]
    let headerRowCount: Int

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(cell)
                                .fontWeight(index < headerRowCount ? .bold : nil)
                                .textSelection(.enabled)
                        }
                    }
                    if index + 1 == headerRowCount {
                        Divider()
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }
}
