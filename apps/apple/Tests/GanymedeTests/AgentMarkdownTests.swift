import Foundation
import SwiftUI
import XCTest

final class AgentMarkdownTests: XCTestCase {
    func testParsesNotebookSummaryWithParagraphsTableAndBulletList() {
        let markdown = """
        It's a small **TypeScript** notebook running on the `cdp-kernel`. Eight cells: 4 Markdown, 4 code.

        **What it does, in order**

        | Cell | Type | Content |
        |---|---|---|
        | 0 | code | Hello-world — starter cell. |
        | 4 | code | Renders a Markdown table from `moons` via `jupyter.md\\`...\\`` (has saved output). |
        | 7 | markdown | "Next" — points at the **H** shortcut key. |

        **Things worth noticing**

        - It demos three display mechanisms: plain expression output, `jupyter.md`, and `jupyter.svg`.
        """

        let blocks = AgentMarkdownParser.parse(markdown)
        XCTAssertEqual(blocks.count, 5)

        XCTAssertEqual(
            blocks[0],
            .paragraph("It's a small **TypeScript** notebook running on the `cdp-kernel`. Eight cells: 4 Markdown, 4 code.")
        )
        XCTAssertEqual(blocks[1], .paragraph("**What it does, in order**"))
        XCTAssertEqual(
            blocks[2],
            .table(
                headers: ["Cell", "Type", "Content"],
                alignments: [.leading, .leading, .leading],
                rows: [
                    ["0", "code", "Hello-world — starter cell."],
                    ["4", "code", "Renders a Markdown table from `moons` via `jupyter.md\\`...\\`` (has saved output)."],
                    ["7", "markdown", "\"Next\" — points at the **H** shortcut key."],
                ]
            )
        )
        XCTAssertEqual(blocks[3], .paragraph("**Things worth noticing**"))
        XCTAssertEqual(
            blocks[4],
            .list([
                AgentMarkdownListItem(
                    orderedNumber: nil,
                    taskChecked: nil,
                    indent: 0,
                    text: "It demos three display mechanisms: plain expression output, `jupyter.md`, and `jupyter.svg`."
                ),
            ])
        )
    }

    func testTrimsTrailingBlankLinesAndIgnoresWhitespaceOnlyInput() {
        XCTAssertEqual(
            AgentMarkdownParser.parse("I'll take a look at the notebook.\n\n"),
            [.paragraph("I'll take a look at the notebook.")]
        )
        XCTAssertEqual(AgentMarkdownParser.parse("   \n\n\t  "), [])
    }

    func testParsesHeadingsFencesThematicBreaksAndBlockquotes() {
        let markdown = """
        # Intro to C#
        ### Closed heading ###

        > Line 1
        >
        > - Quoted item

        ```ts
        const x = 1;
        ```

        ---

        ~~~python
        def streaming_unclosed():
            return 42
        """

        let blocks = AgentMarkdownParser.parse(markdown)
        XCTAssertEqual(
            blocks,
            [
                .heading(level: 1, text: "Intro to C#"),
                .heading(level: 3, text: "Closed heading"),
                .blockquote([
                    .paragraph("Line 1"),
                    .list([
                        AgentMarkdownListItem(
                            orderedNumber: nil,
                            taskChecked: nil,
                            indent: 0,
                            text: "Quoted item"
                        ),
                    ]),
                ]),
                .codeBlock(language: "ts", code: "const x = 1;"),
                .thematicBreak,
                .codeBlock(language: "python", code: "def streaming_unclosed():\n    return 42"),
            ]
        )
    }

    func testDoesNotTreatInlineTripleBackticksOrEmphasisAsBlocks() {
        let markdown = """
        ```inline```
        *italic line*
        **bold line**
        """
        XCTAssertEqual(
            AgentMarkdownParser.parse(markdown),
            [.paragraph("```inline```\n*italic line*\n**bold line**")]
        )
    }

    func testParsesTableAlignmentsEmptyCellsCodePipesAndEscapedPipes() {
        let markdown = """
        | Left | Center | Right |
        |:-----|:------:|------:|
        | a | | **c** |
        | `x|y` | `a\\|b` | c\\|d |
        | short |
        | 1 | 2 | 3 | 4 |
        """

        let blocks = AgentMarkdownParser.parse(markdown)
        XCTAssertEqual(
            blocks,
            [
                .table(
                    headers: ["Left", "Center", "Right"],
                    alignments: [.leading, .center, .trailing],
                    rows: [
                        ["a", "", "**c**"],
                        ["`x|y`", "`a|b`", "c|d"],
                        ["short", "", ""],
                        ["1", "2", "3"],
                    ]
                ),
            ]
        )
    }

    func testRejectsMalformedTableDelimitersAndHandlesUnclosedBacktickInTableCell() {
        XCTAssertNil(AgentMarkdownParser.parseTableDelimiterRow("| : | --- |"))
        XCTAssertNil(AgentMarkdownParser.parseTableDelimiterRow("| :: |"))
        XCTAssertNil(AgentMarkdownParser.parseTableDelimiterRow("| -a- |"))

        // Streaming unclosed backtick inside a table row must not swallow the closing pipe.
        XCTAssertEqual(
            AgentMarkdownParser.splitTableRow("| 4 | code | Renders `unclosed |"),
            ["4", "code", "Renders `unclosed"]
        )

        // Paragraph with a backticked or escaped pipe followed by `---` is NOT a 1-column table.
        let notATable = """
        Use `a | b` for union types.
        ---
        """
        XCTAssertEqual(
            AgentMarkdownParser.parse(notATable),
            [
                .paragraph("Use `a | b` for union types."),
                .thematicBreak,
            ]
        )
    }

    func testCapsBlockquoteRecursionDepth() {
        let deep = String(repeating: "> ", count: 10) + "deep text"
        let blocks = AgentMarkdownParser.parse(deep)
        XCTAssertEqual(blocks.count, 1)

        var depth = 0
        var current = blocks[0]
        while case .blockquote(let inner) = current {
            depth += 1
            XCTAssertEqual(inner.count, 1)
            current = inner[0]
        }
        XCTAssertEqual(depth, 8)
        XCTAssertEqual(current, .paragraph("> > deep text"))
    }

    func testParsesNestedOrderedUnorderedAndTaskListsWithContinuations() {
        let markdown = """
        1. First item
           continued line
        \ttab continued
        2. Run code:
            ```python
            print(1)
            ```
        3. Second item
           - [x] Done task
           - [ ] Open task
             - Deep nested
        """

        let blocks = AgentMarkdownParser.parse(markdown)
        XCTAssertEqual(
            blocks,
            [
                .list([
                    AgentMarkdownListItem(
                        orderedNumber: 1,
                        taskChecked: nil,
                        indent: 0,
                        text: "First item\ncontinued line\ntab continued"
                    ),
                    AgentMarkdownListItem(
                        orderedNumber: 2,
                        taskChecked: nil,
                        indent: 0,
                        text: "Run code:"
                    ),
                ]),
                .codeBlock(language: "python", code: "print(1)"),
                .list([
                    AgentMarkdownListItem(
                        orderedNumber: 3,
                        taskChecked: nil,
                        indent: 0,
                        text: "Second item"
                    ),
                    AgentMarkdownListItem(
                        orderedNumber: nil,
                        taskChecked: true,
                        indent: 1,
                        text: "Done task"
                    ),
                    AgentMarkdownListItem(
                        orderedNumber: nil,
                        taskChecked: false,
                        indent: 1,
                        text: "Open task"
                    ),
                    AgentMarkdownListItem(
                        orderedNumber: nil,
                        taskChecked: nil,
                        indent: 2,
                        text: "Deep nested"
                    ),
                ]),
            ]
        )
    }

    func testResolvesReferenceStyleLinksAndPreservesNonURLBracketNotes() {
        let markdown = """
        See [Full][docs], [docs][], [docs], `[docs]`, ![Diagram][docs], \\[docs], and [docs](https://other.example.com).

        [Note]: this is plain prose, not a link definition.

        ```md
        [fenced]: https://ignored.example.com
        ```

        1. Example:
            ```md
        [listfenced]: https://ignored-in-list.example.com
            ```

        [docs]: https://docs.ganymede-server.com/guide
        """

        let blocks = AgentMarkdownParser.parse(markdown)
        XCTAssertEqual(
            blocks,
            [
                .paragraph(
                    "See [Full](https://docs.ganymede-server.com/guide), [docs](https://docs.ganymede-server.com/guide), [docs](https://docs.ganymede-server.com/guide), `[docs]`, ![Diagram][docs], \\[docs], and [docs](https://other.example.com)."
                ),
                .paragraph("[Note]: this is plain prose, not a link definition."),
                .codeBlock(language: "md", code: "[fenced]: https://ignored.example.com"),
                .list([
                    AgentMarkdownListItem(
                        orderedNumber: 1,
                        taskChecked: nil,
                        indent: 0,
                        text: "Example:"
                    ),
                ]),
                .codeBlock(language: "md", code: "[listfenced]: https://ignored-in-list.example.com"),
            ]
        )
    }

    func testFindsLinkDefinitionsAfterAListEndsTheWayParseListEndsIt() {
        let item = AgentMarkdownListItem(orderedNumber: nil, taskChecked: nil, indent: 0, text: "item")
        let resolved = AgentMarkdownBlock.paragraph("See [docs](https://docs.example.com).")
        let definition = "[docs]: https://docs.example.com\n\nSee [docs]."

        // Each case ends the list, so the 4-space ``` line after it is a paragraph, not a fence
        // that would hide the link definition below it.
        let endings: [(name: String, between: String, blocks: [AgentMarkdownBlock])] = [
            ("two blank lines", "\n", []),
            ("unindented paragraph", "After the list.", []),
            ("2-space heading", "  ## Heading", [.heading(level: 2, text: "Heading")]),
            ("2-space blockquote", "  > Quote", [.blockquote([.paragraph("Quote")])]),
            ("thematic break", "- - -", [.thematicBreak]),
            (
                "2-space table",
                "  a | b\n  --|--",
                [.table(headers: ["a", "b"], alignments: [.leading, .leading], rows: [])]
            ),
        ]
        for ending in endings {
            let markdown = "- item\n\(ending.between)\n    ```\n\(definition)"
            let tail: [AgentMarkdownBlock]
            if ending.name == "unindented paragraph" {
                tail = [.paragraph("After the list.\n```"), resolved]
            } else {
                tail = ending.blocks + [.paragraph("```"), resolved]
            }
            XCTAssertEqual(
                AgentMarkdownParser.parse(markdown),
                [AgentMarkdownBlock.list([item])] + tail,
                ending.name
            )
        }

        // An indented fence inside the list closes its item; a plain indented line after it
        // then ends the list, as in `parseList`.
        XCTAssertEqual(
            AgentMarkdownParser.parse("- a\n    ```\nx\n    ```\n  continued\n    ```\n\(definition)"),
            [
                .list([AgentMarkdownListItem(orderedNumber: nil, taskChecked: nil, indent: 0, text: "a")]),
                .codeBlock(language: nil, code: "x"),
                .paragraph("continued\n```"),
                resolved,
            ]
        )

        // `parse()` reads a list-item line over a delimiter row as a table, not a list.
        XCTAssertEqual(
            AgentMarkdownParser.parse("- a | b\n  --|--\n    ```\n\(definition)"),
            [
                .table(headers: ["- a", "b"], alignments: [.leading, .leading], rows: []),
                .paragraph("```"),
                resolved,
            ]
        )
    }

    func testKeepsDefinitionShapedLinesInsideAListsIndentedFence() {
        let a = AgentMarkdownListItem(orderedNumber: nil, taskChecked: nil, indent: 0, text: "a")

        // One blank line before an indented fence keeps the list open.
        XCTAssertEqual(
            AgentMarkdownParser.parse("- a\n\n    ```\n[x]: https://x.example.com\n    ```"),
            [.list([a]), .codeBlock(language: nil, code: "[x]: https://x.example.com")]
        )

        // A definition line is removed before `parse()` runs, so it doesn't end the list either:
        // the fence after it is still the list's, and its contents stay code.
        XCTAssertEqual(
            AgentMarkdownParser.parse(
                "- a\n\n[x]: https://x.example.com\n    ```\n[y]: https://y.example.com\n    ```\n\nSee [x]."
            ),
            [
                .list([a]),
                .codeBlock(language: nil, code: "[y]: https://y.example.com"),
                .paragraph("See [x](https://x.example.com)."),
            ]
        )

        // One blank line before another item keeps the list open too.
        let stillOpen = "- a\n\n- b\n    ```\n[hidden]: https://hidden.example.com\n    ```"
        XCTAssertEqual(
            AgentMarkdownParser.parse(stillOpen),
            [
                .list([a, AgentMarkdownListItem(orderedNumber: nil, taskChecked: nil, indent: 0, text: "b")]),
                .codeBlock(language: nil, code: "[hidden]: https://hidden.example.com"),
            ]
        )
    }

    func testDelimiterRowAfterATableOrHeadingStartsAList() {
        let item = AgentMarkdownListItem(orderedNumber: nil, taskChecked: nil, indent: 0, text: "| -")
        let tail = "- | -\n    ```\n[x]: https://x.example.com\n    ```"
        let listAndCode: [AgentMarkdownBlock] = [
            .list([item]),
            .codeBlock(language: nil, code: "[x]: https://x.example.com"),
        ]

        // `parse()` reads `- | -` as a list item after a table's last row, a heading or a
        // blockquote line, so its in-list fence stays code and the definition-shaped line in it
        // is not a definition.
        XCTAssertEqual(
            AgentMarkdownParser.parse("| h | i |\n|---|---|\n| r | s |\n\(tail)"),
            [.table(headers: ["h", "i"], alignments: [.leading, .leading], rows: [["r", "s"]])]
                + listAndCode
        )
        XCTAssertEqual(
            AgentMarkdownParser.parse("# H | x\n\(tail)"),
            [.heading(level: 1, text: "H | x")] + listAndCode
        )
        XCTAssertEqual(
            AgentMarkdownParser.parse("> a | b\n\(tail)"),
            [.blockquote([.paragraph("a | b")])] + listAndCode
        )
    }

    func testTableRowsAndHeadersFollowParseTheWayParseTableDoes() {
        let def = "[x]: https://x.example.com"
        let table = AgentMarkdownBlock.table(
            headers: ["h", "i"], alignments: [.leading, .leading], rows: [["r", "s"]]
        )
        let tableXY = AgentMarkdownBlock.table(
            headers: ["x", "y"], alignments: [.leading, .leading], rows: []
        )
        // The `x | y` table's delimiter row is `- | -`, so `parse()` sees no list. The 4-space
        // fence lines are paragraph lines, and the definition line is removed.
        let fencePara = AgentMarkdownBlock.paragraph("```\n```")
        let head = "| h | i |\n|---|---|\n| r | s |"

        // A fence open is no table header, though `- | -` would be its delimiter row.
        XCTAssertEqual(
            AgentMarkdownParser.parse("```a | b\n- | -\n\(def)\n```\n\nSee [x]."),
            [.codeBlock(language: "a", code: "- | -\n\(def)"), .paragraph("See [x].")]
        )

        // A thematic break is no table header, though `- |` would be a one-column delimiter row.
        XCTAssertEqual(
            AgentMarkdownParser.parse("***\n- |\n    ```\n\(def)\n    ```"),
            [
                .thematicBreak,
                .list([AgentMarkdownListItem(orderedNumber: nil, taskChecked: nil, indent: 0, text: "|")]),
                .codeBlock(language: nil, code: def),
            ]
        )

        // A heading, a blockquote line, a line without a pipe and a fence open each end a table.
        XCTAssertEqual(
            AgentMarkdownParser.parse("\(head)\n# H | x\nx | y\n- | -\n    ```\n\(def)\n    ```"),
            [table, .heading(level: 1, text: "H | x"), tableXY, fencePara]
        )
        XCTAssertEqual(
            AgentMarkdownParser.parse("\(head)\n> q | r\nx | y\n- | -\n    ```\n\(def)\n    ```"),
            [table, .blockquote([.paragraph("q | r")]), tableXY, fencePara]
        )
        XCTAssertEqual(
            AgentMarkdownParser.parse("\(head)\ntext\nx | y\n- | -\n    ```\n\(def)\n    ```"),
            [table, .paragraph("text"), tableXY, fencePara]
        )
        XCTAssertEqual(
            AgentMarkdownParser.parse("\(head)\n```a|b\n\(def)\n```\n\nSee [x]."),
            [table, .codeBlock(language: "a|b", code: def), .paragraph("See [x].")]
        )
    }

    func testTableChecksSeeTheLinesParseSees() {
        let resolved = AgentMarkdownBlock.paragraph("See [docs](https://docs.example.com).")
        let definition = "[docs]: https://docs.example.com\n\nSee [docs]."
        let ref = "[ref]: https://r.example.com"
        let item = { (text: String) in
            AgentMarkdownListItem(orderedNumber: nil, taskChecked: nil, indent: 0, text: text)
        }

        // A definition line between a header and its delimiter row is removed before `parse()`
        // runs, so the two still make a table: inside a list it ends the list, and at the top a
        // list-item header doesn't start one.
        XCTAssertEqual(
            AgentMarkdownParser.parse("- item\n  a | b\n\(ref)\n  --|--\n    ```\n\(definition)"),
            [
                .list([item("item")]),
                .table(headers: ["a", "b"], alignments: [.leading, .leading], rows: []),
                .paragraph("```"),
                resolved,
            ]
        )
        XCTAssertEqual(
            AgentMarkdownParser.parse("- h | i\n\(ref)\n  --|--\n    ```\n\(definition)"),
            [
                .table(headers: ["- h", "i"], alignments: [.leading, .leading], rows: []),
                .paragraph("```"),
                resolved,
            ]
        )

        // Inside a list, `parseList` takes an item line before any table check, so a new item
        // over a delimiter row reopens the list and its indented fence stays code.
        XCTAssertEqual(
            AgentMarkdownParser.parse(
                "- a\n    ```\nx\n    ```\n- c | d\n  --|--\n    ```\n[y]: https://y.example.com\n    ```"
            ),
            [
                .list([item("a")]),
                .codeBlock(language: nil, code: "x"),
                .list([item("c | d\n--|--")]),
                .codeBlock(language: nil, code: "[y]: https://y.example.com"),
            ]
        )

        // A `- | -` delimiter row under a header line is a table row, not a list item.
        XCTAssertEqual(
            AgentMarkdownParser.parse("a | b\n- | -\n    ```\n[x]: https://x.example.com\n\nSee [x]."),
            [
                .table(headers: ["a", "b"], alignments: [.leading, .leading], rows: []),
                .paragraph("```"),
                .paragraph("See [x](https://x.example.com)."),
            ]
        )
    }

    func testInlineMarkdownFormatsRunsNormalizesLineBreaksAndSanitizesLinks() {
        XCTAssertTrue(AgentMarkdownInline.isSafeLinkURL(URL(string: "https://ganymede-server.com")!))
        XCTAssertTrue(AgentMarkdownInline.isSafeLinkURL(URL(string: "http://localhost:8888")!))
        XCTAssertTrue(AgentMarkdownInline.isSafeLinkURL(URL(string: "mailto:hi@example.com")!))

        XCTAssertFalse(AgentMarkdownInline.isSafeLinkURL(URL(string: "javascript:alert(1)")!))
        XCTAssertFalse(AgentMarkdownInline.isSafeLinkURL(URL(string: "file:///etc/passwd")!))
        XCTAssertFalse(AgentMarkdownInline.isSafeLinkURL(URL(string: "ganymede://run?path=x.ipynb")!))
        XCTAssertFalse(AgentMarkdownInline.isSafeLinkURL(URL(string: "data:text/html,hi")!))
        XCTAssertFalse(AgentMarkdownInline.isSafeLinkURL(URL(string: "http:/api/contents")!))
        XCTAssertFalse(AgentMarkdownInline.isSafeLinkURL(URL(string: "http:secret.ipynb")!))
        XCTAssertFalse(AgentMarkdownInline.isSafeLinkURL(URL(string: "https:///api/contents")!))
        XCTAssertFalse(AgentMarkdownInline.isSafeLinkURL(URL(string: "mailto:")!))
        XCTAssertFalse(AgentMarkdownInline.isSafeLinkURL(URL(string: "mailto:?subject=hi")!))

        XCTAssertEqual(
            AgentMarkdownInline.normalizeLineBreaks("a<br>b<BR/>c<br />d and `<br>`"),
            "a\nb\nc\nd and `<br>`"
        )

        let input = "**TypeScript**, *italic*, ~~old~~ on `cdp-kernel` — [Docs](https://ganymede-server.com), [BadApp](ganymede://run?path=evil.ipynb), [BadPath](http:/api/contents), and [EmptyMail](mailto:)"
        let attributed = AgentMarkdownInline.attributedString(from: input)

        XCTAssertEqual(
            String(attributed.characters),
            "TypeScript, italic, old on cdp-kernel — Docs, BadApp, BadPath, and EmptyMail"
        )

        let hasBold = attributed.runs.contains { run in
            String(attributed[run.range].characters) == "TypeScript"
                && run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
        }
        XCTAssertTrue(hasBold)

        let hasItalic = attributed.runs.contains { run in
            String(attributed[run.range].characters) == "italic"
                && run.inlinePresentationIntent?.contains(.emphasized) == true
        }
        XCTAssertTrue(hasItalic)

        let hasStrike = attributed.runs.contains { run in
            String(attributed[run.range].characters) == "old"
                && run.inlinePresentationIntent?.contains(.strikethrough) == true
        }
        XCTAssertTrue(hasStrike)

        let hasCode = attributed.runs.contains { run in
            String(attributed[run.range].characters) == "cdp-kernel"
                && run.inlinePresentationIntent?.contains(.code) == true
        }
        XCTAssertTrue(hasCode)

        let links = attributed.runs.compactMap { run -> (String, URL)? in
            guard let url = run.link else { return nil }
            return (String(attributed[run.range].characters), url)
        }
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links.first?.0, "Docs")
        XCTAssertEqual(links.first?.1.absoluteString, "https://ganymede-server.com")
    }
}
