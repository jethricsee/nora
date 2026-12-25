import Foundation
import NoraCore
import Observation

/// Owns every conversation with the physical ring. Each operation opens a link,
/// runs one Rust `RingSession` over it, and always closes the link afterwards.
@Observable
final class RingService {
    enum Activity: Equatable {
        case idle
        case pairing
        case syncing(String)
        case live
    }

    private(set) var activity: Activity = .idle
    private(set) var lastError: String?


    static var databaseURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ring.sqlite")
    }

    static var peripheralID: UUID? {
        get { UserDefaults.standard.string(forKey: "ring.peripheral").flatMap(UUID.init) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "ring.peripheral") }
    }

    // MARK: Pair

    /// Pairs a factory-reset ring (minting a key) or verifies a supplied key.
    /// Returns the ring's serial; the key is saved to the Keychain before returning.
    func pair(existingKey: String?, peripheralID: UUID) async throws -> String {
        activity = .pairing
        defer { activity = .idle }
        let meter = SyncMeter.shared
        if existingKey != nil { meter.begin() }
        do {
            guard let key = existingKey else { return try await installNewKey(peripheralID: peripheralID) }
            return try await withSession(peripheralID: peripheralID, preferFreshAdvertisement: true) { session in
                // A key from the official app: prove it authenticates by syncing —
                // which also pulls the ring's whole history in one go.
                _ = try await session.sync(dbPath: Self.databaseURL.path, keyHex: key,
                                           progress: ProgressBridge { [weak self] stage, _, events in
                                               guard let self, self.activity != .idle else { return }
                                               meter.report(stage: stage, events: events)
                                               self.activity = .syncing(Self.describe(stage: stage, events: events))
                                           })
                try Keychain.saveKey(key)
                UserDefaults.standard.set(Date.now, forKey: "ring.lastSync")
                meter.building()
                return "Ring"
            }
        } catch {
            meter.end()
            throw error
        }
    }

    /// Installs a new key on a factory-reset ring. The key is stored first, and the
    /// same key is used for every retry: a ring can take the key and then drop the
    /// link (iOS's Bluetooth pairing prompt can also outlast the first attempt), and
    /// the retry then only has to prove that the key works.
    private func installNewKey(peripheralID: UUID) async throws -> String {
        let earlier = Keychain.loadPendingKey()
        let key = try earlier ?? Keychain.makePendingKey()
        let attempts = 3
        var attempt = 1
        while true {
            let ringMayHoldKey = attempt > 1 || earlier != nil
            do {
                let serial = try await withSession(peripheralID: peripheralID,
                                                   preferFreshAdvertisement: attempt == 1) { session in
                    do {
                        return try await session.pair(existingKeyHex: key).serial
                    } catch let pairError {
                        RingTrace.record("Pair attempt failed: \(RingTrace.detail(pairError))")
                        guard ringMayHoldKey else { throw pairError }
                        do {
                            _ = try await session.sync(dbPath: Self.databaseURL.path, keyHex: key,
                                                       progress: ProgressBridge { _, _, _ in })
                        } catch {
                            throw pairError
                        }
                        return "Ring"
                    }
                }
                try Keychain.saveKey(key)
                Keychain.deletePendingKey()
                RingTrace.record("Direct pairing finished attempt=\(attempt)")
                return serial
            } catch {
                if error is CancellationError || attempt == attempts { throw error }
                if case RingLinkError.bluetoothUnavailable = error { throw error }
                RingTrace.record("Direct pairing retry after attempt \(attempt): \(RingTrace.detail(error))")
                attempt += 1
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: Sync

    @discardableResult
    func sync() async throws -> SyncReport {
        guard let key = Keychain.loadKey() else { throw ServiceError.notPaired }
        guard activity == .idle else { throw ServiceError.busy }
        activity = .syncing("Connecting")
        SyncMeter.shared.begin()
        RingTrace.tracesFrames = true
        defer {
            RingTrace.tracesFrames = false
            activity = .idle
            SyncMeter.shared.end()
        }
        do {
            let report = try await withSession(peripheralID: Self.peripheralID) { session in
                try await session.sync(dbPath: Self.databaseURL.path, keyHex: key,
                                       progress: ProgressBridge { [weak self] stage, _, events in
                                           self?.activity = .syncing(Self.describe(stage: stage, events: events))
                                           SyncMeter.shared.report(stage: stage, events: events)
                                       })
            }
            RingTrace.record("Sync features " + RingConnection.describe(report.features))
            lastError = nil
            UserDefaults.standard.set(Date.now, forKey: "ring.lastSync")
            return report
        } catch {
            RingTrace.record("Sync failed: \(RingTrace.detail(error))")
            lastError = error.localizedDescription
            throw error
        }
    }

    static var lastSync: Date? { UserDefaults.standard.object(forKey: "ring.lastSync") as? Date }

    private static func describe(stage: String, events: UInt32) -> String {
        switch stage {
        case "auth": "Authenticating"
        case "setup", "time": "Preparing"
        case "sync": events > 0 ? "Syncing \(events.formatted()) readings" : "Syncing"
        default: "Syncing"
        }
    }

    // MARK: Plumbing

    private func withSession<T>(
        peripheralID: UUID?,
        preferFreshAdvertisement: Bool = false,
        _ body: (RingSession) async throws -> T
    ) async throws -> T {
        let link = RingLink(preferredID: peripheralID, preferFreshAdvertisement: preferFreshAdvertisement)
        let connected = try await link.connect(timeout: preferFreshAdvertisement ? 45 : 30)
        RingTrace.record("Ring protocol transport ready")
        Self.peripheralID = connected.id
        let session = RingSession(writer: LinkWriter(link))
        let pump = Task.detached {
            for await f in link.frames { session.pushFrame(data: f) }
            if !Task.isCancelled { session.cancel(reason: "Bluetooth connection closed") }
        }
        defer {
            pump.cancel()
            link.disconnect()
        }
        return try await body(session)
    }

    func forget() {
        Keychain.deleteKey()
        Self.peripheralID = nil
        try? FileManager.default.removeItem(at: Self.databaseURL)
        // The core keeps finished nights' stages beside the database.
        try? FileManager.default.removeItem(at: Self.databaseURL.deletingPathExtension().appendingPathExtension("stages.json"))
        UserDefaults.standard.removeObject(forKey: "ring.lastSync")
    }

    enum ServiceError: LocalizedError {
        case notPaired, busy
        var errorDescription: String? {
            switch self {
            case .notPaired: "No ring is paired yet."
            case .busy: "The ring is busy — try again in a moment."
            }
        }
    }
}

// MARK: - Rust callback bridges (called on Rust worker threads)

nonisolated final class ProgressBridge: SyncProgressListener, @unchecked Sendable {
    private let handler: @MainActor (String, UInt64, UInt32) -> Void
    init(_ handler: @escaping @MainActor (String, UInt64, UInt32) -> Void) { self.handler = handler }

    func onProgress(stage: String, bytesLeft: UInt64, eventsSynced: UInt32) {
        // Diagnostics, not progress: trace them and keep them out of the sync stage.
        if stage.hasPrefix("sleep_check_status:") || stage.hasPrefix("feature_") || stage.hasPrefix("diag:") {
            RingTrace.record("Ring \(stage)")
            return
        }
        // Each stage and each history batch, so a failed sync shows how far it got.
        if stage == "sync" {
            RingTrace.record("Ring sync batch events=\(eventsSynced) bytesLeft=\(bytesLeft)")
        } else {
            RingTrace.record("Ring stage \(stage)")
        }
        let h = handler
        Task { @MainActor in h(stage, bytesLeft, eventsSynced) }
    }
}

nonisolated final class LiveBridge: LiveListener, @unchecked Sendable {
    private weak var feed: LiveFeed?
    private let sessionID: UUID
    private let onReady: @MainActor @Sendable () -> Void
    #if NORA_RING_TRACE
    private weak var traceLink: RingLink?
    #endif

    init(feed: LiveFeed, sessionID: UUID, traceLink: RingLink?, onReady: @escaping @MainActor @Sendable () -> Void) {
        self.feed = feed
        self.sessionID = sessionID
        self.onReady = onReady
        #if NORA_RING_TRACE
        self.traceLink = traceLink
        #endif
    }

    func onBeat(beat: LiveBeat) {
        #if NORA_RING_TRACE
        traceLink?.resetLiveNotificationTrace()
        #endif
        let box = UncheckedBox(beat)
        Task { @MainActor [weak feed, sessionID] in feed?.ingestRingBeat(box.value, sessionID: sessionID) }
    }

    func onMotion(motion: LiveMotion) {}

    func onState(state: String) {
        #if NORA_RING_TRACE
        switch state {
        case "ready": traceLink?.resetLiveNotificationTrace()
        case "no_signal", "keeping_sensor_warm": traceLink?.logLiveNotificationTrace(reason: state)
        default: break
        }
        #endif
        switch state {
        case "auth", "starting", "ready", "streaming", "no_signal", "keeping_sensor_warm",
             "live_sensor_configured", "live_sensor_check_failed", "stopped":
            RingTrace.record("Live stream state=\(state)")
        case _ where state == "live_restored" || state.hasPrefix("live_restore_failed"):
            // Teardown: whether the ring acknowledged going back to its own mode.
            RingTrace.record("Live stream state=\(state)")
        default:
            break
        }
        Task { @MainActor [weak feed, sessionID, onReady] in
            guard let feed, feed.ringSessionID == sessionID else { return }
            switch state {
            case "auth": feed.update(state: .connecting)
            case "starting": feed.update(state: .waitingForSignal)
            case "ready": onReady()
            case "no_signal": feed.update(state: .noSignal)
            default: break
            }
        }
    }
}

/// Carries a value the generated (Swift 5) bindings didn't mark Sendable across to
/// the main actor. Only used for plain value records.
nonisolated struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
