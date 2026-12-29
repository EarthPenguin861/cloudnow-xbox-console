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
    private(set) var wakeFailed = false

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
            consoles = loaded
            phase = .loaded
        } catch is CancellationError {
            return
        } catch {
            guard generation == refreshGeneration else { return }
            consoles = []
            phase = .failed(messageKey: Self.messageKey(for: error))
        }
    }

    /// Sends Wake and watches the list until the console reports that it is on.
    func wake(_ console: XboxConsole, attempts: Int = 10) async {
        guard wakingConsoleID == nil else { return }
        wakingConsoleID = console.id
        wakeFailed = false
        defer { wakingConsoleID = nil }
        do {
            try await service.wake(consoleID: console.id, account: account)
            for _ in 0 ..< attempts {
                try await sleep(3)
                await refresh()
                if consoles.first(where: { $0.id == console.id })?.powerState == .on {
                    return
                }
            }
            wakeFailed = true
        } catch is CancellationError {
            return
        } catch {
            wakeFailed = true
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
            }
        case .loaded where viewModel.consoles.isEmpty:
            Section(L10n.text("no_console_found")) {
                Text(L10n.text("no_console_found_help"))
                    .foregroundStyle(.secondary)
            }
        case .loaded:
            ForEach(viewModel.consoles) { console in
                Section(console.name) {
                    LabeledContent(console.modelName, value: L10n.text(console.statusKey))

                    Button {
                        play(console)
                    } label: {
                        Label(L10n.text("play"), systemImage: "play.fill")
                    }
                    .disabled(
                        !console.canPlay || !hasController || viewModel.wakingConsoleID != nil
                    )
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
            if !hasController || viewModel.wakeFailed {
                Section {
                    if !hasController {
                        Text(L10n.text("connect_controller_to_play"))
                    }
                    if viewModel.wakeFailed {
                        Text(L10n.text("wake_console_failed"))
                    }
                }
            }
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
            await viewModel.wake(console)
            request = launch
        }
    }
}
