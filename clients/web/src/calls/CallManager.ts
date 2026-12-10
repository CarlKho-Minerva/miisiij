// Runs calls: signalling through the engine, media through LiveKit with
// end-to-end encryption required, and everything the call screen shows
// (who is there, whether it is encrypted, whether you can be heard, the
// health numbers). The UI reads `ui` through useCall().
//
// Interop with the iPhone app: the "can they hear me" heartbeat is a
// reliable LiveKit data message on topic `miisiij.hb`, every 2 seconds,
// UTF-8 JSON {"v":1,"rx_audio_age_ms":n,"mic":"on"|"muted"|"blocked"|"silent","per":{identity:n}}.
// `per` is optional. Unknown fields and topics are ignored.

import {
  ConnectionQuality,
  ConnectionState,
  DisconnectReason,
  LocalAudioTrack,
  LocalVideoTrack,
  MediaDeviceFailure,
  Room,
  RoomEvent,
  ScreenSharePresets,
  Track,
  VideoPresets,
  VideoQuality,
  isE2EESupported,
  type LocalTrackPublication,
  type Participant,
  type RemoteParticipant,
  type RemoteTrack,
  type RemoteTrackPublication,
} from "livekit-client";
import E2EEWorker from "livekit-client/e2ee-worker?worker";
import { useSyncExternalStore } from "react";
import type { EngineClient } from "../core/client";
import type { CallView, Conversation } from "../core/types";
import { deriveHealth, type Health, type Snapshot, type StatsLike } from "../lib/stats";
import { deviceKind, randomRecordId, verdictOf, type CallRecord, type DiagEvent, type DiagEventType } from "../lib/diagnostics";
import { getPrefs } from "../settings/prefs";
import { getState, notify } from "../state/store";
import { CallKeyProvider } from "./keyProvider";
import { newProtection, protectionPause, protectionStep, protectionWords, type ProtectionState } from "../lib/protection";
import { saveRecord } from "./diagStore";
import { playHangupSound, playRingback, playRingtone } from "./ringtone";

export type MicState = "starting" | "on" | "muted" | "blocked" | "failed" | "none";
export type CameraState = "off" | "starting" | "on" | "blocked" | "failed";
export type CallPhaseUi = "ringing" | "outgoing" | "connecting" | "active" | "ended" | "failed";

export interface PeerView {
  identity: string;
  userId: string;
  name: string;
  member: boolean;
  audio: RemoteTrack | null;
  video: RemoteTrack | null;
  screen: RemoteTrack | null;
  speaking: boolean;
  quality: number;
  audioMuted: boolean;
  /** The peer's own microphone state from its heartbeat. */
  peerMic: string | null;
  decryptFailures: number;
}

export interface CallAlert {
  id: string;
  tone: "bad" | "warn" | "info";
  text: string;
  action?: { label: string; run: () => void };
}

export interface CallUi {
  callId: string;
  convId: string;
  title: string;
  group: boolean;
  video: boolean;
  incoming: boolean;
  phase: CallPhaseUi;
  e2ee: "pending" | "verified" | "failed";
  connection: "connecting" | "connected" | "reconnecting" | "disconnected";
  quality: number;
  activeSince: number | null;
  peers: PeerView[];
  members: number;
  mic: MicState;
  micSilentSecs: number;
  camera: CameraState;
  cameraTrack: LocalVideoTrack | null;
  screenTrack: LocalVideoTrack | null;
  devices: { mic: string; speaker: string; camera: string };
  canPickSpeaker: boolean;
  canFlip: boolean;
  needsAudioStart: boolean;
  alerts: CallAlert[];
  health: Health | null;
  reconnects: number;
  setup: { connectMs: number | null; firstAudioMs: number | null; firstVideoMs: number | null };
  endedText: string | null;
  intruders: number;
  /** Voice protection step, 0 to 3. */
  protection: number;
  cameraPausedByNetwork: boolean;
}

const HB_TOPIC = "miisiij.hb";
const SPEECH_RMS = 0.006; // about -44 dBFS: someone is talking
const DEAD_RMS = 0.00003; // about -90 dBFS: no signal at all
const RX_ENERGY_RMS = 0.001; // about -60 dBFS: audio really arrived from a peer

interface Live {
  view: CallView;
  room: Room;
  keys: CallKeyProvider;
  t0: number;
  acceptedAt: number;
  connectedAt: number | null;
  hangingUp: boolean;
  timers: ReturnType<typeof setInterval>[];
  prevSnap: Snapshot | null;
  lastRxEnergy: Map<string, number>;
  rxEnergyPrev: Map<string, { e: number; d: number }>;
  hb: Map<string, { at: number; age: number; per: Record<string, number> | null; mic: string | null }>;
  decryptFailures: Map<string, number>;
  quality: Map<string, number>;
  speaking: Set<string>;
  lastSpokeAt: number;
  lastSignalAt: number;
  micSince: number;
  meter: { ctx: AudioContext; analyser: AnalyserNode; buf: Float32Array<ArrayBuffer>; track: MediaStreamTrack } | null;
  audioEls: Map<string, HTMLMediaElement[]>;
  record: CallRecord;
  lastRoute: string;
  peakParticipants: number;
  transient: CallAlert[];
  reconnectLoop: boolean;
  noAnswerTimer: ReturnType<typeof setTimeout> | null;
  protect: ProtectionState;
  /** Connected while it rings, to answer fast: publishes and plays nothing. */
  prepared: boolean;
  /** The engine says the call is active (the other side accepted). */
  engineActive: boolean;
  /** Stall detector: when inbound audio last moved, and when we last forced a resume. */
  audioProgressAt: number;
  audioTotal: number;
  kickAt: number;
  /** When inbound audio last resumed after a stall (an outage, not congestion). */
  stallEndedAt: number;
  /** Bytes this device received on any transport: is its own path alive? */
  pathBytes: number;
  pathProgressAt: number;
  /** Our camera is muted by voice protection, not by the person. */
  ownCameraPaused: boolean;
}

function memberMap(conv: Conversation | undefined): Map<string, string> {
  return new Map((conv?.members ?? []).map((m) => [m.user_id, m.name]));
}

function qualityNum(q: ConnectionQuality): number {
  switch (q) {
    case ConnectionQuality.Excellent:
      return 4;
    case ConnectionQuality.Good:
      return 3;
    case ConnectionQuality.Poor:
      return 2;
    case ConnectionQuality.Lost:
      return 0;
    default:
      return 3;
  }
}

function browserInfo(): CallRecord["browser"] {
  const ua = navigator.userAgent;
  const engine = /Firefox\//.test(ua) ? "gecko" : /Chrome\//.test(ua) ? "chromium" : /AppleWebKit/.test(ua) ? "webkit" : "other";
  return { engine, mobile: /Mobi|Android|iPhone|iPad/.test(ua) };
}

function errName(e: unknown): DiagEvent["error"] {
  const n = (e as Error)?.name;
  const known = ["NotAllowedError", "NotFoundError", "NotReadableError", "OverconstrainedError", "AbortError", "SecurityError", "TypeError", "ConnectionError"];
  return (known.includes(n) ? n : "Other") as DiagEvent["error"];
}

export class CallManager {
  ui: CallUi | null = null;
  /** A second incoming call while one is running. */
  waiting: CallView | null = null;
  private live: Live | null = null;
  private listeners = new Set<() => void>();
  private levelListeners = new Set<(level: number) => void>();
  private stopRing: (() => void) | null = null;
  private ringNotification: Notification | null = null;
  private deviceLabels = new Map<string, string>();
  private outputs: MediaDeviceInfo[] = [];
  private audioBox: HTMLDivElement;
  private endSeq = 0;

  constructor(private engine: EngineClient) {
    this.audioBox = document.createElement("div");
    this.audioBox.hidden = true;
    this.audioBox.setAttribute("aria-hidden", "true");
    document.body.appendChild(this.audioBox);
    navigator.mediaDevices?.addEventListener?.("devicechange", () => void this.onDeviceChange());
    const connection = (navigator as Navigator & { connection?: EventTarget }).connection;
    connection?.addEventListener?.("change", () => this.onNetworkChange());
    window.addEventListener("online", () => this.onNetworkChange());
    window.addEventListener("pagehide", () => {
      if (this.live) void this.saveDiag("hangup");
    });
    if (new URLSearchParams(location.search).get("debug") === "1") sessionStorage.setItem("miisiij.debug", "1");
    if (sessionStorage.getItem("miisiij.debug") === "1") {
      (window as unknown as { __miisiijCallDebug: () => Promise<unknown> }).__miisiijCallDebug = () => this.debugSnapshot();
    }
  }

  // ---- subscription

  subscribe = (l: () => void) => {
    this.listeners.add(l);
    return () => this.listeners.delete(l);
  };

  onLevel(l: (level: number) => void): () => void {
    this.levelListeners.add(l);
    return () => this.levelListeners.delete(l);
  }

  private emit() {
    if (this.ui) this.ui = { ...this.ui, alerts: this.computeAlerts() };
    for (const l of this.listeners) l();
  }

  private patch(p: Partial<CallUi>) {
    if (!this.ui) return;
    this.ui = { ...this.ui, ...p };
    this.emit();
  }

  // ---- engine events

  /** Called by the store for call_incoming and call_updated. */
  onCallEvent(call: CallView, incoming: boolean) {
    const live = this.live;
    if (this.ui && call.call_id === this.ui.callId) {
      if (call.phase === "ended") {
        const text =
          call.ended === "elsewhere"
            ? "Answered on another device."
            : call.ended === "declined"
              ? "Declined."
              : this.ui.phase === "ringing"
                ? "Missed call."
                : "Call ended.";
        this.finish(text, call.ended ?? "hangup", true);
        return;
      }
      if (live && call.key && call.key_index > live.keys.currentIndex) {
        void live.keys.setKeyAt(call.key, call.key_index).then(() => this.diag("key_rotated"));
        live.view = { ...live.view, key: call.key, key_index: call.key_index };
      }
      if (call.phase === "active") {
        if (live) live.engineActive = true;
        if (this.ui.phase === "outgoing" && live) this.markActive();
      }
      return;
    }
    if (this.waiting && call.call_id === this.waiting.call_id && call.phase === "ended") {
      this.waiting = null;
      this.emit();
      return;
    }
    if ((incoming || call.phase === "ringing") && call.phase === "ringing") {
      if (this.ui) {
        this.waiting = call;
        this.emit();
        return;
      }
      this.showRinging(call);
    }
  }

  /** On start-up: a call may already be ringing. */
  resume(calls: CallView[]) {
    const ringing = calls.find((c) => c.phase === "ringing");
    if (ringing && !this.ui) this.showRinging(ringing);
  }

  private conv(convId: string): Conversation | undefined {
    return getState().convs.get(convId);
  }

  private showRinging(call: CallView) {
    const conv = this.conv(call.conv_id);
    const names = memberMap(conv);
    const from = names.get(call.from_user) || conv?.title || "Someone";
    this.ui = this.baseUi(call, conv, true);
    this.ui.title = conv?.kind === "group" ? `${from} in ${conv.title || "a group"}` : from;
    this.ui.phase = "ringing";
    const prefs = getPrefs();
    if (prefs.sound && !conv?.muted) this.stopRing = playRingtone();
    if (document.hidden && "Notification" in window && Notification.permission === "granted" && prefs.notifications) {
      try {
        this.ringNotification = new Notification(`${from} is calling`, {
          body: call.video ? "Video call. Open Miisiij to answer." : "Open Miisiij to answer.",
          tag: call.call_id,
          requireInteraction: true,
        });
        this.ringNotification.onclick = () => window.focus();
      } catch {
        /* notifications unavailable */
      }
    }
    this.emit();
    this.prepare(call);
  }

  private stopRinging() {
    this.stopRing?.();
    this.stopRing = null;
    this.ringNotification?.close();
    this.ringNotification = null;
  }

  private baseUi(call: CallView, conv: Conversation | undefined, incoming: boolean): CallUi {
    return {
      callId: call.call_id,
      convId: call.conv_id,
      title: conv?.title || "Call",
      group: conv?.kind === "group",
      video: call.video,
      incoming,
      phase: "connecting",
      e2ee: "pending",
      connection: "connecting",
      quality: 0,
      activeSince: null,
      peers: [],
      members: conv?.members.length ?? 2,
      mic: "starting",
      micSilentSecs: 0,
      camera: "off",
      cameraTrack: null,
      screenTrack: null,
      devices: { mic: "", speaker: "", camera: "" },
      canPickSpeaker: "setSinkId" in HTMLMediaElement.prototype,
      canFlip: false,
      needsAudioStart: false,
      alerts: [],
      health: null,
      reconnects: 0,
      setup: { connectMs: null, firstAudioMs: null, firstVideoMs: null },
      endedText: null,
      intruders: 0,
      protection: 0,
      cameraPausedByNetwork: false,
    };
  }

  // ---- actions

  async start(convId: string, video: boolean) {
    if (this.ui && (this.ui.phase === "ended" || this.ui.phase === "failed")) this.ui = null;
    if (this.ui) {
      notify("You are already in a call.", "warn");
      return;
    }
    const conv = this.conv(convId);
    const t0 = performance.now();
    this.ui = this.baseUi({ call_id: "", conv_id: convId, video } as CallView, conv, false);
    this.ui.phase = "outgoing";
    this.emit();
    let view: CallView;
    try {
      view = await this.engine.call<CallView>("call.start", { conv_id: convId, video });
    } catch (e) {
      this.fail(`The call could not start. ${(e as Error).message}`);
      return;
    }
    if (!this.ui) {
      // Hung up before the server answered.
      void this.engine.call("call.end", { call_id: view.call_id }).catch(() => undefined);
      return;
    }
    this.ui = { ...this.ui, callId: view.call_id };
    if (getPrefs().sound) this.stopRing = playRingback();
    this.emit();
    await this.connect(view, t0);
    if (this.live) {
      this.live.noAnswerTimer = setTimeout(() => {
        if (this.ui?.phase === "outgoing") this.hangup("No answer.");
      }, 60_000);
    }
  }

  async accept(callId: string) {
    const t0 = performance.now();
    if (this.waiting && this.waiting.call_id === callId) {
      await this.hangup();
      const w = this.waiting;
      this.waiting = null;
      this.ui = this.baseUi(w, this.conv(w.conv_id), true);
    }
    this.stopRinging();
    if (!this.ui) return;
    this.patch({ phase: "connecting" });
    const prep = this.preparing;
    this.preparing = null;
    const details = prep ? await prep.details : null;
    if (prep && details) {
      // Fast path. Tell the caller at once (an instant engine call), while
      // the room, which may still be connecting, finishes.
      try {
        await this.engine.call("call.accept", { call_id: callId, prepared: true });
      } catch (e) {
        this.fail(`The call could not be answered. ${(e as Error).message}`, callId);
        return;
      }
      const prepared = await prep.room;
      if (!prepared || this.live !== prepared || prepared.hangingUp) {
        // Preparing failed: connect now with the details we already have.
        if (this.live) this.dropLive();
        await this.connect(details, t0);
        return;
      }
      prepared.prepared = false;
      prepared.acceptedAt = t0;
      prepared.record.started = Date.now();
      for (const p of prepared.room.remoteParticipants.values()) {
        for (const pub of p.trackPublications.values()) {
          if (!pub.track || !this.isMember(p.identity)) continue;
          if (pub.track.kind === Track.Kind.Audio) this.attachAudio(prepared, pub.track, p.identity);
          void this.watchFirst(prepared, pub.track, pub.track.kind === Track.Kind.Audio ? "audio" : "video", true);
        }
      }
      await this.goLive(prepared);
      return;
    }
    if (this.live) this.dropLive();
    let view: CallView;
    try {
      view = await this.engine.call<CallView>("call.accept", { call_id: callId });
    } catch (e) {
      this.fail(`The call could not be answered. ${(e as Error).message}`);
      return;
    }
    await this.connect(view, t0);
  }

  async decline(callId: string) {
    if (this.waiting?.call_id === callId) {
      this.waiting = null;
      this.emit();
    } else {
      this.stopRinging();
      this.preparing = null;
      this.dropLive();
      this.ui = null;
      this.emit();
    }
    await this.engine.call("call.end", { call_id: callId }).catch(() => undefined);
  }

  /** Whether media ever flowed in this call (for `call.end {connected}`). */
  private mediaFlowed(live: Live | null): boolean {
    return !!live && (live.audioTotal > 0 || live.record.setup.firstAudioMs !== null);
  }

  async hangup(text = "Call ended.") {
    const ui = this.ui;
    if (!ui) return;
    const callId = ui.callId;
    const connected = this.mediaFlowed(this.live) || ui.phase === "active";
    if (this.live) this.live.hangingUp = true;
    this.finish(text, "hangup", false);
    if (callId) await this.engine.call("call.end", { call_id: callId, connected }).catch(() => undefined);
  }

  async toggleMic() {
    const live = this.live;
    if (!live || !this.ui) return;
    const lp = live.room.localParticipant;
    if (this.ui.mic === "blocked" || this.ui.mic === "failed" || this.ui.mic === "none") return this.republishMic();
    const on = !lp.isMicrophoneEnabled;
    try {
      await lp.setMicrophoneEnabled(on);
      this.diag(on ? "unmuted" : "muted");
      this.patch({ mic: on ? "on" : "muted" });
    } catch (e) {
      this.micError(e);
    }
  }

  async toggleCamera() {
    const live = this.live;
    if (!live || !this.ui) return;
    const lp = live.room.localParticipant;
    // While voice protection paused the camera, pressing the button turns it off.
    const on = live.ownCameraPaused ? false : !lp.isCameraEnabled;
    if (live.ownCameraPaused) {
      live.ownCameraPaused = false;
      this.patch({ cameraPausedByNetwork: false });
    }
    this.patch({ camera: on ? "starting" : "off" });
    try {
      await lp.setCameraEnabled(on, this.cameraCapture(), this.cameraPublish());
      this.diag(on ? "camera_on" : "camera_off");
      this.patch({ camera: on ? "on" : "off", cameraTrack: on ? this.localTrack(Track.Source.Camera) : null });
      void this.refreshDevices();
    } catch (e) {
      this.diag("error", { media: "video", error: errName(e) });
      const blocked = (e as Error)?.name === "NotAllowedError";
      this.patch({ camera: blocked ? "blocked" : "failed", cameraTrack: null });
      this.transient(blocked ? "The browser has blocked your camera. Allow it in the address bar's site settings, then try again." : "Your camera could not start. It may be in use by another app.", "warn");
    }
  }

  async flipCamera() {
    const t = this.localTrack(Track.Source.Camera);
    if (!t) return;
    const facing = (t.mediaStreamTrack.getSettings().facingMode as string) === "environment" ? "user" : "environment";
    try {
      await t.restartTrack({ facingMode: facing });
      this.patch({ cameraTrack: t });
      void this.refreshDevices();
    } catch {
      this.transient("The other camera could not start.", "warn");
    }
  }

  async toggleScreenShare() {
    const live = this.live;
    if (!live) return;
    const lp = live.room.localParticipant;
    const on = !lp.isScreenShareEnabled;
    try {
      await lp.setScreenShareEnabled(
        on,
        { audio: true, systemAudio: "include", resolution: ScreenSharePresets.h1080fps15.resolution, contentHint: "text", selfBrowserSurface: "exclude" },
        { screenShareEncoding: ScreenSharePresets.h1080fps15.encoding, degradationPreference: "maintain-resolution", videoCodec: "vp8", simulcast: false },
      );
      this.diag(on ? "screen_share_started" : "screen_share_stopped");
      this.patch({ screenTrack: on ? this.localTrack(Track.Source.ScreenShare) : null });
    } catch (e) {
      if ((e as Error)?.name === "NotAllowedError" || (e as Error)?.name === "AbortError") return; // the person cancelled the picker
      this.diag("error", { media: "screen", error: errName(e) });
      this.transient("Screen sharing could not start in this browser.", "warn");
    }
  }

  async setDevice(kind: MediaDeviceKind, deviceId: string) {
    const live = this.live;
    if (!live) return;
    try {
      await live.room.switchActiveDevice(kind, deviceId, true);
      this.diag("device_changed", { media: kind === "videoinput" ? "video" : "audio", device: deviceKind(this.deviceLabels.get(deviceId), deviceId) });
      if (kind === "audioinput") this.attachMeter();
      void this.refreshDevices();
    } catch (e) {
      this.transient("That device could not be used.", "warn");
      this.diag("error", { error: errName(e) });
    }
  }

  async startAudio() {
    await this.live?.room.startAudio().catch(() => undefined);
    this.patch({ needsAudioStart: !(this.live?.room.canPlaybackAudio ?? true) });
  }

  /** Drops the microphone track and makes a fresh one. */
  async republishMic() {
    const live = this.live;
    if (!live) return;
    const lp = live.room.localParticipant;
    this.patch({ mic: "starting" });
    try {
      const pub = lp.getTrackPublication(Track.Source.Microphone);
      if (pub?.track) await lp.unpublishTrack(pub.track as LocalAudioTrack, true);
      await this.publishMic();
      this.diag("track_republished", { media: "audio" });
      this.transient("Your microphone was reconnected.", "info");
    } catch (e) {
      this.micError(e);
    }
  }

  // ---- connecting

  private async connect(view: CallView, t0: number) {
    const live = await this.openRoom(view, t0, false);
    if (live) await this.goLive(live);
  }

  /** Connects to the room with encryption set up. Publishes nothing. With
   *  `prepared`, a failure is silent: Accept then connects the normal way. */
  private async openRoom(view: CallView, t0: number, prepared: boolean): Promise<Live | null> {
    if (!this.ui) return null;
    const failHere = (text: string) => {
      if (prepared) {
        this.dropLive();
        return null;
      }
      this.fail(text, view.call_id);
      return null;
    };
    if (!view.url || !view.token) return failHere("The server did not give call details.");
    if (!isE2EESupported()) {
      return failHere("This browser cannot encrypt calls, so Miisiij will not connect this one. Use an up-to-date Chrome, Edge, Firefox or Safari, or the Miisiij app.");
    }
    const prefs = getPrefs();
    const keys = new CallKeyProvider();
    const room = new Room({
      adaptiveStream: true,
      dynacast: true,
      disconnectOnPageLeave: true,
      e2ee: { keyProvider: keys, worker: new E2EEWorker() },
      audioCaptureDefaults: {
        echoCancellation: prefs.echoCancellation,
        noiseSuppression: prefs.noiseSuppression,
        autoGainControl: prefs.autoGainControl,
        deviceId: prefs.micId || undefined,
      },
      videoCaptureDefaults: { deviceId: prefs.cameraId || undefined, resolution: VideoPresets.h720.resolution },
      audioOutput: prefs.speakerId ? { deviceId: prefs.speakerId } : undefined,
      publishDefaults: { dtx: true, red: true, simulcast: true },
    });
    const conv = this.conv(view.conv_id);
    const live: Live = {
      view,
      room,
      keys,
      t0,
      acceptedAt: t0,
      connectedAt: null,
      hangingUp: false,
      timers: [],
      prevSnap: null,
      lastRxEnergy: new Map(),
      rxEnergyPrev: new Map(),
      hb: new Map(),
      decryptFailures: new Map(),
      quality: new Map(),
      speaking: new Set(),
      lastSpokeAt: 0,
      lastSignalAt: performance.now(),
      micSince: performance.now(),
      meter: null,
      audioEls: new Map(),
      record: {
        v: 1,
        id: randomRecordId(),
        started: Date.now(),
        durationSecs: 0,
        video: view.video,
        group: conv?.kind === "group",
        maxParticipants: 1,
        e2ee: false,
        outcome: "unknown",
        setup: { connectMs: null, firstAudioMs: null, firstVideoMs: null },
        reconnects: 0,
        verdict: "fair",
        browser: browserInfo(),
        samples: [],
        events: [],
      },
      lastRoute: "",
      peakParticipants: 1,
      transient: [],
      reconnectLoop: false,
      noAnswerTimer: null,
      protect: newProtection(performance.now()),
      prepared,
      engineActive: getState().calls.get(view.call_id)?.phase === "active",
      audioProgressAt: performance.now(),
      audioTotal: 0,
      kickAt: 0,
      stallEndedAt: 0,
      pathBytes: 0,
      pathProgressAt: performance.now(),
      ownCameraPaused: false,
    };
    this.live = live;
    this.diag("connecting");
    this.wire(live);
    try {
      await keys.setKeyAt(view.key, view.key_index);
      await room.setE2EEEnabled(true);
      // LiveKit retries on its own; after 30 seconds, say so instead of spinning.
      let guard: ReturnType<typeof setTimeout> | undefined;
      await Promise.race([
        room.connect(view.url, view.token, { autoSubscribe: true }),
        new Promise((_, reject) => {
          guard = setTimeout(() => reject(new Error("The call server could not be reached.")), 30_000);
        }),
      ]).finally(() => clearTimeout(guard));
    } catch (e) {
      this.diag("error", { error: errName(e) });
      return failHere(`The call could not connect. ${(e as Error).message}`);
    }
    if (this.live !== live) return null;
    live.connectedAt = performance.now();
    live.record.setup.connectMs = Math.round(live.connectedAt - t0);
    this.diag("connected");
    this.patch({ connection: "connected", setup: { ...this.ui!.setup, connectMs: live.record.setup.connectMs } });
    return live;
  }

  /** After the person started or accepted the call: audio first, then the camera. */
  private async goLive(live: Live) {
    const view = live.view;
    const room = live.room;
    await this.publishMic();
    if (this.live !== live) return;
    const encrypted = await this.waitForEncryption(live);
    if (!encrypted) {
      this.diag("encryption_error", { error: "EncryptionError" });
      return this.fail("Encryption could not be turned on for this call, so Miisiij disconnected it. Nothing was sent unencrypted.", view.call_id);
    }
    live.record.e2ee = true;
    if (view.video) await this.toggleCamera();
    this.patch({ needsAudioStart: !room.canPlaybackAudio });
    live.timers.push(setInterval(() => void this.statsTick(), 1000));
    live.timers.push(setInterval(() => this.heartbeat(), 2000));
    live.timers.push(setInterval(() => this.meterTick(), 100));
    this.syncPeers();
    if (live.engineActive && this.ui?.phase !== "active") this.markActive();
    void this.refreshDevices();
  }

  /** Disconnects without a trace: a prepared call that was never answered. */
  private dropLive() {
    const live = this.live;
    if (!live) return;
    live.hangingUp = true;
    for (const t of live.timers) clearInterval(t);
    void live.room.disconnect(true);
    this.live = null;
  }

  /** While it rings: get the connection details and connect, so Accept is instant. */
  private preparing: { details: Promise<CallView | null>; room: Promise<Live | null> } | null = null;

  private prepare(call: CallView) {
    if (this.live || this.preparing) return;
    const callId = call.call_id;
    const details = this.engine
      .call<CallView>("call.prepare", { call_id: callId })
      .then((v) => ({ ...call, ...v }))
      .catch(() => null);
    const room = details.then((view) => {
      if (!view || !this.ui || this.ui.callId !== callId || this.ui.phase !== "ringing" || this.live) return null;
      return this.openRoom(view, performance.now(), true);
    });
    this.preparing = { details, room };
  }

  private async waitForEncryption(live: Live): Promise<boolean> {
    const until = performance.now() + 8000;
    while (performance.now() < until) {
      if (this.live !== live) return false;
      const pubs = [...live.room.localParticipant.trackPublications.values()];
      if (live.room.isE2EEEnabled && pubs.length > 0 && pubs.every((p) => p.isEncrypted)) {
        this.patch({ e2ee: "verified" });
        return true;
      }
      // With no microphone at all there is no track to check; the room flag is what we have.
      if (live.room.isE2EEEnabled && pubs.length === 0 && this.ui && (this.ui.mic === "blocked" || this.ui.mic === "failed" || this.ui.mic === "none")) {
        this.patch({ e2ee: "verified" });
        return true;
      }
      await new Promise((r) => setTimeout(r, 100));
    }
    return false;
  }

  private async publishMic() {
    const live = this.live;
    if (!live) return;
    const prefs = getPrefs();
    try {
      await live.room.localParticipant.setMicrophoneEnabled(
        true,
        {
          echoCancellation: prefs.echoCancellation,
          noiseSuppression: prefs.noiseSuppression,
          autoGainControl: prefs.autoGainControl,
          deviceId: prefs.micId || undefined,
        },
        { dtx: true, red: true, audioPreset: { maxBitrate: 32_000, priority: "high" } },
      );
      live.micSince = performance.now();
      live.lastSignalAt = performance.now();
      this.patch({ mic: "on", micSilentSecs: 0 });
      void this.tuneAudioSender(live);
      this.attachMeter();
    } catch (e) {
      this.micError(e);
    }
  }

  private micError(e: unknown) {
    const failure = MediaDeviceFailure.getFailure(e);
    const name = (e as Error)?.name;
    const blocked = failure === MediaDeviceFailure.PermissionDenied || name === "NotAllowedError";
    const none = failure === MediaDeviceFailure.NotFound || name === "NotFoundError";
    this.diag(blocked ? "mic_blocked" : "track_failed", { media: "audio", error: errName(e) });
    this.patch({ mic: blocked ? "blocked" : none ? "none" : "failed" });
  }

  private cameraCapture() {
    const prefs = getPrefs();
    return { deviceId: prefs.cameraId || undefined, resolution: VideoPresets.h720.resolution, facingMode: "user" as const };
  }

  private cameraPublish() {
    // Faces: let resolution drop first and keep motion smooth.
    return { simulcast: true, videoCodec: "vp8" as const, degradationPreference: "maintain-framerate" as const, videoEncoding: { ...VideoPresets.h720.encoding, priority: "low" as RTCPriorityType } };
  }

  private localTrack(source: Track.Source): LocalVideoTrack | null {
    const t = this.live?.room.localParticipant.getTrackPublication(source)?.track;
    return t instanceof LocalVideoTrack ? t : null;
  }

  private wire(live: Live) {
    const room = live.room;
    room
      .on(RoomEvent.ParticipantConnected, (p) => {
        this.diag("participant_joined");
        live.peakParticipants = Math.max(live.peakParticipants, room.numParticipants || room.remoteParticipants.size + 1);
        this.syncPeers();
        // Presence alone means nothing: a callee's device connects while it
        // rings. The call is active when the engine says so.
        if (this.isMember(p.identity) && this.ui?.phase === "outgoing" && live.engineActive) this.markActive();
      })
      .on(RoomEvent.ParticipantDisconnected, (p) => {
        this.diag("participant_left");
        live.audioEls.get(p.identity)?.forEach((el) => el.remove());
        live.audioEls.delete(p.identity);
        live.hb.delete(p.identity);
        this.syncPeers();
        void this.maybeRotateKey();
      })
      .on(RoomEvent.TrackSubscribed, (track, pub, p) => this.onTrackSubscribed(track, pub, p))
      .on(RoomEvent.TrackUnsubscribed, (track, _pub, p) => {
        track.detach().forEach((el) => el.remove());
        live.audioEls.set(p.identity, (live.audioEls.get(p.identity) ?? []).filter((el) => el.isConnected));
        this.syncPeers();
      })
      .on(RoomEvent.TrackMuted, () => this.syncPeers())
      .on(RoomEvent.TrackUnmuted, () => this.syncPeers())
      .on(RoomEvent.TrackStreamStateChanged, () => this.syncPeers())
      .on(RoomEvent.ActiveSpeakersChanged, (speakers: Participant[]) => {
        live.speaking = new Set(speakers.map((s) => s.identity));
        this.syncPeers();
      })
      .on(RoomEvent.ConnectionQualityChanged, (q, p) => {
        live.quality.set(p.identity, qualityNum(q));
        this.syncPeers();
      })
      .on(RoomEvent.Reconnecting, () => {
        this.diag("reconnecting");
        this.patch({ connection: "reconnecting" });
      })
      .on(RoomEvent.SignalReconnecting, () => {
        this.diag("signal_reconnecting");
        this.patch({ connection: "reconnecting" });
      })
      .on(RoomEvent.Reconnected, () => {
        this.diag("reconnected");
        live.record.reconnects += 1;
        this.patch({ connection: "connected", reconnects: live.record.reconnects });
        this.transient("The call reconnected.", "info");
      })
      .on(RoomEvent.Disconnected, (reason) => void this.onDisconnected(live, reason))
      .on(RoomEvent.MediaDevicesError, (e, kind) => {
        if (kind === "videoinput") this.patch({ camera: MediaDeviceFailure.getFailure(e) === MediaDeviceFailure.PermissionDenied ? "blocked" : "failed" });
        else this.micError(e);
      })
      .on(RoomEvent.LocalAudioSilenceDetected, () => this.diag("mic_silent", { media: "audio" }))
      .on(RoomEvent.AudioPlaybackStatusChanged, (playing) => this.patch({ needsAudioStart: !playing }))
      .on(RoomEvent.EncryptionError, (_e, p) => {
        if (p && !p.isLocal) {
          live.decryptFailures.set(p.identity, (live.decryptFailures.get(p.identity) ?? 0) + 1);
          if ((live.decryptFailures.get(p.identity) ?? 0) === 1) this.diag("encryption_error", { error: "EncryptionError" });
          this.syncPeers();
        }
      })
      .on(RoomEvent.ParticipantEncryptionStatusChanged, () => this.checkEncryption())
      .on(RoomEvent.LocalTrackPublished, (pub: LocalTrackPublication) => {
        const mst = pub.track?.mediaStreamTrack;
        mst?.addEventListener("ended", () => void this.onLocalTrackEnded(pub));
        this.checkEncryption();
      })
      .on(RoomEvent.DataReceived, (payload, participant, _kind, topic) => {
        if (topic !== HB_TOPIC || !participant) return;
        try {
          const msg = JSON.parse(new TextDecoder().decode(payload)) as { v?: number; rx_audio_age_ms?: unknown; mic?: unknown; per?: unknown };
          if (msg.v !== 1) return;
          const per = msg.per && typeof msg.per === "object" ? (msg.per as Record<string, number>) : null;
          live.hb.set(participant.identity, {
            at: performance.now(),
            age: typeof msg.rx_audio_age_ms === "number" ? msg.rx_audio_age_ms : Number.POSITIVE_INFINITY,
            per,
            mic: typeof msg.mic === "string" ? msg.mic : null,
          });
        } catch {
          /* not ours */
        }
      });
  }

  private onTrackSubscribed(track: RemoteTrack, _pub: RemoteTrackPublication, p: RemoteParticipant) {
    const live = this.live;
    if (!live) return;
    // Play sound only from people in this conversation, and only after the
    // person accepted (a prepared call plays nothing).
    if (track.kind === Track.Kind.Audio && this.isMember(p.identity) && !live.prepared) {
      this.attachAudio(live, track, p.identity);
      void this.watchFirst(live, track, "audio");
    }
    if (track.kind === Track.Kind.Video && this.isMember(p.identity) && !live.prepared) {
      void this.watchFirst(live, track, "video");
      if (live.protect.step > 0) void this.applyProtection(live, false);
    }
    this.syncPeers();
    this.checkEncryption();
  }

  private attachAudio(live: Live, track: RemoteTrack, identity: string) {
    if ((live.audioEls.get(identity) ?? []).some((el) => el.srcObject && (el.srcObject as MediaStream).getTracks().includes(track.mediaStreamTrack))) return;
    const el = track.attach();
    this.audioBox.appendChild(el);
    live.audioEls.set(identity, [...(live.audioEls.get(identity) ?? []), el]);
    const speaker = getPrefs().speakerId;
    const sink = (el as HTMLMediaElement & { setSinkId?: (id: string) => Promise<void> }).setSinkId;
    if (speaker && sink) void sink.call(el, speaker).catch(() => undefined);
  }

  /** Times the first audio packet and the first decoded video frame after
   *  answering. With `afterNow`, media already flowing to a prepared call
   *  counts only from the next packet or frame after Accept. */
  private async watchFirst(live: Live, track: RemoteTrack, kind: "audio" | "video", afterNow = false) {
    const key = kind === "audio" ? "firstAudioMs" : "firstVideoMs";
    if (live.record.setup[key] !== null) return;
    const until = performance.now() + 30_000;
    const count = async () => {
      const report = await track.getRTCStatsReport().catch(() => undefined);
      let n = 0;
      report?.forEach((s) => {
        if (s.type !== "inbound-rtp") return;
        n += kind === "audio" ? (s.packetsReceived ?? 0) : (s.framesDecoded ?? 0);
      });
      return n;
    };
    const baseline = afterNow ? await count() : 0;
    while (this.live === live && performance.now() < until && live.record.setup[key] === null) {
      const got = (await count()) > baseline;
      if (got) {
        live.record.setup[key] = Math.round(performance.now() - live.acceptedAt);
        if (this.ui) this.patch({ setup: { ...this.ui.setup, [key]: live.record.setup[key] } });
        return;
      }
      await new Promise((r) => setTimeout(r, 25));
    }
  }

  private async onLocalTrackEnded(pub: LocalTrackPublication) {
    const live = this.live;
    if (!live || live.hangingUp) return;
    const t = pub.track;
    if (!t) return;
    if (pub.source === Track.Source.ScreenShare) {
      this.patch({ screenTrack: null });
      return;
    }
    const media = pub.source === Track.Source.Camera ? "video" : "audio";
    this.diag("track_failed", { media });
    // Recover this one track; the call carries on.
    try {
      if (t instanceof LocalAudioTrack) {
        await t.restartTrack({ deviceId: "default" }).catch(async () => this.republishMic());
        this.attachMeter();
        this.patch({ mic: "on" });
        this.transient("Your microphone stopped, so Miisiij switched it back on.", "info");
      } else if (t instanceof LocalVideoTrack) {
        await t.restartTrack();
        this.patch({ cameraTrack: t, camera: "on" });
        this.transient("Your camera stopped, so Miisiij switched it back on.", "info");
      }
      this.diag("track_republished", { media });
    } catch (e) {
      if (media === "audio") this.micError(e);
      else this.patch({ camera: "failed", cameraTrack: null });
    }
    void this.refreshDevices();
  }

  private async onDisconnected(live: Live, reason?: DisconnectReason) {
    if (this.live !== live || live.hangingUp) return;
    this.diag("disconnected");
    const final =
      reason === DisconnectReason.DUPLICATE_IDENTITY ||
      reason === DisconnectReason.PARTICIPANT_REMOVED ||
      reason === DisconnectReason.ROOM_DELETED ||
      reason === DisconnectReason.CLIENT_INITIATED;
    if (final) {
      this.finish(reason === DisconnectReason.DUPLICATE_IDENTITY ? "This call continued on another tab or device." : "Call ended.", "network", false);
      void this.engine.call("call.end", { call_id: live.view.call_id, connected: this.mediaFlowed(live) }).catch(() => undefined);
      return;
    }
    // LiveKit gave up on its own reconnect. Keep trying for a minute with
    // the same token; the call is not ended because the network dropped.
    if (live.reconnectLoop) return;
    live.reconnectLoop = true;
    this.patch({ connection: "reconnecting" });
    const until = performance.now() + 60_000;
    while (this.live === live && !live.hangingUp && performance.now() < until) {
      await new Promise((r) => setTimeout(r, 2000));
      if (this.live !== live || live.hangingUp) return;
      try {
        await live.room.connect(live.view.url!, live.view.token!, { autoSubscribe: true });
        live.reconnectLoop = false;
        live.record.reconnects += 1;
        this.diag("reconnected");
        this.patch({ connection: "connected", reconnects: live.record.reconnects });
        await this.publishMic();
        if (this.ui?.camera === "on") await live.room.localParticipant.setCameraEnabled(true, this.cameraCapture(), this.cameraPublish()).catch(() => undefined);
        return;
      } catch {
        /* try again */
      }
    }
    if (this.live === live) {
      this.finish("The call was lost because the network did not come back.", "network", false);
      void this.engine.call("call.end", { call_id: live.view.call_id, connected: this.mediaFlowed(live) }).catch(() => undefined);
    }
  }

  private markActive() {
    if (!this.ui || this.ui.phase === "active") return;
    this.stopRinging();
    if (this.live?.noAnswerTimer) clearTimeout(this.live.noAnswerTimer);
    this.patch({ phase: "active", activeSince: Date.now() });
  }

  private isMember(identity: string): boolean {
    const conv = this.ui ? this.conv(this.ui.convId) : undefined;
    const userId = identity.split(":")[0];
    return !!conv?.members.some((m) => m.user_id === userId);
  }

  private syncPeers() {
    const live = this.live;
    if (!live || !this.ui) return;
    const names = memberMap(this.conv(this.ui.convId));
    const peers: PeerView[] = [];
    let intruders = 0;
    for (const p of live.room.remoteParticipants.values()) {
      const userId = p.identity.split(":")[0];
      const member = names.has(userId);
      if (!member) {
        intruders++;
        continue;
      }
      // A member whose device is connected but has not answered (it
      // prepares while ringing) publishes nothing and sends no heartbeat.
      if (p.trackPublications.size === 0 && !live.hb.has(p.identity)) continue;
      const pubs = [...p.trackPublications.values()];
      const audioPub = pubs.find((x) => x.source === Track.Source.Microphone);
      const camPub = pubs.find((x) => x.source === Track.Source.Camera);
      const screenPub = pubs.find((x) => x.source === Track.Source.ScreenShare);
      peers.push({
        identity: p.identity,
        userId,
        name: names.get(userId) || "Someone",
        member,
        audio: audioPub?.track ?? null,
        video: camPub?.track && !camPub.isMuted ? camPub.track : null,
        screen: screenPub?.track ?? null,
        speaking: live.speaking.has(p.identity),
        quality: live.quality.get(p.identity) ?? 3,
        audioMuted: audioPub ? audioPub.isMuted : true,
        peerMic: live.hb.get(p.identity)?.mic ?? null,
        decryptFailures: live.decryptFailures.get(p.identity) ?? 0,
      });
    }
    peers.sort((a, b) => a.identity.localeCompare(b.identity));
    live.peakParticipants = Math.max(live.peakParticipants, peers.length + 1);
    this.patch({ peers, intruders });
  }

  private checkEncryption() {
    const live = this.live;
    if (!live || !this.ui || this.ui.e2ee === "failed") return;
    const local = [...live.room.localParticipant.trackPublications.values()];
    const remote = [...live.room.remoteParticipants.values()].filter((p) => this.isMember(p.identity)).flatMap((p) => [...p.trackPublications.values()]);
    const ok = live.room.isE2EEEnabled && [...local, ...remote].every((p) => p.isEncrypted);
    if (!ok && this.ui.e2ee === "verified") {
      // A track arrived unencrypted: never play it. Leave the call.
      this.diag("encryption_error", { error: "EncryptionError" });
      this.fail("A track in this call was not encrypted, so Miisiij left the call.", live.view.call_id);
      return;
    }
    if (ok && this.ui.e2ee !== "verified" && local.length) this.patch({ e2ee: "verified" });
  }

  private async maybeRotateKey() {
    const live = this.live;
    if (!live || live.prepared || !this.ui?.group) return;
    const ids = [live.room.localParticipant.identity, ...[...live.room.remoteParticipants.values()].map((p) => p.identity).filter((id) => this.isMember(id))].sort();
    if (ids[0] !== live.room.localParticipant.identity) return;
    try {
      const v = await this.engine.call<CallView>("call.rotate_key", { call_id: live.view.call_id });
      if (await live.keys.setKeyAt(v.key, v.key_index)) {
        live.view = { ...live.view, key: v.key, key_index: v.key_index };
        this.diag("key_rotated");
      }
    } catch {
      this.diag("error", { error: "Other" });
    }
  }

  // ---- faster recovery when the network path changes

  /** No inbound audio for 2 seconds from someone who is not muted, and no
   *  heartbeat from anyone either: the path is dead (UDP blocked, new
   *  address). The SDK would wait for its own timeouts (about 15 seconds);
   *  resume now instead, which reconnects signalling and restarts ICE. */
  private detectStall(live: Live, health: Health, snap: Snapshot) {
    const ui = this.ui;
    if (!ui || live.prepared) return;
    const now = performance.now();
    if (health.audioPacketsIn > live.audioTotal) {
      if (now - live.audioProgressAt > 1500) live.stallEndedAt = now;
      live.audioTotal = health.audioPacketsIn;
      live.audioProgressAt = now;
    } else if (health.audioPacketsIn < live.audioTotal) {
      live.audioTotal = health.audioPacketsIn; // tracks were replaced
    }
    // Our own path: anything at all arriving on our transports (RTCP, other
    // people's media, connectivity checks). If it still arrives, the
    // problem is on the other person's side and a resume here would only
    // interrupt us.
    let bytes = 0;
    for (const st of [...snap.send, ...snap.recv]) if (st.type === "transport") bytes += Number(st.bytesReceived ?? 0);
    if (bytes > live.pathBytes || bytes === 0) {
      if (bytes > live.pathBytes) live.pathProgressAt = now;
      live.pathBytes = bytes;
    }
    const pathDead = now - live.pathProgressAt > 1500;
    const talking = ui.peers.filter((p) => p.audio && !p.audioMuted);
    const heartbeat = ui.peers.some((p) => {
      const hb = live.hb.get(p.identity);
      return !!hb && now - hb.at < 2200;
    });
    if (ui.phase === "active" && ui.connection === "connected" && talking.length && now - live.audioProgressAt > 1500 && !heartbeat && pathDead) {
      void this.kickReconnect(live, "stall");
    }
  }

  private onNetworkChange() {
    const live = this.live;
    if (!live || live.prepared || this.ui?.phase !== "active" || this.ui.connection !== "connected") return;
    // Let the new path settle for a moment, then check that audio still flows.
    setTimeout(() => {
      if (this.live !== live) return;
      if (performance.now() - live.audioProgressAt > 1000) void this.kickReconnect(live, "network_change");
    }, 1500);
  }

  /** Forces the SDK to resume at once. livekit-client has no public method
   *  for this; `Room.simulateScenario("signal-reconnect")` is public but
   *  marked internal "for testing". It is used only here. If a later SDK
   *  removes it, this does nothing and the SDK's own, slower recovery runs. */
  private async kickReconnect(live: Live, why: "stall" | "network_change") {
    const now = performance.now();
    if (now - live.kickAt < 8000) return;
    live.kickAt = now;
    this.diag("path_stalled");
    const room = live.room as unknown as { simulateScenario?: (scenario: string) => Promise<void> };
    if (typeof room.simulateScenario !== "function") return;
    try {
      await room.simulateScenario("signal-reconnect");
    } catch {
      /* the SDK's own recovery continues */
    }
    void why;
  }

  // ---- voice protection

  /** Voice first: the microphone's sender gets high priority, and a lower
   *  Opus bitrate while the network is weak. */
  private async tuneAudioSender(live: Live) {
    const sender = live.room.localParticipant.getTrackPublication(Track.Source.Microphone)?.track?.sender;
    if (!sender) return;
    try {
      const params = sender.getParameters();
      if (!params.encodings?.length) return;
      for (const e of params.encodings) {
        e.priority = "high";
        (e as RTCRtpEncodingParameters & { networkPriority?: RTCPriorityType }).networkPriority = "high";
        e.maxBitrate = live.protect.step > 0 ? 24_000 : 32_000;
      }
      await sender.setParameters(params);
    } catch {
      /* some browsers refuse some fields; audio keeps working */
    }
  }

  /** One getParameters/setParameters pass, so it cannot interleave with
   *  another change to the same sender. `lowestOnly` turns the upper
   *  simulcast layers off (dynacast may turn them back on when someone asks
   *  for them; the bitrate and frame-rate caps still hold). */
  private async capVideoSender(sender: RTCRtpSender | undefined, maxFramerate: number | null, maxBitrate: number | null, lowestOnly = false) {
    if (!sender) return;
    try {
      const params = sender.getParameters();
      if (!params.encodings?.length) return;
      const orig = (sender as RTCRtpSender & { __miisiijOrig?: RTCRtpEncodingParameters[] }).__miisiijOrig ?? params.encodings.map((e) => ({ ...e }));
      (sender as RTCRtpSender & { __miisiijOrig?: RTCRtpEncodingParameters[] }).__miisiijOrig = orig;
      params.encodings.forEach((e, i) => {
        const o = orig[i] ?? {};
        if (params.encodings.length > 1) e.active = lowestOnly ? i === 0 : (o.active ?? true);
        e.maxFramerate = maxFramerate ?? o.maxFramerate;
        e.maxBitrate = maxBitrate !== null ? Math.min(maxBitrate, o.maxBitrate ?? maxBitrate) : o.maxBitrate;
        e.priority = "low";
        (e as RTCRtpEncodingParameters & { networkPriority?: RTCPriorityType }).networkPriority = "low";
      });
      await sender.setParameters(params);
    } catch {
      /* best effort */
    }
  }

  private async applyProtection(live: Live, uplinkProblem: boolean) {
    const step = live.protect.step;
    const room = live.room;
    for (const p of room.remoteParticipants.values()) {
      for (const pub of p.trackPublications.values()) {
        if (pub.source !== Track.Source.Camera) continue;
        if (step >= 3) pub.setEnabled(false);
        else {
          pub.setEnabled(true);
          pub.setVideoQuality(step >= 1 ? VideoQuality.LOW : VideoQuality.HIGH);
          pub.setVideoFPS(step >= 1 ? 15 : 30);
        }
      }
    }
    const lp = room.localParticipant;
    const cam = lp.getTrackPublication(Track.Source.Camera)?.track;
    if (cam instanceof LocalVideoTrack) {
      await this.capVideoSender(cam.sender, step >= 2 ? 15 : null, step >= 2 ? 150_000 : null, step >= 2);
      const pause = step >= 4 || (step >= 3 && uplinkProblem);
      if (pause && !cam.isMuted) {
        await cam.mute();
        live.ownCameraPaused = true;
      } else if (live.ownCameraPaused && !pause) {
        await cam.unmute();
        live.ownCameraPaused = false;
      }
    }
    const screen = lp.getTrackPublication(Track.Source.ScreenShare)?.track;
    if (screen) await this.capVideoSender(screen.sender, step >= 2 ? 2 : null, step >= 2 ? 200_000 : null);
    await this.tuneAudioSender(live);
    this.patch({ protection: step, cameraPausedByNetwork: live.ownCameraPaused });
  }

  // ---- meters, stats, heartbeat

  private attachMeter() {
    const live = this.live;
    if (!live) return;
    const t = live.room.localParticipant.getTrackPublication(Track.Source.Microphone)?.track?.mediaStreamTrack;
    if (!t) return;
    if (live.meter?.track === t) return;
    void live.meter?.ctx.close();
    try {
      const ctx = new AudioContext();
      const src = ctx.createMediaStreamSource(new MediaStream([t]));
      const analyser = ctx.createAnalyser();
      analyser.fftSize = 1024;
      src.connect(analyser);
      live.meter = { ctx, analyser, buf: new Float32Array(analyser.fftSize), track: t };
      live.lastSignalAt = performance.now();
    } catch {
      live.meter = null;
    }
  }

  private meterTick() {
    const live = this.live;
    if (!live || !this.ui) return;
    if (live.meter && live.meter.ctx.state === "suspended") void live.meter.ctx.resume();
    let rms = 0;
    if (live.meter && this.ui.mic === "on") {
      live.meter.analyser.getFloatTimeDomainData(live.meter.buf);
      let sum = 0;
      for (const v of live.meter.buf) sum += v * v;
      rms = Math.sqrt(sum / live.meter.buf.length);
      const now = performance.now();
      if (rms > DEAD_RMS) live.lastSignalAt = now;
      if (rms > SPEECH_RMS) live.lastSpokeAt = now;
      const silent = Math.floor((now - Math.max(live.lastSignalAt, live.micSince)) / 1000);
      const shown = silent >= 5 ? silent : 0;
      if (shown !== this.ui.micSilentSecs) {
        if (shown === 5) this.diag("mic_silent", { media: "audio" });
        this.patch({ micSilentSecs: shown });
      }
    }
    const db = 20 * Math.log10(Math.max(rms, 1e-6));
    const level = Math.min(1, Math.max(0, (db + 60) / 60));
    for (const l of this.levelListeners) l(level);
  }

  private async collect(live: Live): Promise<Snapshot> {
    const send: StatsLike[] = [];
    const recv: StatsLike[] = [];
    for (const pub of live.room.localParticipant.trackPublications.values()) {
      const r = await pub.track?.getRTCStatsReport().catch(() => undefined);
      r?.forEach((s) => send.push({ ...s }));
    }
    for (const p of live.room.remoteParticipants.values()) {
      if (!this.isMember(p.identity)) continue;
      for (const pub of p.trackPublications.values()) {
        const r = await pub.track?.getRTCStatsReport().catch(() => undefined);
        r?.forEach((s) => recv.push({ ...s, __peer: p.identity }));
      }
    }
    return { t: Date.now(), send, recv };
  }

  private async statsTick() {
    const live = this.live;
    if (!live || !this.ui) return;
    const snap = await this.collect(live);
    if (this.live !== live) return;
    const health = deriveHealth(snap, live.prevSnap);
    const now = performance.now();
    // Per peer: did decodable audio energy arrive since the last tick?
    for (const s of snap.recv) {
      if (s.type !== "inbound-rtp" || (s.kind ?? s.mediaType) !== "audio") continue;
      const peer = String(s.__peer);
      const e = Number(s.totalAudioEnergy ?? 0);
      const d = Number(s.totalSamplesDuration ?? 0);
      const prev = live.rxEnergyPrev.get(peer + s.id);
      live.rxEnergyPrev.set(peer + s.id, { e, d });
      if (prev && d > prev.d) {
        const rms = Math.sqrt(Math.max(0, e - prev.e) / (d - prev.d));
        if (rms > RX_ENERGY_RMS) live.lastRxEnergy.set(peer, now);
      }
    }
    const route = health.route ? `${health.route.local}/${health.route.remote}/${health.route.protocol}` : "";
    if (route && route !== live.lastRoute) {
      if (live.lastRoute) this.diag("route_changed");
      live.lastRoute = route;
    }
    const localQ = live.quality.get(live.room.localParticipant.identity);
    const quality = Math.min(health.level || 4, localQ ?? 4);
    const elapsed = (Date.now() - live.record.started) / 1000;
    if (!live.prevSnap || Math.floor(elapsed) % 2 === 0) {
      live.record.samples.push({
        t: Math.round(elapsed),
        rtt: health.rttMs,
        jitter: health.jitterMs,
        lossIn: health.lossInPct,
        lossOut: health.lossOutPct,
        availOut: health.availableOutKbps,
        aIn: health.audioInKbps,
        aOut: health.audioOutKbps,
        vIn: health.videoInKbps,
        vOut: health.videoOutKbps,
        wOut: health.videoOut?.width ?? null,
        hOut: health.videoOut?.height ?? null,
        fpsOut: health.videoOut?.fps ?? null,
        wIn: health.videoIn?.width ?? null,
        hIn: health.videoIn?.height ?? null,
        fpsIn: health.videoIn?.fps ?? null,
        freezes: health.freezeCount,
        freezeSecs: health.freezeSecs,
        concealed: health.concealedSamples,
        local: health.route?.local ?? "unknown",
        remote: health.route?.remote ?? "unknown",
        proto: health.route?.protocol ?? "unknown",
        level: quality,
      });
    }
    live.prevSnap = snap;
    this.checkEncryption();
    this.patch({ health, quality: this.ui.connection === "reconnecting" ? 0 : quality });
    this.detectStall(live, health, snap);
    // Judge congestion only while audio flows: an outage or a path change
    // (no packets at all) is not a bandwidth problem, and neither is the
    // backlog that arrives in the seconds after one.
    const flowing = performance.now() - live.audioProgressAt < 1200 && performance.now() - live.stallEndedAt > 3000;
    if (!flowing) protectionPause(live.protect);
    if (flowing && this.ui.connection === "connected" && live.connectedAt && performance.now() - live.connectedAt > 3000) {
      const lp = live.room.localParticipant;
      const decision = protectionStep(live.protect, { now: performance.now(), health, sendingVideo: lp.isCameraEnabled || lp.isScreenShareEnabled || live.ownCameraPaused });
      if (decision.changed) {
        this.diag(decision.changed === "up" ? "protection_up" : "protection_down", { step: decision.step });
        await this.applyProtection(live, decision.uplinkProblem);
        if (decision.changed === "down") {
          this.transient(decision.step === 0 ? "The network is better. Video is back to full quality." : "The network is better. Video is coming back.", "info");
        }
      }
    }
  }

  private heartbeat() {
    const live = this.live;
    if (!live || !this.ui || live.room.state !== ConnectionState.Connected) return;
    const now = performance.now();
    const per: Record<string, number> = {};
    let min = Number.POSITIVE_INFINITY;
    for (const p of live.room.remoteParticipants.values()) {
      if (!this.isMember(p.identity)) continue;
      const at = live.lastRxEnergy.get(p.identity);
      const age = at === undefined ? Math.round(now - (live.connectedAt ?? now)) : Math.round(now - at);
      per[p.identity] = age;
      min = Math.min(min, age);
    }
    const mic = this.ui.mic === "muted" ? "muted" : this.ui.mic === "blocked" ? "blocked" : this.ui.mic === "on" && this.ui.micSilentSecs < 5 ? "on" : "silent";
    const body = { v: 1, rx_audio_age_ms: Number.isFinite(min) ? min : 0, mic, per };
    void live.room.localParticipant
      .publishData(new TextEncoder().encode(JSON.stringify(body)), { reliable: true, topic: HB_TOPIC })
      .catch(() => undefined);
    this.syncPeers();
  }

  // ---- what the person needs to know

  private transient(text: string, tone: CallAlert["tone"]) {
    const live = this.live;
    if (!live) return;
    const id = `t${Math.random().toString(36).slice(2)}`;
    live.transient.push({ id, text, tone });
    this.emit();
    setTimeout(() => {
      live.transient = live.transient.filter((a) => a.id !== id);
      if (this.live === live) this.emit();
    }, 7000);
  }

  private computeAlerts(): CallAlert[] {
    const ui = this.ui;
    const live = this.live;
    if (!ui || !live || ui.phase === "ended" || ui.phase === "failed" || ui.phase === "ringing") return [];
    const out: CallAlert[] = [];
    if (ui.connection === "reconnecting") {
      out.push({ id: "reconnecting", tone: "warn", text: "The connection dropped. Miisiij is reconnecting and the call stays open." });
    }
    const protectText = protectionWords(ui.protection, ui.cameraPausedByNetwork);
    if (protectText) out.push({ id: "protect", tone: "warn", text: protectText });
    if (ui.needsAudioStart) {
      out.push({ id: "audio", tone: "warn", text: "Your browser paused the call's sound.", action: { label: "Turn on sound", run: () => void this.startAudio() } });
    }
    if (ui.intruders > 0) {
      out.push({ id: "intruder", tone: "bad", text: "Someone who is not in this conversation is in the call. Miisiij does not play their sound or video, and they cannot decrypt yours." });
    }
    const peers = ui.peers;
    if (peers.length) {
      const who = peers.length === 1 ? peers[0].name : peers.length === 2 ? `${peers[0].name} and ${peers[1].name}` : "The others";
      const cant = `${who} can't hear you right now.`;
      if (ui.mic === "muted") out.push({ id: "hear", tone: "warn", text: `${cant} Your microphone is muted.`, action: { label: "Unmute", run: () => void this.toggleMic() } });
      else if (ui.mic === "blocked") out.push({ id: "hear", tone: "bad", text: `${cant} The browser has blocked your microphone. Allow it in the address bar's site settings.`, action: { label: "Try again", run: () => void this.republishMic() } });
      else if (ui.mic === "none") out.push({ id: "hear", tone: "bad", text: `${cant} No microphone was found on this device.`, action: { label: "Try again", run: () => void this.republishMic() } });
      else if (ui.mic === "failed") out.push({ id: "hear", tone: "bad", text: `${cant} Your microphone stopped working.`, action: { label: "Reconnect microphone", run: () => void this.republishMic() } });
      else if (ui.mic === "on" && ui.micSilentSecs >= 5) out.push({ id: "hear", tone: "bad", text: `${cant} Your microphone has sent no sound for ${ui.micSilentSecs} seconds.`, action: { label: "Reconnect microphone", run: () => void this.republishMic() } });
      else if (ui.mic === "on") {
        const deaf = this.peersNotHearing(live);
        if (deaf.length) {
          const names = deaf.length === 1 ? deaf[0].name : "The others";
          out.push({
            id: "hear",
            tone: "bad",
            text: `${names} can't hear you right now. Their device has received no sound from you for ${Math.round(deaf[0].ageMs / 1000)} seconds.`,
            action: { label: "Reconnect microphone", run: () => void this.republishMic() },
          });
        }
      }
      for (const p of peers) {
        if (p.quality === 0) out.push({ id: `lost-${p.identity}`, tone: "warn", text: `${p.name}'s connection dropped. Waiting for them to come back.` });
        else if (p.peerMic === "muted") out.push({ id: `pm-${p.identity}`, tone: "info", text: `${p.name} has muted their microphone.` });
        else if (p.peerMic === "blocked") out.push({ id: `pm-${p.identity}`, tone: "info", text: `${p.name}'s microphone is blocked on their device, so you can't hear them.` });
        else if (p.peerMic === "silent") out.push({ id: `pm-${p.identity}`, tone: "info", text: `${p.name}'s microphone is sending no sound.` });
        if (p.decryptFailures > 20 && !live.lastRxEnergy.has(p.identity)) out.push({ id: `dec-${p.identity}`, tone: "bad", text: `${p.name}'s sound can't be decrypted. Their app may be out of date.` });
      }
    } else if (ui.phase === "active" || ui.phase === "outgoing") {
      const justStarted = ui.activeSince !== null && Date.now() - ui.activeSince < 5000;
      out.push({
        id: "waiting",
        tone: "info",
        text: ui.phase === "outgoing" ? "Ringing." : justStarted ? `Connecting to ${ui.title}.` : "Everyone else has left. Waiting for someone to come back.",
      });
    }
    return [...out, ...live.transient];
  }

  private peersNotHearing(live: Live): { name: string; ageMs: number }[] {
    const ui = this.ui!;
    const now = performance.now();
    const me = live.room.localParticipant.identity;
    const res: { name: string; ageMs: number }[] = [];
    // Only judge while I have actually been talking recently, and not in the
    // first seconds after my microphone was published (on a long link the
    // first sound takes a while to arrive).
    if (!live.lastSpokeAt || now - live.lastSpokeAt > 15_000) return res;
    if (now - live.micSince < 6000) return res;
    for (const p of ui.peers) {
      const hb = live.hb.get(p.identity);
      if (!hb || now - hb.at > 5000) continue; // no fresh report: can't judge
      const age = hb.per && typeof hb.per[me] === "number" ? hb.per[me] : hb.age;
      const heardAt = hb.at - age;
      if (age > 5000 && live.lastSpokeAt - heardAt > 4000) res.push({ name: p.name, ageMs: age });
    }
    return res;
  }

  // ---- devices

  async listDevices(): Promise<{ inputs: MediaDeviceInfo[]; outputs: MediaDeviceInfo[]; cameras: MediaDeviceInfo[] }> {
    const all = await navigator.mediaDevices.enumerateDevices().catch(() => [] as MediaDeviceInfo[]);
    for (const d of all) if (d.label) this.deviceLabels.set(d.deviceId, d.label);
    this.outputs = all.filter((d) => d.kind === "audiooutput");
    return { inputs: all.filter((d) => d.kind === "audioinput"), outputs: this.outputs, cameras: all.filter((d) => d.kind === "videoinput") };
  }

  activeDevice(kind: MediaDeviceKind): string | undefined {
    return this.live?.room.getActiveDevice(kind);
  }

  private label(id: string | undefined, kind: "mic" | "speaker" | "camera"): string {
    if (!id || id === "default") {
      const def = this.deviceLabels.get("default");
      if (def) return def.replace(/^Default - /, "");
      return kind === "speaker" ? "the system default" : "the default device";
    }
    return this.deviceLabels.get(id) || "an unnamed device";
  }

  private async refreshDevices() {
    const live = this.live;
    if (!live || !this.ui) return;
    const { cameras } = await this.listDevices();
    const micTrack = live.room.localParticipant.getTrackPublication(Track.Source.Microphone)?.track?.mediaStreamTrack;
    const camTrack = live.room.localParticipant.getTrackPublication(Track.Source.Camera)?.track?.mediaStreamTrack;
    this.patch({
      devices: {
        mic: micTrack?.label || this.label(live.room.getActiveDevice("audioinput"), "mic"),
        speaker: this.ui.canPickSpeaker ? this.label(live.room.getActiveDevice("audiooutput"), "speaker") : "chosen by your system",
        camera: camTrack?.label || "",
      },
      canFlip: cameras.length > 1 && matchMedia("(pointer: coarse)").matches,
    });
  }

  private async onDeviceChange() {
    const live = this.live;
    if (!live) return;
    const { inputs, outputs, cameras } = await this.listDevices();
    const check = async (kind: MediaDeviceKind, list: MediaDeviceInfo[], what: string) => {
      const active = live.room.getActiveDevice(kind);
      if (!active || active === "default" || list.some((d) => d.deviceId === active)) return;
      this.diag("device_lost", { media: kind === "videoinput" ? "video" : "audio", device: deviceKind(this.deviceLabels.get(active), active) });
      await live.room.switchActiveDevice(kind, "default").catch(() => undefined);
      if (kind === "audioinput") this.attachMeter();
      const now = list.find((d) => d.deviceId === "default") ?? list[0];
      this.transient(`Your ${what} was disconnected. Now using ${now?.label.replace(/^Default - /, "") || "the default one"}.`, "info");
    };
    await check("audioinput", inputs, "microphone");
    await check("audiooutput", outputs, "speaker");
    await check("videoinput", cameras, "camera");
    void this.refreshDevices();
  }

  // ---- ending

  private fail(text: string, callId?: string) {
    if (callId) void this.engine.call("call.end", { call_id: callId, connected: this.mediaFlowed(this.live) }).catch(() => undefined);
    if (this.live) this.live.hangingUp = true;
    this.finish(text, "failed", false, "failed");
  }

  private finish(text: string, outcome: CallRecord["outcome"], remote: boolean, phase: CallPhaseUi = "ended") {
    this.stopRinging();
    const live = this.live;
    if (live) {
      live.hangingUp = true;
      for (const t of live.timers) clearInterval(t);
      if (live.noAnswerTimer) clearTimeout(live.noAnswerTimer);
      void live.meter?.ctx.close();
      for (const els of live.audioEls.values()) els.forEach((el) => el.remove());
      void live.room.disconnect(true);
      if (!live.prepared) void this.saveDiag(remote && outcome === "hangup" ? "remote_hangup" : outcome);
      this.live = null;
      if (this.ui?.phase === "active") playHangupSound();
    }
    if (!this.ui) return;
    this.ui = { ...this.ui, phase, endedText: text, cameraTrack: null, screenTrack: null, peers: [], alerts: [] };
    this.emit();
    // emit() makes a new ui object, so compare a sequence number, not the object.
    const seq = ++this.endSeq;
    setTimeout(
      () => {
        if (this.endSeq === seq && this.ui && (this.ui.phase === "ended" || this.ui.phase === "failed")) {
          this.ui = null;
          this.emit();
        }
      },
      phase === "failed" ? 6000 : 1600,
    );
  }

  dismiss() {
    if (this.ui && (this.ui.phase === "ended" || this.ui.phase === "failed")) {
      this.ui = null;
      this.emit();
    }
  }

  private diag(type: DiagEventType, extra: Partial<DiagEvent> = {}) {
    const live = this.live;
    if (!live) return;
    live.record.events.push({ t: Math.round((Date.now() - live.record.started) / 100) / 10, type, ...extra });
  }

  private async saveDiag(outcome: CallRecord["outcome"]) {
    const live = this.live;
    if (!live) return;
    const rec = live.record;
    if (rec.outcome !== "unknown") return;
    rec.outcome = outcome;
    rec.durationSecs = Math.round((Date.now() - rec.started) / 1000);
    rec.maxParticipants = live.peakParticipants;
    rec.verdict = verdictOf(rec);
    await saveRecord(rec).catch(() => undefined);
  }

  // ---- testing hook (only with ?debug=1)

  async debugSnapshot() {
    const live = this.live;
    const ui = this.ui;
    if (!live || !ui) return { active: false, phase: ui?.phase ?? null, e2ee: false, connectionState: "disconnected", remotes: [], local: { audioPacketsSent: 0 } };
    const snap = await this.collect(live);
    let audioPacketsSent = 0;
    for (const s of snap.send) if (s.type === "outbound-rtp" && (s.kind ?? s.mediaType) === "audio") audioPacketsSent += Number(s.packetsSent ?? 0);
    const remotes = [...live.room.remoteParticipants.values()].map((p) => {
      let audioPacketsReceived = 0;
      let totalAudioEnergy = 0;
      let framesDecoded = 0;
      for (const s of snap.recv) {
        if (s.__peer !== p.identity || s.type !== "inbound-rtp") continue;
        if ((s.kind ?? s.mediaType) === "audio") {
          audioPacketsReceived += Number(s.packetsReceived ?? 0);
          totalAudioEnergy += Number(s.totalAudioEnergy ?? 0);
        } else framesDecoded += Number(s.framesDecoded ?? 0);
      }
      return { identity: p.identity, member: this.isMember(p.identity), encrypted: p.isEncrypted, audioPacketsReceived, totalAudioEnergy, framesDecoded, decryptFailures: live.decryptFailures.get(p.identity) ?? 0, hearsMe: live.hb.get(p.identity) ?? null };
    });
    return {
      active: true,
      callId: ui.callId,
      room: live.view.room ?? null,
      livekitUrl: live.view.url ?? null,
      phase: ui.phase,
      e2ee: live.room.isE2EEEnabled && ui.e2ee === "verified",
      roomE2EE: live.room.isE2EEEnabled,
      connectionState: live.room.state,
      connection: ui.connection,
      mic: ui.mic,
      camera: ui.camera,
      screenSharing: !!ui.screenTrack,
      keyIndex: live.keys.currentIndex,
      local: {
        identity: live.room.localParticipant.identity,
        audioPacketsSent,
        tracksEncrypted: [...live.room.localParticipant.trackPublications.values()].map((p) => ({ source: p.source, encrypted: p.isEncrypted })),
      },
      remotes,
      setup: { ...live.record.setup },
      reconnects: live.record.reconnects,
      alerts: ui.alerts.map((a) => a.text),
      health: ui.health ?? null,
      protection: ui.protection,
      cameraPausedByNetwork: ui.cameraPausedByNetwork,
    };
  }
}

export function useCall(cm: CallManager | null): { ui: CallUi | null; waiting: CallView | null } {
  const ui = useSyncExternalStore(
    cm ? cm.subscribe : () => () => undefined,
    () => cm?.ui ?? null,
  );
  const waiting = useSyncExternalStore(
    cm ? cm.subscribe : () => () => undefined,
    () => cm?.waiting ?? null,
  );
  return { ui, waiting };
}
