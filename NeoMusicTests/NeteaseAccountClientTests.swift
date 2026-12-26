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
        XCTAssertEqual(clientLogHeader["os"], "osx")
        XCTAssertEqual(clientLogHeader["appver"], "3.1.17.204416")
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

private final class NeteaseAccountURLProtocol: URLProtocol, @unchecked Sendable {
    struct State: Sendable {
        var body = Data()
        var status = 200
        var error: URLError?
        var headers: [String: String] = [:]
        var sentCookies: [String] = []
        var pending: NeteaseAccountURLProtocol?
        var wait = false
        var started: XCTestExpectation?
        var stopped: XCTestExpectation?
    }
    static let state = Mutex(State())
    private let stopExpectation = Mutex<XCTestExpectation?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let state = Self.state.withLock { state in
            state.sentCookies.append(request.value(forHTTPHeaderField: "Cookie") ?? "")
            if state.wait { state.pending = self }
            return state
        }
        stopExpectation.withLock { $0 = state.stopped }
        state.started?.fulfill()
        guard !state.wait else { return }
        finish(state)
    }

    static func finishPending() {
        let snapshot = state.withLock { state in
            let snapshot = state
            state.pending = nil
            return snapshot
        }
        snapshot.pending?.finish(snapshot)
    }

    private func finish(_ state: State) {
        if let error = state.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: state.status, httpVersion: nil, headerFields: state.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: state.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        Self.state.withLock { if $0.pending === self { $0.pending = nil } }
        let expectation = stopExpectation.withLock { pending in
            defer { pending = nil }
            return pending
        }
        expectation?.fulfill()
    }
}

@MainActor
final class NeteaseHomeDynamicFeedTests: XCTestCase {
    private func offlineArtworkSession() -> URLSession {
        let s = PlayerTestFixtures.makeOfflineURLSession()
        addTeardownBlock { s.invalidateAndCancel() }
        return s
    }

    private func makeSong(_ id: Int64, title: String, artist: String = "Artist") -> NeteaseMusicSong {
        .init(
            id: id,
            title: title,
            artist: artist,
            album: "Album",
            artworkURL: nil,
            duration: 180,
            albumID: id + 1_000
        )
    }

    private func makeBlock(
        code: String,
        title: String,
        creatives: [NeteaseHomeFeed.Creative]
    ) -> NeteaseHomeFeed.Block {
        .init(
            blockCode: code,
            uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
            creatives: creatives
        )
    }

    private func makeResource(
        type: String,
        id: Int64,
        title: String,
        subtitle: String = ""
    ) -> NeteaseHomeFeed.Resource {
        .init(
            type: type,
            id: id,
            title: title,
            artist: subtitle,
            image: nil
        )
    }

    func testDynamicFeedPreservesNativeOrderSplitsDualReleaseBlockAndFiltersNonMusicBlocks() throws {
        let s1 = makeSong(101, title: "before light", artist: "keeno")
        let s2 = makeSong(102, title: "束花线", artist: "花譜")
        let s3 = makeSong(103, title: "雨女", artist: "TsukiP")
        let s4 = makeSong(104, title: "スロウリー", artist: "明透")
        let s5 = makeSong(105, title: "コンパスローズ", artist: "世界電情")
        let s6 = makeSong(106, title: "いつか分かる", artist: "nananinari")
        let s7 = makeSong(107, title: "夜行新曲", artist: "春猿火")
        let s8 = makeSong(108, title: "晨雾新曲", artist: "ヰ世界情緒")

        let feed = NeteaseHomeFeed(
            blocks: [
                makeBlock(code: "HOMEPAGE_BANNER", title: "横幅广告", creatives: [
                    .init(creativeId: "b1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "album", id: 901, title: "广告专辑")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_OLD_DRAGON_BALL", title: "入口", creatives: []),
                makeBlock(code: "HOMEPAGE_BLOCK_PLAYLIST_RCMD", title: "推荐歌单", creatives: [
                    .init(creativeId: "p1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 201, title: "夜晚散步")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_STYLE_RCMD", title: "根据你喜欢的歌曲推荐", creatives: [
                    .init(creativeId: "group-a", creativeType: nil, uiElement: nil, resources: [.init(song: s1), .init(song: s2)]),
                    .init(creativeId: "group-b", creativeType: nil, uiElement: nil, resources: [.init(song: s3), .init(song: s4)])
                ]),
                makeBlock(code: "HOMEPAGE_MUSIC_CALENDAR", title: "音乐日历", creatives: [
                    .init(creativeId: "cal-1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "album", id: 902, title: "日历预告专辑")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_MGC_PLAYLIST", title: "你的雷达歌单", creatives: [
                    .init(creativeId: "r1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 202, title: "私人雷达", subtitle: "云音乐私人雷达")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_VIDEO_PLAYLIST", title: "视频合辑", creatives: [
                    .init(creativeId: "v1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 903, title: "视频歌单伪装")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_STYLE_RCMD", title: "专属你的「放松」精选", creatives: [
                    .init(creativeId: "relax-1", creativeType: nil, uiElement: nil, resources: [.init(song: s5)]),
                    .init(creativeId: "relax-2", creativeType: nil, uiElement: nil, resources: [.init(song: s6)])
                ]),
                makeBlock(code: "HOMEPAGE_VOICELIST_RCMD", title: "热门播客", creatives: [
                    .init(creativeId: "pod-1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 904, title: "播客节目")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG", title: "新歌新碟", creatives: [
                    .init(creativeId: "new-s1", creativeType: nil, uiElement: nil, resources: [.init(song: s7)]),
                    .init(creativeId: "new-s2", creativeType: nil, uiElement: nil, resources: [.init(song: s8)]),
                    .init(creativeId: "new-a1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "album", id: 301, title: "NEW ROMANCER", subtitle: "RIM")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG", title: "每周新热趋势", creatives: [
                    .init(creativeId: "trend-1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 203, title: "独立电子新潮")])
                ])
            ],
            hasMore: false,
            cursor: nil
        )

        let sections = HomeMusicIntegration.feedSections(feed, ownerID: "42", artwork: { _ in .playlist })
        XCTAssertEqual(
            sections.map(\.title),
            [
                "推荐歌单",
                "根据你喜欢的歌曲推荐",
                "你的雷达歌单",
                "专属你的「放松」精选",
                "新歌速递",
                "新碟上架",
                "每周新热趋势"
            ]
        )
        XCTAssertEqual(
            sections.map(\.kind),
            [.covers, .songs, .covers, .songs, .songs, .covers, .covers]
        )
        XCTAssertEqual(Set(sections.map(\.id)).count, sections.count)

        let multiSongSection = sections[1]
        XCTAssertEqual(multiSongSection.items.map(\.groupID), ["group-a", "group-a", "group-b", "group-b"])
        let multiPlayback = try XCTUnwrap(
            HomeMusicIntegration.feedPlayback(feed, section: multiSongSection.id, item: "song/104")
        )
        XCTAssertEqual(multiPlayback.songs.map(\.id), [103, 104])
        XCTAssertEqual(multiPlayback.index, 1)

        let singleSongCreativeSection = sections[3]
        XCTAssertEqual(
            singleSongCreativeSection.items.map(\.groupID),
            [singleSongCreativeSection.id, singleSongCreativeSection.id]
        )
        let shelfPlayback = try XCTUnwrap(
            HomeMusicIntegration.feedPlayback(feed, section: singleSongCreativeSection.id, item: "song/106")
        )
        XCTAssertEqual(shelfPlayback.songs.map(\.id), [105, 106])
        XCTAssertEqual(shelfPlayback.index, 1)

        let splitNewSongsSection = sections[4]
        let newSongPlayback = try XCTUnwrap(
            HomeMusicIntegration.feedPlayback(feed, section: splitNewSongsSection.id, item: "song/108")
        )
        XCTAssertEqual(newSongPlayback.songs.map(\.id), [107, 108])
        XCTAssertTrue(newSongPlayback.givesFeedback)
    }

    func testHomeRestoresChartsTogetherAndUpdatesCoverAfterLateDetail() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pages = NeteasePageCache(directory: directory)
        let session = NeteaseSavedSession(
            profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
            credential: try NeteaseCredential(musicU: "fixture-session")
        )
        let ids: [Int64] = [101, 102, 103]
        let charts = makeBlock(code: "PAGE_RECOMMEND_RANK", title: "排行榜", creatives: [
            .init(creativeId: "rank", creativeType: nil, uiElement: nil, resources: ids.map {
                makeResource(type: "list", id: $0, title: "榜单 \($0)")
            })
        ])
        try await pages.save(NeteaseHomeFeed(blocks: [charts], hasMore: false, cursor: nil),
                             scope: "7", key: "feed")
        func saveDetail(_ id: Int64, cover: URL? = nil) async throws {
            let playlist = NeteaseMusicPlaylist(id: id, title: "榜单", creator: "Creator", creatorID: 1,
                                                artworkURL: nil, trackCount: 1, isFavorites: false)
            let song = NeteaseMusicSong(id: id, title: "Song", artist: "Artist", album: "Album",
                                       artworkURL: cover, duration: 180)
            try await pages.save(NeteasePlaylistDetail(playlist: playlist, songs: [song], addedTimes: [:]),
                                 scope: "7", key: "playlist:\(id)")
        }
        try await saveDetail(101)
        try await saveDetail(102)
        let store = NeteaseHomeStore(directory: directory, artworkSession: self.offlineArtworkSession())
        var published: [Int64] = []
        store.onDetailChange = { published.append($0) }
        await store.activate(session, refresh: false)
        XCTAssertEqual(published.sorted(), [101, 102])
        XCTAssertEqual(store.cachedSongs.map(\.id), [101, 102])
        XCTAssertEqual(store.songCatalogRevision, 1)
        XCTAssertTrue(store.isChartPlaylist(id: 103))
        XCTAssertNil(store.displayFeedBlocks.first?.resources.last?.artworkURL)

        let cover = try XCTUnwrap(URL(string: "https://example.org/cover.jpg"))
        try await saveDetail(103, cover: cover)
        _ = try await store.restoreCachedDetail(id: 103)
        XCTAssertEqual(store.displayFeedBlocks.first?.resources.last?.artworkURL, cover)
        await store.activate(nil, refresh: false)
        XCTAssertFalse(store.isChartPlaylist(id: 103))
        XCTAssertTrue(store.displayFeedBlocks.isEmpty)
    }

    func testDisplayFeedBlocksPreservesNativeFeedWithoutInsertingSupplementals() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil)
        let saved = NeteaseSavedSession(profile: profile, credential: try NeteaseCredential(musicU: "fixture-session"))
        let cache = NeteasePageCache(directory: directory)

        let fallbackPlaylist = NeteaseMusicPlaylist(
            id: 501, title: "每日精选歌单", creator: "Creator", creatorID: 1,
            artworkURL: nil, trackCount: 10, isFavorites: false
        )
        let fallbackFollowed = NeteaseHomeSupplemental.block(
            code: "NEOMUSIC_FOLLOWED_RELEASES",
            title: "你关注的艺人新动向",
            resources: [makeResource(type: "album", id: 601, title: "明透", subtitle: "明透")]
        )
        let fallbackNewSongs = NeteaseHomeSupplemental.block(
            code: "NEOMUSIC_NEW_SONGS",
            title: "新歌速递",
            resources: [.init(song: makeSong(701, title: "新歌一号"))]
        )
        let fallbackCharts = NeteaseHomeSupplemental.block(
            code: "NEOMUSIC_CHARTS",
            title: "排行榜",
            resources: [makeResource(type: "list", id: 801, title: "热歌榜")]
        )

        let sparseFeed = NeteaseHomeFeed(
            blocks: [
                makeBlock(code: "HOMEPAGE_BLOCK_STYLE_RCMD", title: "根据你喜欢的歌曲推荐", creatives: [
                    .init(creativeId: "c1", creativeType: nil, uiElement: nil, resources: [.init(song: makeSong(11, title: "Song A"))])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_MGC_PLAYLIST", title: "你的雷达歌单", creatives: [
                    .init(creativeId: "c2", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 12, title: "私人雷达")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_STYLE_RCMD", title: "专属你的「夜晚」精选", creatives: [
                    .init(creativeId: "c3", creativeType: nil, uiElement: nil, resources: [.init(song: makeSong(13, title: "Song B"))])
                ])
            ],
            hasMore: false,
            cursor: nil
        )

        try await cache.save(sparseFeed, scope: "7", key: "feed")
        try await cache.save([fallbackPlaylist], scope: "7", key: "recommendations")
        try await cache.save(fallbackFollowed, scope: "7", key: "home-followed")
        try await cache.save(fallbackNewSongs, scope: "7", key: "home-new-songs")
        try await cache.save(fallbackCharts, scope: "7", key: "home-charts")

        let sparseStore = NeteaseHomeStore(directory: directory, artworkSession: self.offlineArtworkSession())
        await sparseStore.activate(saved, refresh: false)
        XCTAssertEqual(
            sparseStore.displayFeedBlocks.map(\.title),
            [
                "根据你喜欢的歌曲推荐",
                "你的雷达歌单",
                "专属你的「夜晚」精选"
            ]
        )
        XCTAssertEqual(sparseStore.heroReleaseCandidates.map(\.resource.numericID), [601])
        XCTAssertEqual(sparseStore.hotChartID, 801)
        XCTAssertEqual(sparseStore.officialPlaylistCategory(id: 12), .radarPlaylists)
        XCTAssertNil(sparseStore.officialPlaylistCategory(id: 13))
        await sparseStore.activate(nil, refresh: false)
        XCTAssertNil(sparseStore.officialPlaylistCategory(id: 12))

        let richNativeFeed = NeteaseHomeFeed(
            blocks: [
                makeBlock(code: "HOMEPAGE_BLOCK_PLAYLIST_RCMD", title: "甄选歌单", creatives: [
                    .init(creativeId: "n1", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 21, title: "原生歌单")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_OLD_SUBSCRIBE_ARTIST_NEW", title: "关注歌手新碟", creatives: [
                    .init(creativeId: "n2", creativeType: nil, uiElement: nil, resources: [makeResource(type: "album", id: 22, title: "原生新碟", subtitle: "RIM")])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG", title: "新歌速递", creatives: [
                    .init(creativeId: "n3", creativeType: nil, uiElement: nil, resources: [.init(song: makeSong(23, title: "原生新歌"))])
                ]),
                makeBlock(code: "HOMEPAGE_BLOCK_TOPLIST", title: "官方榜单", creatives: [
                    .init(creativeId: "n4", creativeType: nil, uiElement: nil, resources: [makeResource(type: "list", id: 24, title: "飙升榜")])
                ])
            ],
            hasMore: false,
            cursor: nil
        )
        try await cache.save(richNativeFeed, scope: "7", key: "feed")

        let richStore = NeteaseHomeStore(directory: directory, artworkSession: self.offlineArtworkSession())
        await richStore.activate(saved, refresh: false)
        XCTAssertEqual(
            richStore.displayFeedBlocks.map(\.title),
            ["甄选歌单", "关注歌手新碟", "新歌速递", "官方榜单"]
        )
    }

    func testHeroDeckInterleavesFluidCardsWithLatestReleaseSimilarSeedAndLiveNowPlayingUpdates() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixedNow = Date(timeIntervalSince1970: 1_765_440_000)
        let today = NeteaseHomeStore.day(fixedNow)
        let profile = NeteaseProfile(userID: 9, nickname: "Elster", avatarURL: nil)
        let saved = NeteaseSavedSession(profile: profile, credential: try NeteaseCredential(musicU: "fixture-session"))
        let cache = NeteasePageCache(directory: directory)

        let dailySeed = makeSong(301, title: "スロウリー", artist: "明透")
        let dailySnapshot = NeteaseDailySnapshot(date: today, songs: [dailySeed], id: today)
        let followedBlock = NeteaseHomeSupplemental.block(
            code: "NEOMUSIC_FOLLOWED_RELEASES",
            title: "你关注的艺人新动向",
            resources: [makeResource(type: "album", id: 401, title: "NEW ROMANCER", subtitle: "RIM")]
        )
        let nativeFeed = NeteaseHomeFeed(
            blocks: [
                makeBlock(code: "HOMEPAGE_BLOCK_MGC_PLAYLIST", title: "你的雷达歌单", creatives: [
                    .init(creativeId: "r1", creativeType: nil, uiElement: nil, resources: [
                        makeResource(type: "list", id: 501, title: "私人雷达", subtitle: "云音乐私人雷达")
                    ])
                ])
            ],
            hasMore: false,
            cursor: nil
        )

        try await cache.save(dailySnapshot, scope: "9", key: "daily:" + today)
        try await cache.save(followedBlock, scope: "9", key: "home-followed")
        try await cache.save(nativeFeed, scope: "9", key: "feed")

        let homeStore = NeteaseHomeStore(directory: directory, artworkSession: self.offlineArtworkSession(), now: { fixedNow })
        let account = NeteaseAccount(
            readSession: { saved },
            saveSession: { _ in },
            deleteSession: {},
            validateCredential: { _ in profile },
            cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() },
            clearAvatarCache: {},
            home: homeStore
        )
        await account.restoreCachedContent()
        await account.restoreHomeCachedContent()

        let radar = NeteaseMusicPlaylist(id: 501, title: "私人雷达", creator: "云音乐私人雷达", creatorID: 1,
                                         artworkURL: nil, trackCount: 0, isFavorites: false, updateFrequency: "每周五更新")
        homeStore.setDetail(.init(playlist: radar, songs: [], addedTimes: [:]), id: 501)

        let firstPlaying = LibrarySongItem(
            id: "netease:9:901",
            title: "束花线",
            artist: "花譜",
            album: "观测",
            albumArtist: "花譜",
            trackNumber: 1,
            artwork: .missing
        )
        let secondPlaying = LibrarySongItem(
            id: "netease:9:902",
            title: "before light",
            artist: "keeno",
            album: "before light",
            albumArtist: "keeno",
            trackNumber: 2,
            artwork: .missing
        )
        let emptyPlayer = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        let app = AppContainer()
        let integrationWithFallbackSeed = HomeMusicIntegration(account: account, container: app, player: emptyPlayer)
        integrationWithFallbackSeed.connect()

        let fallbackDeck = integrationWithFallbackSeed.heroDeckModel.items
        XCTAssertEqual(fallbackDeck.map(\.id), [
            "quick:dailySongs",
            "cover:album:401",
            "quick:heartMode",
            "cover:similar:301",
            "quick:privateRoaming",
            "cover:playlist:501",
            "quick:hotSongs"
        ])
        if case .coverCard(let radarCard) = fallbackDeck[5] {
            XCTAssertEqual(radarCard.subtitle, "每周五更新 · 发现与你合拍的旋律")
        } else {
            XCTFail("Expected fallback radar card")
        }
        if case .coverCard(let releaseCard) = fallbackDeck[1] {
            XCTAssertEqual(releaseCard.eyebrow, "最新发行")
            XCTAssertEqual(releaseCard.title, "NEW ROMANCER")
            XCTAssertEqual(releaseCard.subtitle, "RIM")
        } else {
            XCTFail("Expected latest release hero card at index 1")
        }
        if case .coverCard(let similarCard) = fallbackDeck[3] {
            XCTAssertEqual(similarCard.eyebrow, "从「スロウリー」听起")
            XCTAssertEqual(similarCard.title, "相似歌曲推荐")
        } else {
            XCTFail("Expected fallback similar-song hero card at index 3")
        }

        let livePlayer = NowPlayingModel(queue: [firstPlaying, secondPlaying], currentIndex: 0, isPlaying: false)
        let liveIntegration = HomeMusicIntegration(account: account, container: AppContainer(), player: livePlayer)
        liveIntegration.connect()
        XCTAssertEqual(liveIntegration.heroDeckModel.items[3].id, "cover:similar:901")

        livePlayer.select(1)
        await Task.yield()
        XCTAssertEqual(liveIntegration.heroDeckModel.items[3].id, "cover:similar:902")
        if case .coverCard(let updatedSimilar) = liveIntegration.heroDeckModel.items[3] {
            XCTAssertEqual(updatedSimilar.eyebrow, "从「before light」听起")
            XCTAssertEqual(updatedSimilar.subtitle, "keeno 与相似曲风")
        } else {
            XCTFail("Expected live similar-song hero card to track current online song")
        }

        livePlayer.isPlaying = true
        let entry = livePlayer.currentEntryID
        let key = "similarSong:902"
        let response = [makeSong(902, title: "before light"), makeSong(903, title: "Next"), makeSong(904, title: "Later")]
        liveIntegration.applySimilarStation(response, songIDs: [902], stationKey: key,
                                            stationTitle: "", requestedAt: livePlayer.playbackToken)
        XCTAssertNotEqual(livePlayer.currentEntryID, entry)
        XCTAssertEqual(livePlayer.queue.compactMap(\.onlineSongID), [902, 903, 904])
        XCTAssertEqual(livePlayer.current.onlineSongID, 903)
        XCTAssertEqual(livePlayer.upcoming.compactMap(\.onlineSongID), [904])
        XCTAssertEqual(liveIntegration.activeHeroStation?.key, key)
        XCTAssertEqual(liveIntegration.activeHeroStation?.queueGeneration, livePlayer.queueGeneration)
        XCTAssertEqual(liveIntegration.heroStationSessions[key]?.sourceTitle, "相似歌曲")
        XCTAssertEqual(liveIntegration.heroStationSessions[key]?.continuation, livePlayer.continuation)
    }

    func testPlaybackReportingSendsStartPlayAndDurationLogsToClientLog() async throws {
        NeteaseCaptureURLProtocol.captured.withLock { $0 = [] }
        let configuration = NeteaseAccountClient.sessionConfiguration()
        configuration.protocolClasses = [NeteaseCaptureURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
        let client = NeteaseMusicClient(transport: transport)
        let credential = try NeteaseCredential(musicU: "fixture-session", csrf: "fixture-csrf")

        try await client.reportPlaybackStart(songID: 186016, sourceID: 24381616, credential: credential)
        try await client.reportPlaybackDuration(songID: 186016, sourceID: 24381616, seconds: 215, wifi: true, credential: credential)

        let requests = NeteaseCaptureURLProtocol.captured.withLock { $0 }
        XCTAssertEqual(requests.count, 2)
        guard requests.count == 2 else { return }
        XCTAssertEqual(requests[0].url?.absoluteString, "https://clientlog.music.163.com/eapi/feedback/weblog")
        XCTAssertEqual(requests[1].url?.absoluteString, "https://clientlog.music.163.com/eapi/feedback/weblog")

        let firstPayload = try decodeEAPIPayload(requests[0])
        XCTAssertEqual((firstPayload["header"] as? [String: String])?["os"], "osx")
        let firstLogsString = try XCTUnwrap(firstPayload["logs"] as? String)
        let firstLogs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(firstLogsString.utf8)) as? [[String: Any]])
        XCTAssertEqual(firstLogs.first?["action"] as? String, "startplay")
        let firstJSON = try XCTUnwrap(firstLogs.first?["json"] as? [String: Any])
        XCTAssertEqual(firstJSON["id"] as? String, "186016")
        XCTAssertEqual(firstJSON["content"] as? String, "id=24381616")

        let secondPayload = try decodeEAPIPayload(requests[1])
        let secondLogsString = try XCTUnwrap(secondPayload["logs"] as? String)
        let secondLogs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(secondLogsString.utf8)) as? [[String: Any]])
        XCTAssertEqual(secondLogs.first?["action"] as? String, "play")
        let secondJSON = try XCTUnwrap(secondLogs.first?["json"] as? [String: Any])
        XCTAssertEqual(secondJSON["end"] as? String, "playend")
        XCTAssertEqual(secondJSON["id"] as? String, "186016")
        XCTAssertEqual(secondJSON["sourceId"] as? String, "24381616")
        XCTAssertEqual(secondJSON["time"] as? String, "215")
        XCTAssertEqual(secondJSON["wifi"] as? Int, 1)
        XCTAssertEqual(secondJSON["download"] as? Int, 0)
        XCTAssertEqual(secondJSON["source"] as? String, "list")

        try await client.reportPlaybackDuration(
            songID: 186017,
            sourceID: 9988,
            sourceType: .album,
            seconds: 42,
            endReason: .ui,
            downloaded: true,
            wifi: false,
            credential: credential
        )
        let allRequests = NeteaseCaptureURLProtocol.captured.withLock { $0 }
        XCTAssertEqual(allRequests.count, 3)
        let thirdPayload = try decodeEAPIPayload(allRequests[2])
        let thirdLogsString = try XCTUnwrap(thirdPayload["logs"] as? String)
        let thirdLogs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(thirdLogsString.utf8)) as? [[String: Any]])
        let thirdJSON = try XCTUnwrap(thirdLogs.first?["json"] as? [String: Any])
        XCTAssertEqual(thirdJSON["end"] as? String, "ui")
        XCTAssertEqual(thirdJSON["source"] as? String, "album")
        XCTAssertEqual(thirdJSON["sourceId"] as? String, "9988")
        XCTAssertEqual(thirdJSON["download"] as? Int, 1)
        XCTAssertEqual(thirdJSON["wifi"] as? Int, 0)
    }

    func testPlaybackReportStorePersistsOfflineQueuePromotesDraftAndPrunesExpired() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = NeteasePlaybackReportStore(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = NeteasePendingPlaybackReport(
            id: UUID(), ownerID: 42, songID: 1, sourceID: 10, sourceType: .list,
            seconds: 60, endReason: .playend, downloaded: true, wifi: false,
            recordedAt: now.addingTimeInterval(-(NeteasePlaybackReportStore.retentionInterval + 60))
        )
        let fresh = NeteasePendingPlaybackReport(
            id: UUID(), ownerID: 42, songID: 2, sourceID: 20, sourceType: .album,
            seconds: 95, endReason: .ui, downloaded: true, wifi: false,
            recordedAt: now.addingTimeInterval(-3600)
        )
        let draft = NeteasePendingPlaybackReport(
            id: UUID(), ownerID: 42, songID: 3, sourceID: 30, sourceType: .list,
            seconds: 48, endReason: .interrupt, downloaded: false, wifi: true,
            recordedAt: now.addingTimeInterval(-120)
        )

        store.append(expired, now: now.addingTimeInterval(-(NeteasePlaybackReportStore.retentionInterval + 60)))
        store.append(fresh, now: now)
        store.saveDraft(draft, ownerID: 42, now: now)

        // Normal flush does not promote an active draft.
        let withoutDraft = store.loadForFlush(ownerID: 42, promoteDraft: false, now: now)
        XCTAssertEqual(withoutDraft.map(\.songID), [2])

        // Startup flush promotes the killed-session draft after pruning expired entries.
        let withDraft = store.loadForFlush(ownerID: 42, promoteDraft: true, now: now)
        XCTAssertEqual(withDraft.map(\.songID), [2, 3])
        XCTAssertEqual(withDraft.last?.endReason, .interrupt)

        store.remove(id: fresh.id, ownerID: 42, now: now)
        XCTAssertEqual(store.loadForFlush(ownerID: 42, promoteDraft: false, now: now).map(\.songID), [3])

        store.removeAll(ownerID: 42)
        XCTAssertTrue(store.loadForFlush(ownerID: 42, promoteDraft: true, now: now).isEmpty)
    }

    func testHomeFeedSendsInitOnInitialLoadAndPullOnlyWhenShufflingLoadedRecommendFeed() async throws {
        NeteaseCaptureURLProtocol.captured.withLock { $0 = [] }
        let configuration = NeteaseAccountClient.sessionConfiguration()
        configuration.protocolClasses = [NeteaseCaptureURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: transport), directory: directory)
        let saved = NeteaseSavedSession(
            profile: NeteaseProfile(userID: 5, nickname: "Tester", avatarURL: nil),
            credential: try NeteaseCredential(musicU: "fixture-session")
        )
        await store.activate(saved, refresh: false)

        await store.retry(.feed)
        await store.refresh(force: true)

        let feedRequests = NeteaseCaptureURLProtocol.captured.withLock { $0 }.filter {
            $0.url?.path == "/eapi/link/page/rcmd/resource/show"
        }
        XCTAssertEqual(feedRequests.count, 2)
        guard feedRequests.count == 2 else { return }
        let firstPayload = try decodeEAPIPayload(feedRequests[0])
        let secondPayload = try decodeEAPIPayload(feedRequests[1])
        let firstExt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((firstPayload["extJson"] as? String ?? "").utf8)) as? [String: Any])
        let secondExt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((secondPayload["extJson"] as? String ?? "").utf8)) as? [String: Any])
        XCTAssertEqual(firstExt["refreshAction"] as? String, "init")
        XCTAssertEqual(secondExt["refreshAction"] as? String, "pull")
    }

    func testRecommendPageParserFiltersPodcastsAdsShortcutKeepsDynamicSongTitleAndBuildsPlaceholders() throws {
        let json = #"""
        {
          "code": 200,
          "data": {
            "hasMore": false,
            "cursor": 18,
            "blocks": [
              {
                "positionCode": "PAGE_RECOMMEND_DAILY_RECOMMEND",
                "dslData": {
                  "blockResource": {
                    "title": "每日推荐",
                    "resources": [
                      {"resourceType": "dailySongs", "resourceId": "1540959188", "title": "每日推荐", "singleLineTitle": "今日限定好歌推荐", "subTitle": "每日推荐"},
                      {"resourceType": "similarArtist", "resourceId": "[\"1\",\"2\"]", "title": "wotaku、syudou", "singleLineTitle": "从你喜欢的艺人听起", "subTitle": "相似艺人", "resourceExtInfo": {"artists": [{"id": 1, "name": "wotaku", "imgUrl": "http://p1.music.126.net/a1.jpg"}, {"id": 2, "name": "syudou", "imgUrl": "http://p1.music.126.net/a2.jpg"}]}},
                      {"resourceType": "fm", "resourceId": "2749390432", "title": "魔女(真)", "singleLineTitle": "多样频道无限畅听", "subTitle": "漫游"},
                      {"resourceType": "star", "resourceId": "7800125682", "title": "心动模式", "singleLineTitle": "红心歌曲和相似推荐", "subTitle": "心动模式"},
                      {"resourceType": "playList", "moduleType": "radar", "resourceId": "3136952023", "title": "今天从《暗闇》听起", "singleLineTitle": "反复聆听你爱的歌", "subTitle": "雷达歌单"},
                      {"resourceType": "similarSong", "moduleType": "song_fm", "resourceId": "[\"10\",\"11\"]", "title": "とめどなき白情、ARCADIA", "singleLineTitle": "从你喜欢的歌听起", "subTitle": "相似歌曲"},
                      {"resourceType": "ad_card", "moduleType": "home_ad", "resourceId": "888", "title": "活动推广", "subTitle": "推广"},
                      {"resourceType": "podcast", "resourceId": "999", "title": "每日播客", "subTitle": "每日播客", "moduleType": "daily_podcast"}
                    ]
                  }
                }
              },
              {
                "positionCode": "PAGE_RECOMMEND_BANNER_1",
                "nativeData": {"banners": [{"typeTitle": "活动", "showAdTag": true}]}
              },
              {
                "positionCode": "PAGE_RECOMMEND_PRIVATE_RCMD_SONG",
                "dslData": {
                  "home_common_rcmd_songs_module_in_test_a72pm4gprt": {
                    "header": {"title": "猜你喜欢的日文好歌"},
                    "content": {
                      "items": [
                        {"items": [
                          {"resourceType": "song", "resourceId": "2129586762", "title": "零和Zero-Sum", "artistName": "平行四界", "coverUrl": "http://p1.music.126.net/a.jpg?imageView=1&thumbnail=150y150"},
                          {"resourceType": "song", "resourceId": "2040000970", "title": "かたちなきもの", "artistName": "ヰ世界情緒", "coverUrl": "http://p1.music.126.net/b.jpg"}
                        ]}
                      ]
                    }
                  }
                }
              },
              {
                "positionCode": "PAGE_RECOMMEND_SHORTCUT",
                "dslData": {"data": {"title": "最近常听", "resources": [{"resourceType": "list", "resourceId": "405569177", "title": "肖邦"}]}}
              },
              {
                "positionCode": "PAGE_RECOMMEND_RADAR",
                "dslData": {
                  "home_radar_playlist_module_0ptbr73ni1": {
                    "blockResource": {
                      "title": "你的雷达歌单",
                      "resources": [
                        {"resourceType": "playList", "resourceId": "3136952023", "title": "今天从《暗闇》听起", "resourceExtInfo": {"coverText": ["私人", "雷达"]}}
                      ]
                    }
                  }
                }
              },
              {
                "positionCode": "PAGE_RECOMMEND_RANK",
                "dslData": {
                  "rcmd_rank_module_l0hao53bru": {
                    "title": "排行榜",
                    "resources": [
                      {"resourceType": "toplist", "resourceId": "71385702", "title": "ACG榜", "subTitle": "无中生有"}
                    ]
                  }
                }
              },
              {
                "positionCode": "PAGE_RECOMMEND_ARTIST_TREND",
                "dslData": {
                  "home_artist_new_trends_title_8lb5pwsdoe": {"blockTitle": "你关注的艺人新动向"},
                  "artist_new_trends_list_v2_zywcdj9tlh": {
                    "items": [
                      {"resourceType": "album", "resourceId": "413614581", "title": "r e v e l a t 1 0 n s", "subTitle": "STARSET", "tagText": "新专辑"},
                      {"resourceType": "song", "resourceId": "3465168506", "title": "ジェスチャ", "subTitle": "DECO*27", "tagText": "新单曲"}
                    ]
                  }
                }
              },
              {
                "positionCode": "PAGE_RECOMMEND_PODCAST_RADIO_PROGRAM",
                "dslData": {"title": "根据你听过的热门节目推荐", "items": []}
              }
            ]
          }
        }
        """#

        let parsed = try NeteaseRecommendPageParser.parsePage(from: Data(json.utf8))
        XCTAssertEqual(parsed.heroCards.map(\.kind), [.dailySongs, .similarArtist, .privateRoaming, .heartMode, .playlist, .similarSong])
        XCTAssertEqual(parsed.heroCards[1].artists?.map(\.name), ["wotaku", "syudou"])
        XCTAssertEqual(parsed.heroCards[1].artists?.first?.artworkURL?.absoluteString, "https://p1.music.126.net/a1.jpg")
        XCTAssertEqual(parsed.blocks.map(\.title), ["猜你喜欢的日文好歌", "你的雷达歌单", "排行榜", "你关注的艺人新动向"])
        XCTAssertEqual(parsed.blocks.map(\.shelfKind), [.songs, .covers, .covers, .covers])
        XCTAssertEqual(parsed.blocks[0].resources.first?.song?.artworkURL?.absoluteString, "https://p1.music.126.net/a.jpg")
        XCTAssertEqual(parsed.blocks[1].resources.first?.title, "私人雷达")
        XCTAssertEqual(parsed.blocks[2].resources.first?.resourceType, "list")
        XCTAssertEqual(parsed.blocks[3].resources.map(\.title), ["r e v e l a t 1 0 n s", "ジェスチャ"])
        XCTAssertEqual(parsed.blocks[3].resources.first?.uiElement?.subTitle?.title, "STARSET")

        let sections = HomeMusicIntegration.feedSections(
            NeteaseHomeFeed(blocks: parsed.blocks, hasMore: false, cursor: nil, heroCards: parsed.heroCards),
            ownerID: "7",
            artwork: { _ in .playlist }
        )
        XCTAssertEqual(sections.map(\.title), ["猜你喜欢的日文好歌", "你的雷达歌单", "排行榜", "你关注的艺人新动向"])
        XCTAssertEqual(sections[0].kind, .songs)
        XCTAssertEqual(sections[3].items.count, 2)
    }

    func testSimilarArtistCardPalettePreservesHueCapsBrightYellowAndHandlesNeutral() throws {
        func makeSolidImage(r: CGFloat, g: CGFloat, b: CGFloat) throws -> CGImage {
            let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let ctx = try XCTUnwrap(CGContext(
                data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [r, g, b, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            return try XCTUnwrap(ctx.makeImage())
        }

        let vividRed = SimilarArtistCardPalette.extract(from: try makeSolidImage(r: 0.92, g: 0.10, b: 0.12))
        XCTAssertGreaterThan(vividRed.bottomRed, vividRed.topRed)
        XCTAssertGreaterThan(vividRed.bottomRed, 0.80)
        XCTAssertLessThan(vividRed.topRed, 0.55)

        let brightYellow = SimilarArtistCardPalette.extract(from: try makeSolidImage(r: 0.99, g: 0.95, b: 0.10))
        let yellowBottom = AlbumArtworkBackdrop(red: brightYellow.bottomRed, green: brightYellow.bottomGreen, blue: brightYellow.bottomBlue)
        XCTAssertEqual(yellowBottom.colorScheme, .dark)

        let neutralGray = SimilarArtistCardPalette.extract(from: try makeSolidImage(r: 0.22, g: 0.22, b: 0.23))
        XCTAssertEqual(neutralGray, SimilarArtistCardPalette.neutralGraphite)
    }

    func testSimilarRoamingFMSendsOfficialSimilarArtistRadioPayload() async throws {
        NeteaseCaptureURLProtocol.captured.withLock { $0 = [] }
        let configuration = NeteaseAccountClient.sessionConfiguration()
        configuration.protocolClasses = [NeteaseCaptureURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
        let client = NeteaseMusicClient(transport: transport)
        let credential = try NeteaseCredential(musicU: "fixture-session")

        let songs = try await client.similarRoamingFM(
            sourceType: .artist,
            sourceIDs: [34758827, 47734911, 31265126],
            credential: credential,
            limit: 9
        )
        XCTAssertEqual(songs.map(\.id), [3360515719])

        let captured = NeteaseCaptureURLProtocol.captured.withLock { $0 }
        let request = try XCTUnwrap(captured.first(where: { $0.url?.path == "/eapi/v1/radio/get" }))
        let payload = try decodeEAPIPayload(request)
        XCTAssertEqual(payload["mode"] as? String, "SIMILAR")
        XCTAssertEqual(payload["sourceType"] as? String, "artist")
        XCTAssertEqual(payload["sourceIds"] as? String, "[34758827,47734911,31265126]")
        XCTAssertEqual(payload["limit"] as? Int, 9)
    }

    func testRadarWaveRingsExpandOutwardAndFadeBeforeCardEdge() {
        let width: Double = 248
        let t0 = RadarHeroWaveGeometry.rings(elapsed: 0.4, width: width, reduceMotion: false)
        let t1 = RadarHeroWaveGeometry.rings(elapsed: 1.0, width: width, reduceMotion: false)
        XCTAssertEqual(t0.count, 4)
        XCTAssertEqual(t1.count, 4)
        XCTAssertGreaterThan(t1[0].radius, t0[0].radius)
        XCTAssertGreaterThan(t1[1].radius, t0[1].radius)
        XCTAssertEqual(RadarHeroWaveGeometry.opacity(radiusFraction: 0.46), 0, accuracy: 0.001)
        XCTAssertEqual(RadarHeroWaveGeometry.opacity(radiusFraction: 0.24), 1.0, accuracy: 0.001)
        let staticRings = RadarHeroWaveGeometry.rings(elapsed: 5.0, width: width, reduceMotion: true)
        XCTAssertEqual(staticRings.count, 3)
        XCTAssertTrue(staticRings.allSatisfy { $0.opacity > 0.95 })
    }

    func testRadarHeroThemeDefaultsToPrivateRadarBeforeDetailLoads() {
        let initial = RadarPlaylistTheme.heroTheme(
            playlistID: 3136952023,
            cardTitle: "今天从《大石碎胸口》听起",
            cardEyebrow: "雷达歌单",
            detailTitle: nil,
            detailCreator: nil,
            category: nil
        )
        XCTAssertEqual(initial, .privateRadar)

        let rotated = RadarPlaylistTheme.heroTheme(
            playlistID: 999999,
            cardTitle: "时光雷达",
            cardEyebrow: "雷达歌单",
            detailTitle: "时光雷达 | 找回当年的感动",
            detailCreator: "云音乐私人雷达",
            category: .radarPlaylists
        )
        XCTAssertEqual(rotated, .timeRadar)
    }

    func testRadarArtistSubtitleExtractsUpToSevenUniqueArtistsForThreeLineCaption() {
        func makeSong(_ id: Int64, artists: [String]) -> NeteaseMusicSong {
            NeteaseMusicSong(
                id: id,
                title: "Song \(id)",
                artist: artists.joined(separator: " / "),
                album: "Album",
                artworkURL: nil,
                duration: 200,
                artists: artists.enumerated().map { NeteaseArtistReference(id: Int64($0.offset + 1), name: $0.element) }
            )
        }
        let songs = [
            makeSong(1, artists: ["ELECTROCUTICA", "Haruno"]),
            makeSong(2, artists: ["Haruno", "ASU"]),
            makeSong(3, artists: ["Maigo Hanyuu"]),
            makeSong(4, artists: ["Michael Azusa"]),
            makeSong(5, artists: ["Milkoi"]),
            makeSong(6, artists: ["wotaku"]),
            makeSong(7, artists: ["syudou"]),
            makeSong(8, artists: ["DECO*27"])
        ]
        XCTAssertEqual(
            NeteaseHomeStore.radarArtistSubtitle(from: songs),
            "ELECTROCUTICA、Haruno、ASU、Maigo Hanyuu、Michael Azusa、Milkoi、wotaku"
        )
        XCTAssertEqual(NeteaseHomeStore.radarArtistSubtitle(from: []), "")
    }

    func testMemoryPlaylistTitleAndDescriptorFormatting() {
        XCTAssertEqual(
            NeteasePlaylistTitle.display("2026年 | 八月歌单", creator: "云村听歌足迹", category: .scenePlaylists),
            "八月歌单"
        )
        XCTAssertEqual(
            NeteasePlaylistTitle.display("2026年|七月歌单", creator: "云村听歌足迹", category: nil),
            "七月歌单"
        )
        XCTAssertEqual(
            NeteasePlaylistTitle.display("2026年｜六月歌单", creator: "云村听歌足迹", category: .scenePlaylists),
            "六月歌单"
        )
        XCTAssertEqual(
            NeteasePlaylistTitle.display("2024年度报告歌单", creator: "云村听歌足迹", category: .scenePlaylists),
            "2024年度报告歌单"
        )
        // Normal official scene playlist behavior stays intact.
        XCTAssertEqual(
            NeteasePlaylistTitle.display("私人雷达 | 根据你的红心歌曲每日更新", creator: "云音乐私人雷达", category: .radarPlaylists),
            "私人雷达"
        )
    }

    func testArtistPlaylistTitleStripsListeningDotPrefix() {
        XCTAssertEqual(
            NeteasePlaylistTitle.display("听·ヰ世界情緒热门精选", creator: "", category: .scenePlaylists),
            "ヰ世界情緒热门精选"
        )
        XCTAssertEqual(
            NeteasePlaylistTitle.display("听・初音ミク的百变曲风", creator: "云音乐官方歌单", category: nil),
            "初音ミク的百变曲风"
        )
        XCTAssertEqual(
            NeteasePlaylistTitle.display("听 · 周杰伦 | 华语流行代表作", creator: "网易云音乐", category: nil),
            "周杰伦"
        )
        XCTAssertEqual(
            NeteasePlaylistTitle.display("华语流行代表作 | 听·陈奕迅", creator: "网易云音乐", category: nil),
            "陈奕迅"
        )
        // Normal titles starting with "听" (without a middle dot) stay untouched.
        XCTAssertEqual(
            NeteasePlaylistTitle.display("听海的声音", creator: "云音乐官方歌单", category: .scenePlaylists),
            "听海的声音"
        )
        // Editorial "云音乐" branding is replaced cleanly with NeoMusic + proper spacing.
        XCTAssertEqual(NeteaseBrandText.display("云音乐艺人精选"), "NeoMusic 艺人精选")
        XCTAssertEqual(NeteaseBrandText.display("云音乐官方歌单"), "NeoMusic 官方歌单")
        XCTAssertEqual(NeteaseBrandText.display("云音乐VIP"), "NeoMusic VIP")
        XCTAssertEqual(
            NeteasePlaylistTitle.display("云音乐热歌榜", creator: "云音乐官方歌单", category: .charts),
            "NeoMusic 热歌榜"
        )
        XCTAssertEqual(NeteaseBrandText.display("网易云音乐"), "NeoMusic")
        XCTAssertEqual(NeteaseBrandText.display("网易云音乐热歌榜"), "NeoMusic 热歌榜")

        let monthly = NeteaseMemoryPlaylist.parseDescriptor(
            rawTitle: "2026年 | 八月歌单",
            creator: "云村听歌足迹",
            description: "8月听歌5时12分，基于你的月度听歌数据生成专属歌单",
            artistsFallback: ["nerdneko", "ヰ世界情緒", "V.A."]
        )
        XCTAssertEqual(monthly?.title, "八月歌单")
        XCTAssertEqual(monthly?.year, 2026)
        XCTAssertEqual(monthly?.month, 8)
        XCTAssertEqual(monthly?.primaryBadge, "08")
        XCTAssertEqual(monthly?.monthAbbreviation, "Aug")
        XCTAssertEqual(monthly?.byline, "2026年 · 云村听歌足迹")
        XCTAssertEqual(monthly?.updateCaption, "8月听歌5时12分")
        XCTAssertEqual(monthly?.artistsText, "nerdneko、ヰ世界情緒、V.A.")

        let monthlyWithServerFrequency = NeteaseMemoryPlaylist.parseDescriptor(
            rawTitle: "2026年 | 八月歌单",
            creator: "云村听歌足迹",
            description: "8月听歌5时12分，基于你的月度听歌数据生成专属歌单",
            updateFrequency: "每月3号更新"
        )
        XCTAssertEqual(monthlyWithServerFrequency?.updateCaption, "8月听歌5时12分 · 每月3号更新")

        let historicalMonthlyFallback = NeteaseMemoryPlaylist.parseDescriptor(
            rawTitle: "2025年 | 八月歌单",
            creator: "云村听歌足迹"
        )
        XCTAssertEqual(historicalMonthlyFallback?.updateCaption, "2025年8月听歌足迹")

        let annual = NeteaseMemoryPlaylist.parseDescriptor(
            rawTitle: "2024年度报告歌单",
            creator: "云村听歌足迹",
            artistsFallback: ["ヰ世界情緒", "ユリイ・カノン", "Wonder-K"]
        )
        XCTAssertEqual(annual?.title, "2024年度报告歌单")
        XCTAssertEqual(annual?.isAnnual, true)
        XCTAssertEqual(annual?.primaryBadge, "2024")
        XCTAssertEqual(annual?.byline, "云村听歌足迹")
        XCTAssertEqual(annual?.updateCaption, "2024年度听歌足迹")
    }

    @MainActor
    func testRadarDerivativeBylineCadenceContrastAndStyleDailyCreditsPrefix() {
        XCTAssertEqual(RadarPlaylistArtworkStore.updateCaption(for: .weeklyPicks, frequency: " 每周五更新 "), "每周五更新")
        XCTAssertEqual(RadarPlaylistArtworkStore.updateCaption(for: .privateRadar, frequency: "  "), "每日更新")
        XCTAssertEqual(HeroArtistCreditsFormatter.fit(["超长歌手名称", "另一位"], prefix: "摇滚 · ", maxWidth: 10, maxLines: 1), "")
        XCTAssertTrue(RadarPlaylistTheme.weeklyPicks.isDerivativePlaylist)
        XCTAssertTrue(RadarPlaylistTheme.youthEcho.isDerivativePlaylist)
        XCTAssertFalse(RadarPlaylistTheme.privateRadar.isDerivativePlaylist)

        let weeklyStyle = RadarPlaylistArtworkStore.detailStyle(
            for: .weeklyPicks,
            nickname: "小明",
            creator: "云音乐官方歌单",
            updateFrequency: nil
        )
        XCTAssertEqual(weeklyStyle.byline, "NeoMusic 官方歌单")
        XCTAssertEqual(weeklyStyle.updateCaption, "每周更新")

        let derivativeFallback = RadarPlaylistArtworkStore.detailStyle(
            for: .youthEcho,
            nickname: "小明",
            creator: nil,
            updateFrequency: "每周五更新"
        )
        XCTAssertEqual(derivativeFallback.byline, "NeoMusic 个性歌单")
        XCTAssertEqual(derivativeFallback.updateCaption, "每周五更新")

        let radarStyle = RadarPlaylistArtworkStore.detailStyle(
            for: .privateRadar,
            nickname: "小明",
            creator: "云音乐私人雷达",
            updateFrequency: nil
        )
        XCTAssertEqual(radarStyle.byline, "小明 的私人雷达")
        XCTAssertEqual(radarStyle.updateCaption, "每日更新")

        for theme in RadarPlaylistTheme.allCases {
            XCTAssertEqual(theme.needsDarkTextScrim, theme.paperRGB.perceivedLuminance > 0.55)
        }
        XCTAssertTrue(RadarPlaylistTheme.nostalgiaRadar.needsDarkTextScrim)
        XCTAssertTrue(RadarPlaylistTheme.weeklyPicks.needsDarkTextScrim)
        XCTAssertFalse(RadarPlaylistTheme.vipRadar.needsDarkTextScrim)
        XCTAssertFalse(RadarPlaylistTheme.privateRadar.needsDarkTextScrim)

        let artists = ["米津玄师", "宇多田光", "椎名林檎", "藤井风", "坂本龙一", "久石让"]
        let font = UIFont.systemFont(ofSize: 13)
        let withoutPrefix = HeroArtistCreditsFormatter.fit(
            artists,
            prefix: "",
            maxWidth: 220,
            maxLines: 1,
            font: font,
            lineSpacing: 2
        )
        let withPrefix = HeroArtistCreditsFormatter.fit(
            artists,
            prefix: "电子摇滚流行 · ",
            maxWidth: 220,
            maxLines: 1,
            font: font,
            lineSpacing: 2
        )
        XCTAssertTrue(withPrefix.hasSuffix(HeroArtistCreditsFormatter.overflowSuffix))
        XCTAssertLessThan(withPrefix.count, withoutPrefix.count)
    }

    func testRecommendPageParsesMonthYearMemoryPlaylists() throws {
        let json: [String: Any] = [
            "code": 200,
            "data": [
                "blocks": [
                    [
                        "positionCode": "PAGE_RECOMMEND_MONTH_YEAR_PLAYLIST",
                        "dslData": [
                            "blockResource": [
                                "title": "回忆歌单",
                                "resources": [
                                    [
                                        "resourceType": "playList",
                                        "resourceId": "8001",
                                        "title": "你的足迹",
                                        "subTitle": "nerdneko、ヰ世界情緒、V.A.",
                                        "coverImg": "https://p1.music.126.net/memory-aug.jpg",
                                        "extInfo": [
                                            "year": 2026,
                                            "month": 8
                                        ]
                                    ],
                                    [
                                        "resourceType": "playList",
                                        "resourceId": "8002",
                                        "title": "你的足迹",
                                        "subTitle": "ヰ世界情緒、ユリイ・カノン、Wonder-K",
                                        "coverImg": "https://p1.music.126.net/memory-2024.jpg",
                                        "extInfo": [
                                            "yearText": "2024",
                                            "specialText": "2024年度报告歌单"
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ],
                "hasMore": false,
                "cursor": "1"
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let parsed = try NeteaseRecommendPageParser.parsePage(from: data)
        let block = try XCTUnwrap(parsed.blocks.first(where: { $0.blockCode == NeteaseMemoryPlaylist.blockCode }))
        XCTAssertEqual(block.title, "回忆歌单")
        XCTAssertEqual(block.resources.count, 2)
        XCTAssertEqual(block.resources[0].title, "八月歌单")
        XCTAssertEqual(block.resources[0].memoryMeta?.year, 2026)
        XCTAssertEqual(block.resources[0].memoryMeta?.month, 8)
        XCTAssertEqual(block.resources[0].memoryMeta?.artistsText, "nerdneko、ヰ世界情緒、V.A.")
        XCTAssertEqual(block.resources[1].title, "2024年度报告歌单")
        XCTAssertEqual(block.resources[1].memoryMeta?.year, 2024)
        XCTAssertEqual(block.resources[1].memoryMeta?.isAnnual, true)
    }

    func testNonRadarSectionRetainsRadarPlaylistsEvenWhenPresentInRadarSection() throws {
        let json: [String: Any] = [
            "code": 200,
            "data": [
                "blocks": [
                    [
                        "positionCode": "PAGE_RECOMMEND_RADAR",
                        "dslData": [
                            "home_radar": [
                                "title": "你的雷达歌单",
                                "resources": [
                                    [
                                        "resourceType": "playList",
                                        "resourceId": "9002",
                                        "title": "今天从《暗闇》听起",
                                        "resourceExtInfo": ["coverText": ["私人", "雷达"]]
                                    ]
                                ]
                            ]
                        ]
                    ],
                    [
                        "positionCode": "PAGE_RECOMMEND_REAL_TIME_INTEREST_RCMD",
                        "dslData": [
                            "home_interest_rcmd": [
                                "title": "试试这些？你可能感兴趣的",
                                "content": [
                                    "items": [
                                        [
                                            "items": [
                                                [
                                                    "resourceType": "playList",
                                                    "resourceId": "9001",
                                                    "title": "怀旧精选"
                                                ],
                                                [
                                                    "resourceType": "playList",
                                                    "resourceId": "9002",
                                                    "title": "今天从《暗闇》听起",
                                                    "moduleType": "radar"
                                                ],
                                                [
                                                    "resourceType": "playList",
                                                    "resourceId": "9003",
                                                    "title": "反复聆听",
                                                    "resourceExtInfo": ["coverText": ["怀旧", "雷达"]]
                                                ],
                                                [
                                                    "resourceType": "playList",
                                                    "resourceId": "9004",
                                                    "title": "今天从《夜航星》听起"
                                                ],
                                                [
                                                    "resourceType": "playList",
                                                    "resourceId": "9005",
                                                    "title": "80年代怀旧老歌精选"
                                                ]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ],
                "hasMore": false,
                "cursor": "1"
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: json)
        let parsed = try NeteaseRecommendPageParser.parsePage(from: data)
        let block = try XCTUnwrap(parsed.blocks.first(where: { $0.blockCode == "PAGE_RECOMMEND_REAL_TIME_INTEREST_RCMD" }))
        XCTAssertEqual(block.resources.compactMap(\.numericID), [9001, 9002, 9003, 9004, 9005])

        let sections = HomeMusicIntegration.feedSections(
            NeteaseHomeFeed(blocks: parsed.blocks, hasMore: false, cursor: nil),
            playlistCreator: { id in id == 9004 ? "云音乐私人雷达" : nil },
            artwork: { _ in .playlist }
        )
        let radarSection = try XCTUnwrap(sections.first(where: { $0.title == "你的雷达歌单" }))
        XCTAssertEqual(radarSection.items.map(\.title), ["私人雷达"])
        let interestSection = try XCTUnwrap(sections.first(where: { $0.title == "试试这些？你可能感兴趣的" }))
        XCTAssertEqual(
            interestSection.items.map(\.title),
            ["怀旧精选", "今天从《暗闇》听起", "反复聆听", "今天从《夜航星》听起", "80年代怀旧老歌精选"]
        )
        XCTAssertTrue(radarSection.items.allSatisfy { RadarPlaylistArtworkStore.isRadarArtwork($0.artwork) })
        XCTAssertTrue(interestSection.items.allSatisfy { !RadarPlaylistArtworkStore.isRadarArtwork($0.artwork) })
    }

    @MainActor
    func testNonRadarPlaylistKeepsOriginalArtworkInsteadOfSwitchingToRadarStyle() throws {
        // 1. 雷达栏目内仍完整支持核心雷达、衍生主题与兜底样式
        XCTAssertEqual(RadarPlaylistTheme.match(title: "私人雷达", creator: "云音乐私人雷达", category: .radarPlaylists), .privateRadar)
        XCTAssertEqual(RadarPlaylistTheme.match(title: "青春回声", creator: "云音乐官方歌单", category: .radarPlaylists), .youthEcho)
        XCTAssertEqual(RadarPlaylistTheme.match(title: "每周精选", creator: "云音乐官方歌单", category: .radarPlaylists), .weeklyPicks)
        XCTAssertEqual(RadarPlaylistTheme.match(title: "今天从《暗闇》听起", creator: "云音乐私人雷达", category: .radarPlaylists), .genericRadar)

        // 2. 非雷达栏目/无栏目来源：仅标题明确带“雷达”的官方雷达才匹配；普通官方歌单与无“雷达”字样的衍生标题一律不套自绘
        XCTAssertEqual(RadarPlaylistTheme.match(title: "私人雷达 | 根据你的红心歌曲每日更新", creator: "云音乐私人雷达", category: nil), .privateRadar)
        XCTAssertEqual(RadarPlaylistTheme.match(title: "时光雷达", creator: "云音乐私人雷达", category: .scenePlaylists), .timeRadar)
        XCTAssertEqual(RadarPlaylistTheme.match(title: "华语私人雷达", creator: "云音乐私人雷达", category: nil), .mandopopRadar)
        XCTAssertNil(RadarPlaylistTheme.match(title: "80年代怀旧老歌精选", creator: "云音乐官方歌单", category: .recommendedPlaylists))
        XCTAssertNil(RadarPlaylistTheme.match(title: "怀旧精选", creator: "云音乐官方歌单", category: nil))
        XCTAssertNil(RadarPlaylistTheme.match(title: "重温经典影视原声", creator: "云音乐官方歌单", category: .scenePlaylists))
        XCTAssertNil(RadarPlaylistTheme.match(title: "青春回声", creator: "云音乐官方歌单", category: .recommendedPlaylists))
        XCTAssertNil(RadarPlaylistTheme.match(title: "本周为你精选", creator: "云音乐VIP", category: nil))
        XCTAssertNil(RadarPlaylistTheme.match(title: "今天从《夜航星》听起", creator: "云音乐私人雷达", category: .recommendedPlaylists))

        // 3. isRadarArtwork 准确区分自绘封面与普通歌曲封面
        let radarArtwork = RadarPlaylistArtworkStore.cardArtwork(for: .privateRadar)
        let songCoverURL = try XCTUnwrap(URL(string: "https://p1.music.126.net/song-cover.jpg"))
        let songDeferredArtwork = Artwork.deferred(id: "home:test:\(songCoverURL.absoluteString)", placeholder: .playlist)
        let songFileArtwork = Artwork.file(URL(fileURLWithPath: "/tmp/song-cover.jpg"))
        XCTAssertTrue(RadarPlaylistArtworkStore.isRadarArtwork(radarArtwork))
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(songDeferredArtwork))
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(songFileArtwork))
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(.playlist))

        // 3b. 资料库转场把已缓存的正方形雷达封面替换为内存图片后，仍可通过原始封面文件识别为雷达歌单；普通封面依然保留原样
        let radarFileURL = RadarPlaylistArtworkStore.targetCardFileURL(for: .treasureRadar)
        let radarInMemoryPreview = LibraryNavigationPreview(
            route: .playlist("account:1:playlist:9001"),
            ownerID: "1",
            title: "宝藏雷达",
            subtitle: "NeoMusic 私人雷达",
            artwork: .image(Image(systemName: "diamond")),
            originalArtwork: .file(radarFileURL)
        )
        XCTAssertTrue(RadarPlaylistArtworkStore.isRadarArtwork(radarInMemoryPreview))

        let nonRadarInMemoryPreview = LibraryNavigationPreview(
            route: .playlist("account:1:playlist:9002"),
            ownerID: "1",
            title: "宝藏雷达",
            subtitle: "普通创建者",
            artwork: .image(Image(systemName: "photo")),
            originalArtwork: songFileArtwork
        )
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(nonRadarInMemoryPreview))

        // 4. 非雷达栏目即使已有详情缓存且详情原名为雷达，首页卡片也不改为自绘封面
        let cachedDetail = NeteasePlaylistDetail(
            playlist: NeteaseMusicPlaylist(
                id: 9002,
                title: "私人雷达 | 今天从《暗闇》听起",
                creator: "云音乐私人雷达",
                creatorID: 1,
                artworkURL: songCoverURL,
                trackCount: 1,
                isFavorites: false
            ),
            songs: [],
            addedTimes: [:],
            trackIDs: [101],
            loadedTrackCount: 1
        )
        let nonRadarBlock = NeteaseHomeFeed.Block(
            blockCode: "PAGE_RECOMMEND_SPECIAL_CLOUD_VILLAGE_PLAYLIST",
            uiElement: .init(mainTitle: nil, subTitle: .init(title: "推荐歌单"), image: nil),
            creatives: [
                .init(
                    creativeId: "c1",
                    creativeType: nil,
                    uiElement: nil,
                    resources: [
                        .init(
                            resourceType: "list",
                            resourceID: "9002",
                            title: "今天从《暗闇》听起",
                            subtitle: nil,
                            image: songCoverURL.absoluteString
                        )
                    ]
                )
            ]
        )
        let sections = HomeMusicIntegration.feedSections(
            NeteaseHomeFeed(blocks: [nonRadarBlock], hasMore: false, cursor: nil),
            playlistCreator: { _ in "云音乐私人雷达" },
            playlistDetail: { _ in cachedDetail },
            artwork: { _ in songDeferredArtwork },
            playlistArtwork: { _, _ in songDeferredArtwork }
        )
        let card = try XCTUnwrap(sections.first?.items.first)
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(card.artwork))

        // 5. 从非雷达歌曲封面入口进入详情页（例如“日语经典”），加载到详情后既不改自绘样式，也不被网易云官方封面覆盖；从雷达入口进入则切换回自绘样式
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("neomusic-nonradar-cover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let homeStore = NeteaseHomeStore(directory: directory, artworkSession: self.offlineArtworkSession())
        let account = NeteaseAccount(
            readSession: { nil },
            saveSession: { _ in },
            deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.invalidResponse },
            cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() },
            clearAvatarCache: {},
            home: homeStore
        )
        let app = AppContainer()
        let integration = HomeMusicIntegration(account: account, container: app)
        let routeID = "home:playlist:9002"
        let officialBannerURL = try XCTUnwrap(URL(string: "https://p1.music.126.net/netease-official-banner.jpg"))
        let japaneseClassicDetail = NeteasePlaylistDetail(
            playlist: NeteaseMusicPlaylist(
                id: 9002,
                title: "日语经典",
                creator: "云音乐官方歌单",
                creatorID: 1,
                artworkURL: officialBannerURL,
                trackCount: 1,
                isFavorites: false
            ),
            songs: [],
            addedTimes: [:],
            trackIDs: [101],
            loadedTrackCount: 1
        )
        let homeCardDeferred = integration.artwork(songCoverURL)

        // 首页缓存解析也优先保留首页卡片原封面，不被详情里的官方封面覆盖
        homeStore.setDetail(japaneseClassicDetail, id: 9002)
        XCTAssertEqual(homeStore.resolvedPlaylistArtworkURL(id: 9002, fallback: songCoverURL), songCoverURL)
        XCTAssertEqual(homeStore.resolvedPlaylistArtworkURL(id: 9002, fallback: nil), officialBannerURL)

        integration.prepareNavigation(LibraryNavigationPreview(
            route: .playlist(routeID),
            ownerID: nil,
            title: "日语经典",
            subtitle: nil,
            artwork: homeCardDeferred
        ))
        integration.applyDetail(japaneseClassicDetail, id: routeID, clearError: true)
        let japaneseClassicItem = try XCTUnwrap(integration.detailLibrary.playlist(routeID))
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(japaneseClassicItem.artwork))
        XCTAssertEqual(japaneseClassicItem.artwork, homeCardDeferred)

        // 即使详情原名是雷达，从非雷达歌曲封面入口进入也保持原封面
        integration.applyDetail(cachedDetail, id: routeID, clearError: true)
        let nonRadarItem = try XCTUnwrap(integration.detailLibrary.playlist(routeID))
        XCTAssertFalse(RadarPlaylistArtworkStore.isRadarArtwork(nonRadarItem.artwork))
        XCTAssertEqual(nonRadarItem.artwork, homeCardDeferred)

        integration.prepareNavigation(LibraryNavigationPreview(
            route: .playlist(routeID),
            ownerID: nil,
            title: "私人雷达",
            subtitle: "NeoMusic 私人雷达",
            artwork: radarArtwork
        ))
        integration.applyDetail(cachedDetail, id: routeID, clearError: true)
        let radarItem = try XCTUnwrap(integration.detailLibrary.playlist(routeID))
        XCTAssertTrue(RadarPlaylistArtworkStore.isRadarArtwork(radarItem.artwork))
    }

    func testMusicFMListParsesCoverCardsEnrichesMissingArtworkAndResolvesRoamingStation() throws {
        let json: [String: Any] = [
            "code": 200,
            "data": [
                "blocks": [
                    [
                        "positionCode": "PAGE_RECOMMEND_MUSIC_FM_LIST",
                        "dslData": [
                            "blockResource": [
                                "title": "从你喜欢的歌曲开始漫游",
                                "resources": [
                                    [
                                        "resourceType": "similarSong",
                                        "resourceId": "[\"101\",\"102\",\"103\"]",
                                        "title": "唤晚风",
                                        "subTitle": "唤晚风、花开距离、千金胧梦",
                                        "coverImg": "http://p1.music.126.net/huanwanfeng.jpg?param=300y300"
                                    ],
                                    [
                                        "resourceType": "song",
                                        "resourceId": "201",
                                        "title": "情绪未响应",
                                        "subTitle": "情绪未响应、丑橘、想和你"
                                    ],
                                    [
                                        "resourceType": "fm",
                                        "resourceId": "fm_custom",
                                        "title": "永久に",
                                        "subTitle": "永久に、星空",
                                        "action": "orpheus://radio?mode=SIMILAR&sourceIds=%5B301%2C302%5D"
                                    ]
                                ]
                            ]
                        ]
                    ]
                ],
                "hasMore": false,
                "cursor": "1"
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: json)
        let parsed = try NeteaseRecommendPageParser.parsePage(from: data)
        XCTAssertEqual(parsed.blocks.count, 1)
        let rawBlock = parsed.blocks[0]
        XCTAssertEqual(rawBlock.title, "从你喜欢的歌曲开始漫游")
        XCTAssertEqual(rawBlock.shelfKind, .covers)
        XCTAssertEqual(rawBlock.resources.count, 3)
        XCTAssertEqual(rawBlock.resources[0].resolvedSeedSongIDs, [101, 102, 103])
        XCTAssertEqual(rawBlock.resources[0].artworkURL?.absoluteString, "https://p1.music.126.net/huanwanfeng.jpg")
        XCTAssertEqual(rawBlock.resources[1].resolvedSeedSongIDs, [201])
        XCTAssertNil(rawBlock.resources[1].artworkURL)
        XCTAssertEqual(rawBlock.resources[2].resolvedSeedSongIDs, [301, 302])

        let enrichedSong = NeteaseMusicSong(
            id: 201,
            title: "情绪未响应",
            artist: "示例歌手",
            album: "示例专辑",
            artworkURL: URL(string: "https://p1.music.126.net/qingxu.jpg"),
            duration: 210
        )
        let enrichedBlocks = NeteaseRecommendPageParser.enrichSongs(in: parsed.blocks, lookup: [201: enrichedSong])
        XCTAssertEqual(enrichedBlocks[0].resources[1].artworkURL?.absoluteString, "https://p1.music.126.net/qingxu.jpg")
        XCTAssertEqual(enrichedBlocks[0].resources[1].song?.id, 201)

        let feed = NeteaseHomeFeed(blocks: enrichedBlocks, hasMore: false, cursor: nil)
        let sections = HomeMusicIntegration.feedSections(feed, ownerID: "7", artwork: { _ in .playlist })
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections[0].title, "从你喜欢的歌曲开始漫游")
        XCTAssertEqual(sections[0].kind, .covers)
        XCTAssertEqual(sections[0].items.map(\.title), ["唤晚风", "情绪未响应", "永久に"])
        XCTAssertEqual(sections[0].items.map(\.subtitle), ["唤晚风、花开距离、千金胧梦", "情绪未响应、丑橘、想和你", "永久に、星空"])
        XCTAssertEqual(sections[0].items.map(\.action), [.playSong, .playSong, .playSong])

        let station = try XCTUnwrap(HomeMusicIntegration.feedRoamingStation(feed, section: sections[0].id, item: sections[0].items[0].id))
        XCTAssertEqual(station.kind, .similarSong)
        XCTAssertEqual(station.seedIDs, [101, 102, 103])
        XCTAssertEqual(station.title, "从「唤晚风」漫游")
    }

    func testPlaylistDetailToleratesCloudDiskMissingFieldsAndMalformedEntries() async throws {
        let playlistResponse = """
        {
            "code": 200,
            "playlist": {
                "id": 457585183,
                "name": "喜爱歌曲",
                "creator": { "userId": 328183782, "nickname": "老假三" },
                "trackCount": 3,
                "specialType": 5,
                "trackIds": [
                    { "id": 101, "at": 1700000000000 },
                    { "id": 102, "at": 1700000001000 },
                    { "id": 103, "at": 1700000002000 }
                ],
                "tracks": [
                    {
                        "id": 101,
                        "name": "repro_no_meta_test",
                        "ar": [{ "id": 0, "name": null }],
                        "al": { "id": 0, "name": null, "picUrl": null },
                        "dt": null,
                        "cd": 1
                    },
                    { "name": "missing-id" },
                    null
                ]
            }
        }
        """
        let songsResponse = """
        {
            "code": 200,
            "songs": [
                {
                    "id": 102,
                    "name": "无标签云盘曲目",
                    "ar": null,
                    "al": null,
                    "dt": 12000
                },
                { "id": "corrupted" },
                {
                    "id": 103,
                    "name": "正常歌曲",
                    "ar": [{ "id": 1, "name": "正常歌手" }],
                    "al": { "id": 2, "name": "正常专辑", "picUrl": "http://p1.music.126.net/ok.jpg" },
                    "dt": 215000
                }
            ]
        }
        """
        let transport = NeteaseAccountClient(
            session: NeteaseReplySequenceProtocol.session([playlistResponse, songsResponse]),
            deviceID: "FIXEDDEVICE12345678901234567890123456"
        )
        let client = NeteaseMusicClient(transport: transport)
        let detail = try await client.detail(id: 457585183, credential: nil)

        XCTAssertEqual(detail.songs.map(\.id), [101, 102, 103])
        XCTAssertEqual(detail.songs[0].title, "repro_no_meta_test")
        XCTAssertEqual(detail.songs[0].artist, "——")
        XCTAssertEqual(detail.songs[0].album, "——")
        XCTAssertNil(detail.songs[0].albumID)
        XCTAssertNil(detail.songs[0].artists)
        XCTAssertEqual(detail.songs[0].duration, 0)
        XCTAssertEqual(detail.songs[0].discNumber, 1)
        XCTAssertEqual(detail.songs[1].title, "无标签云盘曲目")
        XCTAssertEqual(detail.songs[1].artist, "——")
        XCTAssertEqual(detail.songs[1].album, "——")
        XCTAssertNil(detail.songs[1].albumID)
        XCTAssertNil(detail.songs[1].artists)
        XCTAssertEqual(detail.songs[2].title, "正常歌曲")
        XCTAssertEqual(detail.songs[2].artist, "正常歌手")
        XCTAssertEqual(detail.songs[2].album, "正常专辑")
        XCTAssertEqual(detail.songs[2].albumID, 2)
        XCTAssertEqual(detail.songs[2].artists?.map(\.id), [1])
    }

    func testUnmatchedCloudSongWithArtistTextDropsZeroCatalogReferencesAndExcludesPlaceholderFromSummaries() throws {
        let json = """
        {
            "id": 99001,
            "name": "私有录音",
            "ar": [{ "id": 0, "name": "独立乐队" }],
            "al": { "id": 0, "name": "Demo合集", "picUrl": null },
            "dt": 180000
        }
        """
        let decoded = try JSONDecoder().decode(NeteaseSongPayload.Music.self, from: Data(json.utf8)).model
        XCTAssertEqual(decoded.artist, "独立乐队")
        XCTAssertEqual(decoded.album, "Demo合集")
        XCTAssertNil(decoded.albumID)
        XCTAssertNil(decoded.artists)

        let untagged = NeteaseMusicSong(id: 99002, title: "未命名", artist: "——", album: "——", artworkURL: nil, duration: 0)
        XCTAssertEqual(NeteaseHomeStore.uniqueArtistNames(from: [untagged, decoded]), ["独立乐队"])
    }

    func testPlaybackReportFlushDropsClientRejectedEntryWithoutBlockingSubsequentReports() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseReportDrop-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let session = NeteaseReplySequenceProtocol.session([
                #"{"code":400}"#,
                #"{"code":200}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved, refresh: false)
            await store.playbackReportChain?.value

            let now = Date()
            store.playbackReports.append(NeteasePendingPlaybackReport(
                id: UUID(), ownerID: 1, songID: 88001, sourceID: nil, sourceType: .list,
                seconds: 60, endReason: .playend, downloaded: false, wifi: true, recordedAt: now
            ), now: now)
            store.playbackReports.append(NeteasePendingPlaybackReport(
                id: UUID(), ownerID: 1, songID: 103, sourceID: 900, sourceType: .list,
                seconds: 120, endReason: .playend, downloaded: false, wifi: true, recordedAt: now
            ), now: now)
            XCTAssertEqual(store.playbackReports.loadForFlush(ownerID: 1, now: now).map(\.songID), [88001, 103])

            store.flushPendingPlaybackReports(now: now)
            await store.playbackReportChain?.value

            XCTAssertTrue(store.playbackReports.loadForFlush(ownerID: 1, now: now).isEmpty)
            let paths = NeteaseReplySequenceProtocol.state.withLock(\.paths)
            XCTAssertEqual(paths, ["/eapi/feedback/weblog", "/eapi/feedback/weblog"])
        }.value
    }

    func testPlaybackReportFlushRetainsRiskControlledEntryForRetry() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseReportRisk-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/feedback/weblog": #"{"code":-460}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved, refresh: false)
            await store.playbackReportChain?.value

            let now = Date()
            store.playbackReports.append(NeteasePendingPlaybackReport(
                id: UUID(), ownerID: 1, songID: 88001, sourceID: nil, sourceType: .list,
                seconds: 60, endReason: .playend, downloaded: false, wifi: true, recordedAt: now
            ), now: now)
            store.playbackReports.append(NeteasePendingPlaybackReport(
                id: UUID(), ownerID: 1, songID: 103, sourceID: 900, sourceType: .list,
                seconds: 120, endReason: .playend, downloaded: false, wifi: true, recordedAt: now
            ), now: now)

            store.flushPendingPlaybackReports(now: now)
            await store.playbackReportChain?.value

            XCTAssertEqual(store.playbackReports.loadForFlush(ownerID: 1, now: now).map(\.songID), [88001, 103])
            let paths = NeteaseFavoriteRouteProtocol.state.withLock(\.paths)
            XCTAssertEqual(paths, ["/eapi/feedback/weblog"])
        }.value
    }

    func testUnlikingUnmatchedCloudSongFallsBackToPlaylistManipulateTracks() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseFavoriteFallback-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/user/playlist": Self.favoriteTestPlaylistsResponse,
                "/eapi/song/like/get": #"{"code":200,"ids":[88001]}"#,
                "/eapi/v6/playlist/detail": Self.favoriteTestDetailResponse,
                "/eapi/radio/like": #"{"code":400}"#,
                "/weapi/playlist/manipulate/tracks": #"{"code":200}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved)
            XCTAssertTrue(store.likedIDs.contains(88001))
            XCTAssertEqual(store.playlistTracks[900], [88001])

            try await store.setLiked(songID: 88001, liked: false)

            XCTAssertFalse(store.likedIDs.contains(88001))
            XCTAssertEqual(store.playlistTracks[900], [])
            let paths = NeteaseFavoriteRouteProtocol.state.withLock(\.paths)
            XCTAssertEqual(Array(paths.suffix(2)), ["/eapi/radio/like", "/weapi/playlist/manipulate/tracks"])
        }.value
    }

    func testUnlikingRiskControlledErrorDoesNotFallBackToPlaylistManipulateTracks() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseFavoriteRisk-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/user/playlist": Self.favoriteTestPlaylistsResponse,
                "/eapi/song/like/get": #"{"code":200,"ids":[88001]}"#,
                "/eapi/v6/playlist/detail": Self.favoriteTestDetailResponse,
                "/eapi/radio/like": #"{"code":-460}"#,
                "/weapi/playlist/manipulate/tracks": #"{"code":200}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved)

            do {
                try await store.setLiked(songID: 88001, liked: false)
                XCTFail("Expected -460 error")
            } catch let error as NeteaseAccountError {
                XCTAssertEqual(error, .server(-460))
            }

            XCTAssertTrue(store.likedIDs.contains(88001))
            let paths = NeteaseFavoriteRouteProtocol.state.withLock(\.paths)
            XCTAssertFalse(paths.contains("/weapi/playlist/manipulate/tracks"))
        }.value
    }

    func testUnlikingFallbackFailureRollsBackOptimisticState() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseFavoriteRollback-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/user/playlist": Self.favoriteTestPlaylistsResponse,
                "/eapi/song/like/get": #"{"code":200,"ids":[88001]}"#,
                "/eapi/v6/playlist/detail": Self.favoriteTestDetailResponse,
                "/eapi/radio/like": #"{"code":400}"#,
                "/weapi/playlist/manipulate/tracks": #"{"code":500}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved)

            do {
                try await store.setLiked(songID: 88001, liked: false)
                XCTFail("Expected fallback failure to throw")
            } catch let error as NeteaseAccountError {
                XCTAssertEqual(error, .server(400))
            }

            XCTAssertTrue(store.likedIDs.contains(88001))
            XCTAssertEqual(store.playlistTracks[900], [88001])
        }.value
    }

    func testWEAPIRetriesEmptyResponseUpToThreeTimesAndSongsFallsBackOnEmptyEAPI() async throws {
        let songReply = #"{"code":200,"songs":[{"id":103,"name":"正常歌曲","ar":[{"id":1,"name":"歌手"}],"al":{"id":2,"name":"专辑"},"dt":200000}]}"#
        let session = NeteaseReplySequenceProtocol.session([
            "",
            "",
            "",
            songReply
        ])
        defer { session.invalidateAndCancel() }
        let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
        let client = NeteaseMusicClient(transport: transport)
        let songs = try await client.songs(ids: [103], credential: nil)
        XCTAssertEqual(songs.map(\.id), [103])
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock(\.paths), [
            "/eapi/v3/song/detail",
            "/weapi/v3/song/detail",
            "/weapi/v3/song/detail",
            "/weapi/v3/song/detail"
        ])
    }

    func testSubscriptionWritesTrustServerSuccessWithoutFailingOnStaleListCache() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteaseSubTrust-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/user/playlist": Self.favoriteTestPlaylistsResponse,
                "/eapi/song/like/get": #"{"code":200,"ids":[]}"#,
                "/eapi/v6/playlist/detail": Self.favoriteTestDetailResponse,
                "/weapi/playlist/subscribe": #"{"code":200}"#,
                "/eapi/artist/sublist": #"{"code":200,"data":[],"hasMore":false}"#,
                "/eapi/album/sublist": #"{"code":200,"data":[],"hasMore":false}"#,
                "/weapi/artist/sub": #"{"code":200}"#,
                "/weapi/album/sub": #"{"code":200}"#,
                "/eapi/v1/artist/77": #"{"code":200,"artist":{"id":77,"name":"花譜","picUrl":"https://p1.music.126.net/kaf.jpg"},"hotSongs":[]}"#,
                "/eapi/v1/album/88": #"{"code":200,"album":{"id":88,"name":"観測","picUrl":"https://p1.music.126.net/obs.jpg","size":12,"artists":[{"id":77,"name":"花譜"}]},"songs":[]}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let client = NeteaseMusicClient(transport: transport)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )

            let musicStore = NeteaseMusicStore(client: client, directory: tempDir.appending(path: "music"), defaults: defaults)
            await musicStore.activate(saved, refresh: false)
            try await musicStore.setPlaylistSubscribed(id: 555, subscribed: true)

            let artistStore = NeteaseArtistStore(client: client, directory: tempDir.appending(path: "artists"), artworkSession: self.offlineArtworkSession())
            await artistStore.activate(saved, refresh: false)
            try await artistStore.setArtistSubscribed(id: 77, subscribed: true)
            XCTAssertEqual(artistStore.subscribedArtists.first?.id, 77)
            XCTAssertEqual(artistStore.subscribedArtists.first?.name, "花譜")
            try await artistStore.setAlbumSubscribed(id: 88, subscribed: true)
            XCTAssertEqual(artistStore.subscribedAlbums.first?.id, 88)
            XCTAssertEqual(artistStore.subscribedAlbums.first?.title, "観測")
        }.value
    }

    func testUncachedSubscriptionNeverInsertsOrPersistsBlankRowWhenMetadataUnavailable() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let session = NeteaseFavoriteRouteProtocol.session(routes: [
                "/eapi/artist/sublist": #"{"code":200,"data":[],"hasMore":false}"#,
                "/eapi/album/sublist": #"{"code":200,"data":[],"hasMore":false}"#,
                "/weapi/artist/sub": #"{"code":200}"#,
                "/weapi/album/sub": #"{"code":200}"#,
                "/eapi/v1/artist/77": #"{"code":500}"#,
                "/eapi/v1/album/88": #"{"code":500}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let client = NeteaseMusicClient(transport: transport)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )

            let dir = tempDir.appending(path: "artists")
            let artistStore = NeteaseArtistStore(client: client, directory: dir, artworkSession: self.offlineArtworkSession())
            await artistStore.activate(saved, refresh: false)
            try await artistStore.setArtistSubscribed(id: 77, subscribed: true)
            try await artistStore.setAlbumSubscribed(id: 88, subscribed: true)
            await artistStore.waitForCacheWrites()

            XCTAssertTrue(artistStore.subscribedArtists.isEmpty)
            XCTAssertTrue(artistStore.subscribedAlbums.isEmpty)
            XCTAssertTrue(artistStore.isArtistSubscribed(77))
            XCTAssertTrue(artistStore.isAlbumSubscribed(88))

            let reloaded = NeteaseArtistStore(client: client, directory: dir, artworkSession: self.offlineArtworkSession())
            await reloaded.activate(saved, refresh: false)
            XCTAssertTrue(reloaded.subscribedArtists.isEmpty)
            XCTAssertTrue(reloaded.subscribedAlbums.isEmpty)
        }.value
    }

    func testPlaylistRenamePreservesCachedSongsAndDiskCacheWhenPostWriteDetailFails() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteasePlaylistRenamePreserve-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let initialDetail = """
            {
                "code": 200,
                "playlist": {
                    "id": 901,
                    "name": "旧歌单",
                    "creator": { "userId": 1, "nickname": "Tester" },
                    "trackCount": 2,
                    "specialType": 0,
                    "privacy": 0,
                    "subscribed": false,
                    "trackIds": [
                        { "id": 101, "at": 1700000000000 },
                        { "id": 102, "at": 1700000001000 }
                    ],
                    "tracks": [
                        { "id": 101, "name": "Song A", "ar": [{ "id": 1, "name": "Artist A" }], "al": { "id": 10, "name": "Album A" }, "dt": 180000 },
                        { "id": 102, "name": "Song B", "ar": [{ "id": 2, "name": "Artist B" }], "al": { "id": 20, "name": "Album B" }, "dt": 200000 }
                    ]
                }
            }
            """
            let beforeDetail = """
            {
                "code": 200,
                "playlist": {
                    "id": 901,
                    "name": "旧歌单",
                    "creator": { "userId": 1, "nickname": "Tester" },
                    "trackCount": 2,
                    "specialType": 0,
                    "privacy": 0,
                    "subscribed": false,
                    "trackIds": [
                        { "id": 101, "at": 1700000000000 },
                        { "id": 102, "at": 1700000001000 }
                    ],
                    "tracks": []
                }
            }
            """
            let session = NeteaseReplySequenceProtocol.session([
                initialDetail,
                beforeDetail,
                #"{"code":200}"#,
                #"{"code":500}"#
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved, refresh: false)
            store.playlists = [
                NeteaseMusicPlaylist(id: 901, title: "旧歌单", creator: "Tester", creatorID: 1,
                                     artworkURL: nil, trackCount: 2, isFavorites: false,
                                     isSubscribed: false, privacy: 0, specialType: 0)
            ]
            await store.loadPlaylist(id: 901, force: true)
            XCTAssertEqual(store.playlistTracks[901], [101, 102])

            try await store.changeAccountPlaylist(901, change: .name("新歌单"))
            await store.waitForCacheWrites()

            XCTAssertEqual(store.playlists.first(where: { $0.id == 901 })?.title, "新歌单")
            XCTAssertEqual(store.playlistTracks[901], [101, 102])
            XCTAssertEqual(store.details[901]?.songs.map(\.id), [101, 102])
            XCTAssertEqual(store.details[901]?.loadedTrackCount, 2)
            let cached = try await store.pages.load(NeteasePlaylistDetail.self, scope: "1", key: "playlist:901")
            XCTAssertEqual(cached?.playlist.title, "新歌单")
            XCTAssertEqual(cached?.songs.map(\.id), [101, 102])
        }.value
    }

    func testPlaylistPrependResolvesAddedSongAndPreservesCachedSongsOnStaleDetail() async throws {
        try await Task { @MainActor in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let suiteName = "NeteasePlaylistStaleAdd-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let initialDetail = """
            {
                "code": 200,
                "playlist": {
                    "id": 902,
                    "name": "测试歌单",
                    "creator": { "userId": 1, "nickname": "Tester" },
                    "trackCount": 2,
                    "specialType": 0,
                    "privacy": 0,
                    "subscribed": false,
                    "trackIds": [
                        { "id": 101, "at": 1700000000000 },
                        { "id": 102, "at": 1700000001000 }
                    ],
                    "tracks": [
                        { "id": 101, "name": "Song A", "ar": [{ "id": 1, "name": "Artist A" }], "al": { "id": 10, "name": "Album A" }, "dt": 180000 },
                        { "id": 102, "name": "Song B", "ar": [{ "id": 2, "name": "Artist B" }], "al": { "id": 20, "name": "Album B" }, "dt": 200000 }
                    ]
                }
            }
            """
            let staleBefore = """
            {
                "code": 200,
                "playlist": {
                    "id": 902,
                    "name": "测试歌单",
                    "creator": { "userId": 1, "nickname": "Tester" },
                    "trackCount": 2,
                    "specialType": 0,
                    "privacy": 0,
                    "subscribed": false,
                    "trackIds": [
                        { "id": 101, "at": 1700000000000 },
                        { "id": 102, "at": 1700000001000 }
                    ],
                    "tracks": []
                }
            }
            """
            let addedSongReply = """
            {
                "code": 200,
                "songs": [
                    { "id": 103, "name": "Song C", "ar": [{ "id": 3, "name": "Artist C" }], "al": { "id": 30, "name": "Album C" }, "dt": 210000 }
                ]
            }
            """
            let session = NeteaseReplySequenceProtocol.session([
                initialDetail,
                staleBefore,
                #"{"code":200}"#,
                initialDetail,
                addedSongReply
            ])
            defer { session.invalidateAndCancel() }
            let transport = NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
            let store = NeteaseMusicStore(client: NeteaseMusicClient(transport: transport), directory: tempDir, defaults: defaults)
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
            )
            await store.activate(saved, refresh: false)
            store.playlists = [
                NeteaseMusicPlaylist(id: 902, title: "测试歌单", creator: "Tester", creatorID: 1,
                                     artworkURL: nil, trackCount: 2, isFavorites: false,
                                     isSubscribed: false, privacy: 0, specialType: 0)
            ]
            await store.loadPlaylist(id: 902, force: true)
            XCTAssertEqual(store.playlistTracks[902], [101, 102])

            try await store.changeAccountPlaylist(902, change: .tracks(.prepend([103])))
            await store.waitForCacheWrites()

            XCTAssertEqual(store.playlistTracks[902], [103, 101, 102])
            XCTAssertEqual(store.details[902]?.orderedTrackIDs, [103, 101, 102])
            XCTAssertEqual(store.details[902]?.songs.map(\.id), [103, 101, 102])
            XCTAssertEqual(store.details[902]?.loadedTrackCount, 3)
            XCTAssertTrue(store.details[902]?.isComplete == true)

            // Companion verification: if /api/v3/song/detail omits "songs" (empty {"code":200}),
            // the unresolved prepended ID must NOT be marked loaded or make isComplete == true.
            let emptySongDetailDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: emptySongDetailDir) }
            let emptySession = NeteaseReplySequenceProtocol.session([
                initialDetail,
                staleBefore,
                #"{"code":200}"#,
                initialDetail,
                #"{"code":200}"#
            ])
            defer { emptySession.invalidateAndCancel() }
            let emptyStore = NeteaseMusicStore(
                client: NeteaseMusicClient(transport: NeteaseAccountClient(session: emptySession, deviceID: "FIXEDDEVICE12345678901234567890123456")),
                directory: emptySongDetailDir,
                defaults: defaults
            )
            await emptyStore.activate(saved, refresh: false)
            emptyStore.playlists = store.playlists
            await emptyStore.loadPlaylist(id: 902, force: true)
            try await emptyStore.changeAccountPlaylist(902, change: .tracks(.prepend([104])))
            await emptyStore.waitForCacheWrites()

            XCTAssertEqual(emptyStore.details[902]?.orderedTrackIDs, [104, 101, 102])
            XCTAssertEqual(emptyStore.details[902]?.songs.map(\.id), [101, 102])
            XCTAssertEqual(emptyStore.details[902]?.loadedTrackCount, 2)
            XCTAssertEqual(emptyStore.details[902]?.isComplete, false)
        }.value
    }

    func testHomeRecommendFeedKeepsPageOneOnTransientPageTwoErrorAndThrowsOnAuthRequired() async throws {
        let pageOne = #"{"code":200,"data":{"blocks":[{"positionCode":"PAGE_RECOMMEND_DAILY_RECOMMEND","dslData":{"blockResource":{"title":"每日推荐","resources":[{"resourceType":"dailySongs","resourceId":"1","title":"每日推荐","subTitle":"每日推荐"}]}}},{"positionCode":"PAGE_RECOMMEND_SPECIAL_CLOUD_VILLAGE_PLAYLIST","dslData":{"blockResource":{"title":"推荐歌单","resources":[{"resourceType":"playList","resourceId":"101","title":"精选歌单"}]}}}],"hasMore":true,"cursor":"page2"}}"#
        let credential = try NeteaseCredential(musicU: "fixture-token")

        let transientSession = NeteaseReplySequenceProtocol.session([
            pageOne,
            #"{"code":500}"#
        ])
        defer { transientSession.invalidateAndCancel() }
        let transientClient = NeteaseMusicClient(
            transport: NeteaseAccountClient(session: transientSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
        )
        let feed = try await transientClient.homeRecommendFeed(credential: credential)
        XCTAssertEqual(feed.heroCards?.count, 1)
        XCTAssertEqual(feed.blocks.map(\.title), ["推荐歌单"])
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock(\.paths).count, 2)

        let authSession = NeteaseReplySequenceProtocol.session([
            pageOne,
            #"{"code":301}"#
        ])
        defer { authSession.invalidateAndCancel() }
        let authClient = NeteaseMusicClient(
            transport: NeteaseAccountClient(session: authSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
        )
        do {
            _ = try await authClient.homeRecommendFeed(credential: credential)
            XCTFail("Expected authenticationRequired when page 2 returns 301")
        } catch let error as NeteaseAccountError {
            XCTAssertEqual(error, .authenticationRequired)
        }
    }

    func testHeartModeCanRequestRecommendationsFromHeroPlaylistBeforeLikedPlaylistLoads() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let session = NeteaseSavedSession(
            profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
            credential: try NeteaseCredential(musicU: "fixture-session")
        )
        let store = NeteaseHomeStore(directory: directory, artworkSession: self.offlineArtworkSession())
        await store.activate(session, refresh: false)
        XCTAssertFalse(store.canRequestHeartRecommendations)

        let heartCard = NeteaseHomeFeed.HeroCard(
            id: "heart-hero",
            kind: .heartMode,
            eyebrow: "心动模式",
            title: "心动模式",
            subtitle: "",
            resourceID: "987654",
            artworkURL: nil
        )
        store.feed = NeteaseHomeFeed(blocks: [], hasMore: false, cursor: nil, heroCards: [heartCard])
        XCTAssertEqual(store.heroHeartPlaylistID, 987654)
        XCTAssertTrue(store.canRequestHeartRecommendations)
    }

    func testAnnualMemoryPlaylistIgnoresEnglishMonthWordsInSubtitleDescriptionAndAction() throws {
        let json: [String: Any] = [
            "code": 200,
            "data": [
                "blocks": [
                    [
                        "positionCode": NeteaseMemoryPlaylist.blockCode,
                        "dslData": [
                            "blockResource": [
                                "title": "回忆歌单",
                                "resources": [
                                    [
                                        "resourceType": "playList",
                                        "resourceId": "555001",
                                        "title": "2024年度报告歌单",
                                        "subTitle": "April、August、Jun",
                                        "action": "orpheus://playlist/555001?tag=oct"
                                    ]
                                ]
                            ]
                        ]
                    ]
                ],
                "hasMore": false,
                "cursor": "1"
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let parsed = try NeteaseRecommendPageParser.parsePage(from: data)
        let resource = try XCTUnwrap(parsed.blocks.first?.resources.first)
        let meta = try XCTUnwrap(resource.memoryMeta)
        XCTAssertTrue(meta.isAnnual)
        XCTAssertEqual(meta.year, 2024)
        XCTAssertNil(meta.month)

        let descriptor = try XCTUnwrap(
            NeteaseMemoryPlaylist.parseDescriptor(
                rawTitle: "2024年度报告歌单",
                creator: NeteaseMemoryPlaylist.creatorName,
                blockCode: NeteaseMemoryPlaylist.blockCode,
                meta: meta,
                description: "记录你在 April、August、Jun 与 oct 的年度听歌回忆"
            )
        )
        XCTAssertEqual(descriptor.period, .annual(year: 2024))
        XCTAssertEqual(descriptor.title, "2024年度报告歌单")
    }

    func testParseMusicFMListBlockPrioritizesActionAndExtInfoSongIDsOverPlaylistResourceID() throws {
        let json: [String: Any] = [
            "code": 200,
            "data": [
                "blocks": [
                    [
                        "positionCode": "PAGE_RECOMMEND_MUSIC_FM_LIST",
                        "dslData": [
                            "blockResource": [
                                "title": "从你喜欢的歌曲开始漫游",
                                "resources": [
                                    [
                                        "resourceType": "playList",
                                        "resourceId": "999999",
                                        "title": "漫游卡片A",
                                        "action": "orpheus://radio?mode=SIMILAR&sourceIds=%5B111%2C222%5D"
                                    ],
                                    [
                                        "resourceType": "playList",
                                        "resourceId": "888888",
                                        "title": "漫游卡片B",
                                        "action": "orpheus://fm/similar",
                                        "extInfo": [
                                            "songIds": [333, 444]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ],
                "hasMore": false,
                "cursor": "1"
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let parsed = try NeteaseRecommendPageParser.parsePage(from: data)
        let resources = try XCTUnwrap(parsed.blocks.first?.resources)
        XCTAssertEqual(resources.count, 2)
        XCTAssertEqual(resources[0].resolvedSeedSongIDs, [111, 222])
        XCTAssertEqual(resources[1].resolvedSeedSongIDs, [333, 444])
    }

    func testFeedPlaybackNormalizesBrandTextInQueueTitle() throws {
        let songA = makeSong(701, title: "星海", artist: "Artist A")
        let songB = makeSong(702, title: "微风", artist: "Artist B")
        let block = makeBlock(
            code: "HOMEPAGE_BLOCK_STYLE_RCMD",
            title: "网易云音乐私人定制",
            creatives: [
                .init(creativeId: "g1", creativeType: nil, uiElement: nil, resources: [.init(song: songA), .init(song: songB)])
            ]
        )
        let feed = NeteaseHomeFeed(blocks: [block], hasMore: false, cursor: nil)
        let sections = HomeMusicIntegration.feedSections(feed, ownerID: "7", artwork: { _ in .playlist })
        let section = try XCTUnwrap(sections.first)
        let playback = try XCTUnwrap(HomeMusicIntegration.feedPlayback(feed, section: section.id, item: "song/701"))
        XCTAssertEqual(playback.title, NeteaseBrandText.display("网易云音乐私人定制"))
        XCTAssertEqual(playback.title, "NeoMusic 私人定制")
        XCTAssertFalse(playback.title.contains("云音乐"))
    }

    func testPerformSimilarSongStationUsesSimiSongGraphExpansionAndOnlyFallsBackToRadioWhenEmpty() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let songDetailJSON: @Sendable ([Int64]) -> String = { ids in
            let items = ids.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","ar":[{"id":1,"name":"Artist 1"}],"al":{"id":10,"name":"Album 1"},"dt":180000}"#
            }.joined(separator: ",")
            return #"{"code":200,"songs":[\#(items)]}"#
        }
        let similarJSON: @Sendable ([Int64]) -> String = { ids in
            let items = ids.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","duration":180000,"artists":[{"id":1,"name":"Artist 1"}],"album":{"id":10,"name":"Album 1"}}"#
            }.joined(separator: ",")
            return #"{"code":200,"songs":[\#(items)]}"#
        }
        let fmJSON: @Sendable ([Int64]) -> String = { ids in
            let items = ids.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","duration":180000,"artists":[{"id":1,"name":"Artist 1"}],"album":{"id":10,"name":"Album 1"}}"#
            }.joined(separator: ",")
            return #"{"code":200,"data":[\#(items)]}"#
        }

        // Case 1: Single seed -> Hop-1 gives 5 tracks (total 6 < 10) -> triggers Hop-2 on first 2 Hop-1 tracks, capped to 14, NO /radio/get
        do {
            let simiMap: [Int64: [Int64]] = [
                101: [201, 202, 203, 204, 205],
                201: [301, 302, 303, 304, 305],
                202: [201, 401, 402, 403, 404, 405]
            ]
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path == "/eapi/v3/song/detail" {
                    return songDetailJSON([101])
                }
                if path == "/eapi/v1/discovery/simiSong",
                   let payload = try? Self.decodeEAPIPayloadStatic(request),
                   let songID = (payload["songid"] as? NSNumber)?.int64Value {
                    return similarJSON(simiMap[songID] ?? [])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "single"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let songs = try await store.performSimilarSongStation(cardID: "card-single", songIDs: [101])
            XCTAssertEqual(
                songs.map(\.id),
                [101, 201, 202, 203, 204, 205, 301, 401, 302, 402, 303, 403, 304, 404]
            )

            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
            let queriedSongIDs = Set(captured.compactMap { request -> Int64? in
                guard request.url?.path == "/eapi/v1/discovery/simiSong",
                      let payload = try? decodeEAPIPayload(request) else { return nil }
                return (payload["songid"] as? NSNumber)?.int64Value
            })
            XCTAssertEqual(queriedSongIDs, [101, 201, 202])
        }

        // Case 2: Multi-seed -> 2 seeds + 10 interleaved Hop-1 = 12 >= 10 -> no Hop-2 and no /radio/get
        do {
            let simiMap: [Int64: [Int64]] = [
                101: [201, 202, 203, 204, 205],
                102: [301, 302, 303, 304, 305]
            ]
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path == "/eapi/v3/song/detail" {
                    return songDetailJSON([101, 102])
                }
                if path == "/eapi/v1/discovery/simiSong",
                   let payload = try? Self.decodeEAPIPayloadStatic(request),
                   let songID = (payload["songid"] as? NSNumber)?.int64Value {
                    return similarJSON(simiMap[songID] ?? [])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "multi"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let songs = try await store.performSimilarSongStation(cardID: "card-multi", songIDs: [101, 102])
            XCTAssertEqual(
                songs.map(\.id),
                [101, 102, 201, 301, 202, 302, 203, 303, 204, 304, 205, 305]
            )

            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
            let queriedSongIDs = Set(captured.compactMap { request -> Int64? in
                guard request.url?.path == "/eapi/v1/discovery/simiSong",
                      let payload = try? decodeEAPIPayload(request) else { return nil }
                return (payload["songid"] as? NSNumber)?.int64Value
            })
            XCTAssertEqual(queriedSongIDs, [101, 102])
        }

        // Case 3: Obscure track with 0 simiSong neighbors -> last-resort fallback to similarRoamingFM
        do {
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path == "/eapi/v3/song/detail" {
                    return songDetailJSON([999])
                }
                if path == "/eapi/v1/discovery/simiSong" {
                    return similarJSON([])
                }
                if path == "/eapi/v1/radio/get" {
                    return fmJSON([801, 802])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "obscure"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let songs = try await store.performSimilarSongStation(cardID: "card-obscure", songIDs: [999])
            XCTAssertEqual(songs.map(\.id), [999, 801, 802])
            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/v1/discovery/simiSong" })
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
        }
    }

    func testAutoplayFallsBackToSimilarRadioOnlyAfterExcludingQueuedTracks() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urlSession = NeteaseCapturedHandlerProtocol.session { request in
            let song = #"{"id":101,"name":"Seed","duration":180000,"artists":[{"id":1,"name":"Artist"}],"album":{"id":10,"name":"Album"}}"#
            if request.url?.path == "/eapi/v1/discovery/simiSong" {
                return #"{"code":200,"songs":[\#(song)]}"#
            }
            if request.url?.path == "/eapi/v1/radio/get" {
                let other = song.replacingOccurrences(of: "101", with: "201")
                return #"{"code":200,"data":[\#(song),\#(other)]}"#
            }
            return #"{"code":500}"#
        }
        defer { urlSession.invalidateAndCancel() }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: urlSession,
            deviceID: "FIXEDDEVICE12345678901234567890123456"))
        let store = NeteaseHomeStore(client: client, directory: directory, artworkSession: offlineArtworkSession())
        let session = NeteaseSavedSession(profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                                          credential: try NeteaseCredential(musicU: "fixture-session"))
        await store.activate(session, refresh: false)
        let songs = try await store.autoplaySimilarSongs(sourceType: .song, sourceIDs: [101, 101], excluding: [101])
        XCTAssertEqual(songs.map(\.id), [201])
        let requests = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
        XCTAssertEqual(requests.compactMap { $0.url?.path }, ["/eapi/v1/discovery/simiSong", "/eapi/v1/radio/get"])
    }

    func testNextSimilarRoamingSongsForSongExpandsViaSimiSongOnRelaySeedsWithoutRadioGet() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let similarJSON: @Sendable ([Int64]) -> String = { ids in
            let items = ids.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","duration":180000,"artists":[{"id":1,"name":"Artist 1"}],"album":{"id":10,"name":"Album 1"}}"#
            }.joined(separator: ",")
            return #"{"code":200,"songs":[\#(items)]}"#
        }

        // Case 1: No relay seeds -> expands sourceIDs directly via /api/v1/discovery/simiSong without /radio/get
        do {
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                guard request.url?.path == "/eapi/v1/discovery/simiSong" else { return #"{"code":500}"# }
                return similarJSON([101, 201, 202])
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "source-only"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let nextSongs = try await store.nextSimilarRoamingSongs(
                sourceType: .song,
                sourceIDs: [101],
                excluding: [101, 102]
            )
            XCTAssertEqual(nextSongs.map(\.id), [201, 202])
            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertEqual(captured.map { $0.url?.path ?? "" }, ["/eapi/v1/discovery/simiSong"])
            XCTAssertEqual(try decodeEAPIPayload(captured[0])["songid"] as? Int, 101)
        }

        // Case 2: First 3 relay parents overlap excluding -> tries next batch of 3 relay parents, ignores transient 500, interleaves & caps at 12, never calls /radio/get
        do {
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                guard request.url?.path == "/eapi/v1/discovery/simiSong",
                      let payload = try? Self.decodeEAPIPayloadStatic(request),
                      let songID = (payload["songid"] as? NSNumber)?.int64Value else {
                    return #"{"code":500}"#
                }
                switch songID {
                case 201, 202, 203:
                    return similarJSON([101, 102, 201])
                case 204:
                    return #"{"code":500}"#
                case 205:
                    return similarJSON(Array<Int64>(401...410))
                case 206:
                    return similarJSON(Array<Int64>(501...510))
                default:
                    return similarJSON([])
                }
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "relay-batches"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let nextSongs = try await store.nextSimilarRoamingSongs(
                sourceType: .song,
                sourceIDs: [101],
                relaySeedIDs: [201, 202, 203, 204, 205, 206],
                excluding: [101, 102, 201, 202, 203, 204, 205, 206]
            )
            XCTAssertEqual(
                nextSongs.map(\.id),
                [401, 501, 402, 502, 403, 503, 404, 504, 405, 505, 406, 506]
            )

            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
            XCTAssertTrue(captured.allSatisfy { $0.url?.path == "/eapi/v1/discovery/simiSong" })
            let queriedSongIDs = Set(captured.compactMap { request -> Int64? in
                guard let payload = try? decodeEAPIPayload(request) else { return nil }
                return (payload["songid"] as? NSNumber)?.int64Value
            })
            XCTAssertEqual(queriedSongIDs, [201, 202, 203, 204, 205, 206])
        }

        // Case 3: Every parent only yields already-excluded songs -> returns [] cleanly without calling /radio/get
        do {
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                guard request.url?.path == "/eapi/v1/discovery/simiSong" else { return #"{"code":500}"# }
                return similarJSON([101, 201])
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "exhausted"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let nextSongs = try await store.nextSimilarRoamingSongs(
                sourceType: .song,
                sourceIDs: [101],
                relaySeedIDs: [201],
                excluding: [101, 201]
            )
            XCTAssertTrue(nextSongs.isEmpty)
            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
            XCTAssertTrue(captured.allSatisfy { $0.url?.path == "/eapi/v1/discovery/simiSong" })
        }
    }

    func testPerformSimilarArtistStationUsesArtistHotSongsAndSimiArtistWithoutRadioGet() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let artistDetailJSON: @Sendable (Int64, [Int64]) -> String = { artistID, songIDs in
            let songs = songIDs.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","ar":[{"id":\#(artistID),"name":"Artist \#(artistID)"}],"al":{"id":10,"name":"Album 1"},"dt":180000}"#
            }.joined(separator: ",")
            return #"{"code":200,"artist":{"id":\#(artistID),"name":"Artist \#(artistID)"},"hotSongs":[\#(songs)]}"#
        }
        let simiArtistJSON: @Sendable ([Int64]) -> String = { artistIDs in
            let artists = artistIDs.map { id in
                #"{"id":\#(id),"name":"Artist \#(id)"}"#
            }.joined(separator: ",")
            return #"{"code":200,"artists":[\#(artists)]}"#
        }
        let fmJSON: @Sendable ([Int64]) -> String = { ids in
            let items = ids.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","duration":180000,"artists":[{"id":1,"name":"Artist 1"}],"album":{"id":10,"name":"Album 1"}}"#
            }.joined(separator: ",")
            return #"{"code":200,"data":[\#(items)]}"#
        }

        // Case 1: Signed-in station interleaves seed artist hot songs + /api/discovery/simiArtist hot songs, capped at 20, NEVER calls /radio/get
        do {
            let hotMap: [Int64: [Int64]] = [
                10: [1001, 1002, 1003, 1004, 1005],
                20: [2001, 2002, 2003, 2004, 2005],
                30: [3001, 3002, 3003, 3004, 3005],
                40: [4001, 4002, 4003, 4004, 4005],
                50: [5001, 5002, 5003, 5004, 5005]
            ]
            let simiMap: [Int64: [Int64]] = [
                10: [30, 40],
                20: [40, 50]
            ]
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path.hasPrefix("/eapi/v1/artist/"),
                   let id = Int64(path.dropFirst("/eapi/v1/artist/".count)) {
                    return artistDetailJSON(id, hotMap[id] ?? [])
                }
                if path == "/eapi/discovery/simiArtist",
                   let payload = try? Self.decodeEAPIPayloadStatic(request),
                   let artistID = (payload["artistid"] as? NSNumber)?.int64Value {
                    return simiArtistJSON(simiMap[artistID] ?? [])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "artist-signed-in"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let songs = try await store.performSimilarArtistStation(cardID: "artist-card-1", artistIDs: [10, 20])
            XCTAssertEqual(songs.count, 20)
            XCTAssertEqual(
                Array(songs.prefix(10).map(\.id)),
                [1001, 2001, 3001, 4001, 5001, 1002, 2002, 3002, 4002, 5002]
            )

            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
            let artistPaths = Set(captured.compactMap { $0.url?.path }.filter { $0.hasPrefix("/eapi/v1/artist/") })
            XCTAssertEqual(artistPaths, ["/eapi/v1/artist/10", "/eapi/v1/artist/20", "/eapi/v1/artist/30", "/eapi/v1/artist/40", "/eapi/v1/artist/50"])
            let simiIDs = Set(captured.compactMap { request -> Int64? in
                guard request.url?.path == "/eapi/discovery/simiArtist",
                      let payload = try? decodeEAPIPayload(request) else { return nil }
                return (payload["artistid"] as? NSNumber)?.int64Value
            })
            XCTAssertEqual(simiIDs, [10, 20])
        }

        // Case 2: Only falls back to /eapi/v1/radio/get when artist station returns 0 songs and signed in
        do {
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path.hasPrefix("/eapi/v1/artist/"),
                   let id = Int64(path.dropFirst("/eapi/v1/artist/".count)) {
                    return artistDetailJSON(id, [])
                }
                if path == "/eapi/discovery/simiArtist" {
                    return simiArtistJSON([])
                }
                if path == "/eapi/v1/radio/get" {
                    return fmJSON([9001, 9002])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "artist-fallback"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let songs = try await store.performSimilarArtistStation(cardID: "artist-card-empty", artistIDs: [99])
            XCTAssertEqual(songs.map(\.id), [9001, 9002])
            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/v1/artist/99" })
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/discovery/simiArtist" })
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
        }
    }

    func testNextSimilarRoamingSongsForArtistExpandsViaSimiArtistAndRelaySeedsWithoutRadioGet() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let artistDetailJSON: @Sendable (Int64, [Int64]) -> String = { artistID, songIDs in
            let songs = songIDs.map { id in
                #"{"id":\#(id),"name":"Song \#(id)","ar":[{"id":\#(artistID),"name":"Artist \#(artistID)"}],"al":{"id":10,"name":"Album 1"},"dt":180000}"#
            }.joined(separator: ",")
            return #"{"code":200,"artist":{"id":\#(artistID),"name":"Artist \#(artistID)"},"hotSongs":[\#(songs)]}"#
        }
        let simiArtistJSON: @Sendable ([Int64]) -> String = { artistIDs in
            let artists = artistIDs.map { id in
                #"{"id":\#(id),"name":"Artist \#(id)"}"#
            }.joined(separator: ",")
            return #"{"code":200,"artists":[\#(artists)]}"#
        }

        // Case 1: Expands relay + source artists via /api/discovery/simiArtist, prioritizes novel artists, interleaves, caps at 12, never calls /radio/get
        do {
            let simiMap: [Int64: [Int64]] = [
                201: [101, 301, 302],
                202: [201, 303]
            ]
            let hotMap: [Int64: [Int64]] = [
                301: Array<Int64>(3101...3106),
                302: Array<Int64>(3201...3206),
                303: Array<Int64>(3301...3306),
                101: [1101, 1102]
            ]
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path == "/eapi/discovery/simiArtist",
                   let payload = try? Self.decodeEAPIPayloadStatic(request),
                   let artistID = (payload["artistid"] as? NSNumber)?.int64Value {
                    return simiArtistJSON(simiMap[artistID] ?? [])
                }
                if path.hasPrefix("/eapi/v1/artist/"),
                   let id = Int64(path.dropFirst("/eapi/v1/artist/".count)) {
                    return artistDetailJSON(id, hotMap[id] ?? [])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "artist-relay"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let nextSongs = try await store.nextSimilarRoamingSongs(
                sourceType: .artist,
                sourceIDs: [101],
                relaySeedIDs: [201, 202],
                excluding: [3101, 1101]
            )
            XCTAssertEqual(nextSongs.count, 12)
            XCTAssertFalse(nextSongs.contains { $0.id == 3101 || $0.id == 1101 })
            XCTAssertEqual(Array(nextSongs.prefix(4).map(\.id)), [3102, 3301, 3201, 1102])

            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/discovery/simiArtist" })
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/v1/artist/301" })
            XCTAssertTrue(captured.contains { $0.url?.path == "/eapi/v1/artist/303" })
        }

        // Case 2: Similar artists only return excluded songs -> falls back to remaining parent artist hot songs without /radio/get
        do {
            let urlSession = NeteaseCapturedHandlerProtocol.session { request in
                let path = request.url?.path ?? ""
                if path == "/eapi/discovery/simiArtist" {
                    return simiArtistJSON([301])
                }
                if path == "/eapi/v1/artist/301" {
                    return artistDetailJSON(301, [1001])
                }
                if path == "/eapi/v1/artist/101" {
                    return artistDetailJSON(101, [1001, 1002, 1003])
                }
                return #"{"code":500}"#
            }
            defer { urlSession.invalidateAndCancel() }
            let client = NeteaseMusicClient(
                transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
            )
            let store = NeteaseHomeStore(client: client, directory: directory.appending(path: "artist-parent-fallback"), artworkSession: self.offlineArtworkSession())
            let saved = NeteaseSavedSession(
                profile: NeteaseProfile(userID: 7, nickname: "Listener", avatarURL: nil),
                credential: try NeteaseCredential(musicU: "fixture-session")
            )
            await store.activate(saved, refresh: false)

            let nextSongs = try await store.nextSimilarRoamingSongs(
                sourceType: .artist,
                sourceIDs: [101],
                relaySeedIDs: [],
                excluding: [1001]
            )
            XCTAssertEqual(nextSongs.map(\.id), [1002, 1003])
            let captured = NeteaseCapturedHandlerProtocol.state.withLock(\.requests)
            XCTAssertFalse(captured.contains { $0.url?.path == "/eapi/v1/radio/get" })
        }
    }

    func testArtistDiscographyRoutesSinglesAndEPsSeparatelyFromAlbumsAndCompilations() async throws {
        // Direct classification checks
        XCTAssertTrue(ArtistMusicIntegration.isSingleOrEPRelease("Single"))
        XCTAssertTrue(ArtistMusicIntegration.isSingleOrEPRelease("EP"))
        XCTAssertTrue(ArtistMusicIntegration.isSingleOrEPRelease("EP/Single"))
        XCTAssertTrue(ArtistMusicIntegration.isSingleOrEPRelease("  ep/single "))
        XCTAssertFalse(ArtistMusicIntegration.isSingleOrEPRelease("专辑"))
        XCTAssertFalse(ArtistMusicIntegration.isSingleOrEPRelease("Album"))
        XCTAssertFalse(ArtistMusicIntegration.isSingleOrEPRelease("精选集"))
        XCTAssertFalse(ArtistMusicIntegration.isSingleOrEPRelease("合集"))
        XCTAssertFalse(ArtistMusicIntegration.isSingleOrEPRelease(""))

        // End-to-end ArtistMusicIntegration.artistDetail(_:) routing check
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let urlSession = NeteaseCapturedHandlerProtocol.session { request in
            let path = request.url?.path ?? ""
            if path == "/eapi/v1/artist/500" {
                return #"{"code":200,"artist":{"id":500,"name":"Test Artist"},"hotSongs":[{"id":1,"name":"Track 1","ar":[{"id":500,"name":"Test Artist"}],"al":{"id":10,"name":"Main Album"},"dt":180000}]}"#
            }
            if path == "/eapi/artist/albums/500" {
                return """
                {
                  "code": 200,
                  "more": false,
                  "hotAlbums": [
                    {"id": 101, "name": "Studio Album", "type": "专辑", "size": 12, "publishTime": 1700000000000},
                    {"id": 102, "name": "Best Of Collection", "type": "精选集", "size": 20, "publishTime": 1690000000000},
                    {"id": 103, "name": "Live Recording", "type": "Live", "size": 10, "publishTime": 1680000000000},
                    {"id": 104, "name": "Hit Single", "type": "Single", "size": 1, "publishTime": 1670000000000},
                    {"id": 105, "name": "Mini EP", "type": "EP", "size": 4, "publishTime": 1660000000000},
                    {"id": 106, "name": "Combo Single", "type": "EP/Single", "size": 2, "publishTime": 1650000000000}
                  ]
                }
                """
            }
            if path == "/eapi/artist/introduction" {
                return #"{"code":200,"briefDesc":"Bio","introduction":[]}"#
            }
            if path == "/eapi/discovery/simiArtist" {
                return #"{"code":200,"artists":[]}"#
            }
            return #"{"code":200}"#
        }
        defer { urlSession.invalidateAndCancel() }

        let client = NeteaseMusicClient(
            transport: NeteaseAccountClient(session: urlSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
        )
        let artistStore = NeteaseArtistStore(client: client, directory: directory, artworkSession: self.offlineArtworkSession())
        let account = NeteaseAccount(
            readSession: { nil },
            saveSession: { _ in },
            deleteSession: {},
            validateCredential: { _ in NeteaseProfile(userID: 1, nickname: "User", avatarURL: nil) },
            cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() },
            clearAvatarCache: {},
            artists: artistStore
        )
        let container = AppContainer()
        let integration = ArtistMusicIntegration(account: account, container: container)
        integration.connect()
        await artistStore.activate(nil, refresh: false)
        await artistStore.loadArtist(id: 500, force: true)

        let detail = try XCTUnwrap(integration.artistDetail(500))
        XCTAssertEqual(detail.singles.map(\.title), ["Hit Single", "Mini EP", "Combo Single"])
        XCTAssertEqual(detail.albums.map(\.title), ["Studio Album", "Best Of Collection", "Live Recording"])
    }

    private static let favoriteTestPlaylistsResponse = """
    {
        "code": 200,
        "more": false,
        "playlist": [
            {
                "id": 900,
                "name": "我喜欢的音乐",
                "creator": { "userId": 1, "nickname": "Tester" },
                "trackCount": 1,
                "specialType": 5
            }
        ]
    }
    """

    private static let favoriteTestDetailResponse = """
    {
        "code": 200,
        "playlist": {
            "id": 900,
            "name": "我喜欢的音乐",
            "creator": { "userId": 1, "nickname": "Tester" },
            "trackCount": 1,
            "specialType": 5,
            "trackIds": [{ "id": 88001, "at": 1700000000000 }],
            "tracks": [{ "id": 88001, "name": "纯云盘曲目", "ar": [], "al": { "id": 0, "name": null }, "dt": 180000 }]
        }
    }
    """

    private func decodeEAPIPayload(_ request: URLRequest) throws -> [String: Any] {
        try Self.decodeEAPIPayloadStatic(request)
    }

    private nonisolated static func decodeEAPIPayloadStatic(_ request: URLRequest) throws -> [String: Any] {
        let bodyData = try XCTUnwrap(request.httpBody)
        let body = String(decoding: bodyData, as: UTF8.self)
        let hex = String(body.dropFirst("params=".count))
        let bytes = Array(hex.utf8)
        let encrypted = Data(stride(from: 0, to: bytes.count, by: 2).map {
            UInt8(String(bytes: bytes[$0..<$0 + 2], encoding: .utf8)!, radix: 16)!
        })
        let key = "e82ckenh8dichen8"
        var output = Data(count: encrypted.count + kCCBlockSizeAES128)
        let capacity = output.count
        var length = 0
        let status = output.withUnsafeMutableBytes { destination in
            encrypted.withUnsafeBytes { source in
                key.withCString { keyPtr in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode), keyPtr, kCCKeySizeAES128, nil,
                            source.baseAddress, encrypted.count, destination.baseAddress, capacity, &length)
                }
            }
        }
        guard status == CCCryptorStatus(kCCSuccess) else {
            throw NSError(domain: "NeteaseTestDecrypt", code: Int(status))
        }
        output.count = length
        let framed = try XCTUnwrap(String(data: output, encoding: .utf8))
        let json = try XCTUnwrap(framed.components(separatedBy: "-36cd479b6b5-").dropFirst().first)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }
}

private final class NeteaseCaptureURLProtocol: URLProtocol, @unchecked Sendable {
    static let captured = Mutex<[URLRequest]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var copy = request
        if copy.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            var data = Data()
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 { data.append(buffer, count: read) } else { break }
            }
            stream.close()
            copy.httpBody = data
        }
        Self.captured.withLock { $0.append(copy) }
        let path = request.url?.path ?? ""
        let body: String
        if path == "/eapi/link/page/rcmd/resource/show" {
            body = #"{"code":200,"data":{"blocks":[{"positionCode":"PAGE_RECOMMEND_DAILY_RECOMMEND","dslData":{"blockResource":{"title":"每日推荐","resources":[{"resourceType":"dailySongs","resourceId":"1","title":"每日推荐","subTitle":"每日推荐"}]}}},{"positionCode":"PAGE_RECOMMEND_SPECIAL_CLOUD_VILLAGE_PLAYLIST","dslData":{"blockResource":{"title":"推荐歌单","resources":[{"resourceType":"playList","resourceId":"101","title":"精选歌单"}]}}}],"hasMore":false,"cursor":10}}"#
        } else if path == "/eapi/v1/radio/get" {
            body = #"{"code":200,"data":[{"id":3360515719,"name":"INTERNET ANGEL","duration":240000,"artists":[{"id":47734911,"name":"Aiobahn +81"}],"album":{"id":10,"name":"NEEDY GIRL OVERDOSE","picUrl":"http://p1.music.126.net/angel.jpg"}}]}"#
        } else if path == "/eapi/homepage/block/page" {
            body = #"{"code":200,"data":{"blocks":[{"blockCode":"HOMEPAGE_BLOCK_PLAYLIST_RCMD","uiElement":{"subTitle":{"title":"推荐歌单"}},"creatives":[{"creativeId":"1","resources":[{"resourceType":"list","resourceId":"101","uiElement":{"mainTitle":{"title":"精选歌单"}}}]}]}],"hasMore":false}}"#
        } else {
            body = #"{"code":200,"data":{}}"#
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class NeteaseFavoriteRouteProtocol: URLProtocol, @unchecked Sendable {
    struct State {
        var routes: [String: String] = [:]
        var paths: [String] = []
    }
    static let state = Mutex(State())

    static func session(routes: [String: String]) -> URLSession {
        state.withLock { $0 = State(routes: routes, paths: []) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NeteaseFavoriteRouteProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let body = Self.state.withLock { state -> String in
            state.paths.append(path)
            return state.routes[path] ?? #"{"code":200}"#
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class NeteaseCapturedHandlerProtocol: URLProtocol, @unchecked Sendable {
    struct State: @unchecked Sendable {
        var handler: (@Sendable (URLRequest) -> String)?
        var requests: [URLRequest] = []
    }
    static let state = Mutex(State())

    static func session(_ handler: @escaping @Sendable (URLRequest) -> String) -> URLSession {
        state.withLock { $0 = State(handler: handler, requests: []) }
        let configuration = NeteaseAccountClient.sessionConfiguration()
        configuration.protocolClasses = [NeteaseCapturedHandlerProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var copy = request
        if copy.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            var data = Data()
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 { data.append(buffer, count: read) } else { break }
            }
            stream.close()
            copy.httpBody = data
        }
        let handler = Self.state.withLock { state -> (@Sendable (URLRequest) -> String)? in
            state.requests.append(copy)
            return state.handler
        }
        let body = handler?(copy) ?? #"{"code":200}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
