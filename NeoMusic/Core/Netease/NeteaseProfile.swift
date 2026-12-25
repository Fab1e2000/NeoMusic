import Foundation
import Security

struct NeteaseProfile: Codable, Equatable, Sendable {
    let userID: Int64
    let nickname: String
    let avatarURL: URL?
}

struct NeteaseCredential: Codable, Equatable, Sendable {
    let musicU: String
    let csrf: String?

    init(musicU: String, csrf: String? = nil) throws {
        let trimmedMusicU = musicU.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMusicU.isEmpty else {
            throw NeteaseAccountError.authenticationRequired
        }
        self.musicU = trimmedMusicU
        let trimmedCSRF = csrf?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.csrf = trimmedCSRF?.isEmpty == false ? trimmedCSRF : nil
    }

    init(cookies: [HTTPCookie]) throws {
        let now = Date()
        let allowed = cookies.filter {
            let domain = Self.domain($0)
            return (domain == "music.163.com" || domain == "163.com")
                && ($0.name == "MUSIC_U" || $0.name == "__csrf")
                && ($0.expiresDate.map { $0 > now } ?? true)
                && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        func value(named name: String) -> String? {
            allowed.first { $0.name == name && Self.domain($0) == "music.163.com" }?.value
                ?? allowed.first { $0.name == name }?.value
        }
        try self.init(musicU: value(named: "MUSIC_U") ?? "", csrf: value(named: "__csrf"))
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(musicU: values.decode(String.self, forKey: .musicU),
                      csrf: values.decodeIfPresent(String.self, forKey: .csrf))
    }

    private static func domain(_ cookie: HTTPCookie) -> String {
        cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
    }
}

struct NeteaseSavedSession: Codable, Equatable, Sendable {
    let profile: NeteaseProfile
    let credential: NeteaseCredential
}

enum NeteaseAccountError: Error, LocalizedError, Equatable, Sendable {
    case authenticationRequired
    case requestEncoding
    case invalidResponse
    case emptyResponse(Int)
    case network(URLError.Code)
    case http(Int)
    case server(Int)
    case keychain(Int32)
    case invalidSavedSession

    var isEmptyResponse: Bool {
        if case .emptyResponse = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .authenticationRequired: "请登录网易云音乐。"
        case .requestEncoding: "无法生成网易云请求，请重试。"
        case .invalidResponse: "网易云音乐返回的数据无法读取，请重试。"
        case .emptyResponse(let status): "网易云音乐返回了空响应（HTTP \(status)），请重试。"
        case .network: "连接网易云音乐失败，请检查网络后重试。"
        case .http(let status): "网易云音乐连接失败（HTTP \(status)），请稍后重试。"
        case .server(-460): "网易云音乐拒绝了此次请求（-460）。"
        case .server(let code): "网易云音乐请求失败（\(code)），请稍后重试。"
        case .keychain(errSecMissingEntitlement): "当前应用缺少访问登录凭据的权限，请检查应用签名后重试。"
        case .keychain: "登录凭据暂时无法读取或保存，请稍后重新验证。"
        case .invalidSavedSession: "保存的登录资料无法读取，请重新登录。"
        }
    }

    static func shouldReconcileWrite(after error: Error) -> Bool {
        if error is CancellationError { return false }
        if error is DecodingError { return true }
        if let webError = error as? NeteaseWebResponseError {
            return webError.code >= 500 || webError.code == 408
        }
        let code: URLError.Code
        if let urlError = error as? URLError {
            code = urlError.code
        } else if let accountError = error as? NeteaseAccountError {
            switch accountError {
            case .authenticationRequired, .requestEncoding, .keychain, .invalidSavedSession:
                return false
            case .invalidResponse, .emptyResponse:
                return true
            case .http(let status):
                return status >= 500 || status == 408
            case .server(let serverCode):
                return serverCode >= 500 || serverCode == 408
            case .network(let networkCode):
                code = networkCode
            }
        } else {
            return false
        }
        switch code {
        case .cancelled, .notConnectedToInternet,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .dataNotAllowed,
             .internationalRoamingOff, .callIsActive, .secureConnectionFailed,
             .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired:
            return false
        case .timedOut, .networkConnectionLost, .badServerResponse, .cannotParseResponse,
             .zeroByteResource, .cannotDecodeRawData, .cannotDecodeContentData:
            return true
        default:
            return true
        }
    }

    var technicalDetails: String? {
        switch self {
        case .emptyResponse(let status): "HTTP \(status) 空响应"
        case .network(let code): "NSURLErrorDomain (\(code.rawValue))"
        case .http(let code): "HTTP \(code)"
        case .server(let code): "网易云音乐错误码 \(code)"
        case .keychain(let status): "Keychain OSStatus \(status)"
        default: nil
        }
    }
}
