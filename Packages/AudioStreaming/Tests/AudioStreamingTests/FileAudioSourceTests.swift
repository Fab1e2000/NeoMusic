import Foundation
import XCTest
@testable import AudioStreaming

final class FileAudioSourceTests: XCTestCase {
    func testFileLengthIsAvailableDuringAndAfterReading() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let expectedBytes = try Data(contentsOf: url)
        let queue = DispatchQueue(label: "FileAudioSourceTests")
        let controls = DispatchQueue(label: "FileAudioSourceTests.controls")
        let source = FileAudioSource(url: url, underlyingQueue: queue)
        let finished = expectation(description: "file stream reached EOF")
        let reader = Reader(expectedLength: expectedBytes.count, finished: finished)

        XCTAssertEqual(source.length, 0)
        queue.sync {
            source.delegate = reader
            source.seek(at: 0)
            controls.sync {
                source.suspend()
                source.resume()
            }
        }
        defer { queue.sync { source.close() } }
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(source.length, expectedBytes.count)
        queue.sync {
            XCTAssertEqual(reader.bytes, expectedBytes)
            XCTAssertTrue(reader.errors.isEmpty)
        }
    }

    func testEventsFromAnotherInputStreamCannotAffectReopenedFile() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let expectedBytes = try Data(contentsOf: url)
        let queue = DispatchQueue(label: "FileAudioSourceTests")
        let source = FileAudioSource(url: url, underlyingQueue: queue)
        let finished = expectation(description: "current file stream reached EOF")
        let reader = Reader(expectedLength: expectedBytes.count, finished: finished)
        let retiredStream = try XCTUnwrap(InputStream(url: url))

        defer { queue.sync { source.close() } }
        queue.sync {
            source.delegate = reader
            source.seek(at: 0)
            source.close()
            source.seek(at: 0)
            source.stream(retiredStream, handle: .hasBytesAvailable)
            source.stream(retiredStream, handle: .errorOccurred)
            source.stream(retiredStream, handle: .endEncountered)

            XCTAssertEqual(source.position, 0)
            XCTAssertTrue(reader.bytes.isEmpty)
            XCTAssertTrue(reader.errors.isEmpty)
            XCTAssertEqual(reader.endCount, 0)
        }

        wait(for: [finished], timeout: 3)
        queue.sync {
            XCTAssertEqual(reader.bytes, expectedBytes)
            XCTAssertEqual(reader.endCount, 1)
        }
    }

    func testRetryAfterFileAttributeFailureOpensAndReadsTheFile() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let expectedBytes = try Data(contentsOf: url)
        let queue = DispatchQueue(label: "FileAudioSourceTests")
        let source = FileAudioSource(url: url, fileManager: FailFirstAttributesLookup(), underlyingQueue: queue)
        let finished = expectation(description: "retried file stream reached EOF")
        let reader = Reader(expectedLength: expectedBytes.count, finished: finished)

        defer { queue.sync { source.close() } }
        queue.sync {
            source.delegate = reader
            source.seek(at: 0)
            XCTAssertEqual(reader.errors.count, 1)
            XCTAssertEqual((reader.errors.first as? CocoaError)?.code, .fileReadNoPermission)
            XCTAssertEqual(source.length, 0)
            source.seek(at: 0)
            XCTAssertEqual(source.length, expectedBytes.count)
        }

        wait(for: [finished], timeout: 3)
        queue.sync {
            XCTAssertEqual(reader.errors.count, 1)
            XCTAssertEqual(reader.bytes, expectedBytes)
        }
    }

    private final class FailFirstAttributesLookup: FileManager {
        private var isFirstLookup = true

        override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
            if isFirstLookup {
                isFirstLookup = false
                throw CocoaError(.fileReadNoPermission)
            }
            return try super.attributesOfItem(atPath: path)
        }
    }

    private final class Reader: AudioStreamSourceDelegate {
        private let expectedLength: Int
        private let finished: XCTestExpectation
        private(set) var bytes = Data()
        private(set) var errors: [Error] = []
        private(set) var endCount = 0

        init(expectedLength: Int, finished: XCTestExpectation) {
            self.expectedLength = expectedLength
            self.finished = finished
        }

        func dataAvailable(source: any CoreAudioStreamSource, data: Data) {
            XCTAssertEqual(source.length, expectedLength)
            bytes.append(data)
        }

        func endOfFileOccurred(source: any CoreAudioStreamSource) {
            endCount += 1
            if endCount == 1 { finished.fulfill() }
        }
        func errorOccurred(source: any CoreAudioStreamSource, error: any Error) { errors.append(error) }
        func metadataReceived(data: [String: String]) {}
    }
}
