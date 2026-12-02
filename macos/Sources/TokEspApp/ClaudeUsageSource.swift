import CryptoKit
import Foundation

/// Claude usage, from the two sources that exist.
///
/// `collector/statusline.sh` writes a file after every Claude Code reply, which
/// costs no request and is the documented data. The account usage route is a
/// fallback: it is undocumented, rate limited per token and its token is only
/// refreshed by Claude Code, so it is normally polled every 15 minutes and
/// every minute near a limit.
struct ClaudeUsageProvider: NativeUsageProvider {
    let statusline: ClaudeReadingFile
    let pollCache: ClaudeReadingFile
    let gate: ClaudePollGate
    let endpoint: URL
    let readToken: @Sendable () throws -> String?
    let send: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(
        statusline: ClaudeReadingFile = .statusline,
        pollCache: ClaudeReadingFile = .pollCache,
        gate: ClaudePollGate = ClaudePollGate(),
        endpoint: URL = URL(string: "https://api.anthropic.com/api/oauth/usage")!,
        readToken: @escaping @Sendable () throws -> String? = KeychainReader.claudeAccessToken,
        send: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    ) {
        self.statusline = statusline
        self.pollCache = pollCache
        self.gate = gate
        self.endpoint = endpoint
        self.readToken = readToken
        self.send = send
    }

    var id: ProviderID { .claude }

    func fetch(now: Date) async throws -> ProviderSnapshot {
        let known = newestReading(now: now)
        if let known, known.isFresh(at: now), known.hasSubscriptionWindows,
           !gate.isOpen(at: now, knownWindows: known.windows) {
            return snapshot(known, now: now)
        }
        do {
            return snapshot(try await poll(now: now, knownWindows: known?.windows ?? []), now: now)
        } catch {
            guard let known else { throw error }
            return snapshot(known, now: now)
        }
    }

    /// Each window comes from the newest reading that has it, so a newer lower
    /// value always beats an older higher one. Windows whose reset passed are
    /// dropped, and the result is as old as the oldest reading it used: an old
    /// window never looks fresh because a newer file supplied the others.
    private func newestReading(now: Date) -> ClaudeReading? {
        let readings = [statusline.read(), pollCache.read()].compactMap { $0 }
        guard let newest = readings.max(by: { $0.observedAt < $1.observedAt }) else { return nil }
        let candidates = readings.flatMap { reading in
            reading.windows
                .filter { !$0.hasExpired(at: now) }
                .map { (window: $0, observedAt: reading.observedAt) }
        }
        let chosen = Dictionary(grouping: candidates, by: { $0.window.id })
            .values
            .compactMap { $0.max { $0.observedAt < $1.observedAt } }
            .sorted { $0.window.id < $1.window.id }
        guard let oldest = chosen.map(\.observedAt).min() else { return nil }
        return ClaudeReading(windows: chosen.map(\.window), observedAt: oldest, fidelity: newest.fidelity)
    }

    private func poll(now: Date, knownWindows: [UsageWindow]) async throws -> ClaudeReading {
        guard gate.isOpen(at: now, knownWindows: knownWindows) else {
            throw ProviderFetchError.unavailable("Aguardando dados do Claude Code")
        }
        guard let token = try readToken(), !token.isEmpty else {
            throw ProviderFetchError.needsAuth("Entre novamente no Claude Code")
        }
        let tokenID = ClaudePollGate.tokenID(token)
        guard !gate.rejects(tokenID) else {
            throw ProviderFetchError.needsAuth("Entre novamente no Claude Code")
        }
        let windows = try await requestWindows(token: token, tokenID: tokenID, now: now)
        gate.recordSuccess(at: now, windows: windows)
        let reading = ClaudeReading(windows: windows, observedAt: now, fidelity: .derived)
        try? pollCache.write(reading)
        return reading
    }

    private func requestWindows(token: String, tokenID: String, now: Date) async throws -> [UsageWindow] {
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 10
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderFetchError.unavailable("Claude não respondeu")
        }
        switch http.statusCode {
        case 200: break
        case 401, 403:
            gate.reject(tokenID)
            throw ProviderFetchError.needsAuth("Entre novamente no Claude Code")
        case 429:
            let header = TimeInterval(http.value(forHTTPHeaderField: "Retry-After") ?? "")
            throw ProviderFetchError.rateLimited(retryAfter: gate.recordRateLimit(at: now, retryAfter: header))
        default:
            throw ProviderFetchError.unavailable("Claude indisponível (HTTP \(http.statusCode))")
        }
        let windows = try JSONDecoder().decode(ClaudeUsage.self, from: data).windows
        guard !windows.isEmpty else {
            throw ProviderFetchError.unsupported("O Claude não informou limites para esta conta")
        }
        return windows
    }

    private func snapshot(_ reading: ClaudeReading, now: Date) -> ProviderSnapshot {
        let age = Int(max(0, now.timeIntervalSince(reading.observedAt)))
        return ProviderSnapshot(
            id: id,
            displayName: id.displayName,
            fidelity: reading.fidelity,
            status: reading.isFresh(at: now) ? .ok : .stale(ageSeconds: age),
            windows: reading.windows,
            headlineID: reading.windows.first?.id,
            hasData: true,
            observedAt: reading.observedAt
        )
    }
}

struct ClaudeReading: Equatable {
    let windows: [UsageWindow]
    let observedAt: Date
    let fidelity: Fidelity

    func isFresh(at now: Date) -> Bool {
        now.timeIntervalSince(observedAt) < ClaudePollGate.interval(for: windows)
    }

    var hasSubscriptionWindows: Bool {
        let ids = Set(windows.map(\.id))
        return ids.contains("five_hour") && ids.contains("seven_day")
    }
}

/// The snapshot file shared with `collector/statusline.sh`, in the same shape
/// the collector posts to the backend.
struct ClaudeReadingFile: Sendable {
    let url: URL
    let fidelity: Fidelity

    static let statusline = ClaudeReadingFile(
        url: stateDirectory.appending(path: "claude-statusline.json"),
        fidelity: .official
    )
    static let pollCache = ClaudeReadingFile(
        url: stateDirectory.appending(path: "claude-poll.json"),
        fidelity: .derived
    )

    static var stateDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["TOKESP_STATE_DIR"] {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/tokesp")
    }

    init(url: URL, fidelity: Fidelity = .official) {
        self.url = url
        self.fidelity = fidelity
    }

    func read() -> ClaudeReading? {
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
        let windows = stored.windows.map(UsageWindow.init(stored:))
        guard !windows.isEmpty else { return nil }
        return ClaudeReading(windows: windows, observedAt: Date(timeIntervalSince1970: stored.observedAt), fidelity: fidelity)
    }

    func write(_ reading: ClaudeReading) throws {
        let stored = Stored(
            observedAt: reading.observedAt.timeIntervalSince1970,
            windows: reading.windows.map(Stored.Window.init(window:))
        )
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(stored).write(to: url, options: .atomic)
    }

    fileprivate struct Stored: Codable {
        let observedAt: TimeInterval
        let windows: [Window]

        struct Window: Codable {
            let id: String
            let usedPercentage: Double?
            let resetsAt: TimeInterval?

            init(window: UsageWindow) {
                id = window.id
                usedPercentage = window.usedFraction.map { $0 * 100 }
                resetsAt = window.resetsAt?.timeIntervalSince1970
            }
        }
    }
}

private extension UsageWindow {
    init(stored: ClaudeReadingFile.Stored.Window) {
        self.init(
            id: stored.id,
            label: UsageWindow.defaultLabel(for: stored.id),
            usedFraction: stored.usedPercentage.map { min(max($0 / 100, 0), 1) },
            resetsAt: stored.resetsAt.map(Date.init(timeIntervalSince1970:))
        )
    }
}

/// Keeps the undocumented usage route from being hammered: one poll per
/// interval, a wait after a rate limit, and no retry with a token the server
/// already rejected. Persisted, so restarting the app does not reset it.
struct ClaudePollGate: Sendable {
    static let standardInterval: TimeInterval = 15 * 60
    static let nearLimitInterval: TimeInterval = 60
    static let nearLimitThreshold = 0.9
    static let minimumBackoff: TimeInterval = 300
    static let maximumBackoff: TimeInterval = 3_600

    let suiteName: String?

    init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private var defaults: UserDefaults {
        suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    static func interval(for windows: [UsageWindow]) -> TimeInterval {
        windows.contains {
            ($0.id == "five_hour" || $0.id == "seven_day")
                && ($0.usedFraction ?? 0) >= nearLimitThreshold
        }
            ? nearLimitInterval
            : standardInterval
    }

    func isOpen(at now: Date, knownWindows: [UsageWindow]) -> Bool {
        guard now.timeIntervalSince1970 >= defaults.double(forKey: Key.backoffUntil) else { return false }
        if Self.interval(for: knownWindows) == Self.nearLimitInterval {
            return now.timeIntervalSince1970 >= defaults.double(forKey: Key.lastPoll) + Self.nearLimitInterval
        }
        return now.timeIntervalSince1970 >= defaults.double(forKey: Key.nextPoll)
    }

    func rejects(_ tokenID: String) -> Bool {
        defaults.string(forKey: Key.rejectedToken) == tokenID
    }

    func recordSuccess(at now: Date, windows: [UsageWindow]) {
        defaults.set(now.timeIntervalSince1970, forKey: Key.lastPoll)
        defaults.set(now.addingTimeInterval(Self.interval(for: windows)).timeIntervalSince1970, forKey: Key.nextPoll)
        defaults.removeObject(forKey: Key.backoffUntil)
        defaults.removeObject(forKey: Key.rejectedToken)
    }

    /// Anthropic answers with `Retry-After: 0` and keeps refusing, so a short
    /// wait is never honored as is. Returns the wait actually applied.
    func recordRateLimit(at now: Date, retryAfter: TimeInterval?) -> TimeInterval {
        let wait = min(max(retryAfter ?? 0, Self.minimumBackoff), Self.maximumBackoff)
        defaults.set(now.addingTimeInterval(wait).timeIntervalSince1970, forKey: Key.backoffUntil)
        return wait
    }

    func reject(_ tokenID: String) {
        defaults.set(tokenID, forKey: Key.rejectedToken)
    }

    /// Identifies a token without keeping it around.
    static func tokenID(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private enum Key {
        static let nextPoll = "claude.nextPollAt"
        static let lastPoll = "claude.lastPollAt"
        static let backoffUntil = "claude.backoffUntil"
        static let rejectedToken = "claude.rejectedToken"
    }
}

struct ClaudeUsage: Decodable {
    let fiveHour: Window?
    let sevenDay: Window?

    var windows: [UsageWindow] {
        [("five_hour", fiveHour), ("seven_day", sevenDay)].compactMap(UsageWindow.init(claude:))
    }

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
    }

    struct Window: Decodable {
        let utilization: Double?
        let resetsAt: String?

        enum CodingKeys: String, CodingKey {
            case utilization
            case resetsAt = "resets_at"
        }
    }
}

private extension UsageWindow {
    /// With no usage in the window yet, Claude sends `resets_at: null`: the
    /// window has not started, so 0% is kept without a made-up reset time.
    init?(claude source: (String, ClaudeUsage.Window?)) {
        guard let window = source.1, let utilization = window.utilization else { return nil }
        let reset = window.resetsAt.flatMap(ISO8601Date.parse)
        guard reset != nil || utilization == 0 else { return nil }
        self.init(
            id: source.0,
            label: UsageWindow.defaultLabel(for: source.0),
            usedFraction: min(max(utilization / 100, 0), 1),
            resetsAt: reset
        )
    }
}

struct ClaudeCredentials: Decodable {
    let claudeAiOauth: OAuth?

    struct OAuth: Decodable {
        let accessToken: String?
        /// Milliseconds since 1970.
        let expiresAt: Double?

        func isExpired(at now: Date) -> Bool {
            expiresAt.map { $0 / 1_000 <= now.timeIntervalSince1970 } ?? false
        }
    }
}

/// Claude Code keeps its login under the macOS user's account name. Several
/// items can share the service name (one created as account "unknown" by a run
/// without a resolved user), and `security` without `-a` returns whichever it
/// finds first, so the user's item is read first and the bare lookup is only a
/// fallback for older installs.
enum KeychainReader {
    static let service = "Claude Code-credentials"

    @Sendable
    static func claudeAccessToken() throws -> String? {
        try claudeAccessToken(account: NSUserName(), now: .now, read: runSecurity)
    }

    static func lookups(account: String) -> [[String]] {
        let bare = ["find-generic-password", "-s", service, "-w"]
        guard !account.isEmpty else { return [bare] }
        return [["find-generic-password", "-s", service, "-a", account, "-w"], bare]
    }

    /// The first unexpired token in lookup order; an expired one only when no
    /// item is valid, so the server still gets to reject it.
    static func claudeAccessToken(account: String, now: Date, read: ([String]) throws -> Data?) throws -> String? {
        var expired: String?
        for arguments in lookups(account: account) {
            guard let data = try read(arguments),
                  let oauth = try? JSONDecoder().decode(ClaudeCredentials.self, from: data).claudeAiOauth,
                  let token = oauth.accessToken, !token.isEmpty else { continue }
            if !oauth.isExpired(at: now) { return token }
            expired = expired ?? token
        }
        guard let expired else {
            throw ProviderFetchError.needsAuth("Autorize o acesso ao login do Claude Code")
        }
        return expired
    }

    /// Nil when `security` finds no matching item or access is refused.
    private static func runSecurity(_ arguments: [String]) throws -> Data? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}
