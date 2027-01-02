import Foundation
import SwiftTreeSitter
import TreeSitterCSS
import TreeSitterHTML

/// HTML, CSS and SQL written inside code in the agent's replies (#1536): the
/// same text the notebook highlights (`apps/web/src/lib/embedded-languages.ts`,
/// whose rules this follows), drawn with tree-sitter here.
///
/// The host code is parsed as usual. The text a rule takes out of it (string
/// content without its holes) is put together into a string of its own, parsed
/// as its language, and its colors are mapped back. The host's colors on that
/// text are removed, so what the embedded language doesn't color stays plain.
/// All offsets are UTF-16 code units.
enum AgentEmbeddedCode {
    enum Language {
        case html, css, javascript, typescript, tsx, json, sql
    }

    /// Above this many ranges a string stays a string, as on the web.
    static let maxRanges = 2500
    /// The most text that closes what is open at the end of a reply.
    static let maxClosers = 64

    /// A range of the host's text that is embedded text. With `standIn`, its
    /// last unit is a hole's first, which the embedded parser reads as `x`.
    struct Piece: Equatable {
        var from: Int
        var to: Int
        var standIn = false
    }

    private struct Embedding {
        let language: Language
        let pieces: [Piece]
    }

    /// The holes of one string, cut from the span that colors the string.
    private struct Holes {
        let string: NSRange
        let holes: [NSRange]
    }

    // MARK: - The host

    /// `spans` with what `code` embeds colored as its own language. `parse`
    /// gives a piece of code's spans and tree.
    static func embed(
        into spans: [AgentCodeHighlightSpan],
        code: String,
        tree: MutableTree,
        language: TextLanguage,
        parse: (String) -> (spans: [AgentCodeHighlightSpan], tree: MutableTree)?
    ) -> [AgentCodeHighlightSpan] {
        let python = language == .python
        guard python || language == .javascript || language == .typescript || language == .tsx,
              // Nothing is embedded without one of these.
              ["html", "css", "sql", "HTML", "%%"].contains(where: code.contains),
              let hostRoot = tree.rootNode
        else { return spans }
        let units = Array(code.utf16)
        var spans = spans
        var parsed = (root: hostRoot, units: units)
        // A string still open where the code ends (a reply being written) is
        // an error to tree-sitter, where the web takes its text to the end. So
        // close what is open, parse that, and keep what is within the code.
        if hostRoot.hasError {
            let closers = closers(units, python: python)
            // Not for text left open many levels deep, whose second parse
            // takes seconds, and a reply is parsed again for each chunk.
            if !closers.isEmpty, closers.utf16.count <= maxClosers,
               let closed = parse(code + closers), let root = closed.tree.rootNode {
                let closedUnits = Array((code + closers).utf16)
                func count(_ embeddings: [Embedding]) -> Int { embeddings.reduce(0) { $0 + $1.pieces.count } }
                // Only for what closing them finds.
                if count(embeddings(root, units: closedUnits, python: python).found)
                    > count(embeddings(hostRoot, units: units, python: python).found) {
                    spans = closed.spans.compactMap { span in
                        let end = min(span.range.location + span.range.length, units.count)
                        guard end > span.range.location else { return nil }
                        return AgentCodeHighlightSpan(
                            range: NSRange(location: span.range.location, length: end - span.range.location),
                            name: span.name, pattern: span.pattern)
                    }
                    parsed = (root, closedUnits)
                }
            }
        }
        let (found, holes) = embeddings(parsed.root, units: parsed.units, python: python)
        guard !found.isEmpty else { return spans }

        var cut: [NSRange] = []
        var added: [AgentCodeHighlightSpan] = []
        for embedding in found {
            var text: [UInt16] = []
            var map: [Int?] = []
            for piece in embedding.pieces {
                let to = min(piece.to, units.count)
                guard to > piece.from else { continue }
                let standIn = piece.standIn && piece.to <= units.count
                for unit in piece.from..<to {
                    let isStandIn = standIn && unit == to - 1
                    text.append(isStandIn ? 0x78 : units[unit]) // `x`
                    map.append(isStandIn ? nil : unit)
                }
                let end = standIn ? to - 1 : to
                if end > piece.from { cut.append(NSRange(location: piece.from, length: end - piece.from)) }
            }
            for span in embedded(String(decoding: text, as: UTF16.self), embedding.language) {
                // One host span for each unbroken stretch of the run.
                var start: Int?
                var last = 0
                func close() {
                    guard let from = start else { return }
                    added.append(AgentCodeHighlightSpan(
                        range: NSRange(location: from, length: last + 1 - from), name: span.name))
                    start = nil
                }
                for unit in span.range.location..<(span.range.location + span.range.length) {
                    guard let host = map[unit] else { close(); continue }
                    if start != nil, host != last + 1 { close() }
                    if start == nil { start = host }
                    last = host
                }
                close()
            }
        }
        cut.sort { $0.location < $1.location }
        var holesByStart: [Int: Holes] = [:]
        for hole in holes { holesByStart[hole.string.location] = hole }

        var result: [AgentCodeHighlightSpan] = []
        for span in spans {
            var ranges = subtract(cut, from: span.range)
            // A string still open ends past the code, where its span is cut.
            if let hole = holesByStart[span.range.location],
               min(hole.string.location + hole.string.length, units.count) - span.range.location == span.range.length,
               span.name.split(separator: ".").first == "string" {
                ranges = ranges.flatMap { subtract(hole.holes, from: $0) }
            }
            for range in ranges {
                result.append(AgentCodeHighlightSpan(range: range, name: span.name, pattern: span.pattern))
            }
        }
        return result + added
    }

    /// `range` without `cuts`, which are sorted and don't overlap.
    private static func subtract(_ cuts: [NSRange], from range: NSRange) -> [NSRange] {
        var low = 0
        var high = cuts.count
        while low < high {
            let middle = (low + high) / 2
            if cuts[middle].location + cuts[middle].length <= range.location { low = middle + 1 } else { high = middle }
        }
        var result: [NSRange] = []
        var start = range.location
        let end = range.location + range.length
        while low < cuts.count, cuts[low].location < end {
            if cuts[low].location > start {
                result.append(NSRange(location: start, length: cuts[low].location - start))
            }
            start = max(start, cuts[low].location + cuts[low].length)
            low += 1
        }
        if start < end { result.append(NSRange(location: start, length: end - start)) }
        return result
    }

    // MARK: - The rules

    private static let tags: [String: Language] = ["sql": .sql, "html": .html, "css": .css]
    private static let calls: [String: Language] = ["HTML": .html, "html": .html, "css": .css]
    private static let magics: [String: Language] = [
        "html": .html, "HTML": .html, "javascript": .javascript, "js": .javascript, "css": .css, "sql": .sql,
    ]
    private static let magicLine = try? NSRegularExpression(
        pattern: #"^(?:[ \t]*\r?\n)*%%([A-Za-z0-9_]+)(?=[ \t\r\n])[^\n]*\n"#)

    private static func embeddings(
        _ root: Node, units: [UInt16], python: Bool
    ) -> (found: [Embedding], holes: [Holes]) {
        // A `%%html` cell's body is all HTML: nothing in it is looked at.
        if python, let regex = magicLine {
            let head = String(decoding: units.prefix(1000), as: UTF16.self)
            if let match = regex.firstMatch(in: head, range: NSRange(location: 0, length: (head as NSString).length)),
               let language = magics[(head as NSString).substring(with: match.range(at: 1))] {
                // From the newline that ends the line, as on the web.
                let from = match.range.length - 1
                return ([Embedding(language: language, pieces: [Piece(from: from, to: units.count)])], [])
            }
        }

        var nodes: [Node] = []
        var commentStarts: [Int: Int] = [:]
        let wanted = python ? "call" : "template_string"
        let cursor = root.treeCursor
        var walking = true
        while walking {
            if let node = cursor.currentNode {
                if node.nodeType == wanted { nodes.append(node) }
                if node.nodeType == "comment" { commentStarts[node.range.location + node.range.length] = node.range.location }
            }
            if cursor.goToFirstChild() { continue }
            while !cursor.gotoNextSibling() {
                if !cursor.gotoParent() {
                    walking = false
                    break
                }
            }
        }

        var found: [Embedding] = []
        var holes: [Holes] = []
        var openers: [Int: Int]?
        func add(_ language: Language, _ strings: [(pieces: [Piece], holes: Holes)]) {
            let pieces = strings.flatMap(\.pieces).filter { $0.to > $0.from }
            guard !pieces.isEmpty, pieces.count <= maxRanges else { return }
            found.append(Embedding(language: language, pieces: pieces))
            holes.append(contentsOf: strings.map(\.holes))
        }
        for node in nodes {
            if python {
                guard let (language, parts) = pythonCall(node, units: units) else { continue }
                add(language, parts.compactMap { pythonText($0, units: units) })
            } else if let language = templateLanguage(
                node, units: units, commentStarts: commentStarts, openers: &openers) {
                add(language, [templateText(node, language, units: units)])
            }
        }
        return (found, holes)
    }

    private static func text(_ range: NSRange, _ units: [UInt16]) -> String {
        String(decoding: units[range.location..<(range.location + range.length)], as: UTF16.self)
    }

    private static func children(_ node: Node) -> [Node] {
        var result: [Node] = []
        let cursor = node.treeCursor
        guard cursor.goToFirstChild() else { return result }
        repeat {
            if let child = cursor.currentNode { result.append(child) }
        } while cursor.gotoNextSibling()
        return result
    }

    private static func firstArgument(_ arguments: Node) -> Node? {
        let cursor = arguments.treeCursor
        guard cursor.goToFirstChild() else { return nil }
        repeat {
            if let child = cursor.currentNode, child.isNamed, child.nodeType != "comment" { return child }
        } while cursor.gotoNextSibling()
        return nil
    }

    private static func isSpace(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D
    }

    private static func isName(_ unit: UInt16) -> Bool {
        unit == 0x5F || unit == 0x24 || (0x30...0x39).contains(unit) || (0x41...0x5A).contains(unit)
            || (0x61...0x7A).contains(unit) || unit > 0x7F
    }

    /// The language of a template: tagged `sql`, `html` or `css` (`a.b.sql`,
    /// `sql<Row>`), or passed first to `….sql.query(…)`.
    private static func templateLanguage(
        _ node: Node, units: [UInt16], commentStarts: [Int: Int], openers: inout [Int: Int]?
    ) -> Language? {
        if let arguments = node.parent, arguments.nodeType == "arguments" {
            if firstArgument(arguments)?.range == node.range {
                return isSQLQuery(arguments.parent, units: units) ? .sql : nil
            }
        }
        // The tag is read from the text before the template: tree-sitter
        // reads `sql<Row>`…`` as two comparisons, not a tagged template.
        var index = node.range.location
        func skipBack() {
            while index > 0 {
                if isSpace(units[index - 1]) {
                    index -= 1
                } else if let start = commentStarts[index] {
                    index = start
                } else {
                    break
                }
            }
        }
        skipBack()
        if index > 0, units[index - 1] == 0x3E { // `>`, a type argument's
            let matched = openers ?? typeOpeners(units)
            openers = matched
            guard let opener = matched[index - 1] else { return nil }
            index = opener
            skipBack()
        }
        let end = index
        while index > 0, isName(units[index - 1]) { index -= 1 }
        guard end > index, index == 0 || units[index - 1] != 0x23 else { return nil } // not `#sql`
        return tags[text(NSRange(location: index, length: end - index), units)]
    }

    /// Where each `>` was opened, an arrow's aside: one pass for all the
    /// templates, however long a type argument is.
    private static func typeOpeners(_ units: [UInt16]) -> [Int: Int] {
        var open: [Int] = []
        var result: [Int: Int] = [:]
        for (index, unit) in units.enumerated() {
            if unit == 0x3C {
                open.append(index)
            } else if unit == 0x3E, index == 0 || units[index - 1] != 0x3D, let start = open.popLast() {
                result[index] = start
            }
        }
        return result
    }

    private static func isSQLQuery(_ call: Node?, units: [UInt16]) -> Bool {
        guard let call, call.nodeType == "call_expression",
              var method = call.child(byFieldName: "function")
        else { return false }
        // With type arguments, `await x.sql.query<Row>(…)` calls `await x.sql.query`.
        while ["await_expression", "unary_expression"].contains(method.nodeType),
              let inner = children(method).last {
            method = inner
        }
        guard method.nodeType == "member_expression",
              let name = method.child(byFieldName: "property"), text(name.range, units) == "query",
              var object = method.child(byFieldName: "object")
        else { return false }
        if object.nodeType == "member_expression", let property = object.child(byFieldName: "property") {
            object = property
        }
        guard object.nodeType == "identifier" || object.nodeType == "property_identifier" else { return false }
        return text(object.range, units) == "sql"
    }

    /// The language of a Python call's first argument, and its strings.
    private static func pythonCall(_ call: Node, units: [UInt16]) -> (Language, [Node])? {
        guard let function = call.child(byFieldName: "function") else { return nil }
        let isMethod = function.nodeType == "attribute"
        guard let last = isMethod ? function.child(byFieldName: "attribute") : function,
              last.nodeType == "identifier"
        else { return nil }
        let name = text(last.range, units)
        // A `css` method is a selector's (`response.css("div.a")`).
        guard let language = calls[name], !(name == "css" && isMethod),
              let arguments = call.child(byFieldName: "arguments"), arguments.nodeType == "argument_list",
              let first = firstArgument(arguments)
        else { return nil }
        let parts = first.nodeType == "concatenated_string" ? children(first) : [first]
        return (language, parts.filter { $0.nodeType == "string" })
    }

    // MARK: - A string's content

    private static func templateText(_ node: Node, _ language: Language, units: [UInt16]) -> (pieces: [Piece], holes: Holes) {
        let end = node.range.location + node.range.length
        let parts = children(node)
        let closed = parts.count > 1 && parts.last?.nodeType == "`" && !(parts.last?.isMissing ?? true)
        return content(
            node, from: node.range.location + 1, to: closed ? end - 1 : end,
            holes: parts.filter { $0.nodeType == "template_substitution" },
            // SQL has no structure a missing name would break.
            standIns: language != .sql, units: units
        ) { unit, next in
            // `\x`: the backslash is left out where the escape stands for its
            // second character.
            guard unit == 0x5C else { return (false, 1) }
            return ([0x5C, 0x27, 0x22, 0x60, 0x24, 0x0D, 0x0A].contains(next), 2)
        }
    }

    private static func pythonText(_ node: Node, units: [UInt16]) -> (pieces: [Piece], holes: Holes)? {
        let parts = children(node)
        guard let start = parts.first, start.nodeType == "string_start" else { return nil }
        let opening = text(start.range, units)
        let quote = opening.drop { $0.isLetter }
        let prefix = opening.prefix { $0.isLetter }.lowercased()
        // The grammar reads a t-string's `t` as a name of its own, so one is
        // never a call's string here.
        guard !quote.isEmpty else { return nil }
        let raw = prefix.contains("r")
        let format = prefix.contains("f")
        let end = node.range.location + node.range.length
        let closed = parts.last?.nodeType == "string_end" && !(parts.last?.isMissing ?? true)
        return content(
            node, from: node.range.location + start.range.length, to: closed ? end - quote.utf16.count : end,
            holes: parts.filter { $0.nodeType == "interpolation" }, standIns: true, units: units
        ) { unit, next in
            // The web's `pythonEscapes`: the first unit of an escaped quote,
            // backslash or line end, and of a doubled brace, is left out.
            if format, unit == 0x7B || unit == 0x7D, next == 0x7B || next == 0x7D { return (true, 2) }
            guard !raw, unit == 0x5C else { return (false, 1) }
            if [0x5C, 0x27, 0x22, 0x0D, 0x0A].contains(next) { return (true, 2) }
            return (false, 2)
        }
    }

    /// The pieces of a string's content, `from` to `to`, without its holes.
    /// `escape` says, of a unit and the one after it, whether the first is
    /// left out, and how far the two are read.
    private static func content(
        _ node: Node, from: Int, to: Int, holes: [Node], standIns: Bool, units: [UInt16],
        escape: (UInt16, UInt16) -> (skip: Bool, length: Int)
    ) -> (pieces: [Piece], holes: Holes) {
        var pieces: [Piece] = []
        func add(_ a: Int, _ b: Int) {
            if b > a { pieces.append(Piece(from: a, to: b)) }
        }
        func literal(_ a: Int, _ b: Int) {
            var start = a
            var index = a
            while index < b {
                let next: UInt16 = index + 1 < b ? units[index + 1] : 0
                let (skip, length) = escape(units[index], next)
                if skip {
                    add(start, index)
                    start = index + 1
                }
                index += length
            }
            add(start, b)
        }
        var start = from
        var ranges: [NSRange] = []
        for hole in holes {
            let holeStart = hole.range.location
            let holeEnd = holeStart + hole.range.length
            ranges.append(hole.range)
            literal(start, holeStart)
            start = holeEnd
            if !standIns || isAlone(units, hole: hole.range, from: from, to: to) { continue }
            if let last = pieces.indices.last, pieces[last].to == holeStart {
                pieces[last].to += 1
                pieces[last].standIn = true
            } else {
                pieces.append(Piece(from: holeStart, to: holeStart + 1, standIn: true))
            }
        }
        literal(start, to)
        return (pieces, Holes(string: node.range, holes: ranges))
    }

    /// Whether the hole stands where a whole declaration would, as a CSS mixin
    /// does: alone on its line, and nothing around it says it is a value or a
    /// selector.
    private static func isAlone(_ units: [UInt16], hole: NSRange, from: Int, to: Int) -> Bool {
        let end = hole.location + hole.length
        let lower = max(from, hole.location - 200)
        let upper = max(end, min(to, end + 200))
        func blank(_ unit: UInt16) -> Bool { unit == 0x20 || unit == 0x09 }
        var index = hole.location
        while index > lower, blank(units[index - 1]) { index -= 1 }
        guard index == lower || units[index - 1] == 0x0A else { return false }
        while index > lower, isSpace(units[index - 1]) { index -= 1 }
        if index > lower, [0x3A, 0x2C, 0x3D].contains(units[index - 1]) { return false } // : , =
        var after = end
        while after < upper, blank(units[after]) { after += 1 }
        if after < upper, units[after] != 0x0A, !(units[after] == 0x0D && after + 1 < upper && units[after + 1] == 0x0A) {
            return false
        }
        var next = end
        while next < upper, isSpace(units[next]) { next += 1 }
        return !(next < upper && (units[next] == 0x7B || units[next] == 0x2C)) // { ,
    }

    // MARK: - What is still open at the end

    /// The JavaScript keywords an expression follows, so a `/` after one
    /// starts a regex.
    private static let beforeRegex: Set<String> = [
        "return", "typeof", "case", "in", "of", "instanceof", "delete", "void", "new", "do", "else", "throw",
        "await", "yield", "default", "extends",
    ]

    /// The text that closes the strings, templates, holes and brackets left
    /// open where `units` ends; empty when nothing is open.
    static func closers(_ units: [UInt16], python: Bool) -> String {
        /// What is open: a string by its quote, or a bracket by what closes it.
        enum Open {
            case string(quote: UInt16, count: Int, holes: Bool)
            case bracket(UInt16, hole: Bool)
        }
        var stack: [Open] = []
        var index = 0
        var escaped = false
        var significant: UInt16 = 0
        // The last word read, and what was significant before it.
        var word = 0..<0
        var beforeWord: UInt16 = 0
        func at(_ i: Int) -> UInt16 { i < units.count ? units[i] : 0 }
        /// Where the regex that starts at `start` has its closing `/`, or its
        /// line or the text ends first.
        func regexEnd(_ start: Int) -> Int {
            var end = start + 1
            var inClass = false
            while end < units.count, units[end] != 0x0A, inClass || units[end] != 0x2F {
                if units[end] == 0x5C { end += 1 }
                else if units[end] == 0x5B { inClass = true }
                else if units[end] == 0x5D { inClass = false }
                end += 1
            }
            return end
        }
        /// Whether that is a `/` of its own, not a tag's (`</p>`, `<br/>`).
        func closes(_ start: Int) -> Bool {
            let end = regexEnd(start)
            return at(end) == 0x2F && units[end - 1] != 0x3C && at(end + 1) != 0x3E
        }
        while index < units.count {
            let unit = units[index]
            if case let .string(quote, count, holes)? = stack.last {
                if unit == 0x5C {
                    escaped = index + 1 >= units.count
                    index += 2
                } else if unit == quote, count == 1 || (at(index + 1) == quote && at(index + 2) == quote) {
                    stack.removeLast()
                    significant = quote
                    index += count
                } else if unit == 0x0A, count == 1, quote != 0x60 {
                    stack.removeLast()
                    index += 1
                } else if holes, !python, unit == 0x24, at(index + 1) == 0x7B {
                    stack.append(.bracket(0x7D, hole: true))
                    significant = 0x7B
                    index += 2
                } else if holes, python, unit == 0x7B {
                    if at(index + 1) == 0x7B {
                        index += 2
                    } else {
                        stack.append(.bracket(0x7D, hole: true))
                        index += 1
                    }
                } else {
                    index += 1
                }
                continue
            }
            if python, unit == 0x23 {
                while index < units.count, units[index] != 0x0A { index += 1 }
                continue
            }
            if !python, unit == 0x2F, at(index + 1) == 0x2F {
                while index < units.count, units[index] != 0x0A { index += 1 }
                continue
            }
            if !python, unit == 0x2F, at(index + 1) == 0x2A {
                index += 2
                while index < units.count, !(units[index] == 0x2A && at(index + 1) == 0x2F) { index += 1 }
                index += 2
                continue
            }
            // A regex literal, where a value can't have just ended, so that a
            // quote in it opens nothing.
            // Not in `</b>` or `/>`, which are JSX.
            if !python, unit == 0x2F, at(index + 1) != 0x3E, index == 0 || units[index - 1] != 0x3C,
               significant == 0 || "(,=:[!&|?{};+-*%<>~^".utf16.contains(significant)
               // Or after a keyword, which as a property's name (`a.in`) is a value.
               // It can be a name (`of / 2`) or JSX text too, so a `/` must close it.
               || isName(significant) && beforeWord != 0x2E && beforeWord != 0x23 // . #
               && beforeRegex.contains(String(decoding: units[word], as: UTF16.self))
               && closes(index) {
                index = regexEnd(index) + 1
                significant = 0x2F
                continue
            }
            switch unit {
            case 0x22, 0x27:
                let triple = python && at(index + 1) == unit && at(index + 2) == unit
                var letter = index
                while letter > 0, index - letter < 2, [0x66, 0x46, 0x72, 0x52, 0x62, 0x42].contains(units[letter - 1]) {
                    letter -= 1
                }
                let format = python && units[letter..<index].contains { $0 == 0x66 || $0 == 0x46 }
                stack.append(.string(quote: unit, count: triple ? 3 : 1, holes: format))
                index += triple ? 3 : 1
                continue
            case 0x60 where !python:
                stack.append(.string(quote: unit, count: 1, holes: true))
            case 0x28: stack.append(.bracket(0x29, hole: false))
            case 0x5B: stack.append(.bracket(0x5D, hole: false))
            case 0x7B: stack.append(.bracket(0x7D, hole: false))
            case 0x29, 0x5D, 0x7D:
                if case .bracket(unit, _)? = stack.last { stack.removeLast() }
            default: break
            }
            // A space past ASCII ends a word too.
            if !isSpace(unit), Unicode.Scalar(unit)?.properties.isWhitespace != true {
                if isName(unit) {
                    if word.upperBound == index {
                        word = word.lowerBound..<(index + 1)
                    } else {
                        word = index..<(index + 1)
                        beforeWord = significant
                    }
                }
                significant = unit
            }
            index += 1
        }
        var result: [UInt16] = []
        // A last lone backslash would escape the closing quote.
        if escaped { result.append(0x78) }
        for open in stack.reversed() {
            switch open {
            case let .string(quote, count, _):
                result.append(contentsOf: repeatElement(quote, count: count))
            case let .bracket(closer, hole):
                // An empty hole is not an expression.
                if hole { result.append(0x78) }
                result.append(closer)
            }
        }
        return String(decoding: result, as: UTF16.self)
    }

    // MARK: - The embedded languages

    /// The colored runs of `text`, which don't overlap.
    static func embedded(_ text: String, _ language: Language) -> [AgentCodeHighlightSpan] {
        guard !text.isEmpty else { return [] }
        switch language {
        case .sql:
            return AgentSQLHighlight.spans(text)
        case .javascript:
            return script(text, .javascript)
        case .typescript:
            return script(text, .typescript)
        case .tsx:
            return script(text, .tsx)
        case .json:
            // The web reads it as a JavaScript expression, keys as strings.
            let end = text.utf16.count
            return script("(" + text + ")", .javascript).compactMap { span in
                let from = max(0, span.range.location - 1)
                let to = min(end, span.range.location + span.range.length - 1)
                guard to > from else { return nil }
                return AgentCodeHighlightSpan(range: NSRange(location: from, length: to - from), name: span.name)
            }
        case .css:
            return css(text)
        case .html:
            return html(text)
        }
    }

    private static func script(_ text: String, _ language: TextLanguage) -> [AgentCodeHighlightSpan] {
        let spans = AgentCodeHighlighter.grammarSpans(text, language: language)?.spans ?? []
        // A name being read is uncolored on the web.
        return flatten(spans, text).filter { $0.name != "variable" }
    }

    /// Paints `spans` as the host's are painted and returns what shows.
    private static func flatten(_ spans: [AgentCodeHighlightSpan], _ code: String) -> [AgentCodeHighlightSpan] {
        let length = code.utf16.count
        let palette = NotebookSyntaxPalette.light(editorNumber: SidebarRGB(red: 0, green: 0, blue: 0))
        var painted = [String?](repeating: nil, count: length)
        for span in NotebookSyntaxPalette.sorted(spans) {
            let end = min(span.range.location + span.range.length, length)
            guard end > span.range.location, palette.rgb(forCapture: span.name, text: "") != nil else { continue }
            for unit in span.range.location..<end { painted[unit] = span.name }
        }
        var result: [AgentCodeHighlightSpan] = []
        var start = 0
        for unit in 0...length where unit == length || painted[unit] != painted[start] {
            if unit > start, let name = painted[start] {
                result.append(AgentCodeHighlightSpan(range: NSRange(location: start, length: unit - start), name: name))
            }
            start = unit
        }
        return result
    }

    // MARK: HTML and CSS

    private static let htmlGrammar = grammar(
        tree_sitter_html(),
        """
        (tag_name) @tag
        (erroneous_end_tag_name) @tag
        ["<" ">" "</" "/>"] @punctuation.bracket
        (doctype) @meta
        (attribute_name) @attribute
        "=" @operator
        (quoted_attribute_value) @string
        (attribute_value) @string
        "\\"" @string
        "'" @string
        (entity) @character
        (comment) @comment
        """)

    private static let cssGrammar = grammar(
        tree_sitter_css(),
        """
        (comment) @comment
        ["@media" "@import" "@charset" "@namespace" "@supports" "@keyframes"] @keyword
        (at_keyword) @keyword
        (from) @keyword
        (to) @keyword
        (keyword_query) @keyword
        (important) @keyword
        ["not" "only"] @keyword
        ["and" "or"] @operator
        (tag_name) @tag
        (universal_selector) @operator
        (nesting_selector) @operator
        (id_name) @label
        (id_selector "#" @label)
        (keyframes_name) @label
        (property_name) @property
        (feature_name) @property
        (attribute_name) @attribute
        (integer_value) @number
        (float_value) @number
        (unit) @keyword
        (function_name) @function.css
        (plain_value) @atom
        (string_value) @string
        ":" @punctuation
        ["[" "]" "{" "}"] @punctuation.bracket
        ["~" ">" "+" "-" "*" "/" "=" "^=" "|=" "~=" "$=" "*="] @operator
        """)

    private static func grammar(_ parser: OpaquePointer?, _ source: String) -> (Language: SwiftTreeSitter.Language, query: Query)? {
        guard let parser else { return nil }
        let language = SwiftTreeSitter.Language(parser)
        guard let query = try? Query(language: language, data: Data(source.utf8)) else { return nil }
        return (language, query)
    }

    private static func captures(
        _ text: String, _ grammar: (Language: SwiftTreeSitter.Language, query: Query)
    ) -> (captures: [(name: String, node: Node, range: NSRange, pattern: Int)], tree: MutableTree)? {
        let parser = Parser()
        guard (try? parser.setLanguage(grammar.Language)) != nil, let tree = parser.parse(text) else { return nil }
        var result: [(name: String, node: Node, range: NSRange, pattern: Int)] = []
        for match in grammar.query.execute(in: tree) {
            for capture in match.captures {
                guard let name = capture.name else { continue }
                result.append((name, capture.node, capture.range, match.patternIndex))
            }
        }
        return (result, tree)
    }

    private static let urlFunctions: Set<String> = ["url", "url-prefix", "domain", "regexp"]
    private static let numberParts = try? NSRegularExpression(pattern: #"([0-9]*\.?[0-9]+)([A-Za-z%]*)|(/)|([A-Za-z%]+)(?=/)"#)

    /// `text` as the grammar can read it: empty declarations and braces in
    /// strings blanked, and what is still open at the end closed. Nothing
    /// moves, and a string is colored whole.
    static func cssSource(_ text: String) -> String {
        var units = Array(text.utf16)
        var braces = 0
        var parens = 0
        var quote: UInt16 = 0
        var opened = 0
        var comment = false
        /// The last `{`, `;`, `}` or other unit outside comments and space.
        var last: UInt16 = 0
        /// Where a declaration that is a bare name so far begins.
        var bare: Int?
        func starts(_ unit: UInt16) -> Bool { unit == 0 || unit == 0x7B || unit == 0x3B || unit == 0x7D }
        var index = 0
        while index < units.count {
            let unit = units[index]
            let next: UInt16 = index + 1 < units.count ? units[index + 1] : 0
            if comment {
                if unit == 0x2A, next == 0x2F {
                    comment = false
                    index += 1
                }
            } else if quote != 0 {
                if unit == 0x5C {
                    index += 1
                } else if unit == quote {
                    quote = 0
                } else if unit == 0x0A {
                    // A quote with no partner on its line loses the grammar
                    // for all that follows.
                    units[opened] = 0x20
                    quote = 0
                } else if unit == 0x7B || unit == 0x7D {
                    // The grammar looks ahead for a `{` to tell a selector
                    // from a declaration, into strings too.
                    units[index] = 0x20
                }
            } else if unit == 0x2F, next == 0x2A {
                comment = true
                index += 1
            } else if !isSpace(unit) {
                func inWord(_ unit: UInt16) -> Bool { isName(unit) || unit == 0x2D }
                if unit == 0x3B, starts(last) || bare != nil {
                    // `;;`, and the `x;` a mixin reads as: errors to the
                    // grammar for the rest of the block.
                    units[index] = 0x20
                    if var at = bare {
                        while at < index, inWord(units[at]) {
                            units[at] = 0x20
                            at += 1
                        }
                        bare = nil
                    }
                } else {
                    if starts(last), inWord(unit) {
                        bare = index
                    } else if bare != nil, !inWord(unit) || isSpace(units[index - 1]) {
                        bare = nil
                    }
                    switch unit {
                    case 0x22, 0x27: (quote, opened) = (unit, index)
                    case 0x28: parens += 1
                    case 0x29: parens -= 1
                    case 0x7B: braces += 1
                    case 0x7D: braces -= 1
                    default: break
                    }
                    last = unit
                }
            }
            index += 1
        }
        var result = String(decoding: units, as: UTF16.self)
        if comment { result += "*/" }
        if quote != 0 { result += String(decoding: [quote], as: UTF16.self) }
        // Blocks left open would make errors of the rules before them.
        // No more than the host closes: a long row of `{` gains nothing by it.
        return result + String(repeating: ")", count: min(max(0, parens), maxClosers))
            + String(repeating: "}", count: min(max(0, braces), maxClosers))
    }

    /// CSS's spans. A `style` attribute is a list of declarations, which the
    /// grammar only takes inside a rule, so `inRule` parses it in one.
    private static func css(_ text: String, inRule: Bool = false) -> [AgentCodeHighlightSpan] {
        guard let cssGrammar else { return [] }
        let source = cssSource(inRule ? "x{" + text : text)
        guard let parsed = captures(source, cssGrammar) else { return [] }
        let string = source as NSString
        var spans: [AgentCodeHighlightSpan] = []
        for capture in parsed.captures {
            var name = capture.name
            let word = string.substring(with: capture.range)
            if name == "function.css" {
                // `url(…)` is an atom in a cell, `calc(…)` a keyword.
                name = urlFunctions.contains(word) ? "atom" : "keyword"
            }
            // The name after `::` is uncolored in a cell.
            if name == "tag", capture.node.previousSibling?.nodeType == "::" { continue }
            // A custom property's name is a plain variable in a cell.
            if name == "property" || name == "atom", word.hasPrefix("--") { continue }
            // `url(a.png)`'s content is a string in a cell.
            if name == "atom", let arguments = capture.node.parent, arguments.nodeType == "arguments",
               let function = arguments.previousSibling, urlFunctions.contains(string.substring(with: function.range)) {
                name = "string"
            }
            // The grammar reads the `px/1.5` of `12px/1.5` as one value.
            if name == "atom", word.contains("/"),
               ["integer_value", "float_value"].contains(capture.node.previousSibling?.nodeType),
               let numbers = numberParts {
                for match in numbers.matches(in: source, range: capture.range) {
                    for (group, name) in [(1, "number"), (2, "keyword"), (3, "operator"), (4, "keyword")]
                    where match.range(at: group).location != NSNotFound && match.range(at: group).length > 0 {
                        spans.append(AgentCodeHighlightSpan(range: match.range(at: group), name: name, pattern: capture.pattern))
                    }
                }
                continue
            }
            spans.append(AgentCodeHighlightSpan(range: capture.range, name: name, pattern: capture.pattern))
        }
        let offset = inRule ? 2 : 0
        let length = text.utf16.count
        return flatten(spans, source).compactMap { span in
            let from = max(0, span.range.location - offset)
            let to = min(length, span.range.location + span.range.length - offset)
            guard to > from else { return nil }
            return AgentCodeHighlightSpan(range: NSRange(location: from, length: to - from), name: span.name)
        }
    }

    /// The events `@codemirror/lang-html` reads as JavaScript.
    private static let events: Set<String> = Set(
        """
        beforeunload copy cut dragstart dragover dragleave dragenter dragend drag paste focus blur change click load \
        mousedown mouseenter mouseleave mouseup keydown keyup resize scroll unload
        """.split(separator: " ").map { "on" + $0 })

    private static func html(_ text: String) -> [AgentCodeHighlightSpan] {
        guard let htmlGrammar, let parsed = captures(text, htmlGrammar), let root = parsed.tree.rootNode
        else { return [] }
        let units = Array(text.utf16)
        // A doctype's `>` is the doctype's color, not an angle bracket's.
        let spans = parsed.captures.compactMap { capture -> AgentCodeHighlightSpan? in
            if capture.name == "punctuation.bracket", capture.node.parent?.nodeType == "doctype" { return nil }
            return AgentCodeHighlightSpan(range: capture.range, name: capture.name, pattern: capture.pattern)
        }
        var nested: [(range: NSRange, language: Language, inRule: Bool)] = []
        var comment: Int?
        var pending: [Node] = [root]
        while let node = pending.popLast() {
            let parts = children(node)
            pending.append(contentsOf: parts)
            // Siblings, so that a tag or attribute still being written (an
            // error to the grammar) is read like a whole one.
            var startTag: Node?
            var attribute: String?
            var equals = false
            for part in parts {
                switch part.nodeType {
                case "start_tag": startTag = part
                case "raw_text":
                    if let startTag, let language = rawLanguage(startTag, units: units) {
                        nested.append((part.range, language, false))
                    }
                case "attribute_name":
                    attribute = self.text(part.range, units)
                    equals = false
                case "=": equals = true
                case "attribute_value", "quoted_attribute_value":
                    if equals, let name = attribute, name == "style" || events.contains(name) {
                        var range = part.range
                        if part.nodeType == "quoted_attribute_value" {
                            guard let inner = children(part).first(where: { $0.nodeType == "attribute_value" })
                            else { break }
                            range = inner.range
                        }
                        nested.append((range, name == "style" ? .css : .javascript, name == "style"))
                    }
                    attribute = nil
                case "<!":
                    // A comment still being written.
                    let from = part.range.location
                    if from + 4 <= units.count, self.text(NSRange(location: from, length: 4), units) == "<!--" {
                        comment = min(comment ?? from, from)
                    }
                default: break
                }
            }
        }
        if let comment {
            nested.removeAll { $0.range.location >= comment }
        }
        nested = nested.filter { $0.range.length > 0 }.sorted { $0.range.location < $1.range.location }
        var cuts = nested.map(\.range)
        if let comment {
            cuts.append(NSRange(location: comment, length: units.count - comment))
        }
        var result = flatten(spans, text).flatMap { span in
            subtract(cuts, from: span.range).map { AgentCodeHighlightSpan(range: $0, name: span.name) }
        }
        for part in nested {
            let inner = self.text(part.range, units)
            let runs = part.language == .css ? css(inner, inRule: part.inRule) : embedded(inner, part.language)
            result.append(contentsOf: runs.map {
                AgentCodeHighlightSpan(
                    range: NSRange(location: $0.range.location + part.range.location, length: $0.range.length),
                    name: $0.name)
            })
        }
        if let comment {
            result.append(AgentCodeHighlightSpan(
                range: NSRange(location: comment, length: units.count - comment), name: "comment"))
        }
        return result
    }

    /// The language of a `<script>` or `<style>` by its start tag, as
    /// `@codemirror/lang-html` chooses it.
    private static func rawLanguage(_ startTag: Node, units: [UInt16]) -> Language? {
        var tag = ""
        var attributes: [String: String] = [:]
        for part in children(startTag) {
            if part.nodeType == "tag_name" { tag = text(part.range, units).lowercased() }
            guard part.nodeType == "attribute" else { continue }
            var name = ""
            var value = ""
            for piece in children(part) {
                switch piece.nodeType {
                case "attribute_name": name = text(piece.range, units)
                case "attribute_value": value = text(piece.range, units)
                case "quoted_attribute_value":
                    value = children(piece).first { $0.nodeType == "attribute_value" }.map { text($0.range, units) } ?? ""
                default: break
                }
            }
            attributes[name] = value
        }
        let type = attributes["type"] ?? ""
        func matches(_ pattern: String) -> Bool {
            type.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        if tag == "style" {
            let language = attributes["lang"] ?? ""
            guard language.isEmpty || language == "css",
                  type.isEmpty || matches(#"^(text/)?(x-)?(stylesheet|css)$"#)
            else { return nil }
            return .css
        }
        guard tag == "script" else { return nil }
        if type == "text/typescript" || attributes["lang"] == "ts" { return .typescript }
        if type == "text/babel" || type == "text/jsx" { return .javascript }
        if type == "text/typescript-jsx" { return .tsx }
        if matches(#"^(importmap|speculationrules|application/(.+\+)?json)$"#) { return .json }
        if type.isEmpty || matches(#"^(?:text|application)/(?:x-)?(?:java|ecma)script$|^module$"#) { return .javascript }
        return nil
    }
}
