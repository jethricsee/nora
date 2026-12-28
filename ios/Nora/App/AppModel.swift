import Foundation
import NoraCore
import Observation
import SwiftUI
import UIKit

/// App-wide state. One instance, injected through the environment.
@Observable
final class AppModel {
    enum Mode: String { case demo, ring }

    var snapshot: HealthSnapshot?
    var selectedDayID: String?
    var isRefreshing = false
    var banner: String?
    /// Bumped when the user imports/removes a custom 3D ring model.
    var modelRevision = 0
    /// True from pairing (or a cold launch with nothing cached) until the first data
    /// is in: the loading curtain covers the app meanwhile, so it never reveals an
    /// empty screen. Set in the same update as `mode`, so there's no frame without it.
    private(set) var awaitingFirstData = false
    /// True while the curtain is lifting away (about 1.3 s).
    private(set) var revealing = false
    private var coveredAt = Date.now
    private var hasRingSnapshot = false

    let ring = RingService()
    let accessories = AccessoryManager()
    let locator = RingLocator()
    let updates = UpdateChecker()
    let connection = RingConnection()
    let live = LiveFeed()
    /// Nora Intelligence (ChatGPT plan): daily summary and Ask Nora.
    let intelligence = Intelligence()

    // Persisted preferences.
    var finish: RingFinish {
        didSet {
            UserDefaults.standard.set(finish.rawValue, forKey: "finish")
            live.finish = finish
        }
    }
    var shape: RingModel {
        didSet { UserDefaults.standard.set(shape.rawValue, forKey: "shape") }
    }
    /// US ring size; sets the 3D ring's true inner diameter.
    var ringSize: Int {
        didSet { UserDefaults.standard.set(ringSize, forKey: "ringSize") }
    }
    var mode: Mode? {
        didSet { UserDefaults.standard.set(mode?.rawValue, forKey: "mode") }
    }
    var hasOnboarded: Bool { mode != nil }

    init() {
        RingTrace.record("Nora startup build=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?") iOS=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        let defaults = UserDefaults.standard
        let args = ProcessInfo.processInfo.arguments
        finish = RingFinish(rawValue: defaults.string(forKey: "finish") ?? "") ?? .silver
        shape = RingModel(rawValue: defaults.string(forKey: "shape") ?? "") ?? .ring4
        ringSize = defaults.object(forKey: "ringSize") as? Int ?? 9
        mode = Mode(rawValue: defaults.string(forKey: "mode") ?? "")

        // Launch arguments used by CI screenshots and demos:
        //   -NoraDemo YES            skip onboarding, demo data
        //   -NoraFinish gold         pick a finish
        //   -NoraOnboarding YES      force onboarding
        if args.contains("-NoraOnboarding") { mode = nil }
        else if defaults.bool(forKey: "NoraDemo") { mode = .demo }
        if let f = defaults.string(forKey: "NoraFinish").flatMap(RingFinish.init) { finish = f }
        live.finish = finish
        connection.locator = locator
        // Last-known data on the very first frame: the last few days only, which
        // decode in a moment. Decoding the whole history here held up the launch
        // animation; it loads off the main thread and fills in behind.
        if mode == .ring, let cached = SnapshotCache.loadRecent() ?? (SnapshotCache.hasRecent ? nil : SnapshotCache.load()) {
            snapshot = cached
            hasRingSnapshot = !cached.days.isEmpty
            if cached.days.count >= SnapshotCache.recentDays { loadFullCache(after: cached) }
        }
        if mode != nil && (snapshot == nil || args.contains("-NoraHoldCurtain")) { cover() }

        // Live must end the moment Nora stops being on screen, and before the process
        // goes away. The scene only reports active/background, so watch these too.
        let center = NotificationCenter.default
        _ = center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appBecameInactive() }
        }
        _ = center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appWillTerminate() }
        }
    }

    /// Swaps the first-frame snapshot (recent days) for the cached full history,
    /// decoded off the main thread, unless fresher data has arrived meanwhile.
    private func loadFullCache(after recent: HealthSnapshot) {
        Task {
            let full = await Task.detached(priority: .userInitiated) { SnapshotCache.load() }.value
            guard let full, full.days.count > recent.days.count, snapshot == recent else { return }
            snapshot = full
        }
    }

    var selectedDay: DayRecord? {
        guard let snapshot else { return nil }
        return snapshot.days.first { $0.id == selectedDayID } ?? snapshot.today
    }

    // MARK: Loading curtain

    private var coverID = 0
    private var restoredLiveHistory = false

    private func cover() {
        awaitingFirstData = true
        revealing = false
        coveredAt = .now
        coverID += 1
        let id = coverID
        // Never leave it up: after a while, reveal whatever is there — but not while
        // the ring is still visibly streaming history (a first sync can take a while).
        Task {
            try? await Task.sleep(for: .seconds(8))
            while id == coverID, awaitingFirstData,
                  (SyncMeter.shared.isActive && SyncMeter.shared.stage != .building) || stillFetchingFirstData,
                  Date.now.timeIntervalSince(coveredAt) < 180 {
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard id == coverID else { return }
            firstDataArrived()
        }
    }

    /// Nothing to show yet and the ring is still connecting or syncing: keep the
    /// curtain up rather than reveal an empty screen.
    private var stillFetchingFirstData: Bool {
        guard mode == .ring, snapshot?.days.isEmpty ?? true else { return false }
        switch connection.phase {
        case .connecting, .syncing: return true
        default: return false
        }
    }

    /// Pairing has started (after the system sheet): bring the curtain down over
    /// onboarding, ring in place, so the first sync plays out on it.
    func beginPairing() { cover() }

    /// Pairing failed: lift the curtain straight back off onboarding.
    func pairingFailed() {
        coverID += 1
        awaitingFirstData = false
        revealing = false
        SyncMeter.shared.end()
    }

    private func firstDataArrived() {
        guard hasOnboarded, awaitingFirstData, !revealing,
              !ProcessInfo.processInfo.arguments.contains("-NoraHoldCurtain") else { return }
        // Hold briefly so a fast load still reads as a deliberate reveal, not a flash.
        let wait = max(0, 0.6 - Date.now.timeIntervalSince(coveredAt))
        let id = coverID
        Task {
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard id == coverID, awaitingFirstData, !revealing else { return }
            revealing = true
            try? await Task.sleep(for: RevealCurtain.duration)
            guard id == coverID else { return }
            awaitingFirstData = false
            revealing = false
            if case .syncing = connection.phase, connection.isRunning {} else { SyncMeter.shared.end() }
        }
    }

    // MARK: Loading

    func load() async {
        Task { await updates.checkIfDue() }
        switch mode {
        case .demo, .none:
            snapshot = DemoData.snapshot()
            // Demo behaves like a connected ring: live from the moment it opens.
            if mode == .demo && !live.isActive { live.startDemo(baseline: snapshot?.baselines ?? .population) }
            if mode == .demo { firstDataArrived() }
        case .ring:
            if !restoredLiveHistory {
                restoredLiveHistory = true
                let recent = await LiveHeartRateStore.shared.recent()
                if mode == .ring {
                    live.restoreRecent(recent)
                    RingTrace.record("Restored saved live heart-rate samples: \(recent.count)")
                }
            }
            await loadFromDatabase()
            // Also covers a background relaunch by CoreBluetooth state restoration,
            // where the scene never becomes active.
            ensureRingConnection()
        }
    }

    /// Goals or units changed: rebuild the snapshot so scores, sentences and every
    /// figure pick them up.
    func preferencesChanged() {
        Task {
            if mode == .ring { await loadFromDatabase() } else { snapshot = DemoData.snapshot() }
        }
    }

    func prepareDesktopSharing() {
        Task { await loadFromDatabase() }
    }

    func refresh() async {
        guard mode == .ring else {
            snapshot = DemoData.snapshot()
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        // Prefer the always-on link, so only one session ever talks to the ring.
        if !connection.isRunning { ensureRingConnection() }
        if connection.isRunning {
            await connection.syncNow()          // reloads via onSynced; bounded
        } else if accessories.isRegistered {
            do { try await oneShotSync() } catch { banner = error.localizedDescription }
            await loadFromDatabase()
        }
    }

    /// A standalone sync over its own link, for when the always-on connection isn't
    /// running. While it runs, the connection may not start (and vice versa), so the
    /// ring never has two owners.
    private var oneShotSyncing = false
    private var connectionStartDeferred = false

    private func oneShotSync() async throws {
        guard !connection.isRunning, !oneShotSyncing, ring.activity == .idle else {
            throw RingService.ServiceError.busy
        }
        oneShotSyncing = true
        defer {
            oneShotSyncing = false
            if connectionStartDeferred {
                connectionStartDeferred = false
                ensureRingConnection()
            }
        }
        try await ring.sync()
    }

    private func loadFromDatabase() async {
        guard mode == .ring else { return }
        let path = RingService.databaseURL.path
        guard FileManager.default.fileExists(atPath: path) else {
            if !hasRingSnapshot {
                snapshot = HealthSnapshot(days: [], baselines: .population,
                                          device: DeviceStatus(name: "Your ring", lastSync: nil))
            }
            return
        }
        // Fresh phone steps first: the summary merges them hour by hour.
        await HealthSteps.export()
        // Minutes, so half-hour zones (India, Adelaide, Newfoundland…) get their own day boundaries.
        let tz = Int32(TimeZone.current.secondsFromGMT() / 60)
        let device = DeviceStatus(name: "Your ring", lastSync: RingService.lastSync)
        do {
            let built = try await Self.buildSnapshot(path: path, tz: tz, device: device)
            let fresh = built.snapshot
            guard mode == .ring, !fresh.days.isEmpty || !hasRingSnapshot else { return }
            snapshot = fresh
            if !fresh.days.isEmpty {
                hasRingSnapshot = true
                firstDataArrived()
                Task.detached(priority: .utility) { SnapshotCache.save(fresh) }
                // Health gets nights that are new or changed, when that's switched on.
                let health = Task { await HealthSleep.shared.send(fresh.days.compactMap(\.night)) }
                // In the background iOS suspends Nora as soon as this work ends, so wait.
                if UIApplication.shared.applicationState != .active { await health.value }
                // Uploads only when the history actually changed.
                Task { await RelayPublisher.shared.offerHistory(summary: built.summary, hourlyHR: built.hourly, days: fresh.days) }
            }
        } catch {
            if mode == .ring { banner = error.localizedDescription }
        }
    }

    /// Summary building walks the whole database — keep it off the main actor.
    @concurrent
    nonisolated private static func buildSnapshot(path: String, tz: Int32, device: DeviceStatus) async throws
        -> (snapshot: HealthSnapshot, summary: Data, hourly: Data) {
        let summary = Data(summaryJsonMinutes(dbPath: path, tzOffsetMinutes: tz).utf8)
        let hourly = Data(hourlyHrJsonMinutes(dbPath: path, tzOffsetMinutes: tz, days: 30).utf8)
        let liveHeartRate = await LiveHeartRateStore.shared.history()
        let snapshot = try SummaryAdapter.snapshot(summary: summary, hourlyHR: hourly, liveHeartRate: liveHeartRate, device: device)
        return (snapshot, summary, hourly)
    }

    // MARK: Live

    /// What the ring link is doing by design: live only while Nora is on screen and
    /// recently touched, passive (the ring's own readings) otherwise.
    private(set) var linkState = LinkModeState()
    var linkMode: LinkMode { linkState.mode(at: .now) }
    private var idleTimer: Task<Void, Never>?

    var isShowingLiveHeartRate: Bool {
        live.state == .streaming && (mode != .ring || (connection.liveEnabled && connection.isConnected && connection.liveIntended))
    }

    var liveStatusLabel: String {
        if mode == .ring {
            guard connection.liveEnabled else { return "Live paused" }
            switch connection.phase {
            case .retrying: return "Reconnecting"
            case .off, .connecting: return live.lastReadingAt == nil ? "Connecting to ring" : "Reconnecting"
            case .live, .paused, .syncing: break
            }
            if !connection.liveIntended { return "Ring readings" }
        }
        switch live.state {
        case .idle, .connecting: return mode == .ring ? "Starting live" : live.state.label
        case .noSignal: return "No pulse signal"
        default: return live.state.label
        }
    }

    /// Whether live is switched on (what the play/pause control shows), independent of
    /// whether beats are arriving right now (the link may be reconnecting).
    var liveSwitchedOn: Bool { mode == .ring ? connection.liveEnabled : live.isActive }

    func toggleLive() {
        if mode == .ring {
            connection.liveEnabled.toggle()
            noteInteraction()
            if connection.liveEnabled { ensureRingConnection() }
        } else if live.isActive {
            live.stop()
        } else {
            live.startDemo(baseline: snapshot?.baselines ?? .population)
        }
    }

    /// Make sure live is on (used when the Live screen opens).
    func ensureLive() {
        if mode == .ring {
            connection.liveEnabled = true
            noteInteraction()
            ensureRingConnection()
        } else if !live.isActive {
            live.startDemo(baseline: snapshot?.baselines ?? .population)
        }
    }

    /// The UI calls this on touches (taps, scrolls, gestures). Nora left open but
    /// untouched for 30 minutes drops live to passive until the next touch.
    func noteInteraction() {
        let now = Date.now
        // Cheap enough per gesture, but no need to re-plan for every scroll tick.
        if linkMode == .live, let touched = linkState.lastInteraction, now.timeIntervalSince(touched) < 30 { return }
        linkState.reduce(.interaction(at: now))
        applyLinkMode()
    }

    private func applyLinkMode() {
        linkState.reduce(.liveEnabled(connection.liveEnabled))
        linkState.reduce(.stayConnected(connection.backgroundMode == .stayLive))
        let now = Date.now
        connection.setLiveIntended(linkState.mode(at: now) == .live)
        idleTimer?.cancel()
        idleTimer = nil
        if let deadline = linkState.idleDeadline(at: now) {
            idleTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(1, deadline.timeIntervalSinceNow + 1)))
                guard !Task.isCancelled, let self else { return }
                RingTrace.record("No touches for 30 min: live drops to passive")
                self.applyLinkMode()
            }
        }
    }

    // MARK: Lifecycle — zero-tap sync

    /// Foreground: show cached data instantly, then connect (or reuse the open link)
    /// and go live; a due history sync runs alongside.
    func appBecameActive() {
        guard mode == .ring else { return }
        PhoneRelayHost.shared.resume()
        // Live has no off switch any more: on screen means live.
        if !connection.liveEnabled { connection.liveEnabled = true }
        linkState.reduce(.scene(.active, at: .now))
        connection.setForeground(true)
        applyLinkMode()
        live.refreshSignalState()
        sendWaitingNights()
        let reusedLink = connection.isConnected
        let queuedRefresh = connection.requestForegroundSync()
        ensureRingConnection()
        RingTrace.record("Foreground ring reusedLink=\(reusedLink) queuedRefresh=\(queuedRefresh)")
    }

    /// Nights Health couldn't take while the iPhone was locked go out without a new sync.
    private func sendWaitingNights() {
        let nights = snapshot?.days.compactMap(\.night) ?? []
        Task { await HealthSleep.shared.send(nights) }
    }

    /// Not on screen any more (Control Center, app switcher, locking): live ends now.
    func appBecameInactive() {
        guard linkState.scene == .active else { return }
        linkState.reduce(.scene(.inactive, at: .now))
        applyLinkMode()
    }

    /// Best effort before the process goes away: end live so the ring returns to its
    /// own mode even if nothing runs after this.
    func appWillTerminate() {
        linkState.reduce(.scene(.background, at: .now))
        applyLinkMode()
        connection.stop()
    }

    func prepareRingAtLaunch() {
        guard mode == .ring, connection.backgroundMode == .stayLive, RingService.peripheralID != nil else { return }
        // A (background) launch starts passive: `linkState` begins in `.background`,
        // so nothing goes live until the scene is actually active.
        applyLinkMode()
        RingTrace.record("App launch preparing restorable ring connection")
        ensureRingConnection()
    }

    /// The ring isn't registered with AccessorySetupKit, so the always-on link can't
    /// start. The UI shows a "Set up ring" banner that calls `setUpRing()`.
    private(set) var needsRingSetup = false
    /// The setup sheet is offered by itself at most once per launch.
    private var promptedRingSetup = false

    /// Shows the AccessorySetupKit sheet (from the "Set up ring" banner).
    func setUpRing() {
        guard mode == .ring, Keychain.loadKey() != nil else { return }
        Task {
            guard (try? await accessories.register(knownPeripheral: RingService.peripheralID,
                                                   name: "Oura \(shape.name)")) != nil else {
                needsRingSetup = !accessories.isRegistered
                return
            }
            UserDefaults.standard.set(true, forKey: "ask.prompted")
            needsRingSetup = false
            // Reconnect under the new registration.
            connection.stop()
            ensureRingConnection()
        }
    }

    private func ensureRingConnection() {
        guard mode == .ring, Keychain.loadKey() != nil else { return }
        // Default on: register the ring with AccessorySetupKit (one system sheet)
        // so iOS can bring Nora back for the ring even after a swipe-away.
        accessories.onNeedsRegistration = { [weak self] in
            guard let self else { return }
            self.needsRingSetup = true
            guard !self.promptedRingSetup, !UserDefaults.standard.bool(forKey: "ask.prompted") else { return }
            self.promptedRingSetup = true
            self.setUpRing()
        }
        accessories.onActivated = { [weak self] in self?.ensureRingConnection() }
        accessories.activate()
        guard accessories.isRegistered else { return }
        needsRingSetup = false
        // One owner at a time: wait for a standalone sync to finish first.
        guard !oneShotSyncing, ring.activity == .idle else {
            connectionStartDeferred = true
            return
        }
        if !connection.isRunning && awaitingFirstData && !SyncMeter.shared.isActive {
            SyncMeter.shared.begin()        // "Finding your ring" on the curtain
        }
        connection.start(
            feed: live,
            baseline: { [weak self] in self?.snapshot?.baselines ?? .population },
            onSynced: { [weak self] in await self?.reloadAfterSync() })
    }

    /// Background: live always ends (the ring goes back to its own mode). "Stay
    /// connected" keeps the link open for the ring's own readings and syncs; "Save
    /// battery" lets the ring go.
    func appWentBackground() {
        guard mode == .ring else { return }
        PhoneRelayHost.shared.suspend()
        linkState.reduce(.scene(.background, at: .now))
        applyLinkMode()
        connection.setForeground(false)
        let keepLink = connection.backgroundMode == .stayLive
        RingTrace.record("Background ring keepLink=\(keepLink) connected=\(connection.isConnected)")
        if keepLink {
            if accessories.isRegistered { ensureRingConnection() }
            return
        }
        connection.stop()
        live.detach()
    }

    /// Opportunistic background refresh (BGAppRefreshTask): one quick sync.
    func backgroundSync() async {
        guard mode == .ring, accessories.isRegistered else { return }
        await HealthSleep.shared.send(snapshot?.days.compactMap(\.night) ?? [])
        if connection.isRunning {
            if connection.isConnected,
               RingService.lastSync.map({ Date.now.timeIntervalSince($0) > 300 }) ?? true {
                await connection.syncNow()
            }
            return
        }
        _ = try? await oneShotSync()
        await loadFromDatabase()
    }

    private func reloadAfterSync() async {
        await loadFromDatabase()
        firstDataArrived()
    }

    // MARK: Onboarding

    func completeOnboarding(mode: Mode) {
        if !awaitingFirstData { cover() }
        self.mode = mode
        Task { await load() }
    }

    func resetApp() {
        connection.stop()
        live.stop()
        live.clearRingHistory()
        RelayPublisher.shared.disable()
        PhoneRelayHost.shared.stop()
        restoredLiveHistory = false
        ring.forget()
        SnapshotCache.clear()
        mode = nil
        snapshot = nil
        hasRingSnapshot = false
        awaitingFirstData = false
        revealing = false
    }
}
