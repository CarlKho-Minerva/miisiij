import { describe, expect, it } from "vitest";
import { deriveHealth, qualityLevel, routeOf, routeWords, type Snapshot, type StatsLike } from "./stats";

function snap(t: number, sent: number, got: number, lost: number, energy: number, extra: StatsLike[] = []): Snapshot {
  const send: StatsLike[] = [
    { id: "T1", type: "transport", selectedCandidatePairId: "CP1" },
    { id: "CP1", type: "candidate-pair", localCandidateId: "L1", remoteCandidateId: "R1", currentRoundTripTime: 0.042, availableOutgoingBitrate: 1_500_000 },
    { id: "L1", type: "local-candidate", candidateType: "srflx", protocol: "udp" },
    { id: "R1", type: "remote-candidate", candidateType: "host", protocol: "udp" },
    { id: "OA", type: "outbound-rtp", kind: "audio", bytesSent: sent, codecId: "CO" },
    { id: "CO", type: "codec", mimeType: "audio/opus" },
    { id: "RI", type: "remote-inbound-rtp", kind: "audio", fractionLost: 0.02, roundTripTime: 0.05 },
    { id: "OV", type: "outbound-rtp", kind: "video", bytesSent: sent * 10, frameWidth: 1280, frameHeight: 720, framesPerSecond: 30, codecId: "CV" },
    { id: "OV2", type: "outbound-rtp", kind: "video", bytesSent: sent, frameWidth: 320, frameHeight: 180, framesPerSecond: 15, codecId: "CV" },
    { id: "CV", type: "codec", mimeType: "video/VP8" },
  ];
  const recv: StatsLike[] = [
    { id: "IA", type: "inbound-rtp", kind: "audio", bytesReceived: got * 100, packetsReceived: got, packetsLost: lost, jitter: 0.012, concealedSamples: lost * 960, totalSamplesReceived: got * 960, totalAudioEnergy: energy },
    ...extra,
  ];
  return { t, send, recv };
}

describe("deriveHealth", () => {
  it("reads round trip, jitter, codecs, route and the largest sent layer", () => {
    const h = deriveHealth(snap(1000, 1000, 50, 0, 0.1), null);
    expect(h.rttMs).toBeCloseTo(42);
    expect(h.jitterMs).toBeCloseTo(12);
    expect(h.audioCodec).toBe("opus");
    expect(h.videoCodecOut).toBe("VP8");
    expect(h.videoOut).toEqual({ width: 1280, height: 720, fps: 30 });
    expect(h.route).toEqual({ local: "srflx", remote: "host", protocol: "udp", relayProtocol: null });
    expect(h.lossOutPct).toBeCloseTo(2);
    expect(h.availableOutKbps).toBe(1500);
    expect(h.audioOutKbps).toBeNull(); // needs two samples
  });
  it("derives bitrates and loss between two samples", () => {
    const a = snap(0, 0, 0, 0, 0);
    const b = snap(2000, 10_000, 98, 2, 0.5);
    const h = deriveHealth(b, a);
    expect(h.audioOutKbps).toBeCloseTo(40); // 10 000 bytes over 2 s
    expect(h.audioInKbps).toBeCloseTo((9800 * 8) / 2000);
    expect(h.lossInPct).toBeCloseTo(2);
    expect(h.concealedPct).toBeCloseTo((2 * 960 * 100) / (98 * 960));
    expect(h.audioPacketsIn).toBe(98);
    expect(h.audioEnergyIn).toBe(0.5);
  });
  it("ignores counters that went backwards (a restarted stream)", () => {
    const h = deriveHealth(snap(2000, 100, 10, 0, 0), snap(0, 5000, 10, 0, 0));
    expect(h.audioOutKbps).toBeNull();
  });
  it("is level 0 with no media at all", () => {
    expect(deriveHealth({ t: 0, send: [], recv: [] }, null).level).toBe(0);
  });
});

describe("qualityLevel", () => {
  it("maps conditions to four dots", () => {
    expect(qualityLevel({ rttMs: 40, lossInPct: 0, lossOutPct: 0, jitterMs: 5 })).toBe(4);
    expect(qualityLevel({ rttMs: 200, lossInPct: 2, lossOutPct: 0, jitterMs: 20 })).toBe(3);
    expect(qualityLevel({ rttMs: 400, lossInPct: 5, lossOutPct: 0, jitterMs: 60 })).toBe(2);
    expect(qualityLevel({ rttMs: 900, lossInPct: 20, lossOutPct: 0, jitterMs: 200 })).toBe(1);
  });
});

describe("routes", () => {
  it("names relayed and direct paths in words", () => {
    const relayed = routeOf([
      { id: "CP", type: "candidate-pair", selected: true, localCandidateId: "L", remoteCandidateId: "R" },
      { id: "L", type: "local-candidate", candidateType: "relay", protocol: "udp", relayProtocol: "tls" },
      { id: "R", type: "remote-candidate", candidateType: "host", protocol: "udp" },
    ]);
    expect(routeWords(relayed)).toBe("Through a relay, UDP (relay over TLS)");
    expect(routeWords(null)).toBe("Not connected yet");
  });
});
