@testable import CloudNow
import Foundation
import LiveKitWebRTC
import Testing

@Suite("Xbox Remote Play")
struct XboxRemotePlayTests {
    @Test("Console lists merge power and remote-feature status")
    func mergesConsoleLists() throws {
        let streamable = try XboxRemotePlayService.decodeHomeConsoles(Data(
            #"{"results":[{"serverId":"F4000000AAAA","deviceName":"Den","consoleType":"XboxOneX","powerState":"ConnectedStandby"}]}"#.utf8
        ))
        let registered = try XboxRemotePlayService.decodeRegisteredConsoles(Data(
            #"{"result":[{"id":"f4000000aaaa","name":"Den","powerState":"On","remoteManagementEnabled":true,"consoleStreamingEnabled":true},{"id":"F4000000BBBB","name":"Old","powerState":"Off","consoleStreamingEnabled":false}]}"#.utf8
        ))

        let consoles = XboxRemotePlayService.merged(streamable: streamable, registered: registered)

        #expect(consoles.map(\.id) == ["F4000000AAAA", "F4000000BBBB"])
        #expect(consoles[0].powerState == .on)
        #expect(consoles[0].modelName == "Xbox One X")
        #expect(consoles[0].hintKey == nil)
        #expect(consoles[1].statusKey == "console_off")
        #expect(consoles[1].hintKey == "console_remote_features_off")
    }

    @Test("Unconfirmed remote-feature flags never block Wake")
    func flagsDoNotBlock() throws {
        let consoles = try XboxRemotePlayService.decodeRegisteredConsoles(Data(
            #"{"result":[{"id":"id","powerState":"ConnectedStandby","remoteManagementEnabled":false,"consoleStreamingEnabled":false}]}"#.utf8
        ))

        #expect(consoles.first?.canWake == true)
        #expect(consoles.first?.statusKey == "console_asleep")
        #expect(consoles.first?.hintKey == "console_remote_features_off")
    }

    @Test("The console login tolerates missing market and region ranking", arguments: [
        (#"{"name":"A","baseUri":"https://a.gssv-play-prodxhome.xboxlive.com"},{"name":"B","baseUri":"https://b.gssv-play-prodxhome.xboxlive.com"}"#, "A"),
        (#"{"name":"A","baseUri":"https://a.gssv-play-prodxhome.xboxlive.com"},{"name":"B","baseUri":"https://b.gssv-play-prodxhome.xboxlive.com","fallbackPriority":1}"#, "B"),
        (#"{"name":"A","baseUri":"https://a.gssv-play-prodxhome.xboxlive.com","fallbackPriority":1},{"name":"B","baseUri":"https://b.gssv-play-prodxhome.xboxlive.com","isDefault":true}"#, "B"),
    ])
    func remotePlayLogin(regions: String, expectedDefault: String) async throws {
        let provider = try makeProvider(
            configuration: try .microsoftRemotePlay(),
            regions: regions
        )

        let session = try await provider.session(for: makeAccount())

        #expect(session.defaultRegion.name == expectedDefault)
        #expect(session.regions.filter(\.isDefault).count == 1)
        #expect(session.market == "US")
    }

    @Test("The cloud login still requires market and region ranking")
    func cloudLoginStaysStrict() async throws {
        let provider = try makeProvider(
            configuration: try .microsoftProduction(),
            regions: #"{"name":"A","baseUri":"https://a.gssv-play-prod.xboxlive.com"}"#
        )

        await #expect(throws: (any Error).self) {
            try await provider.session(for: makeAccount())
        }
    }

    @Test("A failed Remote Play credential is requested again without a new sign-in")
    func retriesConsoleCredential() async throws {
        let vault = XboxLiveCredentialVault()
        let attempts = AttemptCounter()
        let account = try await vault.store(
            identifier: "fixture",
            credentials: [makeCredential(.cloudGaming)],
            enrichmentRelyingParties: [.xboxLive, .contentAccess],
            requestEnrichment: {
                await attempts.next() == 1 ? [] : [makeCredential(.xboxLive)]
            }
        )

        // Waits for the first, failed request without ever repeating it, so the
        // retry below does not depend on how fast that request ran.
        await #expect(throws: XboxLiveAuthorizationError.self) {
            try await vault.credential(for: account, relyingParty: .contentAccess)
        }
        #expect(await attempts.count == 1)
        let credential = try await vault.credential(for: account, relyingParty: .xboxLive)

        #expect(credential.relyingParty == .xboxLive)
        #expect(await attempts.count == 2)
    }

    @Test("Console list sends Starfold's headers and reports a failed status lookup")
    func consoleListRequest() async throws {
        let transport = RecordingHTTPTransport { request, index in
            if index == 0 {
                #expect(request.url?.path == "/v6/servers/home")
                #expect(request.value(forHTTPHeaderField: "X-Gssv-Client") == "XboxComBrowser")
                #expect(request.value(forHTTPHeaderField: "X-GSSV-Routing") == nil)
                let device = try #require(request.value(forHTTPHeaderField: "X-MS-Device-Info"))
                #expect(device.contains(#""name":"windows""#))
                return StubbedHTTPResponse(json: #"{"results":[{"serverId":"F4000000AAAA"}]}"#)
            }
            return StubbedHTTPResponse(statusCode: 403)
        }
        let credentials = SingleCredentialProvider(credential: makeCredential(.xboxLive))
        let service = try XboxRemotePlayService(
            sessionProvider: makeProvider(
                configuration: try .microsoftRemotePlay(),
                regions: #"{"name":"A","baseUri":"https://a.gssv-play-prodxhome.xboxlive.com"}"#
            ),
            credentialProvider: credentials,
            transport: transport
        )

        let list = try await service.consoles(for: makeAccount())

        #expect(list.consoles.map(\.id) == ["F4000000AAAA"])
        #expect(list.statusProblem?.text == "console status, HTTP 403, httpFailure")
    }

    @Test("A failed wake is reported and leaves the choice to the player")
    @MainActor
    func failedWake() async throws {
        let console = XboxConsole(id: "id", name: "Den", type: nil, powerState: .standby)
        let model = XboxConsolesViewModel(
            service: WakeFailingService(console: console),
            account: makeAccount(),
            sleep: { _ in }
        )

        let outcome = await model.wake(console)

        #expect(outcome == .failed)
        #expect(model.wakeFailureKey == "console_wake_sign_in")
        #expect(model.wakeDiagnostic?.text == "wake, credentialUnavailable")
    }

    @Test("Diagnostics name the step and status, never identifiers")
    func diagnostics() {
        let error = XboxCloudSessionAPIError.httpFailure(
            operation: .create,
            statusCode: 403,
            serviceCode: "Forbidden"
        )

        #expect(XboxConsoleDiagnostic(error, fallbackStep: "stream start").text
            == "session \(XboxCloudSessionAPIOperation.create.rawValue), HTTP 403, Forbidden")
        #expect(XboxConsoleDiagnostic(
            XboxCloudStreamLifecycleError.mediaConnectionFailed(message: "private detail"),
            fallbackStep: "stream start"
        ).text == "media, mediaConnectionFailed")
    }

    @Test("Only a sleeping console can be woken", arguments: [
        ("ConnectedStandby", true),
        ("On", false),
        ("Off", false),
    ])
    func wakeEligibility(powerState: String, canWake: Bool) throws {
        let consoles = try XboxRemotePlayService.decodeHomeConsoles(Data(
            #"{"results":[{"serverId":"id","powerState":"\#(powerState)"}]}"#.utf8
        ))

        #expect(consoles.first?.canWake == canWake)
    }

    @Test("Home sessions use the home endpoint, console id and requested system")
    func homeSessionContract() async throws {
        let transport = RecordingHTTPTransport { request, index in
            if index == 0 {
                #expect(request.url?.path == "/v5/sessions/home/play")
                let body = try jsonObject(from: request)
                #expect(body["serverId"] as? String == "F4000000AAAA")
                #expect(body["titleId"] as? String == "")
                #expect(body["fallbackRegionNames"] as? [String] == [])
                let settings = try #require(body["settings"] as? [String: Any])
                #expect(settings["osName"] as? String == "android")
                let header = try #require(request.value(forHTTPHeaderField: "X-MS-Device-Info"))
                #expect(header.contains("android"))
                #expect(request.value(forHTTPHeaderField: "X-Gssv-Client") == "XboxComBrowser")
                #expect(request.value(forHTTPHeaderField: "X-GSSV-Routing") == nil)
                return StubbedHTTPResponse(json: #"{"sessionPath":"v5/sessions/home/abc"}"#)
            }
            if index == 1 {
                return StubbedHTTPResponse(
                    json: #"{"keepAlivePulseInSeconds":60,"serverDetails":{"ipV4Address":"","ipV4Port":0}}"#
                )
            }
            #expect(request.url?.lastPathComponent == "keepalive")
            #expect(request.httpBody == Data("{}".utf8))
            return StubbedHTTPResponse(statusCode: 202, json: "not json")
        }
        let api = try XboxCloudSessionAPI(access: makeAccess(), transport: transport)

        let handle = try await api.createSession(XboxCloudSessionLaunchRequest(
            consoleID: "F4000000AAAA",
            settings: XboxCloudSessionLaunchSettings(
                locale: "en-US",
                timezoneOffsetMinutes: 0,
                osName: "android"
            )
        ))
        let configuration = try await api.configuration(for: handle)
        _ = try await api.keepAlive(handle)

        #expect(try await api.signalingContext(for: handle).isConsoleSession)
        #expect(configuration.requiresH264)
        #expect(configuration.keepAlivePulse == 30)
    }

    @Test("Console resolution choice selects the reported operating system")
    func launchOperatingSystem() {
        let console = XboxCloudStreamTarget.console(id: "id")
        #expect(XboxCloudStreamController.launchOSName(
            for: console,
            settings: XboxCloudStreamSettings(displayResolution: .fullHD)
        ) == "windows")
        #expect(XboxCloudStreamController.launchOSName(
            for: console,
            settings: XboxCloudStreamSettings(displayResolution: .hd)
        ) == "android")
        for resolution in [XboxCloudDisplayResolution.fullHDHighQuality, .qhd] {
            #expect(XboxCloudStreamController.launchOSName(
                for: console,
                settings: XboxCloudStreamSettings(displayResolution: resolution)
            ) == "tizen")
        }
        #expect(XboxCloudStreamController.launchOSName(
            for: .title("1"),
            settings: XboxCloudStreamSettings()
        ) == "tvOS")
    }

    @Test("H.264 leads and HEVC, AV1 and their repair codecs are removed")
    func h264Preference() {
        let capabilities = [
            XboxCloudVideoCodecCapability(name: "H265", preferredPayloadType: 100),
            XboxCloudVideoCodecCapability(name: "rtx", preferredPayloadType: 101, associatedPayloadType: 100),
            XboxCloudVideoCodecCapability(name: "H264", preferredPayloadType: 102),
            XboxCloudVideoCodecCapability(name: "H264", preferredPayloadType: 104),
            XboxCloudVideoCodecCapability(name: "rtx", preferredPayloadType: 105, associatedPayloadType: 104),
            XboxCloudVideoCodecCapability(name: "AV1", preferredPayloadType: 106),
        ]

        let indexes = XboxCloudVideoCodecPreferencePolicy.h264CapabilityIndexes(
            capabilities,
            profileLevelIDs: [nil, nil, "42e01f", "4d001f", nil, nil]
        )

        #expect(indexes == [3, 2, 4])
    }

    @Test("My Consoles is its own service that shares the Xbox sign-in")
    @MainActor
    func separateService() {
        #expect(CloudGamingProvider.allCases.contains(.myConsoles))
        let removed = PersistentDataClearResult(
            geForceNowCredentialsRemoved: true,
            xboxCredentialsRemoved: false,
            boosteroidCredentialsRemoved: true
        )
        #expect(removed.remainingProvider(preferring: .myConsoles) == .myConsoles)
    }

    @Test("Console settings default to 1080p and are stored apart from cloud settings")
    @MainActor
    func consoleSettings() throws {
        let name = "XboxRemotePlayTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        let fresh = MyConsolesSettings(defaults: defaults)
        #expect(fresh.stream.displayResolution == .fullHD)
        fresh.stream.displayResolution = .qhd

        #expect(MyConsolesSettings(defaults: defaults).stream.displayResolution == .qhd)
        #expect(defaults.data(forKey: "xbox.streamSettings.v1") == nil)
        #expect(MyConsolesQuality.supported(.automatic) == .fullHD)
        #expect(!MyConsolesQuality.isHigh(.fullHD))
        #expect(MyConsolesQuality.isHigh(.fullHDHighQuality))
    }

    @Test("High profile leads Constrained Baseline")
    func highProfilePreference() {
        let capabilities = [
            XboxCloudVideoCodecCapability(name: "H264", preferredPayloadType: 100),
            XboxCloudVideoCodecCapability(name: "H264", preferredPayloadType: 102),
            XboxCloudVideoCodecCapability(name: "H264", preferredPayloadType: 104),
        ]

        let indexes = XboxCloudVideoCodecPreferencePolicy.h264CapabilityIndexes(
            capabilities,
            profileLevelIDs: ["42e01f", "4d001f", "640c1f"]
        )

        #expect(indexes == [2, 1, 0])
    }

    @Test("Console connections use the home-network settings")
    func consolePeerSettings() {
        let configuration = LKRTCConfiguration()

        XboxCloudWebRTCTransport.applyConsoleSettings(to: configuration)

        #expect(configuration.disableLinkLocalNetworks)
        #expect(configuration.tcpCandidatePolicy == .disabled)
        #expect(configuration.enableDscp)
        #expect(configuration.audioJitterBufferFastAccelerate)
    }

    @Test("Candidate waiting ends early only with a home-network address")
    func consoleCandidateWait() {
        let home = "candidate:1 1 udp 1 192.168.1.20 5000 typ host generation 0"
        let reflexive = "candidate:2 1 udp 1 192.0.2.9 5000 typ srflx raddr 0.0.0.0 rport 0"
        func settled(_ candidates: [String], stun: Bool, quiet: Int, elapsed: Int) -> Bool {
            XboxConsoleICEPolicy.isSettled(
                candidates: candidates,
                expectsReflexive: stun,
                quiet: .milliseconds(quiet),
                elapsed: .milliseconds(elapsed)
            )
        }

        #expect(!settled([home], stun: false, quiet: 200, elapsed: 500))
        #expect(settled([home], stun: false, quiet: 300, elapsed: 500))
        #expect(!settled([home], stun: true, quiet: 300, elapsed: 500))
        #expect(settled([home, reflexive], stun: true, quiet: 300, elapsed: 500))
        #expect(settled([home], stun: true, quiet: 0, elapsed: 3000))
        #expect(!settled([reflexive], stun: true, quiet: 1000, elapsed: 5000))
    }

    @Test("Home-network host candidates are recognized", arguments: [
        ("10.0.0.2", "host", true),
        ("172.31.0.2", "host", true),
        ("172.32.0.2", "host", false),
        ("fd00::2", "host", true),
        ("a1b2.local", "host", true),
        ("192.0.2.1", "host", false),
        ("192.168.1.2", "srflx", false),
    ])
    func homeNetworkHost(address: String, type: String, expected: Bool) {
        let candidate = "candidate:1 1 udp 1 \(address) 5000 typ \(type)"

        #expect(XboxConsoleICEPolicy.isHomeNetworkHost(candidate) == expected)
    }

    @Test("Only the console's idle warning is recognized")
    func idleWarning() {
        let target = "/streaming/sessionLifetimeManagement/serverInitiatedDisconnect"
        func message(_ reason: String, target: String) -> Data {
            Data(
                #"{"type":"Message","target":"\#(target)","content":"{\"reason\":\"\#(reason)\"}"}"#.utf8
            )
        }

        #expect(XboxCloudChannelProtocolCodec.isIdleWarning(
            message("WarningForBeingIdle", target: target)
        ))
        #expect(!XboxCloudChannelProtocolCodec.isIdleWarning(message("Other", target: target)))
        #expect(!XboxCloudChannelProtocolCodec.isIdleWarning(
            message("WarningForBeingIdle", target: "/streaming/other")
        ))
    }

    @Test("Sign-in validity is shown as a duration")
    func signInValidity() {
        let details = StatsHUDConsoleDetails(
            totalFramesDropped: 0,
            totalFreezes: 0,
            signInValidity: 3 * 3600 + 5 * 60 + 59
        )

        #expect(details.signInValidityText == "3 h 5 min")
    }

    @Test("Only console candidates are parsed leniently")
    func consoleCandidates() throws {
        let data = Data(#"""
        [{"candidate":"a=candidate:1 1 UDP 1 192.0.2.1 9 typ host","sdpMLineIndex":"0"},
         {"candidate":"a=candidate:2 1 UDP 1 192.0.2.1 9 typ host tcptype active"},
         {"candidate":"end-of-candidates"}]
        """#.utf8)

        let candidates = try XboxCloudICECandidate.consoleCandidates(from: data)

        #expect(candidates.count == 2)
        #expect(candidates.first?.sdpMLineIndex == 0)
        #expect(candidates.last == .endOfCandidates)
        // The cloud parser is unchanged.
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([XboxCloudICECandidate].self, from: data)
        }
        #expect(XboxCloudICECandidate(candidate: "a=candidate:2 1 UDP 1 192.0.2.1 9 typ host tcptype active")
            .rtcCandidateSDP != nil)
    }

    @Test("Launch errors become actionable console failures")
    func failureClassification() {
        #expect(XboxConsoleFailure.classify(XboxCloudSessionAPIError.sessionFailed(serviceCode: "Code"))
            == .unreachable(code: "Code"))
        #expect(XboxConsoleFailure.classify(XboxCloudStreamLifecycleError.mediaReadinessTimedOut)
            == .connection)
        #expect(XboxConsoleFailure.classify(CancellationError()) == nil)
    }

    private func makeAccess() throws -> XboxCloudSessionAccessContext {
        try XboxCloudSessionAccessContext(
            gsToken: "fixture-gs-secret",
            regionBaseURL: URL(string: "https://region.gssv-play-prodxhome.xboxlive.com")!,
            market: "US",
            fallbackRegionNames: ["West US"],
            systemUpdateGroups: [],
            msaTransferToken: { "fixture-transfer-secret" }
        )
    }

    private func makeAccount() -> XboxCloudAuthorizedAccount {
        XboxCloudAuthorizedAccount(
            authorizationIdentifier: "fixture-account",
            displayName: nil,
            expiresAt: Date().addingTimeInterval(3600)
        )
    }

    private func makeProvider(
        configuration: XboxCloudOfferingServiceConfiguration,
        regions: String
    ) throws -> XboxCloudGSSessionProvider {
        let login = #"{"gsToken":"fixture-gs-secret","durationInSeconds":7200,"offeringSettings":{"regions":[\#(regions)]}}"#
        let transport = RecordingHTTPTransport { _, _ in StubbedHTTPResponse(json: login) }
        return XboxCloudGSSessionProvider(
            credentialProvider: SingleCredentialProvider(
                credential: makeCredential(.cloudGaming)
            ),
            configuration: configuration,
            transport: transport
        )
    }
}

private nonisolated func makeCredential(
    _ relyingParty: XboxLiveRelyingParty
) -> XboxXSTSCredential {
    XboxXSTSCredential(
        token: "fixture-xsts-secret",
        userHash: "fixture-user-hash",
        relyingParty: relyingParty,
        expiresAt: Date().addingTimeInterval(3600),
        gamertag: nil
    )
}

private nonisolated struct SingleCredentialProvider: XboxXSTSCredentialProviding {
    let credential: XboxXSTSCredential

    func credential(
        for _: XboxCloudAuthorizedAccount,
        relyingParty: XboxLiveRelyingParty
    ) async throws -> XboxXSTSCredential {
        guard relyingParty == credential.relyingParty else {
            throw XboxLiveAuthorizationError.credentialUnavailable(relyingParty)
        }
        return credential
    }
}

private actor AttemptCounter {
    private(set) var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}

private nonisolated struct WakeFailingService: XboxRemotePlayServing {
    let console: XboxConsole

    func consoles(for _: XboxCloudAuthorizedAccount) async throws -> XboxConsoleList {
        XboxConsoleList(consoles: [console])
    }

    func wake(consoleID _: String, account _: XboxCloudAuthorizedAccount) async throws {
        throw XboxLiveAuthorizationError.credentialUnavailable(.xboxLive)
    }
}
