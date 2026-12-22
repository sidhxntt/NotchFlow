import Foundation

/// A key on the Calculator utility's keypad. Typing into the expression field
/// stays free-form; the keypad goes through `CalculatorInput` so a tap can never
/// build an expression no one could have meant (two operators in a row, a second
/// decimal point in one number, a `)` with nothing open).
public enum CalculatorKey: Hashable, Sendable {
    case digit(Int)
    case decimal
    case add, subtract, multiply, divide
    case percent
    case parenthesis
    case backspace
    case clear

    public var label: String {
        switch self {
        case .digit(let d): String(d)
        case .decimal: "."
        case .add: "+"
        case .subtract: "−"
        case .multiply: "×"
        case .divide: "÷"
        case .percent: "%"
        case .parenthesis: "( )"
        case .backspace: "⌫"
        case .clear: "C"
        }
    }

    var operatorText: String? {
        switch self {
        case .add: "+"
        case .subtract: "−"
        case .multiply: "×"
        case .divide: "÷"
        default: nil
        }
    }
}

public enum CalculatorInput {
    static let operators: Set<Character> = ["+", "-", "*", "/", "^", "×", "÷", "−"]

    public static func apply(_ key: CalculatorKey, to expression: String) -> String {
        let last = expression.last
        switch key {
        case .clear:
            return ""
        case .backspace:
            return String(expression.dropLast())
        case .digit(let d):
            // A number straight after "%" or ")" multiplies, as "3(" does.
            return expression + (endsAFactor(last) ? "×" : "") + String(d)
        case .decimal:
            let number = trailingNumber(in: expression)
            if number.contains(".") { return expression }
            if endsAFactor(last) { return expression + "×0." }
            return expression + (number.isEmpty ? "0." : ".")
        case .percent:
            guard let last, last.isNumber || last == ")" else { return expression }
            return expression + "%"
        case .parenthesis:
            let open = expression.filter { $0 == "(" }.count - expression.filter { $0 == ")" }.count
            guard let last else { return "(" }
            let closesSomething = last.isNumber || last == ")" || last == "%"
            if open > 0 && closesSomething { return expression + ")" }
            // "3(" reads as 3 × (…), the way it would be written by hand.
            return expression + (closesSomething ? "×(" : "(")
        case .add, .subtract, .multiply, .divide:
            let op = key.operatorText!
            guard let last else {
                // Only a leading minus makes sense on an empty display.
                return key == .subtract ? "−" : ""
            }
            if last == "(" {
                return key == .subtract ? expression + "−" : expression
            }
            if operators.contains(last) {
                // Tapping a different operator corrects the previous one rather
                // than stacking up "5+×". A lone leading minus is just cleared.
                let trimmed = String(expression.dropLast())
                return trimmed.isEmpty ? (key == .subtract ? "−" : "") : trimmed + op
            }
            if last == "." { return String(expression.dropLast()) + op }
            return expression + op
        }
    }

    /// Whether the expression ends in a closed factor ("5%", "(2+3)") that a
    /// new number can only follow by multiplying.
    private static func endsAFactor(_ last: Character?) -> Bool {
        last == "%" || last == ")"
    }

    /// The digits and decimal point at the end of the expression — the number
    /// currently being typed.
    static func trailingNumber(in expression: String) -> String {
        String(expression.reversed().prefix { $0.isNumber || $0 == "." }.reversed())
    }
}

/// One committed calculation on the Calculator's tape.
public struct CalculationRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let expression: String
    public let result: String

    public init(id: UUID = UUID(), expression: String, result: String) {
        self.id = id
        self.expression = expression
        self.result = result
    }
}

/// The short tape of recent calculations, newest first, kept on this Mac only.
public struct CalculatorHistory: Equatable, Sendable {
    public static let limit = 12
    private static let defaultsKey = "notchflow.calculator.history.v1"

    public private(set) var records: [CalculationRecord]

    public init(records: [CalculationRecord] = []) {
        self.records = Array(records.prefix(Self.limit))
    }

    /// Pressing = twice on the same sum shouldn't fill the tape with duplicates.
    public mutating func record(expression: String, result: String) {
        let expression = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expression.isEmpty, !result.isEmpty else { return }
        if let latest = records.first, latest.expression == expression, latest.result == result { return }
        records.insert(CalculationRecord(expression: expression, result: result), at: 0)
        if records.count > Self.limit { records.removeLast(records.count - Self.limit) }
    }

    public mutating func clear() { records.removeAll() }

    public static func load(from defaults: UserDefaults = .standard) -> CalculatorHistory {
        guard let data = defaults.data(forKey: defaultsKey),
              let records = try? JSONDecoder().decode([CalculationRecord].self, from: data) else {
            return CalculatorHistory()
        }
        return CalculatorHistory(records: records)
    }

    public func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// The Calculator's settings. Keys are public so the overlay can bind them with
/// `@AppStorage` and update live while Settings changes them.
public enum CalculatorPreferences {
    public static let showsKeypadKey = "notchflow.calculator.showsKeypad.v1"
    public static let keepsTapeKey = "notchflow.calculator.keepsTape.v1"
    /// Decimal places to show, or `automaticPrecision` for "as many as needed".
    public static let precisionKey = "notchflow.calculator.precision.v1"
    public static let automaticPrecision = -1
    public static let precisionChoices = [automaticPrecision, 0, 2, 4, 6]

    public static func precisionLabel(_ places: Int) -> String {
        switch places {
        case automaticPrecision: "Automatic"
        case 0: "Whole numbers"
        case 1: "1 decimal place"
        default: "\(places) decimal places"
        }
    }

    /// Fixed decimals when the user picked a count; otherwise the automatic
    /// rendering passed in (which hides float noise and trailing zeros).
    public static func format(_ value: Double, places: Int, automatic: (Double) -> String) -> String {
        guard places >= 0, value.isFinite, abs(value) < 1e15 else { return automatic(value) }
        let text = String(format: "%.\(places)f", value)
        // "-0.00" is just zero.
        return Double(text) == 0 ? String(format: "%.\(places)f", 0.0) : text
    }
}

// MARK: - Reading typed numbers

/// How the commas in a typed number are read — by the Calculator, the Converter
/// and the model's `calculate` tool alike (ASK-15, UTL-01).
///
/// Stripping every comma read `1,5` as fifteen. Now a comma is only accepted
/// where it can mean one thing:
///  - Western grouping, threes all the way: `1,234,567` → `1234567`.
///  - Indian grouping, a final three after pairs: `1,20,000`, `12,34,56,789`.
///  - A lone decimal comma that cannot be grouping: `1,5`, `0,25`, `3,1416`.
/// Anything else (`1,2,3`, `1.234,5`, `12,3456,7`) is refused as ambiguous
/// rather than guessed, so nothing is silently misread.
public enum NumberGrouping {
    public struct AmbiguousNumber: Error, Equatable {
        public let text: String
    }

    /// `text` with every comma-bearing number rewritten to plain digits and a
    /// dot. Everything that is not part of such a number is left as it was.
    public static func normalize(_ text: String) throws -> String {
        let chars = Array(text)
        var out = ""
        var i = 0
        while i < chars.count {
            guard chars[i].isASCIIDigit else {
                out.append(chars[i])
                i += 1
                continue
            }
            // A run of digits, commas and dots starting at a digit. A trailing
            // comma or dot is punctuation, not part of the number.
            var j = i
            while j < chars.count, chars[j].isASCIIDigit || chars[j] == "," || chars[j] == "." { j += 1 }
            while j > i, chars[j - 1] == "," || chars[j - 1] == "." { j -= 1 }
            out += try normalizeRun(String(chars[i..<j]))
            i = j
        }
        return out
    }

    /// One number token, e.g. `1,20,000.50`.
    static func normalizeRun(_ run: String) throws -> String {
        guard run.contains(",") else { return run }
        var groups = run.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        // A decimal part may only follow the last group.
        var fraction = ""
        if let dot = groups[groups.count - 1].firstIndex(of: ".") {
            fraction = String(groups[groups.count - 1][dot...])
            groups[groups.count - 1] = String(groups[groups.count - 1][..<dot])
        }
        let allDigits = groups.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }
        guard allDigits, fraction.filter({ $0 == "." }).count <= 1 else {
            throw AmbiguousNumber(text: run)
        }
        let first = groups[0], last = groups[groups.count - 1]
        let middle = groups.dropFirst().dropLast()
        let western = (1...3).contains(first.count) && last.count == 3
            && middle.allSatisfy { $0.count == 3 }
        let indian = (1...2).contains(first.count) && last.count == 3 && !middle.isEmpty
            && middle.allSatisfy { $0.count == 2 }
        if western || indian { return groups.joined() + fraction }
        // `1,5` / `0,25`: one comma, no dot, and a tail that is not a group of three.
        if groups.count == 2, fraction.isEmpty, last.count != 3 {
            return first + "." + last
        }
        throw AmbiguousNumber(text: run)
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

// MARK: - Evaluating

/// A minimal recursive-descent arithmetic evaluator, shared by the Calculator,
/// the Converter's value field and the model's `calculate` tool. Grammar (lowest
/// → highest precedence):
///
///     expr    = term (('+'|'-') term)*
///     term    = unary (('*'|'/') unary)*
///     unary   = ('-'|'+') unary | power
///     power   = primary ('^' unary)?          right-associative
///     primary = number '%'? | '(' expr ')' '%'? | func '(' expr ')' '%'?
///
/// Unary minus binds looser than `^`, so `-2^2` is −4 as written on paper, and
/// `2^-1` still works. A `%` on a value means ÷100, except that `a + b%` and
/// `a − b%` add or take off b percent *of a* (`200 + 10%` = 220), the way every
/// desk calculator does. Commas go through `NumberGrouping`; a currency sign in
/// front of a number (`$`, `₹`, `€`) is ignored. Division by zero, a result too
/// large to represent, and an undefined result (`ln(-1)`) are errors, never
/// `inf` or `nan`. Every failure is a thrown `ParseError` — nothing here can
/// throw an ObjC exception, so it cannot crash the app on bad input.
public struct ArithmeticParser {
    public struct ParseError: Error, Equatable {
        public let message: String
        public init(message: String) { self.message = message }
    }

    private let chars: [Character]
    private let inputError: ParseError?
    private var pos = 0
    private var depth = 0
    /// Set by `applyPercent` when the primary just read ended in `%`, so a term
    /// can tell whether it was a bare percentage (`10%`) for the `a + b%` rule.
    private var lastPrimaryWasPercent = false

    /// Deep enough for any sum a person writes; shallow enough that a pasted
    /// wall of brackets is an error rather than a stack overflow.
    private static let maxDepth = 64

    public init(_ input: String) {
        // Normalize a few common unicode operators the model (or a paste) might emit.
        let operators = input
            .replacingOccurrences(of: "×", with: "*")
            .replacingOccurrences(of: "÷", with: "/")
            .replacingOccurrences(of: "−", with: "-") // U+2212 minus
            // A letter x between two numbers is a typed times sign ("2x3",
            // "(2+1) x 4"). A lone leading 0 before it reads as hex ("0x1F")
            // and is left alone, so it still fails instead of meaning 0.
            .replacingOccurrences(of: #"(?<=[0-9)%])(?<!^0)(?<![^0-9.]0)\s*[xX]\s*(?=[0-9(.])"#,
                                  with: "*", options: .regularExpression)
        do {
            chars = Array(try NumberGrouping.normalize(operators))
            inputError = nil
        } catch let ambiguous as NumberGrouping.AmbiguousNumber {
            chars = []
            inputError = ParseError(
                message: "\(ambiguous.text) is ambiguous; use a dot for decimals and commas only to group thousands.")
        } catch {
            chars = []
            inputError = ParseError(message: "the expression could not be read.")
        }
    }

    public mutating func evaluate() throws -> Double {
        if let inputError { throw inputError }
        let v = try parseExpr()
        skipSpaces()
        guard pos == chars.count else {
            throw ParseError(message: "unexpected '\(chars[pos])' in expression.")
        }
        guard v.isFinite else {
            throw ParseError(message: v.isNaN ? "the result is undefined."
                                              : "the result is too large to show.")
        }
        return v
    }

    /// Render a `Double` without a trailing `.0` for whole numbers, and without
    /// floating-point noise (`0.1 + 0.2` → `0.3`, not `0.30000000000000004`).
    public static func format(_ v: Double) -> String {
        guard v.isFinite else { return v.isNaN ? "not a number" : (v < 0 ? "-∞" : "∞") }
        if v == v.rounded() && abs(v) < 1e15 {
            return String(Int64(v))
        }
        // Up to 10 significant decimals, then strip trailing zeros (never from
        // an exponent: "1e+20" must not lose its zero).
        var s = String(format: "%.10g", v)
        if s.contains("."), !s.contains("e") {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        return s
    }

    // MARK: grammar

    private mutating func parseExpr() throws -> Double {
        depth += 1
        defer { depth -= 1 }
        guard depth <= Self.maxDepth else {
            throw ParseError(message: "the expression is nested too deeply.")
        }
        var value = try parseTerm().value
        while true {
            skipSpaces()
            guard let op = peek(), op == "+" || op == "-" else { break }
            advance()
            let rhs = try parseTerm()
            if rhs.isBarePercent {
                // `200 + 10%`: ten percent of what came before.
                value = (op == "+") ? value + value * rhs.value : value - value * rhs.value
            } else {
                value = (op == "+") ? value + rhs.value : value - rhs.value
            }
        }
        return value
    }

    private mutating func parseTerm() throws -> (value: Double, isBarePercent: Bool) {
        var value = try parseUnary()
        var isBarePercent = lastPrimaryWasPercent
        while true {
            skipSpaces()
            guard let op = peek(), op == "*" || op == "/" else { break }
            advance()
            isBarePercent = false
            let rhs = try parseUnary()
            if op == "/" {
                guard rhs != 0 else { throw ParseError(message: "division by zero.") }
                value /= rhs
            } else {
                value *= rhs
            }
        }
        return (value, isBarePercent)
    }

    private mutating func parseUnary() throws -> Double {
        skipSpaces()
        depth += 1
        defer { depth -= 1 }
        guard depth <= Self.maxDepth else {
            throw ParseError(message: "the expression is nested too deeply.")
        }
        if peek() == "-" { advance(); return -(try parseUnary()) }
        if peek() == "+" { advance(); return try parseUnary() }
        return try parsePower()
    }

    private mutating func parsePower() throws -> Double {
        let base = try parsePrimary()
        skipSpaces()
        guard peek() == "^" else { return base }
        advance()
        let exponent = try parseUnary() // right-associative; allows 2^-1
        lastPrimaryWasPercent = false
        return pow(base, exponent)
    }

    private mutating func parsePrimary() throws -> Double {
        skipSpaces()
        guard let c = peek() else { throw ParseError(message: "expression ended unexpectedly.") }

        if c == "(" {
            advance()
            let v = try parseExpr()
            skipSpaces()
            guard peek() == ")" else { throw ParseError(message: "missing closing parenthesis.") }
            advance()
            return applyPercent(to: v)
        }

        if c.isLetter {
            let fn = readIdentifier()
            skipSpaces()
            guard peek() == "(" else { throw ParseError(message: "unknown name '\(fn)'.") }
            advance()
            let arg = try parseExpr()
            skipSpaces()
            guard peek() == ")" else { throw ParseError(message: "missing ')' after \(fn)().") }
            advance()
            return applyPercent(to: try apply(function: fn, to: arg))
        }

        if c.isNumber || c == "." {
            let n = try readNumber()
            return applyPercent(to: n)
        }

        throw ParseError(message: "unexpected '\(c)'.")
    }

    /// A trailing `%` after a value means "÷100" (so `18%` → 0.18, `50% * 200` → 100).
    private mutating func applyPercent(to v: Double) -> Double {
        skipSpaces()
        if peek() == "%" {
            advance()
            lastPrimaryWasPercent = true
            return v / 100
        }
        lastPrimaryWasPercent = false
        return v
    }

    private func apply(function fn: String, to x: Double) throws -> Double {
        switch fn {
        case "sqrt":
            guard x >= 0 else { throw ParseError(message: "sqrt of a negative number.") }
            return x.squareRoot()
        case "abs":   return abs(x)
        case "ln":    return Foundation.log(x)
        case "log":   return Foundation.log10(x)
        case "exp":   return Foundation.exp(x)
        case "sin":   return Foundation.sin(x)
        case "cos":   return Foundation.cos(x)
        case "tan":   return Foundation.tan(x)
        case "round": return x.rounded()
        case "floor": return x.rounded(.down)
        case "ceil":  return x.rounded(.up)
        default:      throw ParseError(message: "unknown function '\(fn)'.")
        }
    }

    // MARK: lexing

    private mutating func readNumber() throws -> Double {
        let start = pos
        var seenDot = false
        while let c = peek(), c.isNumber || (c == "." && !seenDot) {
            if c == "." { seenDot = true }
            advance()
        }
        // Optional exponent: 1e3, 2.5E-4
        if let c = peek(), c == "e" || c == "E" {
            advance()
            if let s = peek(), s == "+" || s == "-" { advance() }
            while let d = peek(), d.isNumber { advance() }
        }
        let text = String(chars[start..<pos])
        guard let value = Double(text) else { throw ParseError(message: "bad number '\(text)'.") }
        return value
    }

    private mutating func readIdentifier() -> String {
        let start = pos
        while let c = peek(), c.isLetter { advance() }
        return String(chars[start..<pos]).lowercased()
    }

    private func peek() -> Character? { pos < chars.count ? chars[pos] : nil }
    private mutating func advance() { pos += 1 }
    /// Spaces, tabs and a currency sign are all skipped: `$1,200 * 3` and
    /// `₹500 + 18%` read as the numbers they plainly are.
    private mutating func skipSpaces() {
        while let c = peek(), c == " " || c == "\t" || c.isCurrencySymbol { advance() }
    }
}
