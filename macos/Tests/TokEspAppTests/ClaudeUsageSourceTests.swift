import Foundation
import Testing
@testable import TokEspApp

private let start = Date(timeIntervalSince1970: 1_790_000_000)

private let usageBody = Data("""
{
  "five_hour": {"utilization": 21.0, "resets_at": "2026-09-22T21:30:00.010643+00:00"},
  "seven_day": {"utilization": 92.0, "resets_at": "2026-09-23T03:00:00.010662+00:00"}
}
""".utf8)

private let nearLimitUsageBody = Data("""
{
  "five_hour": {"utilization": 95.0, "resets_at": "2026-09-22T21:30:00.010643+00:00"},
  "seven_day": {"utilization": 92.0, "resets_at": "2026-09-23T03:00:00.010662+00:00"}
}
""".utf8)

/// Counts calls and serves scripted HTTP answers to the provider.
private final class FakeClaude: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests = 0
    private var _tokenReads = 0
    var token = "token-a"
    var status = 200
    var retryAfter: String?
    var body = usageBody

    var requests: Int { lock.withLock { _requests } }
    var tokenReads: Int { lock.withLock { _tokenReads } }

    func readToken() -> String? {
        lock.withLock { _tokenReads += 1 }
        return token
    }

    func send(_ request: URLRequest) -> (Data, URLResponse) {
        lock.withLock { _requests += 1 }
        let headers = retryAfter.map { ["Retry-After": $0] }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        return (status == 200 ? body : Data(), response)
    }
}

private struct Fixture {
    let fake = FakeClaude()
    let directory: URL
    let statusline: ClaudeReadingFile
    let pollCache: ClaudeReadingFile
    let provider: ClaudeUsageProvider

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        statusline = ClaudeReadingFile(url: directory.appending(path: "claude-statusline.json"))
        pollCache = ClaudeReadingFile(url: directory.appending(path: "claude-poll.json"), fidelity: .derived)
        let fake = fake
        provider = ClaudeUsageProvider(
            statusline: statusline,
            pollCache: pollCache,
            gate: ClaudePollGate(suiteName: "tokesp-tests-\(UUID().uuidString)"),
            readToken: { fake.readToken() },
            send: { fake.send($0) }
        )
    }

    /// Writes the file exactly as collector/statusline.sh does.
    func writeStatusline(
        observedAt: Date,
        fiveHour: Int = 30,
        includeFiveHour: Bool = true,
        fiveHourResetsAt: Int = 1_790_112_600
    ) throws {
        let fiveHourWindow = includeFiveHour
            ? #"{"id":"five_hour","usedPercentage":\#(fiveHour),"resetsAt":\#(fiveHourResetsAt)},"#
            : ""
        let json = """
        {"provider":"claude-code","source":"mac","observedAt":\(Int(observedAt.timeIntervalSince1970)),\
        "windows":[\(fiveHourWindow)\
        {"id":"seven_day","usedPercentage":92,"resetsAt":1790132400}],"fingerprint":"x"}
        """
        try Data(json.utf8).write(to: statusline.url)
    }
}

@Test("polls when the reserve is due even with a fresh statusline")
func pollsWhenReserveIsDueWithFreshStatusline() async throws {
    let fixture = try Fixture()
    try fixture.writeStatusline(observedAt: start.addingTimeInterval(-60))

    let snapshot = try await fixture.provider.fetch(now: start)

    #expect(snapshot.windows.first?.usedFraction == 0.21)
    #expect(snapshot.status == .ok)
    #expect(fixture.fake.requests == 1)
    #expect(fixture.fake.tokenReads == 1)
}

@Test("polls when a fresh statusline reading omits a subscription window")
func pollsWhenFreshStatuslineIsIncomplete() async throws {
    let fixture = try Fixture()
    try fixture.writeStatusline(observedAt: start.addingTimeInterval(-60), includeFiveHour: false)

    let snapshot = try await fixture.provider.fetch(now: start)

    #expect(snapshot.windows.count == 2)
    #expect(snapshot.windows.first?.id == "five_hour")
    #expect(snapshot.windows.first?.usedFraction == 0.21)
    #expect(snapshot.windows.last?.id == "seven_day")
    #expect(snapshot.windows.last?.usedFraction == 0.92)
    #expect(fixture.fake.requests == 1)
}

@Test("polls weekly near-limit usage every minute")
func pollsWhenStatuslineIsOld() async throws {
    let fixture = try Fixture()
    try fixture.writeStatusline(observedAt: start.addingTimeInterval(-3_600))

    let polled = try await fixture.provider.fetch(now: start)
    let waiting = try await fixture.provider.fetch(now: start.addingTimeInterval(59))
    let again = try await fixture.provider.fetch(now: start.addingTimeInterval(60))

    #expect(polled.windows.first?.usedFraction == 0.21)
    #expect(waiting.windows.first?.usedFraction == 0.21)
    #expect(again.windows.first?.usedFraction == 0.21)
    #expect(fixture.fake.requests == 2)
}

@Test("refreshes near-limit Claude usage after one minute")
func refreshesNearLimitUsage() async throws {
    let fixture = try Fixture()
    fixture.fake.body = nearLimitUsageBody

    _ = try await fixture.provider.fetch(now: start)
    let refreshed = try await fixture.provider.fetch(now: start.addingTimeInterval(61))

    #expect(refreshed.windows.first?.usedFraction == 0.95)
    #expect(fixture.fake.requests == 2)
}

@Test("keeps the last reading and backs off after a rate limit, even across restarts")
func backsOffAfterRateLimit() async throws {
    let fixture = try Fixture()
    try fixture.writeStatusline(observedAt: start.addingTimeInterval(-3_600))
    fixture.fake.status = 429
    fixture.fake.retryAfter = "0"

    let limited = try await fixture.provider.fetch(now: start)
    let waiting = try await fixture.provider.fetch(now: start.addingTimeInterval(120))
    fixture.fake.status = 200
    let retried = try await fixture.provider.fetch(now: start.addingTimeInterval(301))

    #expect(limited.windows.first?.usedFraction == 0.30)
    #expect(limited.status == .stale(ageSeconds: 3_600))
    #expect(waiting.status == .stale(ageSeconds: 3_720))
    #expect(retried.windows.first?.usedFraction == 0.21)
    #expect(fixture.fake.requests == 2)
}

@Test("does not retry a rejected token until Claude Code refreshes it")
func waitsForNewTokenAfterUnauthorized() async throws {
    let fixture = try Fixture()
    fixture.fake.status = 401

    await #expect(throws: ProviderFetchError.self) { try await fixture.provider.fetch(now: start) }
    fixture.fake.status = 200
    await #expect(throws: ProviderFetchError.self) { try await fixture.provider.fetch(now: start.addingTimeInterval(1_000)) }
    fixture.fake.token = "token-b"
    let refreshed = try await fixture.provider.fetch(now: start.addingTimeInterval(1_060))

    #expect(refreshed.windows.first?.usedFraction == 0.21)
    #expect(fixture.fake.requests == 2)
}

@Test("prefers a newer statusline reading over an older poll")
func prefersNewestReading() async throws {
    let fixture = try Fixture()
    _ = try await fixture.provider.fetch(now: start)
    try fixture.writeStatusline(observedAt: start.addingTimeInterval(10), fiveHour: 40)

    let snapshot = try await fixture.provider.fetch(now: start.addingTimeInterval(30))

    #expect(snapshot.windows.first?.usedFraction == 0.40)
    #expect(fixture.fake.requests == 1)
}

@Test("uses a newer statusline decrease within the same reset window")
func usesNewerStatuslineDecreaseWithinSameWindow() async throws {
    let fixture = try Fixture()
    _ = try await fixture.provider.fetch(now: start)
    try fixture.writeStatusline(observedAt: start.addingTimeInterval(10), fiveHour: 11)

    let snapshot = try await fixture.provider.fetch(now: start.addingTimeInterval(30))

    #expect(snapshot.windows.first?.id == "five_hour")
    #expect(snapshot.windows.first?.usedFraction == 0.11)
    #expect(fixture.fake.requests == 1)
}

@Test("drops a saved window whose reset already passed")
func dropsExpiredSavedWindow() async throws {
    let fixture = try Fixture()
    try fixture.writeStatusline(
        observedAt: start.addingTimeInterval(-60),
        fiveHour: 99,
        fiveHourResetsAt: Int(start.timeIntervalSince1970) - 60
    )
    fixture.fake.status = 500

    let snapshot = try await fixture.provider.fetch(now: start)

    #expect(snapshot.windows.map(\.id) == ["seven_day"])
    #expect(fixture.fake.requests == 1)
}

@Test("a window taken from an older reading keeps that reading's age")
func doesNotRejuvenateOlderWindow() async throws {
    let fixture = try Fixture()
    try fixture.pollCache.write(ClaudeReading(
        windows: [UsageWindow(id: "five_hour", label: "5 horas", usedFraction: 0.8, resetsAt: start.addingTimeInterval(3_600))],
        observedAt: start.addingTimeInterval(-3_600),
        fidelity: .derived
    ))
    try fixture.writeStatusline(observedAt: start.addingTimeInterval(-60), includeFiveHour: false)
    fixture.fake.status = 500

    let snapshot = try await fixture.provider.fetch(now: start)

    #expect(snapshot.status == .stale(ageSeconds: 3_600))
    #expect(snapshot.observedAt == start.addingTimeInterval(-3_600))
}

@Test("a newer lower reading wins over an older higher one")
func newerLowerReadingWins() async throws {
    let fixture = try Fixture()
    try fixture.pollCache.write(ClaudeReading(
        windows: [
            UsageWindow(id: "five_hour", label: "5 horas", usedFraction: 0.95, resetsAt: Date(timeIntervalSince1970: 1_790_112_600)),
            UsageWindow(id: "seven_day", label: "7 dias", usedFraction: 0.92, resetsAt: Date(timeIntervalSince1970: 1_790_132_400)),
        ],
        observedAt: start.addingTimeInterval(-120),
        fidelity: .derived
    ))
    try fixture.writeStatusline(observedAt: start.addingTimeInterval(-60), fiveHour: 4)
    fixture.fake.status = 500

    let snapshot = try await fixture.provider.fetch(now: start)

    #expect(snapshot.windows.first?.usedFraction == 0.04)
}

@Test("an idle five-hour window without a reset time is read as zero usage")
func readsFiveHourWithoutResetTime() throws {
    let body = Data("""
    {"five_hour": {"utilization": 0.0, "resets_at": null},
     "seven_day": {"utilization": 100.0, "resets_at": "2026-12-03T12:00:00.486720+00:00"}}
    """.utf8)

    let windows = try JSONDecoder().decode(ClaudeUsage.self, from: body).windows

    #expect(windows.map(\.id) == ["five_hour", "seven_day"])
    #expect(windows[0].usedFraction == 0)
    #expect(windows[0].resetsAt == nil)
    #expect(windows[1].usedFraction == 1)
}

private func credentials(token: String, expiresAt: Double) -> Data {
    Data(#"{"claudeAiOauth":{"accessToken":"\#(token)","expiresAt":\#(Int(expiresAt * 1000))}}"#.utf8)
}

@Test("looks up the current user's Keychain item first, then the legacy one")
func keychainLookupsPreferTheUserAccount() {
    #expect(KeychainReader.lookups(account: "someone") == [
        ["find-generic-password", "-s", "Claude Code-credentials", "-a", "someone", "-w"],
        ["find-generic-password", "-s", "Claude Code-credentials", "-w"],
    ])
    #expect(KeychainReader.lookups(account: "") == [
        ["find-generic-password", "-s", "Claude Code-credentials", "-w"],
    ])
}

@Test("uses the account item and never reads the legacy one when it is valid")
func keychainUsesValidAccountItem() throws {
    var reads: [[String]] = []
    let token = try KeychainReader.claudeAccessToken(account: "someone", now: start) { arguments in
        reads.append(arguments)
        return arguments.contains("-a")
            ? credentials(token: "fresh", expiresAt: start.timeIntervalSince1970 + 3_600)
            : credentials(token: "stale", expiresAt: start.timeIntervalSince1970 - 3_600)
    }

    #expect(token == "fresh")
    #expect(reads.count == 1)
}

@Test("falls back to the legacy item when the account item is missing")
func keychainFallsBackToLegacyItem() throws {
    let token = try KeychainReader.claudeAccessToken(account: "someone", now: start) { arguments in
        arguments.contains("-a") ? nil : credentials(token: "legacy", expiresAt: start.timeIntervalSince1970 + 3_600)
    }

    #expect(token == "legacy")
}

@Test("prefers an unexpired legacy item over an expired account item")
func keychainSkipsExpiredAccountItem() throws {
    let token = try KeychainReader.claudeAccessToken(account: "someone", now: start) { arguments in
        arguments.contains("-a")
            ? credentials(token: "expired", expiresAt: start.timeIntervalSince1970 - 60)
            : credentials(token: "legacy", expiresAt: start.timeIntervalSince1970 + 3_600)
    }

    #expect(token == "legacy")
}

@Test("asks to sign in when no Keychain item exists")
func keychainWithoutItemsNeedsAuth() {
    #expect(throws: ProviderFetchError.self) {
        try KeychainReader.claudeAccessToken(account: "someone", now: start) { _ in nil }
    }
}
