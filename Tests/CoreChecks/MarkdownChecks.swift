import Foundation

import MetcattyCore

// Block-level Markdown for the AI chat panel (D-12).

private func kinds(_ blocks: [MarkdownBlock]) -> [MarkdownBlockKind] { blocks.map(\.kind) }

func markdownCodeBlocks() {
    let one = MarkdownBlockParser.parse("```bash\ndu -sh /var/* | sort -h\n```")
    check(one.count == 1)
    check(one.first?.kind == .codeBlock(language: "bash"))
    check(one.first?.plain.contains("du -sh /var/* | sort -h") == true)
    check(one.first?.plain == "du -sh /var/* | sort -h")   // exactly one trailing "\n" trimmed

    let multi = MarkdownBlockParser.parse("Intro\n\n```\nif x {\n    y\n}\n\n\nz\n```\n\nAfter")
    check(multi.count == 3)
    check(multi[1].kind == .codeBlock(language: nil))
    check(multi[1].plain == "if x {\n    y\n}\n\n\nz")
    check(multi[2].plain == "After")

    let tilde = MarkdownBlockParser.parse("~~~python\nprint(1)\n~~~")
    check(tilde.map(\.kind) == [.codeBlock(language: "python")] && tilde.first?.plain == "print(1)")
}

func markdownHeadingsAndParagraphs() {
    let heading = MarkdownBlockParser.parse("## 磁盘情况")
    check(heading.count == 1 && heading.first?.kind == .heading(level: 2) && heading.first?.plain == "磁盘情况")
    check(heading.first?.id == "0-h2")

    check(MarkdownBlockParser.parse("").isEmpty)
    let hello = MarkdownBlockParser.parse("hello")
    check(hello.count == 1 && hello.first?.kind == .paragraph && hello.first?.plain == "hello")

    let two = MarkdownBlockParser.parse("First para.\n\nSecond para.")
    check(kinds(two) == [.paragraph, .paragraph])
    check(two.map(\.plain) == ["First para.", "Second para."])
    check(Set(two.map(\.id)).count == 2)

    let rule = MarkdownBlockParser.parse("above\n\n---\n\nbelow")
    check(kinds(rule) == [.paragraph, .thematicBreak, .paragraph])

    // Soft break -> the single space Foundation produces; hard break -> "\n".
    check(MarkdownBlockParser.parse("line one\nline two").first?.plain == "line one line two")
    check(MarkdownBlockParser.parse("hard  \nbreak").first?.plain == "hard\nbreak")
    check(MarkdownBlockParser.parse("hard\\\nbreak").first?.plain == "hard\nbreak")
}

func markdownInlineStyles() {
    let blocks = MarkdownBlockParser.parse("**bold** and `code` [link](https://example.com)")
    check(blocks.count == 1 && blocks.first?.kind == .paragraph)
    guard let text = blocks.first?.text else { return }
    var strong = false, code = false, link = false, intent = false
    for run in text.runs {
        if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true { strong = true }
        if run.inlinePresentationIntent?.contains(.code) == true { code = true }
        if run.link?.absoluteString == "https://example.com" { link = true }
        if run.presentationIntent != nil { intent = true }
    }
    check(strong && code && link)
    check(!intent)                                   // block-level attribute stripped
    check(blocks.first?.plain == "bold and code link")
}

func markdownLists() {
    let bullets = MarkdownBlockParser.parse("- 根分区\n- /var")
    check(bullets.count == 2)
    check(bullets.allSatisfy {
        if case .listItem(ordered: false, _, depth: 0) = $0.kind { return true }; return false
    })
    check(bullets.map(\.plain) == ["根分区", "/var"])

    let ordered = MarkdownBlockParser.parse("1. a\n2. b")
    check(kinds(ordered) == [.listItem(ordered: true, ordinal: 1, depth: 0),
                             .listItem(ordered: true, ordinal: 2, depth: 0)])
    let startsAt3 = MarkdownBlockParser.parse("3. c\n4. d")
    check(kinds(startsAt3).first == .listItem(ordered: true, ordinal: 3, depth: 0))

    let nested = MarkdownBlockParser.parse("- a\n  - b")
    check(nested.count == 2)
    if nested.count == 2 {
        if case .listItem(false, _, 0) = nested[0].kind {} else { check(false) }
        if case .listItem(false, _, 1) = nested[1].kind {} else { check(false) }
    }
    // Ordered list nested in an unordered one.
    let mixed = MarkdownBlockParser.parse("- a\n  1. x\n  2. y\n- b")
    check(kinds(mixed) == [.listItem(ordered: false, ordinal: 1, depth: 0),
                           .listItem(ordered: true, ordinal: 1, depth: 1),
                           .listItem(ordered: true, ordinal: 2, depth: 1),
                           .listItem(ordered: false, ordinal: 2, depth: 0)])

    // A loose item with two paragraphs stays one block.
    let loose = MarkdownBlockParser.parse("- item\n\n  second para")
    check(loose.count == 1 && loose.first?.plain == "item\nsecond para")

    // Foundation has no task lists: the marker is rewritten.
    let tasks = MarkdownBlockParser.parse("- [ ] todo\n- [x] done")
    check(tasks.map(\.plain) == ["☐ todo", "☑ done"])
}

func markdownQuotesAndTables() {
    let quote = MarkdownBlockParser.parse("> quote")
    check(kinds(quote) == [.blockQuote(depth: 0)] && quote.first?.plain == "quote")
    let nestedQuote = MarkdownBlockParser.parse("> outer\n>> inner")
    check(kinds(nestedQuote) == [.blockQuote(depth: 0), .blockQuote(depth: 1)])

    // Native Foundation GFM table path.
    let table = MarkdownBlockParser.parse("| a | b |\n|---|---|\n| 1 | 2 |")
    check(table.count == 1)
    if case .table(let rows, let header)? = table.first?.kind {
        check(header == 1)
        check(rows.map { $0.map { String($0.characters) } } == [["a", "b"], ["1", "2"]])
    } else {
        check(false)
    }
    check(table.first?.plain == "a | b\n1 | 2")

    // Empty cells are kept in place; inline styles survive in cells.
    let sparse = MarkdownBlockParser.parse("| k | v |\n|---|---|\n| **x** |  |\n|  | 2 |")
    if case .table(let rows, _)? = sparse.first?.kind {
        check(rows.map { $0.map { String($0.characters) } } == [["k", "v"], ["x", ""], ["", "2"]])
        check(rows.count > 1 && rows[1][0].runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
    } else {
        check(false)
    }
}

@MainActor
func markdownStreaming() {
    let parser = MarkdownStreamingParser()
    let first = parser.blocks(for: "Para one\n\n```sh\nls -la")
    check(kinds(first) == [.paragraph, .codeBlock(language: "sh")])
    check(first.count == 2 && first[1].plain.contains("ls -la"))
    check(first.count == 2 && first[1].id.hasPrefix("1-"))

    let full = "Para one\n\n```sh\nls -la\n\ndf -h\n```\n\n## Done\n\n- ok"
    let second = parser.blocks(for: "Para one\n\n```sh\nls -la\n\ndf -h")
    check(second.first?.id == first.first?.id)
    check(second.count == 2 && second[1].plain == "ls -la\n\ndf -h")   // blank line inside the fence is not a split
    let last = parser.blocks(for: full)
    check(last.first?.id == first.first?.id)
    check(kinds(last) == kinds(MarkdownBlockParser.parse(full)))
    check(last.map(\.id) == MarkdownBlockParser.parse(full).map(\.id))

    // Unclosed opener with no body yet still renders as a code block.
    let opener = MarkdownStreamingParser().blocks(for: "Intro\n\n```python")
    check(kinds(opener) == [.paragraph, .codeBlock(language: "python")])
    check(MarkdownStreamingParser().blocks(for: "").isEmpty)

    // Character-by-character stream over context-sensitive constructs: the
    // result always matches a whole-document parse once the text is complete,
    // and earlier block ids never change once the block is followed by more.
    let tricky = """
    # Title

    - a

      continued a

      - nested after blank

    1. one

    2. two

    > quote

    ```sh
    echo 1

    echo 2
    ```

    | h1 | h2 |
    |----|----|
    | c1 | c2 |

        indented code

        more indented

    ---

    Final paragraph with **bold**.
    """
    let streaming = MarkdownStreamingParser()
    var previous: [MarkdownBlock] = []
    var idsStable = true
    var prefixText = ""
    for ch in tricky {
        prefixText.append(ch)
        let now = streaming.blocks(for: prefixText)
        // Every block except the last two (prefix/tail boundary) keeps its id.
        for (old, new) in zip(previous.dropLast(2), now) where old.id != new.id { idsStable = false }
        previous = now
    }
    let whole = MarkdownBlockParser.parse(tricky)
    check(idsStable)
    check(previous.map(\.id) == whole.map(\.id))
    check(previous == whole)
    check(kinds(whole).contains(.listItem(ordered: false, ordinal: 1, depth: 1)))
    check(whole.first { $0.plain.hasPrefix("indented code") }?.plain == "indented code\n\nmore indented")

    // A different message on the same parser starts over.
    check(kinds(streaming.blocks(for: "New reply")) == [.paragraph])
}

func markdownRobustness() {
    // Never empty for non-blank input, never a crash.
    for input in ["[ref]: https://example.com", "<div>", "```", "|", "***", "\u{0}"] {
        check(!MarkdownBlockParser.parse(input).isEmpty)
    }
    check(MarkdownBlockParser.parse("   \n  ").isEmpty)

    // 50 KB reply: parse and a full streaming pass stay fast.
    var big = ""
    var n = 0
    while big.utf8.count < 50_000 {
        n += 1
        big += "## Section \(n)\n\nSome **bold** text with `code` and a [link](https://example.com).\n"
        big += "Another line of the same paragraph.\n\n- item one\n- item two\n  - nested\n\n"
        big += "```bash\nfor i in $(seq 1 10); do\n    echo $i\ndone\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n"
    }
    let start = Date()
    let blocks = MarkdownBlockParser.parse(big)
    let parseTime = Date().timeIntervalSince(start)
    check(blocks.count > n * 5)
    let parser = MarkdownStreamingParser()
    let streamStart = Date()
    var streamed: [MarkdownBlock] = []
    var index = big.startIndex
    while index < big.endIndex {   // ~1 KB deltas
        index = big.index(index, offsetBy: 1024, limitedBy: big.endIndex) ?? big.endIndex
        streamed = parser.blocks(for: String(big[..<index]))
    }
    let streamTime = Date().timeIntervalSince(streamStart)
    check(kinds(streamed) == kinds(blocks))
    print("    50 KB: parse \(String(format: "%.3f", parseTime))s, streamed in 1 KB steps \(String(format: "%.3f", streamTime))s")
    check(parseTime < 1.0)
    check(streamTime < 10.0)
}

@MainActor
func runMarkdownChecks() {
    run("markdownCodeBlocks", markdownCodeBlocks)
    run("markdownHeadingsAndParagraphs", markdownHeadingsAndParagraphs)
    run("markdownInlineStyles", markdownInlineStyles)
    run("markdownLists", markdownLists)
    run("markdownQuotesAndTables", markdownQuotesAndTables)
    run("markdownStreaming", markdownStreaming)
    run("markdownRobustness", markdownRobustness)
}
