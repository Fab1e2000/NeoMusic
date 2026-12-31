// Transition styles and strategy selection adapted from BitChord (GPL-3.0). See AutoMixNotices.txt.
import Foundation

nonisolated enum AutoMixStyleID: String, CaseIterable, Codable, Sendable {
    case seam = "seam"
    case crossfade = "crossfade"
    case softLanding = "soft-landing"
    case filterHandover = "filter-handover"
    case echoOut = "echo-out"
    case bassSwap = "bass-swap"
    case filterSweep = "filter-sweep"
    case earlyHandover = "early-handover"
    case quickSwap = "quick-swap"
    case beatEchoOut = "beat-echo-out"

    var localizedName: String {
        switch self {
        case .seam: "无缝衔接"
        case .crossfade: "交叉淡化"
        case .softLanding: "柔和落点"
        case .filterHandover: "高低通交接"
        case .echoOut: "回声淡出"
        case .bassSwap: "低音接力"
        case .filterSweep: "滤波扫频"
        case .earlyHandover: "提前接管"
        case .quickSwap: "短促快切"
        case .beatEchoOut: "踩拍回声切歌"
        }
    }
}

nonisolated enum AutoMixLane: Hashable, Sendable {
    case gain, low, mid, high, hp, lp, echo
}

nonisolated enum AutoMixEase: Sendable {
    case linear, easeIn, easeOut, cos, sin
}

nonisolated struct AutoMixKey: Sendable {
    let at: Double
    let value: Double
    let ease: AutoMixEase

    init(_ at: Double, _ value: Double, _ ease: AutoMixEase = .linear) {
        self.at = at
        self.value = value
        self.ease = ease
    }
}

nonisolated struct AutoMixStyle: Sendable {
    let id: AutoMixStyleID
    let name: String
    let beatMatched: Bool
    let onGrid: Bool
    let bars: Int?
    let minBars: Int
    let seconds: Double?
    let inStartsAt: Double
    let bassSwapAt: Double?
    let out: [AutoMixLane: [AutoMixKey]]
    let into: [AutoMixLane: [AutoMixKey]]

    var usesFilters: Bool {
        out[.hp] != nil || out[.lp] != nil || into[.hp] != nil || into[.lp] != nil
    }

    var echoes: Bool { out[.echo] != nil }
}

nonisolated enum AutoMixStyles {
    static let kill: Double = -12.0
    static let softKill: Double = -9.0
    static let openLow: Double = 20.0
    static let openHigh: Double = 20000.0

    private static let equalOut = [AutoMixKey(0.0, 1.0), AutoMixKey(1.0, 0.0, .cos)]
    private static let equalIn = [AutoMixKey(0.0, 0.0), AutoMixKey(1.0, 1.0, .sin)]

    private static func bassSwapOut(at: Double, width: Double, depth: Double = kill) -> [AutoMixKey] {
        [AutoMixKey(0.0, 0.0), AutoMixKey(at - width / 2, 0.0), AutoMixKey(at + width / 2, depth)]
    }

    private static func bassSwapIn(at: Double, width: Double, depth: Double = kill) -> [AutoMixKey] {
        [AutoMixKey(0.0, depth), AutoMixKey(at - width / 2, depth), AutoMixKey(at + width / 2, 0.0)]
    }

    static let all: [AutoMixStyleID: AutoMixStyle] = {
        let list: [AutoMixStyle] = [
            AutoMixStyle(
                id: .seam, name: "gapless", beatMatched: false, onGrid: false,
                bars: nil, minBars: 0, seconds: 0.08, inStartsAt: 0.0, bassSwapAt: nil,
                out: [.gain: [AutoMixKey(0.0, 1.0), AutoMixKey(1.0, 0.0)]],
                into: [.gain: [AutoMixKey(0.0, 0.0), AutoMixKey(1.0, 1.0)]]
            ),
            AutoMixStyle(
                id: .crossfade, name: "crossfade", beatMatched: false, onGrid: false,
                bars: nil, minBars: 0, seconds: 8.0, inStartsAt: 0.0, bassSwapAt: nil,
                out: [.gain: equalOut],
                into: [.gain: equalIn]
            ),
            AutoMixStyle(
                id: .softLanding, name: "soft landing", beatMatched: false, onGrid: false,
                bars: nil, minBars: 0, seconds: 10.0, inStartsAt: 0.0, bassSwapAt: nil,
                out: [.gain: [AutoMixKey(0.0, 1.0), AutoMixKey(0.6, 0.75), AutoMixKey(1.0, 0.0, .cos)]],
                into: [
                    .gain: [AutoMixKey(0.0, 0.0), AutoMixKey(1.0, 1.0, .easeIn)],
                    .low: [AutoMixKey(0.0, -6.0), AutoMixKey(0.7, -6.0), AutoMixKey(1.0, 0.0)],
                ]
            ),
            AutoMixStyle(
                id: .filterHandover, name: "filter handover", beatMatched: false, onGrid: true,
                bars: 8, minBars: 2, seconds: nil, inStartsAt: 0.0, bassSwapAt: 0.5,
                out: [
                    .gain: equalOut,
                    .hp: [AutoMixKey(0.0, openLow), AutoMixKey(1.0, 1800.0)],
                    .low: bassSwapOut(at: 0.5, width: 0.125),
                ],
                into: [
                    .gain: equalIn,
                    .lp: [AutoMixKey(0.0, 350.0), AutoMixKey(1.0, openHigh)],
                    .low: bassSwapIn(at: 0.5, width: 0.125),
                ]
            ),
            AutoMixStyle(
                id: .echoOut, name: "echo out", beatMatched: false, onGrid: true,
                bars: 4, minBars: 2, seconds: nil, inStartsAt: 0.4, bassSwapAt: nil,
                out: [
                    .echo: [AutoMixKey(0.0, 0.0), AutoMixKey(0.25, 0.0), AutoMixKey(0.45, 0.8), AutoMixKey(0.65, 0.0)],
                    .gain: [AutoMixKey(0.0, 1.0), AutoMixKey(0.25, 1.0), AutoMixKey(0.45, 0.7), AutoMixKey(0.65, 0.0, .cos)],
                    .hp: [AutoMixKey(0.0, openLow), AutoMixKey(0.25, openLow), AutoMixKey(0.45, 400.0, .easeIn)],
                ],
                into: [
                    .gain: [AutoMixKey(0.0, 0.0), AutoMixKey(0.4, 0.0), AutoMixKey(0.7, 1.0, .sin)],
                    .low: [AutoMixKey(0.0, kill), AutoMixKey(0.6, kill), AutoMixKey(0.8, 0.0)],
                ]
            ),
            AutoMixStyle(
                id: .bassSwap, name: "bass swap", beatMatched: true, onGrid: true,
                bars: 16, minBars: 8, seconds: nil, inStartsAt: 0.0, bassSwapAt: 0.5,
                out: [
                    .gain: equalOut,
                    .low: bassSwapOut(at: 0.5, width: 0.0625),
                    .high: [AutoMixKey(0.0, 0.0), AutoMixKey(1.0, -8.0)],
                ],
                into: [
                    .gain: equalIn,
                    .low: bassSwapIn(at: 0.5, width: 0.0625),
                    .high: [AutoMixKey(0.0, -8.0), AutoMixKey(1.0, 0.0)],
                ]
            ),
            AutoMixStyle(
                id: .filterSweep, name: "filter sweep", beatMatched: true, onGrid: true,
                bars: 8, minBars: 8, seconds: nil, inStartsAt: 0.0, bassSwapAt: 0.5,
                out: [
                    .gain: [AutoMixKey(0.0, 1.0), AutoMixKey(0.5, 0.9), AutoMixKey(1.0, 0.0, .cos)],
                    .hp: [AutoMixKey(0.0, openLow), AutoMixKey(0.5, openLow), AutoMixKey(1.0, 1800.0, .easeIn)],
                    .low: bassSwapOut(at: 0.5, width: 0.125),
                ],
                into: [
                    .gain: [AutoMixKey(0.0, 0.0), AutoMixKey(0.5, 0.85, .sin), AutoMixKey(1.0, 1.0)],
                    .lp: [AutoMixKey(0.0, 400.0), AutoMixKey(0.6, openHigh, .easeOut)],
                    .low: bassSwapIn(at: 0.5, width: 0.125),
                ]
            ),
            AutoMixStyle(
                id: .earlyHandover, name: "early handover", beatMatched: true, onGrid: true,
                bars: 8, minBars: 8, seconds: nil, inStartsAt: 0.0, bassSwapAt: 0.3,
                out: [
                    .gain: [AutoMixKey(0.0, 1.0), AutoMixKey(0.3, 0.8), AutoMixKey(1.0, 0.0, .cos)],
                    .low: bassSwapOut(at: 0.3, width: 0.125),
                    .high: [AutoMixKey(0.0, 0.0), AutoMixKey(1.0, -10.0)],
                ],
                into: [
                    .gain: [AutoMixKey(0.0, 0.0), AutoMixKey(0.3, 1.0, .sin)],
                    .low: bassSwapIn(at: 0.3, width: 0.125),
                ]
            ),
            AutoMixStyle(
                id: .quickSwap, name: "quick swap", beatMatched: true, onGrid: true,
                bars: 4, minBars: 1, seconds: nil, inStartsAt: 0.0, bassSwapAt: 0.5,
                out: [
                    .gain: equalOut,
                    .low: bassSwapOut(at: 0.5, width: 0.2, depth: softKill),
                    .mid: [AutoMixKey(0.0, 0.0), AutoMixKey(1.0, -6.0)],
                ],
                into: [
                    .gain: equalIn,
                    .low: bassSwapIn(at: 0.5, width: 0.2, depth: softKill),
                ]
            ),
            AutoMixStyle(
                id: .beatEchoOut, name: "echo out on the beat", beatMatched: true, onGrid: true,
                bars: 4, minBars: 2, seconds: nil, inStartsAt: 0.0, bassSwapAt: 0.5,
                out: [
                    .echo: [AutoMixKey(0.0, 0.0), AutoMixKey(0.3, 0.0), AutoMixKey(0.5, 0.75), AutoMixKey(0.6, 0.0)],
                    .gain: [AutoMixKey(0.0, 1.0), AutoMixKey(0.5, 1.0), AutoMixKey(0.6, 0.0, .easeIn)],
                    .hp: [AutoMixKey(0.0, openLow), AutoMixKey(0.3, openLow), AutoMixKey(0.55, 500.0, .easeIn)],
                ],
                into: [
                    .gain: [AutoMixKey(0.0, 0.0), AutoMixKey(0.4, 0.3), AutoMixKey(0.6, 1.0, .sin)],
                    .low: [AutoMixKey(0.0, kill), AutoMixKey(0.45, kill), AutoMixKey(0.55, 0.0)],
                ]
            ),
        ]
        return Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    }()

    static func style(_ id: AutoMixStyleID) -> AutoMixStyle {
        all[id]!
    }

    static func rest(_ lane: AutoMixLane) -> Double {
        switch lane {
        case .gain: 1.0
        case .low, .mid, .high, .echo: 0.0
        case .hp: openLow
        case .lp: openHigh
        }
    }

    private static func shape(_ ease: AutoMixEase, _ u: Double) -> Double {
        switch ease {
        case .easeIn: u * u
        case .easeOut: 1.0 - (1.0 - u) * (1.0 - u)
        case .sin: Darwin.sin(u * .pi / 2.0)
        case .cos: 1.0 - Darwin.cos(u * .pi / 2.0)
        case .linear: u
        }
    }

    static func laneValue(_ lane: AutoMixLane, keys: [AutoMixKey]?, at rawX: Double) -> Double {
        guard let keys, !keys.isEmpty else { return rest(lane) }
        let x = min(max(rawX, 0.0), 1.0)
        if x <= keys[0].at { return keys[0].value }
        for i in 1..<keys.count {
            let a = keys[i - 1]
            let b = keys[i]
            if x > b.at { continue }
            let span = b.at - a.at
            let u = span > 0 ? shape(b.ease, (x - a.at) / span) : 1.0
            if lane == .hp || lane == .lp {
                return exp(log(a.value) + (log(b.value) - log(a.value)) * u)
            }
            return a.value + (b.value - a.value) * u
        }
        return keys[keys.count - 1].value
    }

    static func value(style: AutoMixStyle, outgoing: Bool, lane: AutoMixLane, at x: Double) -> Double {
        let lanes = outgoing ? style.out : style.into
        return laneValue(lane, keys: lanes[lane], at: x)
    }
}

nonisolated struct AutoMixPairFacts: Sendable {
    let haveAnalysis: Bool
    let outGrid: Bool
    let beatLocked: Bool
    let keysClash: Bool
    let vocalClash: Bool
    let soft: Bool
    let strongEntry: Bool
    let runwaySec: Double
    let barsAvailable: Int
    let outId: String
    let inId: String
}

nonisolated struct AutoMixStrategyDecision: Sendable {
    var style: AutoMixStyle
    let selected: AutoMixStyleID
    let strategy: String
    let why: String
    var substitute: String? = nil
}

nonisolated enum AutoMixStrategy {
    static let minRunwaySec: Double = 1.5

    static func pairHash(outId: String, inId: String) -> UInt32 {
        var h: UInt32 = 5381
        for b in "\(outId):\(inId)".utf8 {
            h = ((h &<< 5) &+ h &+ UInt32(b))
        }
        return h
    }

    private static func pick(candidates: [(AutoMixStyleID, Int)], facts: AutoMixPairFacts) -> AutoMixStyleID {
        let usable = candidates.filter { id, weight in
            let style = AutoMixStyles.style(id)
            return weight > 0 && (!style.onGrid || style.minBars <= facts.barsAvailable)
        }
        guard !usable.isEmpty else { return candidates[0].0 }
        let top = usable.map(\.1).max() ?? 0
        let tied = usable.filter { $0.1 == top }
        if tied.count == 1 { return tied[0].0 }
        let index = Int(pairHash(outId: facts.outId, inId: facts.inId) % UInt32(tied.count))
        return tied[index].0
    }

    static func select(_ facts: AutoMixPairFacts) -> AutoMixStrategyDecision {
        if facts.runwaySec < minRunwaySec {
            let tenths = Double(Int(facts.runwaySec * 10)) / 10.0
            return AutoMixStrategyDecision(
                style: AutoMixStyles.style(.seam),
                selected: .seam,
                strategy: "refused",
                why: "\(tenths) s left: gapless"
            )
        }
        if !facts.haveAnalysis {
            return AutoMixStrategyDecision(
                style: AutoMixStyles.style(.crossfade),
                selected: .crossfade,
                strategy: "fallback",
                why: "not analysed in time"
            )
        }

        let strategies: [(name: String, why: String, applies: Bool, candidates: [(AutoMixStyleID, Int)])] = [
            (
                "groove",
                "one tempo, keys and vocals clear",
                facts.beatLocked && !facts.soft && !facts.keysClash && !facts.vocalClash,
                [(.bassSwap, 2), (.filterSweep, 2), (.earlyHandover, facts.strongEntry ? 3 : 1)]
            ),
            (
                "groove-clash",
                "one tempo, but the keys or the vocals clash: kept short",
                facts.beatLocked && !facts.soft,
                [(.beatEchoOut, facts.vocalClash ? 2 : 1), (.quickSwap, facts.vocalClash ? 1 : 2)]
            ),
            (
                "phrase",
                "tempi too far apart to match: placed on the phrase",
                facts.outGrid && !facts.soft,
                (facts.vocalClash || facts.keysClash)
                    ? [(.echoOut, 2), (.filterHandover, 1)]
                    : [(.filterHandover, 2), (.echoOut, 1)]
            ),
            (
                "soft",
                "a loose pulse: no beat mix",
                facts.soft,
                [(.softLanding, 1)]
            ),
        ]

        for entry in strategies where entry.applies {
            let selected = pick(candidates: entry.candidates, facts: facts)
            var style = AutoMixStyles.style(selected)
            var substitute: String? = nil
            if style.onGrid && style.minBars > facts.barsAvailable {
                let quickSwapMin = AutoMixStyles.style(.quickSwap).minBars
                let shorter: AutoMixStyleID = (style.beatMatched && facts.barsAvailable >= quickSwapMin) ? .quickSwap : .crossfade
                substitute = "short-runway \(selected.rawValue) → \(shorter.rawValue)"
                style = AutoMixStyles.style(shorter)
            }
            return AutoMixStrategyDecision(
                style: style,
                selected: selected,
                strategy: entry.name,
                why: entry.why,
                substitute: substitute
            )
        }

        return AutoMixStrategyDecision(
            style: AutoMixStyles.style(.crossfade),
            selected: .crossfade,
            strategy: "fallback",
            why: facts.outGrid ? "no strategy fits" : "this song has no beat grid at its end"
        )
    }
}
