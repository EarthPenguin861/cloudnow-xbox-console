import Observation
import SwiftUI

/// Console list state for "My Consoles". Rows stay visible while refreshing.
@Observable
@MainActor
final class XboxConsolesViewModel {
    enum Phase: Equatable {
        case loading
        case loaded
        /// Localization key of the message to show.
        case failed(messageKey: String)
    }

    private(set) var phase: Phase = .loading
    private(set) var consoles: [XboxConsole] = []
    private(set) var wakingConsoleID: String?
    /// Localization key of the last wake failure.
    private(set) var wakeFailureKey: String?
    private(set) var listDiagnostic: XboxConsoleDiagnostic?
    private(set) var statusDiagnostic: XboxConsoleDiagnostic?
    private(set) var wakeDiagnostic: XboxConsoleDiagnostic?

    enum WakeOutcome: Equatable {
        case awake
        case failed
        case cancelled
    }

    @ObservationIgnored private let service: any XboxRemotePlayServing
    @ObservationIgnored private let account: XboxCloudAuthorizedAccount
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async throws -> Void
    @ObservationIgnored private var generation: UInt64 = 0

    init(
        service: any XboxRemotePlayServing,
        account: XboxCloudAuthorizedAccount,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
    ) {
        self.service = service
        self.account = account
        self.sleep = sleep
    }

    func refresh() async {
        generation &+= 1
        let refreshGeneration = generation
        if consoles.isEmpty {
            phase = .loading
        }
        do {
            let loaded = try await service.consoles(for: account)
            guard generation == refreshGeneration else { return }
            consoles = loaded.consoles
            listDiagnostic = nil
            statusDiagnostic = loaded.statusProblem
            phase = .loaded
        } catch is CancellationError {
            return
        } catch {
            guard generation == refreshGeneration else { return }
            consoles = []
            statusDiagnostic = nil
            listDiagnostic = XboxConsoleDiagnostic(error, fallbackStep: "console list")
            phase = .failed(messageKey: Self.messageKey(for: error))
        }
    }

    /// Sends Wake and watches the list until the console reports that it is on.
    @discardableResult
    func wake(_ console: XboxConsole, attempts: Int = 10) async -> WakeOutcome {
        guard wakingConsoleID == nil else { return .cancelled }
        wakingConsoleID = console.id
        wakeFailureKey = nil
        wakeDiagnostic = nil
        defer { wakingConsoleID = nil }
        do {
            try await service.wake(consoleID: console.id, account: account)
            for _ in 0 ..< attempts {
                try await sleep(3)
                await refresh()
                if consoles.first(where: { $0.id == console.id })?.powerState == .on {
                    return .awake
                }
            }
            wakeFailureKey = "wake_console_failed"
            wakeDiagnostic = statusDiagnostic
                ?? XboxConsoleDiagnostic(step: "wake", code: "notConfirmed")
            return .failed
        } catch is CancellationError {
            return .cancelled
        } catch {
            // Without this credential only Wake and status are unavailable.
            wakeFailureKey = error is XboxLiveAuthorizationError
                ? "console_wake_sign_in"
                : "wake_console_failed"
            wakeDiagnostic = XboxConsoleDiagnostic(error, fallbackStep: "wake")
            return .failed
        }
    }

    static func messageKey(for error: Error) -> String {
        switch error {
        case XboxCloudOfferingServiceError.accountUnavailable,
             XboxRemotePlayError.accountUnavailable,
             is XboxLiveAuthorizationError:
            "consoles_sign_in_again"
        default:
            "consoles_load_failed"
        }
    }
}

struct XboxConsolesView: View {
    @Environment(XboxAuthManager.self) private var xboxAuthManager
    @Environment(XboxCloudModeViewModel.self) private var modeViewModel
    @Environment(CloudInputDeviceMonitor.self) private var inputDeviceMonitor
    @AppStorage("cloudnow.xbox.console.resolution") private var resolution = "1080"
    @State private var viewModel: XboxConsolesViewModel
    @State private var streamController: XboxCloudStreamController?
    @State private var request: Request?
    /// A launch held back because its wake failed.
    @State private var unwokenLaunch: Request?
    private let remotePlay: XboxRemotePlayEnvironment
    private let account: XboxCloudAuthorizedAccount
    private let controllerNavigation: UIControllerNavigationCoordinator

    private struct Request: Identifiable {
        let id = UUID()
        let console: XboxConsole
        let settings: XboxCloudStreamSettings
        let controller: XboxCloudStreamController
    }

    init(
        remotePlay: XboxRemotePlayEnvironment,
        account: XboxCloudAuthorizedAccount,
        controllerNavigation: UIControllerNavigationCoordinator
    ) {
        self.remotePlay = remotePlay
        self.account = account
        self.controllerNavigation = controllerNavigation
        _viewModel = State(
            initialValue: XboxConsolesViewModel(
                service: remotePlay.makeService(),
                account: account
            )
        )
    }

    private var hasController: Bool {
        inputDeviceMonitor.connectedDevices.contains(.controller)
    }

    var body: some View {
        NavigationStack {
            Form {
                consoleSections

                Section {
                    CloudNowSettingSelectionRow(
                        L10n.text("resolution"),
                        selection: $resolution,
                        accessibilityIdentifier: "xbox-consoles.resolution",
                        options: [
                            CloudNowSettingOption(value: "1080", title: "1080p"),
                            CloudNowSettingOption(value: "720", title: "720p"),
                        ]
                    )

                    Button(L10n.text("refresh_consoles")) {
                        Task { await viewModel.refresh() }
                    }
                    .disabled(viewModel.phase == .loading)
                    .accessibilityIdentifier("xbox-consoles.refresh")
                } footer: {
                    Text(L10n.text("my_consoles_note"))
                }
            }
            .navigationTitle(L10n.text("my_consoles"))
        }
        .task {
            await viewModel.refresh()
        }
        .alert(
            L10n.text("wake_console"),
            isPresented: Binding(
                get: { unwokenLaunch != nil },
                set: { if !$0 { unwokenLaunch = nil } }
            ),
            presenting: unwokenLaunch
        ) { launch in
            Button(L10n.text("try_anyway")) {
                request = launch
            }
            Button(L10n.text("cancel"), role: .cancel) {}
        } message: { _ in
            Text(wakeFailureText)
        }
        .fullScreenCover(item: $request) { request in
            XboxCloudPlayerView(
                title: request.console.name,
                target: .console(id: request.console.id),
                account: account,
                settings: request.settings,
                controller: request.controller,
                continuesExistingSession: false,
                onStreamStarted: {},
                onStatsModeChanged: { mode in
                    modeViewModel.streamSettings.statsMode = mode
                },
                onDismiss: {
                    self.request = nil
                    Task { await viewModel.refresh() }
                }
            )
            .blocksGlobalControllerNavigation(mode: .streaming)
            .environment(controllerNavigation)
            .environment(inputDeviceMonitor)
        }
        .onChange(of: request?.id) { _, id in
            if id == nil {
                MemoryLifecycleCoordinator.shared.streamDidClose()
            } else {
                MemoryLifecycleCoordinator.shared.streamWillOpen()
            }
        }
    }

    @ViewBuilder private var consoleSections: some View {
        switch viewModel.phase {
        case .loading:
            Section {
                ProgressView(L10n.text("searching_for_consoles"))
            }
        case let .failed(messageKey):
            Section {
                Label(L10n.text(messageKey), systemImage: "exclamationmark.triangle")
                diagnosticText(viewModel.listDiagnostic)
            }
        case .loaded where viewModel.consoles.isEmpty:
            Section(L10n.text("no_console_found")) {
                Text(L10n.text("no_console_found_help"))
                    .foregroundStyle(.secondary)
                diagnosticText(viewModel.statusDiagnostic)
            }
        case .loaded:
            ForEach(viewModel.consoles) { console in
                Section(console.name) {
                    LabeledContent(console.modelName, value: L10n.text(console.statusKey))
                    if let hintKey = console.hintKey {
                        Text(L10n.text(hintKey))
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        play(console)
                    } label: {
                        Label(L10n.text("play"), systemImage: "play.fill")
                    }
                    .disabled(!hasController || viewModel.wakingConsoleID != nil)
                    .accessibilityIdentifier("xbox-consoles.play")

                    if console.canWake {
                        Button {
                            Task { await viewModel.wake(console) }
                        } label: {
                            Label(
                                L10n.text(
                                    viewModel.wakingConsoleID == console.id
                                        ? "waking_console"
                                        : "wake_console"
                                ),
                                systemImage: "power"
                            )
                        }
                        .disabled(viewModel.wakingConsoleID != nil)
                        .accessibilityIdentifier("xbox-consoles.wake")
                    }
                }
            }
            if !hasController || viewModel.wakeFailureKey != nil
                || viewModel.statusDiagnostic != nil
            {
                Section {
                    if !hasController {
                        Text(L10n.text("connect_controller_to_play"))
                    }
                    if viewModel.wakeFailureKey != nil {
                        Text(wakeFailureText)
                    }
                    diagnosticText(viewModel.statusDiagnostic)
                }
            }
        }
    }

    private var wakeFailureText: String {
        let message = L10n.text(viewModel.wakeFailureKey ?? "wake_console_failed")
        guard let diagnostic = viewModel.wakeDiagnostic else { return message }
        return "\(message) (\(diagnostic.text))"
    }

    @ViewBuilder private func diagnosticText(_ diagnostic: XboxConsoleDiagnostic?) -> some View {
        if let diagnostic {
            Text(verbatim: diagnostic.text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func play(_ console: XboxConsole) {
        // Reuse the controller so an unconfirmed session end is retried first.
        let controller = streamController ?? remotePlay.makeStreamController { [weak xboxAuthManager] in
            guard let xboxAuthManager else { throw CancellationError() }
            return try await xboxAuthManager.xboxCloudTransferToken()
        }
        streamController = controller
        var settings = modeViewModel.streamSettings
        settings.displayResolution = resolution == "720" ? .hd : .fullHD
        settings.codecPreference = .automatic
        let launch = Request(console: console, settings: settings, controller: controller)
        guard console.canWake else {
            request = launch
            return
        }
        Task {
            switch await viewModel.wake(console) {
            case .awake: request = launch
            case .failed: unwokenLaunch = launch
            case .cancelled: break
            }
        }
    }
}
