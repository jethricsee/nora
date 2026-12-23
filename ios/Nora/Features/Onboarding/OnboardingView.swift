import SwiftUI

/// Three pages, no more: meet Nora, your ring, connect.
struct OnboardingView: View {
    enum Page: Int, CaseIterable { case welcome, ring, connect }
    enum Path { case choose, pair, key }

    @Environment(AppModel.self) private var model
    @State private var page: Page = .welcome
    @State private var path: Path = .choose
    @State private var keyText = ""
    @State private var working = false
    @State private var error: String?
    @State private var success = false

    var body: some View {
        @Bindable var model = model
        ZStack(alignment: .top) {
            Palette.canvas.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar

                Ring3DView(finish: model.finish, shape: model.shape, usSize: model.ringSize,
                           interactive: true, modelRevision: model.modelRevision)
                    .ringEdgeFade()
                    .frame(height: page == .welcome ? 340 : 230)
                    .padding(.top, page == .welcome ? 24 : 0)

                Group {
                    switch page {
                    case .welcome: welcome
                    case .ring: ring($model.finish, $model.shape, $model.ringSize)
                    case .connect: connect
                    }
                }
                .padding(.horizontal, 24)
                .id(page)
                .transition(.opacity.combined(with: .resolveBlur))

                Spacer(minLength: 0)
            }
        }
        .animation(Motion.resolve, value: page)
        .animation(Motion.standard, value: path)
        .sensoryFeedback(.success, trigger: success)
        .sensoryFeedback(.selection, trigger: page)
    }

    // MARK: Chrome

    private var topBar: some View {
        HStack {
            Button { back() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .opacity(page == .welcome ? 0 : 1)
            .disabled(page == .welcome)
            .accessibilityLabel("Back")

            Spacer()

            HStack(spacing: 6) {
                ForEach(Page.allCases, id: \.self) { p in
                    Capsule()
                        .fill(p == page ? Palette.textPrimary : Palette.textTertiary.opacity(0.5))
                        .frame(width: p == page ? 18 : 6, height: 6)
                }
            }
            .animation(Motion.standard, value: page)
            .accessibilityLabel("Page \(page.rawValue + 1) of \(Page.allCases.count)")

            Spacer()
            Color.clear.frame(width: 44, height: 44)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    // MARK: Pages

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 24) {
            headline(dim: "Your ring,", bright: "live.")
            Text("Sleep, recovery and your heart, straight from your ring. No account and no cloud. It all stays on this iPhone.")
                .font(.body)
                .foregroundStyle(Palette.textSecondary)
            primary("Get started") { page = .ring }
        }
    }

    private func ring(_ finish: Binding<RingFinish>, _ shape: Binding<RingModel>, _ size: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            headline(dim: "Which ring", bright: "is yours?")
            FinishPicker(selection: finish)
            Picker("Model", selection: shape) {
                ForEach(RingModel.allCases) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            SizeStepper(size: size, range: shape.wrappedValue.sizes)
            primary("Continue") { page = .connect }
        }
    }

    private var connect: some View {
        VStack(alignment: .leading, spacing: 14) {
            headline(dim: "Connect", bright: "your ring.")
            switch path {
            case .choose:
                choice("sparkles", "Pair a ring", detail: "For a factory-reset ring. Nora creates its own key.") { path = .pair }
                choice("key", "Use a key", detail: "Paste the 32-character key from an existing pairing.") { path = .key }
                choice("play.circle", "Try the demo", detail: "Explore with a realistic simulated month.") {
                    model.completeOnboarding(mode: .demo)
                }
            case .pair:
                VStack(alignment: .leading, spacing: 10) {
                    step("1", "Factory-reset the ring. It will stop syncing with other apps.")
                    step("2", "Put it on, or on its charger, next to your iPhone.")
                    step("3", "Tap Pair, then allow Bluetooth and pairing when iOS asks.")
                }
                status
                primary(working ? "Pairing…" : "Pair", disabled: working) { Task { await runPair(key: nil) } }
                secondary("Choose another way") { path = .choose }
            case .key:
                TextField("00112233 44556677 8899aabb ccddeeff", text: $keyText)
                    .font(.system(size: 17, weight: .medium, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: keyText) { previous, current in
                        guard let key = Keychain.normalize(current), key != Keychain.normalize(previous) else { return }
                        let digits = Array(key)
                        keyText = stride(from: 0, to: digits.count, by: 8)
                            .map { String(digits[$0..<($0 + 8)]) }
                            .joined(separator: " ")
                    }
                    .padding(16)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(Palette.surface, in: .rect(cornerRadius: 18, style: .continuous))
                Text("Stored in the iOS Keychain on this device only.")
                    .font(.footnote).foregroundStyle(Palette.textSecondary)
                status
                primary(connectLabel, disabled: working || Keychain.normalize(keyText) == nil) {
                    Task { await runPair(key: Keychain.normalize(keyText)) }
                }
                secondary("Choose another way") { path = .choose }
            }
        }
    }

    /// Stays short and steady; the loading curtain shows sync progress.
    private var connectLabel: String { working ? "Connecting…" : "Connect" }

    @ViewBuilder private var status: some View {
        if let error {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(Palette.attention)
        }
    }

    // MARK: Actions

    private func runPair(key: String?) async {
        working = true
        error = nil
        defer { working = false }
        RingTrace.record("Onboarding Connect tapped")
        do {
            // Direct Bluetooth search for the ring (no system accessory picker).
            let peripheralID = try await model.accessories.register(
                knownPeripheral: nil, name: "Oura \(model.shape.name)"
            )
            // From here the curtain takes over: onboarding dissolves around the ring
            // and the first sync plays out on it.
            withAnimation(Motion.resolve) { model.beginPairing() }
            _ = try await model.ring.pair(existingKey: key, peripheralID: peripheralID)
            RingTrace.record("Onboarding ring connected and authenticated")
            success.toggle()
            // The always-on link takes it from here (connect, sync, live).
            model.completeOnboarding(mode: .ring)
        } catch is CancellationError {
            RingTrace.record("Onboarding attempt canceled")
            withAnimation(Motion.standard) { model.pairingFailed() }
        } catch {
            RingTrace.record("Onboarding attempt failed error=\(RingTrace.error(error))")
            withAnimation(Motion.standard) { model.pairingFailed() }
            self.error = error.localizedDescription
        }
    }

    private func back() {
        error = nil
        if page == .connect && path != .choose { path = .choose; return }
        if let prev = Page(rawValue: page.rawValue - 1) { page = prev }
    }

    // MARK: Pieces

    private func headline(dim: String, bright: String) -> some View {
        NoraHeadline(dim: dim, bright: bright)
    }

    private func primary(_ title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        NoraPrimaryButton(title: title, disabled: disabled, action: action)
            .padding(.top, 6)
    }

    private func secondary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.callout.weight(.medium))
            .foregroundStyle(Palette.textSecondary)
            .frame(maxWidth: .infinity)
    }

    private func choice(_ symbol: String, _ title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Palette.textPrimary)
                    .frame(width: 40, height: 40)
                    .background(Palette.surfaceRaised, in: .circle)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.semibold)).foregroundStyle(Palette.textPrimary)
                    Text(detail).font(.footnote).foregroundStyle(Palette.textSecondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.textTertiary)
            }
            .padding(14)
            .background(Palette.surface, in: .rect(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(.pressable)
    }

    private func step(_ n: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(n)
                .font(.system(size: 13, weight: .bold).monospacedDigit())
                .foregroundStyle(Palette.textSecondary)
                .frame(width: 22, height: 22)
                .background(Palette.surfaceRaised, in: .circle)
            Text(text).font(.callout).foregroundStyle(Palette.textPrimary)
        }
    }
}

extension AnyTransition {
    /// Resolve in/out: a slight blur alongside opacity, no sliding.
    static var resolveBlur: AnyTransition {
        .modifier(active: ResolveBlurModifier(radius: 6), identity: ResolveBlurModifier(radius: 0))
    }
}

private struct ResolveBlurModifier: ViewModifier {
    let radius: CGFloat
    func body(content: Content) -> some View { content.blur(radius: radius) }
}
