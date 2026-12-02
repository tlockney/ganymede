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
