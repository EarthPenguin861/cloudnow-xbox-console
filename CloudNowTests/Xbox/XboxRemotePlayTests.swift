@testable import CloudNow
import Foundation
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
        #expect(consoles[0].canPlay)
        #expect(!consoles[1].canPlay)
        #expect(consoles[1].statusKey == "console_remote_features_off")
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
                return StubbedHTTPResponse(json: #"{"sessionPath":"v5/sessions/home/abc"}"#)
            }
            if index == 1 {
                return StubbedHTTPResponse(
                    json: #"{"keepAlivePulseInSeconds":60,"serverDetails":{"ipV4Address":"","ipV4Port":0}}"#
                )
            }
            return StubbedHTTPResponse()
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

    @Test("Console candidates tolerate string indexes and unusable lines")
    func consoleCandidates() throws {
        let candidate = try JSONDecoder().decode(
            XboxCloudICECandidate.self,
            from: Data(#"{"candidate":"a=candidate:1 1 UDP 1 192.0.2.1 9 typ host","sdpMLineIndex":"0"}"#.utf8)
        )
        #expect(candidate.sdpMLineIndex == 0)
        #expect(candidate.rtcCandidateSDP != nil)
        #expect(XboxCloudICECandidate(candidate: "a=candidate:2 1 UDP 1 192.0.2.1 9 typ host tcptype active")
            .rtcCandidateSDP == nil)
        #expect(XboxCloudICECandidate(candidate: "end-of-candidates").rtcCandidateSDP == nil)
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
}
