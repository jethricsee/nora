import CoreBluetooth
import Observation

/// Finds the ring with a plain Bluetooth scan and remembers it.
///
/// This build does not use AccessorySetupKit: on some iPhones its picker never lists
/// a ring that is advertising normally. Scanning for the ring's own service finds the
/// same ring directly. The trade-off is that iOS no longer relaunches Nora for the
/// ring after the app is swiped away; opening Nora syncs as usual.
@Observable
final class AccessoryManager {
    private(set) var isRegistered = false
    private(set) var lastError: String?
    /// Called once when a ring's key exists but the ring itself isn't known yet.
    var onNeedsRegistration: (() -> Void)?
    /// Kept for the existing call site. A known ring needs no callback here: the
    /// caller checks `isRegistered` right after `activate()`.
    var onActivated: (() -> Void)?

    private var activated = false
    private var searching = false

    func activate() {
        let known = RingService.peripheralID != nil
        if isRegistered != known { isRegistered = known }
        guard !activated else { return }
        activated = true
        RingTrace.record("Direct pairing activate known=\(known)")
        guard !known else { return }
        Task { self.onNeedsRegistration?() }
    }

    /// Returns the ring's CoreBluetooth identifier, scanning for it when it isn't known.
    func register(knownPeripheral: UUID?, name: String) async throws -> UUID {
        if let knownPeripheral {
            remember(knownPeripheral)
            return knownPeripheral
        }
        guard !searching else { throw RingService.ServiceError.busy }
        searching = true
        defer { searching = false }
        do {
            let id = try await RingDiscovery().find()
            remember(id)
            return id
        } catch {
            lastError = error.localizedDescription
            RingTrace.record("Direct pairing search failed error=\(RingTrace.error(error))")
            throw error
        }
    }

    private func remember(_ id: UUID) {
        lastError = nil
        RingService.peripheralID = id
        isRegistered = true
    }
}

/// One search for a nearby ring: listens for the ring's service, then takes the
/// strongest signal heard, so the ring beside the phone wins over one further away.
nonisolated final class RingDiscovery: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    /// Everything below is confined to `queue`.
    private let queue = DispatchQueue(label: "nora.ring.discovery", qos: .userInitiated)
    private var central: CBCentralManager?
    private var continuation: CheckedContinuation<UUID, Error>?
    private var best: (id: UUID, signal: Int)?
    private var scanning = false

    private static let scanTimeout: TimeInterval = 60
    /// Covers the time the Bluetooth permission prompt is on screen as well.
    private static let overallTimeout: TimeInterval = 180
    private static let settleTime: TimeInterval = 2

    func find() async throws -> UUID {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UUID, Error>) in
                queue.async {
                    self.continuation = cont
                    RingTrace.record("Direct pairing search started")
                    self.central = CBCentralManager(
                        delegate: self, queue: self.queue,
                        options: [CBCentralManagerOptionShowPowerAlertKey: true])
                    self.queue.asyncAfter(deadline: .now() + Self.overallTimeout) {
                        self.fail(RingLinkError.notFound)
                    }
                }
            }
        } onCancel: {
            queue.async { self.fail(CancellationError()) }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        RingTrace.record("Direct pairing manager state=\(central.state)")
        switch central.state {
        case .poweredOn:
            // A ring iOS is already connected to doesn't advertise, so ask for it first.
            if let connected = central.retrieveConnectedPeripherals(withServices: [RingGATT.service]).first {
                RingTrace.record("Direct pairing found a ring iOS is already connected to")
                succeed(connected.identifier)
                return
            }
            guard !scanning else { return }
            scanning = true
            central.scanForPeripherals(withServices: [RingGATT.service],
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            queue.asyncAfter(deadline: .now() + Self.scanTimeout) {
                self.fail(RingLinkError.notFound)
            }
        case .poweredOff:
            scanning = false
            queue.asyncAfter(deadline: .now() + 3) {
                guard self.central?.state == .poweredOff else { return }
                self.fail(RingLinkError.bluetoothUnavailable("off"))
            }
        case .unauthorized:
            // The permission prompt may still be on screen.
            guard CBCentralManager.authorization != .notDetermined else { return }
            fail(RingLinkError.bluetoothUnavailable("not allowed for Nora"))
        case .unsupported:
            fail(RingLinkError.bluetoothUnavailable("not supported on this device"))
        default:
            scanning = false
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard continuation != nil else { return }
        guard advertisementData[CBAdvertisementDataIsConnectable] as? Bool != false else { return }
        let raw = RSSI.intValue
        let signal = (raw < 0 && raw > -110) ? raw : -110      // 127 = unavailable
        if let current = best {
            if signal > current.signal { best = (peripheral.identifier, signal) }
            return
        }
        best = (peripheral.identifier, signal)
        RingTrace.record("Direct pairing heard a ring RSSI=\(raw)")
        queue.asyncAfter(deadline: .now() + Self.settleTime) {
            if let id = self.best?.id { self.succeed(id) }
        }
    }

    // MARK: Finish (on `queue`)

    private func succeed(_ id: UUID) {
        guard let cont = continuation else { return }
        stop()
        cont.resume(returning: id)
    }

    private func fail(_ error: Error) {
        guard let cont = continuation else { return }
        stop()
        cont.resume(throwing: error)
    }

    private func stop() {
        continuation = nil
        if central?.isScanning == true { central?.stopScan() }
        central?.delegate = nil
        central = nil
    }
}
