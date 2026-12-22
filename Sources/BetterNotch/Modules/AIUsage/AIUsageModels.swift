import Foundation

enum AIUsageProvider: String, Codable, CaseIterable, Identifiable {
    case claude, chatgpt, cursor, gemini, copilot, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .claude: return "Claude"
        case .chatgpt: return "ChatGPT / Codex"
        case .cursor: return "Cursor"
        case .gemini: return "Gemini"
        case .copilot: return "GitHub Copilot"
        case .custom: return "Custom"
        }
    }
    var symbol: String {
        switch self {
        case .claude: return "sparkle"
        case .chatgpt: return "chevron.left.forwardslash.chevron.right"
        case .cursor: return "cursorarrow"
        case .gemini: return "sparkles"
        case .copilot: return "airplane"
        case .custom: return "gauge"
        }
    }
    var plans: [String] {
        switch self {
        case .claude: return ["Free", "Pro", "Max", "Max 5x", "Max 20x", "Team", "Enterprise"]
        case .chatgpt: return ["Free", "Go", "Plus", "Pro", "Team", "Business", "Enterprise"]
        case .cursor: return ["Hobby", "Pro", "Pro+", "Ultra", "Teams"]
        case .gemini: return ["Free", "AI Pro", "AI Ultra"]
        case .copilot: return ["Free", "Pro", "Pro+", "Business", "Enterprise"]
        case .custom: return []
        }
    }
    /// Providers whose usage can be read from files on this Mac.
    var hasLocalUsage: Bool { self == .claude || self == .chatgpt }
}

/// A subscription the user tracks. Never holds secrets.
struct AIUsageAccount: Codable, Identifiable, Equatable {
    var id = UUID()
    var provider: AIUsageProvider
    var label: String
    var plan: String
    var resetDay: Int? = nil          // monthly renewal day (providers without local data)
    var limit5h: Int? = nil           // manual Claude estimate: tokens per 5h block
    var limitWeekly: Int? = nil       // manual Claude estimate: tokens per week
    var autoDetected = false
}

struct AIUsageReading: Equatable {
    enum Kind { case live, estimate, none }
    var kind: Kind = .none
    var windows: [AILimitWindow] = []
    var note: String? = nil
    var monthlyReset: Date? = nil
}

enum AIUsageStore {
    static let key = prefKey("aiusage", "accounts")
    static func load() -> [AIUsageAccount] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([AIUsageAccount].self, from: data) else { return [] }
        return list
    }
    static func save(_ accounts: [AIUsageAccount]) {
        if let data = try? JSONEncoder().encode(accounts) { UserDefaults.standard.set(data, forKey: key) }
    }
}
