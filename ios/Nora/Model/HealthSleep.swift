import Foundation
import HealthKit
import Observation
import UIKit

/// Sends each night to the Health app: time in bed, awake, and asleep by stage.
///
/// Stages are Nora's estimate, like every tracker's without brain waves. A night Nora
/// later revises replaces its earlier version, so nothing is counted twice.
///
/// Health is closed while the iPhone is locked: a night can still be added, but not
/// replaced. A night first seen then is added and marked, and everything else waits for
/// the next chance: the unlock itself, Nora opening, or a later sync.
@Observable
final class HealthSleep {
    static let shared = HealthSleep()

    enum Status: Equatable {
        case off, sending, waiting, denied
        case sent(asleep: TimeInterval, wake: Date)
        case failed(String)
    }

    private(set) var isEnabled = UserDefaults.standard.bool(forKey: HealthSleep.enabledKey)
    private(set) var status: Status = .off

    private static let enabledKey = "health.sleepEnabled"
    /// Night id → fingerprint of what was last written for it.
    private static let writtenKey = "health.sleepWritten"
    private static let keptNights = 90
    /// Prefix of a night added while locked, so it is written again properly later.
    private static let lockedMark = "locked|"

    private var sending = false
    private var queued: [SleepNight]?
    /// The last nights offered, for another try once the iPhone is unlocked.
    private var latest: [SleepNight] = []

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    private init() {
        if isEnabled { status = .waiting }
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                let health = HealthSleep.shared
                Task { await health.send(health.latest) }
            }
        }
    }

    var caption: String {
        switch status {
        case .off: "Hours slept, after each sync"
        case .sending: "Sending…"
        case .waiting: "On. Sends after your next sync"
        case .denied: "Not allowed. Turn on Nora in the Health app"
        case .sent(let asleep, let wake):
            "Sent \(Format.duration(asleep)) for \(wake.formatted(.dateTime.month(.abbreviated).day()))"
        case .failed(let reason): reason
        }
    }

    /// Asks for permission, then sends every finished night Nora has.
    func turnOn(nights: [SleepNight]) async {
        guard Self.isAvailable else { return }
        status = .sending
        do {
            try await HealthSleepWriter.requestAccess()
        } catch {
            RingTrace.record("Health sleep authorization failed error=\(RingTrace.error(error))")
            setEnabled(false)
            status = .failed("This copy of Nora can't use Apple Health")
            return
        }
        guard HealthSleepWriter.isAllowed else {
            setEnabled(false)
            status = .denied
            return
        }
        setEnabled(true)
        status = .waiting
        await send(nights)
    }

    /// Stops sending. Nights already in Health stay there.
    func turnOff() {
        setEnabled(false)
        queued = nil
        status = .off
    }

    /// Sends nights that are new or changed. Called after every sync, when Nora opens and
    /// when the iPhone is unlocked; does nothing when Health is up to date.
    func send(_ nights: [SleepNight]) async {
        guard isEnabled, Self.isAvailable, !nights.isEmpty else { return }
        latest = nights
        guard !sending else {
            queued = nights
            return
        }
        sending = true
        defer { sending = false }
        var next: [SleepNight]? = nights
        while let batch = next, isEnabled {
            queued = nil
            await write(batch)
            next = queued
        }
    }

    private func write(_ nights: [SleepNight]) async {
        guard HealthSleepWriter.isAllowed else {
            status = .denied
            return
        }
        var written = UserDefaults.standard.dictionary(forKey: Self.writtenKey) as? [String: String] ?? [:]
        let entries = nights.compactMap(HealthSleepEntry.init).sorted { $0.start < $1.start }
        let pending = entries.filter { written[$0.id] != $0.fingerprint }
        var waiting = 0
        for entry in pending {
            guard isEnabled else { return }
            let before = written[entry.id]
            var locked = !UIApplication.shared.isProtectedDataAvailable
            do {
                if !locked {
                    status = .sending
                    do {
                        try await HealthSleepWriter.replace(entry)
                    } catch let error as HKError where error.code == .errorDatabaseInaccessible {
                        locked = true       // locked in the meantime
                    }
                }
                if locked {
                    guard before == nil else {
                        if before != Self.lockedMark + entry.fingerprint { waiting += 1 }
                        continue
                    }
                    try await HealthSleepWriter.add(entry)
                }
            } catch {
                RingTrace.record("Health sleep write failed error=\(RingTrace.error(error))")
                status = .failed("Couldn't send. Nora tries again after the next sync")
                return
            }
            written[entry.id] = (locked ? Self.lockedMark : "") + entry.fingerprint
            let kept = written.sorted { $0.key > $1.key }.prefix(Self.keptNights)
            written = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
            UserDefaults.standard.set(written, forKey: Self.writtenKey)
        }
        guard isEnabled else { return }
        if waiting > 0 {
            status = .waiting
        } else if let latest = entries.last {
            status = .sent(asleep: latest.asleep, wake: latest.end)
        } else {
            status = .waiting
        }
        if !pending.isEmpty { RingTrace.record("Health sleep nights pending=\(pending.count) waiting for unlock=\(waiting)") }
    }

    private func setEnabled(_ on: Bool) {
        isEnabled = on
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
    }
}

/// One night as Health stores it: the bed window, split into runs of one stage each.
nonisolated struct HealthSleepEntry: Sendable, Equatable {
    struct Run: Sendable, Equatable {
        let stage: SleepStage
        let start: Date
        var end: Date
        var asleep: Bool { stage != .awake }
    }

    let id: String
    let start: Date
    let end: Date
    let runs: [Run]

    /// Nil unless the whole night is staged, so a partial night never reads as short.
    init?(_ night: SleepNight) {
        guard night.hasCompleteStaging, night.end > night.start,
              night.end <= Date.now.addingTimeInterval(60) else { return nil }
        var runs: [Run] = []
        for segment in night.segments where segment.end > segment.start {
            if let last = runs.last, last.stage == segment.stage, abs(segment.start.timeIntervalSince(last.end)) <= 1 {
                runs[runs.count - 1].end = segment.end
            } else {
                runs.append(Run(stage: segment.stage, start: segment.start, end: segment.end))
            }
        }
        guard runs.contains(where: \.asleep) else { return nil }
        id = night.id
        start = night.start
        end = night.end
        self.runs = runs
    }

    var asleep: TimeInterval {
        runs.filter(\.asleep).reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
    }

    /// Changes whenever anything that would be written changes.
    var fingerprint: String {
        let parts = runs.map { "\($0.stage.rawValue):\(Int($0.start.timeIntervalSince1970))-\(Int($0.end.timeIntervalSince1970))" }
        return "\(Int(start.timeIntervalSince1970))-\(Int(end.timeIntervalSince1970))|" + parts.joined(separator: ",")
    }
}

/// The HealthKit calls. Everything HealthKit is created and used inside one function,
/// so nothing crosses between threads.
nonisolated enum HealthSleepWriter {
    static var isAllowed: Bool {
        HKHealthStore().authorizationStatus(for: HKCategoryType(.sleepAnalysis)) == .sharingAuthorized
    }

    static func requestAccess() async throws {
        let share: Set<HKSampleType> = [HKCategoryType(.sleepAnalysis)]
        try await HKHealthStore().requestAuthorization(toShare: share, read: [])
    }

    /// Removes what Nora wrote for this window, then writes the night. Only Nora's own
    /// entries can match: other apps' and the Apple Watch's sleep is never touched.
    static func replace(_ entry: HealthSleepEntry) async throws {
        let store = HKHealthStore()
        let type = HKCategoryType(.sleepAnalysis)
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForSamples(withStart: entry.start, end: entry.end, options: []),
        ])
        do {
            _ = try await store.deleteObjects(of: type, predicate: predicate)
        } catch let error as HKError where error.code == .errorNoData {
            // Nothing of ours there yet.
        }
        try await add(entry)
    }

    /// Writes the night. Works while the iPhone is locked too: Health keeps it aside and
    /// takes it in at the next unlock.
    static func add(_ entry: HealthSleepEntry) async throws {
        let store = HKHealthStore()
        let type = HKCategoryType(.sleepAnalysis)
        let metadata: [String: Any] = [HKMetadataKeyTimeZone: TimeZone.current.identifier]
        func sample(_ value: HKCategoryValueSleepAnalysis, _ start: Date, _ end: Date) -> HKCategorySample {
            HKCategorySample(type: type, value: value.rawValue, start: start, end: end, metadata: metadata)
        }
        var samples: [HKObject] = [sample(.inBed, entry.start, entry.end)]
        for run in entry.runs {
            let value: HKCategoryValueSleepAnalysis = switch run.stage {
            case .awake: .awake
            case .rem: .asleepREM
            case .light: .asleepCore
            case .deep: .asleepDeep
            }
            samples.append(sample(value, run.start, run.end))
        }
        try await store.save(samples)
    }
}
