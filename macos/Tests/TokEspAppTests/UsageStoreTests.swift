import Foundation
import Testing
@testable import TokEspApp

private let now = Date(timeIntervalSince1970: 1_796_000_000)

private func claude(
    usedFraction: Double,
    observedAt: Date,
    resetsAt: Date = now.addingTimeInterval(3_600),
    status: ProviderStatus = .ok
) -> ProviderSnapshot {
    let windows = [UsageWindow(id: "five_hour", label: "5 horas", usedFraction: usedFraction, resetsAt: resetsAt)]
    return ProviderSnapshot(
        id: .claude,
        displayName: "Claude",
        fidelity: .official,
        status: status,
        windows: windows,
        headlineID: "five_hour",
        hasData: true,
        observedAt: observedAt
    )
}

@MainActor
private func current(_ store: UsageStore) -> ProviderSnapshot? {
    store.snapshots.first { $0.id == .claude }
}

@MainActor
@Test("keeping the last reading drops windows whose reset already passed")
func preserveLastGoodDropsExpiredWindows() {
    let store = UsageStore()
    let windows = [
        UsageWindow(id: "five_hour", label: "5 horas", usedFraction: 0.97, resetsAt: now.addingTimeInterval(-60)),
        UsageWindow(id: "seven_day", label: "7 dias", usedFraction: 0.40, resetsAt: now.addingTimeInterval(86_400)),
    ]
    store.apply(ProviderSnapshot(id: .claude, displayName: "Claude", fidelity: .official, status: .ok, windows: windows, headlineID: "five_hour", hasData: true, observedAt: now.addingTimeInterval(-600)))

    store.preserveLastGood(for: .claude, error: ProviderFetchError.unavailable("x"), now: now)

    #expect(current(store)?.windows.map(\.id) == ["seven_day"])
    #expect(current(store)?.headline?.id == "seven_day")
    #expect(current(store)?.status == .stale(ageSeconds: 600))
}

@MainActor
@Test("keeping the last reading with every window expired leaves no data")
func preserveLastGoodWithOnlyExpiredWindowsHasNoData() {
    let store = UsageStore()
    store.apply(claude(usedFraction: 0.97, observedAt: now.addingTimeInterval(-600), resetsAt: now.addingTimeInterval(-1)))

    store.preserveLastGood(for: .claude, error: ProviderFetchError.unavailable("x"), now: now)

    #expect(current(store)?.hasData == false)
    #expect(current(store)?.windows.isEmpty == true)
}

@MainActor
@Test("a fallback older than the current reading does not replace it")
func olderFallbackIsRejected() {
    let store = UsageStore()
    store.apply(claude(usedFraction: 0.05, observedAt: now))

    let applied = store.applyIfNewer(claude(usedFraction: 0.90, observedAt: now.addingTimeInterval(-3_600)), now: now)

    #expect(applied == false)
    #expect(current(store)?.headline?.usedFraction == 0.05)
}

@MainActor
@Test("a fallback with only expired windows is rejected")
func expiredFallbackIsRejected() {
    let store = UsageStore()

    let applied = store.applyIfNewer(claude(usedFraction: 0.90, observedAt: now, resetsAt: now.addingTimeInterval(-60)), now: now)

    #expect(applied == false)
    #expect(current(store)?.hasData == false)
}

@MainActor
@Test("a newer fallback is applied")
func newerFallbackIsApplied() {
    let store = UsageStore()
    store.apply(claude(usedFraction: 0.90, observedAt: now.addingTimeInterval(-3_600)))

    let applied = store.applyIfNewer(claude(usedFraction: 0.05, observedAt: now), now: now)

    #expect(applied)
    #expect(current(store)?.headline?.usedFraction == 0.05)
}

@MainActor
@Test("the retired Argon group is not listed")
func storeDoesNotListRetiredProviders() {
    #expect(!UsageStore().snapshots.map(\.id).contains(.antigravityArgon))
}

private struct FailingProvider: NativeUsageProvider {
    let id: ProviderID

    func fetch(now: Date) async throws -> ProviderSnapshot {
        throw ProviderFetchError.unavailable("falhou")
    }
}

private func legacyClaude(usedPercentage: Double, ageSeconds: Int, resetsAt: Date, stale: Bool = false) -> LegacyProvidersView {
    LegacyProvidersView(providers: [
        .claude: LegacyUsageView(
            windows: [LegacyWindow(id: "five_hour", usedPercentage: usedPercentage, resetsAt: resetsAt.timeIntervalSince1970)],
            ageSeconds: ageSeconds,
            stale: stale,
            hasData: true
        )
    ])
}

@MainActor
@Test("an older legacy Claude reading does not replace a newer lower one")
func controllerRejectsOlderLegacyFallback() async {
    let store = UsageStore()
    store.apply(claude(usedFraction: 0.05, observedAt: .now, resetsAt: .now.addingTimeInterval(3_600)))
    let legacy = legacyClaude(usedPercentage: 90, ageSeconds: 3_600, resetsAt: .now.addingTimeInterval(3_600))
    let controller = NativePollingController(
        providers: [FailingProvider(id: .claude)],
        store: store,
        loadLegacy: { legacy }
    )

    await controller.refresh()

    #expect(current(store)?.headline?.usedFraction == 0.05)
    #expect(current(store)?.fidelity == .official)
}

@MainActor
@Test("an expired legacy Claude reading is not shown")
func controllerRejectsExpiredLegacyFallback() async {
    let store = UsageStore()
    let legacy = legacyClaude(usedPercentage: 90, ageSeconds: 10, resetsAt: .now.addingTimeInterval(-60))
    let controller = NativePollingController(
        providers: [FailingProvider(id: .claude)],
        store: store,
        loadLegacy: { legacy }
    )

    await controller.refresh()

    #expect(current(store)?.hasData == false)
}

@MainActor
@Test("a newer legacy reading is still used when the provider fails")
func controllerUsesNewerLegacyFallback() async {
    let store = UsageStore()
    let legacy = legacyClaude(usedPercentage: 12, ageSeconds: 10, resetsAt: .now.addingTimeInterval(3_600))
    let controller = NativePollingController(
        providers: [FailingProvider(id: .claude)],
        store: store,
        loadLegacy: { legacy }
    )

    await controller.refresh()

    #expect(current(store)?.headline?.usedFraction == 0.12)
}

@MainActor
@Test("an old Claude fallback is rejected even when nothing is shown yet")
func oldClaudeFallbackIsRejectedOnEmptyStore() {
    let store = UsageStore()

    let applied = store.applyIfNewer(claude(usedFraction: 0.90, observedAt: now.addingTimeInterval(-3_600)), now: now)

    #expect(applied == false)
    #expect(current(store)?.hasData == false)
}

@MainActor
@Test("a near-limit Claude fallback older than a minute is rejected")
func nearLimitClaudeFallbackUsesTheShortInterval() {
    let store = UsageStore()

    let applied = store.applyIfNewer(claude(usedFraction: 0.95, observedAt: now.addingTimeInterval(-120)), now: now)

    #expect(applied == false)
}

@MainActor
@Test("a Claude fallback dated in the future is rejected")
func futureClaudeFallbackIsRejected() {
    let store = UsageStore()

    let applied = store.applyIfNewer(claude(usedFraction: 0.10, observedAt: now.addingTimeInterval(600)), now: now)

    #expect(applied == false)
}

@MainActor
@Test("a Claude fallback marked stale is rejected even when recent")
func staleClaudeFallbackIsRejected() {
    let store = UsageStore()

    let applied = store.applyIfNewer(claude(usedFraction: 0.10, observedAt: now.addingTimeInterval(-10), status: .stale(ageSeconds: 10)), now: now)

    #expect(applied == false)
}

@MainActor
@Test("a Claude reading past its refresh interval is not kept after a failure")
func claudeReadingIsDroppedAfterItsInterval() {
    let store = UsageStore()
    store.apply(claude(usedFraction: 0.30, observedAt: now.addingTimeInterval(-901)))

    store.preserveLastGood(for: .claude, error: ProviderFetchError.unavailable("x"), now: now)

    #expect(current(store)?.hasData == false)
    #expect(current(store)?.windows.isEmpty == true)
}

@MainActor
@Test("a stale legacy Claude reading is not shown by the controller")
func controllerRejectsStaleLegacyFallback() async {
    let store = UsageStore()
    let legacy = legacyClaude(usedPercentage: 12, ageSeconds: 5, resetsAt: .now.addingTimeInterval(3_600), stale: true)
    let controller = NativePollingController(
        providers: [FailingProvider(id: .claude)],
        store: store,
        loadLegacy: { legacy }
    )

    await controller.refresh()

    #expect(current(store)?.hasData == false)
}
