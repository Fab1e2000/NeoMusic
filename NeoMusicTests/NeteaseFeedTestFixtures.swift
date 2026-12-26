import CommonCrypto
import Foundation
import Synchronization
import XCTest
@testable import NeoMusic

extension NeteaseHomeDynamicFeedTests {
    func decodeEAPIPayload(_ request: URLRequest) throws -> [String: Any] {
        try Self.decodeEAPIPayloadStatic(request)
    }

    nonisolated static func decodeEAPIPayloadStatic(_ request: URLRequest) throws -> [String: Any] {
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

final class NeteaseCaptureURLProtocol: URLProtocol, @unchecked Sendable {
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

final class NeteaseFavoriteRouteProtocol: URLProtocol, @unchecked Sendable {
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

final class NeteaseCapturedHandlerProtocol: URLProtocol, @unchecked Sendable {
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
