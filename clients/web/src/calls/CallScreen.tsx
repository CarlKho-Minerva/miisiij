// The call screens, always dark and minimal: incoming, voice, video, and
// the floating tile a running call becomes when the person goes back to the
// conversation or the list. Values: design/tokens.md, "Call screens".
import { useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore, type PointerEvent as ReactPointerEvent, type ReactNode } from "react";
import type { LocalVideoTrack, RemoteTrack } from "livekit-client";
import { useCall, type CallManager, type CallUi, type PeerView } from "./CallManager";
import { MEANINGS, routeWords, type Health } from "../lib/stats";
import { clockDuration } from "../lib/format";
import { setPrefs } from "../settings/prefs";
import { useApp } from "../state/store";
import { chatPath, navigate } from "../router";
import { Avatar, Dots } from "../ui/parts";
import { Icon } from "../ui/Icon";

// ---- minimised: a view-only flag, kept per call

let mini = { callId: "", on: false };
const miniSubs = new Set<() => void>();
function setMinimised(callId: string, on: boolean) {
  mini = { callId, on };
  for (const f of miniSubs) f();
}
function useMinimised() {
  return useSyncExternalStore(
    (f) => {
      miniSubs.add(f);
      return () => miniSubs.delete(f);
    },
    () => mini,
  );
}

const live = (ui: CallUi) => ui.phase !== "ended" && ui.phase !== "failed";

export function CallLayer({ cm }: { cm: CallManager }) {
  const { ui, waiting } = useCall(cm);
  const m = useMinimised();
  const minimised = !!ui && live(ui) && m.on && m.callId === ui.callId;
  return (
    <>
      {ui && ui.phase === "ringing" && <Incoming cm={cm} ui={ui} />}
      {ui && ui.phase !== "ringing" && !minimised && <CallScreen cm={cm} ui={ui} />}
      {ui && ui.phase !== "ringing" && minimised && <FloatingTile ui={ui} onOpen={() => setMinimised(ui.callId, false)} />}
      {waiting && (
        <div className="toasts" style={{ top: 16, bottom: "auto", zIndex: 90 }} role="alert">
          <div className="toast">
            <span className="grow">Another call is coming in.</span>
            <button className="btn small primary" onClick={() => void cm.accept(waiting.call_id)}>
              End this call and answer
            </button>
            <button className="btn small" onClick={() => void cm.decline(waiting.call_id)}>
              Decline
            </button>
          </div>
        </div>
      )}
    </>
  );
}

/** The user id of the person a one-to-one call is with, for their colour. */
function usePeerId(ui: CallUi): string | null {
  const peer = useApp((s) => s.convs.get(ui.convId)?.peer ?? null);
  return ui.peers[0]?.userId || peer;
}

function Incoming({ cm, ui }: { cm: CallManager; ui: CallUi }) {
  const accept = useRef<HTMLButtonElement>(null);
  const peerId = usePeerId(ui);
  useEffect(() => accept.current?.focus(), []);
  return (
    <div className="call incoming" role="alertdialog" aria-modal="true" aria-labelledby="inc-title" aria-describedby="inc-desc">
      <div className="call-panel">
        <div className="voice-centre">
          <span className="ring">
            <Avatar name={ui.title} id={ui.group ? ui.convId : peerId} size="large" />
          </span>
          <h1 id="inc-title" className="call-name">
            {ui.title}
          </h1>
          <p id="inc-desc" className="call-sub" aria-live="assertive">
            {ui.video ? "Video call" : "Voice call"}
          </p>
          <p className="call-lock">
            <Icon name="lock" size={14} /> End-to-end encrypted
          </p>
        </div>
        <div className="call-row incoming-row">
          <CallButton label="Decline" kind="end" icon="hangup" onClick={() => void cm.decline(ui.callId)} />
          <CallButton label="Accept" kind="accept" icon={ui.video ? "video" : "phone"} onClick={() => void cm.accept(ui.callId)} btnRef={accept} testId="accept-call" />
        </div>
      </div>
    </div>
  );
}

function CallButton({
  label,
  aria,
  icon,
  kind,
  pressed,
  onClick,
  btnRef,
  testId,
  expanded,
}: {
  label: string;
  aria?: string;
  icon: Parameters<typeof Icon>[0]["name"];
  kind?: "end" | "accept" | "on";
  pressed?: boolean;
  onClick: () => void;
  btnRef?: React.Ref<HTMLButtonElement>;
  testId?: string;
  expanded?: boolean;
}) {
  return (
    <div className="call-btn-wrap">
      <button
        ref={btnRef}
        className={`call-btn${kind ? " " + kind : ""}`}
        aria-label={aria ?? label}
        aria-pressed={pressed}
        aria-expanded={expanded}
        onClick={onClick}
        data-testid={testId}
      >
        <Icon name={icon} size={28} />
      </button>
      <span aria-hidden="true">{label}</span>
    </div>
  );
}

function Video({ track, mirror, contain, label }: { track: RemoteTrack | LocalVideoTrack; mirror?: boolean; contain?: boolean; label: string }) {
  const ref = useRef<HTMLVideoElement>(null);
  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    track.attach(el);
    return () => {
      track.detach(el);
    };
  }, [track]);
  return <video ref={ref} className={`${mirror ? "mirror" : ""}${contain ? " contain" : ""}`} autoPlay playsInline muted aria-label={label} />;
}

function Tile({ p }: { p: PeerView }) {
  const shown = p.screen ?? p.video;
  return (
    <div className={`tile${p.speaking ? " speaking" : ""}${shown ? " has-video" : ""}`} data-testid="tile">
      {shown ? <Video track={shown} contain={!!p.screen} label={p.screen ? `${p.name}'s screen` : `${p.name}'s camera`} /> : <Avatar name={p.name} id={p.userId} size="large" />}
      <span className="label">
        {p.audioMuted && <Icon name="micOff" size={14} />}
        <span className="ellipsis">{p.name}</span>
        <Dots level={p.quality} label={`${p.name}'s connection: ${["lost", "poor", "weak", "good", "excellent"][p.quality] ?? "unknown"}`} />
      </span>
    </div>
  );
}

function useNow(on: boolean) {
  const [now, setNow] = useState(Date.now());
  useEffect(() => {
    if (!on) return;
    const t = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(t);
  }, [on]);
  return now;
}

function Timer({ since }: { since: number }) {
  const now = useNow(true);
  return <span className="tabular">{clockDuration(now - since)}</span>;
}

function MicMeter({ cm }: { cm: CallManager }) {
  const [level, setLevel] = useState(0);
  useEffect(() => cm.onLevel(setLevel), [cm]);
  return (
    <div className="meter" style={{ width: 56 }} role="meter" aria-label="Your microphone level" aria-valuemin={0} aria-valuemax={100} aria-valuenow={Math.round(level * 100)}>
      <i style={{ width: `${level * 100}%` }} />
    </div>
  );
}

function micWords(ui: CallUi): string {
  switch (ui.mic) {
    case "on":
      return ui.micSilentSecs >= 5 ? `No sound from your microphone for ${ui.micSilentSecs} seconds` : "Your microphone is on";
    case "muted":
      return "You muted your microphone";
    case "blocked":
      return "The browser blocked your microphone";
    case "failed":
      return "Your microphone stopped working";
    case "none":
      return "No microphone found";
    default:
      return "Starting your microphone";
  }
}

function phaseWords(ui: CallUi): string {
  if (ui.phase === "ended" || ui.phase === "failed") return ui.endedText ?? "Call ended.";
  if (ui.phase === "outgoing") return "Ringing";
  if (ui.phase === "connecting") return "Connecting";
  if (ui.connection === "reconnecting") return "Reconnecting";
  return "";
}

/** What is wrong right now, in a few words, or null when all is well. */
function problemWords(ui: CallUi): string | null {
  if (!live(ui)) return null;
  if (ui.connection === "reconnecting") return "Reconnecting";
  if (ui.e2ee === "failed") return "Encryption is not working";
  if (ui.mic === "blocked" || ui.mic === "failed" || ui.mic === "none") return micWords(ui);
  if (ui.mic === "on" && ui.micSilentSecs >= 5) return "No sound from your microphone";
  if (ui.phase === "active" && ui.quality <= 1 && ui.peers.length > 0) return "Weak connection";
  if (ui.camera === "blocked") return "The browser blocked your camera";
  if (ui.camera === "failed") return "Your camera is not working";
  if (ui.cameraPausedByNetwork) return "Camera paused to keep your voice clear";
  return null;
}

/** Everything the call can tell about itself: microphone, devices, camera, numbers. */
function Details({ cm, ui }: { cm: CallManager; ui: CallUi }) {
  const quality = ui.connection === "reconnecting" ? 0 : ui.quality;
  return (
    <div className="call-details">
      <p className="row" style={{ gap: 8, margin: 0 }}>
        <span data-testid="mic-state" className={ui.mic === "on" && ui.micSilentSecs < 5 ? "" : "bad-text"}>
          {micWords(ui)}
        </span>
        {ui.mic === "on" && <MicMeter cm={cm} />}
      </p>
      <p className="row" style={{ gap: 8, margin: 0 }}>
        <Dots level={quality} reconnecting={ui.connection === "reconnecting" || ui.phase === "connecting"} label={ui.connection === "reconnecting" ? "Reconnecting" : `Connection: ${["lost", "poor", "weak", "good", "excellent"][quality] ?? "unknown"}`} />
        <span>Connection {ui.connection === "reconnecting" ? "is reconnecting" : (["lost", "poor", "weak", "good", "excellent"][quality] ?? "unknown")}</span>
      </p>
      <p style={{ margin: 0 }}>
        Microphone: {ui.devices.mic || "starting"}. Speaker: {ui.devices.speaker || "the system default"}.
        {ui.devices.camera ? ` Camera: ${ui.devices.camera}.` : ""}
      </p>
      <p style={{ margin: 0 }}>Camera {ui.cameraPausedByNetwork ? "paused to keep your voice clear" : ui.camera === "on" ? "on" : ui.camera === "blocked" ? "blocked by the browser" : ui.camera === "failed" ? "not working" : ui.camera === "starting" ? "starting" : "off"}.</p>
      <HealthPanel ui={ui} />
    </div>
  );
}

/** The flat sheet with everything that is not on the main row. */
function OptionsSheet({ cm, ui, onClose, focus }: { cm: CallManager; ui: CallUi; onClose: () => void; focus: "devices" | "all" }) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    ref.current?.querySelector<HTMLElement>("select, button")?.focus();
    const key = (e: KeyboardEvent) => e.key === "Escape" && onClose();
    window.addEventListener("keydown", key);
    return () => window.removeEventListener("keydown", key);
  }, []);
  const canShare = "getDisplayMedia" in (navigator.mediaDevices ?? {}) && !matchMedia("(pointer: coarse)").matches;
  return (
    <div className="call-sheet" role="dialog" aria-label={focus === "devices" ? "Audio and camera" : "Call options"} ref={ref}>
      <div className="call-sheet-head">
        <h2>{focus === "devices" ? "Audio and camera" : "Call options"}</h2>
        <button className="btn small" onClick={onClose}>
          Done
        </button>
      </div>
      {focus === "all" && (
        <div className="call-sheet-actions">
          <button className="btn small" aria-pressed={ui.camera === "on"} onClick={() => void cm.toggleCamera()}>
            <Icon name={ui.camera === "on" ? "videoOff" : "video"} size={18} /> {ui.camera === "on" ? "Turn camera off" : "Turn camera on"}
          </button>
          {ui.canFlip && ui.camera === "on" && (
            <button className="btn small" onClick={() => void cm.flipCamera()}>
              <Icon name="flip" size={18} /> Switch camera
            </button>
          )}
          {canShare && (
            <button className="btn small" aria-pressed={!!ui.screenTrack} onClick={() => void cm.toggleScreenShare()}>
              <Icon name="screen" size={18} /> {ui.screenTrack ? "Stop sharing" : "Share your screen"}
            </button>
          )}
        </div>
      )}
      <DevicePickers cm={cm} ui={ui} />
      {focus === "all" && <Details cm={cm} ui={ui} />}
    </div>
  );
}

function DevicePickers({ cm, ui }: { cm: CallManager; ui: CallUi }) {
  const [lists, setLists] = useState<{ inputs: MediaDeviceInfo[]; outputs: MediaDeviceInfo[]; cameras: MediaDeviceInfo[] } | null>(null);
  useEffect(() => {
    void cm.listDevices().then(setLists);
  }, []);
  if (!lists) return <p className="call-sub">Looking for your devices.</p>;
  const sel = (kind: MediaDeviceKind, items: MediaDeviceInfo[], label: string, pref: "micId" | "speakerId" | "cameraId") => (
    <div className="field">
      <label htmlFor={`dm-${kind}`}>{label}</label>
      <select
        id={`dm-${kind}`}
        className="input"
        value={cm.activeDevice(kind) ?? "default"}
        onChange={(e) => {
          setPrefs({ [pref]: e.target.value === "default" ? "" : e.target.value });
          void cm.setDevice(kind, e.target.value);
        }}
      >
        {items.map((d, i) => (
          <option key={d.deviceId || i} value={d.deviceId}>
            {d.label || `${label} ${i + 1}`}
          </option>
        ))}
      </select>
    </div>
  );
  return (
    <div className="device-pickers">
      {sel("audioinput", lists.inputs, "Microphone", "micId")}
      {ui.canPickSpeaker ? sel("audiooutput", lists.outputs, "Speaker", "speakerId") : <p className="call-sub">This browser plays call sound through the device your system chooses.</p>}
      {lists.cameras.length > 0 && sel("videoinput", lists.cameras, "Camera", "cameraId")}
    </div>
  );
}

function CallScreen({ cm, ui }: { cm: CallManager; ui: CallUi }) {
  const [sheet, setSheet] = useState<null | "devices" | "all">(null);
  const [statusOpen, setStatusOpen] = useState(false);
  const ended = !live(ui);
  const end = useRef<HTMLButtonElement>(null);
  const peerId = usePeerId(ui);
  useEffect(() => end.current?.focus(), []);
  const status = phaseWords(ui);
  const problem = problemWords(ui);
  const anyVideo = !ended && (ui.peers.some((p) => p.video || p.screen) || !!ui.cameraTrack || !!ui.screenTrack);
  const minimise = () => setMinimised(ui.callId, true);
  const toChat = () => {
    setMinimised(ui.callId, true);
    navigate(chatPath(ui.convId));
  };
  const canShare = "getDisplayMedia" in (navigator.mediaDevices ?? {}) && !matchMedia("(pointer: coarse)").matches;

  const lock =
    ui.e2ee === "verified" ? (
      <span className="call-lock" data-testid="e2ee-verified">
        <Icon name="lock" size={14} /> End-to-end encrypted
      </span>
    ) : (
      <span className="call-lock">
        <Icon name="unlock" size={14} /> {ui.phase === "failed" ? "Not connected" : "Setting up encryption"}
      </span>
    );

  const alerts = (
    <div className="call-alerts" aria-live="assertive">
      {ui.alerts.map((a) => (
        <div key={a.id} className={`call-alert ${a.tone}`} data-testid={`call-alert-${a.id.replace(/-.*$/, "")}`}>
          <span className="grow">{a.text}</span>
          {a.action && (
            <button className="btn small primary" onClick={a.action.run}>
              {a.action.label}
            </button>
          )}
        </div>
      ))}
    </div>
  );

  const statusPill = problem && (
    <div className="status-wrap">
      <button className="status-pill" aria-expanded={statusOpen} onClick={() => setStatusOpen((v) => !v)}>
        <Icon name="alert" size={14} /> {problem}
        <Icon name="down" size={14} />
      </button>
      {statusOpen && <Details cm={cm} ui={ui} />}
    </div>
  );

  const sheetEl = sheet && !ended && <OptionsSheet cm={cm} ui={ui} focus={sheet} onClose={() => setSheet(null)} />;

  if (anyVideo) {
    const peers = ui.peers;
    const solo = peers.length <= 1;
    return (
      <div className="call video-call" role="dialog" aria-modal="true" aria-label={`Call with ${ui.title}`} data-testid="call-screen">
        <div className="call-panel">
          <div className={`video-stage${solo ? " solo" : ` grid n${Math.min(peers.length, 6)}`}`}>
            {peers.length ? (
              peers.map((p) => <Tile key={p.identity} p={p} />)
            ) : (
              <div className="video-wait">
                <Avatar name={ui.title} id={ui.group ? ui.convId : peerId} size="large" />
              </div>
            )}
            {(ui.cameraTrack || ui.screenTrack) && (
              <CornerDraggable className="self-view" initial="br">
                <Video track={(ui.screenTrack ?? ui.cameraTrack)!} mirror={!ui.screenTrack} label={ui.screenTrack ? "Your shared screen" : "Your camera"} />
              </CornerDraggable>
            )}
          </div>
          <div className="video-top">
            <button className="sq-btn" aria-label="Minimise the call" onClick={minimise}>
              <Icon name="down" />
            </button>
            <span className="video-name ellipsis">{ui.title}</span>
            <button ref={end} className="sq-btn end wide" aria-label="Hang up" onClick={() => void cm.hangup()} data-testid="hangup">
              <Icon name="hangup" />
            </button>
          </div>
          <div className="video-overlays">
            {alerts}
            {statusPill}
          </div>
          <div className="video-bottom">
            <div className="timer-pill" {...(ui.e2ee === "verified" ? { "data-testid": "e2ee-verified", "aria-label": "End-to-end encrypted" } : {})}>
              <Icon name={ui.e2ee === "verified" ? "lock" : "unlock"} size={14} />
              <span data-testid="call-status" aria-live="polite">
                {status || (ui.activeSince ? <Timer since={ui.activeSince} /> : "")}
              </span>
            </div>
            <div className="sq-row">
              <button className={`sq-btn${ui.mic === "on" ? "" : " on"}`} aria-pressed={ui.mic !== "on"} aria-label={ui.mic === "on" ? "Mute microphone" : "Turn microphone on"} title={ui.mic === "on" ? "Mute" : "Unmute"} onClick={() => void cm.toggleMic()} data-testid="toggle-mic">
                <Icon name={ui.mic === "on" ? "mic" : "micOff"} />
              </button>
              <button className={`sq-btn${ui.camera === "on" ? "" : " on"}`} aria-pressed={ui.camera === "on"} aria-label={ui.camera === "on" ? "Turn camera off" : "Turn camera on"} title="Camera" onClick={() => void cm.toggleCamera()} data-testid="toggle-camera">
                <Icon name={ui.camera === "on" ? "video" : "videoOff"} />
              </button>
              {ui.canFlip && ui.camera === "on" && (
                <button className="sq-btn" aria-label="Switch camera" title="Flip" onClick={() => void cm.flipCamera()}>
                  <Icon name="flip" />
                </button>
              )}
              {canShare && (
                <button className={`sq-btn${ui.screenTrack ? " on" : ""}`} aria-pressed={!!ui.screenTrack} aria-label={ui.screenTrack ? "Stop sharing your screen" : "Share your screen"} title="Share screen" onClick={() => void cm.toggleScreenShare()} data-testid="toggle-screen">
                  <Icon name="screen" />
                </button>
              )}
              <button className="sq-btn" aria-label="Choose microphone, speaker and camera" aria-expanded={sheet === "devices"} title="Audio" onClick={() => setSheet((s) => (s === "devices" ? null : "devices"))}>
                <Icon name="speaker" />
              </button>
              <button className="sq-btn" aria-label="More call options" aria-expanded={sheet === "all"} title="More" onClick={() => setSheet((s) => (s === "all" ? null : "all"))}>
                <Icon name="more" />
              </button>
              <button className="sq-btn" aria-label="Go to the chat" title="Chat" onClick={toChat}>
                <Icon name="chat" />
              </button>
            </div>
          </div>
          {sheetEl}
        </div>
      </div>
    );
  }

  // Voice, and the end of any call.
  const many = ui.peers.length > 1;
  const one = ui.peers[0];
  return (
    <div className="call voice-call" role="dialog" aria-modal="true" aria-label={`Call with ${ui.title}`} data-testid="call-screen">
      <div className="call-panel">
        <div className="voice-top">
          {!ended ? (
            <button className="sq-btn" aria-label="Minimise the call" onClick={minimise}>
              <Icon name="down" />
            </button>
          ) : (
            <span />
          )}
          {!ended && (
            <span className="row" style={{ gap: 12 }}>
              <button className="sq-btn" aria-label="More call options" aria-expanded={sheet === "all"} onClick={() => setSheet((s) => (s === "all" ? null : "all"))}>
                <Icon name="more" />
              </button>
              <button className="sq-btn" aria-label="Turn camera on" aria-pressed={false} onClick={() => void cm.toggleCamera()} data-testid="toggle-camera">
                <Icon name="video" />
              </button>
            </span>
          )}
        </div>
        {alerts}
        <div className="voice-centre">
          {many ? (
            <div className={`voice-grid n${Math.min(ui.peers.length, 6)}`}>
              {ui.peers.map((p) => (
                <Tile key={p.identity} p={p} />
              ))}
            </div>
          ) : one ? (
            <div className={`voice-one${one.speaking ? " speaking" : ""}`} data-testid="tile">
              <span className="ring">
                <Avatar name={one.name || ui.title} id={one.userId} size="large" />
              </span>
            </div>
          ) : (
            <span className="ring">
              <Avatar name={ui.title} id={ui.group ? ui.convId : peerId} size="large" />
            </span>
          )}
          <h1 className="call-name">{ui.title}</h1>
          <p className="call-sub" data-testid="call-status" aria-live="polite">
            {status || (ui.activeSince ? <Timer since={ui.activeSince} /> : "")}
          </p>
          {!ended && lock}
          {statusPill}
        </div>
        <div className="call-row">
          {ended ? (
            <CallButton label="Close" icon="close" onClick={() => cm.dismiss()} btnRef={end} />
          ) : (
            <>
              <CallButton label="Audio" aria="Choose microphone, speaker and camera" icon="speaker" expanded={sheet === "devices"} kind={sheet === "devices" ? "on" : undefined} onClick={() => setSheet((s) => (s === "devices" ? null : "devices"))} />
              <CallButton label={ui.mic === "on" ? "Mute" : "Unmute"} aria={ui.mic === "on" ? "Mute microphone" : "Turn microphone on"} icon={ui.mic === "on" ? "mic" : "micOff"} kind={ui.mic === "on" ? undefined : "on"} pressed={ui.mic !== "on"} onClick={() => void cm.toggleMic()} testId="toggle-mic" />
              <CallButton label="Chat" aria="Go to the chat" icon="chat" onClick={toChat} />
              <CallButton label="End" aria="Hang up" kind="end" icon="hangup" onClick={() => void cm.hangup()} btnRef={end} testId="hangup" />
            </>
          )}
        </div>
        {sheetEl}
      </div>
    </div>
  );
}

// ---- dragging to the nearest corner

type Corner = "tl" | "tr" | "bl" | "br";

/** A box that can be dragged and snaps to the nearest corner of its
 *  positioned parent (or the window, for a fixed box). A press without a
 *  drag counts as a click. */
function CornerDraggable({
  className,
  initial,
  children,
  onTap,
  label,
  fixed,
}: {
  className: string;
  initial: Corner;
  children: ReactNode;
  onTap?: () => void;
  label?: string;
  fixed?: boolean;
}) {
  const [corner, setCorner] = useState<Corner>(initial);
  const [snaps, setSnaps] = useState(0);
  const ref = useRef<HTMLDivElement>(null);
  const drag = useRef<{ x: number; y: number; id: number; moved: boolean } | null>(null);
  const dropped = useRef<DOMRect | null>(null);

  // After a drop, glide from where it was let go to its corner (FLIP).
  useLayoutEffect(() => {
    const el = ref.current;
    const from = dropped.current;
    dropped.current = null;
    if (!el || !from) return;
    if (matchMedia("(prefers-reduced-motion: reduce)").matches) return;
    const to = el.getBoundingClientRect();
    el.classList.remove("snapping");
    el.style.transform = `translate(${from.left - to.left}px, ${from.top - to.top}px)`;
    void el.offsetWidth;
    el.classList.add("snapping");
    el.style.transform = "";
    const done = () => el.classList.remove("snapping");
    el.addEventListener("transitionend", done, { once: true });
    return () => el.removeEventListener("transitionend", done);
  }, [snaps]);

  const down = (e: ReactPointerEvent) => {
    if (e.button !== 0) return;
    drag.current = { x: e.clientX, y: e.clientY, id: e.pointerId, moved: false };
    ref.current?.setPointerCapture(e.pointerId);
  };
  const move = (e: ReactPointerEvent) => {
    const d = drag.current;
    const el = ref.current;
    if (!d || !el) return;
    const dx = e.clientX - d.x;
    const dy = e.clientY - d.y;
    if (!d.moved && Math.hypot(dx, dy) < 6) return;
    d.moved = true;
    el.classList.remove("snapping");
    el.classList.add("dragging");
    el.style.transform = `translate(${dx}px, ${dy}px)`;
  };
  const up = (e: ReactPointerEvent) => {
    const d = drag.current;
    const el = ref.current;
    drag.current = null;
    if (!d || !el) return;
    if (!d.moved) {
      onTap?.();
      return;
    }
    const r = el.getBoundingClientRect();
    const box = fixed || !el.offsetParent ? { left: 0, top: 0, width: innerWidth, height: innerHeight } : el.offsetParent.getBoundingClientRect();
    const cx = r.left + r.width / 2 - box.left;
    const cy = r.top + r.height / 2 - box.top;
    dropped.current = r;
    el.classList.remove("dragging");
    el.style.transform = "";
    setCorner(`${cy < box.height / 2 ? "t" : "b"}${cx < box.width / 2 ? "l" : "r"}` as Corner);
    setSnaps((n) => n + 1);
    e.preventDefault();
  };
  const role = onTap ? { role: "button", tabIndex: 0, "aria-label": label, onKeyDown: (e: React.KeyboardEvent) => (e.key === "Enter" || e.key === " ") && (e.preventDefault(), onTap()) } : {};
  return (
    <div ref={ref} className={`${className} corner-${corner}`} onPointerDown={down} onPointerMove={move} onPointerUp={up} onPointerCancel={up} {...role}>
      {children}
    </div>
  );
}

/** The call while its screen is hidden: remote video, or a dark tile with
 *  the avatar and the timer. Dragged to any corner; a click returns to it. */
function FloatingTile({ ui, onOpen }: { ui: CallUi; onOpen: () => void }) {
  const peerId = usePeerId(ui);
  const p = ui.peers.find((x) => x.video || x.screen);
  const shown = p ? (p.screen ?? p.video) : null;
  const label = `Return to the call with ${ui.title}`;
  return (
    <CornerDraggable className={`call-tile${shown ? " call-tile-video" : " call-tile-voice"}`} initial="tr" onTap={onOpen} label={label} fixed>
      {shown ? (
        <>
          <Video track={shown} contain={!!p?.screen} label={`${p?.name ?? ui.title}'s camera`} />
          <span className="tile-time">{ui.activeSince ? <Timer since={ui.activeSince} /> : phaseWords(ui)}</span>
        </>
      ) : (
        <>
          <Avatar name={ui.peers[0]?.name || ui.title} id={ui.peers[0]?.userId || (ui.group ? ui.convId : peerId)} />
          <span className="tile-time">{ui.activeSince ? <Timer since={ui.activeSince} /> : phaseWords(ui) || "Calling"}</span>
        </>
      )}
    </CornerDraggable>
  );
}

function f(v: number | null | undefined, unit: string, digits = 0): string {
  return v === null || v === undefined || !Number.isFinite(v) ? "Not measured" : `${v.toFixed(digits)} ${unit}`;
}

function HealthPanel({ ui }: { ui: CallUi }) {
  const h: Health | null = ui.health;
  const rows: [string, string, string][] = h
    ? [
        ["Round trip", f(h.rttMs, "ms"), MEANINGS.rtt],
        ["Jitter", f(h.jitterMs, "ms"), MEANINGS.jitter],
        ["Packet loss in", f(h.lossInPct, "%", 1), MEANINGS.lossIn],
        ["Packet loss out", f(h.lossOutPct, "%", 1), MEANINGS.lossOut],
        ["Available to send", f(h.availableOutKbps, "kbit/s"), MEANINGS.available],
        ["Audio in", f(h.audioInKbps, "kbit/s"), MEANINGS.audioIn],
        ["Audio out", f(h.audioOutKbps, "kbit/s"), MEANINGS.audioOut],
        ["Video in", f(h.videoInKbps, "kbit/s"), MEANINGS.videoIn],
        ["Video out", f(h.videoOutKbps, "kbit/s"), MEANINGS.videoOut],
        ["Codecs", [h.audioCodec, h.videoCodecOut ?? h.videoCodecIn].filter(Boolean).join(", ") || "Not measured", MEANINGS.codec],
        ["Video sent", h.videoOut ? `${h.videoOut.width}x${h.videoOut.height}, ${h.videoOut.fps.toFixed(0)} fps` : "None", MEANINGS.resolutionOut],
        ["Video received", h.videoIn ? `${h.videoIn.width}x${h.videoIn.height}, ${h.videoIn.fps.toFixed(0)} fps` : "None", MEANINGS.resolutionIn],
        ["Freezes", `${h.freezeCount}, ${h.freezeSecs.toFixed(1)} s`, MEANINGS.freezes],
        ["Concealed audio", `${h.concealedSamples.toLocaleString()} samples${h.concealedPct !== null ? ` (${h.concealedPct.toFixed(1)}% recently)` : ""}`, MEANINGS.concealed],
        ["Route", routeWords(h.route), MEANINGS.route],
        ["Reconnects", String(ui.reconnects), MEANINGS.reconnects],
        ["Answer to first sound", f(ui.setup.firstAudioMs, "ms"), MEANINGS.firstAudio],
        ["Answer to first picture", f(ui.setup.firstVideoMs, "ms"), MEANINGS.firstVideo],
      ]
    : [];
  return (
    <details className="health">
      <summary>Connection health</summary>
      {h ? (
        <table data-testid="health-table">
          <tbody>
            {rows.map(([k, v, m]) => (
              <tr key={k}>
                <th scope="row">
                  {k}
                  <span className="meaning">{m}</span>
                </th>
                <td className="num">{v}</td>
              </tr>
            ))}
          </tbody>
        </table>
      ) : (
        <p className="call-sub" style={{ padding: "0 14px 12px" }}>
          Numbers appear a second after the call connects.
        </p>
      )}
    </details>
  );
}
