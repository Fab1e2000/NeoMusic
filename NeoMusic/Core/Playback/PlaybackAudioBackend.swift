@preconcurrency import AVFoundation

final class PlaybackSwapGate: @unchecked Sendable {
    private enum State {
        case pending
        case committed
        case timedOut
    }

    private let lock = NSLock()
    private var state: State = .pending

    var isCommitted: Bool {
        lock.withLock { state == .committed }
    }

    func tryCommit() -> Bool {
        lock.withLock {
            guard state == .pending else { return false }
            state = .committed
            return true
        }
    }

    func tryTimeout() -> Bool {
        lock.withLock {
            guard state == .pending else { return false }
            state = .timedOut
            return true
        }
    }
}

struct PlaybackDeckState: Sendable {
    let deckID: ObjectIdentifier
    let itemID: UUID?
    let currentPlaybackTime: Double?
    let rate: Float
    let isReady: Bool
    let seekCount: Int
}

struct AutoMixHandoff: Equatable, Sendable {
    let startedAt: TimeInterval
    let outgoingFraction: Double
    var incomingTimeline: PlaybackTimelineAnchor
}

struct PlaybackBackendSnapshot: Sendable {
    let generation: Int
    let sequence: UInt64
    let isLoading: Bool
    let isCrossfading: Bool
    let elapsed: Double?
    let duration: Double?
    let playbackRate: Double
    let isStreamingNetwork: Bool
    let canPreloadNetwork: Bool
    let failedNextURL: URL?
    let error: String?
    let hostTimestamp: TimeInterval
    var autoMixHandoff: AutoMixHandoff? = nil
    var autoMixStatus: String? = nil
    var advancedResource: PlaybackResource? = nil
    var promotedAlreadyEnded: Bool = false
}

enum SingAlongHandoff {
    // Allow render-slice bursts, packet step rounding, and Task.sleep jitter
    // without falsely aborting healthy transitions (audible jumps are > 150ms).
    static let tolerance = 0.060
    // Preload lookahead so `ready > live` lands on a sample-accurate future `atHostTime: scheduled`
    // across 2048-frame (42.67ms) coalesced renders rather than starting behind `outgoing`.
    static let localLookahead = 0.090
    static let streamLookahead = 0.120
    // Only accept immediate unscheduled start (`ready <= live`) if lag stays inside the Haas fusion window.
    static let immediateStartLagTolerance = 0.016
    static let futureScheduleWindow = 0.250

    static func nextSeek(
        live: Double, ready: Double, attempts: Int, previousDuration: Double, duration: Double?
    ) throws -> Double? {
        if ready > live && (attempts > 0 || (ready - live) <= futureScheduleWindow) {
            return nil
        }
        if live >= ready && (live - ready) <= immediateStartLagTolerance {
            return nil
        }
        guard attempts < 2 else { throw CancellationError() }
        // Give retries enough lookahead to clear at least two 2048-frame (~42.67ms) chunks
        // so the candidate lands on a sample-accurate future `atHostTime: scheduled`.
        let margin = attempts == 0
            ? localLookahead
            : min(1.5, max(localLookahead, previousDuration * 1.5 + localLookahead))
        let target = live + margin
        if let duration, duration > 0, target + 0.25 >= duration { throw CancellationError() }
        return target
    }
}

/// Consolidates smooth output volume fades, paused output buffer holding, and warm engine standby
/// into a single mutually exclusive phase machine with epoch-guarded task cancellation.
struct OutputHoldState: Sendable {
    enum Phase: Equatable, Sendable {
        case idle
        case fadingIn(epoch: UInt64)
        case fadingOutToPause(epoch: UInt64, pausePosition: Double?)
        case holdingPausedOutput(position: Double?)
        case warmStandby
    }

    private(set) var phase: Phase = .idle
    private(set) var fadeEpoch: UInt64 = 0
    private var rampTask: Task<Void, Never>?
    private var standbyTask: Task<Void, Never>?

    var isIdle: Bool { phase == .idle }

    var isFadingOutToPause: Bool {
        if case .fadingOutToPause = phase { return true }
        return false
    }

    var isHoldingPausedOutput: Bool {
        if case .holdingPausedOutput = phase { return true }
        return false
    }

    var fadePausePosition: Double? {
        if case .fadingOutToPause(_, let position) = phase { return position }
        return nil
    }

    var heldPausePosition: Double? {
        if case .holdingPausedOutput(let position) = phase { return position }
        return nil
    }

    var reportedPausePosition: Double? {
        switch phase {
        case .fadingOutToPause(_, let position), .holdingPausedOutput(let position):
            return position
        case .idle, .fadingIn, .warmStandby:
            return nil
        }
    }

    var hasActiveTasks: Bool {
        rampTask != nil || standbyTask != nil
    }

    func matchesFadeEpoch(_ epoch: UInt64) -> Bool {
        fadeEpoch == epoch
    }

    mutating func beginFadeIn(taskFactory: (UInt64) -> Task<Void, Never>) {
        cancelTasks()
        fadeEpoch &+= 1
        let epoch = fadeEpoch
        phase = .fadingIn(epoch: epoch)
        rampTask = taskFactory(epoch)
    }

    mutating func beginFadeOutToPause(
        pausePosition: Double?,
        taskFactory: (UInt64) -> Task<Void, Never>
    ) {
        let preservedPosition: Double? = if case .fadingOutToPause(_, let existing) = phase {
            existing
        } else {
            pausePosition
        }
        cancelTasks()
        fadeEpoch &+= 1
        let epoch = fadeEpoch
        phase = .fadingOutToPause(epoch: epoch, pausePosition: preservedPosition)
        rampTask = taskFactory(epoch)
    }

    mutating func finishFadeInIfCurrent(epoch: UInt64) {
        guard case .fadingIn(let activeEpoch) = phase, activeEpoch == epoch else { return }
        rampTask = nil
        phase = .idle
    }

    mutating func enterHeldPause(position: Double?, standbyTask: Task<Void, Never>) {
        rampTask = nil
        self.standbyTask?.cancel()
        self.standbyTask = standbyTask
        phase = .holdingPausedOutput(position: position)
    }

    mutating func enterWarmStandby(standbyTask: Task<Void, Never>) {
        rampTask?.cancel()
        rampTask = nil
        self.standbyTask?.cancel()
        self.standbyTask = standbyTask
        phase = .warmStandby
    }

    mutating func clearStandbyTaskReference() {
        standbyTask = nil
    }

    mutating func completeStandbyIfActive() {
        standbyTask = nil
        if case .warmStandby = phase {
            phase = .idle
        }
    }

    @discardableResult
    mutating func releaseHeldPause() -> (wasHolding: Bool, position: Double?) {
        guard case .holdingPausedOutput(let position) = phase else {
            return (false, nil)
        }
        standbyTask?.cancel()
        standbyTask = nil
        phase = .idle
        return (true, position)
    }

    @discardableResult
    mutating func resetToIdle() -> Phase {
        let previous = phase
        cancelTasks()
        fadeEpoch &+= 1
        phase = .idle
        return previous
    }

    private mutating func cancelTasks() {
        rampTask?.cancel()
        rampTask = nil
        standbyTask?.cancel()
        standbyTask = nil
    }
}

struct AutoMixRecoveryState: Equatable, Sendable {
    let hostTime: UInt64
    let progress: Double
}

struct AutoMixPreparedState: Sendable {
    let plan: AutoMixTransitionPlan
    let access: [AutoMixFileAccess]
}

struct AutoMixActiveState: Sendable {
    let plan: AutoMixTransitionPlan
    let access: [AutoMixFileAccess]
    let startHostTime: UInt64
    var handoff: AutoMixHandoff?
    var recovery: AutoMixRecoveryState?
}

/// Consolidates AutoMix planning/arming/crossfading, standard crossfade, and Gapless arming
/// into a single mutually exclusive transition state machine so conflicting flags cannot coexist.
enum TransitionPhase: Sendable {
    case idle
    case autoMixPlanning(id: UUID, task: Task<Void, Never>)
    case autoMixReady(AutoMixPreparedState)
    case autoMixArmed(AutoMixActiveState)
    case autoMixCrossfading(AutoMixActiveState)
    case crossfading(startElapsed: Double)
    case gaplessArmed(startHostTime: UInt64, outgoingEnded: Bool)

    var isIdle: Bool {
        if case .idle = self { return true }
        return false
    }

    var isAutoMixPlanning: Bool {
        if case .autoMixPlanning = self { return true }
        return false
    }

    var isAutoMixArmed: Bool {
        if case .autoMixArmed = self { return true }
        return false
    }

    var isAutoMixCrossfading: Bool {
        if case .autoMixCrossfading = self { return true }
        return false
    }

    var isStandardCrossfading: Bool {
        if case .crossfading = self { return true }
        return false
    }

    var isCrossfading: Bool {
        switch self {
        case .autoMixCrossfading, .crossfading:
            return true
        case .idle, .autoMixPlanning, .autoMixReady, .autoMixArmed, .gaplessArmed:
            return false
        }
    }

    var hasAutoMixState: Bool {
        switch self {
        case .autoMixPlanning, .autoMixReady, .autoMixArmed, .autoMixCrossfading:
            return true
        case .idle, .crossfading, .gaplessArmed:
            return false
        }
    }

    var autoMixPlan: AutoMixTransitionPlan? {
        switch self {
        case .autoMixReady(let prepared):
            return prepared.plan
        case .autoMixArmed(let active), .autoMixCrossfading(let active):
            return active.plan
        case .idle, .autoMixPlanning, .crossfading, .gaplessArmed:
            return nil
        }
    }

    var autoMixAccess: [AutoMixFileAccess] {
        switch self {
        case .autoMixReady(let prepared):
            return prepared.access
        case .autoMixArmed(let active), .autoMixCrossfading(let active):
            return active.access
        case .idle, .autoMixPlanning, .crossfading, .gaplessArmed:
            return []
        }
    }

    var mixStartHostTime: UInt64? {
        switch self {
        case .autoMixArmed(let active), .autoMixCrossfading(let active):
            return active.startHostTime
        case .idle, .autoMixPlanning, .autoMixReady, .crossfading, .gaplessArmed:
            return nil
        }
    }

    var mixHandoff: AutoMixHandoff? {
        if case .autoMixCrossfading(let active) = self {
            return active.handoff
        }
        return nil
    }

    var autoMixRecovery: AutoMixRecoveryState? {
        if case .autoMixCrossfading(let active) = self {
            return active.recovery
        }
        return nil
    }

    var fadeStart: Double? {
        if case .crossfading(let startElapsed) = self { return startElapsed }
        return nil
    }

    var gaplessStart: UInt64? {
        if case .gaplessArmed(let startHostTime, _) = self { return startHostTime }
        return nil
    }

    var gaplessOutgoingEnded: Bool {
        if case .gaplessArmed(_, let outgoingEnded) = self { return outgoingEnded }
        return false
    }

    var isGaplessArmed: Bool {
        if case .gaplessArmed = self { return true }
        return false
    }

    func matchesPlanningID(_ id: UUID) -> Bool {
        if case .autoMixPlanning(let activeID, _) = self {
            return activeID == id
        }
        return false
    }

    mutating func beginAutoMixPlanning(id: UUID, task: Task<Void, Never>) {
        cancelPlanningIfNeeded()
        self = .autoMixPlanning(id: id, task: task)
    }

    @discardableResult
    mutating func completeAutoMixPlanning(
        id: UUID,
        plan: AutoMixTransitionPlan,
        access: [AutoMixFileAccess]
    ) -> Bool {
        guard matchesPlanningID(id) else { return false }
        self = .autoMixReady(AutoMixPreparedState(plan: plan, access: access))
        return true
    }

    @discardableResult
    mutating func failAutoMixPlanning(id: UUID) -> Bool {
        guard matchesPlanningID(id) else { return false }
        self = .idle
        return true
    }

    @discardableResult
    mutating func armAutoMix(startHostTime: UInt64) -> AutoMixTransitionPlan? {
        guard case .autoMixReady(let prepared) = self else { return nil }
        self = .autoMixArmed(AutoMixActiveState(
            plan: prepared.plan,
            access: prepared.access,
            startHostTime: startHostTime,
            handoff: nil,
            recovery: nil
        ))
        return prepared.plan
    }

    mutating func enterAutoMixCrossfading() {
        guard case .autoMixArmed(let active) = self else { return }
        self = .autoMixCrossfading(active)
    }

    mutating func recordAutoMixRecoveryIfNeeded(hostTime: UInt64, progress: Double) -> AutoMixRecoveryState? {
        guard case .autoMixCrossfading(var active) = self else { return nil }
        if active.recovery == nil {
            active.recovery = AutoMixRecoveryState(hostTime: hostTime, progress: progress)
            self = .autoMixCrossfading(active)
        }
        return active.recovery
    }

    mutating func setAutoMixHandoff(_ handoff: AutoMixHandoff?) {
        guard case .autoMixCrossfading(var active) = self else { return }
        active.handoff = handoff
        self = .autoMixCrossfading(active)
    }

    mutating func beginCrossfade(startElapsed: Double) {
        cancelPlanningIfNeeded()
        self = .crossfading(startElapsed: startElapsed)
    }

    mutating func armGapless(startHostTime: UInt64) {
        cancelPlanningIfNeeded()
        self = .gaplessArmed(startHostTime: startHostTime, outgoingEnded: false)
    }

    mutating func updateGaplessStart(_ startHostTime: UInt64) {
        guard case .gaplessArmed(_, let outgoingEnded) = self else { return }
        self = .gaplessArmed(startHostTime: startHostTime, outgoingEnded: outgoingEnded)
    }

    mutating func markGaplessOutgoingEnded() {
        guard case .gaplessArmed(let startHostTime, _) = self else { return }
        self = .gaplessArmed(startHostTime: startHostTime, outgoingEnded: true)
    }

    @discardableResult
    mutating func resetToIdle() -> TransitionPhase {
        let previous = self
        cancelPlanningIfNeeded()
        self = .idle
        return previous
    }

    @discardableResult
    mutating func resetAutoMixToIdle() -> TransitionPhase? {
        guard hasAutoMixState else { return nil }
        return resetToIdle()
    }

    private func cancelPlanningIfNeeded() {
        if case .autoMixPlanning(_, let task) = self {
            task.cancel()
        }
    }
}

/// Consolidates in-place resource/sing-along hot-replacement candidate tracking, abort reason,
/// and active 4-channel vocal-restore ramp task into one lifecycle value type.
struct DeckReplacementState: Sendable {
    enum Phase: Sendable {
        case idle
        case active(candidate: StreamingPlaybackDeck, expectedGeneration: Int, isCrossfading: Bool)
    }

    private(set) var phase: Phase = .idle
    private(set) var lastAbortReason: PlaybackAudioBackend.ReplacementAbortReason = .none
    private var vocalRestoreTask: Task<Void, Never>?

    var isIdle: Bool {
        if case .idle = phase { return true }
        return false
    }

    var isActive: Bool { !isIdle }

    var activeCandidate: StreamingPlaybackDeck? {
        if case .active(let candidate, _, _) = phase { return candidate }
        return nil
    }

    var hasActiveVocalRestore: Bool { vocalRestoreTask != nil }

    func isActiveCandidate(_ candidate: StreamingPlaybackDeck) -> Bool {
        activeCandidate === candidate
    }

    mutating func resetAbortReason() {
        lastAbortReason = .none
    }

    mutating func recordAbort(_ reason: PlaybackAudioBackend.ReplacementAbortReason) {
        lastAbortReason = reason
    }

    @discardableResult
    mutating func begin(
        candidate: StreamingPlaybackDeck,
        expectedGeneration: Int,
        isCrossfading: Bool
    ) -> StreamingPlaybackDeck? {
        let displaced = activeCandidate
        phase = .active(
            candidate: candidate,
            expectedGeneration: expectedGeneration,
            isCrossfading: isCrossfading
        )
        return displaced
    }

    @discardableResult
    mutating func commit(candidate: StreamingPlaybackDeck) -> Bool {
        guard isActiveCandidate(candidate) else { return false }
        phase = .idle
        lastAbortReason = .none
        return true
    }

    @discardableResult
    mutating func invalidate(byTransport: Bool = false) -> StreamingPlaybackDeck? {
        guard case .active(let candidate, _, _) = phase else { return nil }
        phase = .idle
        if byTransport {
            lastAbortReason = .interruptedByTransport
        }
        return candidate
    }

    mutating func startVocalRestore(_ task: Task<Void, Never>) {
        vocalRestoreTask?.cancel()
        vocalRestoreTask = task
    }

    mutating func cancelVocalRestore() {
        vocalRestoreTask?.cancel()
        vocalRestoreTask = nil
    }

    mutating func finishVocalRestore() {
        vocalRestoreTask = nil
    }

    @discardableResult
    mutating func reset() -> StreamingPlaybackDeck? {
        cancelVocalRestore()
        let displaced = activeCandidate
        phase = .idle
        lastAbortReason = .none
        return displaced
    }
}

@PlaybackAudioActor
final class PlaybackAudioBackend {
    private nonisolated let graphLock = NSLock()
    private nonisolated(unsafe) var currentGraph: SharedAudioGraph
    nonisolated var graph: SharedAudioGraph {
        graphLock.withLock { currentGraph }
    }
    private nonisolated let routeLossLock = NSLock()
    private nonisolated(unsafe) var routeLossSuppressed = false
    enum ReplacementAbortReason: Sendable {
        case none
        case interruptedByTransport
        case alignmentFailed
    }
    private var requestedStartPosition: Double = 0
    private(set) var deckReplacementState = DeckReplacementState()
    var lastReplacementAbortReason: ReplacementAbortReason { deckReplacementState.lastAbortReason }
    private var lastSeekSequence: UInt64 = 0
    private var latestVocalCommandSequence: UInt64 = 0
    private var transportPlayStateEpoch: UInt64 = 0
    private var currentVocalLevel: Float = 0.4
    private(set) var player: StreamingPlaybackDeck!
    var incoming: StreamingPlaybackDeck!
    var preparedResource: PlaybackResource?
    private var lastCanPreloadNetwork = false
    private var requestedCrossfadeEnabled = false
    var crossfadeEnabled = false
    var crossfadeDuration: Double = LocalPlaybackEngine.defaultCrossfadeDuration
    var threshold: AutoMixThreshold = .standard
    var currentResource: PlaybackResource?
    var transitionPhase: TransitionPhase = .idle
    var autoMixStatus: String?
    struct AnalysisInput: Sendable {
        let id: String
        let url: URL
        var lease: AutoMixFileLease? = nil
    }

    let makePlan: @Sendable (AnalysisInput, AnalysisInput, AutoMixThreshold) async throws -> AutoMixTransitionPlan
    var transition: AutoMixTransitionPlan? { transitionPhase.autoMixPlan }
    var mixStartHostTime: UInt64? { transitionPhase.mixStartHostTime }
    var mixHandoff: AutoMixHandoff? { transitionPhase.mixHandoff }
    var fadeStart: Double? { transitionPhase.fadeStart }
    var isCrossfading: Bool { transitionPhase.isCrossfading }
    var gaplessStart: UInt64? { transitionPhase.gaplessStart }
    var gaplessOutgoingEnded: Bool { transitionPhase.gaplessOutgoingEnded }
    var isGaplessArmed: Bool { transitionPhase.isGaplessArmed }
    var isPlaying = false
    private var generation = 0
    private var automaticPredecessor: Int?
    private var replacementPredecessor: Int?
    private var latestSequence: UInt64 = 0
    var lastAnchorElapsed: Double = 0
    private var lastAnchorTimestamp: TimeInterval = 0
    private var lastAnchorRate: Double = 0
    private var lastHandoffIncomingTimeline: PlaybackTimelineAnchor?
    private var monitorTask: Task<Void, Never>?
    private(set) var outputHoldState = OutputHoldState() {
        didSet {
            if oldValue.isHoldingPausedOutput != outputHoldState.isHoldingPausedOutput {
                player?.setOutputHeld(outputHoldState.isHoldingPausedOutput)
            }
        }
    }
    var isHoldingPausedOutput: Bool { outputHoldState.isHoldingPausedOutput }
    var heldPausePosition: Double? { outputHoldState.heldPausePosition }
    private var engineConfigurationObserver: NSObjectProtocol?

    private static let transportFadeDuration: TimeInterval = 0.020
    private static let transportFadeSteps = 5
    private static let pauseSilenceFlushDuration: TimeInterval = 0.014
    private static let coldEngineFadeInLeadDuration: TimeInterval = 0.008
    private static let warmEngineStandbyDuration: TimeInterval = 3.0
    private static let singAlongCrossfadeDuration: TimeInterval = 0.18
    private static let singAlongCrossfadeSteps = 8
    private static let singAlongOutgoingDrainDuration: TimeInterval = 0.095
    private static let singAlongVocalRestoreDuration: TimeInterval = 0.18
    private static let singAlongVocalRestoreSteps = 18

    var onSnapshot: (@Sendable (PlaybackBackendSnapshot) -> Void)?
    var onAdvanced: (@Sendable (Int, Int, PlaybackBackendSnapshot) -> Void)?
    var onFinished: (@Sendable (Int, PlaybackBackendSnapshot) -> Void)?

    nonisolated init(graph: SharedAudioGraph = SharedAudioGraph(),
                     makePlan override: (@Sendable (String, URL, String, URL, AutoMixThreshold) async throws -> AutoMixTransitionPlan)? = nil) {
        self.currentGraph = graph
        self.makePlan = { outgoing, incoming, threshold in
            if let override { return try await override(outgoing.id, outgoing.url, incoming.id, incoming.url, threshold) }
            async let a = AutoMixAnalysisCache.shared.song(id: outgoing.id, url: outgoing.url, lease: outgoing.lease)
            async let b = AutoMixAnalysisCache.shared.song(id: incoming.id, url: incoming.url, lease: incoming.lease)
            let (outgoingSong, incomingSong) = try await (a, b)
            try Task.checkCancellation()
            return try AutoMixTransitionPlanner.plan(
                from: outgoingSong,
                to: incomingSong,
                threshold: threshold,
                outgoingID: outgoing.id,
                incomingID: incoming.id
            )
        }
    }

    func bootstrap(
        onSnapshot: @escaping @Sendable (PlaybackBackendSnapshot) -> Void,
        onAdvanced: @escaping @Sendable (Int, Int, PlaybackBackendSnapshot) -> Void,
        onFinished: @escaping @Sendable (Int, PlaybackBackendSnapshot) -> Void
    ) {
        self.onSnapshot = onSnapshot
        self.onAdvanced = onAdvanced
        self.onFinished = onFinished
        self.player = StreamingPlaybackDeck(graph: graph)
        self.incoming = StreamingPlaybackDeck(graph: graph)
        bindPlayer()
        observeEngineConfigurationChanges()
    }

    private func replaceGraph(_ newGraph: SharedAudioGraph) {
        graphLock.withLock { currentGraph = newGraph }
    }

    private nonisolated var isRouteLossSuppressed: Bool {
        routeLossLock.withLock { routeLossSuppressed }
    }

    private nonisolated func setRouteLossSuppressed(_ suppressed: Bool) {
        routeLossLock.withLock { routeLossSuppressed = suppressed }
    }

    nonisolated func suppressPlaybackForUnavailableRoute() {
        setRouteLossSuppressed(true)
        Task { @PlaybackAudioActor [weak self] in
            self?.pauseImmediatelyForRouteLoss()
        }
    }

    private func pauseImmediatelyForRouteLoss() {
        guard isRouteLossSuppressed else { return }
        pauseForRouteLossInternal()
    }

    private var canAccessMasterVolume: Bool {
        if graph.engine.isRunning { return true }
        if let player, player.itemID != nil, (player.localNode != nil || !player.isLoading) {
            return true
        }
        if let incoming, incoming.itemID != nil, (incoming.localNode != nil || !incoming.isLoading) {
            return true
        }
        return false
    }

    private func cancelOutputFadeAndStandby(restoreVolume: Bool) {
        outputHoldState.resetToIdle()
        if restoreVolume {
            graph.outputVolume = 1
            if canAccessMasterVolume {
                graph.masterVolume = 1
            }
        }
    }

    private func releaseHeldPause(pausePlayer: Bool, flushOutput: Bool) {
        let released = outputHoldState.releaseHeldPause()
        guard released.wasHolding else { return }
        if pausePlayer {
            player?.pause(at: released.position)
            incoming?.pause()
        }
        if flushOutput {
            graph.stopOutput()
        }
        graph.outputVolume = 1
    }

    private func flushPendingPauseIfNeeded() {
        switch outputHoldState.phase {
        case .holdingPausedOutput:
            if !isPlaying {
                releaseHeldPause(pausePlayer: true, flushOutput: true)
            }
            return
        case .fadingOutToPause(_, let pausePosition):
            outputHoldState.resetToIdle()
            if canAccessMasterVolume {
                graph.masterVolume = 0
                graph.outputVolume = 0
            }
            player?.pause(at: pausePosition)
            incoming?.pause()
            graph.stopOutput()
            if mixStartHostTime != nil {
                cancelFade()
                discardAutoMix()
                prepareAutoMix()
            }
            if !isPlaying {
                if graph.engine.isRunning {
                    scheduleStandbyEnginePause()
                } else {
                    graph.outputVolume = 1
                    if canAccessMasterVolume {
                        graph.masterVolume = 1
                    }
                }
            }
        case .idle, .fadingIn, .warmStandby:
            return
        }
    }

    private func startFadeIn(afterInitialDelay initialDelay: TimeInterval) {
        guard canAccessMasterVolume else {
            outputHoldState.resetToIdle()
            return
        }
        let useOutputVolume = graph.engine.isInManualRenderingMode
        let startVolume = useOutputVolume ? graph.outputVolume : graph.masterVolume
        if startVolume >= 0.999 {
            outputHoldState.resetToIdle()
            if useOutputVolume {
                graph.outputVolume = 1
            } else {
                graph.masterVolume = 1
            }
            return
        }
        let steps = Self.transportFadeSteps
        let stepInterval = Self.transportFadeDuration / Double(steps)
        outputHoldState.beginFadeIn { fadeEpoch in
            Task { @PlaybackAudioActor [weak self] in
                if initialDelay > 0 {
                    try? await Task.sleep(for: .seconds(initialDelay))
                }
                for step in 1...steps {
                    guard !Task.isCancelled, let self, self.isPlaying,
                          self.outputHoldState.matchesFadeEpoch(fadeEpoch),
                          self.canAccessMasterVolume else { return }
                    let progress = Float(step) / Float(steps)
                    let eased = progress * progress * (3 - 2 * progress)
                    let value = startVolume + (1 - startVolume) * eased
                    if useOutputVolume {
                        self.graph.outputVolume = value
                    } else {
                        self.graph.masterVolume = value
                    }
                    if step < steps {
                        try? await Task.sleep(for: .seconds(stepInterval))
                    }
                }
                guard !Task.isCancelled, let self, self.isPlaying,
                      self.outputHoldState.matchesFadeEpoch(fadeEpoch),
                      self.canAccessMasterVolume else { return }
                if useOutputVolume {
                    self.graph.outputVolume = 1
                } else {
                    self.graph.masterVolume = 1
                }
                self.outputHoldState.finishFadeInIfCurrent(epoch: fadeEpoch)
            }
        }
    }

    private func makeStandbyEnginePauseTask() -> Task<Void, Never> {
        Task { @PlaybackAudioActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.warmEngineStandbyDuration))
            guard !Task.isCancelled, let self, !self.isPlaying, !self.outputHoldState.isFadingOutToPause else { return }
            self.outputHoldState.clearStandbyTaskReference()
            if self.outputHoldState.isHoldingPausedOutput {
                self.releaseHeldPause(pausePlayer: true, flushOutput: false)
            } else {
                self.outputHoldState.completeStandbyIfActive()
            }
            if self.graph.engine.isRunning {
                self.graph.pause()
                self.graph.masterVolume = 1
                self.graph.outputVolume = 1
            } else {
                self.graph.outputVolume = 1
                if self.canAccessMasterVolume {
                    self.graph.masterVolume = 1
                }
            }
        }
    }

    private func scheduleStandbyEnginePause() {
        outputHoldState.enterWarmStandby(standbyTask: makeStandbyEnginePauseTask())
    }

    private func pauseForRouteLossInternal() {
        transportPlayStateEpoch &+= 1
        invalidateReplacement()
        let explicitPausePosition = outputHoldState.reportedPausePosition
        cancelOutputFadeAndStandby(restoreVolume: true)
        let wasActive = isPlaying || graph.engine.isRunning || (player?.rate ?? 0) > 0
        isPlaying = false
        if mixStartHostTime != nil {
            cancelFade()
            discardAutoMix()
            prepareAutoMix()
        }
        cancelGapless()
        player?.pause(at: explicitPausePosition)
        incoming?.pause()
        graph.pause()
        stopMonitor()
        if wasActive, player != nil {
            emitSnapshot(force: true)
        }
    }

    private func observeEngineConfigurationChanges() {
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
            self.engineConfigurationObserver = nil
        }
        graph.spatialOutput.recoveryStartedHandler = nil
        engineConfigurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: graph.engine, queue: nil
        ) { [weak self] _ in
            Task { @PlaybackAudioActor [weak self] in self?.recoverAfterConfigurationChange() }
        }
        graph.spatialOutput.recoveryStartedHandler = { [weak self] in
            Task { @PlaybackAudioActor [weak self] in
                guard let self else { return }
                let awaiting = self.graph.spatialOutput.isAwaitingPostRecoveryAdvance
                let pos = self.player?.currentPlaybackTime ?? -1
                AppLogger.playback.notice("spatial.recover.emit playing=\(self.isPlaying) awaiting=\(awaiting) position=\(pos)")
                guard self.isPlaying else { return }
                self.emitSnapshot(force: true)
            }
        }
    }

    private func recoverAfterConfigurationChange() {
        flushPendingPauseIfNeeded()
        cancelOutputFadeAndStandby(restoreVolume: true)
        if isRouteLossSuppressed {
            pauseForRouteLossInternal()
        } else {
            invalidateReplacement(byTransport: true)
        }
        guard player != nil, player.itemID != nil else { return }
        let beforePos = player.currentPlaybackTime ?? -1
        let enginePos = player.enginePlaybackTime ?? -1
        let leadBeforeMs = graph.bufferedLeadSeconds * 1000
        let isLocal = player.localNode != nil
        cancelFade()
        cancelGapless()
        discardAutoMix()
        graph.invalidateClockGeneration()
        graph.invalidateOutputTap()
        graph.rebuildAutoMixForHardwareSampleRateChangeIfNeeded()
        player.recoverAfterConfigurationChange()
        if incoming.itemID != nil {
            incoming.recoverAfterConfigurationChange()
        }
        let afterPos = player.currentPlaybackTime ?? -1
        let leadAfterMs = graph.bufferedLeadSeconds * 1000
        AppLogger.playback.notice("route.config_change local=\(isLocal) playing=\(self.isPlaying) before=\(beforePos) after=\(afterPos) engine=\(enginePos) lead_ms=\(leadAfterMs) raw=\(leadBeforeMs)")
        prepareAutoMix()
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    private func rebuildClearedGraph() {
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
            self.engineConfigurationObserver = nil
        }
        graph.stop()
        graph.spatialOutput.recoveryStartedHandler = nil

        let rebuiltGraph = graph.makeRebuiltGraph(autoMixEnabled: graph.autoMixEnabled)
        replaceGraph(rebuiltGraph)

        self.player = StreamingPlaybackDeck(graph: graph)
        self.incoming = StreamingPlaybackDeck(graph: graph)
        bindPlayer()
        observeEngineConfigurationChanges()
    }

    func rebuildAfterMediaServicesReset(sequence: UInt64) {
        transportPlayStateEpoch &+= 1
        deckReplacementState.cancelVocalRestore()
        invalidateReplacement()
        let heldPausePosition = outputHoldState.reportedPausePosition
        cancelOutputFadeAndStandby(restoreVolume: false)
        latestSequence = max(latestSequence, sequence)
        setRouteLossSuppressed(false)
        let savedResource = currentResource
        let savedPrepared = preparedResource
        let rawPosition = heldPausePosition ?? player?.currentPlaybackTime ?? requestedStartPosition
        let savedPosition = rawPosition.isFinite ? max(0, rawPosition) : 0
        lastHandoffIncomingTimeline = nil

        isPlaying = false
        stopMonitor()
        if player != nil {
            cancelFade()
            cancelGapless()
            discardAutoMix()
            transitionPhase.resetToIdle()
            player.clear()
            incoming.clear()
        } else {
            transitionPhase.resetToIdle()
        }
        rebuildClearedGraph()

        if let savedResource {
            currentResource = savedResource
            requestedStartPosition = savedPosition
            player.load(url: savedResource.url, position: savedPosition, channelMix: savedResource.channelMix, streamCache: savedResource.streamCache)
            if savedResource.isSingAlong {
                player.setVocalLevel(currentVocalLevel)
            }
            prepareNextInternal(savedPrepared)
        } else {
            currentResource = nil
            preparedResource = nil
            requestedStartPosition = 0
        }
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    private func bindPlayer() {
        let observed = player
        player.onChange = { [weak self, weak observed] in
            guard let self, self.player === observed else { return }
            if self.isGaplessArmed, self.player.isLoading {
                self.cancelGapless()
            }
            if self.isPlaying, self.player.error != nil, !self.transitionPhase.isAutoMixCrossfading {
                self.transportPlayStateEpoch &+= 1
                self.cancelOutputFadeAndStandby(restoreVolume: true)
                self.isPlaying = false
                self.player.pause()
                self.incoming.pause()
                self.graph.pause()
                self.stopMonitor()
            }
            self.emitSnapshot(force: true)
            self.updateMonitorSchedule()
        }
        player.onEnded = { [weak self, weak observed] in
            guard let self, self.player === observed, self.isPlaying else { return }
            self.handleOutgoingPlaybackEnded()
        }
    }

    private func handleOutgoingPlaybackEnded() {
        guard isPlaying else { return }
        if transitionPhase.isAutoMixCrossfading, player.localNode == nil {
            return
        }
        if (isCrossfading || preparedResource?.isValid == true), incoming.itemID != nil, incoming.error == nil {
            if let armedStart = transitionPhase.gaplessStart {
                var effectiveStart = armedStart
                if player.localNode == nil, incoming.localNode == nil,
                   let refined = gaplessLatencyAdjustedEndHostTime() {
                    transitionPhase.updateGaplessStart(refined)
                    incoming.updateScheduledHostTime(refined)
                    effectiveStart = refined
                }
                let now = graph.lastRenderHostTime ?? mach_absolute_time()
                let tailMargin = AVAudioTime.hostTime(forSeconds: 0.08 + (player.effects?.latency ?? 0))
                if now < effectiveStart &+ tailMargin {
                    transitionPhase.markGaplessOutgoingEnded()
                    updateMonitorSchedule()
                    return
                }
            } else if !isCrossfading {
                incoming.play()
            }
            finishAutomaticHandoff()
        } else {
            stopPlaybackForCompletion()
            let snapshot = makeSnapshot()
            onFinished?(generation, snapshot)
        }
    }

    private func stopPlaybackForCompletion() {
        transportPlayStateEpoch &+= 1
        invalidateReplacement()
        cancelOutputFadeAndStandby(restoreVolume: true)
        isPlaying = false
        cancelGapless()
        player.pause()
        incoming.pause()
        graph.pause(drainTail: true)
        stopMonitor()
    }

    func finishAutomaticHandoff() {
        guard isPlaying else { return }
        let previous = generation
        automaticPredecessor = previous
        replacementPredecessor = nil
        generation += 1
        let promoted = preparedResource
        let handoff = promoteIncomingInternal()
        let promotedAlreadyEnded = isPlaying && player.hasFinishedPlayback
        if promotedAlreadyEnded {
            stopPlaybackForCompletion()
        }
        onAdvanced?(
            previous,
            generation,
            makeSnapshot(
                autoMixHandoff: handoff,
                advancedResource: promoted,
                promotedAlreadyEnded: promotedAlreadyEnded
            )
        )
    }

    private func acceptsTransport(generation: Int, sequence: UInt64) -> Bool {
        sequence >= latestSequence
            && (generation == self.generation
                || generation == automaticPredecessor
                || generation == replacementPredecessor)
    }

    func load(url: URL, nextURL: URL?, songID: String? = nil, nextSongID: String? = nil, position: Double, generation: Int, sequence: UInt64) {
        load(resource: PlaybackResource(url: url, songID: songID),
             next: nextURL.map { PlaybackResource(url: $0, songID: nextSongID) },
             position: position, generation: generation, sequence: sequence)
    }

    func load(resource: PlaybackResource, next: PlaybackResource?, position: Double, generation: Int, sequence: UInt64) {
        guard generation >= self.generation else { return }
        self.generation = generation
        lastSeekSequence = 0
        self.latestSequence = sequence
        stopInternal(resetGeneration: false)
        setRouteLossSuppressed(false)
        currentResource = resource
        requestedStartPosition = max(0, position)
        if case .fourChannelSingAlong(let initialLevel) = resource.channelMix {
            currentVocalLevel = initialLevel.isFinite ? min(max(initialLevel, 0), 1) : currentVocalLevel
        }
        player.load(url: resource.url, position: requestedStartPosition, channelMix: resource.channelMix, streamCache: resource.streamCache)
        if resource.isSingAlong {
            player.setVocalLevel(currentVocalLevel)
        }
        prepareNextInternal(next)
        emitSnapshot(force: true)
    }

    func prepareNext(resource: PlaybackResource?, generation: Int, sequence: UInt64) {
        guard generation == self.generation else { return }
        latestSequence = max(latestSequence, sequence)
        prepareNextInternal(resource)
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    private func prepareNextInternal(_ resource: PlaybackResource?) {
        if outputHoldState.isFadingOutToPause && (mixStartHostTime != nil || isCrossfading) {
            flushPendingPauseIfNeeded()
        }
        // The old deck is being discarded. Rewinding it would schedule
        // another segment immediately before tearing down the node.
        incoming.volume = 0
        if !deckReplacementState.isActive { player.volume = 1 }
        discardAutoMix()
        transitionPhase.resetToIdle()
        preparedResource = resource
        if let url = resource?.url, !url.isFileURL || FileManager.default.fileExists(atPath: url.path) {
            incoming.onChange = { [weak self] in
                guard let self, self.incoming.error != nil else { return }
                if !self.deckReplacementState.isActive { self.player.volume = 1 }
                self.incoming.volume = 0
                self.discardAutoMix()
                self.transitionPhase.resetToIdle()
                self.emitSnapshot(force: true)
            }
            // load clears the previous deck before starting preparation.
            let mix = resource?.channelMix ?? .standard
            incoming.load(url: url, channelMix: mix, streamCache: resource?.streamCache)
            if resource?.isSingAlong == true {
                incoming.setVocalLevel(currentVocalLevel)
            }
        } else {
            incoming.clear()
        }
        prepareAutoMix()
    }

    func setCrossfadeEnabled(_ enabled: Bool, sequence: UInt64) {
        latestSequence = max(latestSequence, sequence)
        requestedCrossfadeEnabled = enabled
        crossfadeEnabled = graph.autoMixEnabled ? false : enabled
        if graph.autoMixEnabled || mixStartHostTime != nil { return }
        if !enabled {
            if outputHoldState.isFadingOutToPause && isCrossfading {
                flushPendingPauseIfNeeded()
            }
            cancelFade()
        } else if isGaplessArmed {
            // An imminent gapless handoff (<1.5s from track end) is already scheduled or waiting
            // for tail promotion; never cancel it and leave an exhausted outgoing deck stranded.
            if gaplessOutgoingEnded || player.hasFinishedPlayback {
                finishAutomaticHandoff()
            }
            updateMonitorSchedule()
            emitSnapshot(force: true)
            return
        }
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    func setCrossfadeDuration(_ duration: Double, sequence: UInt64) {
        latestSequence = max(latestSequence, sequence)
        crossfadeDuration = LocalPlaybackEngine.clampedCrossfadeDuration(duration)
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    func setSingAlongVocalLevel(_ level: Float, vocalSequence: UInt64? = nil) {
        if let vocalSequence {
            guard vocalSequence >= latestVocalCommandSequence else { return }
            latestVocalCommandSequence = vocalSequence
        }
        deckReplacementState.cancelVocalRestore()
        let clamped = level.isFinite ? min(max(level, 0), 1) : 1.0
        currentVocalLevel = clamped
        player?.setVocalLevel(clamped)
        incoming?.setVocalLevel(clamped)
        deckReplacementState.activeCandidate?.setVocalLevel(clamped)
    }

    func restoreFullVocalOnActiveStream(vocalSequence: UInt64? = nil) {
        if let vocalSequence {
            guard vocalSequence >= latestVocalCommandSequence else { return }
            latestVocalCommandSequence = vocalSequence
        }
        deckReplacementState.cancelVocalRestore()
        guard let targetDeck = player, currentResource?.isSingAlong == true else {
            player?.setVocalLevel(1.0)
            return
        }
        let startLevel = currentVocalLevel
        let steps = Self.singAlongVocalRestoreSteps
        let stepInterval = Self.singAlongVocalRestoreDuration / Double(steps)
        // Ramp the active 4ch deck back to full vocal smoothly without overwriting remembered currentVocalLevel.
        let restoreTask = Task { @PlaybackAudioActor [weak self, weak targetDeck] in
            for step in 1...steps {
                do {
                    try await Task.sleep(for: .seconds(stepInterval))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self, let targetDeck, self.player === targetDeck,
                      self.currentResource?.isSingAlong == true else { return }
                let p = Float(step) / Float(steps)
                let eased = p * p * (3 - 2 * p)
                targetDeck.setVocalLevel(startLevel + (1.0 - startLevel) * eased)
            }
            guard !Task.isCancelled, let self, let targetDeck, self.player === targetDeck,
                  self.currentResource?.isSingAlong == true else { return }
            targetDeck.setVocalLevel(1.0)
            self.deckReplacementState.finishVocalRestore()
        }
        deckReplacementState.startVocalRestore(restoreTask)
    }

    func play(generation: Int, sequence: UInt64) {
        guard acceptsTransport(generation: generation, sequence: sequence) else { return }
        transportPlayStateEpoch &+= 1
        latestSequence = max(latestSequence, sequence)
        setRouteLossSuppressed(false)
        guard player.itemID != nil, player.error == nil else {
            emitSnapshot(force: true)
            return
        }
        let engineWasRunning = graph.engine.isRunning
        let previousHoldPhase = outputHoldState.resetToIdle()

        isPlaying = true
        switch previousHoldPhase {
        case .fadingOutToPause:
            if isCrossfading { incoming.play() }
            startFadeIn(afterInitialDelay: 0)
        case .holdingPausedOutput(let heldFallbackPosition):
            if graph.resumeHoldingBuffer() {
                startFadeIn(afterInitialDelay: 0)
            } else {
                graph.outputVolume = 1
                player.pause(at: heldFallbackPosition)
                player.play()
                if isCrossfading { incoming.play() }
                startFadeIn(afterInitialDelay: engineWasRunning ? 0 : Self.coldEngineFadeInLeadDuration)
            }
        case .idle, .fadingIn, .warmStandby:
            if !player.isLoading || player.localNode != nil || engineWasRunning {
                if graph.engine.isInManualRenderingMode {
                    graph.masterVolume = 1
                    if !engineWasRunning || graph.outputVolume >= 0.999 {
                        graph.outputVolume = 1
                    }
                } else {
                    graph.masterVolume = 0
                }
                player.play()
                if isCrossfading { incoming.play() }
                startFadeIn(afterInitialDelay: engineWasRunning ? 0 : Self.coldEngineFadeInLeadDuration)
            } else {
                graph.outputVolume = 1
                if canAccessMasterVolume { graph.masterVolume = 1 }
                player.play()
                if isCrossfading { incoming.play() }
            }
        }
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    func pause(generation: Int, sequence: UInt64, immediate: Bool = false) {
        guard acceptsTransport(generation: generation, sequence: sequence) else { return }
        transportPlayStateEpoch &+= 1
        latestSequence = max(latestSequence, sequence)
        invalidateReplacement(byTransport: true)
        let shouldSmoothFade = !immediate
            && graph.engine.isRunning
            && (isPlaying || outputHoldState.isFadingOutToPause)
            && graph.masterVolume > 0.001
        isPlaying = false
        cancelGapless()
        stopMonitor()

        guard shouldSmoothFade else {
            releaseHeldPause(pausePlayer: true, flushOutput: true)
            player.pause()
            incoming.pause()
            if mixStartHostTime != nil {
                cancelFade()
                discardAutoMix()
                prepareAutoMix()
            }
            graph.pause()
            cancelOutputFadeAndStandby(restoreVolume: true)
            emitSnapshot(force: true)
            return
        }

        if mixStartHostTime != nil {
            transitionPhase.setAutoMixHandoff(nil)
        }
        let initialPausePosition = player.currentPlaybackTime
        let useOutputVolume = graph.engine.isInManualRenderingMode
        let canHoldPausedBuffer = useOutputVolume && !isCrossfading && mixStartHostTime == nil
        let startVolume = useOutputVolume ? graph.outputVolume : graph.masterVolume
        let steps = Self.transportFadeSteps
        let stepInterval = Self.transportFadeDuration / Double(steps)
        let pauseGeneration = self.generation

        outputHoldState.beginFadeOutToPause(pausePosition: initialPausePosition) { fadeEpoch in
            Task { @PlaybackAudioActor [weak self] in
                for step in 1...steps {
                    guard !Task.isCancelled, let self,
                          !self.isPlaying,
                          self.generation == pauseGeneration,
                          self.outputHoldState.matchesFadeEpoch(fadeEpoch) else { return }
                    let progress = Float(step) / Float(steps)
                    let eased = progress * progress * (3 - 2 * progress)
                    let value = startVolume * (1 - eased)
                    if useOutputVolume {
                        self.graph.outputVolume = value
                    } else {
                        self.graph.masterVolume = value
                    }
                    try? await Task.sleep(for: .seconds(stepInterval))
                }
                guard !Task.isCancelled, let self,
                      !self.isPlaying,
                      self.generation == pauseGeneration,
                      self.outputHoldState.matchesFadeEpoch(fadeEpoch) else { return }
                if useOutputVolume {
                    self.graph.outputVolume = 0
                } else {
                    self.graph.masterVolume = 0
                }
                try? await Task.sleep(for: .seconds(Self.pauseSilenceFlushDuration))
                guard !Task.isCancelled,
                      !self.isPlaying,
                      self.generation == pauseGeneration,
                      self.outputHoldState.matchesFadeEpoch(fadeEpoch) else { return }
                let capturedPausePosition = self.outputHoldState.fadePausePosition
                if canHoldPausedBuffer {
                    let heldPos = self.player.currentPlaybackTime ?? capturedPausePosition
                    if self.graph.pauseHoldingBuffer() {
                        self.outputHoldState.enterHeldPause(position: heldPos, standbyTask: self.makeStandbyEnginePauseTask())
                        self.emitSnapshot(force: true)
                        return
                    }
                }
                self.outputHoldState.resetToIdle()
                self.player.pause(at: capturedPausePosition)
                self.incoming.pause()
                self.graph.stopOutput()
                if self.mixStartHostTime != nil {
                    self.cancelFade()
                    self.discardAutoMix()
                    self.prepareAutoMix()
                }
                self.scheduleStandbyEnginePause()
                self.emitSnapshot(force: true)
            }
        }
        emitSnapshot(force: true)
    }

    func seek(to seconds: Double, generation: Int, sequence: UInt64) {
        guard acceptsTransport(generation: generation, sequence: sequence) else { return }
        latestSequence = max(latestSequence, sequence)
        // A seek for the outgoing track still advances the snapshot sequence after automatic handoff.
        // During sing-along swap callback handoff, apply a raced seek directly to the newly swapped deck.
        guard generation == self.generation || generation == replacementPredecessor else { return }
        guard player.itemID != nil, player.error == nil else {
            emitSnapshot(force: true)
            return
        }
        lastSeekSequence = sequence
        invalidateReplacement(byTransport: true)
        releaseHeldPause(pausePlayer: !isPlaying, flushOutput: false)
        flushPendingPauseIfNeeded()
        cancelFade()
        cancelGapless()
        discardAutoMix()
        requestedStartPosition = max(0, seconds)
        // Discard the old queue before rescheduling. The deck primes only when ready.
        graph.stopOutput()
        player.seek(to: requestedStartPosition)
        prepareAutoMix()
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    func stop(generation: Int, sequence: UInt64) {
        guard generation >= self.generation else { return }
        self.generation = generation
        latestSequence = sequence
        stopInternal(resetGeneration: false)
    }

    private func stopInternal(resetGeneration: Bool) {
        transportPlayStateEpoch &+= 1
        if let displaced = deckReplacementState.reset() {
            player.volume = 1
            displaced.clear()
        }
        cancelOutputFadeAndStandby(restoreVolume: true)
        if resetGeneration { generation += 1 }
        automaticPredecessor = nil
        replacementPredecessor = nil
        setRouteLossSuppressed(false)
        isPlaying = false
        stopMonitor()
        discardAutoMix()
        transitionPhase.resetToIdle()
        currentResource = nil
        requestedStartPosition = 0
        // clear stops the nodes. Pausing first would publish an intermediate
        // position from the outgoing item under the new generation.
        let hadItem = player.itemID != nil || incoming.itemID != nil
        // A route change can leave an audio unit unusable across engine.stop/reset.
        // Replace both decks only after transport has stopped, before the existing retry.
        let uninitialized = (player.error as NSError?)?.code == Int(kAudioUnitErr_Uninitialized)
        player.clear()
        incoming.clear()
        if uninitialized && !resetGeneration {
            AppLogger.playback.notice("playback.graph.rebuild reason=uninitialized_audio_unit")
            rebuildClearedGraph()
        } else if hadItem || graph.engine.isRunning {
            graph.stop()
        }
        preparedResource = nil
    }

    func shutdown() {
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
            self.engineConfigurationObserver = nil
        }
        stopInternal(resetGeneration: true)
        graph.spatialOutput.recoveryStartedHandler = nil
        onSnapshot = nil
        onAdvanced = nil
        onFinished = nil
    }

    func advancePrepared(expectedGeneration: Int, nextGeneration: Int, shouldContinuePlaying: Bool, sequence: UInt64) -> Bool {
        guard expectedGeneration == self.generation,
              incoming.itemID != nil, incoming.error == nil,
              let url = preparedResource?.url,
              !url.isFileURL || FileManager.default.fileExists(atPath: url.path) else {
            return false
        }
        flushPendingPauseIfNeeded()
        transportPlayStateEpoch &+= 1
        automaticPredecessor = nil
        replacementPredecessor = nil
        self.generation = nextGeneration
        latestSequence = sequence
        cancelFade()
        cancelGapless()
        discardAutoMix()
        graph.stopOutput()
        promoteIncomingInternal()
        if shouldContinuePlaying && player.error == nil {
            let engineWasRunning = graph.engine.isRunning
            cancelOutputFadeAndStandby(restoreVolume: false)
            setRouteLossSuppressed(false)
            isPlaying = true
            if !player.isLoading || player.localNode != nil || engineWasRunning {
                graph.masterVolume = graph.engine.isInManualRenderingMode ? 1 : 0
                player.play()
                startFadeIn(afterInitialDelay: engineWasRunning ? 0 : Self.coldEngineFadeInLeadDuration)
            } else {
                player.play()
            }
        } else {
            isPlaying = false
            if graph.engine.isRunning {
                graph.masterVolume = 0
                scheduleStandbyEnginePause()
            } else {
                cancelOutputFadeAndStandby(restoreVolume: true)
            }
        }
        updateMonitorSchedule()
        emitSnapshot(force: true)
        return true
    }

    private func invalidateReplacement(byTransport: Bool = false) {
        guard let candidate = deckReplacementState.invalidate(byTransport: byTransport) else { return }
        player.volume = 1
        candidate.clear()
    }

    func replaceResource(
        resource: PlaybackResource,
        expectedGeneration: Int,
        nextGeneration: Int,
        sequence: UInt64,
        fallbackElapsed: Double,
        fadesTransition: Bool = false,
        swapGate: PlaybackSwapGate? = nil,
        onSwapped: @escaping @MainActor @Sendable (Double) -> Bool
    ) async throws -> PlaybackBackendSnapshot {
        deckReplacementState.resetAbortReason()
        try Task.checkCancellation()
        guard generation == expectedGeneration, !player.hasFinishedPlayback else { throw CancellationError() }
        guard sequence >= lastSeekSequence else {
            deckReplacementState.recordAbort(.interruptedByTransport)
            throw CancellationError()
        }
        invalidateReplacement()
        flushPendingPauseIfNeeded()
        cancelFade()
        cancelGapless()
        discardAutoMix()
        let shouldCrossfade = fadesTransition && isPlaying && graph.engine.isRunning && !player.isLoading
        let initialNative = shouldCrossfade ? player.enginePlaybackTime : player.currentPlaybackTime
        let initialFallback = shouldCrossfade ? (fallbackElapsed + graph.bufferedLeadSeconds) : fallbackElapsed
        let basePosition = max(0, (!isPlaying && initialNative.map { abs($0 - fallbackElapsed) < 0.05 } == true)
            ? fallbackElapsed : (initialNative ?? initialFallback))
        let lookahead: Double
        if shouldCrossfade {
            let desired = (resource.url.isFileURL && !resource.isSingAlong)
                ? SingAlongHandoff.localLookahead
                : SingAlongHandoff.streamLookahead
            if let duration = player.playbackDuration, duration.isFinite, duration > 0 {
                lookahead = (basePosition + desired + 0.30 < duration) ? desired : 0
            } else {
                lookahead = desired
            }
        } else {
            lookahead = 0
        }
        let initialPosition = basePosition + lookahead
        let outgoing = player!
        let candidate = StreamingPlaybackDeck(graph: graph)
        if let displaced = deckReplacementState.begin(
            candidate: candidate,
            expectedGeneration: expectedGeneration,
            isCrossfading: shouldCrossfade
        ) {
            displaced.clear()
        }
        defer {
            if deckReplacementState.isActiveCandidate(candidate) {
                invalidateReplacement()
                prepareAutoMix()
                if player === outgoing, generation == expectedGeneration {
                    updateMonitorSchedule()
                    emitSnapshot(force: true)
                }
            }
        }
        @PlaybackAudioActor func validateCandidate() throws {
            guard generation == expectedGeneration, player === outgoing, !Task.isCancelled else {
                throw CancellationError()
            }
            if !deckReplacementState.isActiveCandidate(candidate) {
                throw CancellationError()
            }
            if shouldCrossfade && !isPlaying {
                deckReplacementState.recordAbort(.interruptedByTransport)
                throw CancellationError()
            }
            if let error = candidate.error { throw error }
        }

        candidate.volume = shouldCrossfade ? 0 : 1
        if resource.isSingAlong {
            deckReplacementState.cancelVocalRestore()
        }
        candidate.load(url: resource.url, position: initialPosition, channelMix: resource.channelMix, streamCache: resource.streamCache)
        if resource.isSingAlong {
            candidate.setVocalLevel(currentVocalLevel)
        }
        try await candidate.waitUntilReady()
        try validateCandidate()
        if !shouldCrossfade, isPlaying, candidate.localNode == nil,
           let live = outgoing.currentPlaybackTime,
           live - (candidate.currentPlaybackTime ?? initialPosition) > 0.06 {
            let dur = candidate.playbackDuration ?? outgoing.playbackDuration ?? 0
            candidate.seek(to: dur > 0 ? min(max(0, dur - 0.02), live + 0.03) : live + 0.03)
            try await candidate.waitUntilReady()
            try validateCandidate()
        }

        var usedAlignmentFallback = false
        if shouldCrossfade && isPlaying && graph.engine.isRunning {
            // Wait up to one ~48ms render cycle for a direct-to-mixer local node to observe
            // its real CoreAudio mixer bus clock (`lastRenderTime`) before computing handoff.
            // Nodes routed through AutoMixEffects reset their pitch clock at `play(atHostTime:)`,
            // so waiting beforehand only consumes lookahead without producing a valid render time.
            if let localNode = candidate.localNode, localNode.effects == nil, !localNode.hasObservedManualRenderClock {
                let clockDeadline = ContinuousClock.now + .milliseconds(75)
                while !localNode.hasObservedManualRenderClock && ContinuousClock.now < clockDeadline {
                    try await Task.sleep(for: .milliseconds(5))
                    try validateCandidate()
                }
            }

            @PlaybackAudioActor func logCrossfadeAbort(reason: String, diffMs: Int? = nil, attempts: Int = 0) {
                let diffText = diffMs.map { String($0) } ?? "na"
                AppLogger.playback.notice("singalong.crossfade.abort reason=\(reason, privacy: .public) to_sing=\(resource.isSingAlong) attempts=\(attempts) diff_ms=\(diffText, privacy: .public)")
            }

            // Seek against the render head, then remeasure it after every asynchronous wait.
            // The outgoing deck stays at full volume until the muted candidate has rendered in sync.
            var attempts = 0
            var alignmentAbortReason: String?
            var alignmentAbortDiffMs: Int?

            for preFadePass in 0..<2 {
                var seekDuration = 0.0
                var handoffPosition: Double?
                alignmentAbortReason = nil
                alignmentAbortDiffMs = nil

                while true {
                    guard let live = outgoing.enginePlaybackTime, let ready = candidate.enginePlaybackTime else {
                        alignmentAbortReason = "missing_clock"
                        break
                    }
                    let nextTarget: Double?
                    do {
                        nextTarget = try SingAlongHandoff.nextSeek(
                            live: live, ready: ready, attempts: attempts, previousDuration: seekDuration,
                            duration: candidate.playbackDuration ?? outgoing.playbackDuration
                        )
                    } catch {
                        alignmentAbortReason = "seek_retry_exhausted"
                        alignmentAbortDiffMs = Int(((ready - live) * 1000).rounded())
                        break
                    }
                    guard let target = nextTarget else {
                        handoffPosition = ready
                        break
                    }
                    let started = ProcessInfo.processInfo.systemUptime
                    candidate.seek(to: target)
                    try await candidate.waitUntilReady()
                    try validateCandidate()
                    seekDuration = ProcessInfo.processInfo.systemUptime - started
                    attempts += 1
                }

                if let handoff = handoffPosition {
                    let scheduled = outgoing.hostTime(forPlaybackTime: handoff)
                    let current = outgoing.enginePlaybackTime
                    if let current, scheduled != nil || abs(handoff - current) <= SingAlongHandoff.tolerance {
                        cancelOutputFadeAndStandby(restoreVolume: true)
                        candidate.volume = 0
                        outgoing.volume = 1
                        candidate.play(atHostTime: scheduled)
                        try await candidate.waitUntilReady()
                        try validateCandidate()
                        let deadline = ContinuousClock.now + .seconds(2)
                        while (candidate.enginePlaybackTime ?? handoff) <= handoff + 0.001 {
                            guard ContinuousClock.now < deadline else {
                                alignmentAbortReason = "render_deadline"
                                break
                            }
                            try await Task.sleep(for: .milliseconds(5))
                            try validateCandidate()
                        }
                        var preFadeDiffMs = 0
                        @PlaybackAudioActor func checkAlignment(stage: String) throws -> Bool {
                            try validateCandidate()
                            guard let live = outgoing.enginePlaybackTime, let rendered = candidate.enginePlaybackTime else {
                                alignmentAbortReason = "\(stage)_missing_clock"
                                return false
                            }
                            let diff = rendered - live
                            let diffMs = Int((diff * 1000).rounded())
                            if stage == "pre_fade" {
                                preFadeDiffMs = diffMs
                            }
                            if abs(diff) > SingAlongHandoff.tolerance {
                                alignmentAbortReason = "\(stage)_drift"
                                alignmentAbortDiffMs = diffMs
                                return false
                            }
                            return true
                        }
                        if alignmentAbortReason == nil, try checkAlignment(stage: "pre_fade") {
                            AppLogger.playback.notice("singalong.crossfade.start to_sing=\(resource.isSingAlong) automix=\(self.graph.autoMixEnabled) pos=\(handoff) diff_ms=\(preFadeDiffMs) scheduled=\(scheduled != nil)")

                            let steps = Self.singAlongCrossfadeSteps
                            let stepInterval = Self.singAlongCrossfadeDuration / Double(steps)
                            var crossfadeCompleted = true
                            for step in 1...steps {
                                try await Task.sleep(for: .seconds(stepInterval))
                                guard try checkAlignment(stage: "fade") else {
                                    crossfadeCompleted = false
                                    break
                                }
                                let p = Double(step) / Double(steps)
                                let eased = p * p * (3 - 2 * p)
                                let angle = eased * (.pi / 2)
                                outgoing.volume = Float(cos(angle))
                                candidate.volume = Float(sin(angle))
                            }
                            if crossfadeCompleted {
                                outgoing.volume = 0
                                candidate.volume = 1
                                try await Task.sleep(for: .seconds(Self.singAlongOutgoingDrainDuration))
                                crossfadeCompleted = try checkAlignment(stage: "drain")
                            }
                            if crossfadeCompleted {
                                guard !Task.isCancelled,
                                      deckReplacementState.isActiveCandidate(candidate),
                                      swapGate?.tryCommit() ?? true else {
                                    outgoing.volume = 1
                                    candidate.volume = 0
                                    throw CancellationError()
                                }
                                if resource.isSingAlong { candidate.setVocalLevel(currentVocalLevel) }
                                _ = deckReplacementState.commit(candidate: candidate)
                                deckReplacementState.cancelVocalRestore()

                                cancelFade(); cancelGapless()
                                automaticPredecessor = nil
                                self.generation = nextGeneration
                                replacementPredecessor = expectedGeneration
                                latestSequence = max(latestSequence, sequence)
                                discardAutoMix()
                                candidate.inheritAudibleStart(from: outgoing)
                                player = candidate
                                player.volume = 1
                                currentResource = resource
                                bindPlayer()
                                outgoing.clear()
                                prepareAutoMix()
                                let settledPosition = candidate.currentPlaybackTime ?? lastAnchorElapsed
                                requestedStartPosition = settledPosition

                                let swapPlayStateEpoch = transportPlayStateEpoch
                                let resume = await onSwapped(settledPosition)
                                guard self.generation == nextGeneration, player === candidate, !Task.isCancelled else {
                                    throw CancellationError()
                                }
                                if transportPlayStateEpoch == swapPlayStateEpoch {
                                    if resume {
                                        setRouteLossSuppressed(false)
                                        isPlaying = true
                                    } else {
                                        isPlaying = false
                                        player.pause()
                                        graph.pause()
                                    }
                                }
                                updateMonitorSchedule()
                                let finalSnapshot = makeSnapshot()
                                onSnapshot?(finalSnapshot)
                                return finalSnapshot
                            }
                        } else if preFadePass == 0, alignmentAbortReason == "pre_fade_drift" {
                            // Candidate is still muted (volume == 0); pause and explicitly re-seek so any
                            // pausedPosition is cleared before the second pass schedules `play(atHostTime:)`.
                            candidate.volume = 0
                            candidate.pause()
                            if let live = outgoing.enginePlaybackTime {
                                let desired = (resource.url.isFileURL && !resource.isSingAlong)
                                    ? SingAlongHandoff.localLookahead
                                    : SingAlongHandoff.streamLookahead
                                let dur = candidate.playbackDuration ?? outgoing.playbackDuration ?? 0
                                let target = (dur > 0 && live + desired + 0.30 < dur) ? (live + desired) : live
                                candidate.seek(to: target)
                                try await candidate.waitUntilReady()
                                try validateCandidate()
                            }
                            continue
                        }
                    } else {
                        alignmentAbortReason = "unschedulable_start"
                        if let current {
                            alignmentAbortDiffMs = Int(((handoff - current) * 1000).rounded())
                        }
                    }
                }
                break
            }

            // Alignment failed without a real user cancellation:
            // fall through symmetrically to a pop-free sequential swap for both entering and exiting sing-along.
            logCrossfadeAbort(reason: alignmentAbortReason ?? "unknown", diffMs: alignmentAbortDiffMs, attempts: attempts)
            outgoing.volume = 1
            candidate.volume = 0
            candidate.pause()
            usedAlignmentFallback = true
        }

        try validateCandidate()
        if usedAlignmentFallback, graph.engine.isInManualRenderingMode {
            let steps = Self.transportFadeSteps
            let stepInterval = Self.transportFadeDuration / Double(steps)
            do {
                for step in 1...steps {
                    try await Task.sleep(for: .seconds(stepInterval))
                    try validateCandidate()
                    let p = Float(step) / Float(steps)
                    let eased = p * p * (3 - 2 * p)
                    graph.outputVolume = 1 - eased
                }
                graph.outputVolume = 0
            } catch {
                graph.outputVolume = 1
                throw error
            }
        }
        guard !Task.isCancelled,
              deckReplacementState.isActiveCandidate(candidate),
              swapGate?.tryCommit() ?? true else {
            if usedAlignmentFallback, graph.engine.isInManualRenderingMode {
                graph.outputVolume = 1
            }
            throw CancellationError()
        }
        if resource.isSingAlong { candidate.setVocalLevel(currentVocalLevel) }
        _ = deckReplacementState.commit(candidate: candidate)
        deckReplacementState.cancelVocalRestore()
        let wasPlaying = isPlaying
        cancelOutputFadeAndStandby(restoreVolume: !usedAlignmentFallback)
        outgoing.pause()
        let nativePosition = outgoing.currentPlaybackTime
        let position: Double = if !wasPlaying, let nativePosition, abs(nativePosition - fallbackElapsed) < 0.05 {
            fallbackElapsed
        } else {
            nativePosition ?? fallbackElapsed
        }
        cancelFade(); cancelGapless(); outgoing.clear()
        if usedAlignmentFallback || wasPlaying {
            graph.stopOutput()
        }
        automaticPredecessor = nil
        self.generation = nextGeneration
        replacementPredecessor = expectedGeneration
        latestSequence = max(latestSequence, sequence)
        discardAutoMix()
        player = candidate
        player.volume = 1
        currentResource = resource
        let handoffPosition: Double
        if !usedAlignmentFallback, candidate.localNode == nil, let ready = candidate.currentPlaybackTime,
           ready >= initialPosition - 0.02, abs(ready - position) <= 0.08 {
            handoffPosition = ready
        } else {
            player.seek(to: position)
            handoffPosition = position
        }
        requestedStartPosition = max(0, handoffPosition)
        bindPlayer()
        prepareAutoMix()

        let swapPlayStateEpoch = transportPlayStateEpoch
        let resume = await onSwapped(handoffPosition)
        let cancelledAfterSwap = Task.isCancelled
        if self.generation == nextGeneration, player === candidate,
           transportPlayStateEpoch == swapPlayStateEpoch {
            if resume { setRouteLossSuppressed(false) }
            isPlaying = resume
            if resume {
                player.play()
                if usedAlignmentFallback && graph.engine.isInManualRenderingMode {
                    graph.outputVolume = 0
                    startFadeIn(afterInitialDelay: 0)
                }
            } else {
                player.pause()
                graph.pause()
                if usedAlignmentFallback && graph.engine.isInManualRenderingMode {
                    graph.outputVolume = 1
                }
            }
        } else if usedAlignmentFallback && graph.engine.isInManualRenderingMode
                    && graph.outputVolume < 0.001 && !outputHoldState.isFadingOutToPause {
            graph.outputVolume = 1
        }
        guard self.generation == nextGeneration, player === candidate, !cancelledAfterSwap else {
            throw CancellationError()
        }
        updateMonitorSchedule()
        try await candidate.waitUntilReady()
        try Task.checkCancellation()
        guard self.generation == nextGeneration, player === candidate else { throw CancellationError() }
        let finalSnapshot = makeSnapshot()
        onSnapshot?(finalSnapshot)
        return finalSnapshot
    }

    @discardableResult
    private func promoteIncomingInternal() -> AutoMixHandoff? {
        invalidateReplacement()
        var handoff: AutoMixHandoff?
        if case .autoMixArmed(let active) = transitionPhase {
            player.effects?.silence()
            incoming.effects?.apply(active.plan, deck: .incoming, progress: 1)
            incoming.commitStagedAutoMixFile()
        } else if case .autoMixCrossfading(let active) = transitionPhase {
            player.effects?.silence()
            incoming.effects?.apply(active.plan, deck: .incoming, progress: 1)
            handoff = active.handoff ?? captureAutoMixHandoff(at: ProcessInfo.processInfo.systemUptime)
            incoming.commitStagedAutoMixFile()
        }
        player.clear()
        discardAutoMix(keepIncomingFile: true)
        transitionPhase.resetToIdle()
        currentResource = preparedResource
        requestedStartPosition = 0
        player = incoming
        incoming = StreamingPlaybackDeck(graph: graph)
        player.volume = 1
        preparedResource = nil
        bindPlayer()
        if player.error != nil {
            isPlaying = false
            player.pause()
            graph.pause()
            stopMonitor()
        }
        return handoff
    }

    func cancelFade() {
        switch transitionPhase {
        case .gaplessArmed:
            // Never pause or mute an armed gapless deck from fade cancellation; `cancelGapless` owns it.
            return
        case .crossfading:
            incoming.pause()
            incoming.seek(to: 0)
            if !deckReplacementState.isActive { player.volume = 1 }
            incoming.volume = 0
            transitionPhase.resetToIdle()
        case .autoMixArmed, .autoMixCrossfading:
            incoming.pause()
            incoming.seek(to: 0)
            player?.effects?.reset()
            incoming?.effects?.reset()
            if !deckReplacementState.isActive { player.volume = 1 }
            incoming.volume = 0
            transitionPhase.resetToIdle()
        case .idle, .autoMixPlanning, .autoMixReady:
            incoming.pause()
            if !deckReplacementState.isActive { player.volume = 1 }
            incoming.volume = 0
        }
    }

    private func cancelGapless() {
        guard transitionPhase.isGaplessArmed else { return }
        incoming.pause()
        incoming.seek(to: 0)
        transitionPhase.resetToIdle()
    }

    private func updateMonitorSchedule() {
        guard isPlaying else {
            stopMonitor()
            return
        }
        guard monitorTask == nil else { return }
        monitorTask = Task { @PlaybackAudioActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPlaying else { break }
                let interval = self.backgroundMonitorStep()
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    break
                }
            }
            if !Task.isCancelled { self?.monitorTask = nil }
        }
    }

    private func stopMonitor() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    private func backgroundMonitorStep() -> Duration {
        let wasCrossfading = isCrossfading
        let monitoredDeck = player
        var elapsed = player.currentPlaybackTime
        var duration = player.playbackDuration
        if !updateAutoMix(elapsed: elapsed, duration: duration) {
            if !graph.autoMixEnabled {
                updateFade(elapsed: elapsed, duration: duration)
            }
            updateGapless(elapsed: elapsed, duration: duration)
            if isPlaying, !isCrossfading, !isGaplessArmed, mixStartHostTime == nil,
               player.hasFinishedPlayback {
                handleOutgoingPlaybackEnded()
            }
        }
        if player !== monitoredDeck {
            elapsed = player.currentPlaybackTime
            duration = player.playbackDuration
        }
        let now = ProcessInfo.processInfo.systemUptime
        let networkHeadroom = canPreloadNetwork

        let rate = effectivePlaybackRate(at: elapsed)
        let rateChangedSignificantly = (rate == 0) != (lastAnchorRate == 0)
            || (abs(rate - lastAnchorRate) > 0.015 && (now - lastAnchorTimestamp) >= 0.2)
            || abs(rate - lastAnchorRate) > 0.08
        var needsPublish = wasCrossfading != isCrossfading || networkHeadroom != lastCanPreloadNetwork
            || rateChangedSignificantly
        if !needsPublish, let elapsed, isPlaying, !player.isLoading {
            let predicted = lastAnchorRate > 0
                ? lastAnchorElapsed + max(0, now - lastAnchorTimestamp) * lastAnchorRate
                : lastAnchorElapsed
            let drift = abs(elapsed - predicted)
            let sinceLastSync = now - lastAnchorTimestamp
            if drift > 0.08 || sinceLastSync >= 5.0 {
                needsPublish = true
            }
        }
        if mixHandoff == nil {
            lastHandoffIncomingTimeline = nil
        } else if !needsPublish, isPlaying, let incomingTimeline = incomingAutoMixTimeline(at: now) {
            if let published = lastHandoffIncomingTimeline {
                let incomingRateChanged = (incomingTimeline.rate == 0) != (published.rate == 0)
                    || (abs(incomingTimeline.rate - published.rate) > 0.015 && (now - published.hostTimestamp) >= 0.2)
                    || abs(incomingTimeline.rate - published.rate) > 0.08
                let predictedIncoming = published.elapsed(at: now)
                let incomingDrift = abs(incomingTimeline.baseElapsed - predictedIncoming)
                if incomingRateChanged || incomingDrift > 0.08 {
                    needsPublish = true
                }
            } else {
                needsPublish = true
            }
        }
        if needsPublish {
            emitSnapshot(force: true)
        }

        if lastAnchorRate == 0, player.rate > 0 { return .milliseconds(10) }
        if mixStartHostTime != nil || isGaplessArmed { return .milliseconds(20) }
        if isCrossfading {
            return .milliseconds(33)
        }
        if let plan = transition, mixStartHostTime == nil {
            let engineElapsed = player.enginePlaybackTime ?? elapsed
            if let engineElapsed, plan.outgoingStartTime - engineElapsed <= 2.0 {
                return .milliseconds(40)
            }
        }
        if preparedResource != nil {
            let remaining = player.exactRemainingTime ?? ((duration ?? 0) > 0 && elapsed != nil ? duration! - elapsed! : nil)
            let fastWindow = max(4.5, crossfadeEnabled ? crossfadeDuration + 1.5 : 4.5)
            if let remaining, remaining <= fastWindow {
                return .milliseconds(40)
            }
        }
        return .milliseconds(250)
    }

    func setAutoMixEnabled(_ enabled: Bool, sequence: UInt64) {
        latestSequence = max(latestSequence, sequence)
        guard graph.autoMixEnabled != enabled else { return }
        flushPendingPauseIfNeeded()
        graph.autoMixEnabled = enabled
        crossfadeEnabled = enabled ? false : requestedCrossfadeEnabled
        // Rewind an armed local deck while its scheduled start is still known.
        cancelFade()
        discardAutoMix()
        // If an imminent gapless handoff has already started or the outgoing track already ended,
        // complete or preserve that handoff before reconfiguring the audio graph so the ended deck
        // is never left stranded with no completion callback.
        if isGaplessArmed {
            if gaplessOutgoingEnded || player.hasFinishedPlayback {
                finishAutomaticHandoff()
            } else {
                cancelGapless()
            }
        }
        if enabled {
            let playerNeeds = player.itemID != nil && player.needsAutoMixAttachment
            let incomingNeeds = incoming.itemID != nil && incoming.needsAutoMixAttachment
            if playerNeeds || incomingNeeds {
                if player.itemID != nil { player.suspendForGraphReconfiguration() }
                if incoming.itemID != nil { incoming.suspendForGraphReconfiguration() }
                graph.stopForReconfiguration()
                if playerNeeds { player.attachAutoMixWhileStopped() }
                if incomingNeeds { incoming.attachAutoMixWhileStopped() }
                let engine = graph.engine
                graph.withEngineLock { engine.prepare() }
                if incoming.itemID != nil { incoming.resumeAfterGraphReconfiguration() }
                if player.itemID != nil { player.resumeAfterGraphReconfiguration() }
                if !isPlaying && !graph.engine.isRunning {
                    cancelOutputFadeAndStandby(restoreVolume: true)
                }
            }
        }
        prepareAutoMix()
        updateMonitorSchedule()
        emitSnapshot(force: true)
    }

    func invalidateLocalFiles(_ standardizedPaths: Set<String>, sequence: UInt64) {
        latestSequence = max(latestSequence, sequence)
        guard !standardizedPaths.isEmpty else { return }
        var invalidatedNextURL: URL?
        let preparedMatches = preparedResource.map {
            $0.url.isFileURL && standardizedPaths.contains($0.url.standardizedFileURL.path)
        } ?? false
        if preparedMatches || incoming.matchesLocalFile(standardizedPaths: standardizedPaths) {
            if outputHoldState.isFadingOutToPause && (mixStartHostTime != nil || isCrossfading) {
                flushPendingPauseIfNeeded()
            }
            invalidatedNextURL = preparedResource?.url ?? incoming.source
            cancelFade()
            cancelGapless()
            discardAutoMix()
            incoming.clear()
            preparedResource = nil
            updateMonitorSchedule()
        } else if let currentAutoMixURL = player.autoMixFile?.url,
                  standardizedPaths.contains(currentAutoMixURL.standardizedFileURL.path) {
            if outputHoldState.isFadingOutToPause && (mixStartHostTime != nil || isCrossfading) {
                flushPendingPauseIfNeeded()
            }
            cancelFade()
            discardAutoMix()
        }
        if invalidatedNextURL != nil {
            onSnapshot?(makeSnapshot(failedNextURLOverride: invalidatedNextURL))
        }
    }


    private func makeSnapshot(
        autoMixHandoff: AutoMixHandoff? = nil,
        advancedResource: PlaybackResource? = nil,
        failedNextURLOverride: URL? = nil,
        promotedAlreadyEnded: Bool = false
    ) -> PlaybackBackendSnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed: Double? = switch outputHoldState.phase {
        case .fadingOutToPause(_, let position), .holdingPausedOutput(let position):
            position
        case .idle, .fadingIn, .warmStandby:
            player.currentPlaybackTime
        }
        let duration = player.playbackDuration
        let playbackRate = effectivePlaybackRate(at: elapsed)
        lastAnchorRate = playbackRate
        if let elapsed {
            lastAnchorElapsed = elapsed
            lastAnchorTimestamp = now
        }
        lastCanPreloadNetwork = canPreloadNetwork
        var activeHandoff = mixHandoff
        if activeHandoff != nil, let timeline = incomingAutoMixTimeline(at: now) {
            activeHandoff?.incomingTimeline = timeline
        }
        lastHandoffIncomingTimeline = activeHandoff?.incomingTimeline
        return PlaybackBackendSnapshot(
            generation: generation,
            sequence: latestSequence,
            isLoading: player.isLoading,
            isCrossfading: isCrossfading,
            elapsed: elapsed,
            duration: duration,
            playbackRate: playbackRate,
            isStreamingNetwork: player.isStreamingNetwork,
            canPreloadNetwork: lastCanPreloadNetwork,
            failedNextURL: failedNextURLOverride ?? (incoming.error == nil ? nil : preparedResource?.url),
            error: transitionPhase.isAutoMixCrossfading ? nil : player.error?.localizedDescription,
            hostTimestamp: now,
            autoMixHandoff: autoMixHandoff ?? activeHandoff,
            autoMixStatus: autoMixStatus,
            advancedResource: advancedResource,
            promotedAlreadyEnded: promotedAlreadyEnded
        )
    }

    func emitSnapshot(force: Bool) {
        guard force || isCrossfading else { return }
        let snapshot = makeSnapshot()
        onSnapshot?(snapshot)
        // Readiness may arrive while the monitor is sleeping at its steady-state interval.
        if isPlaying, snapshot.playbackRate == 0, player.rate > 0 {
            monitorTask?.cancel()
            monitorTask = nil
            updateMonitorSchedule()
        }
    }

    func waitForLocalPlaybackSnapshot(generation: Int) async -> PlaybackBackendSnapshot? {
        guard generation == self.generation, let deck = player, deck.source?.isFileURL == true else { return nil }
        _ = try? await deck.waitUntilReady()
        guard !Task.isCancelled, generation == self.generation, player === deck else { return nil }
        return makeSnapshot()
    }

    func publishTransportSnapshot(generation: Int) {
        guard generation == self.generation else { return }
        emitSnapshot(force: true)
    }

    func debugState(prepared: Bool = false) -> PlaybackDeckState {
        let deck: StreamingPlaybackDeck = (prepared ? incoming : player) ?? StreamingPlaybackDeck(graph: graph)
        let reportedRate: Float = (!prepared && outputHoldState.isFadingOutToPause) ? 0 : deck.rate
        return PlaybackDeckState(deckID: ObjectIdentifier(deck), itemID: deck.itemID, currentPlaybackTime: deck.currentPlaybackTime,
                                 rate: reportedRate, isReady: deck.isReadyForHandoff(), seekCount: deck.seekCount)
    }
}
