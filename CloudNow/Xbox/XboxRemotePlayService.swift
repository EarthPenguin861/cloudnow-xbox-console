import Foundation

// Remote Play to the signed-in user's own console (`xhome`), plus the console
// status and wake commands. The endpoints and request fields follow Starfold's
// XboxKit (MIT, Copyright (c) 2026 Jiawen Sun; see THIRD_PARTY_NOTICES.md).

nonisolated enum XboxConsolePowerState: Equatable, Sendable {
    case on
    /// Sleep with instant-on; the console can be woken remotely.
    case standby
    case off
    case unknown

    init(serviceValue: String?) {
        self = switch serviceValue {
        case "On": .on
        case "ConnectedStandby": .standby
        case "Off": .off
        default: .unknown
        }
    }
}

nonisolated struct XboxConsole: Identifiable, Equatable, Sendable, CustomStringConvertible {
    let id: String
    let name: String
    let type: String?
    var powerState: XboxConsolePowerState
    /// `false` only when Xbox reports remote features as switched off.
    var remoteFeaturesEnabled: Bool?

    var canPlay: Bool {
        remoteFeaturesEnabled != false && powerState != .off
    }

    var canWake: Bool {
        remoteFeaturesEnabled != false && powerState == .standby
    }

    /// Product name for the console type the service reports.
    var modelName: String {
        switch type {
        case "XboxOne": "Xbox One"
        case "XboxOneS": "Xbox One S"
        case "XboxOneX": "Xbox One X"
        case "XboxSeriesS": "Xbox Series S"
        case "XboxSeriesX": "Xbox Series X"
        default: "Xbox"
        }
    }

    /// Localization key describing why the console can or cannot be used.
    var statusKey: String {
        if remoteFeaturesEnabled == false { return "console_remote_features_off" }
        return switch powerState {
        case .on: "console_on"
        case .standby: "console_asleep"
        case .off: "console_off"
        case .unknown: "console_status_unknown"
        }
    }

    var description: String {
        "XboxConsole(id: <redacted>, type: \(type ?? "unknown"), power: \(powerState))"
    }
}

nonisolated enum XboxRemotePlayError: Error, Equatable, Sendable, LocalizedError {
    case accountUnavailable
    case transportFailure
    case invalidPayload
    case httpFailure(statusCode: Int)
    case wakeRejected(code: String)

    var errorDescription: String? {
        switch self {
        case .accountUnavailable: "Xbox authorization is unavailable or expired."
        case .transportFailure: "The Xbox service could not be reached."
        case .invalidPayload: "The Xbox service returned an invalid response."
        case let .httpFailure(statusCode): "The Xbox service failed with HTTP \(statusCode)."
        case let .wakeRejected(code): "The console did not accept the wake command (\(code))."
        }
    }
}

nonisolated protocol XboxRemotePlayServing: Sendable {
    func consoles(for account: XboxCloudAuthorizedAccount) async throws -> [XboxConsole]
    func wake(consoleID: String, account: XboxCloudAuthorizedAccount) async throws
}

nonisolated struct XboxRemotePlayService: XboxRemotePlayServing {
    private static let maximumResponseSize = 524_288
    private static let maximumConsoleCount = 32
    private static let requestTimeout: TimeInterval = 15

    let sessionProvider: any XboxCloudGSSessionProviding
    let credentialProvider: any XboxXSTSCredentialProviding
    let transport: any HTTPTransport

    /// The `xhome` list is authoritative. The console-management list only adds
    /// power and remote-feature status, so its failure is not an error.
    func consoles(for account: XboxCloudAuthorizedAccount) async throws -> [XboxConsole] {
        let streamable = try await homeConsoles(for: account)
        let registered: [XboxConsole]
        do {
            registered = try await registeredConsoles(for: account)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            registered = []
        }
        try Task.checkCancellation()
        return Self.merged(streamable: streamable, registered: registered)
    }

    func wake(consoleID: String, account: XboxCloudAuthorizedAccount) async throws {
        var request = try await managementRequest(
            "https://xccs.xboxlive.com/commands",
            contractVersion: "4",
            account: account
        )
        request.httpMethod = "POST"
        request.setValue("RemoteManagement", forHTTPHeaderField: "skillplatform")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: [
                "destination": "Xbox",
                "type": "Power",
                "command": "WakeUp",
                "sessionId": UUID().uuidString.lowercased(),
                "sourceId": "com.microsoft.smartglass",
                "parameters": [String](),
                "linkedXboxId": consoleID,
            ] as [String: Any],
            options: [.sortedKeys]
        )
        let data = try await perform(request)
        if let code = Self.rejectionCode(in: data) {
            throw XboxRemotePlayError.wakeRejected(code: code)
        }
    }

    static func merged(
        streamable: [XboxConsole],
        registered: [XboxConsole]
    ) -> [XboxConsole] {
        var statusByID: [String: XboxConsole] = [:]
        for console in registered {
            statusByID[console.id.uppercased()] = console
        }
        var result: [XboxConsole] = streamable.map { console in
            var merged = console
            if let status = statusByID.removeValue(forKey: console.id.uppercased()) {
                merged.remoteFeaturesEnabled = status.remoteFeaturesEnabled
                if status.powerState != .unknown {
                    merged.powerState = status.powerState
                }
            }
            return merged
        }
        // Consoles with remote features off can be missing from the xhome list.
        result += registered.filter { statusByID[$0.id.uppercased()] != nil }
        return result
    }

    static func decodeHomeConsoles(_ data: Data) throws -> [XboxConsole] {
        struct Response: Decodable {
            struct Server: Decodable {
                let serverId: String
                let deviceName: String?
                let consoleType: String?
                let powerState: String?
            }

            let results: [Server]
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw XboxRemotePlayError.invalidPayload
        }
        return response.results.prefix(maximumConsoleCount).compactMap { server in
            console(
                id: server.serverId,
                name: server.deviceName,
                type: server.consoleType,
                powerState: server.powerState,
                remoteFeaturesEnabled: nil
            )
        }
    }

    static func decodeRegisteredConsoles(_ data: Data) throws -> [XboxConsole] {
        struct Response: Decodable {
            struct Device: Decodable {
                let id: String
                let name: String?
                let consoleType: String?
                let powerState: String?
                let remoteManagementEnabled: Bool?
                let consoleStreamingEnabled: Bool?
            }

            let result: [Device]
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw XboxRemotePlayError.invalidPayload
        }
        return response.result.prefix(maximumConsoleCount).compactMap { device in
            let flags = [device.remoteManagementEnabled, device.consoleStreamingEnabled]
                .compactMap(\.self)
            return console(
                id: device.id,
                name: device.name,
                type: device.consoleType,
                powerState: device.powerState,
                remoteFeaturesEnabled: flags.isEmpty ? nil : !flags.contains(false)
            )
        }
    }

    private static func console(
        id: String,
        name: String?,
        type: String?,
        powerState: String?,
        remoteFeaturesEnabled: Bool?
    ) -> XboxConsole? {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.utf8.count <= 128 else { return nil }
        let name = String((name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        return XboxConsole(
            id: id,
            name: name.isEmpty ? "Xbox" : name,
            type: type,
            powerState: XboxConsolePowerState(serviceValue: powerState),
            remoteFeaturesEnabled: remoteFeaturesEnabled
        )
    }

    private static func rejectionCode(in data: Data) -> String? {
        struct Reply: Decodable {
            struct Status: Decodable {
                let errorCode: String?
            }

            let status: Status?
        }
        guard let code = (try? JSONDecoder().decode(Reply.self, from: data))?.status?.errorCode,
              code != "OK"
        else {
            return nil
        }
        return String(code.filter { $0.isLetter || $0.isNumber }.prefix(64))
    }

    private func homeConsoles(for account: XboxCloudAuthorizedAccount) async throws -> [XboxConsole] {
        do {
            return try await requestHomeConsoles(for: account)
        } catch XboxRemotePlayError.httpFailure(statusCode: 401) {
            await sessionProvider.removeSession(for: account)
            return try await requestHomeConsoles(for: account)
        }
    }

    private func requestHomeConsoles(
        for account: XboxCloudAuthorizedAccount
    ) async throws -> [XboxConsole] {
        let session = try await sessionProvider.session(for: account)
        var request = URLRequest(
            url: session.defaultRegion.baseURL.appending(path: "v6/servers/home")
        )
        request.timeoutInterval = Self.requestTimeout
        request.setValue("Bearer \(session.gsToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(session.routingHeader, forHTTPHeaderField: "X-GSSV-Routing")
        return try await Self.decodeHomeConsoles(perform(request))
    }

    private func registeredConsoles(
        for account: XboxCloudAuthorizedAccount
    ) async throws -> [XboxConsole] {
        let request = try await managementRequest(
            "https://xccs.xboxlive.com/lists/devices?queryCurrentDevice=false&includeStorageDevices=false",
            contractVersion: "2",
            account: account
        )
        return try await Self.decodeRegisteredConsoles(perform(request))
    }

    private func managementRequest(
        _ address: String,
        contractVersion: String,
        account: XboxCloudAuthorizedAccount
    ) async throws -> URLRequest {
        let credential = try await credentialProvider.credential(
            for: account,
            relyingParty: .xboxLive
        )
        guard let url = URL(string: address) else {
            throw XboxRemotePlayError.invalidPayload
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.requestTimeout
        request.setValue(credential.authorizationHeaderValue, forHTTPHeaderField: "Authorization")
        request.setValue(contractVersion, forHTTPHeaderField: "x-xbl-contract-version")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("en-US", forHTTPHeaderField: "Accept-Language")
        return request
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            try Task.checkCancellation()
            (data, response) = try await transport.data(
                for: request,
                maximumResponseSize: Self.maximumResponseSize
            )
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw XboxRemotePlayError.transportFailure
        }
        guard let http = response as? HTTPURLResponse else {
            throw XboxRemotePlayError.invalidPayload
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw XboxRemotePlayError.httpFailure(statusCode: http.statusCode)
        }
        return data
    }
}

/// What went wrong while starting or running a console stream, reduced to the
/// cases a user can act on.
nonisolated enum XboxConsoleFailure: Equatable, Sendable {
    /// The console never answered: off, unreachable, or remote features off.
    case unreachable(code: String?)
    /// Video did not arrive, usually because the two devices cannot connect.
    case connection
    case service(statusCode: Int, code: String?)

    static func classify(_ error: Error) -> Self? {
        switch error {
        case is CancellationError:
            nil
        case let XboxCloudSessionAPIError.sessionFailed(code):
            .unreachable(code: code)
        case XboxCloudSessionAPIError.pollingTimedOut:
            .unreachable(code: nil)
        case let XboxCloudSessionAPIError.httpFailure(_, statusCode, code):
            .service(statusCode: statusCode, code: code)
        case let XboxCloudOfferingServiceError.httpFailure(_, statusCode, code):
            .service(statusCode: statusCode, code: code)
        case is XboxCloudStreamLifecycleError, is XboxCloudWebRTCTransportError,
             is XboxCloudSignalingError:
            .connection
        default:
            nil
        }
    }

    var messageKey: String {
        switch self {
        case .unreachable: "console_unreachable"
        case .connection: "console_connection_failed"
        case .service: "cloud_service_unavailable"
        }
    }

    /// Service code shown next to the message so a failure can be looked up.
    var detail: String? {
        switch self {
        case let .unreachable(code):
            code
        case .connection:
            nil
        case let .service(statusCode, code):
            [code, "HTTP \(statusCode)"].compactMap(\.self).joined(separator: ", ")
        }
    }
}
