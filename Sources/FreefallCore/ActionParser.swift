import CoreGraphics
import Foundation

/// Result of parsing one line of the model's reply.
public enum ParseResult: Equatable, Sendable {
    case action(Action)
    /// Not a command — natural language the model wrote anyway. Shown to the user as text.
    case prose(String)
    /// Looked like a command but could not be parsed. Reported back to the model.
    case invalid(line: String, reason: String)
}

/// Parses the Freefall action language, one command per line.
///
/// The parser is deliberately lenient: models sometimes add list markers, backticks,
/// curly quotes or unquoted strings, and those still parse. See `SystemPrompt` for the
/// grammar the model is taught.
public enum ActionParser {

    // MARK: Public API

    /// DeepSeek models sometimes wrap commands in their own tool-call markup ("DSML") instead of writing
    /// plain lines: `<｜DSML｜ invoke name="click #15</｜DSML｜ parameter>`. For such a line this returns
    /// the command inside `invoke name="…"`, or "" for the markup around it (`<｜DSML｜ calls>`, parameters,
    /// closing tags), which is skipped. nil for any other line. Recovered commands are parsed and
    /// risk-checked like any other line.
    static func toolCallMarkup(_ line: String) -> String? {
        guard line.contains("DSML"), line.contains("<") else { return nil }
        guard let start = line.range(of: "invoke name=\"") else { return "" }
        var payload = String(line[start.upperBound...])
        if let close = payload.range(of: "</") { payload = String(payload[..<close.lowerBound]) }
        payload = payload.trimmingCharacters(in: .whitespaces)
        while payload.hasSuffix(">") || payload.hasSuffix("/") { payload.removeLast() }
        // The attribute's own closing quote: drop it when it leaves the quotes unbalanced.
        if payload.hasSuffix("\""), payload.filter({ $0 == "\"" }).count % 2 == 1 { payload.removeLast() }
        payload = payload.trimmingCharacters(in: .whitespaces)
        // Never recurse into more markup.
        return payload.contains("DSML") ? "" : payload
    }

    /// Parses one line. Returns nil for blank lines, comments and code fences.
    public static func parse(line raw: String) -> ParseResult? {
        var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty || line.hasPrefix("```") || line.hasPrefix("//") || line == "#" || line.hasPrefix("# ") {
            return nil
        }
        // "- click #3", "* click #3", "1. click #3", "2) click #3"
        if let r = line.range(of: #"^(?:[-*•]\s+|\d{1,2}[.)]\s+)"#, options: .regularExpression) {
            line.removeSubrange(r)
        }
        // **click #3**
        if line.count > 4, line.hasPrefix("**"), line.hasSuffix("**") {
            line = String(line.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        // `click #3`
        if line.count >= 2, line.hasPrefix("`"), line.hasSuffix("`") {
            line = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard !line.isEmpty else { return nil }
        if let markup = toolCallMarkup(line) {
            return markup.isEmpty ? nil : parse(line: markup)
        }

        let tokens = tokenize(line)
        guard let first = tokens.first else { return nil }
        var command = first.text.lowercased()
        // "click:", "done." and "Done!" are still commands.
        while command.count > 1, let last = command.last, ":.!".contains(last) { command.removeLast() }
        let args = Array(tokens.dropFirst())
        var cursor = ArgCursor(line: line, tokens: args)

        switch command {
        case "click", "tap", "leftclick", "left-click", "left_click":
            return parseClick(&cursor, line: line, count: 1, button: .left)
        case "doubleclick", "double-click", "double_click", "dblclick":
            return parseClick(&cursor, line: line, count: 2, button: .left)
        case "tripleclick", "triple-click", "triple_click":
            return parseClick(&cursor, line: line, count: 3, button: .left)
        case "rightclick", "right-click", "right_click", "contextclick":
            return parseClick(&cursor, line: line, count: 1, button: .right)
        case "middleclick", "middle-click":
            return parseClick(&cursor, line: line, count: 1, button: .middle)

        case "move", "hover", "mouse", "moveto", "mouseto":
            guard let t = cursor.target() else { return .invalid(line: line, reason: "move needs a target like #12 or 640,400") }
            return .action(.move(t))

        case "drag", "dragto":
            guard let a = cursor.target() else { return .invalid(line: line, reason: "drag needs two targets: drag #3 #9") }
            cursor.skip(words: ["to", "->", "→"])
            guard let b = cursor.target() else { return .invalid(line: line, reason: "drag needs two targets: drag #3 #9") }
            return .action(.drag(from: a, to: b))

        case "scroll", "swipe":
            return parseScroll(&cursor, line: line)

        case "type", "write", "input", "enter_text", "typetext":
            guard let text = cursor.restAsString(), !text.isEmpty else {
                return .invalid(line: line, reason: "type needs text: type \"hello\"")
            }
            return .action(.type(text))

        case "set", "fill", "replace", "settext":
            guard let t = cursor.target() else { return .invalid(line: line, reason: "set needs a target and text: set #7 \"hello\"") }
            cursor.skip(words: ["to", "="])
            let text = cursor.restAsString() ?? ""
            return .action(.set(t, text))

        case "key", "keys", "press", "hotkey", "shortcut", "keypress", "keystroke":
            return parseKeys(&cursor, line: line)

        case "open", "launch", "goto", "go", "navigate", "visit", "activate":
            cursor.skip(words: ["to", "app"])
            guard let target = cursor.restAsString(), !target.isEmpty else {
                return .invalid(line: line, reason: "open needs an app name or URL: open \"Safari\"")
            }
            return .action(.open(target))

        case "wait", "sleep", "pause", "delay":
            let ms = cursor.duration() ?? 500
            return .action(.wait(milliseconds: min(max(ms, 0), 15_000)))

        case "look", "observe", "refresh", "inspect":
            let rest = (cursor.restAsString() ?? "").lowercased()
            let shot = rest.contains("screenshot") || rest.contains("image") || rest.contains("shot") || rest.contains("screen")
            return .action(.look(screenshot: shot))

        case "screenshot", "snap", "capture":
            return .action(.look(screenshot: true))

        case "say", "tell", "reply", "answer", "respond", "speak":
            guard let text = cursor.restAsString(), !text.isEmpty else { return nil }
            return .action(.say(text))

        case "circle", "ring", "mark":
            return parseAnnotation(.circle, &cursor, line: line)
        case "arrow", "point", "pointer", "pointto", "point-to", "point_to", "indicate":
            return parseAnnotation(.arrow, &cursor, line: line)
        case "box", "rect", "rectangle", "outline", "frame":
            return parseAnnotation(.box, &cursor, line: line)
        case "highlight", "hl", "emphasize":
            return parseAnnotation(.highlight, &cursor, line: line)
        case "note", "label", "caption", "bubble", "annotate", "text":
            return parseNote(&cursor, line: line)
        case "draw", "path", "line", "scribble", "sketch", "polyline":
            return parseDraw(&cursor, line: line)
        case "clear", "erase", "cleanup", "clearall", "clear-annotations", "clear_annotations":
            return .action(.clearAnnotations)

        case "confirm", "ask", "approve", "askuser", "ask_user":
            guard let text = cursor.restAsString(), !text.isEmpty else {
                return .action(.confirm("Continue?"))
            }
            return .action(.confirm(text))

        case "done", "finish", "finished", "complete", "completed", "end", "stop", "exit":
            return .action(.done)
        case "xong" where args.isEmpty: // "done", from models answering in Vietnamese
            return .action(.done)

        default:
            // Natural language slipped in ("Sure! Opening Safari."). Show it rather than fail.
            if first.text.first?.isLetter == true, line.contains(" ") || line.last.map({ ".!?".contains($0) }) == true {
                return .prose(line)
            }
            return .invalid(line: line, reason: "unknown command \"\(first.text)\"")
        }
    }

    // MARK: Commands

    private static func parseClick(_ c: inout ArgCursor, line: String, count: Int, button: MouseButton) -> ParseResult {
        guard let t = c.target() else {
            return .invalid(line: line, reason: "click needs a target like #12 or 640,400")
        }
        var count = count
        var button = button
        var mods: [KeyModifier] = []
        while let tok = c.next() {
            let w = tok.text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",;"))
            switch w {
            case "double", "twice", "x2", "2x", "dbl": count = 2
            case "triple", "thrice", "x3", "3x": count = 3
            case "right", "secondary", "context": button = .right
            case "middle": button = .middle
            case "left", "primary", "once", "with", "holding", "and": break
            default:
                let parts = w.split(separator: "+").map(String.init)
                let parsed = parts.compactMap(KeyCodes.modifier(named:))
                if !parsed.isEmpty, parsed.count == parts.count {
                    for m in parsed where !mods.contains(m) { mods.append(m) }
                }
            }
        }
        return .action(.click(t, button: button, count: count, modifiers: mods))
    }

    private static func parseScroll(_ c: inout ArgCursor, line: String) -> ParseResult {
        var target = c.target()
        var dx = 0, dy = 0
        var direction: String?
        var amount: Int?
        var numbers: [Int] = []
        while !c.isAtEnd {
            // The target may also come last: "scroll down 3 at #5".
            if target == nil, let t = c.target() {
                target = t
                continue
            }
            guard let tok = c.next() else { break }
            let w = tok.text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",;"))
            switch w {
            case "up", "down", "left", "right": direction = w
            case "by", "lines", "line", "ticks", "times", "at": break
            default:
                if let n = Int(w) { numbers.append(n) }
            }
        }
        if let direction {
            amount = numbers.first.map(abs) ?? 5
            let a = min(amount ?? 5, 100)
            switch direction {
            case "up": dy = -a
            case "down": dy = a
            case "left": dx = -a
            default: dx = a
            }
        } else if numbers.count >= 2 {
            dx = max(-100, min(100, numbers[0]))
            dy = max(-100, min(100, numbers[1]))
        } else if numbers.count == 1 {
            dy = max(-100, min(100, numbers[0]))
        } else {
            dy = 5
        }
        return .action(.scroll(target, dx: dx, dy: dy))
    }

    private static func parseKeys(_ c: inout ArgCursor, line: String) -> ParseResult {
        var combos: [KeyCombo] = []
        while let tok = c.next() {
            var t = tok.text
            if !tok.quoted {
                // Separators ("cmd+s, enter") are dropped, but a comma that is the key itself ("cmd+,") is kept.
                while t.hasPrefix(",") { t.removeFirst() }
                while t.hasSuffix(","), !t.hasSuffix("+,") { t.removeLast() }
                if t.isEmpty || t.lowercased() == "then" || t.lowercased() == "and" { continue }
            }
            guard let combo = KeyCodes.parseCombo(t) else {
                return .invalid(line: line, reason: "unknown key \"\(tok.text)\" (use names like cmd+shift+t, enter, tab, esc, up, f5)")
            }
            combos.append(combo)
        }
        guard !combos.isEmpty else { return .invalid(line: line, reason: "key needs at least one key, e.g. key cmd+s") }
        return .action(.key(combos))
    }

    private static func parseAnnotation(_ kind: Annotation.Kind, _ c: inout ArgCursor, line: String) -> ParseResult {
        var rect: CGRect?
        var target: Target?
        if (kind == .box || kind == .highlight || kind == .circle), let r = c.rectLiteral() {
            rect = r
        } else {
            target = c.target()
        }
        guard target != nil || rect != nil else {
            return .invalid(line: line, reason: "\(kind.rawValue) needs a target like #12, 640,400 or x,y,w,h")
        }
        let (label, color) = c.labelAndColor()
        return .action(.annotate(Annotation(kind: kind, target: target, rect: rect, label: label, color: color)))
    }

    private static func parseNote(_ c: inout ArgCursor, line: String) -> ParseResult {
        // note "text" | note #12 "text" | note "text" #12 | note 640,400 "text"
        var target = c.target()
        var label: String?
        var color: String?
        if target == nil, let tok = c.peek(), tok.quoted {
            label = tok.text
            _ = c.next()
            target = c.target()
            let (_, col) = c.labelAndColor()
            color = col
        } else {
            let (l, col) = c.labelAndColor()
            label = l
            color = col
        }
        guard let text = label, !text.isEmpty else {
            return .invalid(line: line, reason: "note needs text: note \"Click here\" #12")
        }
        return .action(.annotate(Annotation(kind: .note, target: target, label: text, color: color)))
    }

    private static func parseDraw(_ c: inout ArgCursor, line: String) -> ParseResult {
        var points: [CGPoint] = []
        while let p = c.pointLiteral() { points.append(p); c.skip(words: ["->", "→", "to", "-"]) }
        guard points.count >= 2 else {
            return .invalid(line: line, reason: "draw needs at least two points: draw 100,100 200,150 300,100")
        }
        let (label, color) = c.labelAndColor()
        return .action(.annotate(Annotation(kind: .path, points: points, label: label, color: color)))
    }

    // MARK: Tokenizer

    struct Token: Equatable {
        var text: String
        var quoted: Bool
        /// Offset (in Characters) of the token's first character in the line.
        var offset: Int
    }

    static func tokenize(_ line: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(line)
        var i = 0
        let openQuotes: [Character: Character] = ["\"": "\"", "“": "”", "„": "“", "«": "»"]
        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace { i += 1; continue }
            if let close = openQuotes[ch] {
                let start = i
                i += 1
                var s = ""
                var closed = false
                while i < chars.count {
                    let c = chars[i]
                    if c == "\\", i + 1 < chars.count {
                        let n = chars[i + 1]
                        switch n {
                        case "n": s.append("\n")
                        case "t": s.append("\t")
                        case "r": s.append("\r")
                        case "\\": s.append("\\")
                        case "\"": s.append("\"")
                        case "”", "“": s.append(n)
                        default: s.append("\\"); s.append(n)
                        }
                        i += 2
                        continue
                    }
                    if c == close || (close != "\"" && c == "\"") || (ch == "\"" && c == "\"") {
                        closed = true
                        i += 1
                        break
                    }
                    s.append(c)
                    i += 1
                }
                _ = closed // An unterminated quote takes the rest of the line.
                tokens.append(Token(text: s, quoted: true, offset: start))
                continue
            }
            let start = i
            var s = ""
            while i < chars.count, !chars[i].isWhitespace {
                s.append(chars[i])
                i += 1
            }
            tokens.append(Token(text: s, quoted: false, offset: start))
        }
        return tokens
    }

    // MARK: Argument cursor

    struct ArgCursor {
        let line: String
        let tokens: [Token]
        var index = 0

        init(line: String, tokens: [Token]) {
            self.line = line
            self.tokens = tokens
        }

        var isAtEnd: Bool { index >= tokens.count }

        func peek(_ offset: Int = 0) -> Token? {
            let i = index + offset
            return i < tokens.count ? tokens[i] : nil
        }

        mutating func next() -> Token? {
            guard index < tokens.count else { return nil }
            defer { index += 1 }
            return tokens[index]
        }

        mutating func skip(words: Set<String>) {
            while let t = peek(), !t.quoted, words.contains(t.text.lowercased()) { index += 1 }
        }

        /// `#12` or a point literal.
        mutating func target() -> Target? {
            guard let t = peek(), !t.quoted else { return nil }
            var text = t.text
            if text.hasPrefix("#") {
                text = String(text.dropFirst()).trimmingCharacters(in: CharacterSet(charactersIn: ",;:.)]"))
                if let id = Int(text), id >= 0, text.count <= 5 {
                    index += 1
                    return .element(id)
                }
                return nil
            }
            if text.hasPrefix("[") && text.hasSuffix("]"), let id = Int(text.dropFirst().dropLast()) {
                index += 1
                return .element(id)
            }
            if let p = pointLiteral() { return .point(p) }
            return nil
        }

        /// `640,412` / `@640,412` / `(640,412)` / `640, 412`.
        mutating func pointLiteral() -> CGPoint? {
            guard let t = peek(), !t.quoted else { return nil }
            let nums = Self.numbers(in: t.text)
            if nums.count == 2, t.text.contains(",") {
                index += 1
                return CGPoint(x: nums[0], y: nums[1])
            }
            // "640," "412"
            if nums.count == 1, t.text.hasSuffix(","), let n = peek(1), !n.quoted {
                let more = Self.numbers(in: n.text)
                if more.count == 1 {
                    index += 2
                    return CGPoint(x: nums[0], y: more[0])
                }
            }
            return nil
        }

        /// `x,y,w,h` in one token (or split by spaces after commas).
        mutating func rectLiteral() -> CGRect? {
            guard let t = peek(), !t.quoted else { return nil }
            var nums = Self.numbers(in: t.text)
            var consumed = 1
            while nums.count < 4, let n = peek(consumed), !n.quoted, (peek(consumed - 1)?.text.hasSuffix(",") ?? false) {
                let more = Self.numbers(in: n.text)
                guard !more.isEmpty else { break }
                nums += more
                consumed += 1
            }
            guard nums.count == 4, t.text.contains(",") else { return nil }
            index += consumed
            return CGRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
        }

        /// Milliseconds from `500`, `500ms`, `0.5s`, `2s`, `1.5 s`.
        mutating func duration() -> Int? {
            guard let t = peek(), !t.quoted else { return nil }
            let w = t.text.lowercased()
            var value: Double?
            var unitSeconds = false
            if w.hasSuffix("ms") {
                value = Double(w.dropLast(2))
            } else if w.hasSuffix("s"), let v = Double(w.dropLast()) {
                value = v
                unitSeconds = true
            } else if let v = Double(w) {
                value = v
                if let u = peek(1)?.text.lowercased(), ["s", "sec", "secs", "second", "seconds"].contains(u) {
                    unitSeconds = true
                    index += 1
                } else if let u = peek(1)?.text.lowercased(), u == "ms" {
                    index += 1
                }
            }
            guard let v = value else { return nil }
            index += 1
            return Int((unitSeconds ? v * 1000 : v).rounded())
        }

        /// The remaining text: the first quoted token if it comes next, otherwise the raw rest of the line
        /// (with single quotes or backticks around it removed and the same escapes as quoted strings).
        mutating func restAsString() -> String? {
            guard let t = peek() else { return nil }
            if t.quoted {
                index += 1
                return t.text
            }
            let chars = Array(line)
            let start = min(t.offset, chars.count)
            index = tokens.count
            let rest = String(chars[start...]).trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? nil : Self.unescape(Self.stripEnclosingQuotes(rest))
        }

        /// `'text'`, `‘text’` or `` `text` `` → `text`.
        static func stripEnclosingQuotes(_ s: String) -> String {
            let pairs: [Character: Character] = ["'": "'", "‘": "’", "`": "`"]
            guard s.count >= 2, let first = s.first, let last = s.last, pairs[first] == last else { return s }
            return String(s.dropFirst().dropLast())
        }

        /// `\n`, `\t`, `\r`, `\\` and `\"` as in quoted strings; other backslashes are kept.
        static func unescape(_ s: String) -> String {
            guard s.contains("\\") else { return s }
            var out = ""
            var pendingBackslash = false
            for ch in s {
                if pendingBackslash {
                    pendingBackslash = false
                    switch ch {
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    case "r": out.append("\r")
                    case "\\", "\"": out.append(ch)
                    default: out.append("\\"); out.append(ch)
                    }
                } else if ch == "\\" {
                    pendingBackslash = true
                } else {
                    out.append(ch)
                }
            }
            if pendingBackslash { out.append("\\") }
            return out
        }

        /// Remaining tokens split into a label (quoted or loose words) and an optional color.
        mutating func labelAndColor() -> (String?, String?) {
            var label: String?
            var words: [String] = []
            var color: String?
            while let t = next() {
                if t.quoted {
                    if label == nil { label = t.text } else { words.append(t.text) }
                } else if color == nil, Self.isColor(t.text) {
                    color = t.text.lowercased()
                } else if !["in", "with", "color", "colour", "labeled", "labelled", "saying"].contains(t.text.lowercased()) {
                    words.append(t.text)
                }
            }
            if label == nil, !words.isEmpty { label = words.joined(separator: " ") }
            return (label, color)
        }

        static let colorNames: Set<String> = [
            "red", "orange", "yellow", "green", "blue", "purple", "pink", "white", "black",
            "gray", "grey", "cyan", "teal", "indigo", "brown", "mint",
        ]

        static func isColor(_ s: String) -> Bool {
            let w = s.lowercased()
            if colorNames.contains(w) { return true }
            if w.hasPrefix("#"), w.count == 7 {
                let hex = w.dropFirst()
                return hex.allSatisfy(\.isHexDigit) && hex.contains(where: \.isLetter)
            }
            return false
        }

        static func numbers(in s: String) -> [CGFloat] {
            let cleaned = s.trimmingCharacters(in: CharacterSet(charactersIn: "@()[]"))
            return cleaned.split(separator: ",", omittingEmptySubsequences: true).compactMap { part -> CGFloat? in
                let p = part.trimmingCharacters(in: CharacterSet(charactersIn: " ;)("))
                return Double(p).map { CGFloat($0) }
            }
        }
    }
}

/// Collects a tool call written in DeepSeek's own format, which spreads one command over several tags:
///
///     <｜DSML｜invoke name="click">
///     <｜DSML｜parameter name="target" string="true">#15</｜DSML｜parameter>
///     </｜DSML｜invoke>
///
/// and turns it into the line `click #15`. The command is complete, and may run, only once the call is closed.
struct ToolCallCollector: Sendable {
    private var name: String?
    private var values: [String] = []
    /// The text so far of a parameter whose closing tag hasn't arrived.
    private var openValue: String?

    var isCollecting: Bool { name != nil }
    /// The unfinished call, for reporting a reply that was cut off.
    var pending: String { name.map { ([$0] + values + [openValue ?? ""]).joined(separator: " ") } ?? "" }

    /// Takes one line. nil = the line isn't part of such a call; otherwise the results of the calls it completed.
    mutating func take(_ line: String) -> [ParseResult]? {
        guard isCollecting || Self.firstMatch(Self.invokeTag, in: line[...]) != nil else { return nil }
        var results: [ParseResult] = []
        var rest = line[...]
        if openValue != nil { openValue? += "\n" }
        while true {
            if let value = openValue {
                guard let close = Self.firstMatch(Self.closingTag, in: rest) else {
                    openValue = value + rest
                    return results
                }
                values.append(value + rest[..<close.range.lowerBound])
                openValue = nil
                rest = rest[close.range.upperBound...]
                continue
            }
            let tags = [Self.invokeTag, Self.parameterTag, Self.closingTag].enumerated().compactMap { kind, pattern in
                Self.firstMatch(pattern, in: rest).map { (kind: kind, match: $0) }
            }
            guard let next = tags.min(by: { $0.match.range.lowerBound < $1.match.range.lowerBound }) else {
                // A plain line after a call that was never closed: the call ends here.
                if !line.contains("DSML"), !rest.allSatisfy(\.isWhitespace) {
                    results += finishCall()
                    if let result = ActionParser.parse(line: String(rest)) { results.append(result) }
                }
                return results
            }
            rest = rest[next.match.range.upperBound...]
            switch next.kind {
            case 0:
                results += finishCall()
                name = next.match.capture
            case 1:
                if isCollecting { openValue = "" }
            default:
                results += finishCall()
            }
        }
    }

    /// The end of the reply. A call cut off inside a parameter must not run (`#1` of `#12`).
    mutating func finish() -> [ParseResult] {
        guard openValue == nil else {
            let line = pending
            self = ToolCallCollector()
            return [.invalid(line: line, reason: "the command was cut off")]
        }
        return finishCall()
    }

    private mutating func finishCall() -> [ParseResult] {
        guard let name else { return [] }
        let arguments = values.map {
            $0.trimmingCharacters(in: .newlines).replacingOccurrences(of: "\n", with: "\\n")
        }.joined(separator: " ")
        self = ToolCallCollector()
        let result = ActionParser.parse(line: name + " " + arguments)
        if case .action? = result { return [result!] }
        // A made-up tool name around a whole command: `run` with "click #15".
        if let inner = ActionParser.parse(line: arguments), case .action = inner { return [inner] }
        return result.map { [$0] } ?? []
    }

    // MARK: Tags

    private static let invokeTag = #"<[^<>]*DSML[^<>]*invoke name="([A-Za-z_-]+)"\s*>"#
    private static let parameterTag = #"<[^<>/]*DSML[^<>]*parameter name="[^"]*"[^<>]*>"#
    private static let closingTag = #"</[^<>]*DSML[^<>]*>"#

    private static func firstMatch(_ pattern: String, in text: Substring) -> (range: Range<String.Index>, capture: String)? {
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        let parts = text[range].split(separator: "\"", omittingEmptySubsequences: false)
        return (range, parts.count > 1 ? String(parts[1]) : "")
    }
}

/// Splits a streaming reply into lines and parses each complete line as soon as it arrives,
/// so actions can run while the model is still writing.
public struct StreamingActionParser: Sendable {
    private var buffer = ""
    private var toolCall = ToolCallCollector()

    public init() {}

    /// Feed a text delta; returns results for every line completed by it.
    public mutating func feed(_ chunk: String) -> [ParseResult] {
        buffer += chunk
        var results: [ParseResult] = []
        while let nl = buffer.firstIndex(where: { $0.isNewline }) {
            let line = String(buffer[..<nl])
            buffer.removeSubrange(...nl)
            results += parse(line)
        }
        return results
    }

    /// Parse whatever is left (the last line usually has no trailing newline).
    public mutating func finish() -> [ParseResult] {
        defer { reset() }
        return parse(buffer) + toolCall.finish()
    }

    private mutating func parse(_ line: String) -> [ParseResult] {
        if let results = toolCall.take(line) { return results }
        return ActionParser.parse(line: line).map { [$0] } ?? []
    }

    public mutating func reset() {
        buffer = ""
        toolCall = ToolCallCollector()
    }

    /// Text received but not yet run: an unfinished line or tool call.
    public var pending: String { toolCall.pending + buffer }
}
