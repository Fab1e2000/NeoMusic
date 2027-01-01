import CommonCrypto
import CoreGraphics
import CryptoKit
import Foundation
import FrontAMCore
import SwiftUI
import Synchronization
import XCTest
@testable import NeoMusic

final class NeteaseAccountClientTests: XCTestCase, @unchecked Sendable {
    func testSharedAESRoundTripsECBAndCBCAndRejectsInvalidCiphertext() throws {
        let key = Data("0123456789abcdef".utf8)
        let plaintext = Data("Netease shared AES fixture".utf8)
        for iv in [nil, Data("0102030405060708".utf8)] {
            let encrypted = try XCTUnwrap(NeteaseAES.crypt(plaintext, key: key, iv: iv, operation: CCOperation(kCCEncrypt)))
            XCTAssertEqual(NeteaseAES.crypt(encrypted, key: key, iv: iv, operation: CCOperation(kCCDecrypt)), plaintext)
            XCTAssertNil(NeteaseAES.crypt(Data([0]), key: key, iv: iv, operation: CCOperation(kCCDecrypt)))
        }
    }

    func testAuthenticatedRedirectsRequireSameOriginWithOrWithoutAuxiliaryCookie() throws {
        let origin = URL(string: "https://music.163.com")!
        let jar = try XCTUnwrap(URLSessionConfiguration.ephemeral.httpCookieStorage)
        let auxiliary = cookie("NMTID", "fixture")
        jar.setCookie(auxiliary)
        for value in [nil, auxiliary] {
            let policy = try XCTUnwrap(NeteaseAccountClient.CookieScopedRedirects(authenticated: true, cookie: value, storage: jar))
            XCTAssertTrue(policy.allows(from: origin, to: origin.appendingPathComponent("account")))
            XCTAssertFalse(policy.allows(from: origin, to: URL(string: "https://example.org")))
            XCTAssertFalse(policy.allows(from: origin, to: URL(string: "http://music.163.com")))
            XCTAssertFalse(policy.allows(from: origin, to: URL(string: "https://music.163.com:444")))
        }
        jar.deleteCookie(auxiliary)
        let expired = try XCTUnwrap(NeteaseAccountClient.CookieScopedRedirects(authenticated: true, cookie: auxiliary, storage: jar))
        XCTAssertFalse(expired.allows(from: origin, to: origin))
    }

    func testCredentialAcceptsOnlyLiveCookiesFromExactNeteaseDomains() throws {
        let credential = try NeteaseCredential(cookies: [
            cookie("MUSIC_U", "foreign", domain: "evil163.com"),
            cookie("MUSIC_U", "subdomain", domain: "accounts.music.163.com"),
            cookie("MUSIC_U", "root", domain: ".163.com"),
            cookie("MUSIC_U", "music", domain: ".music.163.com"),
            cookie("__csrf", "csrf", domain: "music.163.com"),
            cookie("unrelated", "ignored", domain: "music.163.com")
        ])
        XCTAssertEqual(credential.musicU, "music")
        XCTAssertEqual(credential.csrf, "csrf")
        let encoded = try JSONEncoder().encode(credential)
        XCTAssertEqual(try JSONDecoder().decode(NeteaseCredential.self, from: encoded), credential)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("ignored"))
    }

    func testCredentialRejectsMissingEmptyAndExpiredAuthentication() {
        let inputs: [[HTTPCookie]] = [[], [cookie("__csrf", "csrf")],
                                    [cookie("MUSIC_U", " ")],
                                    [cookie("MUSIC_U", "expired", expires: Date(timeIntervalSinceNow: -60))],
                                    [cookie("MUSIC_U", "foreign", domain: "music.163.com.example.com")]]
        for cookies in inputs {
            XCTAssertThrowsError(try NeteaseCredential(cookies: cookies)) {
                XCTAssertEqual($0 as? NeteaseAccountError, .authenticationRequired)
            }
        }
        XCTAssertThrowsError(try JSONDecoder().decode(NeteaseCredential.self, from: Data(#"{"musicU":""}"#.utf8)))
    }

    @MainActor func testEphemeralConfigurationAndEncryptedAccountRequest() throws {
        let configuration = NeteaseAccountClient.sessionConfiguration()
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertNil(configuration.urlCache)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        let credential = try NeteaseCredential(musicU: "fixture-token", csrf: "fixture-csrf")
        let request = try NeteaseAccountClient(deviceID: "fixture-device").makeRequest(credential: credential)
        XCTAssertEqual(request.url?.absoluteString, "https://interface.music.163.com/eapi/w/nuser/account/get")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        let cookies = try XCTUnwrap(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertTrue(cookies.contains("MUSIC_U=fixture-token"))
        XCTAssertTrue(cookies.contains("os=pc"))
        XCTAssertTrue(cookies.contains("appver=3.1.17.204416"))
        XCTAssertFalse(cookies.contains("NMTID="))
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "NeteaseMusic 9.0.90/5038 (iPhone; iOS 16.2; zh_CN)")
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.hasPrefix("params="))
        XCTAssertFalse(body.contains("fixture-token"))
        let framed = try decrypt(String(body.dropFirst("params=".count)))
        let parts = framed.components(separatedBy: "-36cd479b6b5-")
        XCTAssertEqual(parts.count, 3)
        guard parts.count == 3 else { return }
        XCTAssertEqual(parts[0], "/api/w/nuser/account/get")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any])
        let header = try XCTUnwrap(payload["header"] as? [String: String])
        XCTAssertEqual(header["MUSIC_U"], "fixture-token")
        XCTAssertEqual(header["__csrf"], "fixture-csrf")
        XCTAssertEqual(header["deviceId"], "fixture-device")
        XCTAssertEqual(header["os"], "pc")
        XCTAssertEqual(header["osver"], "Microsoft-Windows-10-Professional-build-19045-64bit")
        XCTAssertEqual(header["appver"], "3.1.17.204416")
        XCTAssertEqual(header["channel"], "netease")
        XCTAssertEqual(header["versioncode"], "140")
        XCTAssertEqual(header["resolution"], "1920x1080")
        XCTAssertNil(header["NMTID"])
        XCTAssertEqual(payload["e_r"] as? Bool, false)
        let expectedDigest = Insecure.MD5.hash(data: Data("nobody\(parts[0])use\(parts[1])md5forencrypt".utf8))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(parts[2], expectedDigest)

        let playbackRequest = try NeteaseAccountClient(deviceID: "fixture-device")
            .makeRequest(credential: credential, path: "/api/song/enhance/player/url/v1", profile: .playback)
        let playbackHeader = try eapiHeader(of: playbackRequest)
        XCTAssertEqual(playbackHeader["os"], "ios")
        XCTAssertEqual(playbackHeader["appver"], "9.0.90")

        let clientLogRequest = try NeteaseAccountClient(deviceID: "fixture-device")
            .makeRequest(credential: credential, path: "/api/feedback/weblog", profile: .clientLog)
        XCTAssertEqual(clientLogRequest.url?.absoluteString, "https://clientlog.music.163.com/eapi/feedback/weblog")
        let clientLogHeader = try eapiHeader(of: clientLogRequest)
        XCTAssertEqual(clientLogHeader["os"], "pc")
        XCTAssertEqual(clientLogHeader["appver"], NeteaseClientLog.version)
    }

    func testPersistedDeviceIDRemainsStableAcrossClientInstances() throws {
        let suiteName = "netease-device-id-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = NeteaseAccountClient(defaults: defaults)
        let second = NeteaseAccountClient(defaults: defaults)
        XCTAssertEqual(first.deviceID.count, 52)
        XCTAssertEqual(first.deviceID, second.deviceID)
        XCTAssertEqual(defaults.string(forKey: AppDefaultsKey.neteaseDeviceID), first.deviceID)
    }

    @MainActor func testServerNMTIDIsReusedAcrossWebAndEAPIForSameCredential() async throws {
        let (client, session) = makeClient(body: #"{"code":200,"profile":{"userId":7,"nickname":"Name"}}"#)
        defer { session.invalidateAndCancel() }
        let credential = try credential()
        let other = try NeteaseCredential(musicU: "other-credential")
        let token = "issued+value=="
        let initial = try client.makeWebRequest(path: "/api/album/sub", fields: [:], credential: credential)
        XCTAssertFalse(initial.value(forHTTPHeaderField: "Cookie")?.contains("NMTID=\(token)") == true)

        NeteaseAccountURLProtocol.state.withLock {
            $0.headers = ["set-cookie": "NMTID=\(token); Domain=.music.163.com; Path=/; Secure; HttpOnly"]
        }
        _ = try await client.requestWeb(path: "/api/album/sub", fields: [:], credential: credential)
        NeteaseAccountURLProtocol.state.withLock { $0.headers = [:] }

        for profile in [NeteaseAccountClient.EAPIProfile.account, .playback, .search] {
            let request = try client.makeRequest(credential: credential, profile: profile)
            XCTAssertEqual(try eapiHeader(of: request)["NMTID"], token)
            XCTAssertTrue(request.value(forHTTPHeaderField: "Cookie")?.contains("NMTID=\(token)") == true)
        }
        _ = try await client.profile(credential: credential)
        _ = try await client.requestWeb(path: "/api/album/sub", fields: [:], credential: credential)
        let sentCookies = NeteaseAccountURLProtocol.state.withLock { $0.sentCookies }
        XCTAssertEqual(sentCookies.map { $0.contains("NMTID=\(token)") }, [false, true, true])

        for credential in [other, nil] {
            let request = try client.makeRequest(credential: credential)
            XCTAssertNil(try eapiHeader(of: request)["NMTID"])
            XCTAssertFalse(request.value(forHTTPHeaderField: "Cookie")?.contains("NMTID=") == true)
        }
        client.clearSessionCookies(for: credential)
        XCTAssertNil(try eapiHeader(of: client.makeRequest(credential: credential))["NMTID"])
    }

    @MainActor func testNMTIDHonorsHostPathAndServerDeletion() async throws {
        let (client, session) = makeClient(body: #"{"code":200,"profile":{"userId":7,"nickname":"Name"}}"#)
        defer { session.invalidateAndCancel() }
        let credential = try credential()
        NeteaseAccountURLProtocol.state.withLock {
            $0.headers = ["Set-Cookie": "NMTID=host-only; Path=/eapi/w; Secure"]
        }
        _ = try await client.profile(credential: credential)
        XCTAssertEqual(try eapiHeader(of: client.makeRequest(credential: credential))["NMTID"], "host-only")

        let web = try client.makeWebRequest(path: "/api/album/sub", fields: [:], credential: credential)
        let otherPath = try client.makeRequest(credential: credential, path: "/api/artist/sub")
        XCTAssertFalse(web.value(forHTTPHeaderField: "Cookie")?.contains("NMTID=host-only") == true)
        XCTAssertNil(try eapiHeader(of: otherPath)["NMTID"])

        NeteaseAccountURLProtocol.state.withLock {
            $0.headers = ["Set-Cookie": "NMTID=; Path=/eapi/w; Max-Age=0; Secure"]
        }
        _ = try await client.profile(credential: credential)
        XCTAssertNil(try eapiHeader(of: client.makeRequest(credential: credential))["NMTID"])
    }

    @MainActor func testClearedSessionDoesNotAcceptLateResponseIntoNewCookieStorage() async throws {
        let (client, session) = makeClient(body: #"{"code":200,"profile":{"userId":7,"nickname":"Name"}}"#)
        defer { session.invalidateAndCancel() }
        let credential = try credential()
        let started = expectation(description: "Old request started")
        NeteaseAccountURLProtocol.state.withLock {
            $0.wait = true
            $0.started = started
            $0.headers = ["Set-Cookie": "NMTID=old; Path=/; Secure"]
        }
        let request = Task { try await client.profile(credential: credential) }
        await fulfillment(of: [started], timeout: 2)
        client.clearSessionCookies(for: credential)
        NeteaseAccountURLProtocol.finishPending()
        _ = try await request.value
        XCTAssertNil(try eapiHeader(of: client.makeRequest(credential: credential))["NMTID"])
    }

    @MainActor func testProfileDecodesStableIdentityAndOptionalAvatar() async throws {
        let (client, session) = makeClient(body: #"{"code":200,"profile":{"userId":922337203685477,"nickname":"听众","avatarUrl":"https://p1.music.126.net/avatar.jpg"}}"#)
        defer { session.invalidateAndCancel() }
        let profile = try await client.profile(credential: credential())
        XCTAssertEqual(profile.userID, 922337203685477)
        XCTAssertEqual(profile.nickname, "听众")
        XCTAssertEqual(profile.avatarURL?.host, "p1.music.126.net")
        NeteaseAccountURLProtocol.state.withLock {
            $0.body = Data(#"{"code":200,"profile":{"userId":7,"nickname":"无头像"}}"#.utf8)
        }
        let withoutAvatar = try await client.profile(credential: credential())
        XCTAssertNil(withoutAvatar.avatarURL)
    }

    @MainActor func testAuthenticationServerHTTPAndMalformedResponsesStayDistinct() async throws {
        let cases: [(String, Int, NeteaseAccountError)] = [
            (#"{"code":301}"#, 200, .authenticationRequired),
            (#"{"code":401}"#, 200, .authenticationRequired),
            (#"{"code":200,"account":null,"profile":null}"#, 200, .authenticationRequired),
            (#"{"code":301,"profile":{"unexpected":true}}"#, 200, .authenticationRequired),
            ("", 401, .authenticationRequired),
            ("", 503, .http(503)),
            (#"{"code":460}"#, 200, .server(460)),
            ("", 200, .emptyResponse(200)),
            (#"{"code":200}"#, 200, .invalidResponse),
            (#"{"code":200,"profile":null}"#, 200, .invalidResponse),
            (#"{"code":200,"account":null}"#, 200, .invalidResponse),
            (#"{"code":200,"account":{"id":7},"profile":null}"#, 200, .invalidResponse),
            (#"{"code":200,"profile":{"userId":0,"nickname":"invalid"}}"#, 200, .invalidResponse),
            (#"{"code":200,"profile":{"userId":8,"nickname":" "}}"#, 200, .invalidResponse)
        ]
        for (body, status, expected) in cases {
            let (client, session) = makeClient(body: body, status: status)
            do { _ = try await client.profile(credential: credential()); XCTFail("Accepted \(expected)") }
            catch { XCTAssertEqual(error as? NeteaseAccountError, expected) }
            session.invalidateAndCancel()
        }
    }

    @MainActor func testHTTPAvatarUpgradesToHTTPSAndInvalidAvatarPreservesAccount() async throws {
        let avatars: [(String, String?)] = [
            ("http://p1.music.126.net/avatar.jpg?param=160y160", "https://p1.music.126.net/avatar.jpg?param=160y160"),
            ("https://p1.music.126.net/avatar.jpg", "https://p1.music.126.net/avatar.jpg"),
            ("file:///tmp/avatar.jpg", nil),
            ("https:///avatar.jpg", nil),
            ("/avatar.jpg", nil),
            ("", nil)
        ]
        for (avatar, expected) in avatars {
            let data = try JSONSerialization.data(withJSONObject: [
                "code": 200,
                "profile": ["userId": 7, "nickname": "听众", "avatarUrl": avatar]
            ])
            let (client, session) = makeClient(body: String(decoding: data, as: UTF8.self))
            let profile = try await client.profile(credential: credential())
            XCTAssertEqual(profile.userID, 7)
            XCTAssertEqual(profile.nickname, "听众")
            XCTAssertEqual(profile.avatarURL?.absoluteString, expected)
            session.invalidateAndCancel()
        }
    }

    @MainActor func testRawEAPINormalizesMalformedResponses() async throws {
        let cases: [(String, NeteaseAccountError)] = [
            ("", .emptyResponse(200)),
            ("<html>Unavailable</html>", .invalidResponse),
            ("{}", .invalidResponse),
            (#"{"code":"200"}"#, .invalidResponse)
        ]
        for (body, expected) in cases {
            let (client, session) = makeClient(body: body)
            defer { session.invalidateAndCancel() }
            do {
                _ = try await client.request(path: "/api/test", credential: credential())
                XCTFail("Accepted malformed EAPI response")
            } catch { XCTAssertEqual(error as? NeteaseAccountError, expected) }
        }
    }

    @MainActor func testTypedEAPINormalizesMalformedEnvelopeAndPayload() async throws {
        struct Response: Decodable, Sendable { let value: Int }
        let cases: [(String, NeteaseAccountError)] = [
            ("", .emptyResponse(200)),
            ("{}", .invalidResponse),
            (#"{"code":"200"}"#, .invalidResponse),
            (#"{"code":200}"#, .invalidResponse),
            (#"{"code":200,"value":"invalid"}"#, .invalidResponse)
        ]
        for (body, expected) in cases {
            let (client, session) = makeClient(body: body)
            defer { session.invalidateAndCancel() }
            do {
                let _: Response = try await client.decoded(path: "/api/test", fields: [:], credential: credential())
                XCTFail("Accepted malformed typed EAPI response")
            } catch { XCTAssertEqual(error as? NeteaseAccountError, expected) }
        }
    }

    @MainActor func testRawEAPIPreservesAuthenticationAndServerErrors() async throws {
        for (body, expected) in [(#"{"code":301}"#, NeteaseAccountError.authenticationRequired),
                                 (#"{"code":460}"#, .server(460))] {
            let (client, session) = makeClient(body: body)
            defer { session.invalidateAndCancel() }
            do {
                _ = try await client.request(path: "/api/test", credential: credential())
                XCTFail("Accepted rejected EAPI response")
            } catch { XCTAssertEqual(error as? NeteaseAccountError, expected) }
        }
    }

    @MainActor func testWEAPINormalizesMalformedResponses() async throws {
        let cases: [(String, NeteaseAccountError)] = [
            ("", .emptyResponse(200)),
            ("<html>Unavailable</html>", .invalidResponse),
            ("{}", .invalidResponse),
            (#"{"code":"200"}"#, .invalidResponse)
        ]
        for (body, expected) in cases {
            let (client, session) = makeClient(body: body)
            defer { session.invalidateAndCancel() }
            do {
                _ = try await client.requestWeb(path: "/api/test", fields: [:], credential: credential(), retryEmptyResponse: false)
                XCTFail("Accepted malformed WEAPI response")
            } catch { XCTAssertEqual(error as? NeteaseAccountError, expected) }
        }
    }

    @MainActor func testDecodeFailureExtractsServerCodeAndMessageInsteadOfInvalidResponse() async throws {
        struct Response: Decodable, Sendable { let value: Int }
        let cases: [(String, Int, String)] = [
            (#"{"code":400,"msg":"参数异常"}"#, 400, "参数异常"),
            (#"{"code":200,"message":"服务暂不可用"}"#, 200, "服务暂不可用")
        ]
        for (body, code, message) in cases {
            let (client, session) = makeClient(body: body)
            defer { session.invalidateAndCancel() }
            do {
                let _: Response = try await client.decoded(path: "/api/test", fields: [:], credential: credential())
                XCTFail("Expected server message error")
            } catch let error as NeteaseWebResponseError {
                XCTAssertEqual(error, NeteaseWebResponseError(code: code, message: message))
            }
        }
    }

    @MainActor func testWEAPIClassifiesHTTPAuthenticationAndOtherStatusFailures() async throws {
        for (status, expected) in [(401, NeteaseAccountError.authenticationRequired), (403, .http(403)), (503, .http(503))] {
            let (client, session) = makeClient(status: status)
            defer { session.invalidateAndCancel() }
            do {
                _ = try await client.requestWeb(path: "/api/test", fields: [:], credential: credential())
                XCTFail("Accepted HTTP failure")
            } catch { XCTAssertEqual(error as? NeteaseAccountError, expected) }
        }
    }

    @MainActor func testWEAPIClassifiesBusinessAuthenticationAndPreservesOtherErrors() async throws {
        let credential = try credential()
        for body in [
            #"{"code":301}"#,
            #"{"code":301,"message":null,"msg":"  "}"#,
            #"{"code":301,"message":"请先登录。"}"#,
            #"{"code":301,"msg":"Session expired"}"#,
            #"{"code":401,"message":"专辑暂不支持收藏"}"#,
            #"{"code":401,"message":1}"#
        ] {
            let (client, session) = makeClient(body: body)
            defer { session.invalidateAndCancel() }
            do {
                _ = try await client.requestWeb(path: "/api/test", fields: [:], credential: credential)
                XCTFail("Accepted business authentication failure")
            } catch { XCTAssertEqual(error as? NeteaseAccountError, .authenticationRequired) }
        }
        for (body, code, message) in [
            (#"{"code":301,"msg":"专辑暂不支持收藏"}"#, 301, "专辑暂不支持收藏"),
            (#"{"code":301,"message":" ","msg":"暂时无法收藏"}"#, 301, "暂时无法收藏"),
            (#"{"code":301,"message":"暂时无法收藏","msg":"请先登录"}"#, 301, "暂时无法收藏"),
            (#"{"code":301,"message":"登录状态正常，但专辑暂不支持收藏"}"#, 301, "登录状态正常，但专辑暂不支持收藏"),
            (#"{"code":-460,"message":"primary","msg":"fallback"}"#, -460, "primary"),
            (#"{"code":-460,"msg":"fallback"}"#, -460, "fallback")
        ] {
            let (client, session) = makeClient(body: body)
            defer { session.invalidateAndCancel() }
            do {
                _ = try await client.requestWeb(path: "/api/test", fields: [:], credential: credential)
                XCTFail("Accepted other business failure")
            } catch {
                XCTAssertEqual(error as? NeteaseWebResponseError, .init(code: code, message: message))
            }
        }
    }

    @MainActor func testWEAPIPreservesNetworkAndCancellationErrors() async throws {
        for code in [URLError.Code.notConnectedToInternet, .cancelled] {
            let (client, session) = makeClient(error: URLError(code))
            defer { session.invalidateAndCancel() }
            do {
                _ = try await client.requestWeb(path: "/api/test", fields: [:], credential: credential())
                XCTFail("Accepted URLSession failure")
            } catch {
                if code == .cancelled {
                    XCTAssertTrue(error is CancellationError)
                } else {
                    XCTAssertEqual((error as? URLError)?.code, code)
                }
            }
        }
    }

    @MainActor func testNetworkFailureRetainsURLFailureCode() async throws {
        let (client, session) = makeClient(error: URLError(.notConnectedToInternet))
        defer { session.invalidateAndCancel() }
        do { _ = try await client.profile(credential: credential()); XCTFail("Accepted offline request") }
        catch { XCTAssertEqual(error as? NeteaseAccountError, .network(.notConnectedToInternet)) }
    }

    @MainActor func testCancellationStopsURLSessionRequest() async throws {
        let started = expectation(description: "Request started")
        let stopped = expectation(description: "Request cancelled")
        let (client, session) = makeClient()
        defer { session.invalidateAndCancel() }
        NeteaseAccountURLProtocol.state.withLock {
            $0.wait = true
            $0.started = started
            $0.stopped = stopped
        }
        let credential = try credential()
        let task = Task { try await client.profile(credential: credential) }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled request returned a profile") }
        catch { XCTAssertTrue(error is CancellationError) }
        await fulfillment(of: [stopped], timeout: 2)
    }

    @MainActor func testCancellationBelongsToTheRequestThatCapturedItsFixture() async throws {
        let firstStarted = expectation(description: "First request started")
        let firstStopped = expectation(description: "First request cancelled")
        let (firstClient, firstSession) = makeClient()
        defer { firstSession.invalidateAndCancel() }
        NeteaseAccountURLProtocol.state.withLock {
            $0.wait = true
            $0.started = firstStarted
            $0.stopped = firstStopped
        }
        let credential = try credential()
        let firstTask = Task { try await firstClient.profile(credential: credential) }
        await fulfillment(of: [firstStarted], timeout: 2)

        let secondStarted = expectation(description: "Second request started")
        let secondStopped = expectation(description: "Second request cancelled")
        let (secondClient, secondSession) = makeClient()
        defer { secondSession.invalidateAndCancel() }
        NeteaseAccountURLProtocol.state.withLock {
            $0.wait = true
            $0.started = secondStarted
            $0.stopped = secondStopped
        }
        let secondTask = Task { try await secondClient.profile(credential: credential) }
        await fulfillment(of: [secondStarted], timeout: 2)

        firstTask.cancel()
        do { _ = try await firstTask.value; XCTFail("First cancelled request returned a profile") }
        catch { XCTAssertTrue(error is CancellationError) }
        await fulfillment(of: [firstStopped], timeout: 2)

        secondTask.cancel()
        do { _ = try await secondTask.value; XCTFail("Second cancelled request returned a profile") }
        catch { XCTAssertTrue(error is CancellationError) }
        await fulfillment(of: [secondStopped], timeout: 2)
    }

    func testEmptyEmbeddedPrivilegeDoesNotMaskExternalUnavailablePrivilege() throws {
        struct Payload: Decodable {
            let songs: [NeteaseSongPayload.Music]
            let privileges: NeteaseSongPayload.LossyList<NeteaseSongPayload.Privilege>?
        }
        let json = """
        {
            "songs": [
                {"id": 1001, "name": "Unavailable", "status": 0, "privilege": {}},
                {"id": 1002, "name": "Cloud", "status": 0, "privilege": {}},
                {"id": 1003, "name": "EmbeddedCloud", "status": 0, "privilege": {"cs": true}},
                {"id": 1004, "name": "StatusFallback", "status": -200, "privilege": {}}
            ],
            "privileges": [
                {"id": 1001, "st": -200},
                {"id": 1002, "st": -200, "cs": true},
                {"id": 1003, "st": -200}
            ]
        }
        """
        let decoded = try JSONDecoder().decode(Payload.self, from: Data(json.utf8))
        let privileges = NeteaseSongPayload.privilegeMap([decoded.privileges])
        let songsByID = Dictionary(uniqueKeysWithValues: decoded.songs.map { ($0.id, $0.model(privileges: privileges)) })

        XCTAssertEqual(songsByID[1001]?.unavailable, true)
        XCTAssertEqual(songsByID[1002]?.unavailable, false)
        XCTAssertEqual(songsByID[1003]?.unavailable, false)
        XCTAssertEqual(songsByID[1004]?.unavailable, true)
    }

    private func offlineArtworkSession() -> URLSession {
        let s = PlayerTestFixtures.makeOfflineURLSession()
        addTeardownBlock { s.invalidateAndCancel() }
        return s
    }

    @MainActor private func makeClient(body: String = "", status: Int = 200, error: URLError? = nil) -> (NeteaseAccountClient, URLSession) {
        NeteaseAccountURLProtocol.state.withLock { $0 = .init(body: Data(body.utf8), status: status, error: error) }
        let configuration = NeteaseAccountClient.sessionConfiguration()
        configuration.protocolClasses = [NeteaseAccountURLProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel() }
        return (NeteaseAccountClient(session: session, deviceID: "fixture-device"), session)
    }

    private func credential() throws -> NeteaseCredential { try .init(musicU: "fixture-token") }

    private func eapiHeader(of request: URLRequest) throws -> [String: String] {
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        let frame = try decrypt(String(body.dropFirst("params=".count)))
        let json = try XCTUnwrap(frame.components(separatedBy: "-36cd479b6b5-").dropFirst().first)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        return try XCTUnwrap(payload["header"] as? [String: String])
    }

    private func cookie(_ name: String, _ value: String, domain: String = "music.163.com", expires: Date? = nil) -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: "/", .secure: "TRUE"]
        if let expires { properties[.expires] = expires }
        return HTTPCookie(properties: properties)!
    }

    private func decrypt(_ hex: String) throws -> String {
        let bytes = Array(hex.utf8)
        let data = Data(stride(from: 0, to: bytes.count, by: 2).map {
            UInt8(String(bytes: bytes[$0..<$0 + 2], encoding: .utf8)!, radix: 16)!
        })
        let key = "e82ckenh8dichen8"
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = output.count
        var length = 0
        let status = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                key.withCString { key in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode), key, kCCKeySizeAES128, nil,
                            source.baseAddress, data.count, destination.baseAddress, capacity, &length)
                }
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        output.count = length
        return try XCTUnwrap(String(data: output, encoding: .utf8))
    }
}
