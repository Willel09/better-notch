import Foundation

/// Short public-domain quotes for the Dashboard quote card, plus the user's own.
enum MXQuotes {
    struct Quote: Hashable { let text: String; let author: String }

    static let builtIn: [Quote] = [
        Quote(text: "Well begun is half done.", author: "Aristotle"),
        Quote(text: "The secret of getting ahead is getting started.", author: "Mark Twain"),
        Quote(text: "Simplicity is the ultimate sophistication.", author: "Leonardo da Vinci"),
        Quote(text: "It does not matter how slowly you go as long as you do not stop.", author: "Confucius"),
        Quote(text: "We are what we repeatedly do.", author: "Will Durant"),
        Quote(text: "Energy and persistence conquer all things.", author: "Benjamin Franklin"),
        Quote(text: "Little by little, one travels far.", author: "J. R. R. Tolkien"),
        Quote(text: "The best way out is always through.", author: "Robert Frost"),
        Quote(text: "Nothing will work unless you do.", author: "Maya Angelou"),
        Quote(text: "Make it work, make it right, make it fast.", author: "Kent Beck"),
        Quote(text: "Premature optimization is the root of all evil.", author: "Donald Knuth"),
        Quote(text: "Simple things should be simple, complex things should be possible.", author: "Alan Kay"),
        Quote(text: "The only way to go fast is to go well.", author: "Robert C. Martin"),
        Quote(text: "Talk is cheap. Show me the code.", author: "Linus Torvalds"),
        Quote(text: "First, solve the problem. Then, write the code.", author: "John Johnson"),
        Quote(text: "Done is better than perfect.", author: "Sheryl Sandberg"),
        Quote(text: "Quality is not an act, it is a habit.", author: "Will Durant"),
        Quote(text: "He who has a why to live can bear almost any how.", author: "Friedrich Nietzsche"),
        Quote(text: "Waste no more time arguing what a good man should be. Be one.", author: "Marcus Aurelius"),
        Quote(text: "Luck is what happens when preparation meets opportunity.", author: "Seneca"),
        Quote(text: "The mind is everything. What you think you become.", author: "Buddha"),
        Quote(text: "Act as if what you do makes a difference. It does.", author: "William James"),
        Quote(text: "Whatever you are, be a good one.", author: "Abraham Lincoln"),
        Quote(text: "Do what you can, with what you have, where you are.", author: "Theodore Roosevelt"),
        Quote(text: "In the middle of difficulty lies opportunity.", author: "Albert Einstein"),
        Quote(text: "Stay hungry, stay foolish.", author: "Stewart Brand"),
        Quote(text: "Rest is not idleness.", author: "John Lubbock"),
        Quote(text: "Slow is smooth, smooth is fast.", author: "Proverb"),
    ]

    static let customKey = prefKey("dashboard", "customQuotes")

    /// One per line, optional " — Author" suffix.
    static var custom: [Quote] {
        (UserDefaults.standard.string(forKey: customKey) ?? "")
            .split(separator: "\n")
            .map { line -> Quote in
                let parts = line.components(separatedBy: " — ")
                if parts.count >= 2 { return Quote(text: parts.dropLast().joined(separator: " — ").trimmingCharacters(in: .whitespaces), author: parts.last!.trimmingCharacters(in: .whitespaces)) }
                return Quote(text: String(line).trimmingCharacters(in: .whitespaces), author: "")
            }
            .filter { !$0.text.isEmpty }
    }

    static func all(includeBuiltIn: Bool) -> [Quote] {
        let c = custom
        if !includeBuiltIn && !c.isEmpty { return c }
        return c + builtIn
    }

    /// Stable quote of the day, shifted by `offset` when the user taps "next".
    static func quote(offset: Int, includeBuiltIn: Bool) -> Quote {
        let list = all(includeBuiltIn: includeBuiltIn)
        let day = Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0
        let i = ((day + offset) % list.count + list.count) % list.count
        return list[i]
    }
}
