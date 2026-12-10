import XCTest
@testable import Miisiij

final class VoiceProtectionTests: XCTestCase {
    private func healthy(_ at: TimeInterval) -> ProtectionSample {
        ProtectionSample(at: at, roundTripMs: 60, concealedPercent: 0.2, lossOutPercent: 0, availableOutKbps: 2000)
    }

    private func series(_ samples: [ProtectionSample]) -> [ProtectionSample] { samples }

    func testDecisionTable() {
        typealias Row = (name: String, samples: [ProtectionSample], level: Int, lastChange: TimeInterval?, now: TimeInterval, expect: ProtectionDecision)
        let rows: [Row] = [
            ("all healthy at level 0 holds", [healthy(0), healthy(2), healthy(4)], 0, nil, 4, .hold),
            ("one bad sample holds",
             [healthy(0), ProtectionSample(at: 2, concealedPercent: 6)], 0, nil, 2, .hold),
            ("two samples with concealed audio over 3% step up",
             [ProtectionSample(at: 0, concealedPercent: 4), ProtectionSample(at: 2, concealedPercent: 5)], 0, nil, 2, .stepUp),
            ("round trip over 400 ms and rising steps up",
             [ProtectionSample(at: 0, roundTripMs: 300), ProtectionSample(at: 2, roundTripMs: 450), ProtectionSample(at: 4, roundTripMs: 700)],
             0, nil, 4, .stepUp),
            ("round trip high but falling holds",
             [ProtectionSample(at: 0, roundTripMs: 900), ProtectionSample(at: 2, roundTripMs: 700), ProtectionSample(at: 4, roundTripMs: 500)],
             0, nil, 4, .hold),
            ("outbound loss steps up",
             [ProtectionSample(at: 0, lossOutPercent: 8), ProtectionSample(at: 2, lossOutPercent: 9)], 1, 0, 6, .stepUp),
            ("available uplink under 300 kbit/s steps up",
             [ProtectionSample(at: 0, availableOutKbps: 250), ProtectionSample(at: 2, availableOutKbps: 180)], 0, nil, 2, .stepUp),
            ("steps are spaced at least 4 seconds apart",
             [ProtectionSample(at: 0, concealedPercent: 9), ProtectionSample(at: 2, concealedPercent: 9)], 1, 0, 2, .hold),
            ("never beyond level 3",
             [ProtectionSample(at: 0, concealedPercent: 9), ProtectionSample(at: 2, concealedPercent: 9)], 3, -100, 2, .hold),
            ("10 healthy seconds after the last change step down",
             (0...6).map { healthy(Double($0) * 2) }, 2, 0, 12, .stepDown),
            ("healthy, but the last change was 8 seconds ago, holds",
             (0...6).map { healthy(Double($0) * 2) }, 2, 4, 12, .hold),
            ("one unhealthy sample in the window holds",
             (0...5).map { healthy(Double($0) * 2) } + [ProtectionSample(at: 12, roundTripMs: 350)], 2, 0, 12, .hold),
            ("not enough history to cover 10 seconds holds",
             [healthy(8), healthy(10), healthy(12)], 1, 0, 12, .hold),
            ("level 0 never steps down", (0...6).map { healthy(Double($0) * 2) }, 0, nil, 12, .hold),
            ("no samples holds", [], 1, nil, 10, .hold),
        ]
        for row in rows {
            XCTAssertEqual(VoiceProtection.decide(samples: row.samples, level: row.level, lastChangeAt: row.lastChange, now: row.now),
                           row.expect, row.name)
        }
    }

    func testUplinkAndSentences() {
        XCTAssertTrue(VoiceProtection.uplinkIsTheProblem([ProtectionSample(at: 0, availableOutKbps: 200)]))
        XCTAssertTrue(VoiceProtection.uplinkIsTheProblem([ProtectionSample(at: 0, lossOutPercent: 7)]))
        XCTAssertFalse(VoiceProtection.uplinkIsTheProblem([ProtectionSample(at: 0, concealedPercent: 9)]))
        XCTAssertNil(VoiceProtection.sentence(level: 0, localCameraPaused: false))
        XCTAssertEqual(VoiceProtection.sentence(level: 1, localCameraPaused: false), "Weak network. Video reduced. Voice quality protected.")
        XCTAssertEqual(VoiceProtection.sentence(level: 3, localCameraPaused: false), "Video paused to keep your voice clear.")
        for level in 0...3 {
            for paused in [true, false] {
                let text = VoiceProtection.sentence(level: level, localCameraPaused: paused) ?? ""
                XCTAssertFalse(text.contains("!") || text.contains("\u{2014}") || text.contains("\u{2013}"))
            }
        }
    }

    /// A realistic run: the link degrades, protection climbs to 3 one step at a time, the link
    /// recovers, and protection comes back down one step per 10 healthy seconds.
    func testFullEpisodeClimbsAndRecoversStepwise() {
        var level = 0
        var lastChange: TimeInterval?
        var samples: [ProtectionSample] = []
        var levels: [Int] = []
        for tick in 0..<60 {
            let now = Double(tick) * 2
            let bad = (5..<20).contains(tick)
            samples.append(bad ? ProtectionSample(at: now, roundTripMs: 600 + tick * 50, concealedPercent: 8, lossOutPercent: 1, availableOutKbps: 250)
                               : healthy(now))
            samples.removeAll { now - $0.at > 16 }
            switch VoiceProtection.decide(samples: samples, level: level, lastChangeAt: lastChange, now: now) {
            case .stepUp: level += 1; lastChange = now
            case .stepDown: level -= 1; lastChange = now
            case .hold: break
            }
            levels.append(level)
        }
        XCTAssertEqual(levels.max(), 3)
        XCTAssertEqual(levels.last, 0)
        // Never jumps by more than one step between ticks.
        for (a, b) in zip(levels, levels.dropFirst()) { XCTAssertLessThanOrEqual(abs(a - b), 1) }
        // Restoring takes at least 10 seconds per step: 3 steps at 2-second ticks is 15 ticks or more.
        let lastBad = 19
        let backToZero = levels.firstIndex(where: { $0 == 0 && levels.firstIndex(of: 3)! < levels.firstIndex(of: $0)! }) ?? levels.lastIndex(of: 0)!
        _ = backToZero
        let firstZeroAfterBad = (lastBad..<levels.count).first { levels[$0] == 0 }!
        XCTAssertGreaterThanOrEqual(firstZeroAfterBad - lastBad, 15)
    }
}
