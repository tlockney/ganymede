import Foundation
import SwiftUI
import Neon
import SwiftTreeSitter

/// Syntax highlighting for agent Markdown fences (#1139). Uses the editor's
/// own grammar table and highlight queries, so a fence and a notebook cell
/// parse alike, and colors them with the notebook's JupyterLab palette.
enum AgentCodeHighlighter {
    /// Fences longer than this stay plain text, as on the web.
    static let maxLength = 20_000

    /// The last few (language, code) parses, so streaming and SwiftUI
    /// re-renders do not reparse unchanged blocks.
    private static var cache: [String: [AgentCodeHighlightSpan]] = [:]
    private static var order: [String] = []
    private static let cacheLimit = 32

    /// The last few colored results, by (language, code), with the palette
    /// they were colored with, so a re-render of an unchanged block reuses
    /// them instead of rebuilding the attributed text.
    private static var rendered: [String: (palette: NotebookSyntaxPalette, boldFont: Font?, text: AttributedString)] = [:]
    private static var renderedOrder: [String] = []

    /// Each language's grammar and compiled highlights query, loaded once.
    /// `Highlighting.configuration(for:)` reads the query files and compiles
    /// them on every call, which a streaming fence would otherwise repeat
    /// for each chunk. A grammar that can't load is remembered as nil.
    private static var configurations: [TextLanguage: LanguageConfiguration?] = [:]

    private static func configuration(for language: TextLanguage) -> LanguageConfiguration? {
        if let cached = configurations[language] { return cached }
        let loaded = Highlighting.configuration(for: language)
        configurations[language] = .some(loaded)
        return loaded
    }

    /// The colored text for a fence, or nil when it should stay plain:
    /// empty, too long, no grammar, no capture, or the palette colors none
    /// of the captures.
    static func highlight(
        _ code: String,
        language: TextLanguage,
        palette: NotebookSyntaxPalette,
        boldFont: Font? = nil
    ) -> AttributedString? {
        let key = "\(language.rawValue)\u{0}\(code)"
        if let hit = rendered[key], hit.palette == palette, hit.boldFont == boldFont { return hit.text }
        guard let spans = spans(code, language: language),
              let text = palette.attributedString(code, spans: spans, boldFont: boldFont)
        else { return nil }
        if rendered[key] == nil {
            renderedOrder.append(key)
            if renderedOrder.count > cacheLimit {
                rendered.removeValue(forKey: renderedOrder.removeFirst())
            }
        }
        rendered[key] = (palette, boldFont, text)
        return text
    }

    /// The query's captures for `code`. Nil when the code should stay plain.
    static func spans(_ code: String, language: TextLanguage) -> [AgentCodeHighlightSpan]? {
        guard !code.isEmpty, code.utf16.count <= maxLength else { return nil }
        let key = "\(language.rawValue)\u{0}\(code)"
        if let cached = cache[key] { return cached.isEmpty ? nil : cached }
        guard let configuration = configuration(for: language),
              let query = configuration.queries[.highlights]
        else { return nil }
        let parser = Parser()
        do {
            try parser.setLanguage(configuration.language)
        } catch {
            return nil
        }
        guard let tree = parser.parse(code) else { return nil }
        var spans: [AgentCodeHighlightSpan] = []
        let text = code as NSString
        for match in query.execute(in: tree).resolve(with: Predicate.Context(string: code)) {
            for capture in match.captures {
                guard let name = capture.name, name != "none" else { continue }
                let refined = refinedName(
                    name,
                    parentType: capture.node.parent?.nodeType,
                    grandparentType: capture.node.parent?.parent?.nodeType,
                    field: field(of: capture.node),
                    text: text.substring(with: capture.range)
                )
                spans.append(
                    AgentCodeHighlightSpan(range: capture.range, name: refined, pattern: match.patternIndex))
            }
        }
        // An empty result is cached too, so a fence with nothing to color
        // is not parsed again on every re-render.
        cache[key] = spans
        order.append(key)
        if order.count > cacheLimit {
            cache.removeValue(forKey: order.removeFirst())
        }
        return spans.isEmpty ? nil : spans
    }

    /// The parent's field (`name`, `parameter` or `pattern`) that `node`
    /// fills, if any: enough to tell a declaration's name from its value.
    private static func field(of node: Node) -> String? {
        guard let parent = node.parent else { return nil }
        for field in ["name", "parameter", "pattern"] {
            if let child = parent.child(byFieldName: field), child.range == node.range { return field }
        }
        return nil
    }

    private static let callTypes: Set<String> = ["call", "call_expression", "new_expression"]
    /// Declarations whose `name` a cell colors as a definition
    /// (`t.definition(t.name)`).
    private static let declarationTypes: Set<String> = [
        "variable_declarator", "class_declaration", "abstract_class_declaration", "class",
        "interface_declaration", "type_alias_declaration", "enum_declaration", "class_definition",
    ]
    /// Heads of the identifier captures a declaration name or parameter can
    /// carry (`@variable`, `@constant`, `@type`, `@constructor`).
    private static let identifierHeads: Set<String> = ["variable", "constant", "type", "constructor"]
    private static let memberTypes: Set<String> = ["member_expression", "attribute"]

    /// Capture names refined where tree-sitter's queries are coarser than
    /// CodeMirror's tags, so a fence is colored like the same code in a cell:
    ///
    /// - The queries tag call sites `@function` / `@function.method`, like
    ///   definitions. Lezer tags a plain call `t.function(t.variableName)`,
    ///   which `jupyterHighlightStyle` leaves uncolored, and a member call
    ///   `t.function(t.propertyName)`, which takes the property color. Only
    ///   definitions take the definition color. So a capture whose node is
    ///   the callee becomes `function.call`, and a member callee
    ///   `method.call`.
    /// - `this` and `self` are `t.self` in Lezer (variable-2), not builtins.
    /// - `true`/`false` are `t.bool` in Lezer (keyword color, bold), where
    ///   the queries say `constant.builtin`.
    /// - Parentheses are `t.paren`, which a cell leaves uncolored; `=>` is
    ///   punctuation there.
    /// - Declared names (`const total`, `interface Point`, `class Foo`) and
    ///   JS/TS parameters are `t.definition(...)` in a cell: the definition
    ///   color. The queries only say `@variable`, `@variable.parameter`,
    ///   `@type` or `@constructor` there, so they become `definition`.
    /// - `null` and `None` are keyword-colored and bold in a cell, like
    ///   booleans; `undefined` is plain; `super` is an atom.
    static func refinedName(
        _ name: String,
        parentType: String?,
        grandparentType: String?,
        field: String? = nil,
        text: String
    ) -> String {
        let head = name.split(separator: ".").first.map(String.init) ?? name
        if identifierHeads.contains(head), name != "constant.builtin", name != "variable.builtin",
           let parentType {
            if field == "name", declarationTypes.contains(parentType) { return "definition" }
            if parentType == "formal_parameters" { return "definition" }
            if field == "pattern", parentType == "required_parameter" || parentType == "optional_parameter" {
                return "definition"
            }
            if field == "parameter", parentType == "arrow_function" { return "definition" }
        }
        switch head {
        case "function" where name == "function" || name == "function.method",
             "method" where name == "method":
            if let parentType, callTypes.contains(parentType) { return "function.call" }
            if let parentType, memberTypes.contains(parentType),
               let grandparentType, callTypes.contains(grandparentType) {
                return "method.call"
            }
            return name
        case "variable" where name == "variable.builtin":
            if text == "this" { return "variable.self" }
            if text == "super" { return "atom" }
            return name
        case "constant" where ["true", "false", "True", "False", "null", "None"].contains(text):
            return "boolean"
        case "constant" where text == "undefined":
            return "constant.undefined"
        case "punctuation" where name.hasPrefix("punctuation.special"):
            // Template `${` `}` are brackets in a cell.
            return "punctuation.bracket"
        case "punctuation" where text == "(" || text == ")":
            // `t.paren` is uncolored in a cell; `[]` and `{}` are brackets.
            return "punctuation.paren"
        case "operator" where text == "=>":
            // Lezer tags the arrow `t.function(t.punctuation)`.
            return "punctuation.arrow"
        default:
            return name
        }
    }
}

extension TextLanguage {
    /// The language a fence's first info word names: `ts`, `.ts` and
    /// `{.ts}` all mean TypeScript. Nil for plain-text fences and anything
    /// else, which stay unhighlighted — the language is never guessed from
    /// the code.
    init?(fenceInfo: String) {
        guard let first = fenceInfo
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .first
        else { return nil }
        var word = String(first).trimmingCharacters(in: CharacterSet(charactersIn: "{}"))
        if word.hasPrefix(".") { word.removeFirst() }
        switch word.lowercased() {
        case "ts", "typescript", "mts", "cts":
            self = .typescript
        case "tsx":
            self = .tsx
        case "js", "javascript", "mjs", "cjs", "jsx", "node":
            self = .javascript
        case "py", "python", "python3":
            self = .python
        case "sh", "bash", "zsh", "shell":
            self = .bash
        case "json", "jsonc":
            self = .json
        case "yaml", "yml":
            self = .yaml
        case "toml":
            self = .toml
        case "md", "markdown":
            self = .markdown
        default:
            return nil
        }
    }
}

/// A capture from a tree-sitter highlight query. `range` is in UTF-16 code
/// units, as the parser reports them.
struct AgentCodeHighlightSpan: Equatable {
    let range: NSRange
    let name: String
    /// The query pattern that made the capture. On the same text, a later
    /// pattern wins over an earlier one, as the queries are written for
    /// (`(identifier) @variable` comes first and specific patterns refine it).
    var pattern: Int = 0
}

/// Fence or tool-card code in the notebook's colors (#1139). One view for
/// Markdown fences and the agent's `kernel_execute`/`shell_run` cards, so
/// both render a token the same way; unknown languages stay plain text.
struct AgentHighlightedCodeView: View {
    let code: String
    /// A fence info word or kernel language: `ts`, `typescript`, `python`, ...
    let language: String?
    let font: Font

    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if let language, let editorLanguage = TextLanguage(fenceInfo: language),
               let highlighted = AgentCodeHighlighter.highlight(
                   code,
                   language: editorLanguage,
                   palette: NotebookSyntaxPalette.palette(for: colorScheme, theme: appTheme),
                   boldFont: font.weight(.bold)
               )
            {
                Text(highlighted)
            } else {
                Text(code)
            }
        }
        .font(font)
        .textSelection(.enabled)
    }
}

/// The colors agent Markdown code fences use for highlighted tokens (#1139).
///
/// These are JupyterLab's `--jp-mirror-editor-*` colors from
/// `@jupyterlab/theme-{light,dark}-extension/style/variables.css`, which the
/// notebook's CodeMirror editor uses, so a fence in a reply is colored like
/// the same code in a cell. Numbers are the exception: like cells and the
/// DuckDB console they use the app theme's `--editor-number` token.
struct NotebookSyntaxPalette: Equatable {
    let keyword: SidebarRGB
    let atom: SidebarRGB
    let number: SidebarRGB
    let definition: SidebarRGB
    let variable: SidebarRGB
    let variable2: SidebarRGB
    let variable3: SidebarRGB
    let builtin: SidebarRGB
    let property: SidebarRGB
    let punctuation: SidebarRGB
    let bracket: SidebarRGB
    let operatorColor: SidebarRGB
    let comment: SidebarRGB
    let string: SidebarRGB
    let string2: SidebarRGB
    let tag: SidebarRGB
    let attribute: SidebarRGB
    let header: SidebarRGB
    let link: SidebarRGB

    /// Light tokens. The `//` comments name the CSS variable each value is
    /// copied from; keep them next to the value so a JupyterLab theme update
    /// is easy to check.
    static func light(editorNumber: SidebarRGB) -> NotebookSyntaxPalette {
        NotebookSyntaxPalette(
            keyword: color("#008000"), // --jp-mirror-editor-keyword-color
            atom: color("#8888ff"), // --jp-mirror-editor-atom-color (#88f)
            number: editorNumber, // --jp-mirror-editor-number-color (the app's --editor-number)
            definition: color("#0000ff"), // --jp-mirror-editor-def-color (#00f)
            variable: color("#212121"), // --jp-mirror-editor-variable-color (var(--md-grey-900, #212121))
            variable2: color("#00366d"), // --jp-mirror-editor-variable-2-color (rgb(0, 54, 109))
            variable3: color("#008855"), // --jp-mirror-editor-variable-3-color (#085)
            builtin: color("#008000"), // --jp-mirror-editor-builtin-color
            property: color("#0055aa"), // --jp-mirror-editor-property-color (#05a)
            punctuation: color("#0055aa"), // --jp-mirror-editor-punctuation-color (#05a)
            bracket: color("#999977"), // --jp-mirror-editor-bracket-color (#997)
            operatorColor: color("#7800c2"), // --jp-mirror-editor-operator-color
            comment: color("#408080"), // --jp-mirror-editor-comment-color
            string: color("#ba2121"), // --jp-mirror-editor-string-color
            string2: color("#770088"), // --jp-mirror-editor-string-2-color (#708)
            tag: color("#117700"), // --jp-mirror-editor-tag-color (#170)
            attribute: color("#0000cc"), // --jp-mirror-editor-attribute-color (#00c)
            header: color("#0000ff"), // --jp-mirror-editor-header-color (blue)
            link: color("#0000cc") // --jp-mirror-editor-link-color (#00c)
        )
    }

    /// Dark tokens, from the same variables in JupyterLab's dark theme.
    static func dark(editorNumber: SidebarRGB) -> NotebookSyntaxPalette {
        NotebookSyntaxPalette(
            keyword: color("#4caf50"), // --jp-mirror-editor-keyword-color (var(--md-green-500, #4caf50))
            atom: color("#64b5f6"), // --jp-mirror-editor-atom-color (var(--md-blue-300, #64b5f6))
            number: editorNumber, // --jp-mirror-editor-number-color (the app's --editor-number)
            definition: color("#1e88e5"), // --jp-mirror-editor-def-color (var(--md-blue-600, #1e88e5))
            variable: color("#e0e0e0"), // --jp-mirror-editor-variable-color (var(--md-grey-300, #e0e0e0))
            variable2: color("#2196f3"), // --jp-mirror-editor-variable-2-color (var(--md-blue-500, #2196f3))
            variable3: color("#43a047"), // --jp-mirror-editor-variable-3-color (var(--md-green-600, #43a047))
            builtin: color("#43a047"), // --jp-mirror-editor-builtin-color (var(--md-green-600, #43a047))
            property: color("#42a5f5"), // --jp-mirror-editor-property-color (var(--md-blue-400, #42a5f5))
            punctuation: color("#42a5f5"), // --jp-mirror-editor-punctuation-color (var(--md-blue-400, #42a5f5))
            bracket: color("#999977"), // --jp-mirror-editor-bracket-color (#997)
            operatorColor: color("#d48fff"), // --jp-mirror-editor-operator-color
            comment: color("#408080"), // --jp-mirror-editor-comment-color
            string: color("#ff7070"), // --jp-mirror-editor-string-color
            string2: color("#ba68c8"), // --jp-mirror-editor-string-2-color (var(--md-purple-300, #ba68c8))
            tag: color("#388e3c"), // --jp-mirror-editor-tag-color (var(--md-green-700, #388e3c))
            attribute: color("#64b5f6"), // --jp-mirror-editor-attribute-color (var(--md-blue-300, #64b5f6))
            header: color("#2196f3"), // --jp-mirror-editor-header-color (var(--md-blue-500, #2196f3))
            link: color("#1976d2") // --jp-mirror-editor-link-color (var(--md-blue-700, #1976d2))
        )
    }

    /// The appearance's palette, with numbers in the theme's editor-number
    /// token.
    static func palette(for scheme: ColorScheme, theme: CatalogTheme) -> NotebookSyntaxPalette {
        let raw = theme.variant(for: scheme).page.editorNumber
        let number = SidebarRGB.parse(raw) ?? SidebarRGB(red: 0, green: 0, blue: 0)
        return scheme == .dark ? dark(editorNumber: number) : light(editorNumber: number)
    }

    private static func color(_ hex: String) -> SidebarRGB {
        SidebarRGB.parse(hex) ?? SidebarRGB(red: 0, green: 0, blue: 0)
    }

    /// The color for a capture, by its first name component (`keyword.return`
    /// is a keyword). Nil leaves the code's own color, as JupyterLab leaves
    /// an unstyled token.
    func rgb(forCapture name: String, text _: String) -> SidebarRGB? {
        let components = name.split(separator: ".").map(String.init)
        switch components.first {
        case "keyword", "conditional", "repeat", "include", "exception", "storageclass":
            return keyword
        case "atom":
            return atom
        case "definition":
            // A declared name or parameter (see `refinedName`).
            return definition
        case "constant":
            // `undefined` and `MAX_SIZE`-style `@constant` names are plain in
            // a cell; other builtin constants are atoms.
            return name == "constant.builtin" ? atom : nil
        case "number", "float":
            return number
        case "boolean":
            // CodeMirror tags booleans `t.bool`, which `jupyterHighlightStyle`
            // colors as a keyword (its last rule), so match that.
            return keyword
        case "function", "method":
            // Calls: a plain call is uncolored in a cell and a member call
            // takes the property color. Python builtins (`print`, `sum`) are
            // `t.standard(t.variableName)` in Lezer: the builtin color.
            if name == "function.call" { return nil }
            if name == "function.builtin" { return builtin }
            if name == "method.call" { return property }
            return definition
        case "type", "constructor":
            // A cell has no rule for type or class names (`Point`, `number`,
            // `Math`, `new Point()`); a declared one is a `definition`.
            return nil
        case "class", "namespace", "module":
            return variable3
        case "variable":
            if name == "variable.parameter" { return variable2 }
            // `this` is `t.self` in Lezer; other builtins (`console`)
            // have no tag there, so they stay uncolored as in a cell.
            if name == "variable.self" { return variable2 }
            if name == "variable.builtin" { return nil }
            return variable
        case "property":
            return property
        case "operator":
            return operatorColor
        case "punctuation", "bracket":
            // Lezer: `,` `;` `.` are separators and parentheses `t.paren`, both
            // uncolored; `[]` `{}` take the bracket color.
            if name == "punctuation.paren" || name.hasPrefix("punctuation.delimiter") { return nil }
            if name.hasPrefix("punctuation.bracket") || components.first == "bracket" { return bracket }
            return punctuation
        case "comment":
            return comment
        case "string", "character":
            if name.hasPrefix("string.special") || name.hasPrefix("string.escape") || name == "string.regex" {
                return string2
            }
            return string
        case "escape", "regex":
            return string2
        case "tag":
            return tag
        case "attribute":
            return attribute
        case "label":
            return string2
        case "text", "markup":
            if name.contains("title") || name.contains("heading") { return header }
            if name.contains("uri") || name.contains("link") || name.contains("reference") { return link }
            if name.contains("literal") || name.contains("raw") { return string2 }
            return nil
        default:
            return nil
        }
    }

    /// Colors `code` from highlight spans. Spans are applied in sorted order,
    /// so a later, more specific capture wins on shared text.
    ///
    /// Linear in the code's length plus the spans' total length: the colors
    /// are laid out per UTF-16 unit (the parser's units), then the text is
    /// walked once by character and appended in runs of one style. A
    /// character takes the style of its first UTF-16 unit, so a capture that
    /// starts inside an emoji pair never splits it.
    ///
    /// Bold runs carry `.stronglyEmphasized`, or `boldFont` instead when
    /// given (the intent would override it): SwiftUI can't embolden the
    /// caption-size monospaced font the agent panel uses from the intent, so
    /// the view passes its own font at bold weight.
    func attributedString(
        _ code: String,
        spans: [AgentCodeHighlightSpan],
        boldFont: Font? = nil
    ) -> AttributedString? {
        let length = code.utf16.count
        var colors = [SidebarRGB?](repeating: nil, count: length)
        var italic = [Bool](repeating: false, count: length)
        var bold = [Bool](repeating: false, count: length)
        var colored = false
        for span in Self.sorted(spans) {
            let lower = span.range.location
            let upper = span.range.location + span.range.length
            guard lower >= 0, span.range.length > 0, upper <= length,
                  let color = rgb(forCapture: span.name, text: "")
            else { continue }
            // CodeMirror's comment rule is italic as well as colored.
            let isComment = span.name == "comment" || span.name.hasPrefix("comment.")
            let isBold = Self.isBold(capture: span.name)
            for unit in lower..<upper {
                colors[unit] = color
                italic[unit] = isComment
                bold[unit] = isBold
            }
            colored = true
        }
        guard colored else { return nil }

        var result = AttributedString()
        var run = ""
        var runColor: SidebarRGB?
        var runItalic = false
        var runBold = false
        func flush() {
            guard !run.isEmpty else { return }
            var piece = AttributedString(run)
            if let runColor { piece.foregroundColor = runColor.color }
            var intent: InlinePresentationIntent = []
            if runItalic { intent.insert(.emphasized) }
            if runBold {
                // The intent overrides a run font, so with `boldFont` set only
                // the font is applied; without it, fall back to the intent.
                if let boldFont { piece.font = boldFont } else { intent.insert(.stronglyEmphasized) }
            }
            if !intent.isEmpty { piece.inlinePresentationIntent = intent }
            result.append(piece)
            run = ""
        }
        var unit = 0
        for character in code {
            let color = colors[unit]
            let isItalic = italic[unit]
            let isBold = bold[unit]
            if color != runColor || isItalic != runItalic || isBold != runBold {
                flush()
                runColor = color
                runItalic = isItalic
                runBold = isBold
            }
            run.append(character)
            unit += character.utf16.count
        }
        flush()
        return result
    }

    /// `jupyterHighlightStyle` makes keywords, operators and booleans bold.
    static func isBold(capture name: String) -> Bool {
        switch name.split(separator: ".").first.map(String.init) {
        case "keyword", "conditional", "repeat", "include", "exception", "storageclass",
             "boolean", "operator":
            return true
        default:
            return false
        }
    }

    /// Paint order: by start, then fewer name components first, so `string`
    /// applies before `string.special` over the same text, then by query
    /// pattern, so a later pattern wins (`(identifier) @variable` comes first
    /// in the queries and `function_definition name: @function` refines it).
    /// The query cursor's own order follows where a match starts, not the
    /// pattern, so it can't be relied on for this.
    private static func sorted(_ spans: [AgentCodeHighlightSpan]) -> [AgentCodeHighlightSpan] {
        spans.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.range.location != rhs.element.range.location {
                    return lhs.element.range.location < rhs.element.range.location
                }
                let lhsParts = lhs.element.name.split(separator: ".").count
                let rhsParts = rhs.element.name.split(separator: ".").count
                if lhsParts != rhsParts { return lhsParts < rhsParts }
                if lhs.element.pattern != rhs.element.pattern {
                    return lhs.element.pattern < rhs.element.pattern
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }
}
