import AVFoundation
import Foundation
import LiveKit
import os

/// Watches the microphone audio that LiveKit captures (after processing, so a voice-processing mute
/// shows as zeros) and remembers when it last carried sound energy. Runs on the audio thread; the
/// call reads it under a lock.
final class EnergyMeter: AudioRenderer, @unchecked Sendable {
    private struct State {
        var lastBufferAt: TimeInterval?
        var lastEnergyAt: TimeInterval?
        var lastNonZeroAt: TimeInterval?
        var rmsDB: Float = LevelMath.floorDB
        var buffers: UInt64 = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    /// Below this level (dBFS) a buffer counts as "no sound". Room noise on a live microphone sits
    /// well above it; a muted or broken one sits at exact zero.
    static let energyFloorDB: Float = -75

    func render(pcmBuffer: AVAudioPCMBuffer) {
        guard let channel = pcmBuffer.floatChannelData?[0] else { return }
        let count = Int(pcmBuffer.frameLength)
        guard count > 0 else { return }
        let stats = LevelMath.stats(UnsafeBufferPointer(start: channel, count: count))
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock { state in
            state.lastBufferAt = now
            state.buffers &+= 1
            state.rmsDB = stats.rmsDB
            if !stats.allZero { state.lastNonZeroAt = now }
            if stats.rmsDB > Self.energyFloorDB { state.lastEnergyAt = now }
        }
    }

    struct Reading: Sendable {
        var buffers: UInt64
        var secondsSinceBuffer: TimeInterval?
        var secondsSinceEnergy: TimeInterval?
        var secondsSinceNonZero: TimeInterval?
        var rmsDB: Float
    }

    func read() -> Reading {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock { state in
            Reading(buffers: state.buffers,
                    secondsSinceBuffer: state.lastBufferAt.map { now - $0 },
                    secondsSinceEnergy: state.lastEnergyAt.map { now - $0 },
                    secondsSinceNonZero: state.lastNonZeroAt.map { now - $0 },
                    rmsDB: state.rmsDB)
        }
    }
}
