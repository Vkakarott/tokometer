import Combine
import Foundation

@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var snapshots: [ProviderSnapshot]
    @Published private(set) var updatedAt: Date?
    @Published private(set) var sourceMessage = "Aguardando serviço local"
    @Published private(set) var isDemoMode = false

    init() {
        snapshots = ProviderID.active.map {
            ProviderSnapshot(
                id: $0,
                displayName: $0.displayName,
                fidelity: .legacy,
                status: .error(reason: "Aguardando serviço local"),
                windows: [],
                headlineID: nil,
                hasData: false,
                observedAt: nil
            )
        }
    }

    func apply(_ view: LegacyProvidersView) {
        snapshots = view.canonicalSnapshots()
        updatedAt = .now
        sourceMessage = "Conectado ao serviço legado local"
    }

    func fail(with error: Error) {
        let message = error.localizedDescription
        snapshots = snapshots.map {
            ProviderSnapshot(
                id: $0.id,
                displayName: $0.displayName,
                fidelity: $0.fidelity,
                status: .error(reason: message),
                windows: $0.windows,
                headlineID: $0.headlineID,
                hasData: $0.hasData,
                observedAt: $0.observedAt
            )
        }
    }

    func setDemoMode(_ enabled: Bool) {
        isDemoMode = enabled
        guard enabled else {
            sourceMessage = "Aguardando serviço local"
            return
        }
        snapshots = [
            ProviderSnapshot(
                id: .claude,
                displayName: ProviderID.claude.displayName,
                fidelity: .manual,
                status: .ok,
                windows: [UsageWindow(id: "five_hour", label: "5 horas", usedFraction: 0.42, resetsAt: .now.addingTimeInterval(3_600))],
                headlineID: "five_hour",
                hasData: true,
                observedAt: .now
            ),
            ProviderSnapshot(
                id: .codex,
                displayName: ProviderID.codex.displayName,
                fidelity: .manual,
                status: .stale(ageSeconds: 1_260),
                windows: [UsageWindow(id: "seven_day", label: "7 dias", usedFraction: 0.78, resetsAt: .now.addingTimeInterval(86_400))],
                headlineID: "seven_day",
                hasData: true,
                observedAt: .now
            ),
            ProviderSnapshot(
                id: .cursor,
                displayName: ProviderID.cursor.displayName,
                fidelity: .manual,
                status: .ok,
                windows: [UsageWindow(id: "included", label: "Uso incluído", usedFraction: 0.21, resetsAt: .now.addingTimeInterval(172_800))],
                headlineID: "included",
                hasData: true,
                observedAt: .now
            ),
        ]
        updatedAt = .now
        sourceMessage = "Dados de demonstração"
    }

    func apply(_ snapshot: ProviderSnapshot) {
        snapshots = snapshots.map { $0.id == snapshot.id ? snapshot : $0 }
        updatedAt = .now
        sourceMessage = "Dados coletados localmente"
    }

    /// Applies a secondary reading (such as the legacy service) only when it is
    /// not older than what is shown, so an old high value never replaces a
    /// newer lower one. Expired windows are dropped first, and Claude must also
    /// be current (see `isCurrentEnough`).
    @discardableResult
    func applyIfNewer(_ snapshot: ProviderSnapshot, now: Date = .now) -> Bool {
        guard let current = snapshot.droppingExpiredWindows(at: now),
              current.isCurrentEnough(at: now, asFallback: true),
              let observedAt = current.observedAt else { return false }
        if let shown = snapshots.first(where: { $0.id == snapshot.id }),
           shown.hasData, let shownAt = shown.observedAt, observedAt < shownAt {
            return false
        }
        apply(current)
        return true
    }

    func preserveLastGood(for provider: ProviderID, error: Error, now: Date = .now) {
        let message = error.localizedDescription
        snapshots = snapshots.map { stored in
            guard stored.id == provider else { return stored }
            let kept = stored.droppingExpiredWindows(at: now).flatMap { $0.isCurrentEnough(at: now, asFallback: false) ? $0 : nil }
            let snapshot = kept ?? stored.withoutData
            guard snapshot.hasData, let observedAt = snapshot.observedAt else {
                return ProviderSnapshot(
                    id: snapshot.id,
                    displayName: snapshot.displayName,
                    fidelity: snapshot.fidelity,
                    status: .error(reason: message),
                    windows: snapshot.windows,
                    headlineID: snapshot.headlineID,
                    hasData: false,
                    observedAt: nil
                )
            }
            let age = max(0, Int(now.timeIntervalSince(observedAt)))
            return ProviderSnapshot(
                id: snapshot.id,
                displayName: snapshot.displayName,
                fidelity: snapshot.fidelity,
                status: .stale(ageSeconds: age),
                windows: snapshot.windows,
                headlineID: snapshot.headlineID,
                hasData: true,
                observedAt: observedAt
            )
        }
        sourceMessage = message
    }
}

private extension ProviderSnapshot {
    /// Claude changes within minutes and has a direct source, so a reading past
    /// its refresh interval, dated in the future, or (as a fallback) already
    /// flagged stale is dropped rather than shown. Other providers keep their
    /// last value.
    func isCurrentEnough(at now: Date, asFallback: Bool) -> Bool {
        guard id == .claude else { return true }
        guard let observedAt, observedAt <= now else { return false }
        if asFallback, case .stale = status { return false }
        return now.timeIntervalSince(observedAt) < ClaudePollGate.interval(for: windows)
    }

    var withoutData: ProviderSnapshot {
        ProviderSnapshot(id: id, displayName: displayName, fidelity: fidelity, status: status, windows: [], headlineID: nil, hasData: false, observedAt: nil)
    }
}

@MainActor
final class PollingController {
    private let provider: LegacySnapshotProvider
    private let store: UsageStore
    private var task: Task<Void, Never>?

    init(provider: LegacySnapshotProvider, store: UsageStore) {
        self.provider = provider
        self.store = store
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    func refresh() async {
        guard !store.isDemoMode else { return }
        do {
            store.apply(try await provider.load())
        } catch {
            store.fail(with: error)
        }
    }
}
