import Foundation

enum CommandBarMath {
    static func answer(for input: String) -> String? {
        guard !input.isEmpty, input.utf8.count <= 160 else { return nil }
        if let result = conversion(input) { return result }

        let text = input.hasPrefix("=") ? input.dropFirst() : input[...]
        guard text.utf8.allSatisfy({ (48...57).contains($0) || " \t.+-*/()".utf8.contains($0) }) else { return nil }
        var parser = Parser(remaining: text)
        guard let value = parser.sum(), parser.atEnd else { return nil }
        return format(value)
    }

    private static let unitPattern = #/^([+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+))\s*(km|mi|kg|lb|°?\s*c|°?\s*f)(?:\s*(?:to|in|->)\s*|\s+)(km|mi|kg|lb|°?\s*c|°?\s*f)$/#

    private static func conversion(_ text: String) -> String? {
        guard let match = text.lowercased().wholeMatch(of: unitPattern), let value = Double(match.1) else { return nil }
        let from = match.2.filter(\.isLetter)
        let to = match.3.filter(\.isLetter)
        let result: Double
        let unit: String
        switch (from, to) {
        case ("km", "mi"): (result, unit) = (value / 1.609344, "mi")
        case ("mi", "km"): (result, unit) = (value * 1.609344, "km")
        case ("kg", "lb"): (result, unit) = (value / 0.45359237, "lb")
        case ("lb", "kg"): (result, unit) = (value * 0.45359237, "kg")
        case ("c", "f"): (result, unit) = (value * 9 / 5 + 32, "°F")
        case ("f", "c"): (result, unit) = ((value - 32) * 5 / 9, "°C")
        default: return nil
        }
        guard result.isFinite else { return nil }
        return "\(format(result)) \(unit)"
    }

    private static func format(_ value: Double) -> String {
        value == 0 ? "0" : String(format: "%.12g", value)
    }

    private struct Parser {
        var remaining: Substring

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
            guard var value = operand() else { return nil }
            while let op = take("*/") {
                guard let right = operand(), let result = evaluate(value, op, right) else { return nil }
                value = result
            }
            return value
        }

        private mutating func operand() -> Double? {
            let sign = take("+-")
            let value: Double
            if take("(") != nil {
                guard let group = sum(), take(")") != nil else { return nil }
                value = group
            } else {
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

        private func evaluate(_ left: Double, _ op: Character, _ right: Double) -> Double? {
            guard op != "/" || right != 0 else { return nil }
            // Only a parser-selected operator enters the format; both operands are finite numeric constants.
            let expression = NSExpression(format: "%@ \(op) %@", argumentArray: [NSNumber(value: left), NSNumber(value: right)])
            guard let number = expression.expressionValue(with: nil, context: nil) as? NSNumber,
                  number.doubleValue.isFinite else { return nil }
            return number.doubleValue
        }
    }
}
