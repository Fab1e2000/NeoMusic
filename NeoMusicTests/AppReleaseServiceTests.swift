import Foundation
import XCTest
@testable import NeoMusic

final class AppReleaseServiceTests: XCTestCase {
    func testSemanticVersionComparison() {
        XCTAssertEqual(SemanticVersion("v1.0"), SemanticVersion("1.0.0"))
        XCTAssertLessThan(SemanticVersion("0.3.0")!, SemanticVersion("0.10.0")!)
        XCTAssertLessThan(SemanticVersion("0.3.0")!, SemanticVersion("1.0.0")!)
        XCTAssertGreaterThan(SemanticVersion("2.0.1-beta.1")!, SemanticVersion("1.9.9")!)
        XCTAssertLessThan(SemanticVersion("0.3.2-beta.1")!, SemanticVersion("0.3.2")!)
        XCTAssertLessThan(SemanticVersion("0.3.2-alpha.2")!, SemanticVersion("0.3.2-alpha.10")!)
        XCTAssertLessThan(SemanticVersion("0.3.2-alpha.1")!, SemanticVersion("0.3.2-beta.1")!)
        XCTAssertEqual(SemanticVersion("0.3.2+build.1"), SemanticVersion("0.3.2+build.2"))
        XCTAssertNil(SemanticVersion(""))
        XCTAssertNil(SemanticVersion("invalid"))
    }

    func testParseSideStoreAppsJSONPicksLatestVersion() throws {
        let json = """
        {
          "name": "NeoMusic",
          "apps": [
            {
              "bundleIdentifier": "com.elsterlee.Other",
              "version": "9.9.9"
            },
            {
              "bundleIdentifier": "com.elsterlee.NeoMusic",
              "version": "0.3.0",
              "versionDate": "2026-12-19T00:00:00Z",
              "versionDescription": "旧版说明",
              "downloadURL": "https://n015.top/neomusic/old.ipa",
              "versions": [
                {
                  "version": "0.3.0",
                  "date": "2026-12-19T00:00:00Z",
                  "localizedDescription": "旧版",
                  "downloadURL": "https://n015.top/neomusic/NeoMusic-v0.3.0-unsigned.ipa",
                  "size": 100
                },
                {
                  "version": "0.10.0",
                  "date": "2026-12-25T10:00:00Z",
                  "localizedDescription": "新版说明",
                  "downloadURL": "https://n015.top/neomusic/NeoMusic-v0.10.0-unsigned.ipa",
                  "size": 20971520
                }
              ]
            }
          ]
        }
        """

        let info = try AppUpdateSourceParser.parse(data: Data(json.utf8))
        XCTAssertEqual(info.version, "0.10.0")
        XCTAssertEqual(info.releaseNotes, "新版说明")
        XCTAssertEqual(info.downloadURL?.absoluteString, "https://n015.top/neomusic/NeoMusic-v0.10.0-unsigned.ipa")
        XCTAssertEqual(info.releasePageURL.absoluteString, "https://github.com/Fab1e2000/NeoMusic/releases/tag/v0.10.0")
        XCTAssertEqual(info.fileSizeBytes, 20971520)
        XCTAssertEqual(info.formattedReleaseDate, "2026年12月25日")
    }

    func testDeveloperMessageDecodingAndCaching() throws {
        let suiteName = "AppReleaseServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let json = """
        {
          "title": "关于 NeoMusic",
          "updatedAt": "2026-12-21T01:45:00+08:00",
          "author": "Elster Lee",
          "body": "你好，这是测试正文。"
        }
        """
        let data = Data(json.utf8)
        let decoded = try JSONDecoder().decode(DeveloperMessage.self, from: data)
        XCTAssertEqual(decoded.title, "关于 NeoMusic")
        XCTAssertEqual(decoded.author, "Elster Lee")
        XCTAssertEqual(decoded.formattedUpdatedDate, "2026年12月21日")

        defaults.set(data, forKey: AppDefaultsKey.cachedDeveloperMessage)
        let cached = AppReleaseService.cachedDeveloperMessage(defaults: defaults)
        XCTAssertEqual(cached, decoded)
    }
}
