// Turns WebRTC statistics (RTCPeerConnection.getStats(), read per track
// through LiveKit) into the numbers on the connection health panel.
// Pure: it takes plain stats objects so it can be tested without a browser.

export type StatsLike = { id: string; type: string; timestamp?: number; [k: string]: unknown };

export interface Snapshot {
  /** Unix ms. */
  t: number;
  /** Stats from the sending side (our published tracks). */
  send: StatsLike[];
  /** Stats from the receiving side (tracks we subscribed to). */
  recv: StatsLike[];
}

export type CandidateType = "host" | "srflx" | "prflx" | "relay" | "unknown";

export interface Route {
  local: CandidateType;
  remote: CandidateType;
  protocol: "udp" | "tcp" | "unknown";
  /** Protocol between this device and the relay, if relayed. */
  relayProtocol: "udp" | "tcp" | "tls" | null;
}

export interface Health {
  rttMs: number | null;
  jitterMs: number | null;
  lossInPct: number | null;
  lossOutPct: number | null;
  availableOutKbps: number | null;
  audioInKbps: number | null;
  audioOutKbps: number | null;
  videoInKbps: number | null;
  videoOutKbps: number | null;
  audioCodec: string | null;
  videoCodecIn: string | null;
  videoCodecOut: string | null;
  videoOut: { width: number; height: number; fps: number } | null;
  videoIn: { width: number; height: number; fps: number } | null;
  freezeCount: number;
  freezeSecs: number;
  concealedSamples: number;
  /** Share of received audio that had to be made up, since the last sample. */
  concealedPct: number | null;
  audioPacketsIn: number;
  audioEnergyIn: number;
  route: Route | null;
  /** 0 to 4, for the four dots. */
  level: number;
}

const num = (v: unknown): number | null => (typeof v === "number" && Number.isFinite(v) ? v : null);
const str = (v: unknown): string | null => (typeof v === "string" ? v : null);

function byId(list: StatsLike[]): Map<string, StatsLike> {
  const m = new Map<string, StatsLike>();
  for (const s of list) m.set(s.id, s);
  return m;
}

function kindOf(s: StatsLike): string | null {
  return str(s.kind) ?? str(s.mediaType);
}

function codecName(all: Map<string, StatsLike>, s: StatsLike | undefined): string | null {
  if (!s) return null;
  const c = all.get(String(s.codecId ?? ""));
  const mime = c ? str(c.mimeType) : null;
  return mime ? mime.split("/")[1] ?? mime : null;
}

/** kbit/s from a byte counter between two snapshots of the same stats id. */
function rate(cur: StatsLike, prev: Map<string, StatsLike> | null, field: string, dtMs: number): number | null {
  if (!prev || dtMs <= 0) return null;
  const p = prev.get(cur.id);
  const a = num(cur[field]);
  const b = p ? num(p[field]) : null;
  if (a === null || b === null || a < b) return null;
  return ((a - b) * 8) / dtMs; // bytes over ms -> kbit/s
}

function sumOrNull(values: (number | null)[]): number | null {
  const v = values.filter((x): x is number => x !== null);
  return v.length ? v.reduce((a, b) => a + b, 0) : null;
}

function selectedPair(all: Map<string, StatsLike>): StatsLike | undefined {
  for (const s of all.values()) {
    if (s.type === "transport" && s.selectedCandidatePairId) {
      const p = all.get(String(s.selectedCandidatePairId));
      if (p) return p;
    }
  }
  let best: StatsLike | undefined;
  for (const s of all.values()) {
    if (s.type !== "candidate-pair") continue;
    if (s.selected === true) return s;
    if (s.nominated && s.state === "succeeded" && !best) best = s;
  }
  return best;
}

function candType(v: unknown): CandidateType {
  return v === "host" || v === "srflx" || v === "prflx" || v === "relay" ? v : "unknown";
}

export function routeOf(list: StatsLike[]): Route | null {
  const all = byId(list);
  const pair = selectedPair(all);
  if (!pair) return null;
  const local = all.get(String(pair.localCandidateId ?? ""));
  const remote = all.get(String(pair.remoteCandidateId ?? ""));
  const proto = str(local?.protocol) ?? str(remote?.protocol);
  const relayProto = str(local?.relayProtocol);
  return {
    local: candType(local?.candidateType),
    remote: candType(remote?.candidateType),
    protocol: proto === "udp" || proto === "tcp" ? proto : "unknown",
    relayProtocol: relayProto === "udp" || relayProto === "tcp" || relayProto === "tls" ? relayProto : null,
  };
}

export function qualityLevel(h: Pick<Health, "rttMs" | "lossInPct" | "lossOutPct" | "jitterMs">): number {
  const loss = Math.max(h.lossInPct ?? 0, h.lossOutPct ?? 0);
  const rtt = h.rttMs ?? 0;
  const jitter = h.jitterMs ?? 0;
  if (loss < 1 && rtt < 150 && jitter < 30) return 4;
  if (loss < 3 && rtt < 300 && jitter < 50) return 3;
  if (loss < 8 && rtt < 500 && jitter < 100) return 2;
  return 1;
}

export function deriveHealth(cur: Snapshot, prev: Snapshot | null): Health {
  const dt = prev ? cur.t - prev.t : 0;
  const send = byId(cur.send);
  const recv = byId(cur.recv);
  const prevSend = prev ? byId(prev.send) : null;
  const prevRecv = prev ? byId(prev.recv) : null;

  const outbound = [...send.values()].filter((s) => s.type === "outbound-rtp");
  const inbound = [...recv.values()].filter((s) => s.type === "inbound-rtp");
  const remoteInbound = [...send.values()].filter((s) => s.type === "remote-inbound-rtp");

  const outA = outbound.filter((s) => kindOf(s) === "audio");
  const outV = outbound.filter((s) => kindOf(s) === "video");
  const inA = inbound.filter((s) => kindOf(s) === "audio");
  const inV = inbound.filter((s) => kindOf(s) === "video");

  // Round trip: the media path's selected candidate pair, else RTCP.
  const pairs = [selectedPair(send), selectedPair(recv)].filter(Boolean) as StatsLike[];
  const pairRtt = pairs.map((p) => num(p.currentRoundTripTime)).find((v) => v !== null) ?? null;
  const rtcpRtt = remoteInbound.map((s) => num(s.roundTripTime)).find((v) => v !== null) ?? null;
  const rttSec = pairRtt ?? rtcpRtt;

  const jitters = inA.map((s) => num(s.jitter)).filter((v): v is number => v !== null);
  const jitterMs = jitters.length ? Math.max(...jitters) * 1000 : null;

  // Loss in: lost / (lost + received) over the interval, all inbound streams.
  let lossInPct: number | null = null;
  if (prevRecv) {
    let lost = 0;
    let got = 0;
    for (const s of inbound) {
      const p = prevRecv.get(s.id);
      if (!p) continue;
      lost += Math.max(0, (num(s.packetsLost) ?? 0) - (num(p.packetsLost) ?? 0));
      got += Math.max(0, (num(s.packetsReceived) ?? 0) - (num(p.packetsReceived) ?? 0));
    }
    if (lost + got > 0) lossInPct = (lost / (lost + got)) * 100;
    else if (inbound.length) lossInPct = 0;
  }
  const fractions = remoteInbound.map((s) => num(s.fractionLost)).filter((v): v is number => v !== null);
  const lossOutPct = fractions.length ? Math.max(...fractions) * 100 : null;

  const availBits = pairs.map((p) => num(p.availableOutgoingBitrate)).find((v) => v !== null) ?? null;

  const vOut = outV
    .map((s) => ({ w: num(s.frameWidth), h: num(s.frameHeight), f: num(s.framesPerSecond) }))
    .filter((v) => v.w && v.h)
    .sort((a, b) => (b.w ?? 0) * (b.h ?? 0) - (a.w ?? 0) * (a.h ?? 0))[0];
  const vIn = inV
    .map((s) => ({ w: num(s.frameWidth), h: num(s.frameHeight), f: num(s.framesPerSecond) }))
    .filter((v) => v.w && v.h)[0];

  let concealedPct: number | null = null;
  if (prevRecv) {
    let concealed = 0;
    let total = 0;
    for (const s of inA) {
      const p = prevRecv.get(s.id);
      if (!p) continue;
      concealed += Math.max(0, (num(s.concealedSamples) ?? 0) - (num(p.concealedSamples) ?? 0));
      total += Math.max(0, (num(s.totalSamplesReceived) ?? 0) - (num(p.totalSamplesReceived) ?? 0));
    }
    if (total > 0) concealedPct = (concealed / total) * 100;
  }

  const partial = {
    rttMs: rttSec !== null ? rttSec * 1000 : null,
    jitterMs,
    lossInPct,
    lossOutPct,
  };

  return {
    ...partial,
    availableOutKbps: availBits !== null ? availBits / 1000 : null,
    audioInKbps: sumOrNull(inA.map((s) => rate(s, prevRecv, "bytesReceived", dt))),
    audioOutKbps: sumOrNull(outA.map((s) => rate(s, prevSend, "bytesSent", dt))),
    videoInKbps: sumOrNull(inV.map((s) => rate(s, prevRecv, "bytesReceived", dt))),
    videoOutKbps: sumOrNull(outV.map((s) => rate(s, prevSend, "bytesSent", dt))),
    audioCodec: codecName(send, outA[0]) ?? codecName(recv, inA[0]),
    videoCodecIn: codecName(recv, inV[0]),
    videoCodecOut: codecName(send, outV[0]),
    videoOut: vOut ? { width: vOut.w!, height: vOut.h!, fps: vOut.f ?? 0 } : null,
    videoIn: vIn ? { width: vIn.w!, height: vIn.h!, fps: vIn.f ?? 0 } : null,
    freezeCount: inV.reduce((a, s) => a + (num(s.freezeCount) ?? 0), 0),
    freezeSecs: inV.reduce((a, s) => a + (num(s.totalFreezesDuration) ?? 0), 0),
    concealedSamples: inA.reduce((a, s) => a + (num(s.concealedSamples) ?? 0), 0),
    concealedPct,
    audioPacketsIn: inA.reduce((a, s) => a + (num(s.packetsReceived) ?? 0), 0),
    audioEnergyIn: inA.reduce((a, s) => a + (num(s.totalAudioEnergy) ?? 0), 0),
    route: routeOf(cur.send) ?? routeOf(cur.recv),
    level: inbound.length || outbound.length ? qualityLevel(partial) : 0,
  };
}

/** One-line meanings shown beside each number on the health panel. */
export const MEANINGS: Record<string, string> = {
  rtt: "How long a signal takes to reach the call server and come back.",
  jitter: "How unevenly audio packets arrive. Lower is smoother.",
  lossIn: "Share of the other side's packets that never reached you.",
  lossOut: "Share of your packets that never reached the call server.",
  available: "How much the network says you can send right now.",
  audioIn: "Audio you are receiving.",
  audioOut: "Audio you are sending.",
  videoIn: "Video you are receiving.",
  videoOut: "Video you are sending.",
  codec: "The compression format for audio and video.",
  resolutionOut: "Size and frame rate of the video you send.",
  resolutionIn: "Size and frame rate of the video you receive.",
  freezes: "Times the video you receive stopped, and for how long in total.",
  concealed: "Audio the browser had to make up because packets were late or lost.",
  route: "How your device reaches the call server. Direct is best; relay adds a hop.",
  reconnects: "Times the call had to reconnect.",
  firstAudio: "Time from answering to hearing the first sound.",
  firstVideo: "Time from answering to seeing the first picture.",
};

export function routeWords(r: Route | null): string {
  if (!r) return "Not connected yet";
  const kind =
    r.local === "relay" || r.remote === "relay"
      ? "Through a relay"
      : r.local === "host" && r.remote === "host"
        ? "Direct, same network"
        : "Direct, across the internet";
  return `${kind}, ${r.protocol === "unknown" ? "unknown protocol" : r.protocol.toUpperCase()}${
    r.relayProtocol ? ` (relay over ${r.relayProtocol.toUpperCase()})` : ""
  }`;
}
