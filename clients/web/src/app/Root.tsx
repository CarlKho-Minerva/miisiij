// Boots the engine (one tab owns the store), then shows onboarding, the app,
// or a plain explanation of what went wrong.
import { useEffect, useState } from "react";
import { EngineClient, type FatalInfo } from "../core/client";
import { acquireTabLock } from "../core/tabLock";
import type { Account, Conversation, Message } from "../core/types";
import { AppStore, dismissNotice, getState, notify, setState, useApp } from "../state/store";
import { joinArrived, loadPendingJoin, setPendingJoin } from "./join";
import { CallManager } from "../calls/CallManager";
import { CallLayer } from "../calls/CallScreen";
import { playMessageSound } from "../calls/ringtone";
import { getPrefs } from "../settings/prefs";
import { Onboarding } from "../screens/Onboarding";
import { Shell } from "./Shell";
import { services } from "./services";
import { cancelBackupCheck, scheduleBackupCheck } from "./backup";
import { Confirm, Wordmark } from "../ui/parts";
import { Icon } from "../ui/Icon";
import { navigate } from "../router";

let booting: Promise<void> | null = null;

function onLockLost() {
  void services.calls?.hangup();
  services.engine?.terminate();
  services.engine = null;
  services.store = null;
  services.calls = null;
  setState({ phase: "other_tab" });
}

function boot(steal: boolean): Promise<void> {
  if (booting && !steal) return booting;
  booting = (async () => {
    setState({ phase: "loading", fatal: null });
    const owned = await acquireTabLock(steal, onLockLost);
    if (!owned) {
      setState({ phase: "other_tab" });
      return;
    }
    const engine = new EngineClient();
    const store = new AppStore(engine);
    const calls = new CallManager(engine);
    services.engine = engine;
    services.store = store;
    services.calls = calls;
    // Tests only (?debug=1, kept for the tab's session): reach the engine.
    if (sessionStorage.getItem("miisiij.debug") === "1") Object.assign(window as object, { __miisiijEngine: engine, __miisiijState: getState });
    store.hooks = {
      onIncomingMessage: incomingMessage,
      onCallEvent: (c, incoming) => calls.onCallEvent(c, incoming),
      onConvsChanged: () => {
        const p = getState().pendingJoin;
        const id = p ? joinArrived(p) : null;
        if (p && id) {
          setPendingJoin(null);
          notify(`You were added to ${getState().convs.get(id)?.title || "the family group"}.`);
          navigate(`/c/${encodeURIComponent(id)}`);
        }
      },
    };
    setState({ pendingJoin: loadPendingJoin() });
    try {
      const { account, version } = await engine.ready;
      setState({ version, account });
      if (!account) setState({ phase: "onboarding" });
      else await enterApp();
    } catch (e) {
      const f = e as FatalInfo;
      setState({ phase: "fatal", fatal: { code: f.code ?? "open_failed", message: f.message ?? String(e) } });
    }
  })();
  return booting;
}

/** After registering, linking or restoring, or on start with an account.
 *  `fromOnboarding` clears an invitation address that was just used, so the
 *  signed-in app does not offer to join with it again. */
export async function enterApp(fromOnboarding = false) {
  if (fromOnboarding && location.pathname.startsWith("/i/")) history.replaceState(null, "", "/");
  const engine = services.engine!;
  const store = services.store!;
  const account = await engine.call<Account | null>("account.get");
  setState({ account });
  await store.loadConversations();
  const calls = await store.loadCalls();
  setState({ phase: "app" });
  services.calls?.resume(calls);
  scheduleBackupCheck();
}

function announce(text: string) {
  const el = document.getElementById("live-messages");
  if (el) el.textContent = text;
}

function incomingMessage(m: Message, conv: Conversation | undefined) {
  const s = getState();
  const visible = !document.hidden && document.hasFocus();
  const onScreen = s.openConv === m.conv_id && visible;
  const preview = m.text || (m.attachments.length ? (m.attachments[0].voice ? "Voice message" : m.attachments[0].mime.startsWith("image/") ? "Photo" : m.attachments[0].mime.startsWith("video/") ? "Video" : "File") : "");
  const title = conv?.kind === "group" ? `${m.sender_name} in ${conv.title}` : m.sender_name || conv?.title || "New message";
  announce(`${title}: ${preview}`);
  if (onScreen || conv?.muted) return;
  const prefs = getPrefs();
  if (prefs.sound && visible) playMessageSound();
  if (!visible && prefs.notifications && "Notification" in window && Notification.permission === "granted") {
    try {
      const n = new Notification(title, { body: preview, tag: m.conv_id });
      n.onclick = () => {
        window.focus();
        navigate(`/c/${encodeURIComponent(m.conv_id)}`);
        n.close();
      };
    } catch {
      /* not available */
    }
  }
}

function Centered({ children }: { children: React.ReactNode }) {
  return (
    <div className="onboard">
      <div className="inner" style={{ textAlign: "center" }}>
        <div className="brand">
          <Wordmark size={44} />
        </div>
        {children}
      </div>
    </div>
  );
}

function Toasts() {
  const notices = useApp((s) => s.notices);
  return (
    <div className="toasts" role="status" aria-live="polite">
      {notices.map((n) => (
        <div key={n.id} className={`toast ${n.tone === "bad" ? "bad" : ""}`}>
          <span className="grow">{n.text}</span>
          <button className="icon-btn" aria-label="Dismiss" onClick={() => dismissNotice(n.id)}>
            <Icon name="close" />
          </button>
        </div>
      ))}
    </div>
  );
}

async function startOver() {
  await services.engine?.resetStore().catch(() => undefined);
  services.engine?.terminate();
  try {
    localStorage.clear();
    sessionStorage.clear();
  } catch {
    /* nothing to clear */
  }
  location.replace("/");
}

function FatalScreen({ code, message }: { code: string; message: string }) {
  const [confirm, setConfirm] = useState(false);
  let text: string;
  let canStartOver = true;
  switch (code) {
    case "store_busy":
      text = "Miisiij is still closing in another tab. Wait a moment, then try again.";
      canStartOver = false;
      break;
    case "store_key_lost":
      text = "The key that unlocks this device's stored messages is gone, so they can't be opened. You can start over on this device and sign in again by linking it to another device or with your recovery kit.";
      break;
    case "unsupported":
      text = "This browser can't keep Miisiij's encrypted messages. Use an up-to-date Chrome, Edge, Firefox or Safari, or the Miisiij app.";
      canStartOver = false;
      break;
    case "storage":
      text = `This device's storage failed and Miisiij stopped so nothing gets lost. Close this tab and open Miisiij again. (${message})`;
      canStartOver = false;
      break;
    default:
      text = `Miisiij could not open. ${message}`;
  }
  return (
    <Centered>
      <p className="lead">{text}</p>
      <button className="btn primary block" onClick={() => location.reload()}>
        Try again
      </button>
      {canStartOver && (
        <button className="btn danger block" onClick={() => setConfirm(true)}>
          Start over on this device
        </button>
      )}
      {confirm && (
        <Confirm
          title="Start over on this device?"
          body={<p>This deletes everything Miisiij stored in this browser. Your account and your other devices are not affected.</p>}
          confirm="Delete and start over"
          danger
          onConfirm={() => void startOver()}
          onClose={() => setConfirm(false)}
        />
      )}
    </Centered>
  );
}

export function Root() {
  const phase = useApp((s) => s.phase);
  const fatal = useApp((s) => s.fatal);
  const calls = services.calls;

  useEffect(() => {
    void boot(false);
    const vis = () => {
      services.engine?.hint({ visible: !document.hidden });
      if (document.hidden) cancelBackupCheck();
      else scheduleBackupCheck();
    };
    const on = () => services.engine?.hint({ online: true });
    const off = () => services.engine?.hint({ online: false });
    document.addEventListener("visibilitychange", vis);
    window.addEventListener("online", on);
    window.addEventListener("offline", off);
    return () => {
      document.removeEventListener("visibilitychange", vis);
      window.removeEventListener("online", on);
      window.removeEventListener("offline", off);
    };
  }, []);

  let body: React.ReactNode;
  switch (phase) {
    case "loading":
      body = (
        <Centered>
          <p className="secondary" role="status">
            Opening your messages.
          </p>
        </Centered>
      );
      break;
    case "other_tab":
      body = (
        <Centered>
          <h1>Miisiij is open in another tab</h1>
          <p className="secondary">Only one tab can use your messages at a time.</p>
          <button className="btn primary block" onClick={() => void boot(true)}>
            Use here
          </button>
        </Centered>
      );
      break;
    case "fatal":
      body = <FatalScreen code={fatal?.code ?? ""} message={fatal?.message ?? ""} />;
      break;
    case "signed_out":
      body = (
        <Centered>
          <h1>This device was signed out</h1>
          <p className="secondary">It was removed from your account, so its messages were deleted from this browser.</p>
          <button className="btn primary block" onClick={() => void startOver()}>
            Start again
          </button>
        </Centered>
      );
      break;
    case "onboarding":
      body = <Onboarding />;
      break;
    case "app":
      body = <Shell />;
      break;
  }
  return (
    <>
      {body}
      {phase === "app" && calls && <CallLayer cm={calls} />}
      <Toasts />
      <div id="live-messages" className="visually-hidden" aria-live="polite" />
    </>
  );
}

export { startOver };
