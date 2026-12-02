import Foundation

enum ProviderID: String, CaseIterable, Codable, CodingKey, Identifiable {
    case claude
    case codex
    case cursor
    case antigravityGemini = "antigravity-gemini"
    case antigravityClaude = "antigravity-claude"
    case antigravityArgon = "antigravity-argon"

    var id: String { rawValue }

    /// Argon now shares the Gemini quota in Antigravity. Its ID stays decodable
    /// for the backend and firmware contract, but it is never shown or enabled.
    static var active: [ProviderID] { allCases.filter { $0 != .antigravityArgon } }

    init?(stringValue: String) {
        self.init(rawValue: stringValue)
    }

    var stringValue: String { rawValue }

    init?(intValue: Int) {
        nil
    }

    var intValue: Int? { nil }

    var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .antigravityGemini: "Antigravity Gemini"
        case .antigravityClaude: "Antigravity Claude/GPT"
        case .antigravityArgon: "Antigravity Argon"
        }
    }

    /// Bundled PNG; all Antigravity quota groups share the Antigravity mark.
    var iconName: String {
        switch self {
        case .antigravityGemini, .antigravityClaude, .antigravityArgon: "antigravity"
        default: rawValue
        }
    }
}

enum Fidelity: String, Codable {
    case official
    case derived
    case manual
    case legacy
}

enum ProviderStatus: Equatable {
    case ok
    case stale(ageSeconds: Int)
    case needsAuth
    case accessDenied
    case unsupported(reason: String)
    case error(reason: String)

    var label: String {
        switch self {
        case .ok: "Atualizado"
        case let .stale(ageSeconds): "Dados de \(ageSeconds.formatted()) s atrás"
        case .needsAuth: "Autenticação necessária"
        case .accessDenied: "Acesso negado"
        case let .unsupported(reason), let .error(reason): reason
        }
    }

    var isLive: Bool {
        if case .ok = self { return true }
        return false
    }
}

struct UsageWindow: Equatable, Identifiable {
    let id: String
    let label: String
    let usedFraction: Double?
    let resetsAt: Date?

    /// A window whose reset passed no longer exists; its value is stale.
    func hasExpired(at now: Date) -> Bool {
        resetsAt.map { $0 <= now } ?? false
    }

    static func defaultLabel(for id: String) -> String {
        switch id {
        case "five_hour": "5 horas"
        case "seven_day": "7 dias"
        default: id
        }
    }
}

struct ProviderSnapshot: Equatable, Identifiable {
    let id: ProviderID
    let displayName: String
    let fidelity: Fidelity
    let status: ProviderStatus
    let windows: [UsageWindow]
    let headlineID: String?
    let hasData: Bool
    let observedAt: Date?

    var headline: UsageWindow? {
        if let headlineID, let match = windows.first(where: { $0.id == headlineID }) {
            return match
        }
        return windows.first
    }

    /// The same snapshot without the windows that expired by `now`; nil when
    /// none is left.
    func droppingExpiredWindows(at now: Date) -> ProviderSnapshot? {
        let current = windows.filter { !$0.hasExpired(at: now) }
        guard !current.isEmpty else { return nil }
        let headline = current.contains { $0.id == headlineID } ? headlineID : current.first?.id
        return ProviderSnapshot(
            id: id,
            displayName: displayName,
            fidelity: fidelity,
            status: status,
            windows: current,
            headlineID: headline,
            hasData: hasData,
            observedAt: observedAt
        )
    }
}

struct LegacyProvidersView: Decodable {
    let providers: [ProviderID: LegacyUsageView]

    init(providers: [ProviderID: LegacyUsageView]) {
        self.providers = providers
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKey.self)
        let providerContainer = try root.nestedContainer(keyedBy: ProviderID.self, forKey: .providers)
        var providers: [ProviderID: LegacyUsageView] = [:]
        for provider in ProviderID.allCases where providerContainer.contains(provider) {
            providers[provider] = try providerContainer.decode(LegacyUsageView.self, forKey: provider)
        }
        self.providers = providers
    }
}

private enum RootKey: String, CodingKey {
    case providers
}

struct LegacyUsageView: Decodable {
    let windows: [LegacyWindow]
    let ageSeconds: Int
    let stale: Bool
    let hasData: Bool
}

struct LegacyWindow: Decodable {
    let id: String
    let usedPercentage: Double?
    let resetsAt: TimeInterval
}

extension LegacyProvidersView {
    func canonicalSnapshots() -> [ProviderSnapshot] {
        ProviderID.active.map { provider in
            let usage = providers[provider] ?? LegacyUsageView(windows: [], ageSeconds: 0, stale: false, hasData: false)
            let status: ProviderStatus = usage.stale ? .stale(ageSeconds: usage.ageSeconds) : .ok
            let windows = usage.windows.map { window in
                UsageWindow(
                    id: window.id,
                    label: window.label,
                    usedFraction: window.usedPercentage.map { min(max($0 / 100, 0), 1) },
                    resetsAt: Date(timeIntervalSince1970: window.resetsAt)
                )
            }
            return ProviderSnapshot(
                id: provider,
                displayName: provider.displayName,
                fidelity: .legacy,
                status: status,
                windows: windows,
                headlineID: windows.first?.id,
                hasData: usage.hasData,
                observedAt: Date.now.addingTimeInterval(TimeInterval(-usage.ageSeconds))
            )
        }
    }
}

private extension LegacyWindow {
    var label: String { UsageWindow.defaultLabel(for: id) }
}
