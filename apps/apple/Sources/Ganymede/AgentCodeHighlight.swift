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
        // The queries leave a lowercase destructured name (`{d}` in
        // `const {d} = o`) and statement labels (`outer:`, `break outer`)
        // uncaptured, where a cell colors them (a definition, and
        // `t.labelName`'s string-2 color), so a second query finds those.
        // Its patterns sort after the highlights'.
        let isScript = language == .javascript || language == .typescript || language == .tsx
        var runs: [(query: Query, offset: Int)] = [(query, 0)]
        if let extra = bindingQuery(for: language, configuration: configuration) {
            runs.append((extra, bindingPatternOffset))
        }
        for run in runs {
            for match in run.query.execute(in: tree).resolve(with: Predicate.Context(string: code)) {
                for capture in match.captures {
                    guard let name = capture.name, name != "none" else { continue }
                    let refined = refinedName(
                        name,
                        parentType: capture.node.parent?.nodeType,
                        grandparentType: capture.node.parent?.parent?.nodeType,
                        field: field(of: capture.node),
                        binding: isScript && bindable(name) && isBinding(capture.node),
                        text: text.substring(with: capture.range)
                    )
                    spans.append(
                        AgentCodeHighlightSpan(
                            range: capture.range, name: refined, pattern: match.patternIndex + run.offset))
                }
            }
        }
        // Neither pinned grammar parses `using` declarations (see
        // `addingUsingDeclarations`), so they are colored from the text.
        if isScript { spans = addingUsingDeclarations(to: spans, code: code, jsx: language != .typescript) }
        // An empty result is cached too, so a fence with nothing to color
        // is not parsed again on every re-render.
        cache[key] = spans
        order.append(key)
        if order.count > cacheLimit {
            cache.removeValue(forKey: order.removeFirst())
        }
        return spans.isEmpty ? nil : spans
    }

    /// Added to the second query's pattern indexes so its spans win over the
    /// highlights query's on the same text; larger than any highlights
    /// query's pattern count.
    private static let bindingPatternOffset = 1_000

    /// Each JS/TS language's query for the names the highlight queries skip,
    /// compiled once: destructured shorthand names (every one a binding) and
    /// statement labels, which a cell tags `t.labelName`. Nil for other
    /// languages or when it can't compile.
    private static var bindingQueries: [TextLanguage: Query?] = [:]

    private static func bindingQuery(for language: TextLanguage, configuration: LanguageConfiguration) -> Query? {
        guard language == .javascript || language == .typescript || language == .tsx else { return nil }
        if let cached = bindingQueries[language] { return cached }
        let source = Data(
            """
            (shorthand_property_identifier_pattern) @variable
            (statement_identifier) @label
            """.utf8)
        let query = try? Query(language: configuration.language, data: source)
        bindingQueries[language] = .some(query)
        return query
    }

    /// `using r = res()`, `await using r: R = res()` and
    /// `for (using x of xs)`: the optional `await`, `using`, the bound name,
    /// and what follows it (`=`, a `:` type annotation, or `of` / `in`).
    /// Not after `.` or a name character, so `x.using = 1` and `abusing x =`
    /// don't match.
    private static let usingDeclaration = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_$.])(?:(await)[ \t]+)?(using)[ \t]+([\p{L}_$][\p{L}\p{N}_$]*)[ \t]*(=(?![=>])|:|(?<=[ \t])(?:of|in)(?![\p{L}\p{N}_$]))"#)
    /// The end of the text before a `(` that opens a `for` head.
    private static let forHeadStart = try? NSRegularExpression(pattern: #"\bfor\s*(?:await\s*)?\(\s*$"#)
    /// Capture heads whose text is never code.
    private static let nonCodeHeads: Set<String> = ["string", "character", "comment", "escape", "regex"]

    /// Colors `using` / `await using` declarations like a cell. Lezer
    /// (`@lezer/javascript`, JS and TS alike) tags `using` and `await` as
    /// keywords and the bound name `t.definition(t.variableName)`, but
    /// tree-sitter-javascript 0.23.1 reads `using r = res()` as an assignment
    /// with an error node, and tree-sitter-typescript 0.23.2 (its latest
    /// release) drops the `using` token, so the queries color them wrongly or
    /// not at all (#1163). tree-sitter-javascript 0.25 parses them, but
    /// TypeScript fences have no grammar that does.
    ///
    /// So the text is scanned for `using <name> =` (also `using <name>: T =`,
    /// and `of` / `in` inside a `for` head) where a statement starts: the
    /// start of the code or of a line, or after `;`, `{`, `}`, `:` (`case 1:
    /// using x = 1`) or a same-line block comment, or right after `for (` /
    /// `for await (`, which may be on the previous line. A
    /// call (`using(x)`), an assignment (`using = 1`), a member (`using.foo`,
    /// `x.using`) or a declared name (`let using = 1`) has no name after
    /// `using`, so it doesn't match, as in a cell. A match inside a string,
    /// template or comment (by the captures already made) is skipped. So is
    /// one that follows `=>` (an arrow's body is an expression, plain in a
    /// cell), and, when `jsx` is set, one right after any other `>`, which is
    /// JSX text. Known gap: later lines of the same JSX text, or
    /// text after a `{expr}`, are not told from code, so `using x = 1` there
    /// is still colored. Further declarators (`using r = 1, s = 2`) get their
    /// names colored as definitions: the initializer is scanned for a `,` at
    /// the top level of brackets, outside strings, templates and comments,
    /// followed by `name =` or `name: T =`. The captures the grammar made for
    /// the matched tokens are dropped, so the new ones replace them.
    static func addingUsingDeclarations(
        to spans: [AgentCodeHighlightSpan],
        code: String,
        jsx: Bool = false
    ) -> [AgentCodeHighlightSpan] {
        guard code.contains("using"), let regex = usingDeclaration, let forHead = forHeadStart else { return spans }
        let text = code as NSString
        let units = Array(code.utf16)
        var result = spans
        func inNonCode(_ position: Int) -> Bool {
            spans.contains { span in
                guard let head = span.name.split(separator: ".").first, nonCodeHeads.contains(String(head)) else {
                    return false
                }
                return span.range.location <= position && position < span.range.location + span.range.length
            }
        }
        func commentStart(containing position: Int) -> Int? {
            spans.first { span in
                span.name.split(separator: ".").first == "comment"
                    && span.range.location <= position && position < span.range.location + span.range.length
            }?.range.location
        }
        // Drops what the grammar made of the tokens, so the old colors are
        // replaced, not layered under the new ones, then adds the new ones.
        func replace(_ targets: [(range: NSRange, name: String)]) {
            let extentStart = targets[0].range.location
            let extentEnd = targets.map { $0.range.location + $0.range.length }.max() ?? extentStart
            result.removeAll { span in
                span.range.location >= extentStart
                    && span.range.location + span.range.length <= extentEnd
                    && targets.contains { NSIntersectionRange($0.range, span.range).length > 0 }
            }
            for target in targets {
                result.append(
                    AgentCodeHighlightSpan(range: target.range, name: target.name, pattern: usingPatternOffset))
            }
        }
        for match in regex.matches(in: code, range: NSRange(location: 0, length: text.length)) {
            let awaitRange = match.range(at: 1)
            let usingRange = match.range(at: 2)
            let nameRange = match.range(at: 3)
            let start = match.range.location
            guard usingRange.location != NSNotFound, nameRange.location != NSNotFound else { continue }
            // Where a statement starts, or a `for` head. A block comment on
            // the same line (`/* c */ using x = 1`) is stepped over.
            var index = start
            while true {
                while index > 0, [0x20, 0x09].contains(units[index - 1]) { index -= 1 }
                guard index >= 2, units[index - 1] == 0x2F, units[index - 2] == 0x2A,
                    let opener = commentStart(containing: index - 1)
                else { break }
                index = opener
            }
            var atStatement = index == 0
            if index > 0, [0x0A, 0x0D, 0x3B, 0x7B, 0x7D, 0x3A].contains(units[index - 1]) {
                // newline, `;`, `{`, `}`, and `:` (`case 1: using x = 1`, a label)
                atStatement = true
            }
            // The last character before, past newlines too: a `for (` head
            // may break after the `(`, and JSX text follows a `>`.
            var before = index
            while before > 0, [0x20, 0x09, 0x0A, 0x0D].contains(units[before - 1]) { before -= 1 }
            var inForHead = false
            if before > 0, units[before - 1] == 0x28 { // `(`
                let from = max(0, before - 64)
                let head = text.substring(with: NSRange(location: from, length: before - from))
                inForHead = forHead.firstMatch(
                    in: head, range: NSRange(location: 0, length: (head as NSString).length)) != nil
                if inForHead { atStatement = true }
            }
            guard atStatement else { continue }
            // After `=>` the line is an arrow's expression body, which a cell
            // leaves plain. After another `>` in JSX it is JSX text.
            if before > 0, units[before - 1] == 0x3E {
                let arrow = before >= 2 && units[before - 2] == 0x3D
                if arrow || jsx { continue }
            }
            let follower = text.substring(with: match.range(at: 4))
            // `of` / `in` end a declaration only in a `for` head.
            if follower != "=", follower != ":", !inForHead { continue }
            if inNonCode(usingRange.location) { continue }

            // Where the initializer starts: after the `=`, or after a type
            // annotation's.
            var initializer: Int?
            let followerEnd = match.range(at: 4).location + match.range(at: 4).length
            switch follower {
            case "=": initializer = followerEnd
            case ":": initializer = annotationEnd(units, from: followerEnd).map { $0 + 1 }
            default: break
            }
            if follower == "=" || follower == ":", initializer == nil { continue }

            var targets: [(range: NSRange, name: String)] = [(usingRange, "keyword"), (nameRange, "definition")]
            if awaitRange.location != NSNotFound { targets.insert((awaitRange, "keyword"), at: 0) }
            if let initializer {
                for range in furtherDeclarators(units, from: initializer) where !inNonCode(range.location) {
                    targets.append((range, "definition"))
                }
            }
            replace(targets)
        }
        return result
    }

    private static func isNameUnit(_ unit: UInt16) -> Bool {
        unit == 0x5F || unit == 0x24 || (0x30...0x39).contains(unit) || (0x41...0x5A).contains(unit)
            || (0x61...0x7A).contains(unit) || unit > 0x7F
    }

    /// The index just past a string, template or comment that starts at
    /// `index`, or nil when one doesn't start there.
    private static func skipLiteral(_ units: [UInt16], at index: Int) -> Int? {
        let unit = units[index]
        if unit == 0x27 || unit == 0x22 || unit == 0x60 { // `'`, `"`, `` ` ``
            var i = index + 1
            while i < units.count, units[i] != unit {
                if units[i] == 0x5C { i += 1 } // backslash
                else if units[i] == 0x0A, unit != 0x60 { return i }
                i += 1
            }
            return min(i + 1, units.count)
        }
        if unit == 0x2F, index + 1 < units.count { // `/`
            if units[index + 1] == 0x2F {
                var i = index + 2
                while i < units.count, units[i] != 0x0A { i += 1 }
                return i
            }
            if units[index + 1] == 0x2A {
                var i = index + 2
                while i + 1 < units.count, !(units[i] == 0x2A && units[i + 1] == 0x2F) { i += 1 }
                return min(i + 2, units.count)
            }
        }
        return nil
    }

    /// The index of the `=` that ends a type annotation starting at `from`:
    /// the first `=` outside brackets (`()`, `[]`, `{}` and `<>`, so
    /// `() => T`, `Map<A, B>` and `{a: B}` don't end it), not part of `=>`,
    /// `==` or an operator like `>=`. Nil at a `;`, a newline or a closing
    /// bracket with no opener, which is a declaration with no initializer.
    private static func annotationEnd(_ units: [UInt16], from: Int) -> Int? {
        var depth = 0
        var i = from
        while i < units.count {
            if let next = skipLiteral(units, at: i) {
                i = next
                continue
            }
            switch units[i] {
            case 0x28, 0x5B, 0x7B, 0x3C: depth += 1 // ( [ { <
            case 0x29, 0x5D, 0x7D: // ) ] }
                if depth == 0 { return nil }
                depth -= 1
            case 0x3E: // `>`, not an arrow's
                if depth > 0 { depth -= 1 }
            case 0x3B, 0x0A, 0x0D: // `;` and newlines end it at the top level
                if depth == 0 { return nil }
            case 0x3D: // `=`
                let next: UInt16 = i + 1 < units.count ? units[i + 1] : 0
                if next == 0x3E { i += 1 } // `=>`
                else if next == 0x3D { i += 1 } // `==`
                else if depth == 0 { return i }
            default: break
            }
            i += 1
        }
        return nil
    }

    /// The names of the declarators after the first, in the initializer that
    /// starts at `from`: each follows a `,` at the top level of brackets and
    /// is followed by `=` or a type annotation and then `=`. Stops at the
    /// `;` or the unbracketed newline (one after a `,` continues) that ends
    /// the declaration, or a closing bracket with no opener.
    private static func furtherDeclarators(_ units: [UInt16], from: Int) -> [NSRange] {
        var names: [NSRange] = []
        var depth = 0
        var last: UInt16 = 0
        var i = from
        while i < units.count {
            if let next = skipLiteral(units, at: i) {
                last = units[i] == 0x2F ? last : 0x22
                i = next
                continue
            }
            let unit = units[i]
            switch unit {
            case 0x28, 0x5B, 0x7B: depth += 1
            case 0x29, 0x5D, 0x7D:
                if depth == 0 { return names }
                depth -= 1
            case 0x3B:
                if depth == 0 { return names }
            case 0x0A, 0x0D:
                if depth == 0, last != 0x2C { return names }
            case 0x2C where depth == 0: // `,`
                var j = i + 1
                while j < units.count, [0x20, 0x09, 0x0A, 0x0D].contains(units[j]) { j += 1 }
                let nameStart = j
                while j < units.count, isNameUnit(units[j]) { j += 1 }
                let nameEnd = j
                if nameEnd > nameStart, !(0x30...0x39).contains(units[nameStart]) {
                    while j < units.count, [0x20, 0x09].contains(units[j]) { j += 1 }
                    if j < units.count {
                        let next: UInt16 = j + 1 < units.count ? units[j + 1] : 0
                        var isDeclarator = false
                        if units[j] == 0x3D, next != 0x3D, next != 0x3E {
                            isDeclarator = true
                        } else if units[j] == 0x3A, annotationEnd(units, from: j + 1) != nil {
                            isDeclarator = true
                        }
                        if isDeclarator {
                            names.append(NSRange(location: nameStart, length: nameEnd - nameStart))
                            last = units[nameEnd - 1]
                            i = nameEnd
                            continue
                        }
                    }
                }
            default: break
            }
            if ![0x20, 0x09, 0x0A, 0x0D].contains(unit) { last = unit }
            i += 1
        }
        return names
    }

    /// The pattern index of the `using` spans: after the highlights'
    /// patterns and the second query's.
    private static let usingPatternOffset = 2_000

    /// The parent's field (`name`, `parameter`, `pattern` or `key`) that
    /// `node` fills, if any: enough to tell a declaration's name from its
    /// value.
    private static func field(of node: Node) -> String? {
        guard let parent = node.parent else { return nil }
        return ["name", "parameter", "pattern", "key"].first { fills(node, $0, of: parent) }
    }

    /// Captures a bound name can carry: identifiers, and the builtin
    /// functions and variables (`require`, `console`) a cell colors as
    /// definitions when they are declared.
    static func bindable(_ name: String) -> Bool {
        if name == "function.builtin" || name == "variable.builtin" { return true }
        let head = name.split(separator: ".").first.map(String.init) ?? name
        return identifierHeads.contains(head) && name != "constant.builtin"
    }

    /// Whether `node` fills `field` of `parent`.
    private static func fills(_ node: Node, _ field: String, of parent: Node) -> Bool {
        guard let child = parent.child(byFieldName: field) else { return false }
        return child.range == node.range
    }

    /// Whether the identifier `node` is a name a cell colors as a definition.
    /// Lezer tags every name inside an object or array pattern that way,
    /// wherever the pattern sits: a declaration, a parameter, a `for` head or
    /// an assignment (`[m, n] = [n, m]`, `({a} = o)`). So a name reached
    /// through `object_pattern`, `array_pattern` or `rest_pattern` (by the
    /// value side of `a: b` and the left side of a default) is a binding. A
    /// bare identifier is one only as a declarator's name, a parameter (with
    /// or without a default), a `catch` or single arrow parameter, or the
    /// left of a `for ... of` / `in` that declares (`const`/`let`/`var`);
    /// `x = 1` and `for (k of ks)` stay plain. An import binds its local
    /// name: the default (`import a`), the namespace (`* as c`), and a named
    /// import's alias, or its name when it has none (`{a as b}` binds `b`,
    /// `{c}` binds `c`); `a` in `{a as b}` stays plain, as in a cell.
    /// TypeScript's `import x = require('y')` and `import y = A.B` bind `x`
    /// and `y`.
    static func isBinding(_ node: Node) -> Bool {
        var current = node
        var inPattern = false
        while let parent = current.parent {
            guard let type = parent.nodeType else { return false }
            switch type {
            case "object_pattern", "array_pattern", "rest_pattern":
                inPattern = true
            case "pair_pattern":
                guard fills(current, "value", of: parent) else { return false }
            case "assignment_pattern", "object_assignment_pattern":
                guard fills(current, "left", of: parent) else { return false }
            default:
                if inPattern { return true }
                switch type {
                case "variable_declarator":
                    return fills(current, "name", of: parent)
                case "formal_parameters":
                    return true
                case "required_parameter", "optional_parameter":
                    return fills(current, "pattern", of: parent)
                case "for_in_statement":
                    return parent.child(byFieldName: "kind") != nil && fills(current, "left", of: parent)
                case "catch_clause", "arrow_function":
                    return fills(current, "parameter", of: parent)
                case "import_clause", "namespace_import":
                    return true
                case "import_specifier":
                    if parent.child(byFieldName: "alias") != nil {
                        return fills(current, "alias", of: parent)
                    }
                    return fills(current, "name", of: parent)
                case "import_require_clause", "import_alias":
                    // TypeScript's `import x = require('y')` and `import y = A.B`
                    // bind their first name; `A` in `= A` is a read.
                    return parent.namedChild(at: 0)?.range == current.range
                default:
                    return false
                }
            }
            current = parent
        }
        return false
    }

    private static let callTypes: Set<String> = ["call", "call_expression", "new_expression"]
    /// Declarations whose `name` a cell colors as a definition
    /// (`t.definition(t.name)`).
    private static let declarationTypes: Set<String> = [
        "variable_declarator", "class_declaration", "abstract_class_declaration", "class",
        "interface_declaration", "type_alias_declaration", "enum_declaration", "class_definition",
        // `function* gen() {}` and `const g = function* gen() {}`: the
        // queries say `@variable` there, where a plain function's name is
        // `@function`.
        "generator_function_declaration", "generator_function",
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
    /// - Destructured and other bindings (`const {d, a: b, ...r} = o`,
    ///   `let [e, f = 1] = xs`, `for (const k of ks)`, `function g(x = 1,
    ///   {y})`, `catch ({w})`) are definitions too, when `binding` says the
    ///   identifier is one (`isBinding`). Like a cell, that includes every
    ///   name in a pattern, assignments too (`[m, n] = [n, m]`, `({a} = o)`);
    ///   the `a` in `a: b` stays a property, and a bare `x = 1` or
    ///   `for (k of ks)` binds nothing. Imports bind their local names
    ///   (`import a`, `* as c`, `{a as b}`'s `b`, `{c}`).
    /// - A generator's name (`function* gen() {}`) is a definition, like a
    ///   plain function's.
    /// - A method's name (`bar` in `class Foo { bar() {} }` or `{ bar() {} }`,
    ///   an object key holding a function, `{ bar: () => 1 }`, and a member
    ///   assignment, `o.foo = () => 1`) is `property`, the property color a
    ///   cell gives it. `f = () => 1` assigns a plain `variable`.
    /// - `null` and `None` are keyword-colored and bold in a cell, like
    ///   booleans; `undefined` is plain; `super` is an atom.
    static func refinedName(
        _ name: String,
        parentType: String?,
        grandparentType: String?,
        field: String? = nil,
        binding: Bool = false,
        text: String
    ) -> String {
        let head = name.split(separator: ".").first.map(String.init) ?? name
        // A name bound through a destructuring pattern, a `for` declaration
        // or a default-value parameter (see `isBinding`). TypeScript's `this`
        // parameter (`function f(this: Window)`) fills a parameter's pattern
        // too, but a cell colors it as `this` (variable-2), not a definition.
        if binding, bindable(name), text != "this", text != "super" { return "definition" }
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
            // A method's name (`bar() {}`, `{ bar: () => 1 }`) is a property
            // name in a cell, not a definition. Python's `def` is not a
            // `method_definition` and stays a definition.
            if name == "function.method",
               (parentType == "method_definition" && field == "name") || (parentType == "pair" && field == "key") {
                return "property"
            }
            if let parentType, callTypes.contains(parentType) { return "function.call" }
            // `f = () => 1` assigns a plain variable, which a cell leaves
            // uncolored like any other use of a name.
            if name == "function", parentType == "assignment_expression" { return "variable" }
            if let parentType, memberTypes.contains(parentType),
               let grandparentType, callTypes.contains(grandparentType) {
                return "method.call"
            }
            // `o.foo = () => 1` and `Foo.prototype.bar = function () {}`
            // set a property.
            if name == "function.method", parentType == "member_expression",
               grandparentType == "assignment_expression" {
                return "property"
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
