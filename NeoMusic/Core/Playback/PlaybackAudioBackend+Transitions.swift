@preconcurrency import AVFoundation

extension PlaybackAudioBackend {
    func setAutoMixThreshold(_ value: AutoMixThreshold) {
        guard threshold != value else { return }
        threshold = value
        guard mixStartHostTime == nil, !isCrossfading, !isGaplessArmed else { return }
        discardAutoMix()
        prepareAutoMix()
        emitSnapshot(force: true)
    }

    func discardAutoMix(keepIncomingFile: Bool = false) {
        planning?.cancel()
        planning = nil
        transferGate?.finish()
        transferGate = nil
        planID = nil
        planAccess.removeAll()
        transition = nil
        if mixStartHostTime != nil {
            player?.effects?.reset()
            incoming?.effects?.reset()
        }
        if !keepIncomingFile { incoming?.removeStagedAutoMixFile() }
        mixStartHostTime = nil
        mixHandoff = nil
        mixRecovery = nil
        autoMixStatus = nil
    }

    private var isSelfRepeatPrepared: Bool {
        guard let outgoing = currentResource, let next = preparedResource else { return false }
        return isSelfRepeatTransition(outgoing: outgoing, next: next)
    }

    private func isSelfRepeatTransition(outgoing: PlaybackResource, next: PlaybackResource) -> Bool {
        if outgoing.disablesAutoMix || next.disablesAutoMix { return true }
        if let a = outgoing.songID, let b = next.songID, a == b { return true }
        if let a = outgoing.entryID, let b = next.entryID, a == b { return true }
        return false
    }

    func prepareAutoMix() {
        guard graph.autoMixEnabled, let outgoing = currentResource, let next = preparedResource else { return }
        if isSelfRepeatTransition(outgoing: outgoing, next: next) {
            discardAutoMix()
            let isSingleLoop = next.disablesAutoMix
                || (outgoing.entryID != nil && outgoing.entryID == next.entryID)
            if outgoing.isSingAlong || next.isSingAlong {
                autoMixStatus = "跟唱伴奏不使用 AutoMix，使用常规衔接。"
            } else {
                autoMixStatus = isSingleLoop
                    ? "单曲循环时不使用 AutoMix，将完整播放并重头开始。"
                    : "相同曲目连续播放，使用常规衔接。"
            }
            emitSnapshot(force: true)
            return
        }
        guard let a = outgoing.songID, let b = next.songID else { return }
        if next.prefersGaplessTransition {
            autoMixStatus = "同专辑连续曲目，使用无缝衔接。"
            emitSnapshot(force: true)
            return
        }
        guard (outgoing.url.isFileURL || outgoing.autoMixSource != nil),
              (next.url.isFileURL || next.autoMixSource != nil) else {
            autoMixStatus = "当前音源不支持 AutoMix，使用常规衔接。"
            return
        }
        let online = !outgoing.url.isFileURL || !next.url.isFileURL
        autoMixStatus = online ? "正在准备在线歌曲的 AutoMix…" : "正在准备这两首歌的衔接…"
        let id = UUID()
        planID = id
        let makePlan = self.makePlan
        let threshold = self.threshold
        let existing = player?.autoMixFile
        let gate = AutoMixTransferGate(initial: transferAllowed(headroom: canPreloadNetwork))
        if online { transferGate = gate }
        planning = Task { [weak self] in
            @PlaybackAudioActor func finishTransfers() {
                gate.finish()
                if self?.transferGate === gate { self?.transferGate = nil }
            }
            defer { finishTransfers() }
            do {
                // Remote duration becomes available only after the decoder opens the stream.
                try await self?.player.waitUntilReady()
                try await self?.incoming.waitUntilReady()
                guard !Task.isCancelled, self?.planID == id else { return }
                guard let currentDuration = self?.player.playbackDuration,
                      let nextDuration = self?.incoming.playbackDuration else {
                    throw AutoMixAnalysisError.noPlan
                }
                if max(currentDuration, nextDuration) > AutoMixPCMReader.maxAnalysisDuration {
                    throw AutoMixAnalysisError.trackTooLong
                }
                let nextFile = try await next.autoMixSource?.acquire(gate)
                try Task.checkCancellation()
                let currentFile = if let existing { existing } else { try await outgoing.autoMixSource?.acquire(gate) }
                finishTransfers()
                try Task.checkCancellation()
                let plan = try await makePlan(
                    AnalysisInput(id: a, url: currentFile?.url ?? outgoing.url, lease: currentFile),
                    AnalysisInput(id: b, url: nextFile?.url ?? next.url, lease: nextFile), threshold)
                guard !Task.isCancelled, let self, self.graph.autoMixEnabled, self.planID == id, !self.isCrossfading, !self.isGaplessArmed else { return }
                if let elapsed = self.player.enginePlaybackTime ?? self.player.currentPlaybackTime, elapsed >= plan.outgoingStartTime {
                    self.autoMixStatus = "准备完成时已过切入点，使用常规衔接。"
                    self.emitSnapshot(force: true)
                    return
                }
                let access = [currentFile?.access, nextFile?.access].compactMap { $0 }
                guard access.allSatisfy(\.isValid),
                      outgoing.autoMixSource?.version.map({ $0 == currentFile?.version }) ?? true,
                      next.autoMixSource?.version.map({ $0 == nextFile?.version }) ?? true else { throw CancellationError() }
                if let nextFile {
                    try self.incoming.stageAutoMixFile(nextFile, at: plan.incomingStartTime)
                }
                self.planAccess = access
                self.transition = plan
                let seconds = plan.duration.formatted(.number.precision(.fractionLength(0...1)))
                if plan.styleID == .seam {
                    self.autoMixStatus = "已准备好「\(plan.localizedStyleName)」。"
                } else if plan.kind == .smart {
                    self.autoMixStatus = "已准备好「\(plan.localizedStyleName)」，重叠 " + seconds + " 秒。"
                } else {
                    self.autoMixStatus = "未找到合适的对拍点，将交叉淡化 " + seconds + " 秒。"
                }
                self.emitSnapshot(force: true)
            } catch {
                guard !Task.isCancelled, let self, self.planID == id else { return }
                if case AutoMixAnalysisError.trackTooLong = error {
                    self.autoMixStatus = "长音频使用常规衔接。"
                    self.emitSnapshot(force: true)
                    return
                }
                AppLogger.failure(AppLogger.playback, "automix.plan", error: error)
                self.autoMixStatus = "本次规划不可用，使用常规衔接。"
                self.emitSnapshot(force: true)
            }
        }
    }

    func transferAllowed(headroom: Bool) -> Bool {
        headroom && !isCrossfading && !isGaplessArmed
    }

    func publishTransferPermission(headroom: Bool) {
        transferGate?.setAllowed(transferAllowed(headroom: headroom))
    }

    func updateAutoMix(elapsed: Double?, duration: Double?) -> Bool {
        guard graph.autoMixEnabled else {
            if transition != nil || mixStartHostTime != nil {
                cancelFade()
                discardAutoMix()
            }
            return false
        }
        guard isPlaying, let plan = transition, let elapsed else { return false }
        guard planAccess.allSatisfy(\.isValid) else {
            cancelFade()
            discardAutoMix()
            return false
        }
        if mixStartHostTime == nil {
            let engineElapsed = player.enginePlaybackTime ?? elapsed
            let remaining = plan.outgoingStartTime - engineElapsed
            if remaining > 0.7 { return true }
            guard remaining > 0,
                  (incoming.autoMixDuration ?? 0) > 0,
                  let start = player.hostTime(forPlaybackTime: plan.outgoingStartTime),
                  start > mach_absolute_time() else {
                discardAutoMix()
                autoMixStatus = "已错过切入点，使用常规衔接。"
                emitSnapshot(force: true)
                return false
            }
            guard player.effects != nil, let incomingEffects = incoming.effects else {
                discardAutoMix()
                autoMixStatus = "本次使用常规衔接。开启 AutoMix 后重新播放歌曲即可体验。"
                emitSnapshot(force: true)
                return false
            }
            mixStartHostTime = start
            player.effects?.prepareForTransition(plan, deck: .outgoing)
            incomingEffects.prepareForTransition(plan, deck: .incoming)
            incomingEffects.apply(plan, deck: .incoming, progress: 0)
            let latencyCompensation = max(0, incomingEffects.latency - (player.effects?.latency ?? 0))
            let latencyTicks = AVAudioTime.hostTime(forSeconds: latencyCompensation)
            let delayTicks = plan.inStartDelay > 0.005 ? AVAudioTime.hostTime(forSeconds: plan.inStartDelay) : 0
            let targetIncomingStart = start &+ delayTicks
            let nowHostTime = mach_absolute_time()
            let scheduledStart = (targetIncomingStart > latencyTicks && (targetIncomingStart - latencyTicks) > nowHostTime)
                ? (targetIncomingStart - latencyTicks)
                : targetIncomingStart
            incoming.volume = 1
            let started: Bool
            if incoming.autoMixFile != nil {
                started = incoming.scheduleStagedAutoMixFile(at: scheduledStart)
            } else {
                incoming.seek(to: plan.incomingStartTime)
                incoming.play(atHostTime: scheduledStart)
                started = incoming.localNode != nil
                    ? (incoming.localNode?.isPlaying == true)
                    : (incoming.error == nil && incoming.itemID != nil)
            }
            guard started else { cancelFade(); discardAutoMix(); return false }
        }
        guard let start = mixStartHostTime else { return false }
        guard let now = graph.lastRenderHostTime else { return true }
        let outgoingStalled = player.localNode == nil && (player.isLoading || player.rate == 0)
        if !isCrossfading, outgoingStalled {
            cancelFade()
            discardAutoMix()
            autoMixStatus = "当前在线音轨正在缓冲，使用常规衔接。"
            emitSnapshot(force: true)
            return false
        }
        if now < start { return true }
        isCrossfading = true
        let seconds = AVAudioTime.seconds(forHostTime: now - start)
        var progress = min(1, seconds / plan.duration)
        if outgoingStalled, mixRecovery == nil { mixRecovery = (now, progress) }
        if let recovery = mixRecovery {
            let elapsedTicks = now > recovery.hostTime ? (now - recovery.hostTime) : 0
            let recoveryFraction = min(1, AVAudioTime.seconds(forHostTime: elapsedTicks) / 0.15)
            progress = max(progress, recovery.progress + (1 - recovery.progress) * recoveryFraction)
        }
        if progress >= 1 {
            finishAutomaticHandoff()
        } else {
            let outgoingEffects = player.effects
            let incomingEffects = incoming.effects
            outgoingEffects?.apply(plan, deck: .outgoing, progress: progress)
            incomingEffects?.apply(plan, deck: .incoming, progress: progress)
            if mixHandoff == nil, let outgoingEffects, let incomingEffects,
               incomingEffects.effectiveAudibleGain > outgoingEffects.effectiveAudibleGain,
               let handoff = captureAutoMixHandoff(at: ProcessInfo.processInfo.systemUptime) {
                mixHandoff = handoff
                emitSnapshot(force: true)
            }
        }
        return true
    }

    func captureAutoMixHandoff(at uptime: TimeInterval) -> AutoMixHandoff? {
        guard let duration = player.playbackDuration, duration.isFinite, duration > 0,
              let incomingTimeline = incomingAutoMixTimeline(at: uptime) else { return nil }
        let elapsed = player.currentPlaybackTime ?? lastAnchorElapsed
        return AutoMixHandoff(startedAt: uptime, outgoingFraction: min(1, max(0, elapsed / duration)),
                              incomingTimeline: incomingTimeline)
    }

    func incomingAutoMixTimeline(at uptime: TimeInterval) -> PlaybackTimelineAnchor? {
        guard incoming.rate > 0, let elapsed = incoming.currentPlaybackTime,
              let duration = incoming.playbackDuration, duration.isFinite, duration > 0 else { return nil }
        return PlaybackTimelineAnchor(baseElapsed: elapsed, hostTimestamp: uptime,
                                      rate: incoming.effects?.playbackRate ?? 1, duration: duration)
    }

    func gaplessLatencyAdjustedEndHostTime() -> UInt64? {
        guard let rawEnd = player.exactEndHostTime() else { return nil }
        let outgoingLatency = player.effects?.latency ?? 0
        let incomingLatency = incoming.effects?.latency ?? 0
        let delta = outgoingLatency - incomingLatency
        if delta > 0.0005 {
            return rawEnd &+ AVAudioTime.hostTime(forSeconds: delta)
        } else if delta < -0.0005 {
            let subtract = AVAudioTime.hostTime(forSeconds: -delta)
            return rawEnd > subtract ? rawEnd - subtract : rawEnd
        }
        return rawEnd
    }

    func updateGapless(elapsed: Double?, duration: Double?) {
        if var activeGaplessStart = gaplessStart {
            if player.localNode == nil, incoming.localNode == nil,
               let refined = gaplessLatencyAdjustedEndHostTime() {
                gaplessStart = refined
                incoming.updateScheduledHostTime(refined)
                activeGaplessStart = refined
            }
            let now = graph.lastRenderHostTime ?? mach_absolute_time()
            let tailMargin = AVAudioTime.hostTime(forSeconds: 0.08 + (player.effects?.latency ?? 0))
            let canPromote = gaplessOutgoingEnded
                || (player.localNode?.effects != nil && incoming.localNode?.isPlaying == true)
            if canPromote, now >= activeGaplessStart &+ tailMargin {
                finishAutomaticHandoff()
            }
            return
        }
        guard (!(crossfadeEnabled && !graph.autoMixEnabled) || preparedResource?.prefersGaplessTransition == true || isSelfRepeatPrepared),
              isPlaying, !player.isLoading,
              preparedResource?.isValid == true, incoming.isReadyForHandoff() else { return }
        let remaining: Double?
        if let exactRemaining = player.exactRemainingTime {
            remaining = exactRemaining
        } else if let elapsed, let duration, duration > 0 {
            remaining = duration - elapsed
        } else {
            remaining = nil
        }
        guard let remaining, remaining <= 1.5 else { return }
        if player.localNode == nil, !player.hasExactEndHostTime {
            if incoming.localNode != nil || remaining > 0.4 {
                return
            }
        }
        guard let endHostTime = gaplessLatencyAdjustedEndHostTime() else { return }
        gaplessStart = endHostTime
        gaplessOutgoingEnded = false
        incoming.volume = 1
        incoming.play(atHostTime: endHostTime)
    }

    func updateFade(elapsed: Double?, duration: Double?) {
        let renderElapsed = player.enginePlaybackTime ?? elapsed
        guard crossfadeEnabled, !graph.autoMixEnabled, preparedResource?.prefersGaplessTransition != true, !isSelfRepeatPrepared,
              isPlaying, !player.isLoading,
              let renderElapsed, let duration,
              duration > 2,
              (isCrossfading || preparedResource?.isValid == true), incoming.error == nil,
              let nextDuration = incoming.playbackDuration else { return }
        let overlap = min(crossfadeDuration, max(0, duration - 1), nextDuration / 2)
        guard overlap > 0 else { return }
        if fadeStart == nil, duration - renderElapsed <= overlap, duration > renderElapsed,
           incoming.isReadyForHandoff(bufferedFor: min(duration - renderElapsed, 1.5)) {
            fadeStart = renderElapsed
            isCrossfading = true
            incoming.volume = 0
            incoming.play()
        }
        guard let start = fadeStart else { return }
        let fraction = min(1.0, max(0.0, (renderElapsed - start) / max(0.01, duration - start)))
        let gains = AutoMixFadeEnvelope.gains(at: fraction)
        player.volume = gains.outgoing
        incoming.volume = gains.incoming
    }

    var canPreloadNetwork: Bool { isPlaying && player.hasPreloadHeadroom }

    func effectivePlaybackRate(at elapsed: Double?) -> Double {
        guard isPlaying, player.rate > 0, let elapsed else { return 0 }
        // While hardware output is re-initializing after a route switch flush,
        // hold the lyric clock steady instead of extrapolating ahead and snapping back.
        guard !graph.spatialOutput.isAwaitingPostRecoveryAdvance else { return 0 }
        // A running decoder can still be filling the spatial queue. Wait for
        // audible movement beyond one render slice before extrapolating.
        let slice = Double(SharedAudioGraph.manualRenderSliceFrames) / SharedAudioGraph.manualRenderSampleRate
        guard elapsed > player.audibleStart + slice else { return 0 }
        return player.effects?.playbackRate ?? 1
    }
}
