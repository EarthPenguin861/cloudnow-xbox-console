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
    /// `false` when the management list appears to report remote features as
    /// off. The field names are unconfirmed, so this only adds a hint and never
    /// blocks Play or Wake.
    var remoteFeaturesEnabled: Bool?

    var canWake: Bool {
        powerState == .standby
    }

    var hintKey: String? {
        remoteFeaturesEnabled == false ? "console_remote_features_off" : nil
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

    /// Localization key for the reported power state.
    var statusKey: String {
        switch powerState {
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

/// Which step of console play failed, for showing on screen. It holds only a
/// step name, an HTTP status and an error code: never tokens, console
/// identifiers, names or account data.
nonisolated struct XboxConsoleDiagnostic: Equatable, Sendable {
    let step: String
    let httpStatus: Int?
    let code: String?

    init(step: String, httpStatus: Int? = nil, code: String? = nil) {
        self.step = step
        self.httpStatus = httpStatus
        self.code = code.map {
            String($0.filter { $0.isLetter || $0.isNumber || "-._".contains($0) }.prefix(64))
        }
    }

    /// Errors that name their own operation override `fallbackStep`.
    init(_ error: Error, fallbackStep: String) {
        var step = fallbackStep
        var status: Int?
        var code: String?
        switch error {
        case let error as XboxCloudOfferingServiceError:
            step = "xhome sign-in"
            if case let .httpFailure(_, statusCode, serviceCode) = error {
                status = statusCode
                code = serviceCode
            }
        case let error as XboxCloudSessionAPIError:
            switch error {
            case let .httpFailure(operation, statusCode, serviceCode):
                step = "session \(operation.rawValue)"
                status = statusCode
                code = serviceCode
            case let .invalidPayload(operation), let .invalidResponse(operation),
                 let .responseTooLarge(operation), let .transportFailure(operation):
                step = "session \(operation.rawValue)"
            case let .sessionFailed(serviceCode):
                step = "session state"
                code = serviceCode
            case .pollingTimedOut:
                step = "session state"
            case .transferTokenUnavailable:
                step = "session connect"
            default:
                break
            }
        case let error as XboxCloudSignalingError:
            step = "signaling"
            if case let .httpFailure(statusCode) = error {
                status = statusCode
            }
        case is XboxCloudWebRTCTransportError, is XboxCloudStreamLifecycleError:
            step = "media"
        case let XboxRemotePlayError.httpFailure(statusCode):
            status = statusCode
        case let XboxRemotePlayError.wakeRejected(rejection):
            code = rejection
        default:
            break
        }
        self.init(step: step, httpStatus: status, code: code ?? Self.name(of: error))
    }

    var text: String {
        [step, httpStatus.map { "HTTP \($0)" }, code]
            .compactMap(\.self)
            .joined(separator: ", ")
    }

    /// The enum case without its associated values, which can hold messages.
    private static func name(of error: Error) -> String {
        let mirror = Mirror(reflecting: error)
        guard mirror.displayStyle == .enum else {
            let error = error as NSError
            return "\(error.domain).\(error.code)"
        }
        return mirror.children.first?.label ?? String(describing: error)
    }
}

nonisolated struct XboxConsoleList: Equatable, Sendable {
    let consoles: [XboxConsole]
    /// Set when the optional power-status lookup failed.
    var statusProblem: XboxConsoleDiagnostic?
}

/// Headers Starfold sends on the home console list and home session create.
nonisolated enum XboxRemotePlayHeaders {
    static func apply(to request: inout URLRequest, operatingSystemName: String) throws {
        request.setValue("XboxComBrowser", forHTTPHeaderField: "X-Gssv-Client")
        try request.setValue(
            deviceInformation(operatingSystemName: operatingSystemName),
            forHTTPHeaderField: "X-MS-Device-Info"
        )
    }

    private static func deviceInformation(operatingSystemName: String) throws -> String {
        let information: [String: Any] = [
            "appInfo": [
                "env": [
                    "clientAppId": "www.xbox.com",
                    "clientAppType": "browser",
                    "clientAppVersion": "29.9.35",
                    "clientSdkVersion": "10.6.8",
                    "httpEnvironment": "prod",
                    "sdkInstallId": "",
                ],
            ],
            "dev": [
                "hw": [
                    "make": "Microsoft",
                    "model": "unknown",
                    "platformType": "desktop",
                    "sdktype": "web",
                ],
                "os": [
                    "name": operatingSystemName,
                    "ver": "22631.2715",
                    "platform": "desktop",
                ],
                "displayInfo": [
                    "dimensions": ["widthInPixels": 4096, "heightInPixels": 2160],
                    "pixelDensity": ["dpiX": 1, "dpiY": 1],
                ],
                "browser": ["browserName": "edge", "browserVersion": "140.0.3485.66"],
            ],
        ]
        let data = try JSONSerialization.data(
            withJSONObject: information,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        return String(decoding: data, as: UTF8.self)
    }
}

nonisolated protocol XboxRemotePlayServing: Sendable {
    func consoles(for account: XboxCloudAuthorizedAccount) async throws -> XboxConsoleList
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
    func consoles(for account: XboxCloudAuthorizedAccount) async throws -> XboxConsoleList {
        let streamable = try await homeConsoles(for: account)
        var registered: [XboxConsole] = []
        var statusProblem: XboxConsoleDiagnostic?
        do {
            registered = try await registeredConsoles(for: account)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            statusProblem = XboxConsoleDiagnostic(error, fallbackStep: "console status")
        }
        try Task.checkCancellation()
        return XboxConsoleList(
            consoles: Self.merged(streamable: streamable, registered: registered),
            statusProblem: statusProblem
        )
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
        try XboxRemotePlayHeaders.apply(to: &request, operatingSystemName: "windows")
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
}
