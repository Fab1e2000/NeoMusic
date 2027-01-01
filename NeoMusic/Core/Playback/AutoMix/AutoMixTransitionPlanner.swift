// BitChord multi-style AutoMix transition planner (GPL-3.0) with MeloX loudness alignment. See AutoMixNotices.txt.
import Foundation

nonisolated enum AutoMixThreshold: String, CaseIterable, Sendable {
    case standard, relaxed

    /// Minimum mapped grid confidence (0..1) required to trust a Beat This! grid.
    var value: Double {
        switch self {
        case .standard: 0.20
        case .relaxed: 0.08
        }
    }

    /// Raw Beat This! confidence below which a track is treated as soft/loose pulse.
    var softBeatConfidence: Double {
        switch self {
        case .standard: 0.50
        case .relaxed: 0.42
        }
    }
}

nonisolated struct AutoMixTransitionPlan: Sendable {
    enum Kind: Sendable { case smart, fallback }
    let kind: Kind
    let outgoingStartTime: Double
    let incomingStartTime: Double
    let duration: Double
    let outgoingEndPlaybackRate: Double
    let incomingStartPlaybackRate: Double
    var outgoingEndGainScale: Float = 1
    var incomingStartGainScale: Float = 1
    var styleID: AutoMixStyleID = .crossfade
    var inStartDelay: TimeInterval = 0
    var beatSeconds: TimeInterval = 0
    var echoDelaySeconds: TimeInterval = 0
    var strategyReason: String = ""

    var style: AutoMixStyle { AutoMixStyles.style(styleID) }
    var localizedStyleName: String { styleID.localizedName }
}

nonisolated enum AutoMixTransitionPlanner {
    private struct MixGrid {
        let beatSec: Double
        let downbeatSec: Double
        let bpm: Double
        let confidence: Double
        var barSec: Double { beatSec * 4.0 }
        var phraseSec: Double { beatSec * 32.0 }

        func phraseAtOrBefore(_ t: Double) -> Double {
            downbeatSec + floor((t - downbeatSec) / phraseSec) * phraseSec
        }
        func phraseAtOrAfter(_ t: Double) -> Double {
            downbeatSec + ceil((t - downbeatSec) / phraseSec) * phraseSec
        }
        func downbeatAtOrAfter(_ t: Double) -> Double {
            downbeatSec + ceil((t - downbeatSec) / barSec) * barSec
        }
    }

    private static let fadeCapSec: Double = 20.0
    private static let fadeCapShare: Double = 0.25
    private static let silenceDB: Double = 45.0
    private static let levelEdgeSec: Double = 0.25
    private static let lastPartShare: Double = 0.75
    private static let endGuardSec: Double = 0.3
    private static let barSteps: [Int] = [16, 8, 4, 2, 1]
    private static let keyConfidenceThreshold: Double = 0.25
    private static let sungShareThreshold: Double = 0.30
    private static let vocalActiveThreshold: Float = 0.25
    private static let strongEntryThreshold: Double = 0.80
    private static let searchPhrases: Int = 2
    private static let scoreSpanSec: Double = 15.0
    private static let inTailGuardSec: Double = 15.0
    private static let maxSlowDown: Double = 0.10
    private static let maxSpeedUp: Double = 0.25
    private static let maxEchoSeconds: Double = 0.60

    static func plan(
        from outgoing: AnalyzedSong,
        to incoming: AnalyzedSong,
        threshold: AutoMixThreshold,
        outgoingID: String = "out",
        incomingID: String = "in"
    ) throws -> AutoMixTransitionPlan {
        let out = outgoing.track
        let into = incoming.track
        guard outgoing.duration > 1, incoming.duration > 1 else { throw AutoMixAnalysisError.noPlan }

        let outBeats = transitionGrid(out, outgoing: true)
        let inBeats = transitionGrid(into, outgoing: false)
        let outUsable = outBeats != nil
        let inUsable = inBeats != nil
        let haveAnalysis = outUsable && inUsable

        let outDur = outgoing.duration
        let inDur = incoming.duration
        let audibleEnd = min(
            outDur,
            (outUsable ? soundEnd(out, duration: outDur) : nil)
                ?? out.trailingAudibleTime(duration: outDur)
        )
        // Silence detection does not require a beat grid. Leave room for playback after handoff.
        let audibleStart = inUsable ? soundStart(into) : nil
        let inStart = min(inDur - 1, audibleStart ?? into.leadingAudibleTime())
        let availableInput = inDur - inStart - 0.5

        let lastPart = min(lastPartShare * outDur, max(0.0, audibleEnd - endGuardSec))
        let earliest = lastPart
        let fadeCap = min(fadeCapSec, fadeCapShare * outDur)
        let runwaySec = max(0.0, audibleEnd - endGuardSec - earliest)

        let outGrid = outBeats.flatMap { $0.confidence >= threshold.value ? $0 : nil }
        let inGrid = inBeats.flatMap { $0.confidence >= threshold.value ? $0 : nil }

        var rate = 1.0
        var beatLocked = false
        if let outGrid, let inGrid {
            rate = foldRate(outGrid.bpm / inGrid.bpm)
            beatLocked = stretchAllowed(rate)
        }
        let barsAvailable = outGrid.map { Int(floor(min(runwaySec, fadeCap) / $0.barSec)) } ?? 0

        let probeOut = outGrid.map { naturalExit(out, grid: $0, audibleEnd: audibleEnd, blendIn: 8 * $0.barSec, lastPart: lastPart) }
            ?? max(0.0, audibleEnd - 10.0)
        let probeOutEnd = outGrid.map { probeOut + 8 * $0.barSec } ?? audibleEnd
        let probeIn = inGrid.map { naturalEntry(into, grid: $0, inSpan: 8 * $0.barSec) } ?? inStart
        let probeInEnd = probeIn + (inGrid.map { 8 * $0.barSec } ?? 10.0)

        let outSung = sungShare(windows: out.vocalWindows, from: probeOut, to: probeOutEnd) ?? 0.0
        let inSung = haveAnalysis ? (sungShare(windows: into.vocalWindows, from: probeIn, to: probeInEnd) ?? 0.0) : 0.0
        let rawOutConf = out.tailBeats?.confidence ?? (outUsable ? out.confidence : nil)
        let rawInConf = haveAnalysis ? (into.headBeats?.confidence ?? into.confidence) : nil
        let outConf = rawOutConf.flatMap { $0 >= 0.35 ? $0 : nil }
        let inConf = rawInConf.flatMap { $0 >= 0.35 ? $0 : nil }

        let keysClash: Bool = {
            guard haveAnalysis, let k1 = out.musicalKey, let k2 = into.musicalKey,
                  k1.confidence >= keyConfidenceThreshold, k2.confidence >= keyConfidenceThreshold else {
                return false
            }
            return k1.camelotScore(to: k2) == 0.0
        }()

        let facts = AutoMixPairFacts(
            haveAnalysis: haveAnalysis,
            outGrid: outGrid != nil,
            beatLocked: beatLocked,
            keysClash: keysClash,
            vocalClash: outSung > sungShareThreshold && inSung > sungShareThreshold,
            soft: haveAnalysis && (
                (outConf.map { $0 < threshold.softBeatConfidence } ?? false) ||
                (inConf.map { $0 < threshold.softBeatConfidence } ?? false)
            ),
            strongEntry: haveAnalysis && energyAt(into, grid: inGrid, at: probeIn) >= strongEntryThreshold,
            runwaySec: runwaySec,
            barsAvailable: barsAvailable,
            outId: outgoingID,
            inId: incomingID
        )

        var decision = AutoMixStrategy.select(facts)

        // 1. Gapless seam
        if decision.style.id == AutoMixStyleID.seam {
            let dur = decision.style.seconds ?? 0.08
            let mixOut = max(earliest, audibleEnd - dur)
            return buildPlan(
                style: decision.style, decision: decision,
                outgoing: out, incoming: into,
                mixOut: mixOut, mixIn: inStart, duration: dur,
                rate: 1.0, beatSec: nil, kind: .fallback
            )
        }

        // 2. Grid-aligned DJ styles
        if decision.style.onGrid, let outGrid {
            let style = decision.style
            var cap = min(style.bars ?? 8, 16, barsAvailable)
            if style.beatMatched {
                cap = min(cap, effectiveBlendBars(requested: cap, fromConf: outGrid.confidence, toConf: inGrid?.confidence ?? 0.0))
            }
            // Bound source consumption even during the final glide back to normal speed.
            let inputPerBar = outGrid.barSec * (1 - style.inStartsAt) * (style.beatMatched ? max(1, rate) : 1)
            var bars = barSteps.first { $0 <= cap && Double($0) * inputPerBar <= availableInput } ?? 0
            var blendIn = Double(bars) * outGrid.barSec

            let anchor = naturalExit(out, grid: outGrid, audibleEnd: audibleEnd, blendIn: blendIn, lastPart: lastPart)
            let latest = audibleEnd - endGuardSec - blendIn
            let offsets = [0, -1, 1, -2, 2].filter { abs($0) <= searchPhrases }
            let rawExits = offsets.map { anchor + Double($0) * outGrid.phraseSec }
            var exits = rawExits.filter { $0 >= 0 && $0 >= earliest - 1e-6 && $0 <= latest + 1e-6 }

            if exits.isEmpty {
                let x = outGrid.downbeatAtOrAfter(earliest)
                let room = audibleEnd - endGuardSec - x
                bars = barSteps.first(where: { $0 <= min(bars, Int(floor(room / outGrid.barSec))) }) ?? 0
                blendIn = Double(bars) * outGrid.barSec
                exits = bars > 0 ? [x] : []
            }

            if bars >= style.minBars, !exits.isEmpty {
                let durationSec = blendIn
                let inSpan = Double(bars) * inputPerBar
                let inAnchor: Double
                let entries: [Double]
                if style.beatMatched, let inGrid {
                    inAnchor = naturalEntry(into, grid: inGrid, inSpan: inSpan)
                    var unique: [Double] = []
                    for y in ([0, -1, 1].map { inAnchor + Double($0) * inGrid.phraseSec } + [inGrid.downbeatSec]) {
                        if y >= inGrid.downbeatSec - 1e-6 && !unique.contains(where: { abs($0 - y) < 1e-6 }) {
                            unique.append(y)
                        }
                    }
                    entries = unique.isEmpty ? [inGrid.downbeatSec] : unique
                } else {
                    inAnchor = inGrid?.downbeatSec ?? inStart
                    entries = [inAnchor]
                }

                var bestX = exits[0]
                var bestY = entries[0]
                var bestScore = -Double.infinity
                for x in exits {
                    let vOut = sungShare(windows: out.vocalWindows, from: x, to: x + blendIn) ?? 0.0
                    for y in entries {
                        let vIn = haveAnalysis ? (sungShare(windows: into.vocalWindows, from: y, to: y + inSpan) ?? 0.0) : 0.0
                        let score =
                            0.6 * (1.0 - abs(energyAt(out, grid: outGrid, at: x) - energyAt(into, grid: inGrid, at: y))) -
                            0.25 * min(1.0, abs(x - anchor) / scoreSpanSec) -
                            0.15 * min(1.0, abs(y - inAnchor) / scoreSpanSec) -
                            0.4 * vOut * vIn
                        if score > bestScore + 1e-9 {
                            bestX = x
                            bestY = y
                            bestScore = score
                        }
                    }
                }

                var mixIn = bestY
                let clamped = clampMixIn(mixIn, into: into, blendInputSec: inSpan, duration: inDur)
                if clamped < mixIn, let inGrid {
                    let over = mixIn - clamped
                    let byPhrase = mixIn - ceil(over / inGrid.phraseSec) * inGrid.phraseSec
                    let byBar = mixIn - ceil(over / inGrid.barSec) * inGrid.barSec
                    mixIn = byPhrase >= 0 ? byPhrase : (byBar >= 0 ? byBar : clamped)
                } else {
                    mixIn = clamped
                }

                return buildPlan(
                    style: style, decision: decision,
                    outgoing: out, incoming: into,
                    mixOut: bestX, mixIn: max(inStart, mixIn), duration: durationSec,
                    rate: style.beatMatched ? rate : 1.0,
                    beatSec: outGrid.beatSec,
                    kind: .smart
                )
            }
            decision.style = AutoMixStyles.style(.crossfade)
            decision.substitute = "no-room \(decision.selected.rawValue) → crossfade"
        }

        // 3. Off-grid styles (crossfade / soft-landing)
        let style = decision.style.onGrid ? AutoMixStyles.style(.crossfade) : decision.style
        let durationSec = max(0.5, min(style.seconds ?? 8.0, fadeCap, runwaySec, availableInput))
        let mixOut = max(0.0, audibleEnd - (style.id == AutoMixStyleID.crossfade ? 0.0 : endGuardSec) - durationSec)
        return buildPlan(
            style: style, decision: decision,
            outgoing: out, incoming: into,
            mixOut: mixOut, mixIn: inStart, duration: durationSec,
            rate: 1.0, beatSec: nil,
            kind: style.id == AutoMixStyleID.softLanding ? .smart : .fallback
        )
    }

    private static func buildPlan(
        style: AutoMixStyle,
        decision: AutoMixStrategyDecision,
        outgoing: AutoMixTrackAnalysis,
        incoming: AutoMixTrackAnalysis,
        mixOut: Double,
        mixIn: Double,
        duration: Double,
        rate: Double,
        beatSec: Double?,
        kind: AutoMixTransitionPlan.Kind
    ) -> AutoMixTransitionPlan {
        let gains = loudnessAlignmentScales(
            outgoing: outgoing, outgoingStart: mixOut,
            incoming: incoming, incomingStart: mixIn,
            duration: duration
        )
        var echoDelay: TimeInterval = 0
        if style.echoes, let beat = beatSec, beat > 0 {
            var d = beat
            while d > maxEchoSeconds { d /= 2.0 }
            echoDelay = d
        }
        return AutoMixTransitionPlan(
            kind: kind,
            outgoingStartTime: mixOut,
            incomingStartTime: mixIn,
            duration: duration,
            outgoingEndPlaybackRate: 1.0,
            incomingStartPlaybackRate: rate,
            outgoingEndGainScale: gains.outgoingEnd,
            incomingStartGainScale: gains.incomingStart,
            styleID: style.id,
            inStartDelay: style.inStartsAt * duration,
            beatSeconds: beatSec ?? 0,
            echoDelaySeconds: echoDelay,
            strategyReason: decision.why
        )
    }

    // MARK: - Helpers

    private static func stretchAllowed(_ rate: Double) -> Bool {
        rate >= 1.0 ? (rate - 1.0 <= maxSpeedUp) : (1.0 - rate <= maxSlowDown)
    }

    private static func foldRate(_ raw: Double) -> Double {
        [raw, raw / 2.0, raw * 2.0].min { abs($0 - 1.0) < abs($1 - 1.0) } ?? 1.0
    }

    private static func mapConfidence(_ raw: Double) -> Double {
        min(max((raw - 0.35) / 0.6, 0.0), 1.0)
    }

    private static func effectiveBlendBars(requested: Int, fromConf: Double, toConf: Double) -> Int {
        let conf = min(fromConf, toConf)
        if conf >= 0.6 { return requested }
        if conf >= 0.45 { return min(requested, 8) }
        return min(requested, 4)
    }

    private static func gridOf(_ side: AutoMixBeatSide?) -> MixGrid? {
        guard let side, side.bpm.isFinite, side.bpm > 0, let db = side.downbeats.first ?? side.beats.first else { return nil }
        return MixGrid(beatSec: 60.0 / side.bpm, downbeatSec: db, bpm: side.bpm, confidence: mapConfidence(side.confidence))
    }

    private static func wholeGrid(_ a: AutoMixTrackAnalysis) -> MixGrid? {
        guard a.bpm.isFinite, a.bpm > 0, let db = a.downbeats.first ?? a.beats.first else { return nil }
        return MixGrid(beatSec: 60.0 / a.bpm, downbeatSec: db, bpm: a.bpm, confidence: mapConfidence(a.confidence))
    }

    private static func transitionGrid(_ track: AutoMixTrackAnalysis, outgoing: Bool) -> MixGrid? {
        // The merged timeline may contain only the opposite end of the song.
        if track.headBeats != nil || track.tailBeats != nil {
            return gridOf(outgoing ? track.tailBeats : track.headBeats)
        }
        return wholeGrid(track)
    }

    private static func silenceFloor(_ a: AutoMixTrackAnalysis) -> Float? {
        guard let peak = a.levelWindows.compactMap({ $0.values.max() }).max(), peak > 0 else { return nil }
        return peak - Float(silenceDB / 60.0)
    }

    private static func soundStart(_ a: AutoMixTrackAnalysis) -> Double? {
        guard let floor = silenceFloor(a),
              let head = a.levelWindows.first(where: { $0.startTime <= levelEdgeSec }),
              let first = head.values.firstIndex(where: { $0 > 0 && $0 >= floor }) else { return nil }
        return head.startTime + Double(first) / head.frameRate
    }

    private static func soundEnd(_ a: AutoMixTrackAnalysis, duration: Double) -> Double? {
        guard let floor = silenceFloor(a),
              let tail = a.levelWindows.last(where: { $0.endTime >= duration - levelEdgeSec }),
              let last = tail.values.lastIndex(where: { $0 > 0 && $0 >= floor }) else { return nil }
        return min(duration, tail.startTime + Double(last + 1) / tail.frameRate)
    }

    private static func sungShare(windows: [AutoMixCurveWindow], from: Double, to: Double) -> Double? {
        guard !windows.isEmpty, to > from else { return nil }
        var sung = 0
        var count = 0
        var covered = 0.0
        for w in windows {
            let a = max(0, Int(ceil((from - w.startTime) * w.frameRate)))
            let b = min(w.values.count, Int(floor((to - w.startTime) * w.frameRate)))
            if b > a {
                for i in a..<b {
                    count += 1
                    if w.values[i] > vocalActiveThreshold { sung += 1 }
                }
                covered += Double(b - a) / w.frameRate
            }
        }
        return (count > 0 && covered >= (to - from) * 0.8) ? (Double(sung) / Double(count)) : nil
    }

    private static func energyAt(_ a: AutoMixTrackAnalysis, grid: MixGrid?, at t: Double) -> Double {
        let curve = a.energyCurve
        guard !curve.isEmpty else { return 0.5 }
        let window = grid.map { $0.beatSec * 16.0 } ?? 4.0
        func windowAt(_ k: Int) -> Double? {
            let from = Double(k) * window
            let to = from + window
            var sum = 0.0
            var n = 0
            for s in curve where s.time >= from && s.time < to {
                sum += s.energy
                n += 1
            }
            return n > 0 ? sum / Double(n) : nil
        }
        let last = Int((curve.last?.time ?? 0) / window)
        var peak = 0.0
        for k in 0...max(0, last) {
            if let v = windowAt(k), v > peak { peak = v }
        }
        guard peak > 0 else { return 0.5 }
        let k = min(max(Int(floor(t / window)), 0), max(0, last))
        let here = windowAt(k) ?? (curve.min(by: { abs($0.time - t) < abs($1.time - t) })?.energy ?? 0)
        return min(max(here / peak, 0.0), 1.0)
    }

    private static func naturalExit(
        _ out: AutoMixTrackAnalysis,
        grid: MixGrid,
        audibleEnd: Double,
        blendIn: Double,
        lastPart: Double
    ) -> Double {
        let outro = min(out.outroStartTime >= lastPart ? out.outroStartTime : audibleEnd, audibleEnd)
        return max(0.0, min(grid.phraseAtOrBefore(outro - blendIn), grid.phraseAtOrBefore(audibleEnd - blendIn - grid.barSec)))
    }

    private static func naturalEntry(_ into: AutoMixTrackAnalysis, grid: MixGrid, inSpan: Double) -> Double {
        let fullEnergy = grid.phraseAtOrAfter(max(into.introEndTime, grid.downbeatSec))
        return max(grid.downbeatSec, fullEnergy - inSpan)
    }

    private static func clampMixIn(_ mixIn: Double, into: AutoMixTrackAnalysis, blendInputSec: Double, duration: Double) -> Double {
        let safe = max(0.0, mixIn)
        guard duration > 0 else { return safe }
        let outro = (into.outroStartTime > 0 && into.outroStartTime <= duration) ? into.outroStartTime : duration
        return min(safe, max(0.0, outro - blendInputSec - inTailGuardSec))
    }

    // MARK: - Legacy & Shared Helpers

    static func harmonicTargetBeats(outgoing: AutoMixMusicalKey?, incoming: AutoMixMusicalKey?) -> Double {
        guard let a = outgoing, let b = incoming,
              a.confidence >= 0.55, b.confidence >= 0.55 else { return 32 }
        let distance = a.camelotDistance(to: b)
        if distance >= 3 { return 8 }
        if distance == 2 { return 16 }
        return 32
    }

    static func fixedPlan(outgoing: AnalyzedSong, incoming: AnalyzedSong) -> AutoMixTransitionPlan {
        let outgoingEnd = outgoing.track.trailingAudibleTime(duration: outgoing.duration)
        let incomingStart = incoming.track.leadingAudibleTime()
        let incomingAvailable = max(1, incoming.duration - incomingStart)
        let duration = min(8, max(1, outgoingEnd - 0.5), max(1, incomingAvailable - 0.5))
        let outgoingStart = max(0, outgoingEnd - duration)
        let gains = loudnessAlignmentScales(
            outgoing: outgoing.track, outgoingStart: outgoingStart,
            incoming: incoming.track, incomingStart: incomingStart,
            duration: duration
        )
        return AutoMixTransitionPlan(
            kind: .fallback, outgoingStartTime: outgoingStart,
            incomingStartTime: incomingStart, duration: duration,
            outgoingEndPlaybackRate: 1, incomingStartPlaybackRate: 1,
            outgoingEndGainScale: gains.outgoingEnd, incomingStartGainScale: gains.incomingStart,
            styleID: .crossfade
        )
    }

    static func fixedPlan(outgoingDuration: Double, incomingDuration: Double) -> AutoMixTransitionPlan {
        let end = min(max(outgoingDuration - 8, 1), outgoingDuration)
        let duration = min(8, end, max(incomingDuration - 1, 1))
        return AutoMixTransitionPlan(
            kind: .fallback, outgoingStartTime: max(0, end - duration),
            incomingStartTime: 0, duration: duration,
            outgoingEndPlaybackRate: 1, incomingStartPlaybackRate: 1,
            styleID: .crossfade
        )
    }

    static func loudnessAlignmentScales(
        outgoing: AutoMixTrackAnalysis, outgoingStart: TimeInterval,
        incoming: AutoMixTrackAnalysis, incomingStart: TimeInterval,
        duration: TimeInterval
    ) -> (outgoingEnd: Float, incomingStart: Float) {
        let window = min(max(duration, 2), 8)
        guard let outDB = meanAudibleLoudness(in: outgoing, from: max(0, outgoingStart - 4), duration: window),
              let inDB = meanAudibleLoudness(in: incoming, from: incomingStart, duration: window) else {
            return (1, 1)
        }
        let deltaDB = outDB - inDB
        guard abs(deltaDB) >= 0.75 else { return (1, 1) }
        if deltaDB < 0 {
            let attenuation = max(deltaDB, -6.0)
            return (1, Float(pow(10.0, attenuation / 20.0)))
        } else {
            let attenuation = max(-deltaDB, -6.0)
            return (Float(pow(10.0, attenuation / 20.0)), 1)
        }
    }

    private static func meanAudibleLoudness(
        in track: AutoMixTrackAnalysis, from start: TimeInterval, duration: TimeInterval
    ) -> Double? {
        guard !track.loudnessDecibels.isEmpty, duration > 0 else { return nil }
        let framesPerSecond = 50.0
        let first = max(0, Int(((start - track.regionStart) * framesPerSecond).rounded(.down)))
        let last = min(track.loudnessDecibels.count - 1, Int(((start + duration - track.regionStart) * framesPerSecond).rounded(.up)))
        guard first <= last else { return nil }
        var sum = 0.0
        var count = 0
        for index in first...last {
            let db = Double(track.loudnessDecibels[index])
            if db >= -50 {
                sum += db
                count += 1
            }
        }
        return count >= 10 ? sum / Double(count) : nil
    }
}

nonisolated enum AutoMixFadeEnvelope {
    static func gains(at progress: Double) -> (outgoing: Float, incoming: Float) {
        let p = min(max(progress, 0), 1)
        let angle = p * p * (3 - 2 * p) * .pi / 2
        return (Float(cos(angle)), Float(sin(angle)))
    }
}
