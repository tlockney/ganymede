import SwiftUI
import XCTest

/// HTML, CSS and SQL inside code in the agent's replies (#1536), which the
/// web highlights the same text of (`embedded-languages.test.ts`).
final class AgentEmbeddedCodeTests: XCTestCase {
    private let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1.0 / 255, green: 2.0 / 255, blue: 3.0 / 255))

    func testTaggedTemplatesColorTheirText() {
        for code in [
            "const a = html`<p>x</p>`", "jupyter.html`<p>x</p>`", "x.y.html`<p>x</p>`",
            "html<Row>`<p>x</p>`", "html /* c */ `<p>x</p>`",
        ] {
            XCTAssertEqual(color("p", after: "`", code), palette.tag.color, code)
            // The embedded plain text has no color, not the string's.
            XCTAssertNil(color("x</", code), code)
        }
        XCTAssertEqual(color("margin", "const s = css`p { margin: 0 }`"), palette.property.color)
        XCTAssertEqual(color("select", "jupyter.sql<{ n: number }>`select 1`"), palette.keyword.color)
        XCTAssertEqual(color("p", "const e = <div>{html`<p>x</p>`}</div>", .tsx), palette.tag.color)
    }

    func testOtherTemplatesStayStrings() {
        for code in [
            "md`<p>x</p>`", "innerHtml`<p>x</p>`", "HTML`<p>x</p>`", "const s = `<p>x</p>`",
            "html(`<p>x</p>`)", "constructor`<p>x</p>`", "const b = a > `<p>html</p>`",
        ] {
            XCTAssertEqual(color("p", code), palette.string.color, code)
        }
    }

    func testHolesStayCode() {
        let code = "html`<p class=\"a ${cls}\">${await f(1)}</p>`; const z = 1;"
        XCTAssertEqual(color("await", code), palette.keyword.color)
        XCTAssertEqual(color("cls", code), palette.variable.color)
        XCTAssertEqual(color("1)", code), palette.number.color)
        XCTAssertEqual(color("class", code), palette.attribute.color)
        XCTAssertEqual(color("\"a ", code), palette.string.color)
        XCTAssertEqual(color("const", code), palette.keyword.color)
        // A hole's plain parts don't take the template's color.
        XCTAssertNil(color("(1", code))
        // Nor an SQL string's around it.
        XCTAssertNil(color("(x", "sql`select 'a ${f(x)} b' from t`"))
    }

    func testAMixinAloneOnItsLineHasNoStandIn() {
        // With a stand-in, `color` would join the hole's `x` and stop being a
        // property.
        let code = "css`\n  p {\n  ${mixin}\n  color: red }\n`"
        XCTAssertEqual(color("color", code), palette.property.color)
        XCTAssertEqual(color("red", code), palette.atom.color)
    }

    func testAMixinOnACRLFLineHasNoStandIn() {
        let code = "css`\r\n  p {\r\n  ${mixin}\r\n  color: red }\r\n`"
        XCTAssertEqual(color("color", code), palette.property.color)
        XCTAssertEqual(color("red", code), palette.atom.color)
    }

    func testAHoleAfterACommaKeepsItsStandIn() {
        // Without one the declaration goes on into `if`, which is then a name.
        let code = "html`<script>let a = 1,\n${b}\nif (a) {}</script>`"
        XCTAssertEqual(color("if", code), palette.keyword.color)
    }

    func testNestedTemplates() {
        let code = "html`<ul>${rows.map(r => html`<li>${sql`select 1`}</li>`)}</ul>`"
        XCTAssertEqual(color("ul", code), palette.tag.color)
        XCTAssertEqual(color("li", code), palette.tag.color)
        XCTAssertEqual(color("select", code), palette.keyword.color)
        XCTAssertEqual(color("map", code), palette.property.color)
    }

    func testEscapesAreReadAsTheirCharacter() {
        // `\"` is a quote to the HTML, so the attribute ends where it should.
        let code = "html`<a title=\\\"x\\\">t</a>`; const after = 1;"
        XCTAssertEqual(color("title", code), palette.attribute.color)
        XCTAssertEqual(color("x\\", code), palette.string.color)
        XCTAssertNil(color("t<", code))
        XCTAssertEqual(color("const", code), palette.keyword.color)
        let python = "HTML(\"<a b=\\\"c\\\">t</a>\")"
        XCTAssertEqual(color("b=", python, .python), palette.attribute.color)
        XCTAssertNil(color("t<", python, .python))
        // Doubled braces of an f-string are one brace to the CSS.
        let braces = "css(f\"p {{ margin: {m} }}\")"
        XCTAssertEqual(color("margin", braces, .python), palette.property.color)
    }

    func testPythonStrings() {
        for code in [
            "HTML(\"<p>x</p>\")", "html('<p>x</p>')", "display.HTML(\"<p>x</p>\", metadata=m)",
            "HTML(  # c\n    \"<p>x</p>\"\n)", "HTML(rb\"\"\"<p>x</p>\"\"\")", "HTML(f'<p>{x}</p>')",
        ] {
            XCTAssertEqual(color("p", after: "<", code, .python), palette.tag.color, code)
        }
        XCTAssertEqual(color("margin", "css(\"p { margin: 0 }\")", .python), palette.property.color)
        let adjacent = "HTML(\"<ul>\" f\"<li>{len(x)}</li>\"\n     \"</ul>\")"
        XCTAssertEqual(color("li", adjacent, .python), palette.tag.color)
        XCTAssertEqual(color("ul>\")", adjacent, .python), palette.tag.color)
        XCTAssertEqual(color("len", adjacent, .python), palette.builtin.color)
    }

    func testCapitalStringPrefixes() {
        // Of a doubled brace, the first is the host's, as in any f-string.
        XCTAssertEqual(color("{{", "HTML(F'<p>{{x}} {y}</p>')", .python), palette.string.color)
        XCTAssertEqual(color("p", after: "<", "HTML(FR\"<p>{x", .python), palette.tag.color)
    }

    func testOtherPythonStringsStayStrings() {
        for code in [
            "response.css(\"p > a\")", "display.css(\"p { a: b }\")", "HTML(data=\"<p>x</p>\")",
            "HTML(\"<p>\" + x)", "x = \"<p>html</p>\"", "to_html(\"<p>x</p>\")", "HTML(x, \"<p>x</p>\")",
            "HTML(t\"<p>{x}</p>\")",
        ] {
            XCTAssertEqual(color("p", after: "\"", code, .python), palette.string.color, code)
        }
    }

    func testCellMagics() {
        let cell = "%%html\n<div id=\"a\">HTML(\"<b>\")</div>\n<style>p { color: red }</style>\n<script>const n = 1;</script>"
        XCTAssertEqual(color("div", cell, .python), palette.tag.color)
        XCTAssertEqual(color("color", cell, .python), palette.property.color)
        XCTAssertEqual(color("const", cell, .python), palette.keyword.color)
        // No Python rule inside the body.
        XCTAssertNil(color("HTML", cell, .python))
        XCTAssertEqual(color("select", "%%sql\nselect a from t", .python), palette.keyword.color)
        XCTAssertEqual(color("const", "\n\n%%javascript\nconst a = 1;", .python), palette.keyword.color)
        XCTAssertEqual(color("margin", "%%css\np { margin: 0 }", .python), palette.property.color)
        XCTAssertNotEqual(color("select", "x = 1\n%%sql\nselect 1", .python), palette.keyword.color)
    }

    func testStylesAndScriptsInsideHTML() {
        let code = "html`<div style=\"color: red\" onclick=\"if (a) go(2)\">x</div><style>p { margin: 0 }</style><script>let y = 1</script>`"
        XCTAssertEqual(color("color", code), palette.property.color)
        XCTAssertEqual(color("if", code), palette.keyword.color)
        XCTAssertEqual(color("2", code), palette.number.color)
        XCTAssertEqual(color("margin", code), palette.property.color)
        XCTAssertEqual(color("let", code), palette.keyword.color)
        let json = "html`<script type=\"application/json\">{\"k\": true}</script>`"
        XCTAssertEqual(color("\"k\"", json), palette.string.color)
        XCTAssertEqual(color("true", json), palette.keyword.color)
        let typed = "html`<script type=\"text/plain\">let z</script>`"
        XCTAssertNil(color("let", typed))
        XCTAssertNil(color("let", "html`<style type=\"text/less\">let {}</style>`"))
        // `lang="ts"` is TypeScript, and `text/jsx` is JavaScript.
        let ts = "html`<script lang=\"ts\">interface A {}</script>`"
        XCTAssertEqual(color("interface", ts), palette.keyword.color)
        XCTAssertEqual(color("let", "html`<script type=\"text/jsx\">let x</script>`"), palette.keyword.color)
    }

    func testHTMLTokens() {
        let code = "html`<!doctype html><!-- c --><a id=b>&amp;</a>`"
        XCTAssertEqual(color("<!doctype", code), palette.meta.color)
        XCTAssertEqual(color("<!-- c -->", code), palette.comment.color)
        XCTAssertEqual(color("=", code), palette.operatorColor.color)
        XCTAssertEqual(color("&amp;", code), palette.string.color)
        XCTAssertEqual(color("<a", code), palette.bracket.color)
    }

    func testSQLQueryArgumentAndTokens() {
        let code = """
        jupyter.sql.query(`SELECT count(*) AS n, "the col", $$it's$$, E'a\\'b' -- note
        /* a /* nested */ b */ FROM t WHERE x >= 1.5e3 AND y IS NOT NULL AND ${z}`);
        """
        XCTAssertEqual(color("SELECT", code), palette.keyword.color)
        XCTAssertEqual(color("\"the col\"", code), palette.string2.color)
        XCTAssertEqual(color("$$it's$$", code), palette.string.color)
        XCTAssertEqual(color("-- note", code), palette.comment.color)
        XCTAssertEqual(color("b */", code), palette.comment.color)
        XCTAssertEqual(color(">=", code), palette.operatorColor.color)
        XCTAssertEqual(color("1.5e3", code), palette.number.color)
        XCTAssertEqual(color("NOT", code), palette.keyword.color)
        XCTAssertEqual(color("NULL", code), palette.keyword.color)
        XCTAssertNil(color("t WHERE", code))
        XCTAssertEqual(color("z", code), palette.variable.color)
        XCTAssertEqual(color("select", "x.sql.query?.(/* c */ `select 1`)"), palette.keyword.color)
        XCTAssertEqual(color("select", "x.db.query(`select 1 /* sql */`)"), palette.string.color)
        // Only the first argument.
        XCTAssertEqual(color("select", "x.sql.query(a, `select 1`)"), palette.string.color)
        // With type arguments, the call is on the `await`.
        for query in [
            "await jupyter.sql.query<{ n: number }>(`select 1`)", "const r = await sql.query<Row>(`select 1`);",
            "!x.sql.query<Row>(`select 1`)",
        ] {
            XCTAssertEqual(color("select", query), palette.keyword.color, query)
        }
    }

    func testADollarThatOpensNoStringHidesNothing() {
        let code = "sql`select * from t where a = $1 limit $limit`"
        XCTAssertEqual(color("1", code), palette.number.color)
        XCTAssertEqual(color("limit", code), palette.keyword.color)
        XCTAssertEqual(color("limit", after: "$", code), palette.keyword.color)
    }

    func testALongTypeArgument() {
        let fields = (0..<30).map { "column\($0): number" }.joined(separator: "; ")
        XCTAssertEqual(color("select", "sql<{ \(fields) }>`select 1`"), palette.keyword.color)
    }

    func testEmptyCSSDeclarationsDontBreakTheBlock() {
        for code in [
            "css`a {\n  ${mixin};\n  margin: 0;\n  color: red }`", "css`a { ${mixin}; margin: 0; color: red }`",
            "css`a { ;; margin: 0;; ; color: red }`", "html`<style>\n${mixin};\na { margin: 0;; color: red }\n</style>`",
            "html`<p style=\";margin: 0;; color: red\">x</p>`",
        ] {
            XCTAssertEqual(color("margin", code), palette.property.color, code)
            XCTAssertEqual(color("color", code), palette.property.color, code)
            XCTAssertEqual(color("red", code), palette.atom.color, code)
        }
    }

    func testCSSCommentsAndStringsStillBeingWritten() {
        for start in ["css`", "html`<style>"] {
            let comment = start + "a { color: red } /* space for the"
            XCTAssertEqual(color("color", comment), palette.property.color, comment)
            XCTAssertEqual(color("space for the", comment), palette.comment.color, comment)
            let string = start + "a { margin: 0; content: \"ab"
            XCTAssertEqual(color("margin", string), palette.property.color, string)
            XCTAssertEqual(color("ab", string), palette.string.color, string)
        }
    }

    func testAHoleStillBeingWrittenIsCode() {
        // The template has no closing quote yet: its hole isn't string-colored.
        XCTAssertEqual(color("name", after: "x.", "html`<p>${x.name"), palette.property.color)
        XCTAssertEqual(color("total", "HTML(f\"<p>{total", .python), palette.variable.color)
        // Nor is what has no color of its own.
        XCTAssertNil(color("(y", "html`<p>${f(y"))
        XCTAssertNil(color("(y", "HTML(f\"<p>{f(y", .python))
    }

    func testJSXBeforeAnOpenTemplate() {
        for code in ["const e = <b>x</b>; const p = html`<div>a", "const e = <a b={c}/>; const p = html`<div>a"] {
            XCTAssertEqual(color("div", code, .tsx), palette.tag.color, code)
        }
    }

    func testARegexAfterAKeywordOpensNothing() {
        for code in [
            "return /`/.test(y);", "if (x) return /`/.test(y);", "t = typeof /`/;",
            "switch (s) { case /`/.source: }", "t = s in /`/;", "for (c of /`/.source) ;",
            "t = s instanceof /`/;", "delete /`/.x;", "void /`/;", "new /`/.constructor();",
            "do /`/.test(s); while (x);", "if (x) y(); else /`/.test(s);", "throw /`/;",
            "await /`/;", "function* f() { yield /`/; }", "return /* c */ /`/;", "return // c\n/`/;",
            "return\u{A0}/`/;", "x.y\nreturn /`/;", "export default /`/;", "class A extends /`/.x {};",
        ] {
            XCTAssertEqual(color("p", after: "<", code + " const a = html`<p>x"), palette.tag.color, code)
        }
    }

    func testASlashAfterAnotherWordDivides() {
        // Read as a regex, which the last `/` would close, the first would
        // take the template's opening quote.
        for code in [
            "q = a.in / 2;", "q = a?.of / 2;", "q = a.\n  in / 2;", "q = this.#new / 2;", "q = $return / 2;",
            "q = returned / 2;", "q = myCase / 2;", "q = éin / 2;", "q = re turn / 2;", "q = i/**/n / 2;",
            "q = typeof \"a\" / 2;",
        ] {
            XCTAssertEqual(color("p", after: "<", code + " const r = html`<p>x / y"), palette.tag.color, code)
        }
        // A name that is also a keyword, with no `/` that could close a regex.
        for code in [
            "q = of / 2; const r = html`<p>x", "q = of / 2; const r = html`<b>x</b> <p>y",
            "q = of / 2; const r = html`<p>x\\/y", "q = of / 2; const r = html`<p>x<br/>y",
        ] {
            XCTAssertEqual(color("p", after: "<", code), palette.tag.color, code)
        }
    }

    func testASlashAfterAWordInJSXTextOpensNoRegex() {
        for code in [
            "const a = <b>Sign in / {html`<p>x", "const a = <b>Sign in / {html`<p>x\n// a/b",
            "const a = <b>Sign in / {html`<i>x</i>`} {html`<p>y",
        ] {
            XCTAssertEqual(color("p", after: "<", code, .tsx), palette.tag.color, code)
        }
    }

    func testASlashInARegexClassDoesNotEndIt() {
        XCTAssertEqual(color("p", after: "<", "const r = /[/`]/; const a = html`<p>x"), palette.tag.color)
    }

    func testOpenCSSBlocksAreClosedUpToTheLimit() {
        let open = String(repeating: "a{", count: AgentEmbeddedCode.maxClosers + 10)
        XCTAssertEqual(
            AgentEmbeddedCode.cssSource(open).utf16.count, open.utf16.count + AgentEmbeddedCode.maxClosers)
    }

    func testTextOpenManyLevelsDeepIsLeftToTheHost() {
        let deep = String(repeating: "html`<p>${", count: AgentEmbeddedCode.maxClosers / 3 + 1)
        XCTAssertNotEqual(color("p", after: "<", deep), palette.tag.color)
        XCTAssertEqual(color("p", after: "<", String(repeating: "html`<p>${", count: 3)), palette.tag.color)
    }

    func testTextStillBeingWrittenIsHighlightedToTheEnd() {
        XCTAssertEqual(color("div", "html`<div>a"), palette.tag.color)
        XCTAssertEqual(color("div", "const x = 1\nconst page = html`<ul>${rows}<div class=\""), palette.tag.color)
        XCTAssertEqual(color("margin", "html`<style>p { margin: 0"), palette.property.color)
        XCTAssertEqual(color("let", "html`<script>let x"), palette.keyword.color)
        XCTAssertEqual(color("abc", "html`<!-- abc"), palette.comment.color)
        XCTAssertEqual(color("select", "sql`select a from"), palette.keyword.color)
        XCTAssertEqual(color("div", "HTML(\"<div>a", .python), palette.tag.color)
        XCTAssertEqual(color("div", "HTML(\"\"\"\n<div>\na", .python), palette.tag.color)
        XCTAssertEqual(color("div", "HTML(f\"<div>{x", .python), palette.tag.color)
        XCTAssertEqual(color("div", "x = 1\ndisplay(HTML(\"\"\"<div>", .python), palette.tag.color)
        for (code, language) in [
            ("html`", TextLanguage.typescript), ("html`${", .typescript), ("HTML(\"a\\", .python), ("%%html", .python),
        ] {
            _ = AgentCodeHighlighter.spans(code, language: language)
        }
    }

    func testEmojiKeepTheOffsets() {
        let code = "// 🌙\nhtml`🌙 <b>héllo 🌙</b>${x}<i>y</i>`"
        XCTAssertEqual(color("b", code), palette.tag.color)
        XCTAssertNil(color("héllo", code))
        XCTAssertEqual(color("i", after: "}<", code), palette.tag.color)
    }

    func testAStringWithTooManyHolesStaysAString() {
        // `n - 1` holes make `n` ranges.
        // A piece for each hole and one for the text after the last.
        let under = "html`<p>" + String(repeating: "a${x}", count: AgentEmbeddedCode.maxRanges - 1) + "z`"
        XCTAssertEqual(color("p", after: "<", under), palette.tag.color)
        let over = "html`<p>" + String(repeating: "a${x}", count: AgentEmbeddedCode.maxRanges) + "z`"
        XCTAssertLessThanOrEqual(over.utf16.count, AgentCodeHighlighter.maxLength)
        XCTAssertEqual(color("p", after: "<", over), palette.string.color)
    }

    func testUsingInEmbeddedTextIsNotADeclaration() {
        let code = "const a = html`<p>\nusing x = 1\n</p>`"
        XCTAssertNil(color("using", code))
    }

    func testNamesReadInAScriptHaveNoColor() {
        XCTAssertNil(color("f(", "html`<script>f(a)</script>`"))
        XCTAssertNil(color("a)", "html`<script>f(a)</script>`"))
    }

    /// The colored runs of whole samples, as the web paints them
    /// (`highlightCodeRuns`, whose output these were taken from), but where
    /// a comment says the apps differ. A template is the string color here,
    /// where the web's is the second one, as the host's code already was.
    func testColoredRunsMatchTheWeb() {
        for (language, code, expected) in Self.samples {
            XCTAssertEqual(runs(code, language), expected, code)
        }
    }

    private static let samples: [(TextLanguage, String, [String])] = [
            // A JavaScript fence.
            // Unlike the web: a hole's first character keeps the host's color.
            (.javascript, "const t = html`<p>${a}</p>`",
             ["keyword+b const", "def t", "operator+b =", "string `", "bracket <", "tag p", "bracket >${",
              "bracket }</", "tag p", "bracket >", "string `"]),
            // A method other than `query`.
            (.typescript, "x.sql.run(`select 1`)",
             ["property sql", "property run", "string `select 1`"]),
            // `query` on something else.
            (.typescript, "x.db.query(`select 1 /* sql */`)",
             ["property db", "property query", "string `select 1 /* sql */`"]),
            // A private `#sql`.
            // Unlike the web: host code is colored as it was before this change.
            (.typescript, "class A { f() { return this.#sql`select 1` } }",
             ["keyword+b class", "def A", "bracket {", "property f", "bracket {", "keyword+b return",
              "variable-2 this", "string `select 1`", "bracket }", "bracket }"]),
            // `=>` inside a type argument.
            // Unlike the web: host code is colored as it was before this change.
            (.typescript, "sql<() => void>`select 1`",
             ["bracket <", "property =>", "keyword+b void", "bracket >", "string `", "keyword+b select", "number 1",
              "string `"]),
            // `=>` before a template.
            (.typescript, "const f = (sql) => `select 1`",
             ["keyword+b const", "def f", "operator+b =", "def sql", "property =>", "string `select 1`"]),
            // A stand-in keeps the next attribute.
            // Unlike the web: a hole's first character keeps the host's color.
            (.typescript, "html`<a href=${u} class=\"b\">x</a>`",
             ["string `", "bracket <", "tag a", "attribute href", "operator+b =", "bracket ${", "bracket }",
              "attribute class", "operator+b =", "string \"b\"", "bracket >", "bracket </", "tag a", "bracket >",
              "string `"]),
            // SQL has no stand-ins.
            (.typescript, "sql`select a${x}b`",
             ["string `", "keyword+b select", "bracket ${", "bracket }", "string `"]),
            // A joined stand-in.
            // Unlike the web: a hole's first character keeps the host's color.
            (.typescript, "css`p { width: ${w}px }`",
             ["string `", "tag p", "bracket {", "property width:", "bracket ${", "bracket }", "atom px", "bracket }",
              "string `"]),
            // A mixin before `;`.
            // Unlike the web: the web's parser loses its place at this `;`.
            (.typescript, "css`a {\n  ${mixin};\n  color: red }`",
             ["string `", "tag a", "bracket {", "bracket ${", "bracket }", "property color:", "atom red",
              "bracket }", "string `"]),
            // A value on a line of its own.
            // Unlike the web: a hole's first character keeps the host's color.
            (.typescript, "css`a { color:\n  ${c}\n  ; margin: 0 }`",
             ["string `", "tag a", "bracket {", "property color:", "bracket ${", "bracket }", "property margin:",
              "number 0", "bracket }", "string `"]),
            // A selector on a line of its own.
            // Unlike the web: a hole's first character keeps the host's color.
            (.typescript, "css`\n${s}\n{ color: red }`",
             ["string `", "bracket ${", "bracket }", "bracket {", "property color:", "atom red", "bracket }",
              "string `"]),
            // Raw strings keep their backslashes.
            // Unlike the web: the two HTML parsers recover differently.
            (.python, "HTML(r\"<a b=\\\"c\\\">\")",
             ["string r\"", "bracket <", "tag a", "attribute b", "operator+b =", "string \\\"", "string \"",
              "bracket >", "string \""]),
            // Doubled braces after a backslash.
            // Unlike the web: host code is colored as it was before this change.
            (.python, "HTML(f\"<p>\\\\{{x}}</p>\")",
             ["string f\"", "bracket <", "tag p", "bracket >", "string-2 \\", "string {", "string }", "bracket </",
              "tag p", "bracket >", "string \""]),
            // A comment before a template.
            (.typescript, "// it's `\nconst a = html`<p>x",
             ["comment+i // it's `", "keyword+b const", "def a", "operator+b =", "string `", "bracket <", "tag p",
              "bracket >"]),
            // A block comment.
            (.typescript, "/* it's ` */ const a = html`<p>x",
             ["comment+i /* it's ` */", "keyword+b const", "def a", "operator+b =", "string `", "bracket <", "tag p",
              "bracket >"]),
            // A Python comment.
            (.python, "# it's\nHTML(\"\"\"<p>x",
             ["comment+i # it's", "string \"\"\"", "bracket <", "tag p", "bracket >"]),
            // A regex literal.
            // Unlike the web: host code is colored as it was before this change.
            (.typescript, "const r = /`/; const a = html`<p>x",
             ["keyword+b const", "def r", "operator+b =", "string-2 /`", "operator+b /", "keyword+b const", "def a",
              "operator+b =", "string `", "bracket <", "tag p", "bracket >"]),
            // A newline ends a string.
            // Unlike the web: host code is colored as it was before this change.
            (.typescript, "const s = 'it\nconst a = html`<p>x",
             ["keyword+b const", "def s", "operator+b =", "operator+b =", "string `", "bracket <", "tag p",
              "bracket >"]),
            // A last lone backslash.
            (.typescript, "html`<p>a\\",
             ["string `", "bracket <", "tag p", "bracket >"]),
            // A hole just opened.
            // Unlike the web: a hole's first character keeps the host's color.
            (.typescript, "html`<p>${",
             ["string `", "bracket <", "tag p", "bracket >${"]),
            // `{{` is not a hole.
            (.python, "HTML(f\"<p>{{ <b>",
             ["string f\"", "bracket <", "tag p", "bracket >", "string {", "bracket <", "tag b", "bracket >"]),
            // CSS in HTML.
            (.typescript, "css`a { background: url(a.png); width: calc(1px + 2px); font: 12px/1.5 x }`",
             ["string `", "tag a", "bracket {", "property background:", "atom url", "string a.png",
              "property width:", "keyword+b calc", "number 1", "keyword+b px", "operator+b +", "number 2",
              "keyword+b px", "property font:", "number 12", "keyword+b px", "operator+b /", "number 1.5", "atom x",
              "bracket }", "string `"]),
            // Pseudo-elements and custom properties.
            (.typescript, "css`a::before { --gap: 4px; margin: var(--gap) }`",
             ["string `", "tag a", "bracket {", "property :", "number 4", "keyword+b px", "property margin:",
              "keyword+b var", "bracket }", "string `"]),
            // A doctype.
            (.typescript, "html`<!doctype html><p>`",
             ["string `", "meta <!doctype html>", "bracket <", "tag p", "bracket >", "string `"]),
            // A comment still open.
            (.typescript, "html`<!-- <style>a { b: c }</style>",
             ["string `", "comment+i <!-- <style>a { b: c }</style>"]),
            // A stylesheet of another language.
            (.typescript, "html`<style lang=\"scss\">a { b: c }</style>`",
             ["string `", "bracket <", "tag style", "attribute lang", "operator+b =", "string \"scss\"", "bracket >",
              "bracket </", "tag style", "bracket >", "string `"]),
            // TypeScript.
            (.typescript, "html`<script type=\"text/typescript\">let x = 1</script>`",
             ["string `", "bracket <", "tag script", "attribute type", "operator+b =", "string \"text/typescript\"",
              "bracket >", "keyword+b let", "def x", "operator+b =", "number 1", "bracket </", "tag script",
              "bracket >", "string `"]),
            // Babel.
            (.typescript, "html`<script type=\"text/babel\">let x = 1</script>`",
             ["string `", "bracket <", "tag script", "attribute type", "operator+b =", "string \"text/babel\"",
              "bracket >", "keyword+b let", "def x", "operator+b =", "number 1", "bracket </", "tag script",
              "bracket >", "string `"]),
            // TSX.
            (.typescript, "html`<script type=\"text/typescript-jsx\">let x = 1</script>`",
             ["string `", "bracket <", "tag script", "attribute type", "operator+b =",
              "string \"text/typescript-jsx\"", "bracket >", "keyword+b let", "def x", "operator+b =", "number 1",
              "bracket </", "tag script", "bracket >", "string `"]),
            // A module.
            (.typescript, "html`<script type=\"module\">let x = y</script>`",
             ["string `", "bracket <", "tag script", "attribute type", "operator+b =", "string \"module\"",
              "bracket >", "keyword+b let", "def x", "operator+b =", "bracket </", "tag script", "bracket >",
              "string `"]),
            // Names read in a script.
            (.typescript, "html`<script>f(a, b.c)</script>`",
             ["string `", "bracket <", "tag script", "bracket >", "property c", "bracket </", "tag script",
              "bracket >", "string `"]),
            // SQL words beside `.`.
            (.typescript, "sql`select a.select, from.b from t`",
             ["string `", "keyword+b select", "property ,", "keyword+b from", "string `"]),
            // SQL literals.
            // Unlike the web: host code is colored as it was before this change.
            (.typescript, "sql`select true, false, 0x1F, x'1F', .5, int, E'a\\\\'b' from t`",
             ["string `", "keyword+b select", "keyword+b true", "property ,", "keyword+b false", "property ,",
              "number 0x1F", "property ,", "number x'1F'", "property ,", "number .5", "property ,", "property ,",
              "string E'a\\\\'b'", "keyword+b from", "string `"]),
            // Open CSS comment.
            (.typescript, "css`a { color: red } /* space for the",
             ["string `", "tag a", "bracket {", "property color:", "atom red", "bracket }",
              "comment+i /* space for the"]),
            // Open CSS string.
            // Unlike the web: the web doesn't read an open CSS string as one.
            (.typescript, "css`a { content: \"ab",
             ["string `", "tag a", "bracket {", "property content:", "string \"ab"]),
            // Braces in a CSS string.
            (.typescript, "css`a { content: \"{\"; color: red }`",
             ["string `", "tag a", "bracket {", "property content:", "string \"{\"", "property color:", "atom red",
              "bracket }", "string `"]),
            // Empty declarations.
            (.typescript, "css`a { ; color: red;; margin: 0 }`",
             ["string `", "tag a", "bracket {", "property color:", "atom red", "property margin:", "number 0",
              "bracket }", "string `"]),
            // JSX before a template.
            // Unlike the web: host code is colored as it was before this change.
            (.tsx, "const e = <b>x</b>; const p = html`<p>a",
             ["keyword+b const", "def e", "operator+b =", "bracket <", "bracket >", "bracket </", "bracket >",
              "keyword+b const", "def p", "operator+b =", "string `", "bracket <", "tag p", "bracket >"]),
            // Self-closing JSX before a template.
            // Unlike the web: host code is colored as it was before this change.
            (.tsx, "const e = <a b={c}/>; const p = html`<p>a",
             ["keyword+b const", "def e", "operator+b =", "bracket <", "property b", "operator+b =", "bracket {",
              "bracket }/>", "keyword+b const", "def p", "operator+b =", "string `", "bracket <", "tag p",
              "bracket >"]),
            // Host code with an error and nothing open in embedded text.
            // Unlike the web: host code is colored as it was before this change.
            (.typescript, "html`<p>`; const s = 'ab",
             ["string `", "bracket <", "tag p", "bracket >", "string `", "keyword+b const", "operator+b ="]),
            // A hole inside an SQL word.
            (.typescript, "sql`sel${x}ect 1`",
             ["string `", "keyword+b sel", "bracket ${", "bracket }", "keyword+b ect", "number 1", "string `"]),
            // A value after `=` on the next line.
            // Unlike the web: a hole's first character keeps the host's color.
            (.typescript, "html`<a href=\n${u}\nclass=\"b\">x</a>`",
             ["string `", "bracket <", "tag a", "attribute href", "operator+b =", "bracket ${", "bracket }",
              "attribute class", "operator+b =", "string \"b\"", "bracket >", "bracket </", "tag a", "bracket >",
              "string `"]),
            // A value after `:` on the next line.
            // Unlike the web: a hole's first character keeps the host's color.
            (.typescript, "css`a { margin:\n${c}\nauto }`",
             ["string `", "tag a", "bracket {", "property margin:", "bracket ${", "bracket }", "atom auto",
              "bracket }", "string `"]),
            // A value after `,` on the next line.
            // Unlike the web: a hole's first character keeps the host's color.
            (.typescript, "css`a { font-family: x,\n${f}\n; margin: 0 }`",
             ["string `", "tag a", "bracket {", "property font-family:", "atom x", "bracket ${", "bracket }",
              "property margin:", "number 0", "bracket }", "string `"]),
            // A mixin before `;` at the top.
            // Unlike the web: the web's parser loses its place at this `;`.
            (.typescript, "css`\n${mixin};\na { color: red }`",
             ["string `", "bracket ${", "bracket }", "tag a", "bracket {", "property color:", "atom red",
              "bracket }", "string `"]),
            // A selector list on the next line.
            // Unlike the web: a hole's first character keeps the host's color.
            (.typescript, "css`@media print {\n${s}\n, p }`",
             ["string `", "keyword+b @media", "keyword+b print", "bracket {", "bracket ${", "bracket }", "tag p",
              "bracket }", "string `"]),
            // A selector before its block.
            // Unlike the web: a hole's first character keeps the host's color.
            (.typescript, "css`@media print {\n${s}\n{ margin: 0 }\n}`",
             ["string `", "keyword+b @media", "keyword+b print", "bracket {", "bracket ${", "bracket }", "bracket {",
              "property margin:", "number 0", "bracket }", "bracket }", "string `"]),
            // A backtick in a comment.
            (.typescript, "// a lone `\nconst a = html`<p>x",
             ["comment+i // a lone `", "keyword+b const", "def a", "operator+b =", "string `", "bracket <", "tag p",
              "bracket >"]),
            // A backtick in a block comment.
            (.typescript, "const n = 1 /* ` */\nconst a = html`<p>x",
             ["keyword+b const", "def n", "operator+b =", "number 1", "comment+i /* ` */", "keyword+b const",
              "def a", "operator+b =", "string `", "bracket <", "tag p", "bracket >"]),
            // Quotes in a Python comment.
            (.python, "# a \"\"\" quote\nHTML(\"\"\"<p>x",
             ["comment+i # a \"\"\" quote", "string \"\"\"", "bracket <", "tag p", "bracket >"]),
            // A regex literal before open CSS.
            // Unlike the web: host code is colored as it was before this change.
            (.typescript, "const r = /[`]/; const a = html`<style>p { margin: 0",
             ["keyword+b const", "def r", "operator+b =", "string-2 /[`]", "operator+b /", "keyword+b const",
              "def a", "operator+b =", "string `", "bracket <", "tag style", "bracket >", "tag p", "bracket {",
              "property margin:", "number 0"]),
            // A newline ends a CSS string.
            (.typescript, "css`a { content: \"x\n}\np { margin: 0 }`",
             ["string `", "tag a", "bracket {", "property content:", "atom x", "bracket }", "tag p", "bracket {",
              "property margin:", "number 0", "bracket }", "string `"]),
            // A CSS function still open.
            (.typescript, "css`a { color: red; width: calc(1px + 2px",
             ["string `", "tag a", "bracket {", "property color:", "atom red", "property width:", "keyword+b calc",
              "number 1", "keyword+b px", "operator+b +", "number 2", "keyword+b px"]),
            // A word that is a keyword and a type.
            (.typescript, "sql`select 1 union select 2`",
             ["string `", "keyword+b select", "number 1", "keyword+b select", "number 2", "string `"]),
            // A space before a type argument.
            // Unlike the web: host code is colored as it was before this change.
            (.typescript, "sql <Row>`select 1`",
             ["operator+b <", "operator+b >", "string `", "keyword+b select", "number 1", "string `"]),
            // A `;` after a hole in a tag.
            (.typescript, "html`<p\n${a};\nid=1>`",
             ["string `", "bracket <", "tag p", "bracket ${", "bracket }", "attribute ;", "attribute id",
              "operator+b =", "string 1", "bracket >", "string `"]),
            // A name before its block.
            // Unlike the web: a hole's first character keeps the host's color.
            (.typescript, "css`@keyframes\n${name}\n{ from { opacity: 0 } }`",
             ["string `", "keyword+b @keyframes", "bracket ${", "bracket }", "bracket {", "keyword+b from",
              "bracket {", "property opacity:", "number 0", "bracket }", "bracket }", "string `"]),
            // Parentheses still open.
            (.typescript, "css`a { color: red }\n@media (max-width: 6",
             ["string `", "tag a", "bracket {", "property color:", "atom red", "bracket }", "keyword+b @media",
              "property max-width:", "number 6"]),
            // A mixin at the template's start.
            // Unlike the web: the web reads the declaration after the mixin as a selector.
            (.typescript, "css`${s}\n  color: red;`",
             ["string `", "bracket ${", "bracket }", "property color:", "atom red", "string `"]),
            // `!important`.
            (.typescript, "css`a { color: red !important }`",
             ["string `", "tag a", "bracket {", "property color:", "atom red", "keyword+b !important", "bracket }",
              "string `"]),
            // An attribute selector.
            (.typescript, "css`a[href=x] { margin: 0 }`",
             ["string `", "tag a", "bracket [", "attribute href", "operator+b =", "atom x", "bracket ]", "bracket {",
              "property margin:", "number 0", "bracket }", "string `"]),
            // A nesting selector.
            (.typescript, "css`a { &:hover { color: red } }`",
             ["string `", "tag a", "bracket {", "operator+b &", "property :", "bracket {", "property color:",
              "atom red", "bracket }", "bracket }", "string `"]),
            // SQL strings with a prefix, and a negative exponent.
            (.typescript, "sql`select N'a', _latin1'b', 1e-3`",
             ["string `", "keyword+b select", "string N'a'", "property ,", "string _latin1'b'", "property ,",
              "number 1e-3", "string `"]),
    ]

    // MARK: - Helpers

    /// Each colored run of `code` as "name text", by the web's color names.
    /// A `variable` has the text's own color, so it counts as uncolored.
    private func runs(_ code: String, _ language: TextLanguage) -> [String] {
        let names: [(SidebarRGB, String)] = [
            (palette.keyword, "keyword"), (palette.atom, "atom"), (palette.number, "number"),
            (palette.definition, "def"), (palette.variable, "variable"), (palette.variable2, "variable-2"),
            (palette.variable3, "variable-3"), (palette.property, "property"), (palette.punctuation, "property"),
            (palette.bracket, "bracket"), (palette.operatorColor, "operator"), (palette.comment, "comment"),
            (palette.string, "string"), (palette.string2, "string-2"), (palette.tag, "tag"),
            (palette.attribute, "attribute"), (palette.meta, "meta"),
        ]
        let units = Array(code.utf16)
        var painted = [String](repeating: "", count: units.count)
        for span in NotebookSyntaxPalette.sorted(AgentCodeHighlighter.spans(code, language: language) ?? []) {
            guard let color = palette.rgb(forCapture: span.name, text: "") else { continue }
            var name = names.first { $0.0 == color }?.1 ?? span.name
            if NotebookSyntaxPalette.isBold(capture: span.name) { name += "+b" }
            if span.name.hasPrefix("comment") { name += "+i" }
            for unit in span.range.location..<(span.range.location + span.range.length) { painted[unit] = name }
        }
        var result: [String] = []
        var start = 0
        for unit in 0...units.count where unit == units.count || painted[unit] != painted[start] {
            let text = String(decoding: units[start..<unit], as: UTF16.self)
            if unit > start, !["", "variable"].contains(painted[start]), !text.allSatisfy(\.isWhitespace) {
                result.append("\(painted[start]) \(text)")
            }
            start = unit
        }
        return result
    }

    /// The color of the first `needle` after the first `after` in `code`.
    private func color(
        _ needle: String, after: String = "", _ code: String, _ language: TextLanguage = .typescript,
        file: StaticString = #filePath, line: UInt = #line
    ) -> Color? {
        guard let attributed = AgentCodeHighlighter.highlight(code, language: language, palette: palette) else {
            XCTFail("not highlighted: \(code)", file: file, line: line)
            return nil
        }
        let text = String(attributed.characters)
        let from = after.isEmpty ? text.startIndex : text.range(of: after)?.upperBound ?? text.endIndex
        guard let range = text.range(of: needle, range: from..<text.endIndex) else {
            XCTFail("no \(needle) in \(code)", file: file, line: line)
            return nil
        }
        let start = attributed.characters.index(
            attributed.startIndex, offsetBy: text.distance(from: text.startIndex, to: range.lowerBound))
        return attributed[start..<attributed.characters.index(after: start)].runs.first?.foregroundColor
    }
}
