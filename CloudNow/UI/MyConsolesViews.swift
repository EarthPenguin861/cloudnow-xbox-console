import Observation
import SwiftUI

/// Makes "My Consoles" selectable in the service pickers. It shares the Xbox
/// configuration and Microsoft sign-in, and needs no subscription.
nonisolated struct MyConsolesCapabilityAdapter: CloudGamingCapabilityProviding {
    let provider = CloudGamingProvider.myConsoles
    let capabilities: CloudGamingProviderCapabilities

    init(environment: XboxCloudEnvironment) {
        let availability: CloudCapability<CloudProviderAvailabilityCapability> =
            environment.service?.remotePlay == nil
                ? .unavailable(
                    CloudCapabilityReason(
                        .serviceUnavailable,
                        localizationKey: "cloud_service_unavailable"
                    )
                )
                : .supported(.available)
        capabilities = CloudGamingProviderCapabilities(
            provider: .myConsoles,
            availability: availability,
            account: .unknown,
            catalog: .unknown,
            streamOptions: .unknown,
            input: .unknown,
            microphone: .unknown,
            session: .unknown,
            diagnostics: .unknown
        )
    }
}

/// The picture qualities offered for the user's own console. No subscription or
/// membership is involved; the console decides what it actually sends.
nonisolated enum MyConsolesQuality {
    static let choices: [XboxCloudDisplayResolution] = [
        .fullHD, .hd, .fullHDHighQuality, .qhd,
    ]
    static let standard = XboxCloudDisplayResolution.fullHD

    static func isHigh(_ resolution: XboxCloudDisplayResolution) -> Bool {
        resolution == .fullHDHighQuality || resolution == .qhd
    }

    static func supported(_ resolution: XboxCloudDisplayResolution) -> XboxCloudDisplayResolution {
        choices.contains(resolution) ? resolution : standard
    }
}

/// Stream settings for "My Consoles", stored apart from Xbox Cloud Gaming.
@Observable
@MainActor
final class MyConsolesSettings {
    nonisolated static let storageKey = "cloudnow.myconsoles.settings.v1"

    var stream: XboxCloudStreamSettings {
        didSet {
            if let data = try? JSONEncoder().encode(stream) {
                defaults.set(data, forKey: Self.storageKey)
            }
        }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        stream = Self.load(from: defaults)
    }

    /// Before this was its own service, console sessions used the Xbox Cloud
    /// Gaming settings and a separate resolution key. Start from those.
    private static func load(from defaults: UserDefaults) -> XboxCloudStreamSettings {
        func decode(_ key: String) -> XboxCloudStreamSettings? {
            defaults.data(forKey: key).flatMap {
                try? JSONDecoder().decode(XboxCloudStreamSettings.self, from: $0)
            }
        }
        if var stored = decode(storageKey) {
            stored.displayResolution = MyConsolesQuality.supported(stored.displayResolution)
            return stored
        }
        var settings = decode("xbox.streamSettings.v1") ?? XboxCloudStreamSettings()
        settings.displayResolution = defaults.string(forKey: "cloudnow.xbox.console.resolution") == "720"
            ? .hd
            : MyConsolesQuality.standard
        return settings
    }
}

private nonisolated enum MyConsolesTab: CloudNowTabSelection {
    case consoles
    case settings

    static let first = MyConsolesTab.consoles
    static let last = MyConsolesTab.settings

    var next: MyConsolesTab {
        self == .consoles ? .settings : .consoles
    }

    var previous: MyConsolesTab {
        next
    }
}

/// Nothing of this service outlives its views: a console stream ends when its
/// player closes, which happens before the provider can be changed.
@MainActor
private final class MyConsolesModeLifecycle: CloudGamingProviderModeLifecycle {
    func deactivateForInactiveProvider() async {}
}

struct MyConsolesTabView: View {
    let remotePlay: XboxRemotePlayEnvironment
    let account: XboxCloudAuthorizedAccount
    @State private var selectedTab = MyConsolesTab.consoles
    @State private var controllerNavigation = UIControllerNavigationCoordinator()
    @State private var inputDeviceMonitor = CloudInputDeviceMonitor()
    @State private var settings = MyConsolesSettings()
    @State private var modeLifecycle = MyConsolesModeLifecycle()

    var body: some View {
        CloudNowTabShell(
            selection: $selectedTab,
            controllerNavigation: controllerNavigation,
            accessibilityIdentifier: "service-shell.my-consoles",
            modeLifecycle: modeLifecycle
        ) {
            Tab(L10n.text("my_consoles"), systemImage: "xbox.logo", value: MyConsolesTab.consoles) {
                XboxConsolesView(
                    remotePlay: remotePlay,
                    account: account,
                    controllerNavigation: controllerNavigation
                )
                .accessibilityIdentifier("xbox-consoles-screen")
            }
            Tab(L10n.text("settings"), systemImage: "gearshape.fill", value: MyConsolesTab.settings) {
                MyConsolesSettingsView()
                    .accessibilityIdentifier("my-consoles-settings-screen")
            }
        }
        .environment(settings)
        .environment(inputDeviceMonitor)
        .onAppear {
            inputDeviceMonitor.start()
        }
        .onDisappear {
            inputDeviceMonitor.stop()
        }
    }
}

private struct MyConsolesSettingsView: View {
    @Environment(CloudGamingProviderCoordinator.self) private var providerCoordinator
    @Environment(CloudSessionCoordinator.self) private var sessionCoordinator
    @Environment(XboxAuthManager.self) private var xboxAuthManager
    @Environment(MyConsolesSettings.self) private var settings
    @State private var isSigningOut = false
    @State private var signOutFailureKey: String?

    var body: some View {
        @Bindable var settings = settings

        NavigationStack {
            Form {
                CloudNowCloudServiceSection(
                    activeProvider: .myConsoles,
                    isInteractionDisabled: isSigningOut || providerCoordinator.isProviderInteractionBlocked,
                    onSelectProvider: switchProvider
                )

                CloudNowStreamQualitySection {
                    CloudNowSettingSelectionRow(
                        L10n.text("resolution"),
                        description: MyConsolesQuality.isHigh(settings.stream.displayResolution)
                            ? L10n.text("console_quality_warning")
                            : nil,
                        descriptionIsWarning: true,
                        selection: $settings.stream.displayResolution,
                        accessibilityIdentifier: "xbox-consoles.resolution",
                        options: MyConsolesQuality.choices.map { resolution in
                            CloudNowSettingOption(
                                value: resolution,
                                title: resolution == .fullHDHighQuality ? "1080p HQ" : resolution.label
                            )
                        }
                    )

                    Toggle(L10n.text("adaptive_frame_pacing"), isOn: $settings.stream.adaptiveFramePacing)
                }

                CloudNowControllerSettingsSection(
                    rumbleEnabled: $settings.stream.rumbleEnabled,
                    rumbleIntensity: $settings.stream.rumbleIntensity,
                    controllerDeadzone: $settings.stream.controllerDeadzone,
                    policy: .xboxCloudGaming,
                    isDisabled: false,
                    footer: L10n.text("controller_changes_next_session")
                )

                CloudNowMicrophoneSettingsSection(
                    isEnabled: $settings.stream.microphoneEnabled,
                    isDisabled: false
                )

                Section(L10n.text("account")) {
                    Button(role: .destructive) {
                        signOut()
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(L10n.text("sign_out"), systemImage: "rectangle.portrait.and.arrow.right")
                            Text(L10n.text("sign_out_also_xbox"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(isSigningOut || providerCoordinator.isProviderInteractionBlocked)
                    .accessibilityIdentifier("settings.sign-out")

                    if let signOutFailureKey {
                        Text(L10n.text(signOutFailureKey))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("")
        }
    }

    private func switchProvider(to provider: CloudGamingProvider) {
        guard !isSigningOut,
              let intent = providerCoordinator.beginProviderSwitch(to: provider)
        else {
            return
        }
        _ = providerCoordinator.commitProviderSwitch(intent)
    }

    /// Signs out of the Microsoft account, which Xbox Cloud Gaming shares.
    private func signOut() {
        guard let mutation = providerCoordinator.beginCredentialMutation() else { return }
        isSigningOut = true
        signOutFailureKey = nil
        Task {
            defer {
                providerCoordinator.finishCredentialMutation(mutation)
                isSigningOut = false
            }
            do {
                let didSignOut = try await XboxSettingsSignOutWorkflow.run(
                    endSession: {
                        guard let lease = sessionCoordinator.serverSession,
                              lease.provider == .myConsoles || lease.provider == .xboxCloudGaming
                        else {
                            return true
                        }
                        return await sessionCoordinator.endServerSessionUsingProvider(lease)
                    },
                    deactivate: {},
                    logout: { try await xboxAuthManager.logout() },
                    clearCatalog: {},
                    selectFallback: { providerCoordinator.select(nil) }
                )
                if !didSignOut {
                    signOutFailureKey = "end_session_before_sign_out"
                }
            } catch {
                signOutFailureKey = "cloud_service_unavailable"
            }
        }
    }
}
