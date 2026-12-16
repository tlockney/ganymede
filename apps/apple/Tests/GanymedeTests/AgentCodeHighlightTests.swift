import SwiftUI
import XCTest

/// The agent code fence's highlighting (#1139): the language a fence names,
/// the colors its captures get, and the UTF-16 to character offsets that let
/// `AttributedString` color it.
final class AgentCodeHighlightTests: XCTestCase {
    func testFenceNamesMapToEditorLanguages() {
        // Every row of the brief's table, plus the brace and dot spellings.
        for name in ["ts", "typescript", "mts", "cts", "TS", "{.ts}", ".ts"] {
            XCTAssertEqual(TextLanguage(fenceInfo: name), .typescript, name)
        }
        XCTAssertEqual(TextLanguage(fenceInfo: "{.tsx}"), .tsx)
        for name in ["js", "javascript", "mjs", "cjs", "jsx", "node"] {
            XCTAssertEqual(TextLanguage(fenceInfo: name), .javascript, name)
        }
        for name in ["py", "python", "python3"] {
            XCTAssertEqual(TextLanguage(fenceInfo: name), .python, name)
        }
        for name in ["sh", "bash", "zsh", "shell"] {
            XCTAssertEqual(TextLanguage(fenceInfo: name), .bash, name)
        }
        XCTAssertEqual(TextLanguage(fenceInfo: "jsonc"), .json)
        XCTAssertEqual(TextLanguage(fenceInfo: "yml"), .yaml)
        XCTAssertEqual(TextLanguage(fenceInfo: "toml"), .toml)
        XCTAssertEqual(TextLanguage(fenceInfo: "md"), .markdown)
        XCTAssertEqual(TextLanguage(fenceInfo: "ts title=\"a.ts\""), .typescript)

        // Plain text, unknown names and an empty fence stay unhighlighted.
        for name in ["text", "plain", "plaintext", "console", "output", "", "nope", "pyi"] {
            XCTAssertNil(TextLanguage(fenceInfo: name), name)
        }
    }

    func testCapturesUseTheJupyterLabColors() {
        let number = SidebarRGB(red: 1, green: 2, blue: 3)
        let palette = NotebookSyntaxPalette.light(editorNumber: number)

        XCTAssertEqual(palette.rgb(forCapture: "keyword.return", text: "return"), palette.keyword)
        XCTAssertEqual(palette.rgb(forCapture: "keyword", text: "const"), palette.keyword)
        // CodeMirror tags booleans `t.bool`, which jupyterHighlightStyle colors
        // as a keyword; numbers take the theme's editor-number token.
        XCTAssertEqual(palette.rgb(forCapture: "boolean", text: "true"), palette.keyword)
        XCTAssertEqual(palette.rgb(forCapture: "atom", text: "self"), palette.atom)
        XCTAssertEqual(palette.rgb(forCapture: "number", text: "42"), number)
        XCTAssertEqual(palette.rgb(forCapture: "float", text: "1.5"), number)
        XCTAssertEqual(palette.rgb(forCapture: "variable", text: "x"), palette.variable)
        // Lezer has no tag for builtins like `console`; `this`/`self` are `t.self`.
        XCTAssertNil(palette.rgb(forCapture: "variable.builtin", text: "console"))
        XCTAssertEqual(palette.rgb(forCapture: "variable.self", text: "self"), palette.variable2)
        // Only definitions take the definition color: a plain call is
        // uncolored in a cell, a member call takes the property color.
        XCTAssertNil(palette.rgb(forCapture: "function.call", text: "solve"))
        // Python builtins are `t.standard(t.variableName)` in a cell.
        XCTAssertEqual(palette.rgb(forCapture: "function.builtin", text: "print"), palette.builtin)
        // `number` is plain in a cell; parentheses and `,` too; `[]` `{}` are brackets.
        XCTAssertNil(palette.rgb(forCapture: "type.builtin", text: "number"))
        XCTAssertNil(palette.rgb(forCapture: "punctuation.paren", text: "("))
        XCTAssertNil(palette.rgb(forCapture: "punctuation.delimiter", text: ","))
        XCTAssertEqual(palette.rgb(forCapture: "punctuation.bracket", text: "["), palette.bracket)
        XCTAssertEqual(palette.rgb(forCapture: "method.call", text: "log"), palette.property)
        XCTAssertEqual(palette.rgb(forCapture: "variable.parameter", text: "x"), palette.variable2)
        XCTAssertEqual(palette.rgb(forCapture: "property", text: "name"), palette.property)
        XCTAssertEqual(palette.rgb(forCapture: "string.special", text: "`"), palette.string2)
        XCTAssertEqual(palette.rgb(forCapture: "punctuation.special", text: "${"), palette.punctuation)
        XCTAssertEqual(palette.rgb(forCapture: "comment", text: "// hi"), palette.comment)
        XCTAssertEqual(palette.rgb(forCapture: "function", text: "solve"), palette.definition)
        // A cell has no rule for type or class names.
        XCTAssertNil(palette.rgb(forCapture: "type", text: "Point"))
        XCTAssertNil(palette.rgb(forCapture: "constructor", text: "Math"))
        XCTAssertNil(palette.rgb(forCapture: "constant", text: "MAX_SIZE"))
        XCTAssertNil(palette.rgb(forCapture: "constant.undefined", text: "undefined"))
        XCTAssertEqual(palette.rgb(forCapture: "definition", text: "total"), palette.definition)
        XCTAssertEqual(palette.rgb(forCapture: "text.title", text: "# Hi"), palette.header)
        XCTAssertEqual(palette.rgb(forCapture: "text.uri", text: "https://"), palette.link)

        // Builtin constants take the atom color; `refinedName` turns
        // booleans, `null` and `None` into keywords and `undefined` plain first.
        XCTAssertEqual(palette.rgb(forCapture: "constant.builtin", text: "false"), palette.atom)
        XCTAssertEqual(palette.rgb(forCapture: "constant.builtin", text: "undefined"), palette.atom)
        XCTAssertEqual(palette.rgb(forCapture: "constant.builtin", text: "null"), palette.atom)
        XCTAssertEqual(palette.rgb(forCapture: "constant.builtin", text: "None"), palette.atom)
        XCTAssertNil(palette.rgb(forCapture: "text", text: "plain"))
    }

    func testSpansInUTF16UnitsColorTheRightCharacters() {
        let code = "// 🌙\nconst x = 1"
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        let constRange = (code as NSString).range(of: "const")
        // The moon is one character but two UTF-16 units.
        XCTAssertEqual(constRange.location, 6)
        let spans = [
            AgentCodeHighlightSpan(range: constRange, name: "keyword"),
            // Starts on the moon's second UTF-16 unit: it must not split it.
            AgentCodeHighlightSpan(range: NSRange(location: 4, length: 1), name: "string"),
            // Past the end: ignored.
            AgentCodeHighlightSpan(range: NSRange(location: 0, length: 999), name: "comment"),
        ]
        let attributed = palette.attributedString(code, spans: spans)
        guard let attributed else { return XCTFail("no colored text") }
        XCTAssertEqual(String(attributed.characters), code)
        XCTAssertEqual(color(of: "const", in: attributed), palette.keyword.color)
        XCTAssertNil(color(of: "🌙", in: attributed))
        XCTAssertNil(color(of: " x", in: attributed))
        XCTAssertFalse(isItalic("//", in: attributed))
    }

    func testCachedResultFollowsThePalette() {
        let code = "const cached = 1"
        let light = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 0, green: 0, blue: 0))
        let dark = NotebookSyntaxPalette.dark(editorNumber: SidebarRGB(red: 0, green: 0, blue: 0))
        guard let first = AgentCodeHighlighter.highlight(code, language: .typescript, palette: light),
              let second = AgentCodeHighlighter.highlight(code, language: .typescript, palette: dark)
        else { return XCTFail(grammarFailure("TypeScript")) }
        XCTAssertEqual(color(of: "const", in: first), light.keyword.color)
        XCTAssertEqual(color(of: "const", in: second), dark.keyword.color)
    }

    func testTypeScriptColorsKeywordNumberAndComment() {
        let code = "const x = 1 // hi"
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        let attributed = AgentCodeHighlighter.highlight(code, language: .typescript, palette: palette)

        guard let attributed else {
            return XCTFail(grammarFailure("TypeScript"))
        }
        XCTAssertEqual(String(attributed.characters), code)
        XCTAssertEqual(color(of: "const", in: attributed), palette.keyword.color)
        XCTAssertEqual(color(of: "1", in: attributed), palette.number.color)
        XCTAssertEqual(color(of: "// hi", in: attributed), palette.comment.color)
        XCTAssertTrue(isItalic("// hi", in: attributed))
        XCTAssertFalse(isItalic("const", in: attributed))
    }

    func testPythonColorsDefReturnAndString() {
        let code = "def f(): return \"s\""
        let palette = NotebookSyntaxPalette.dark(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        let attributed = AgentCodeHighlighter.highlight(code, language: .python, palette: palette)

        guard let attributed else {
            return XCTFail(grammarFailure("Python"))
        }
        XCTAssertEqual(color(of: "def", in: attributed), palette.keyword.color)
        XCTAssertEqual(color(of: "return", in: attributed), palette.keyword.color)
        XCTAssertEqual(color(of: "\"s\"", in: attributed), palette.string.color)
    }

    func testCallSitesAreColoredLikeNotebookCells() {
        let code = "function solve() { return console.log(1) }\nrun()"
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        guard let attributed = AgentCodeHighlighter.highlight(code, language: .typescript, palette: palette) else {
            return XCTFail(grammarFailure("TypeScript"))
        }
        XCTAssertEqual(color(of: "solve", in: attributed), palette.definition.color)
        // A call keeps at most the plain `@variable` color, as in a cell.
        XCTAssertNotEqual(color(of: "run", in: attributed), palette.definition.color)
        XCTAssertNotEqual(color(of: "console", in: attributed), palette.builtin.color)
        XCTAssertEqual(color(of: "log", in: attributed), palette.property.color)
    }

    func testPythonCallsAndBooleansMatchCells() {
        let code = "def f(): return print(len(x), True)"
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        guard let attributed = AgentCodeHighlighter.highlight(code, language: .python, palette: palette) else {
            return XCTFail(grammarFailure("Python"))
        }
        XCTAssertEqual(color(of: "f(", in: attributed), palette.definition.color)
        XCTAssertEqual(color(of: "print", in: attributed), palette.builtin.color)
        XCTAssertEqual(color(of: "len", in: attributed), palette.builtin.color)
        // A call to a function that is not a builtin stays plain.
        guard let call = AgentCodeHighlighter.highlight("go(1)", language: .python, palette: palette) else {
            return XCTFail(grammarFailure("Python"))
        }
        XCTAssertNotEqual(color(of: "go", in: call), palette.definition.color)
        XCTAssertEqual(color(of: "True", in: attributed), palette.keyword.color)
        XCTAssertTrue(isBold("True", in: attributed))
    }

    func testKeywordsAndOperatorsAreBoldLikeCells() {
        let code = "const x = 1 // hi"
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        guard let attributed = AgentCodeHighlighter.highlight(code, language: .typescript, palette: palette) else {
            return XCTFail(grammarFailure("TypeScript"))
        }
        XCTAssertTrue(isBold("const", in: attributed))
        XCTAssertTrue(isBold("=", in: attributed))
        XCTAssertFalse(isBold("1", in: attributed))
        XCTAssertFalse(isBold("// hi", in: attributed))
        XCTAssertTrue(isItalic("// hi", in: attributed))
    }

    func testRefinedNamesFollowTheSyntaxTree() {
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName("function", parentType: "call_expression", grandparentType: nil, text: "f"),
            "function.call")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "function.method", parentType: "member_expression", grandparentType: "call_expression", text: "log"),
            "method.call")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName("function", parentType: "function_declaration", grandparentType: nil, text: "f"),
            "function")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName("function.builtin", parentType: "call", grandparentType: nil, text: "len"),
            "function.builtin")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName("punctuation.bracket", parentType: nil, grandparentType: nil, text: "("),
            "punctuation.paren")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName("variable.builtin", parentType: nil, grandparentType: nil, text: "this"),
            "variable.self")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName("constant.builtin", parentType: nil, grandparentType: nil, text: "false"),
            "boolean")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName("constant.builtin", parentType: nil, grandparentType: nil, text: "null"),
            "boolean")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName("constant.builtin", parentType: nil, grandparentType: nil, text: "undefined"),
            "constant.undefined")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "variable", parentType: "variable_declarator", grandparentType: nil, field: "name", text: "total"),
            "definition")
        // The value side of a declaration is not a definition.
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "variable", parentType: "variable_declarator", grandparentType: nil, field: nil, text: "other"),
            "variable")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "variable.parameter", parentType: "required_parameter", grandparentType: nil, field: "pattern", text: "a"),
            "definition")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName("punctuation.special", parentType: nil, grandparentType: nil, text: "${"),
            "punctuation.bracket")
    }

    func testDeclarationsTypesAndNullMatchCells() {
        let code = """
        interface Point { x: number }
        const total = (a: number, b) => a ?? null
        let p: Point = new Point(Math.max(1, 2), undefined)
        """
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        guard let attributed = AgentCodeHighlighter.highlight(code, language: .typescript, palette: palette) else {
            return XCTFail(grammarFailure("TypeScript"))
        }
        // Declared names and parameters take the definition color.
        XCTAssertEqual(color(of: "Point {", in: attributed), palette.definition.color)
        XCTAssertEqual(color(of: "total", in: attributed), palette.definition.color)
        XCTAssertEqual(color(of: "a:", in: attributed), palette.definition.color)
        XCTAssertEqual(color(of: "b)", in: attributed), palette.definition.color)
        XCTAssertEqual(color(of: "p:", in: attributed), palette.definition.color)
        // Type and class names in use are not green.
        XCTAssertNotEqual(color(of: "Point =", in: attributed), palette.variable3.color)
        XCTAssertNotEqual(color(of: "Point(", in: attributed), palette.variable3.color)
        XCTAssertNotEqual(color(of: "Math", in: attributed), palette.variable3.color)
        // `null` is a bold keyword; `undefined` is not an atom.
        XCTAssertEqual(color(of: "null", in: attributed), palette.keyword.color)
        XCTAssertNotEqual(color(of: "undefined", in: attributed), palette.atom.color)
    }

    func testMethodNamesTakeThePropertyColorLikeCells() {
        let code = """
        class Foo { bar() { return 1 } }
        const o = { baz() {}, qux: () => 1 }
        o.baz()
        run()
        o.foo = () => 1
        Foo.prototype.bar2 = function () {}
        f9 = () => 1
        """
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        for language in [TextLanguage.typescript, .javascript] {
            guard let attributed = AgentCodeHighlighter.highlight(code, language: language, palette: palette) else {
                return XCTFail(grammarFailure("\(language)"))
            }
            // Method names and function-valued keys are properties; the
            // class and the object are still declared names.
            XCTAssertEqual(color(of: "bar(", in: attributed), palette.property.color, "\(language)")
            XCTAssertEqual(color(of: "baz() {", in: attributed), palette.property.color, "\(language)")
            XCTAssertEqual(color(of: "qux", in: attributed), palette.property.color, "\(language)")
            XCTAssertEqual(color(of: "Foo", in: attributed), palette.definition.color, "\(language)")
            XCTAssertEqual(color(of: "o =", in: attributed), palette.definition.color, "\(language)")
            // A member call is a property, a plain call is uncolored.
            XCTAssertEqual(color(of: "baz()\nrun", in: attributed), palette.property.color, "\(language)")
            XCTAssertNotEqual(color(of: "run(", in: attributed), palette.definition.color, "\(language)")
            // Member assignments set a property; `f9 = ...` assigns a plain variable.
            XCTAssertEqual(color(of: "foo =", in: attributed), palette.property.color, "\(language)")
            XCTAssertEqual(color(of: "bar2 =", in: attributed), palette.property.color, "\(language)")
            XCTAssertNotEqual(color(of: "f9 =", in: attributed), palette.definition.color, "\(language)")
            XCTAssertNotEqual(color(of: "f9 =", in: attributed), palette.property.color, "\(language)")
        }
        // Python's `def` name stays a definition.
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "function.method", parentType: "function_definition", grandparentType: "block", field: "name",
                text: "get"),
            "function.method")
    }

    func testDestructuredBindingsAreDefinitionsLikeCells() {
        let code = """
        const {dd, aa: bb, ...rr} = oo
        let [ee, ff = gg0] = arr
        const vo = ini
        const {zd = z0, [kc]: vv} = o3
        for (const kk of ks) {}
        for (k0 of ks0) {}
        for ([a1, b1] of xs) {}
        function gg(xx = 1, {yy}) {}
        try {} catch ({w}) {}
        try {} catch (err) {}
        ;[mm, nn] = [nn, mm]
        ;({aa2, bb2: cc2} = o2)
        x9 = 1
        const [require] = rq
        function fr(console) {}
        const f5 = x5 => y5
        """
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        for language in [TextLanguage.typescript, .javascript] {
            guard let attributed = AgentCodeHighlighter.highlight(code, language: language, palette: palette) else {
                return XCTFail(grammarFailure("\(language)"))
            }
            let definitions = [
                "dd,", "bb,", "rr}", "ee,", "ff =", "vo =", "zd =", "vv}", "kk of", "a1,", "b1]", "gg(", "xx =",
                "yy}", "w}", "err)", "mm,", "nn]", "aa2,", "cc2}",
                // Bound builtin names are definitions too.
                "require]", "console)",
            ]
            // Every name a pattern binds is a definition, as in a cell, even
            // in an assignment (`[mm, nn] = ...`, `({aa2} = o2)`).
            for name in definitions {
                XCTAssertEqual(color(of: name, in: attributed), palette.definition.color, "\(name) \(language)")
            }
            let notDefinitions = [
                // Keys, computed keys, and values read or assigned.
                "aa:", "bb2:", "kc]", "gg0", "z0", "ini", "arr", "ks)",
                // An arrow function's body, beside its parameter.
                "y5",
                // A bare identifier on the left of a `for` without a
                // declaration, or of an assignment.
                "k0 of", "x9 =",
            ]
            for name in notDefinitions {
                XCTAssertNotEqual(color(of: name, in: attributed), palette.definition.color, "\(name) \(language)")
            }
        }
    }

    func testImportBindingsAreDefinitionsLikeCells() {
        // A cell tags an import's local names `t.definition(t.variableName)`:
        // the default, the namespace, a named import without an alias, and
        // an alias; the imported name before `as` is a plain variable name.
        let code = """
        import da from 'x1'
        import * as ns from 'x2'
        import {na as nb, nc} from 'x3'
        import dd, {ne} from 'x4'
        import {Ua as Ub} from 'x5'
        """
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        for language in [TextLanguage.typescript, .javascript] {
            guard let attributed = AgentCodeHighlighter.highlight(code, language: language, palette: palette) else {
                return XCTFail(grammarFailure("\(language)"))
            }
            for name in ["da from", "ns from", "nb,", "nc}", "dd,", "ne}", "Ub}"] {
                XCTAssertEqual(color(of: name, in: attributed), palette.definition.color, "\(name) \(language)")
            }
            for name in ["na as", "Ua as"] {
                XCTAssertNotEqual(color(of: name, in: attributed), palette.definition.color, "\(name) \(language)")
            }
        }
        // TypeScript's type-only import binds its names too.
        guard let typed = AgentCodeHighlighter.highlight(
            "import type {Tt} from 'x'", language: .typescript, palette: palette)
        else {
            return XCTFail(grammarFailure("TypeScript"))
        }
        XCTAssertEqual(color(of: "Tt}", in: typed), palette.definition.color)
        // So do `import x = require('y')` and `import y = A.B`; `Aa` is read.
        guard let aliased = AgentCodeHighlighter.highlight(
            "import rq = require('y')\nimport al = Aa.Bb\nimport al2 = Ab", language: .typescript, palette: palette)
        else {
            return XCTFail(grammarFailure("TypeScript"))
        }
        XCTAssertEqual(color(of: "rq =", in: aliased), palette.definition.color)
        XCTAssertEqual(color(of: "al =", in: aliased), palette.definition.color)
        XCTAssertEqual(color(of: "al2 =", in: aliased), palette.definition.color)
        XCTAssertNotEqual(color(of: "Aa.", in: aliased), palette.definition.color)
        XCTAssertNotEqual(color(of: "Ab", in: aliased), palette.definition.color)
    }

    func testGeneratorNamesAreDefinitionsLikeCells() {
        let code = """
        function* gen() {}
        async function* agen() {}
        const gv = function* gnamed() {}
        """
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        for language in [TextLanguage.typescript, .javascript] {
            guard let attributed = AgentCodeHighlighter.highlight(code, language: language, palette: palette) else {
                return XCTFail(grammarFailure("\(language)"))
            }
            for name in ["gen(", "agen(", "gv =", "gnamed("] {
                XCTAssertEqual(color(of: name, in: attributed), palette.definition.color, "\(name) \(language)")
            }
        }
    }

    func testStatementLabelsTakeTheLabelColorLikeCells() {
        // A cell tags labels `t.labelName`, which jupyterHighlightStyle
        // colors string-2, at the label and at `break`/`continue`.
        let code = """
        outer: for (;;) {
          break outer
          continue outer
        }
        """
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        for language in [TextLanguage.typescript, .javascript] {
            guard let attributed = AgentCodeHighlighter.highlight(code, language: language, palette: palette) else {
                return XCTFail(grammarFailure("\(language)"))
            }
            for name in ["outer:", "outer\n  continue", "outer\n}"] {
                XCTAssertEqual(color(of: name, in: attributed), palette.string2.color, "\(name) \(language)")
            }
        }
    }

    func testUsingDeclarationsAreKeywordsAndDefinitionsLikeCells() {
        // Lezer tags `using` / `await` as keywords and the bound name as a
        // definition; neither pinned grammar parses them (#1163).
        let code = """
        using ua1 = open();
        await using ua2 = open();
        a(); using ua3 = open();
        { using ua4 = open() }
        for (using ua5 of xs) {}
        for (await using ua6 of xs) {}
        for (using ua7 in o) {}
        """
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        for language in [TextLanguage.typescript, .javascript] {
            guard let attributed = AgentCodeHighlighter.highlight(code, language: language, palette: palette) else {
                return XCTFail(grammarFailure("\(language)"))
            }
            for name in ["ua1", "ua2", "ua3", "ua4", "ua5", "ua6", "ua7"] {
                XCTAssertEqual(color(of: name, in: attributed), palette.definition.color, "\(name) \(language)")
                XCTAssertEqual(color(of: "using \(name)", in: attributed), palette.keyword.color, "using \(name) \(language)")
                XCTAssertTrue(isBold("using \(name)", in: attributed), "bold \(name) \(language)")
            }
            XCTAssertEqual(color(of: "await using ua2", in: attributed), palette.keyword.color, "await \(language)")
            XCTAssertEqual(color(of: "await using ua6", in: attributed), palette.keyword.color, "for await \(language)")
        }
    }

    func testUsingWithoutADeclarationStaysAPlainName() {
        // A call, an assignment, a member, a declared name and a property
        // are not declarations, and a match inside a string, a template or
        // a comment is text; a cell leaves all of these alone too.
        let code = """
        using(ub1);
        using = ub2;
        using.ub3;
        let using = ub4;
        xs.using = ub5;
        const s = "using ub6 = 1";
        const t = `using ub7 = 1`;
        // using ub8 = 1
        /* a
        using ub9 = 1 */
        abusing ub10 = 1;
        a = using ub11 = 1;
        f(using ub12 = 1);
        using ub13 of xs;
        const u = `
        using ub14 = 1
        `;
        """
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        for language in [TextLanguage.typescript, .javascript] {
            guard let attributed = AgentCodeHighlighter.highlight(code, language: language, palette: palette) else {
                return XCTFail(grammarFailure("\(language)"))
            }
            for needle in ["using(ub1", "using = ub2", "using.ub3", "using = ub5"] {
                XCTAssertNotEqual(color(of: needle, in: attributed), palette.keyword.color, "\(needle) \(language)")
            }
            XCTAssertEqual(color(of: "ub6", in: attributed), palette.string.color, "string \(language)")
            XCTAssertEqual(color(of: "ub7", in: attributed), palette.string.color, "template \(language)")
            XCTAssertEqual(color(of: "ub8", in: attributed), palette.comment.color, "comment \(language)")
            XCTAssertEqual(color(of: "ub9", in: attributed), palette.comment.color, "block comment \(language)")
            XCTAssertNotEqual(color(of: "ub10", in: attributed), palette.definition.color, "abusing \(language)")
            XCTAssertNotEqual(color(of: "using ub11", in: attributed), palette.keyword.color, "mid-expression \(language)")
            // Only the `for`-head check rejects a call argument; only the
            // `for`-head gate rejects `of` outside a head; only the string
            // skip rejects a template's line.
            XCTAssertNotEqual(color(of: "ub12", in: attributed), palette.definition.color, "call argument \(language)")
            XCTAssertNotEqual(color(of: "using ub12", in: attributed), palette.keyword.color, "call argument \(language)")
            XCTAssertNotEqual(color(of: "ub13", in: attributed), palette.definition.color, "of outside for \(language)")
            XCTAssertEqual(color(of: "ub14", in: attributed), palette.string.color, "template line \(language)")
            XCTAssertEqual(color(of: "using ub14", in: attributed), palette.string.color, "template line using \(language)")
        }
    }

    func testUsingDeclarationsWithTypeAnnotationsAndLaterDeclarators() {
        // Lezer colors `using r: R = f()` like `using r = f()`, and every
        // declarator's name as a definition.
        let code = """
        using ta1: Res = res();
        await using ta2: (a: number) => T = f();
        using ta3: Map<A, B> = f(), ta4: { a: B } = g();
        using ta5 = f(a, b), ta6 = [1, 2],
          ta7 = "x, ta8 = 1", ta9 = `y, ta10 = 1`; // z, ta11 = 1
        for (using ta12 = f(), ta13 = 2; ;) {}
        for (
          using ta14 of xs) {}
        for await (
          await using ta15 of xs) {}
        using ta16 = g(h, ta17 = 1);
        using ta18 = (1, ta19 = 2);
        """
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        for language in [TextLanguage.typescript, .tsx] {
            guard let attributed = AgentCodeHighlighter.highlight(code, language: language, palette: palette) else {
                return XCTFail(grammarFailure("\(language)"))
            }
            for name in ["ta1", "ta2", "ta3", "ta4", "ta5", "ta6", "ta7", "ta9", "ta12", "ta13", "ta14", "ta15", "ta16", "ta18"] {
                XCTAssertEqual(color(of: name, in: attributed), palette.definition.color, "\(name) \(language)")
            }
            for name in ["ta1", "ta2", "ta3", "ta5", "ta12", "ta14", "ta15"] {
                XCTAssertEqual(color(of: "using \(name)", in: attributed), palette.keyword.color, "using \(name) \(language)")
            }
            XCTAssertEqual(color(of: "await using ta2", in: attributed), palette.keyword.color, "await \(language)")
            // Names inside a string, a template, a comment or brackets are
            // not declarators.
            XCTAssertEqual(color(of: "ta8", in: attributed), palette.string.color, "string \(language)")
            XCTAssertEqual(color(of: "ta10", in: attributed), palette.string.color, "template \(language)")
            XCTAssertEqual(color(of: "ta11", in: attributed), palette.comment.color, "comment \(language)")
            XCTAssertNotEqual(color(of: "ta17", in: attributed), palette.definition.color, "argument \(language)")
            XCTAssertNotEqual(color(of: "ta19", in: attributed), palette.definition.color, "parenthesized \(language)")
        }
        // JavaScript fences take further declarators too.
        let js = "using jd1 = f(a, b), jd2 = 2;"
        guard let attributed = AgentCodeHighlighter.highlight(js, language: .javascript, palette: palette) else {
            return XCTFail(grammarFailure("JavaScript"))
        }
        XCTAssertEqual(color(of: "jd1", in: attributed), palette.definition.color)
        XCTAssertEqual(color(of: "jd2", in: attributed), palette.definition.color)
    }

    func testUsingInJSXTextIsNotADeclaration() {
        // JSX text is text, as in a cell; a declaration next to it still is
        // one.
        let code = """
        using jx1 = open();
        const el = <div>
        using jx2 = y
        </div>;
        """
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        for language in [TextLanguage.tsx, .javascript] {
            guard let attributed = AgentCodeHighlighter.highlight(code, language: language, palette: palette) else {
                return XCTFail(grammarFailure("\(language)"))
            }
            XCTAssertEqual(color(of: "jx1", in: attributed), palette.definition.color, "declaration \(language)")
            XCTAssertNotEqual(color(of: "jx2", in: attributed), palette.definition.color, "jsx text \(language)")
            XCTAssertNotEqual(color(of: "using jx2", in: attributed), palette.keyword.color, "jsx text \(language)")
        }
    }

    func testUsingAfterAGreaterThanDependsOnJSXAndArrows() {
        // Each condition of the `>` guard decides alone. In a TypeScript
        // fence (no JSX) a `>` that ends a type does not hide a declaration
        // on the next line; Lezer colors it (checked with
        // `@lezer/javascript`'s `ts` dialect).
        let afterType = "type Ag1 = B<C>\nusing ag2 = y"
        // After `=>` the line is an arrow's body: Lezer leaves
        // `using ag4 = y` plain (a name, then `ag4`, `=`) in the JS and TS
        // dialects alike, so a fence does too, whatever the language.
        let afterArrow = "const ag3 = () =>\nusing ag4 = y"
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        guard let type = AgentCodeHighlighter.highlight(afterType, language: .typescript, palette: palette) else {
            return XCTFail(grammarFailure("typescript"))
        }
        XCTAssertEqual(color(of: "ag2", in: type), palette.definition.color, "after a type's > in TypeScript")
        XCTAssertEqual(color(of: "using ag2", in: type), palette.keyword.color, "after a type's > in TypeScript")
        for language in [TextLanguage.typescript, .javascript, .tsx] {
            guard let arrow = AgentCodeHighlighter.highlight(afterArrow, language: language, palette: palette) else {
                return XCTFail(grammarFailure("\(language)"))
            }
            XCTAssertNotEqual(color(of: "ag4", in: arrow), palette.definition.color, "arrow body \(language)")
            XCTAssertNotEqual(color(of: "using ag4", in: arrow), palette.keyword.color, "arrow body \(language)")
        }
        // The same pass directly: `jsx` alone decides for a type's `>`.
        let plain = AgentCodeHighlighter.addingUsingDeclarations(to: [], code: afterType, jsx: false)
        let asJSX = AgentCodeHighlighter.addingUsingDeclarations(to: [], code: afterType, jsx: true)
        XCTAssertEqual(plain.filter { $0.name == "definition" }.count, 1)
        XCTAssertTrue(asJSX.isEmpty)
    }

    func testUsingStatementStartsAfterBracesLabelsAndComments() {
        // Lezer colors `using` as a declaration after each of these
        // (`if (a) {} using x = y`, `case 1: using x = y`, `/* c */ using
        // x = y`, `outer: using x = y`), so a fence does too.
        let code = """
        if (a) {} using sb1 = y;
        switch (a) { case 1: using sb2 = y }
        /* c */ using sb3 = y;
        outer: using sb4 = y;
        """
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        for language in [TextLanguage.typescript, .javascript] {
            guard let attributed = AgentCodeHighlighter.highlight(code, language: language, palette: palette) else {
                return XCTFail(grammarFailure("\(language)"))
            }
            for name in ["sb1", "sb2", "sb3", "sb4"] {
                XCTAssertEqual(color(of: name, in: attributed), palette.definition.color, "\(name) \(language)")
                XCTAssertEqual(color(of: "using \(name)", in: attributed), palette.keyword.color, "using \(name) \(language)")
            }
        }
        // The `/* c */` step steps over the comment's own span: with only
        // that span, `using` after it starts a statement.
        let afterComment = "/* a */ using sb6 = y;"
        XCTAssertEqual(
            AgentCodeHighlighter.addingUsingDeclarations(
                to: [AgentCodeHighlightSpan(range: NSRange(location: 0, length: 7), name: "comment", pattern: 0)],
                code: afterComment
            ).filter { $0.name == "definition" }.map(\.range),
            [NSRange(location: 14, length: 3)])
        // A `*/` inside a string is no comment's end.
        let inString = "const s = \"x */ using sb5 = y\""
        XCTAssertEqual(
            AgentCodeHighlighter.addingUsingDeclarations(
                to: [AgentCodeHighlightSpan(range: NSRange(location: 10, length: 20), name: "string", pattern: 0)],
                code: inString
            ).filter { $0.name == "definition" }.count, 0)
    }

    func testUsingBeforeOfNeedsASpace() {
        // `uxof` is the bound name; `of` after a name with no space is part
        // of it, as in a cell.
        let code = "for (using uxof of ys) {}"
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        for language in [TextLanguage.typescript, .javascript] {
            guard let attributed = AgentCodeHighlighter.highlight(code, language: language, palette: palette) else {
                return XCTFail(grammarFailure("\(language)"))
            }
            XCTAssertEqual(color(of: "uxof", in: attributed), palette.definition.color, "name \(language)")
        }
        let spans = AgentCodeHighlighter.addingUsingDeclarations(to: [], code: "for (using uxof of ys) {}")
        XCTAssertEqual(spans.filter { $0.name == "definition" }.map(\.range), [NSRange(location: 11, length: 4)])
        // With no space, `of` can't be split off a name: `xof ys` declares
        // nothing (without the space rule the name would be `x`).
        let glued = AgentCodeHighlighter.addingUsingDeclarations(to: [], code: "for (using xof ys) {}")
        XCTAssertEqual(glued.filter { $0.name == "definition" }.count, 0)
    }

    func testUsingDeclarationSpansReplaceTheGrammarsCaptures() {
        // The captures a grammar made for the tokens are dropped, not
        // layered under the new ones; others are kept.
        let code = "using r = res();"
        let old = [
            AgentCodeHighlightSpan(range: NSRange(location: 0, length: 5), name: "variable", pattern: 0),
            AgentCodeHighlightSpan(range: NSRange(location: 6, length: 1), name: "function.call", pattern: 3),
            AgentCodeHighlightSpan(range: NSRange(location: 10, length: 3), name: "function.call", pattern: 3),
        ]
        let spans = AgentCodeHighlighter.addingUsingDeclarations(to: old, code: code)
        XCTAssertEqual(spans.count, 3)
        XCTAssertTrue(spans.contains(old[2]))
        XCTAssertEqual(spans.filter { $0.name == "keyword" }.map(\.range), [NSRange(location: 0, length: 5)])
        XCTAssertEqual(spans.filter { $0.name == "definition" }.map(\.range), [NSRange(location: 6, length: 1)])
        // Code with no `using` is returned as it came.
        XCTAssertEqual(AgentCodeHighlighter.addingUsingDeclarations(to: old, code: "const r = 1"), old)
    }

    func testTypeScriptParametersAreDefinitionsLikeCells() {
        let code = "function h({p}: T, [q]?: U, r = r0) {}\nfunction th(this: Window) {}"
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        guard let attributed = AgentCodeHighlighter.highlight(code, language: .typescript, palette: palette) else {
            return XCTFail(grammarFailure("TypeScript"))
        }
        XCTAssertEqual(color(of: "p}", in: attributed), palette.definition.color)
        XCTAssertEqual(color(of: "q]", in: attributed), palette.definition.color)
        XCTAssertEqual(color(of: "r =", in: attributed), palette.definition.color)
        XCTAssertNotEqual(color(of: "r0", in: attributed), palette.definition.color)
        // A `this` parameter keeps the `this` color (variable-2), as in a cell.
        XCTAssertEqual(color(of: "this:", in: attributed), palette.variable2.color)
    }

    func testBindingFlagMakesAnIdentifierADefinition() {
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "variable", parentType: "array_pattern", grandparentType: "variable_declarator", binding: true,
                text: "e"),
            "definition")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "variable", parentType: "array_pattern", grandparentType: "assignment_expression", binding: false,
                text: "m"),
            "variable")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "function.builtin", parentType: "array_pattern", grandparentType: "variable_declarator",
                binding: true, text: "require"),
            "definition")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "function.builtin", parentType: "arguments", grandparentType: "call_expression", text: "require"),
            "function.builtin")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "function.method", parentType: "method_definition", grandparentType: "class_body", field: "name",
                text: "bar"),
            "property")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "function.method", parentType: "pair", grandparentType: "object", field: "key", text: "qux"),
            "property")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "function.method", parentType: "member_expression", grandparentType: "assignment_expression",
                text: "foo"),
            "property")
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName(
                "function", parentType: "assignment_expression", grandparentType: "expression_statement", text: "f"),
            "variable")
    }

    func testPythonNoneAndSelfMatchCells() {
        let code = "class Box:\n    def get(self):\n        return None"
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        guard let attributed = AgentCodeHighlighter.highlight(code, language: .python, palette: palette) else {
            return XCTFail(grammarFailure("Python"))
        }
        XCTAssertEqual(color(of: "Box", in: attributed), palette.definition.color)
        XCTAssertEqual(color(of: "None", in: attributed), palette.keyword.color)
        XCTAssertNotEqual(color(of: "self", in: attributed), palette.variable2.color)
    }

    func testBoldRunsTakeTheViewsBoldFont() {
        // SwiftUI drops `.stronglyEmphasized` for the panel's caption
        // monospaced font, so bold runs carry an explicit font.
        let bold = Font.system(.caption, design: .monospaced).weight(.bold)
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        guard let attributed = AgentCodeHighlighter.highlight(
            "const x = 1", language: .typescript, palette: palette, boldFont: bold)
        else { return XCTFail(grammarFailure("TypeScript")) }
        XCTAssertEqual(font(of: "const", in: attributed), bold)
        XCTAssertNil(font(of: "x", in: attributed))
        // The arrow is punctuation in a cell.
        XCTAssertEqual(
            AgentCodeHighlighter.refinedName("operator", parentType: nil, grandparentType: nil, text: "=>"),
            "punctuation.arrow")
        XCTAssertEqual(palette.rgb(forCapture: "punctuation.arrow", text: "=>"), palette.punctuation)
    }

    func testLaterQueryPatternWinsOnTheSameText() {
        // `(identifier) @variable` is the queries' first pattern; the
        // definition pattern that refines it comes later, even when the
        // cursor reports the definition's match first.
        let code = "f"
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 1, green: 2, blue: 3))
        let range = NSRange(location: 0, length: 1)
        let spans = [
            AgentCodeHighlightSpan(range: range, name: "function", pattern: 9),
            AgentCodeHighlightSpan(range: range, name: "variable", pattern: 0),
        ]
        guard let attributed = palette.attributedString(code, spans: spans) else { return XCTFail("no colored text") }
        XCTAssertEqual(color(of: "f", in: attributed), palette.definition.color)
    }

    func testPartialFenceHighlightsWithoutCrashing() {
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 0, green: 0, blue: 0))
        let partial = AgentCodeHighlighter.highlight("function f(", language: .typescript, palette: palette)
        XCTAssertNotNil(partial)
        XCTAssertEqual(String(partial!.characters), "function f(")
    }

    func testLongCodeStaysPlain() {
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 0, green: 0, blue: 0))
        let long = String(repeating: "const x = 1\n", count: 2_000)
        XCTAssertGreaterThan(long.utf16.count, AgentCodeHighlighter.maxLength)
        XCTAssertNil(AgentCodeHighlighter.highlight(long, language: .typescript, palette: palette))
    }

    func testNonASCIITextBeforeATokenStillColorsIt() {
        let code = "// café\nconst x = 1"
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 0, green: 0, blue: 0))
        let attributed = AgentCodeHighlighter.highlight(code, language: .typescript, palette: palette)
        guard let attributed else {
            return XCTFail(grammarFailure("TypeScript"))
        }
        XCTAssertEqual(color(of: "const", in: attributed), palette.keyword.color)
    }

    // MARK: - Helpers

    private func grammarFailure(_ language: String) -> String {
        let bundle = Bundle.main.url(
            forResource: "TreeSitter\(language)_TreeSitter\(language)", withExtension: "bundle")
        return "\(language) grammar unavailable; bundle \(String(describing: bundle)); main \(Bundle.main.bundleURL)"
    }

    private func color(of needle: String, in attributed: AttributedString) -> Color? {
        guard let range = characterRange(of: needle, in: attributed) else { return nil }
        return attributed[range].runs.first?.foregroundColor
    }

    private func isItalic(_ needle: String, in attributed: AttributedString) -> Bool {
        guard let range = characterRange(of: needle, in: attributed) else { return false }
        return attributed[range].runs.contains {
            $0.inlinePresentationIntent?.contains(.emphasized) == true
        }
    }

    private func isBold(_ needle: String, in attributed: AttributedString) -> Bool {
        guard let range = characterRange(of: needle, in: attributed) else { return false }
        return attributed[range].runs.contains {
            $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
        }
    }

    private func font(of needle: String, in attributed: AttributedString) -> Font? {
        guard let range = characterRange(of: needle, in: attributed) else { return nil }
        return attributed[range].runs.first?.font
    }

    private func characterRange(of needle: String, in attributed: AttributedString) -> Range<AttributedString.Index>? {
        let text = String(attributed.characters)
        guard let range = text.range(of: needle) else { return nil }
        let start = attributed.characters.index(
            attributed.startIndex, offsetBy: text.distance(from: text.startIndex, to: range.lowerBound))
        let end = attributed.characters.index(
            attributed.startIndex, offsetBy: text.distance(from: text.startIndex, to: range.upperBound))
        return start..<end
    }
}
