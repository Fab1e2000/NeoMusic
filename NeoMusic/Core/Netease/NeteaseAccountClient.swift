// Adapted from NeoDizzy NeteaseClient.swift and MeloX NeteaseDirectClient.swift (GPL-3.0). See NeteaseSourceNotices.txt.
import CommonCrypto
import CryptoKit
import Foundation
import Security

final class NeteaseAccountClient: Sendable {
    enum EAPIProfile: Sendable {
        case account, playback, search, clientLog, recommend

        var diagnosticName: String {
            switch self {
            case .account: "account"
            case .playback: "playback"
            case .search: "search"
            case .clientLog: "client_log"
            case .recommend: "recommend"
            }
        }
    }
    private let session: URLSession
    let deviceID: String
    private let sessionCookies = SessionCookies()

    private struct PreparedRequest {
        let request: URLRequest
        let authenticated: Bool
        let cookieStorage: HTTPCookieStorage?
        let sessionCookie: HTTPCookie?
    }

    init(session: URLSession? = nil, deviceID: String? = nil, defaults: UserDefaults = .standard) {
        self.deviceID = deviceID ?? Self.persistedDeviceID(defaults: defaults)
        self.session = session ?? URLSession(configuration: Self.sessionConfiguration())
    }

    static func persistedDeviceID(defaults: UserDefaults = .standard) -> String {
        if let existing = defaults.string(forKey: AppDefaultsKey.neteaseDeviceID),
           existing.count >= 32,
           existing.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) {
            return existing
        }
        let generated = randomHex(byteCount: 26).uppercased()
        defaults.set(generated, forKey: AppDefaultsKey.neteaseDeviceID)
        return generated
    }

    @concurrent func uploadCover(_ data: Data, request: URLRequest) async throws {
        let response: URLResponse
        do {
            (_, response) = try await session.upload(for: request, from: data)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where Task.isCancelled || error.code == .cancelled {
            throw CancellationError()
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NeteaseAccountError.invalidResponse
        }
    }

    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return configuration
    }

    @concurrent func profile(credential: NeteaseCredential) async throws -> NeteaseProfile {
        try Task.checkCancellation()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let path = "/api/w/nuser/account/get"
        do {
            let request = try prepareEAPIRequest(credential: credential)
            let data: Data
            do {
                data = try await validatedData(for: request, retryTLS: true)
            } catch let error as URLError {
                if Task.isCancelled || error.code == .cancelled { throw CancellationError() }
                throw NeteaseAccountError.network(error.code)
            }
            let envelope: AccountResponse
            do { envelope = try JSONDecoder().decode(AccountResponse.self, from: data) }
            catch {
                AppLogger.account.error("transport.profile.decode_failed")
                throw Self.decodingFallbackError(from: data)
            }
            try Self.validateCode(envelope.code) { NeteaseAccountError.server(envelope.code) }
            if envelope.isExplicitlySignedOut { throw NeteaseAccountError.authenticationRequired }
            guard let profile = envelope.profile else { throw NeteaseAccountError.invalidResponse }
            guard profile.userId > 0, !profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw NeteaseAccountError.invalidResponse
            }
            let avatarURL = profile.avatarUrl.flatMap { value -> URL? in
                guard var components = URLComponents(string: value),
                      ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
                      let host = components.host, !host.isEmpty else { return nil }
                components.scheme = "https"
                return components.url
            }
            Self.logAPIOutcome(channel: "eapi", profile: EAPIProfile.account.diagnosticName, path: path, startedAt: startedAt)
            return NeteaseProfile(userID: profile.userId, nickname: profile.nickname, avatarURL: avatarURL)
        } catch {
            Self.logAPIOutcome(channel: "eapi", profile: EAPIProfile.account.diagnosticName, path: path, startedAt: startedAt, error: error)
            throw error
        }
    }

    func makeRequest(credential: NeteaseCredential?, path: String = "/api/w/nuser/account/get", fields: [String: any Sendable] = [:], profile: EAPIProfile = .account) throws -> URLRequest {
        try prepareEAPIRequest(credential: credential, path: path, fields: fields, profile: profile).request
    }

    private func prepareEAPIRequest(credential: NeteaseCredential?, path: String = "/api/w/nuser/account/get",
                                    fields: [String: any Sendable] = [:], profile: EAPIProfile = .account) throws -> PreparedRequest {
        let domain = profile == .clientLog ? "https://clientlog.music.163.com" : "https://interface.music.163.com"
        guard path.hasPrefix("/api/"), path.count > 5,
              let url = URL(string: domain + "/eapi/" + path.dropFirst(5)) else {
            throw NeteaseAccountError.requestEncoding
        }
        let (storage, cookie) = sessionCookies.snapshot(for: credential, url: url)
        let timestamp = Date().timeIntervalSince1970
        let timestampMs = Int64(timestamp * 1000)
        let usesDesktopProfile = profile == .account || profile == .clientLog
        let iosAppVersion = "9.0.90", iosOSVersion = "18.0"
        var header: [String: String]
        let cookies: [String: String]
        let userAgent: String

        if profile == .recommend {
            header = [
                "os": "android",
                "osver": "14",
                "appver": "9.6.05",
                "channel": "netease",
                "versioncode": "9006005",
                "mobilename": "Pixel 8",
                "buildver": "260923162310",
                "resolution": "2268x1080",
                "deviceId": deviceID,
                "__csrf": credential?.csrf ?? "",
                "requestId": "\(timestampMs)_\(String(Int.random(in: 1000...9999)))"
            ]
            if let credential { header["MUSIC_U"] = credential.musicU }
            var values = header
            values["sDeviceId"] = deviceID
            values["WNMCID"] = "\(deviceID.prefix(6).lowercased()).\(timestampMs).01.0"
            values["WEVNSM"] = "1.0.0"
            values["_ntes_nuid"] = String(deviceID.prefix(32))
            if cookie == nil { values["NMTID"] = "00O" + Self.randomHex(byteCount: 19) }
            cookies = values
            userAgent = "NeteaseMusic/9.6.05.260923162310(9006005);Dalvik/2.1.0 (Linux; U; Android 14; Pixel 8 Build/AP2A)"
        } else if usesDesktopProfile {
            let isLog = profile == .clientLog
            header = [
                "os": "pc",
                "appver": isLog ? NeteaseClientLog.version : "3.1.17.204416",
                "osver": NeteaseClientLog.osVersion,
                "channel": "netease",
                "versioncode": "140",
                "mobilename": "",
                "resolution": "1920x1080",
                "deviceId": deviceID,
                "buildver": String(Int(timestamp)),
                "__csrf": credential?.csrf ?? "",
                "requestId": "\(timestampMs)_\(String(Int.random(in: 1000...9999)))"
            ]
            if let credential { header["MUSIC_U"] = credential.musicU }
            cookies = header
            userAgent = isLog ? NeteaseClientLog.userAgent : "NeteaseMusic \(iosAppVersion)/5038 (iPhone; iOS 16.2; zh_CN)"
        } else {
            header = [
                "os": "ios",
                "appver": iosAppVersion,
                "osver": iosOSVersion,
                "buildver": String(Int(timestamp)),
                "channel": "distribution",
                "__csrf": credential?.csrf ?? "",
                "requestId": "\(timestampMs)_0000"
            ]
            if let credential { header["MUSIC_U"] = credential.musicU }
            var values = ["os": "ios", "appver": iosAppVersion, "__remember_me": "true"]
            if let credential {
                values["MUSIC_U"] = credential.musicU
                if let csrf = credential.csrf { values["__csrf"] = csrf }
            }
            cookies = values
            userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS \(iosOSVersion.replacingOccurrences(of: ".", with: "_")) like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148"
        }

        if let cookie { header[cookie.name] = cookie.value }
        var payload = fields
        if profile == .recommend {
            let headerJSON: String
            do {
                headerJSON = String(decoding: try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]), as: UTF8.self)
            } catch {
                throw NeteaseAccountError.requestEncoding
            }
            payload["header"] = headerJSON
            payload["e_r"] = true
        } else {
            payload["header"] = header
            payload["e_r"] = false
        }
        let json: String
        do { json = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self) }
        catch { throw NeteaseAccountError.requestEncoding }
        let digest = Self.hexEncoded(Insecure.MD5.hash(data: Data("nobody\(path)use\(json)md5forencrypt".utf8)), uppercase: false)
        let encrypted = try Self.encrypt(Data("\(path)-36cd479b6b5-\(json)-36cd479b6b5-\(digest)".utf8))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if usesDesktopProfile { request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer") }
        request.setValue(Self.cookieHeader(fields: cookies, sessionCookie: cookie), forHTTPHeaderField: "Cookie")
        request.httpBody = Data(("params=" + Self.hexEncoded(encrypted, uppercase: true)).utf8)
        return PreparedRequest(request: request, authenticated: credential != nil, cookieStorage: storage, sessionCookie: cookie)
    }

    @concurrent func request(path: String, fields: [String: any Sendable] = [:], credential: NeteaseCredential?, profile: EAPIProfile = .account, retryTLS: Bool = false) async throws -> Data {
        let startedAt = ProcessInfo.processInfo.systemUptime
        do {
            let data = try await responseData(path: path, fields: fields, credential: credential, profile: profile, retryTLS: retryTLS)
            do { _ = try JSONDecoder().decode(CheckedResponse<EmptyResponse>.self, from: data) }
            catch let error as DecodingError {
                AppLogger.account.error("transport.response.decode_failed path=\(path, privacy: .public) detail=\(Self.decodeErrorSummary(error), privacy: .public)")
                throw Self.decodingFallbackError(from: data)
            }
            Self.logAPIOutcome(channel: "eapi", profile: profile.diagnosticName, path: path, startedAt: startedAt)
            return data
        } catch {
            Self.logAPIOutcome(channel: "eapi", profile: profile.diagnosticName, path: path, startedAt: startedAt, error: error)
            throw error
        }
    }

    @concurrent func decoded<Response: Decodable & Sendable>(path: String, fields: [String: any Sendable], credential: NeteaseCredential?, profile: EAPIProfile = .account, retryTLS: Bool = false) async throws -> Response {
        let startedAt = ProcessInfo.processInfo.systemUptime
        do {
            let data = try await responseData(path: path, fields: fields, credential: credential, profile: profile, retryTLS: retryTLS)
            let response: Response
            do { response = try JSONDecoder().decode(CheckedResponse<Response>.self, from: data).value }
            catch let error as DecodingError {
                AppLogger.account.error("transport.response.decode_failed path=\(path, privacy: .public) detail=\(Self.decodeErrorSummary(error), privacy: .public)")
                throw Self.decodingFallbackError(from: data)
            }
            try Task.checkCancellation()
            Self.logAPIOutcome(channel: "eapi", profile: profile.diagnosticName, path: path, startedAt: startedAt)
            return response
        } catch {
            Self.logAPIOutcome(channel: "eapi", profile: profile.diagnosticName, path: path, startedAt: startedAt, error: error)
            throw error
        }
    }

    private nonisolated static func logAPIOutcome(channel: String, profile: String?, path: String,
                                                  startedAt: TimeInterval, attempts: Int = 1,
                                                  error: (any Error)? = nil) {
        if let error, error is CancellationError || (error as? URLError)?.code == .cancelled {
            return
        }
        let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))
        let profileTag = profile ?? "web"
        if let error {
            let summary = diagnosticErrorSummary(error)
            AppLogger.network.error("api.fail channel=\(channel, privacy: .public) profile=\(profileTag, privacy: .public) path=\(path, privacy: .public) ms=\(elapsedMs) attempts=\(attempts) error=\(summary, privacy: .public)")
        } else if attempts > 1 {
            AppLogger.network.notice("api.ok channel=\(channel, privacy: .public) profile=\(profileTag, privacy: .public) path=\(path, privacy: .public) ms=\(elapsedMs) attempts=\(attempts)")
        } else {
            AppLogger.network.notice("api.ok channel=\(channel, privacy: .public) profile=\(profileTag, privacy: .public) path=\(path, privacy: .public) ms=\(elapsedMs)")
        }
    }

    private nonisolated static func diagnosticErrorSummary(_ error: any Error) -> String {
        switch error {
        case NeteaseAccountError.authenticationRequired:
            return "auth_required"
        case NeteaseAccountError.http(let status):
            return "http(\(status))"
        case NeteaseAccountError.emptyResponse(let status):
            return "empty(\(status))"
        case NeteaseAccountError.server(let code):
            return "server(\(code))"
        case NeteaseAccountError.network(let code):
            return "network(\(code.rawValue))"
        case NeteaseAccountError.invalidResponse:
            return "invalid_response"
        case NeteaseAccountError.requestEncoding:
            return "request_encoding"
        case NeteaseAccountError.keychain(let status):
            return "keychain(\(status))"
        case let webError as NeteaseWebResponseError:
            return "web(\(webError.code))"
        case let urlError as URLError:
            return "network(\(urlError.code.rawValue))"
        case is DecodingError:
            return "decoding"
        default:
            return "other(\((error as NSError).code))"
        }
    }

    private nonisolated static func decodingFallbackError(from data: Data, statusCode: Int = 200, requiresAuthenticationFor301: Bool = true) -> Error {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return NeteaseAccountError.invalidResponse
        }
        let rawMessage = (payload["message"] as? String) ?? (payload["msg"] as? String)
        let message = rawMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyMessage = message?.isEmpty == false ? message : nil
        if let code = payload["code"] as? Int {
            if code == 401 || (code == 301 && (requiresAuthenticationFor301 || !(nonEmptyMessage.map(CheckedWebResponse.isBusinessMessage) ?? false))) {
                return NeteaseAccountError.authenticationRequired
            }
            if code != 200 {
                if let nonEmptyMessage {
                    return NeteaseWebResponseError(code: code, message: nonEmptyMessage)
                }
                return NeteaseAccountError.server(code)
            }
            if let nonEmptyMessage, !Self.isGenericSuccessMessage(nonEmptyMessage) {
                return NeteaseWebResponseError(code: code, message: nonEmptyMessage)
            }
            return NeteaseAccountError.invalidResponse
        }
        if let nonEmptyMessage, (statusCode != 200 || !Self.isGenericSuccessMessage(nonEmptyMessage)) {
            return NeteaseWebResponseError(code: statusCode, message: nonEmptyMessage)
        }
        return NeteaseAccountError.invalidResponse
    }

    private static func isGenericSuccessMessage(_ message: String) -> Bool {
        let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "success" || normalized == "ok" || normalized == "成功"
    }

    private nonisolated static func decodeErrorSummary(_ error: DecodingError) -> String {
        func formatPath(_ path: [CodingKey]) -> String {
            path.isEmpty ? "<root>" : path.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
        }
        switch error {
        case .keyNotFound(let key, let context):
            return "keyNotFound(\(formatPath(context.codingPath + [key])))"
        case .valueNotFound(_, let context):
            return "valueNotFound(\(formatPath(context.codingPath)))"
        case .typeMismatch(_, let context):
            return "typeMismatch(\(formatPath(context.codingPath)))"
        case .dataCorrupted(let context):
            return "dataCorrupted(\(formatPath(context.codingPath)))"
        @unknown default:
            return "unknown"
        }
    }

    private func responseData(path: String, fields: [String: any Sendable], credential: NeteaseCredential?, profile: EAPIProfile, retryTLS: Bool) async throws -> Data {
        try Task.checkCancellation()
        let request = try prepareEAPIRequest(credential: credential, path: path, fields: fields, profile: profile)
        let raw = try await validatedData(for: request, retryTLS: retryTLS || profile == .playback)
        guard profile == .recommend, !raw.isEmpty else { return raw }
        let firstNonWhitespace = raw.first { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }
        if firstNonWhitespace == UInt8(ascii: "{") || firstNonWhitespace == UInt8(ascii: "[") {
            return raw
        }
        return (try? Self.decrypt(raw)) ?? raw
    }

    private func validatedData(for request: PreparedRequest, retryTLS: Bool) async throws -> Data {
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await dataWithTLSRetry(for: request, enabled: retryTLS) }
        catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where Task.isCancelled || error.code == .cancelled {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            AppLogger.failure(AppLogger.account, "transport.request.failed", error: error)
            throw error
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            AppLogger.account.error("transport.response.non_http")
            throw NeteaseAccountError.invalidResponse
        }
        if !(200..<300).contains(http.statusCode) {
            AppLogger.account.error("transport.response.rejected status=\(http.statusCode)")
            if http.statusCode == 401 { throw NeteaseAccountError.authenticationRequired }
            throw NeteaseAccountError.http(http.statusCode)
        }
        guard !data.isEmpty else {
            AppLogger.account.error("transport.response.empty status=\(http.statusCode)")
            throw NeteaseAccountError.emptyResponse(http.statusCode)
        }
        return data
    }

    @concurrent func uploadPlaybackLog(_ entry: NeteasePendingPlaybackReport, credential: NeteaseCredential) async throws {
        guard let url = URL(string: "https://clientlog3.music.163.com/api/clientlog/encrypt/upload?multiupload=true") else {
            throw NeteaseAccountError.requestEncoding
        }
        let (storage, cookie) = sessionCookies.snapshot(for: credential, url: url)
        let profile = [
            "os": "pc", "osver": NeteaseClientLog.osVersion, "appver": NeteaseClientLog.version,
            "deviceId": deviceID, "mode": "NeoMusic", "channel": "netease",
            "MUSIC_U": credential.musicU, "__csrf": credential.csrf ?? ""
        ]
        let meta = try JSONSerialization.data(withJSONObject: profile, options: .sortedKeys)
        let payload = try NeteaseClientLog.encode(meta: meta, record: NeteaseClientLog.record(entry))
        let file = entry.uploadName
        let boundary = UUID().uuidString
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(file)\"\r\nContent-Type: multipart/form-data\r\n\r\n".utf8)
        body.append(payload)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.httpBody = body
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(NeteaseClientLog.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com/di", forHTTPHeaderField: "Referer")
        request.setValue(Self.cookieHeader(fields: profile, sessionCookie: cookie), forHTTPHeaderField: "Cookie")
        let prepared = PreparedRequest(request: request, authenticated: true, cookieStorage: storage, sessionCookie: cookie)
        let (data, response) = try await dataWithTLSRetry(for: prepared, enabled: false)
        guard let http = response as? HTTPURLResponse else { throw NeteaseAccountError.invalidResponse }
        guard http.statusCode == 200 else { throw NeteaseAccountError.http(http.statusCode) }
        try NeteaseClientLog.validate(data, file: file)
    }

    private func dataWithTLSRetry(for prepared: PreparedRequest, enabled: Bool) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let request = prepared.request
        let redirects = CookieScopedRedirects(authenticated: prepared.authenticated, cookie: prepared.sessionCookie,
                                              storage: prepared.cookieStorage)
        let result: (Data, URLResponse)
        do {
            result = try await session.data(for: request, delegate: redirects)
        } catch let error as URLError where enabled && error.code == .secureConnectionFailed {
            try Task.checkCancellation()
            AppLogger.account.notice("transport.tls.retry code=\(error.code.rawValue)")
            result = try await session.data(for: request, delegate: redirects)
        }
        try Task.checkCancellation()
        if let response = result.1 as? HTTPURLResponse, let storage = prepared.cookieStorage,
           Self.sameOrigin(request.url, response.url) {
            sessionCookies.accept(response, in: storage)
        }
        return result
    }

    func clearSessionCookies(for credential: NeteaseCredential) {
        sessionCookies.clear(for: credential)
    }

    private static func sameOrigin(_ source: URL?, _ target: URL?) -> Bool {
        guard let source, let target, source.scheme == "https", target.scheme == "https",
              let host = source.host else { return false }
        return host.lowercased() == target.host?.lowercased() && (source.port ?? 443) == (target.port ?? 443)
    }

    final class CookieScopedRedirects: NSObject, URLSessionTaskDelegate {
        private let cookie: HTTPCookie?
        private let storage: HTTPCookieStorage?

        init?(authenticated: Bool, cookie: HTTPCookie?, storage: HTTPCookieStorage?) {
            guard authenticated || cookie != nil else { return nil }
            self.cookie = cookie
            self.storage = storage
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            allows(from: response.url, to: request.url) ? request : nil
        }

        func allows(from origin: URL?, to target: URL?) -> Bool {
            guard let url = target, NeteaseAccountClient.sameOrigin(origin, url) else { return false }
            guard let cookie else { return true }
            return storage?.cookies(for: url)?.contains(where: {
                $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path && $0.value == cookie.value
            }) == true
        }
    }

    private static let cookieAllowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
    private static let lowerHexLUT = Array("0123456789abcdef".utf8)
    private static let upperHexLUT = Array("0123456789ABCDEF".utf8)
    private static let webAlphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".utf8)
    private static let webAESFirstKey = Data("0CoJUm6Qyw8W8jud".utf8)
    private nonisolated(unsafe) static let rsaPublicKey: SecKey? = {
        guard let spki = Data(base64Encoded: "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDgtQn2JZ34ZC28NWYpAUd98iZ37BUrX/aKzmFbt7clFSs6sXqHauqKWqdtLkF2KexO40H1YTX8z2lSgBBOAxLsvaklV8k4cBFK9snQXE9/DDaFt6Rr7iVZMldczhC0JNgTz+SHXT6CBHuX3e9SdB1Ua44oncaTWz7OBGLbCiK45wIDAQAB") else { return nil }
        var error: Unmanaged<CFError>?
        return SecKeyCreateWithData(spki.dropFirst(22) as CFData, [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, &error)
    }()

    private static func hexEncoded<S: Sequence>(_ bytes: S, uppercase: Bool) -> String where S.Element == UInt8 {
        let lut = uppercase ? upperHexLUT : lowerHexLUT
        var out: [UInt8] = []
        out.reserveCapacity(bytes.underestimatedCount * 2)
        for byte in bytes {
            out.append(lut[Int(byte >> 4)])
            out.append(lut[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func sanitizeCookieValue(_ value: String) -> String {
        String(value.unicodeScalars.filter { scalar in
            scalar.value > 0x1F && scalar.value != 0x7F && scalar != ";"
        })
    }

    private static func cookieHeader(fields: [String: String], sessionCookie: HTTPCookie?) -> String {
        var pairs = fields.sorted { $0.key < $1.key }.map { name, value in
            "\(name)=\(sanitizeCookieValue(value))"
        }
        if let sessionCookie, let pair = HTTPCookie.requestHeaderFields(with: [sessionCookie])["Cookie"] {
            pairs.append(pair)
        }
        return pairs.joined(separator: "; ")
    }

    private static func randomHex(byteCount: Int) -> String {
        let alphabet = lowerHexLUT
        var generator = SystemRandomNumberGenerator()
        return String(decoding: (0..<(byteCount * 2)).map { _ in alphabet[Int.random(in: 0..<16, using: &generator)] }, as: UTF8.self)
    }

    private final class SessionCookies: @unchecked Sendable {
        private let lock = NSLock()
        private var jars: [String?: HTTPCookieStorage] = [:]

        func snapshot(for credential: NeteaseCredential?, url: URL) -> (HTTPCookieStorage?, HTTPCookie?) {
            let key = credential?.musicU
            return lock.withLock {
                let jar = jars[key] ?? URLSessionConfiguration.ephemeral.httpCookieStorage
                jars[key] = jar
                let cookie = jar?.cookies(for: url)?.first { $0.name == "NMTID" }
                return (jar, cookie)
            }
        }

        func accept(_ response: HTTPURLResponse, in jar: HTTPCookieStorage) {
            guard let url = response.url, let host = url.host?.lowercased(),
                  let value = response.value(forHTTPHeaderField: "Set-Cookie") else { return }
            let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": value], for: url).filter { cookie in
                let domain = cookie.domain.lowercased()
                let isProviderDomain = domain.hasPrefix(".") && domain.hasSuffix(".163.com")
                let matchesDomain = isProviderDomain && (host == domain.dropFirst() || host.hasSuffix(domain))
                return cookie.name == "NMTID" && (domain == host || matchesDomain)
            }
            lock.withLock {
                for cookie in cookies {
                    if cookie.value.isEmpty || cookie.expiresDate.map({ $0.timeIntervalSinceReferenceDate <= Date().timeIntervalSinceReferenceDate }) == true {
                        for existing in jar.cookies ?? []
                            where existing.name == cookie.name && existing.domain == cookie.domain && existing.path == cookie.path {
                            jar.deleteCookie(existing)
                        }
                    } else {
                        jar.setCookies([cookie], for: url, mainDocumentURL: url)
                    }
                }
            }
        }

        func clear(for credential: NeteaseCredential) {
            let key: String? = credential.musicU
            lock.withLock { _ = jars.removeValue(forKey: key) }
        }
    }

    private static func validateCode(_ code: Int, requiresAuthenticationFor301: Bool = true,
                                     failure: () throws -> any Error) throws {
        guard code != 200 else { return }
        let needsAuthentication = code == 401 || (code == 301 && requiresAuthenticationFor301)
        AppLogger.account.error("transport.business.rejected code=\(code)")
        if needsAuthentication { throw NeteaseAccountError.authenticationRequired }
        throw try failure()
    }

    private struct EmptyResponse: Decodable {}
    private struct CheckedResponse<Value: Decodable>: Decodable {
        let value: Value
        private enum CodingKeys: String, CodingKey { case code, message, msg }
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let code = try values.decode(Int.self, forKey: .code)
            try NeteaseAccountClient.validateCode(code) {
                let rawMessage = (try? values.decodeIfPresent(String.self, forKey: .message))
                    ?? (try? values.decodeIfPresent(String.self, forKey: .msg))
                if let cleaned = rawMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty {
                    return NeteaseWebResponseError(code: code, message: cleaned)
                }
                return NeteaseAccountError.server(code)
            }
            value = try Value(from: decoder)
        }
    }

    /*
    The MIT License (MIT)

    Copyright (c) 2013-2022 Binaryify

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in
    all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
    THE SOFTWARE.
    */
    func makeWebRequest(path: String, fields: [String: any Sendable], credential: NeteaseCredential?) throws -> URLRequest {
        try prepareWebRequest(path: path, fields: fields, credential: credential).request
    }

    private func prepareWebRequest(path: String, fields: [String: any Sendable],
                                   credential: NeteaseCredential?) throws -> PreparedRequest {
        var payload = fields
        payload["csrf_token"] = credential?.csrf ?? ""
        let json = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let alphabet = Self.webAlphabet
        var generator = SystemRandomNumberGenerator()
        let secret = Data((0..<16).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &generator)] })
        let first = try Self.encryptCBC(json, key: Self.webAESFirstKey).base64EncodedString()
        let params = try Self.encryptCBC(Data(first.utf8), key: secret).base64EncodedString()
        guard let key = Self.rsaPublicKey else { throw NeteaseAccountError.requestEncoding }
        var error: Unmanaged<CFError>?
        let block = Data(repeating: 0, count: 112) + Data(secret.reversed())
        guard let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionRaw, block as CFData, &error) as Data? else { throw NeteaseAccountError.requestEncoding }
        guard let encoded = params.addingPercentEncoding(withAllowedCharacters: Self.cookieAllowedCharacters) else { throw NeteaseAccountError.requestEncoding }
        let rsa = Self.hexEncoded(encrypted, uppercase: false)
        guard path.hasPrefix("/api/"), path.count > 5,
              let url = URL(string: "https://music.163.com/weapi/" + path.dropFirst(5)) else {
            throw NeteaseAccountError.requestEncoding
        }
        let (storage, cookie) = sessionCookies.snapshot(for: credential, url: url)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpShouldHandleCookies = false
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.163.com", forHTTPHeaderField: "Origin")
        request.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        // Web client profile adapted from NeoDizzy NeteaseClient.makeWebRequest (GPL-3.0).
        // Browser and device cookie profile reference: NeteaseCloudMusicApiEnhanced util/request.js.
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        var cookies = ["__csrf": credential?.csrf ?? "",
                       "os": "pc", "appver": "3.1.17.204416",
                       "osver": "Microsoft-Windows-10-Professional-build-19045-64bit", "channel": "netease",
                       "deviceId": deviceID, "__remember_me": "true", "ntes_kaola_ad": "1",
                       "_ntes_nuid": deviceID, "_ntes_nnid": "\(deviceID),\(timestamp)", "WEVNSM": "1.0.0",
                       "WNMCID": "\(deviceID.prefix(6).lowercased()).\(timestamp).01.0"]
        if let credential { cookies["MUSIC_U"] = credential.musicU }
        if cookie == nil { cookies["NMTID"] = "00O" + Self.randomHex(byteCount: 19) }
        request.setValue(Self.cookieHeader(fields: cookies, sessionCookie: cookie), forHTTPHeaderField: "Cookie")
        request.httpBody = Data("params=\(encoded)&encSecKey=\(rsa)".utf8)
        return PreparedRequest(request: request, authenticated: credential != nil, cookieStorage: storage, sessionCookie: cookie)
    }
    @concurrent func requestWeb(path: String, fields: [String: any Sendable], credential: NeteaseCredential?, retryTLS: Bool = false, retryEmptyResponse: Bool = true) async throws -> Data {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let attempts = retryEmptyResponse ? 3 : 1
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            let request: PreparedRequest
            do {
                request = try prepareWebRequest(path: path, fields: fields, credential: credential)
            } catch {
                Self.logAPIOutcome(channel: "weapi", profile: nil, path: path, startedAt: startedAt, attempts: attempt + 1, error: error)
                throw error
            }
            do {
                let data = try await validatedData(for: request, retryTLS: retryTLS)
                do { _ = try JSONDecoder().decode(CheckedWebResponse.self, from: data) }
                catch let error as DecodingError {
                    AppLogger.account.error("transport.response.decode_failed path=\(path, privacy: .public) detail=\(Self.decodeErrorSummary(error), privacy: .public)")
                    throw Self.decodingFallbackError(from: data, requiresAuthenticationFor301: false)
                }
                Self.logAPIOutcome(channel: "weapi", profile: nil, path: path, startedAt: startedAt, attempts: attempt + 1)
                return data
            } catch NeteaseAccountError.emptyResponse(let status) {
                guard attempt + 1 < attempts else {
                    let failure = NeteaseAccountError.emptyResponse(status)
                    Self.logAPIOutcome(channel: "weapi", profile: nil, path: path, startedAt: startedAt, attempts: attempt + 1, error: failure)
                    throw failure
                }
                AppLogger.network.notice("api.retry channel=weapi path=\(path, privacy: .public) attempt=\(attempt + 1) reason=empty(\(status))")
                try await Task.sleep(for: .milliseconds(180 * (attempt + 1)))
            } catch {
                Self.logAPIOutcome(channel: "weapi", profile: nil, path: path, startedAt: startedAt, attempts: attempt + 1, error: error)
                throw error
            }
        }
        let failure = NeteaseAccountError.invalidResponse
        Self.logAPIOutcome(channel: "weapi", profile: nil, path: path, startedAt: startedAt, attempts: attempts, error: failure)
        throw failure
    }

    private struct CheckedWebResponse: Decodable {
        private enum CodingKeys: String, CodingKey { case code, message, msg }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let code = try values.decode(Int.self, forKey: .code)
            func messages() throws -> (primary: String?, fallback: String?) {
                try (values.decodeIfPresent(String.self, forKey: .message),
                     values.decodeIfPresent(String.self, forKey: .msg))
            }
            try NeteaseAccountClient.validateCode(code, requiresAuthenticationFor301: false) {
                let (primary, fallback) = try messages()
                if code == 301 {
                    guard let reason = [primary, fallback].compactMap({ $0 }).first(where: Self.isBusinessMessage) else {
                        return NeteaseAccountError.authenticationRequired
                    }
                    return NeteaseWebResponseError(code: code, message: reason)
                }
                return NeteaseWebResponseError(code: code, message: primary ?? fallback)
            }
            _ = try messages()
        }

        static func isBusinessMessage(_ message: String) -> Bool {
            let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ".。!！")))
                .replacingOccurrences(of: "登陆", with: "登录")
                .lowercased()
            switch normalized {
            case "", "未登录", "用户未登录", "需要登录", "请登录", "请先登录", "请重新登录",
                 "请登录网易云音乐", "请先登录网易云音乐", "请登录后重试", "登录失效", "登录已失效", "登录过期", "登录已过期",
                 "login required", "not logged in", "please log in", "please login", "please log in again",
                 "login expired", "session expired":
                return false
            default:
                return true
            }
        }
    }

    private static func encryptCBC(_ data: Data, key: Data) throws -> Data {
        try crypt(data, key: key, iv: Data("0102030405060708".utf8), operation: CCOperation(kCCEncrypt))
    }

    private static let eapiKey = Data("e82ckenh8dichen8".utf8)

    private static func encrypt(_ data: Data) throws -> Data {
        try crypt(data, key: eapiKey, operation: CCOperation(kCCEncrypt))
    }

    static func decrypt(_ data: Data) throws -> Data {
        guard !data.isEmpty else { throw NeteaseAccountError.invalidResponse }
        return try crypt(data, key: eapiKey, operation: CCOperation(kCCDecrypt))
    }

    private static func crypt(_ data: Data, key: Data, iv: Data? = nil, operation: CCOperation) throws -> Data {
        guard let output = NeteaseAES.crypt(data, key: key, iv: iv, operation: operation) else {
            throw operation == CCOperation(kCCDecrypt) ? NeteaseAccountError.invalidResponse : NeteaseAccountError.requestEncoding
        }
        return output
    }

    private struct AccountResponse: Decodable {
        let code: Int
        let profile: Profile?
        let isExplicitlySignedOut: Bool

        private enum CodingKeys: String, CodingKey { case code, account, profile }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            code = try values.decode(Int.self, forKey: .code)
            guard code == 200 else {
                profile = nil
                isExplicitlySignedOut = false
                return
            }
            profile = try values.decodeIfPresent(Profile.self, forKey: .profile)
            if values.contains(.account), values.contains(.profile) {
                isExplicitlySignedOut = try values.decodeNil(forKey: .account) && values.decodeNil(forKey: .profile)
            } else {
                isExplicitlySignedOut = false
            }
        }

        struct Profile: Decodable {
            let userId: Int64
            let nickname: String
            let avatarUrl: String?
        }
    }
}

struct NeteaseWebResponseError: LocalizedError, Equatable, Sendable {
    let code: Int
    let message: String?
    var errorDescription: String? {
        if let message, !message.isEmpty { return "\(message)（\(code)）" }
        return "网易云音乐请求失败（\(code)），请稍后重试。"
    }
}

// CommonCrypto primitive shared by account requests and downloaded NCM containers.
nonisolated enum NeteaseAES {
    static func crypt(_ data: Data, key: Data, iv: Data? = nil, operation: CCOperation) -> Data? {
        guard iv == nil || iv?.count == kCCBlockSizeAES128 else { return nil }
        if operation == CCOperation(kCCDecrypt) {
            guard !data.isEmpty, data.count.isMultiple(of: kCCBlockSizeAES128) else { return nil }
        }
        let options = CCOptions(kCCOptionPKCS7Padding | (iv == nil ? kCCOptionECBMode : 0))
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = output.count
        var length = 0
        let status = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                key.withUnsafeBytes { keyBytes in
                    (iv ?? Data()).withUnsafeBytes { vector in
                        CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), options, keyBytes.baseAddress, key.count,
                                iv == nil ? nil : vector.baseAddress, source.baseAddress, data.count,
                                destination.baseAddress, capacity, &length)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        output.count = length
        return output
    }
}
