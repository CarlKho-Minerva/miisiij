import Foundation

/// Level-meter maths. Pure functions over float samples in the range -1...1.
enum LevelMath {
    /// The floor for dBFS readings. Exact digital silence reads as this value.
    static let floorDB: Float = -120
    /// A sample at or above this magnitude counts as clipped (about -0.01 dBFS).
    static let clipThreshold: Float = 0.999

    struct Stats: Sendable, Equatable {
        var rms: Float
        var peak: Float
        var frameCount: Int
        /// True when every sample is exactly zero.
        var allZero: Bool
        var clipped: Bool

        static let empty = Stats(rms: 0, peak: 0, frameCount: 0, allZero: true, clipped: false)

        var rmsDB: Float { LevelMath.decibels(rms) }
        var peakDB: Float { LevelMath.decibels(peak) }
    }

    static func stats(_ samples: UnsafeBufferPointer<Float>) -> Stats {
        guard !samples.isEmpty else { return .empty }
        var sumOfSquares: Float = 0
        var peak: Float = 0
        for sample in samples {
            let magnitude = abs(sample)
            sumOfSquares += sample * sample
            if magnitude > peak { peak = magnitude }
        }
        let rms = (sumOfSquares / Float(samples.count)).squareRoot()
        return Stats(rms: rms, peak: peak, frameCount: samples.count, allZero: peak == 0,
                     clipped: peak >= clipThreshold)
    }

    static func stats(_ samples: [Float]) -> Stats {
        samples.withUnsafeBufferPointer { stats($0) }
    }

    /// 20·log10(linear), floored at `floorDB`. Non-finite or non-positive input reads as the floor.
    static func decibels(_ linear: Float) -> Float {
        guard linear.isFinite, linear > 0 else { return floorDB }
        return max(floorDB, 20 * log10(linear))
    }

    /// Maps a dBFS value onto 0...1 for drawing a bar, with `minimumDB` at the left edge.
    static func meterFraction(db: Float, minimumDB: Float = -60) -> Double {
        guard db > minimumDB else { return 0 }
        return Double(min(1, (db - minimumDB) / -minimumDB))
    }

    /// Combines several buffer stats into one, weighting RMS by frame count.
    static func combine(_ items: [Stats]) -> Stats {
        let frames = items.reduce(0) { $0 + $1.frameCount }
        guard frames > 0 else { return .empty }
        let sumOfSquares = items.reduce(Float(0)) { $0 + $1.rms * $1.rms * Float($1.frameCount) }
        let peak = items.map(\.peak).max() ?? 0
        return Stats(rms: (sumOfSquares / Float(frames)).squareRoot(), peak: peak, frameCount: frames,
                     allZero: items.allSatisfy(\.allZero), clipped: items.contains(where: \.clipped))
    }
}

/// What the microphone has been delivering recently.
enum SignalState: Sendable, Equatable {
    /// The tap is installed but no buffer has arrived yet.
    case waitingForFirstBuffer
    /// Buffers stopped arriving this many seconds ago (or never arrived in this long).
    case noBuffers(seconds: Int)
    /// Buffers arrive but every sample has been exactly zero for this long. Something upstream
    /// (permission, a hardware mute, another app, a broken route) is feeding digital silence.
    case digitalZero(seconds: Int)
    /// Buffers carry a real noise floor but nothing louder than the quiet threshold for this long.
    /// The microphone works; the room is quiet or the microphone is far away.
    case quiet(seconds: Int)
    /// Recent buffers carried sound above the quiet threshold.
    case signal

    var sentence: String {
        switch self {
        case .waitingForFirstBuffer:
            return "Waiting for the first sound from the microphone."
        case .noBuffers(let seconds):
            return "The microphone has sent nothing at all for \(seconds) seconds. The audio pipeline has stalled."
        case .digitalZero(let seconds):
            return "For \(seconds) seconds the microphone has sent exact digital silence, not even room noise. Something is muting it before it reaches the app."
        case .quiet(let seconds):
            return "Quiet for \(seconds) seconds. The microphone is working, because it hears faint room noise, but nothing louder has reached it."
        case .signal:
            return "The microphone hears you."
        }
    }

    var isProblem: Bool {
        switch self {
        case .noBuffers, .digitalZero: return true
        default: return false
        }
    }
}

/// Distinguishes "no buffers", "buffers of exact zeros" and "a quiet but live microphone".
/// Feed it once per poll with the stats of the buffers that arrived since the last poll.
struct SignalWatchdog: Sendable {
    /// RMS below this counts as quiet. A live iPhone microphone in a quiet room sits around -70 to
    /// -55 dBFS; speech at arm's length is usually above -45 dBFS.
    var quietThresholdDB: Float = -55
    /// How long a condition must last before it is reported.
    var alarmAfter: TimeInterval = 3

    private var startedAt: TimeInterval?
    private var lastBufferAt: TimeInterval?
    private var lastNonZeroAt: TimeInterval?
    private var lastLoudAt: TimeInterval?

    init(quietThresholdDB: Float = -55, alarmAfter: TimeInterval = 3) {
        self.quietThresholdDB = quietThresholdDB
        self.alarmAfter = alarmAfter
    }

    mutating func reset() {
        startedAt = nil
        lastBufferAt = nil
        lastNonZeroAt = nil
        lastLoudAt = nil
    }

    /// - Parameters:
    ///   - batch: stats combined over the buffers that arrived since the previous call, or `nil`
    ///     when no buffer arrived.
    ///   - now: a monotonic time in seconds.
    mutating func ingest(_ batch: LevelMath.Stats?, at now: TimeInterval) -> SignalState {
        if startedAt == nil { startedAt = now }
        if let batch, batch.frameCount > 0 {
            lastBufferAt = now
            if !batch.allZero {
                lastNonZeroAt = now
                if batch.rmsDB >= quietThresholdDB { lastLoudAt = now }
            }
        }
        return state(at: now)
    }

    func state(at now: TimeInterval) -> SignalState {
        guard let startedAt else { return .waitingForFirstBuffer }
        guard let lastBufferAt else {
            let waited = now - startedAt
            return waited >= alarmAfter ? .noBuffers(seconds: Int(waited)) : .waitingForFirstBuffer
        }
        let sinceBuffer = now - lastBufferAt
        if sinceBuffer >= alarmAfter { return .noBuffers(seconds: Int(sinceBuffer)) }

        let sinceNonZero = now - (lastNonZeroAt ?? startedAt)
        if sinceNonZero >= alarmAfter { return .digitalZero(seconds: Int(sinceNonZero)) }

        let sinceLoud = now - (lastLoudAt ?? startedAt)
        if sinceLoud >= alarmAfter { return .quiet(seconds: Int(sinceLoud)) }
        return .signal
    }
}
