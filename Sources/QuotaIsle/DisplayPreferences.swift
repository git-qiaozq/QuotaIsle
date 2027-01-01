import Foundation

extension Notification.Name {
    static let quotaCardVisibilityDidChange = Notification.Name("quotaCardVisibilityDidChange")
    static let quotaTriggerModeDidChange = Notification.Name("quotaTriggerModeDidChange")
    static let deepseekMonthlyBudgetDidChange = Notification.Name("deepseekMonthlyBudgetDidChange")
}

enum QuotaTriggerMode: String, CaseIterable {
    case notch  // 已保存的灵动岛悬停选项
    case topLeftCorner
    case topRightCorner

    static let islandDwellDuration: TimeInterval = 0.5

    var displayName: String {
        switch self {
        case .notch: return "灵动岛悬停"
        case .topLeftCorner: return "左上角触发"
        case .topRightCorner: return "右上角触发"
        }
    }

    // 设置开关分段里的短标签(分段窄,省略"触发")
    var shortName: String {
        switch self {
        case .notch: return displayName
        case .topLeftCorner: return "左上角"
        case .topRightCorner: return "右上角"
        }
    }
}

struct QuotaCardOption {
    let id: String
    let name: String
}

enum QuotaDisplayPreferences {
    static let knownCards: [QuotaCardOption] = [
        QuotaCardOption(id: "codex", name: "Codex"),
        QuotaCardOption(id: "claude", name: "Claude"),
        QuotaCardOption(id: "hermes", name: "Z.AI"),
        QuotaCardOption(id: "kimi", name: "Kimi"),
        QuotaCardOption(id: "deepseek", name: "DeepSeek"),
        QuotaCardOption(id: "opencode-go", name: "OpenCode Go"),
        QuotaCardOption(id: "cursor", name: "Cursor"),
        QuotaCardOption(id: "grok", name: "Grok"),
        QuotaCardOption(id: "antigravity", name: "Antigravity"),
    ]

    private static let hiddenCardIDsKey = "hiddenQuotaCardIDs"
    private static let cardOrderKey = "quotaCardOrder"
    private static let triggerModeKey = "quotaIsleTriggerMode"
    private static let deepseekMonthlyBudgetKey = "deepseekMonthlyBudget"
    static let defaultDeepSeekMonthlyBudget: Double = 100

    static var deepseekMonthlyBudget: Double {
        get {
            let defaults = UserDefaults.standard
            guard defaults.object(forKey: deepseekMonthlyBudgetKey) != nil else {
                return defaultDeepSeekMonthlyBudget
            }
            let value = defaults.double(forKey: deepseekMonthlyBudgetKey)
            return value.isFinite && value > 0 ? value : defaultDeepSeekMonthlyBudget
        }
        set {
            guard newValue.isFinite, newValue > 0 else { return }
            let rounded = (newValue * 100).rounded() / 100
            guard rounded != deepseekMonthlyBudget else { return }
            UserDefaults.standard.set(rounded, forKey: deepseekMonthlyBudgetKey)
            NotificationCenter.default.post(name: .deepseekMonthlyBudgetDidChange, object: nil)
        }
    }

    static var triggerMode: QuotaTriggerMode {
        get {
            let defaults = UserDefaults.standard
            if let value = defaults.string(forKey: triggerModeKey), let mode = QuotaTriggerMode(rawValue: value) {
                return mode
            }
            let legacy = defaults.string(forKey: "quotaTriggerMode").flatMap(QuotaTriggerMode.init(rawValue:))
            let mode = legacy ?? .topRightCorner
            defaults.set(mode.rawValue, forKey: triggerModeKey)
            return mode
        }
        set {
            guard newValue != triggerMode else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: triggerModeKey)
            NotificationCenter.default.post(name: .quotaTriggerModeDidChange, object: nil)
        }
    }

    static var hiddenCardIDs: Set<String> {
        get {
            let ids = UserDefaults.standard.stringArray(forKey: hiddenCardIDsKey) ?? []
            return Set(ids)
        }
        set {
            UserDefaults.standard.set(Array(newValue).sorted(), forKey: hiddenCardIDsKey)
            NotificationCenter.default.post(name: .quotaCardVisibilityDidChange, object: nil)
        }
    }

    static func isCardVisible(id: String) -> Bool {
        !hiddenCardIDs.contains(id)
    }

    static func setCardVisible(id: String, visible: Bool) {
        var hidden = hiddenCardIDs
        if visible {
            hidden.remove(id)
        } else {
            hidden.insert(id)
        }
        hiddenCardIDs = hidden
    }

    static var orderedCards: [QuotaCardOption] {
        get {
            let savedIDs = UserDefaults.standard.stringArray(forKey: cardOrderKey) ?? []
            let knownByID = Dictionary(uniqueKeysWithValues: knownCards.map { ($0.id, $0) })
            let savedCards = savedIDs.compactMap { knownByID[$0] }
            let savedSet = Set(savedCards.map(\.id))
            let missingCards = knownCards.filter { !savedSet.contains($0.id) }
            return savedCards + missingCards
        }
        set {
            let knownIDs = Set(knownCards.map(\.id))
            let ids = newValue.map(\.id).filter { knownIDs.contains($0) }
            UserDefaults.standard.set(ids, forKey: cardOrderKey)
            NotificationCenter.default.post(name: .quotaCardVisibilityDidChange, object: nil)
        }
    }

    static func setCardOrder(_ cards: [QuotaCardOption]) {
        orderedCards = cards
    }

    static func visibleServices(from services: [QuotaService]) -> [QuotaService] {
        let order = Dictionary(uniqueKeysWithValues: orderedCards.enumerated().map { ($0.element.id, $0.offset) })
        return services
            .filter { isCardVisible(id: $0.id) }
            .sorted {
                let lhs = order[$0.id] ?? Int.max
                let rhs = order[$1.id] ?? Int.max
                if lhs == rhs { return $0.name < $1.name }
                return lhs < rhs
            }
    }
}
