import Foundation

@globalActor
actor PlaybackAudioActor {
    static let shared = PlaybackAudioActor()

    private let executor = PlaybackAudioSerialExecutor()

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executor.asUnownedSerialExecutor()
    }
}

private final class PlaybackAudioSerialExecutor: SerialExecutor, @unchecked Sendable {
    // AVAudioPlayerNode.stop waits synchronously on a default-QoS worker.
    // Keep control jobs at that QoS, independent of the caller. Audio rendering
    // runs on the engine's separate real-time thread.
    private let queue = DispatchSerialQueue(
        label: "com.neomusic.playback.audio",
        qos: .default
    )

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        queue.async(qos: .default, flags: .enforceQoS) {
            unowned.runSynchronously(on: self.asUnownedSerialExecutor())
        }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }
}
