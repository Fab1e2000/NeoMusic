import UIKit

@MainActor
final class BackgroundTaskPersistenceQueue {
    private var pending: Task<Void, Never>?
    private var revision = 0
    private var activeBackgroundTasks: Set<UIBackgroundTaskIdentifier> = []

    var activeBackgroundTaskCount: Int { activeBackgroundTasks.count }

    func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = pending
        revision += 1
        let current = revision
        pending = Task {
            await previous?.value
            await work()
            if revision == current { pending = nil }
        }
    }

    func startIfIdle(_ work: @escaping @MainActor () async -> Void) {
        guard pending == nil else { return }
        enqueue(work)
    }

    func flush() async {
        while let task = pending { await task.value }
    }

    func saveInBackground(
        named name: String,
        beginTask: (String, @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier = { taskName, expiration in
            UIApplication.shared.beginBackgroundTask(withName: taskName) {
                MainActor.assumeIsolated { expiration() }
            }
        },
        endTask: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void = { identifier in
            UIApplication.shared.endBackgroundTask(identifier)
        },
        schedule: () -> Void
    ) {
        var localIdentifier: UIBackgroundTaskIdentifier = .invalid
        var expiredDuringBegin = false
        let finishLocalTask: @MainActor () -> Void = { [weak self] in
            guard localIdentifier != .invalid else {
                expiredDuringBegin = true
                return
            }
            let identifier = localIdentifier
            localIdentifier = .invalid
            self?.activeBackgroundTasks.remove(identifier)
            endTask(identifier)
        }
        localIdentifier = beginTask(name) {
            finishLocalTask()
        }
        if localIdentifier != .invalid {
            if expiredDuringBegin {
                let identifier = localIdentifier
                localIdentifier = .invalid
                endTask(identifier)
            } else {
                activeBackgroundTasks.insert(localIdentifier)
            }
        }
        schedule()
        Task { @MainActor in
            await flush()
            finishLocalTask()
        }
    }
}
