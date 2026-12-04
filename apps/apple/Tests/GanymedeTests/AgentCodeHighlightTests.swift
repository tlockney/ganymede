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
