import Foundation

enum CommandBarMath {
    /// Arithmetic (+ − × ÷, parentheses, ^ power, % modulo) and a few unit conversions.
    /// A bare number is not an answer unless it starts with "=", so typing "2048" still searches.
    static func answer(for input: String) -> String? {
        let input = input.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty, input.utf8.count <= 160 else { return nil }
        if let result = conversion(input) { return result }

        let explicit = input.hasPrefix("=")
        let text = (explicit ? input.dropFirst() : input[...])
            .replacingOccurrences(of: "×", with: "*").replacingOccurrences(of: "÷", with: "/")
            .replacingOccurrences(of: "−", with: "-")
        guard text.utf8.allSatisfy({ (48...57).contains($0) || " \t.+-*/()^%".utf8.contains($0) }) else { return nil }
        var parser = Parser(remaining: text[...])
        guard let value = parser.sum(), parser.atEnd, explicit || parser.operations > 0 else { return nil }
        return format(value)
    }

    private struct Unit {
        let names: [String]
        let symbol: String
        let kind: String
        /// Factor to the base unit of its kind (temperatures are handled separately).
        let factor: Double
    }

    private static let units: [Unit] = [
        Unit(names: ["km"], symbol: "km", kind: "length", factor: 1000),
        Unit(names: ["m"], symbol: "m", kind: "length", factor: 1),
        Unit(names: ["cm"], symbol: "cm", kind: "length", factor: 0.01),
        Unit(names: ["mm"], symbol: "mm", kind: "length", factor: 0.001),
        Unit(names: ["mi"], symbol: "mi", kind: "length", factor: 1609.344),
        Unit(names: ["ft"], symbol: "ft", kind: "length", factor: 0.3048),
        Unit(names: ["in"], symbol: "in", kind: "length", factor: 0.0254),
        Unit(names: ["kg"], symbol: "kg", kind: "mass", factor: 1),
        Unit(names: ["g"], symbol: "g", kind: "mass", factor: 0.001),
        Unit(names: ["lb", "lbs"], symbol: "lb", kind: "mass", factor: 0.45359237),
        Unit(names: ["oz"], symbol: "oz", kind: "mass", factor: 0.028349523125),
        Unit(names: ["l"], symbol: "L", kind: "volume", factor: 1),
        Unit(names: ["ml"], symbol: "mL", kind: "volume", factor: 0.001),
        Unit(names: ["gal"], symbol: "gal", kind: "volume", factor: 3.785411784),
        Unit(names: ["c", "°c"], symbol: "°C", kind: "temperature", factor: 1),
        Unit(names: ["f", "°f"], symbol: "°F", kind: "temperature", factor: 1),
    ]

    private static let unitPattern = #/^([+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+))\s*(°?\s*[a-z]+)(?:\s*(?:to|in|->)\s*|\s+)(°?\s*[a-z]+)$/#

    private static func unit(_ raw: Substring) -> Unit? {
        let name = raw.replacingOccurrences(of: " ", with: "")
        return units.first { $0.names.contains(name) }
    }

    private static func conversion(_ text: String) -> String? {
        guard let match = text.lowercased().wholeMatch(of: unitPattern), let value = Double(match.1),
              let from = unit(match.2), let to = unit(match.3), from.kind == to.kind, from.symbol != to.symbol else { return nil }
        let result: Double
        if from.kind == "temperature" {
            result = from.symbol == "°C" ? value * 9 / 5 + 32 : (value - 32) * 5 / 9
        } else {
            result = value * from.factor / to.factor
        }
        guard result.isFinite else { return nil }
        return "\(format(result)) \(to.symbol)"
    }

    private static func format(_ value: Double) -> String {
        value == 0 ? "0" : String(format: "%.12g", value)
    }

    private struct Parser {
        var remaining: Substring
        /// Binary operators applied; 0 means the input was a lone number.
        private(set) var operations = 0
        private var depth = 0

        var atEnd: Bool { remaining.allSatisfy(\.isWhitespace) }

        mutating func sum() -> Double? {
            guard var value = product() else { return nil }
            while let op = take("+-") {
                guard let right = product(), let result = evaluate(value, op, right) else { return nil }
                value = result
            }
            return value
        }

        private mutating func product() -> Double? {
            guard var value = power() else { return nil }
            while let op = take("*/%") {
                guard let right = power(), let result = evaluate(value, op, right) else { return nil }
                value = result
            }
            return value
        }

        /// Right-associative: 2^3^2 = 2^9.
        private mutating func power() -> Double? {
            guard let base = operand() else { return nil }
            guard take("^") != nil else { return base }
            guard let exponent = power() else { return nil }
            return evaluate(base, "^", exponent)
        }

        private mutating func operand() -> Double? {
            let sign = take("+-")
            let value: Double
            if take("(") != nil {
                depth += 1
                guard depth <= 32, let group = sum(), take(")") != nil else { return nil }
                depth -= 1
                value = group
            } else {
                remaining = remaining.drop(while: \.isWhitespace)
                let literal = remaining.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
                guard let number = Double(literal), number.isFinite else { return nil }
                remaining = remaining.dropFirst(literal.count)
                value = number
            }
            return sign == "-" ? -value : value
        }

        private mutating func take(_ characters: String) -> Character? {
            remaining = remaining.drop(while: \.isWhitespace)
            guard let first = remaining.first, characters.contains(first) else { return nil }
            remaining = remaining.dropFirst()
            return first
        }

        private mutating func evaluate(_ left: Double, _ op: Character, _ right: Double) -> Double? {
            let result: Double
            switch op {
            case "+": result = left + right
            case "-": result = left - right
            case "*": result = left * right
            case "/": guard right != 0 else { return nil }; result = left / right
            case "%": guard right != 0 else { return nil }; result = left.truncatingRemainder(dividingBy: right)
            case "^": result = pow(left, right)
            default: return nil
            }
            guard result.isFinite else { return nil }
            operations += 1
            return result
        }
    }
}
