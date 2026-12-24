import NoraCore
import UIKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings. One screen and a bit: the ring up top, then a few short groups of
/// identical rows. Explanations live in the detail screens, not here.
struct RingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var confirmForget = false
    @State private var showFind = false
    @State private var share: RingDataShare?
    @State private var busyAction: RingDataAction?
    @State private var dataResult: DataResult?
    @State private var heroTaps: [Date] = []
    /// Debugging tools stay out of sight until unlocked: tap the ring card seven
    /// times, or long-press the version row.
    @AppStorage("nora.developerOptions") private var developerTools = false
    @AppStorage("liveActivity.enabled") private var liveActivityOn = true

    private struct DataResult: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    var body: some View {
        NavigationStack {
            List {
                heroSection
                ringSection
                liveSection
                if model.mode == .ring {
                    desktopSection
                    dataSection
                    if developerTools { developerSection }
                }
                Section("Intelligence") { IntelligenceSettingsRow() }
                    .listRowBackground(Palette.surface)
                Section {
                    NavigationLink {
                        ProfileView()
                    } label: {
                        SettingsRow(icon: "person.crop.circle", title: "About you",
                                    caption: Profile.isSet ? nil : "Set for accurate calories")
                    }
                    NavigationLink {
                        GoalsView()
                    } label: {
                        SettingsRow(icon: "target", title: "Goals and units")
                    }
                }
                .listRowBackground(Palette.surface)
                aboutSection
                forgetSection
            }
            .settingsList()
            .refreshable { if model.mode == .ring { await model.refresh() } }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .ringFinish(model.finish)
        .sheet(isPresented: $showFind) { FindRingView() }
        .sheet(item: $share) { item in
            RingDataShareSheet(document: item.url)
                .presentationDetents([.medium, .large])
                .onDisappear { try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent()) }
        }
        .alert(dataResult?.title ?? "", isPresented: Binding(
            get: { dataResult != nil },
            set: { if !$0 { dataResult = nil } }
        ), presenting: dataResult) { _ in
            Button("OK", role: .cancel) { dataResult = nil }
        } message: { result in
            Text(result.message)
        }
        .confirmationDialog(model.mode == .demo ? "Leave the demo?" : "Forget this ring?",
                            isPresented: $confirmForget, titleVisibility: .visible) {
            Button(model.mode == .demo ? "Leave demo" : "Forget ring and erase data", role: .destructive) {
                dismiss()
                model.resetApp()
            }
        } message: {
            if model.mode != .demo {
                Text("Removes the ring's key and all synced data from this iPhone. The ring itself is not reset.")
            }
        }
    }

    // MARK: Hero

    private var heroSection: some View {
        Section {
            RingCard(device: model.snapshot?.device, finish: model.finish, shape: model.shape,
                     usSize: model.ringSize, mode: model.mode, modelRevision: model.modelRevision,
                     battery: model.snapshot?.device.battery, connection: connectionStatus,
                     connected: model.mode != .ring || model.connection.isConnected)
                .onTapGesture { countHeroTap() }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
        }
    }

    private var connectionStatus: String {
        guard model.mode == .ring else { return "Demo" }
        let connection = model.connection
        if model.isRefreshing { return "Syncing" }
        if case .syncing = connection.phase { return "Syncing" }
        if connection.isConnected { return "Connected" }
        return connection.phase.label
    }

    private func countHeroTap() {
        let now = Date.now
        heroTaps = heroTaps.filter { now.timeIntervalSince($0) < 3 } + [now]
        if heroTaps.count >= 7 {
            heroTaps = []
            unlockDeveloperTools()
        }
    }

    private func unlockDeveloperTools() {
        guard !developerTools else { return }
        withAnimation(Motion.standard) { developerTools = true }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    // MARK: Ring

    private var ringSection: some View {
        Section("Ring") {
            if model.mode == .ring {
                let battery = BatterySummary(device: model.snapshot?.device)
                NavigationLink {
                    BatteryDetailView(device: model.snapshot?.device)
                } label: {
                    SettingsRow(icon: battery.symbol, title: "Battery", value: battery.short)
                }
                .accessibilityLabel(battery.accessibilityLabel)

                Button {
                    Task { await model.refresh() }
                } label: {
                    SettingsRow(icon: "arrow.triangle.2.circlepath", title: "Sync now") {
                        if model.isRefreshing {
                            ProgressView()
                        } else {
                            Text(syncValue)
                        }
                    }
                }
                .disabled(model.isRefreshing)
            }

            NavigationLink {
                AppearanceView()
            } label: {
                SettingsRow(icon: "paintbrush", title: "Appearance", value: model.finish.name)
            }

            Button { showFind = true } label: {
                SettingsRow(icon: "location.viewfinder", title: "Find my ring") {
                    HStack(spacing: 8) {
                        if let seen = model.locator.lastSeen {
                            Text(seen.connected ? "With you" : Format.relative(seen.date))
                        }
                        SettingsChevron()
                    }
                }
            }
        }
        .listRowBackground(Palette.surface)
    }

    private var syncValue: String {
        if model.ring.lastError != nil { return "Didn't sync" }
        return Format.relative(model.connection.lastSync ?? RingService.lastSync)
    }

    // MARK: Live

    private var liveSection: some View {
        let connection = model.connection
        return Section("Live") {
            if model.mode == .ring && !model.accessories.isRegistered {
                Button {
                    Task {
                        _ = try? await model.accessories.register(knownPeripheral: RingService.peripheralID,
                                                                   name: "Oura \(model.shape.name)")
                        model.connection.stop()
                        model.appBecameActive()
                    }
                } label: {
                    SettingsRow(icon: "bolt.horizontal.circle", title: "Stay connected when closed",
                                caption: "Lets iOS bring Nora back when your ring is near") {
                        Text("Set up")
                    }
                }
            }

            Toggle(isOn: $liveActivityOn) {
                SettingsRow(icon: "iphone.radiowaves.left.and.right", title: "Live Activity",
                            caption: "Heart rate on your Lock Screen")
            }
            .onChange(of: liveActivityOn) { _, on in model.live.liveActivity.enabled = on }

            if model.mode == .ring {
                NavigationLink {
                    BackgroundModeView()
                } label: {
                    SettingsRow(icon: "iphone.and.arrow.forward", title: "In the background",
                                value: connection.backgroundMode.settingsTitle)
                }
            }
        }
        .tint(Palette.good)
        .listRowBackground(Palette.surface)
    }

    // MARK: Desktop

    private var desktopSection: some View {
        Section("Desktop") {
            NavigationLink {
                DesktopSharingView()
            } label: {
                SettingsRow(icon: "desktopcomputer", title: "Share with your desktop",
                            value: sharingWithDesktop ? "On" : "Off")
            }
        }
        .listRowBackground(Palette.surface)
    }

    private var sharingWithDesktop: Bool {
        PhoneRelayHost.shared.isEnabled || RelayPublisher.shared.configuration != nil
    }

    // MARK: Data

    private var dataSection: some View {
        Section {
            if HealthSleep.isAvailable {
                Toggle(isOn: sleepToHealth) {
                    SettingsRow(icon: "bed.double", title: "Sleep to Apple Health",
                                caption: HealthSleep.shared.caption)
                }
                .tint(Palette.good)
                .disabled(HealthSleep.shared.status == .sending)
            }
            dataButton("square.and.arrow.up", "Export data", caption: "A copy of your ring history", action: .backup)
            Button { copyRingKey() } label: {
                SettingsRow(icon: "key", title: "Copy ring key", caption: "To pair again without a reset")
            }
        } header: {
            Text("Data")
        } footer: {
            Text(!sharingWithDesktop
                 ? "Stored on this iPhone only. Nora never uploads your health data."
                 : "Stored on this iPhone. Also shared with your desktop. Nora never uploads your health data.")
        }
        .listRowBackground(Palette.surface)
    }

    private var sleepToHealth: Binding<Bool> {
        Binding(get: { HealthSleep.shared.isEnabled }, set: { on in
            if on {
                let nights = model.snapshot?.days.compactMap(\.night) ?? []
                Task { await HealthSleep.shared.turnOn(nights: nights) }
            } else {
                HealthSleep.shared.turnOff()
            }
        })
    }

    /// The ring never gives its key back, so a copy is the only way to pair again
    /// without a factory reset if this install is lost. Never leaves this iPhone's
    /// clipboard, and is cleared from it after five minutes.
    private func copyRingKey() {
        guard let key = Keychain.loadKey() else {
            dataResult = DataResult(title: "No ring key", message: "Pair your ring first.")
            return
        }
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: key]],
                                      options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(300)])
        dataResult = DataResult(
            title: "Ring key copied",
            message: "Paste it somewhere private, like the Passwords app, within 5 minutes. To pair again later, choose \u{201C}Use a key\u{201D} when Nora starts. Don't share it.")
    }

    private var developerSection: some View {
        Section("Developer") {
            dataButton("tablecells", "Export research data", caption: "Ring signals from the last 30 days", action: .research)
            dataButton("checkmark.shield", "Check database", caption: nil, action: .check)
            Button {
                withAnimation(Motion.standard) { developerTools = false }
            } label: {
                SettingsRow(icon: "eye.slash", title: "Hide developer tools")
            }
        }
        .listRowBackground(Palette.surface)
    }

    private func dataButton(_ icon: String, _ title: String, caption: String?, action: RingDataAction) -> some View {
        Button {
            busyAction = action
            let path = RingService.databaseURL.path
            Task {
                defer { busyAction = nil }
                do {
                    if let document = try await action.run(database: path) {
                        share = RingDataShare(url: document)
                    } else {
                        dataResult = DataResult(title: "Check complete", message: "Your history looks healthy.")
                    }
                } catch {
                    dataResult = DataResult(title: "Something went wrong", message: error.localizedDescription)
                }
            }
        } label: {
            SettingsRow(icon: icon, title: title, caption: caption) {
                if busyAction == action { ProgressView() }
            }
        }
        .disabled(busyAction != nil)
    }

    // MARK: About

    private var aboutSection: some View {
        let updates = model.updates
        return Section("About") {
            SettingsRow(icon: "info.circle", title: "Nora", value: "Version \(updates.currentVersion)")
                .onLongPressGesture(minimumDuration: 1) { unlockDeveloperTools() }

            if let release = updates.available {
                Button { openURL(UpdateChecker.sideStoreURL) } label: {
                    SettingsRow(icon: "arrow.down.circle", title: "Update to \(release.version)") {
                        SettingsChevron()
                    }
                }
                Button { openURL(release.pageURL) } label: {
                    SettingsRow(icon: "doc.text", title: "What's new") { SettingsChevron() }
                }
            } else {
                Button { Task { await updates.check() } } label: {
                    SettingsRow(icon: "arrow.down.circle", title: "Check for updates") {
                        if updates.checking { ProgressView() }
                    }
                }
                .disabled(updates.checking)
            }

            if model.mode == .ring {
                NavigationLink {
                    FirmwareView(firmware: model.snapshot?.device.firmware)
                } label: {
                    SettingsRow(icon: "cpu", title: "Ring firmware", value: model.snapshot?.device.firmware ?? "–")
                }
            }
        }
        .listRowBackground(Palette.surface)
    }

    private var forgetSection: some View {
        Section {
            Button(role: .destructive) { confirmForget = true } label: {
                Text(model.mode == .demo ? "Leave demo" : "Forget this ring")
                    .frame(maxWidth: .infinity)
            }
        } footer: {
            Text("Nora is independent and isn't affiliated with Oura.")
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
        }
        .listRowBackground(Palette.surface)
    }
}

/// The ring as a card: brushed metal surface in the ring's finish, the ring itself
/// turning on it, and one line of status — like a card in Wallet.
struct RingCard: View {
    let device: DeviceStatus?
    let finish: RingFinish
    var shape: RingModel = .ring4
    var usSize = 9
    let mode: AppModel.Mode?
    var modelRevision = 0
    var battery: Int? = nil
    var connection: String? = nil
    var connected = true

    /// Matches the inset-grouped list's row content inset, so the card's text lines
    /// up with the rows and section headers below it.
    private static let inset: CGFloat = 20
    private static let height: CGFloat = 190
    /// The ring's frame, a little shorter than the card. The camera leaves about a
    /// tenth of the frame clear on every side, so the ring never reaches an edge.
    private static let ringSide: CGFloat = 176

    /// The 3D ring is built once the sheet has finished opening: creating the
    /// SceneKit view mid-presentation made the sheet stutter on its way up.
    @State private var showRing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(device?.name ?? "Your ring")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(finish.name)
                    Text("\(shape.name), size \(usSize)")
                }
                .font(NoraFont.callout)
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(1)
                Spacer(minLength: 0)
                // One fact per line, so neither ever truncates.
                VStack(alignment: .leading, spacing: 4) {
                    if let battery {
                        Label("\(battery)%", systemImage: BatterySummary.symbol(for: battery))
                            .labelStyle(.titleAndIcon)
                    }
                    if let connection {
                        HStack(spacing: 7) {
                            Circle().fill(connected ? Palette.readiness : .white.opacity(0.4)).frame(width: 7, height: 7)
                            Text(connection)
                        }
                        .contentTransition(.opacity)
                    }
                }
                .font(NoraFont.callout.weight(.medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.9))
                .fixedSize()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.vertical, Self.inset)
            .padding(.leading, Self.inset)

            ZStack {
                if showRing {
                    Ring3DView(finish: finish, shape: shape, usSize: usSize, interactive: false,
                               modelRevision: modelRevision, turnDuration: 20)
                        .ringEdgeFade()
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
                .frame(width: Self.ringSide, height: Self.ringSide)
                .task {
                    guard !showRing else { return }
                    try? await Task.sleep(for: .milliseconds(420))
                    withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .easeOut(duration: 0.35)) { showRing = true }
                }
                // The ring sits ~10% inside its frame, so this leaves the same visual
                // gap to the card's edge as the text inset on the left.
                .padding(.trailing, Self.inset - Self.ringSide * 0.1)
                .accessibilityHidden(true)
        }
        .background {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color(hex: 0x141518))
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 1)
                )
        }
        .frame(height: Self.height)
        .clipShape(.rect(cornerRadius: 28, style: .continuous))
        .contentShape(.rect(cornerRadius: 28, style: .continuous))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
    }
}

/// Horizontal finish swatches; selecting one re-themes the whole app live.
struct FinishPicker: View {
    @Binding var selection: RingFinish

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 12) {
                ForEach(RingFinish.allCases) { f in
                    Button {
                        withAnimation(Motion.standard) { selection = f }
                    } label: {
                        VStack(spacing: 8) {
                            Circle()
                                .fill(AngularGradient(colors: f.metal + [f.metal[0]], center: .center, angle: .degrees(-40)))
                                .frame(width: 52, height: 52)
                                .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                                .padding(4)
                                .overlay(Circle().strokeBorder(selection == f ? Color.primary.opacity(0.85) : .clear, lineWidth: 2))
                            Text(f.name)
                                .font(.system(size: 12, weight: selection == f ? .semibold : .regular))
                                .foregroundStyle(selection == f ? Palette.textPrimary : Palette.textSecondary)
                                .lineLimit(1)
                        }
                        .frame(width: 84)
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel(f.name)
                    .accessibilityAddTraits(selection == f ? .isSelected : [])
                }
            }
            .padding(.horizontal, 4)
        }
        .scrollIndicators(.hidden)
        .sensoryFeedback(.selection, trigger: selection)
    }
}

/// Ring size stepper with the real dimensions it implies.
struct SizeStepper: View {
    @Binding var size: Int
    let range: ClosedRange<Int>

    var body: some View {
        Stepper(value: $size, in: range) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Size \(size)").font(NoraFont.callout.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                Text(String(format: "%.1f mm inside", RingModel.innerDiameterMM(usSize: size)))
                    .font(NoraFont.caption.monospacedDigit()).foregroundStyle(Palette.textSecondary)
            }
        }
        .onChange(of: range) { _, r in size = size.clamped(to: r) }
    }
}

private struct RingDataShare: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct RingDataShareSheet: UIViewControllerRepresentable {
    let document: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [document], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private nonisolated enum RingDataAction: Sendable {
    case backup, research, check

    @concurrent
    nonisolated func run(database path: String) async throws -> URL? {
        guard FileManager.default.fileExists(atPath: path) else {
            throw RingDataError.noHistory
        }
        if case .check = self {
            guard try databaseIntegrity(dbPath: path) == "ok" else { throw RingDataError.integrity }
            return nil
        }
        let folder = URL.temporaryDirectory.appending(path: "Nora-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            switch self {
            case .backup:
                let destination = folder.appending(path: "Nora-Ring.sqlite")
                try exportDatabase(dbPath: path, outPath: destination.path)
                return destination
            case .research:
                let end = Date.now
                let start = end.addingTimeInterval(-30 * 86_400)
                let streams = ["rr_intervals", "rr_quality", "sleep_movement_30s", "motion_30s", "spo2_raw", "skin_temperature"]
                let file = try researchExport(
                    dbPath: path,
                    startUnix: start.timeIntervalSince1970,
                    endUnix: end.timeIntervalSince1970,
                    streams: streams,
                    tzOffsetHours: Double(TimeZone.current.secondsFromGMT()) / 3_600,
                    outDir: folder.path
                )
                return URL(fileURLWithPath: file)
            case .check:
                return nil
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}

private enum RingDataError: LocalizedError {
    case noHistory, integrity

    var errorDescription: String? {
        switch self {
        case .noHistory: "Sync your ring before using the history database."
        case .integrity: "The history database could not be verified."
        }
    }
}
