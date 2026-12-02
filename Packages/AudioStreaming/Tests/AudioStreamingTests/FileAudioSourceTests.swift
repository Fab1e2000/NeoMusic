import Foundation
import XCTest
@testable import AudioStreaming

final class FileAudioSourceTests: XCTestCase {
    func testFileLengthIsAvailableDuringAndAfterReading() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let expectedBytes = try Data(contentsOf: url)
        let queue = DispatchQueue(label: "FileAudioSourceTests")
        let source = FileAudioSource(url: url, underlyingQueue: queue)
        let finished = expectation(description: "file stream reached EOF")
        let reader = Reader(expectedLength: expectedBytes.count, finished: finished)

        XCTAssertEqual(source.length, 0)
        queue.sync {
            source.delegate = reader
            source.seek(at: 0)
        }
        defer { queue.sync { source.close() } }
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(source.length, expectedBytes.count)
        XCTAssertEqual(queue.sync { reader.bytes }, expectedBytes)
    }

    private final class Reader: AudioStreamSourceDelegate {
        private let expectedLength: Int
        private let finished: XCTestExpectation
        private(set) var bytes = Data()

        init(expectedLength: Int, finished: XCTestExpectation) {
            self.expectedLength = expectedLength
            self.finished = finished
        }

        func dataAvailable(source: any CoreAudioStreamSource, data: Data) {
            XCTAssertEqual(source.length, expectedLength)
            bytes.append(data)
        }

        func endOfFileOccurred(source: any CoreAudioStreamSource) { finished.fulfill() }
        func errorOccurred(source: any CoreAudioStreamSource, error: any Error) { XCTFail("Reading failed: \(error)") }
        func metadataReceived(data: [String: String]) {}
    }
}
