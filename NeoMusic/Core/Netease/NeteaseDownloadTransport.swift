import Foundation

@MainActor
final class NeteaseDownloadTransport: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    enum Event: Sendable {
        case progress(UUID, Double), waiting(UUID), completed(UUID, URL), failed(UUID, String, cancelled: Bool)
    }
    static let identifier = "com.elsterlee.NeoMusic.downloads"
    private static var backgroundCompletions: [() -> Void] = []
    private static weak var activeBackgroundTransport: NeteaseDownloadTransport?
    static func handleEvents(identifier: String, completion: @escaping () -> Void) {
        guard identifier == Self.identifier else { completion(); return }
        backgroundCompletions.append(completion)
        if let transport = activeBackgroundTransport {
            _ = transport.ensureSession()
            if let delivery = transport.takeBackgroundDelivery(requiresFinishedEvents: true) {
                Task { @MainActor in await delivery() }
            }
        }
    }

    var onEvent: ((Event) -> Void)?
    var onFinishedEvents: ((Set<UUID>) async -> Void)?
    private var deliveredIDs: Set<UUID> = []
    private var pendingFinishedEvents = false
    nonisolated let spool: URL
    private let configuration: URLSessionConfiguration
    private let isBackgroundSession: Bool
    private var _session: URLSession?
    private var session: URLSession { ensureSession() }
    private var activeTasks: [Int: URLSessionTask] = [:]
    private var completedBeforeRestore: Set<Int> = []
    private var hasRestoredTasks = false
    private struct CancellationBatch {
        var remaining: Set<Int>
        let continuation: CheckedContinuation<Void, Never>
    }
    private struct ProgressThrottle {
        let id: UUID
        var lastPercent: Int
    }
    private let progressLock = NSLock()
    nonisolated(unsafe) private var progressByTaskID: [Int: ProgressThrottle] = [:]
    private var cancellationBatches: [UUID: CancellationBatch] = [:]

    init(spool: URL, configuration: URLSessionConfiguration? = nil) {
        self.spool = spool
        let value = configuration ?? URLSessionConfiguration.background(withIdentifier: Self.identifier)
        value.isDiscretionary = false
        value.sessionSendsLaunchEvents = true
        value.httpMaximumConnectionsPerHost = 3
        value.timeoutIntervalForResource = 7 * 24 * 60 * 60
        self.configuration = value
        self.isBackgroundSession = value.identifier == Self.identifier
        super.init()
        if isBackgroundSession {
            Self.activeBackgroundTransport = self
            if !Self.backgroundCompletions.isEmpty {
                _ = ensureSession()
            }
        }
    }

    @discardableResult
    func ensureSession() -> URLSession {
        if let existing = _session { return existing }
        let created = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        _session = created
        return created
    }

    func invalidate() {
        _session?.invalidateAndCancel()
        _session = nil
        activeTasks.removeAll()
        for id in Array(cancellationBatches.keys) {
            cancellationBatches.removeValue(forKey: id)?.continuation.resume()
        }
    }

    func activeTransferPolicies() async -> [UUID: Bool?] {
        let tasks = await session.allTasks
        for task in tasks where task.state != .completed && !completedBeforeRestore.contains(task.taskIdentifier) {
            if task.taskDescription.flatMap(UUID.init(uuidString:)) != nil { activeTasks[task.taskIdentifier] = task }
        }
        hasRestoredTasks = true
        completedBeforeRestore.removeAll()
        return Dictionary(activeTasks.values.compactMap { task in
            guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)) else { return nil }
            return (id, task.originalRequest?.allowsCellularAccess)
        }, uniquingKeysWith: { first, second in first == second ? first : nil })
    }

    func start(id: UUID, url: URL, allowsCellular: Bool) {
        var request = URLRequest(url: url)
        request.allowsCellularAccess = allowsCellular
        let task = session.downloadTask(with: request)
        task.taskDescription = id.uuidString
        activeTasks[task.taskIdentifier] = task
        task.resume()
    }

    func cancel(ids: Set<UUID>) async {
        // A terminal delegate event can still be en route after the session stops enumerating its task,
        // whereas an already-.completed task will never emit another didCompleteWithError callback.
        let matched = activeTasks.values.filter {
            $0.taskDescription.flatMap(UUID.init(uuidString:)).map(ids.contains) == true
        }
        var liveTasks: [URLSessionTask] = []
        for task in matched {
            if task.state == .completed {
                activeTasks.removeValue(forKey: task.taskIdentifier)
            } else {
                liveTasks.append(task)
            }
        }
        guard !liveTasks.isEmpty else { return }
        await withCheckedContinuation { continuation in
            cancellationBatches[UUID()] = .init(remaining: Set(liveTasks.map(\.taskIdentifier)), continuation: continuation)
            for task in liveTasks { task.cancel() }
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                               didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                               totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let taskID = downloadTask.taskIdentifier
        let progress = min(1, max(0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        let percent = Int((progress * 100).rounded(.down))
        progressLock.lock()
        let resolvedID: UUID
        if let existing = progressByTaskID[taskID] {
            if existing.lastPercent == percent {
                progressLock.unlock()
                return
            }
            resolvedID = existing.id
            progressByTaskID[taskID] = ProgressThrottle(id: resolvedID, lastPercent: percent)
        } else {
            guard let parsed = downloadTask.taskDescription.flatMap(UUID.init(uuidString:)) else {
                progressLock.unlock()
                return
            }
            resolvedID = parsed
            progressByTaskID[taskID] = ProgressThrottle(id: parsed, lastPercent: percent)
        }
        progressLock.unlock()
        DispatchQueue.main.async { [weak self] in self?.onEvent?(.progress(resolvedID, progress)) }
    }

    nonisolated func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        DispatchQueue.main.async { [weak self] in self?.onEvent?(.waiting(id)) }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                               didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        do {
            guard let response = downloadTask.response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode) else { throw NeteaseDownloadError.invalidFile }
            try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
            let file = spool.appendingPathComponent(NeteaseDownloadStore.transferFilename(id))
            _ = try FileManager.default.replaceItemAt(file, withItemAt: location)
            DispatchQueue.main.async { [weak self] in self?.deliver(.completed(id, file)) }
        } catch {
            let message = error.localizedDescription
            DispatchQueue.main.async { [weak self] in self?.deliver(.failed(id, message, cancelled: false)) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let id = task.taskDescription.flatMap(UUID.init(uuidString:)), taskID = task.taskIdentifier
        progressLock.lock()
        progressByTaskID.removeValue(forKey: taskID)
        progressLock.unlock()
        let message = error?.localizedDescription
        let cancelled = (error as? URLError)?.code == .cancelled
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let id, let message { self.deliver(.failed(id, message, cancelled: cancelled)) }
            self.activeTasks.removeValue(forKey: taskID)
            if !self.hasRestoredTasks { self.completedBeforeRestore.insert(taskID) }
            for id in Array(self.cancellationBatches.keys) {
                self.cancellationBatches[id]?.remaining.remove(taskID)
                if self.cancellationBatches[id]?.remaining.isEmpty == true {
                    self.cancellationBatches.removeValue(forKey: id)?.continuation.resume()
                }
            }
        }
    }

    func deliver(_ event: Event) {
        switch event {
        case .completed(let id, _), .failed(let id, _, _): deliveredIDs.insert(id)
        default: break
        }
        onEvent?(event)
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingFinishedEvents = true
            guard let delivery = self.takeBackgroundDelivery() else { return }
            Task { @MainActor in await delivery() }
        }
    }

    func takeBackgroundDelivery(requiresFinishedEvents: Bool = false) -> (@MainActor () async -> Void)? {
        if requiresFinishedEvents, !pendingFinishedEvents { return nil }
        guard !Self.backgroundCompletions.isEmpty else { return nil }
        pendingFinishedEvents = false
        let ids = deliveredIDs
        deliveredIDs.removeAll()
        let completions = Self.backgroundCompletions
        Self.backgroundCompletions.removeAll()
        let finish = onFinishedEvents
        return {
            await finish?(ids)
            for completion in completions { completion() }
        }
    }
}
