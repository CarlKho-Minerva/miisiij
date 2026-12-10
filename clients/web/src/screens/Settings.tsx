import { useEffect, useRef, useState, type FormEvent, type ReactNode } from "react";
import { extensions } from "@extensions";
import type { ArchiveStatus, BackupResult, Contact, DiagInfo, Device } from "../core/types";
import { engine, errorWords } from "../app/services";
import { startOver } from "../app/Root";
import { notify, setState, useApp } from "../state/store";
import { navigate } from "../router";
import { setPrefs, usePrefs } from "../settings/prefs";
import { Confirm, Sheet, Switch, Wordmark, copyText } from "../ui/parts";
import { Icon, type IconName } from "../ui/Icon";
import { SafetyNumber } from "./chat/ConvInfo";
import { setBlocked } from "./chat/Person";
import { Diagnostics } from "./Diagnostics";
import { BackupView, type BackupBusy, type BackupNote } from "./Backup";
import { bumpBackup, useServerKeepsBackups } from "../app/backup";
import { REMOVAL_WAITS, TURN_OFF_BODY, backupResultSentence, backupSubtitle } from "../lib/backup";
import { playTestTone } from "../calls/ringtone";

const SECTIONS: { id: string; title: string; icon: IconName }[] = [
  { id: "profile", title: "Profile", icon: "user" },
  { id: "media", title: "Audio and video", icon: "mic" },
  { id: "notifications", title: "Notifications", icon: "bell" },
  { id: "privacy", title: "Privacy and security", icon: "shield" },
  { id: "backup", title: "Message backup", icon: "archive" },
  { id: "devices", title: "Linked devices", icon: "link" },
  { id: "diagnostics", title: "Diagnostics", icon: "waveform" },
  { id: "assistants", title: "Assistants (off)", icon: "sparkle" },
  { id: "about", title: "About", icon: "info" },
  { id: "account", title: "Sign out or delete account", icon: "alert" },
];

export function Settings({ section }: { section: string | null }) {
  const current = SECTIONS.find((s) => s.id === section);
  const prefs = usePrefs();
  const assistantsTitle = prefs.assistantUrl ? "Assistants (on)" : "Assistants (off)";
  if (!current) {
    return (
      <>
        <header className="screen-head settings-head">
          <button className="round-btn back mobile-only" aria-label="Back to conversations" onClick={() => navigate("/")}>
            <Icon name="back" />
          </button>
          <h1 className="screen-title grow">Settings</h1>
        </header>
        <div className="scroll">
          <div className="page">
            <div className="list-section settings-list">
              {SECTIONS.filter((s) => s.id !== "assistants" || extensions.length > 0).map((s) =>
                s.id === "backup" ? (
                  <BackupRow key={s.id} title={s.title} icon={s.icon} />
                ) : (
                <button key={s.id} className="list-row" onClick={() => navigate(`/settings/${s.id}`)}>
                  <span className="icon-sq">
                    <Icon name={s.icon} size={20} />
                  </span>
                  <span className="grow">{s.id === "assistants" ? assistantsTitle : s.title}</span>
                  <Icon name="chevron" size={18} />
                </button>
                ),
              )}
            </div>
          </div>
        </div>
      </>
    );
  }
  let body: ReactNode = null;
  switch (current.id) {
    case "profile":
      body = <Profile />;
      break;
    case "media":
      body = <MediaSettings />;
      break;
    case "notifications":
      body = <NotificationSettings />;
      break;
    case "privacy":
      body = <Privacy />;
      break;
    case "devices":
      body = <Devices />;
      break;
    case "backup":
      body = <MessageBackup />;
      break;
    case "diagnostics":
      body = <Diagnostics />;
      break;
    case "assistants":
      body = <Assistants />;
      break;
    case "about":
      body = <About />;
      break;
    case "account":
      body = <AccountDanger />;
      break;
  }
  return (
    <>
      <header className="topbar">
        <button className="round-btn back" aria-label="Back to settings" onClick={() => navigate("/settings")}>
          <Icon name="back" />
        </button>
        <h1 className="grow ellipsis">{current.id === "assistants" ? assistantsTitle : current.title}</h1>
      </header>
      <div className="scroll">
        <div className="page">{body}</div>
      </div>
    </>
  );
}

function Row({ label, hint, children }: { label: string; hint?: string; children: ReactNode }) {
  return (
    <div className="list-row">
      <span className="grow">
        {label}
        {hint && (
          <span className="caption" style={{ display: "block" }}>
            {hint}
          </span>
        )}
      </span>
      {children}
    </div>
  );
}

function Profile() {
  const account = useApp((s) => s.account);
  const [name, setName] = useState(account?.display_name ?? "");
  const [busy, setBusy] = useState(false);
  const save = async (e: FormEvent) => {
    e.preventDefault();
    if (!name.trim()) return;
    setBusy(true);
    try {
      await engine().call("account.set_profile", { display_name: name.trim() });
      const acc = await engine().call<typeof account>("account.get");
      setState({ account: acc });
      notify("Your name was saved.");
    } catch (err) {
      notify(errorWords(err), "bad");
    }
    setBusy(false);
  };
  return (
    <form className="stack" onSubmit={save}>
      <div className="field">
        <label htmlFor="p-name">Your name</label>
        <input id="p-name" className="input" value={name} onChange={(e) => setName(e.target.value)} maxLength={64} />
      </div>
      <p className="caption">People you talk to see this name. Your username is {account?.username}, and it can't be changed.</p>
      <button className="btn primary" disabled={busy || !name.trim() || name.trim() === account?.display_name}>
        Save
      </button>
    </form>
  );
}

function useDevices() {
  const [devices, setDevices] = useState<MediaDeviceInfo[]>([]);
  useEffect(() => {
    const load = () => navigator.mediaDevices?.enumerateDevices().then(setDevices).catch(() => undefined);
    load();
    navigator.mediaDevices?.addEventListener?.("devicechange", load);
    return () => navigator.mediaDevices?.removeEventListener?.("devicechange", load);
  }, []);
  return { devices, reload: () => navigator.mediaDevices?.enumerateDevices().then(setDevices).catch(() => undefined) };
}

function MediaSettings() {
  const prefs = usePrefs();
  const { devices, reload } = useDevices();
  const [level, setLevel] = useState(0);
  const [testing, setTesting] = useState<null | "mic" | "camera">(null);
  const [error, setError] = useState("");
  const video = useRef<HTMLVideoElement>(null);
  const hasLabels = devices.some((d) => d.label);
  const canSink = "setSinkId" in HTMLMediaElement.prototype;

  useEffect(() => {
    if (!testing) return;
    let stream: MediaStream | null = null;
    let ctx: AudioContext | null = null;
    let timer: ReturnType<typeof setInterval> | undefined;
    let gone = false;
    (async () => {
      try {
        stream =
          testing === "mic"
            ? await navigator.mediaDevices.getUserMedia({
                audio: {
                  deviceId: prefs.micId ? { exact: prefs.micId } : undefined,
                  echoCancellation: prefs.echoCancellation,
                  noiseSuppression: prefs.noiseSuppression,
                  autoGainControl: prefs.autoGainControl,
                },
              })
            : await navigator.mediaDevices.getUserMedia({ video: { deviceId: prefs.cameraId ? { exact: prefs.cameraId } : undefined } });
        if (gone) return stream.getTracks().forEach((t) => t.stop());
        void reload();
        if (testing === "mic") {
          ctx = new AudioContext();
          const an = ctx.createAnalyser();
          an.fftSize = 1024;
          ctx.createMediaStreamSource(stream).connect(an);
          const buf = new Float32Array(an.fftSize);
          timer = setInterval(() => {
            an.getFloatTimeDomainData(buf);
            let s = 0;
            for (const v of buf) s += v * v;
            const db = 20 * Math.log10(Math.max(Math.sqrt(s / buf.length), 1e-6));
            setLevel(Math.max(0, Math.min(1, (db + 60) / 60)));
          }, 80);
        } else if (video.current) {
          video.current.srcObject = stream;
        }
      } catch (e) {
        setError((e as Error).name === "NotAllowedError" ? "The browser has blocked access. Allow the microphone and camera in the address bar's site settings." : "The device could not start. It may be in use by another app.");
        setTesting(null);
      }
    })();
    return () => {
      gone = true;
      clearInterval(timer);
      stream?.getTracks().forEach((t) => t.stop());
      void ctx?.close();
      setLevel(0);
    };
  }, [testing, prefs.micId, prefs.cameraId, prefs.echoCancellation, prefs.noiseSuppression, prefs.autoGainControl]);

  const picker = (kind: MediaDeviceKind, id: string, value: string, onChange: (v: string) => void, label: string) => (
    <div className="field">
      <label htmlFor={id}>{label}</label>
      <select id={id} className="input" value={value} onChange={(e) => onChange(e.target.value)}>
        <option value="">System default</option>
        {devices
          .filter((d) => d.kind === kind && d.deviceId && d.deviceId !== "default")
          .map((d, i) => (
            <option key={d.deviceId} value={d.deviceId}>
              {d.label || `${label} ${i + 1}`}
            </option>
          ))}
      </select>
    </div>
  );

  return (
    <div className="stack">
      {!hasLabels && <p className="secondary">Device names appear after you allow the microphone or camera once. Use a test below.</p>}
      {error && (
        <p className="error-text" role="alert">
          {error}
        </p>
      )}
      <h2 className="section-title">Microphone</h2>
      {picker("audioinput", "mic", prefs.micId, (v) => setPrefs({ micId: v }), "Microphone")}
      <div className="row">
        <button className="btn small" onClick={() => setTesting(testing === "mic" ? null : "mic")}>
          {testing === "mic" ? "Stop the test" : "Test the microphone"}
        </button>
        <div className="meter grow" role="meter" aria-label="Microphone level" aria-valuemin={0} aria-valuemax={100} aria-valuenow={Math.round(level * 100)}>
          <i style={{ width: `${level * 100}%` }} />
        </div>
      </div>
      {testing === "mic" && <p className="caption">Speak. The bar should move. If it stays still, choose another microphone.</p>}
      <div className="list-section">
        <Row label="Echo cancellation" hint="Stops the other person hearing themselves.">
          <Switch label="Echo cancellation" checked={prefs.echoCancellation} onChange={(v) => setPrefs({ echoCancellation: v })} />
        </Row>
        <Row label="Noise suppression" hint="Reduces background noise like fans and traffic.">
          <Switch label="Noise suppression" checked={prefs.noiseSuppression} onChange={(v) => setPrefs({ noiseSuppression: v })} />
        </Row>
        <Row label="Automatic volume" hint="Keeps your voice at an even level.">
          <Switch label="Automatic volume" checked={prefs.autoGainControl} onChange={(v) => setPrefs({ autoGainControl: v })} />
        </Row>
      </div>
      <h2 className="section-title">Speaker</h2>
      {canSink ? picker("audiooutput", "speaker", prefs.speakerId, (v) => setPrefs({ speakerId: v }), "Speaker") : <p className="secondary">This browser plays sound through the device your system chooses.</p>}
      <button className="btn small" onClick={() => void playTestTone(prefs.speakerId).catch(() => notify("The test sound could not play on that speaker.", "warn"))}>
        Play a test sound
      </button>
      <h2 className="section-title">Camera</h2>
      {picker("videoinput", "camera", prefs.cameraId, (v) => setPrefs({ cameraId: v }), "Camera")}
      <button className="btn small" onClick={() => setTesting(testing === "camera" ? null : "camera")}>
        {testing === "camera" ? "Stop the preview" : "Preview the camera"}
      </button>
      {testing === "camera" && <video ref={video} className="preview-video" autoPlay playsInline muted aria-label="Camera preview" />}
      <p className="caption">These choices apply to the next call.</p>
    </div>
  );
}

function NotificationSettings() {
  const prefs = usePrefs();
  const [perm, setPerm] = useState<NotificationPermission | "unsupported">("Notification" in window ? Notification.permission : "unsupported");
  const convs = useApp((s) => s.convs);
  const order = useApp((s) => s.convOrder);
  return (
    <div className="stack">
      <div className="list-section">
        <Row label="Show notifications" hint={perm === "granted" ? "While Miisiij is open in this browser." : perm === "denied" ? "The browser blocks them. Allow them in the address bar's site settings." : perm === "unsupported" ? "This browser can't show notifications." : "The browser will ask you first."}>
          {perm === "default" ? (
            <button className="btn small primary" onClick={() => void Notification.requestPermission().then(setPerm)}>
              Allow
            </button>
          ) : (
            <Switch label="Show notifications" checked={prefs.notifications && perm === "granted"} disabled={perm !== "granted"} onChange={(v) => setPrefs({ notifications: v })} />
          )}
        </Row>
        <Row label="Sounds" hint="A short sound for new messages and a ringtone for calls.">
          <Switch label="Sounds" checked={prefs.sound} onChange={(v) => setPrefs({ sound: v })} />
        </Row>
      </div>
      <p className="caption">
        Notifications arrive only while Miisiij is open in a tab or window. Notifications when it is closed (web push) are not built, because they need keys on the server. The phone and desktop apps can notify you when closed.
      </p>
      <h2 className="section-title">Muted conversations</h2>
      <div className="list-section">
        {order.map((id) => {
          const c = convs.get(id);
          if (!c || c.left) return null;
          return (
            <Row key={id} label={c.title || "Group"}>
              <Switch
                label={`Mute ${c.title}`}
                checked={c.muted}
                onChange={(v) => void engine().call("conv.set_muted", { conv_id: id, muted: v }).catch((e) => notify(errorWords(e), "bad"))}
              />
            </Row>
          );
        })}
        {!order.length && <p className="secondary" style={{ padding: 12, margin: 0 }}>No conversations yet.</p>}
      </div>
    </div>
  );
}

function Privacy() {
  const account = useApp((s) => s.account);
  const contactsVersion = useApp((s) => s.contactsVersion);
  const [contacts, setContacts] = useState<Contact[]>([]);
  const [safety, setSafety] = useState<Contact | null>(null);
  const [kit, setKit] = useState<string | null>(null);
  const [confirmKit, setConfirmKit] = useState(false);
  useEffect(() => {
    engine()
      .call<Contact[]>("contacts.list")
      .then((l) => setContacts(l.filter((c) => c.user_id !== account?.user_id)))
      .catch(() => undefined);
  }, [contactsVersion]);
  return (
    <div className="stack">
      <div className="list-section">
        <Row label="Read receipts" hint="Let people see when you have read their messages. If off, you don't see theirs either.">
          <Switch
            label="Read receipts"
            checked={!!account?.read_receipts}
            onChange={async (v) => {
              try {
                await engine().call("account.set_read_receipts", { on: v });
                setState({ account: account ? { ...account, read_receipts: v } : account });
              } catch (e) {
                notify(errorWords(e), "bad");
              }
            }}
          />
        </Row>
      </div>
      <h2 className="section-title">Safety numbers</h2>
      <div className="list-section">
        {contacts.map((c) => (
          <button key={c.user_id} className="list-row" onClick={() => setSafety(c)}>
            <span className="grow">
              {c.display_name || c.username} <span className="caption">{c.username}</span>
            </span>
            <span className={c.verified ? "good-text caption" : "caption"}>{c.verified ? "Verified" : "Not verified"}</span>
            <Icon name="chevron" size={18} />
          </button>
        ))}
        {!contacts.length && <p className="secondary" style={{ padding: 12, margin: 0 }}>People you talk to appear here.</p>}
      </div>
      <h2 className="section-title">Blocked people</h2>
      <div className="list-section" data-testid="blocked-list">
        {contacts
          .filter((c) => c.blocked)
          .map((c) => (
            <div key={c.user_id} className="list-row">
              <span className="grow">
                {c.display_name || c.username} <span className="caption">{c.username}</span>
              </span>
              <button
                className="btn small"
                onClick={async () => {
                  try {
                    await setBlocked(c.user_id, false);
                    setContacts((cs) => cs.map((x) => (x.user_id === c.user_id ? { ...x, blocked: false } : x)));
                    notify(`${c.display_name || c.username} is unblocked.`);
                  } catch (e) {
                    notify(errorWords(e), "bad");
                  }
                }}
              >
                Unblock
              </button>
            </div>
          ))}
        {!contacts.some((c) => c.blocked) && <p className="secondary" style={{ padding: 12, margin: 0 }}>You haven't blocked anyone.</p>}
      </div>
      <h2 className="section-title">Recovery kit</h2>
      <div className="card stack">
        <p style={{ margin: 0 }}>A recovery kit lets you get your account back if you lose every device. Write it down and keep it somewhere safe. Anyone who has it can become you on Miisiij.</p>
        <button className="btn" onClick={() => setConfirmKit(true)}>
          Make a recovery kit
        </button>
      </div>
      <h2 className="section-title">What the server can and cannot see</h2>
      <div className="card">
        <p>
          <strong>It cannot see</strong> what you write, your photos, files and voice messages, who reacted to what, what you call groups, your device names, or the sound and picture of your calls. All of that is encrypted on your device before it leaves.
        </p>
        <p style={{ margin: 0 }}>
          <strong>It can see</strong> your username and display name, which devices are in which conversations, when messages are sent and how big they are, the size of files, when calls happen and who joins them, and your IP address.
        </p>
      </div>
      <h2 className="section-title">About using Miisiij in a web browser</h2>
      <div className="card">
        <p>
          A web page is only as trustworthy as the server that delivers it. Each time you open Miisiij here, your browser runs the code that server sends. If someone took over the server, they could send code that reads your messages on this device.
        </p>
        <p>
          The installed Miisiij apps for desktop and phone are the stronger choice. Their code is fixed when you install them, so the server alone cannot change it.
        </p>
        <p style={{ margin: 0 }}>
          On this device, your messages are stored encrypted. The key is kept by the browser in a form scripts can use but cannot read out. That protects the stored file if it is copied, not against code running in this page.
        </p>
      </div>
      {safety && <SafetyNumber userId={safety.user_id} name={safety.display_name || safety.username} onClose={() => setSafety(null)} />}
      {confirmKit && (
        <Confirm
          title="Make a new recovery kit?"
          body={<p>Any kit you made before stops working. Have a pen and paper ready.</p>}
          confirm="Make it now"
          onClose={() => setConfirmKit(false)}
          onConfirm={async () => {
            setConfirmKit(false);
            try {
              const r = await engine().call<{ kit: string }>("recovery.create");
              setKit(r.kit);
            } catch (e) {
              notify(errorWords(e), "bad");
            }
          }}
        />
      )}
      {kit && <RecoveryKit kit={kit} onClose={() => setKit(null)} />}
    </div>
  );
}

// ---- message backup (docs/ENGINE_API.md, "Message archive")

function useArchiveStatus(): [ArchiveStatus | null, (s: ArchiveStatus) => void, () => Promise<void>] {
  const version = useApp((s) => s.backupVersion);
  const [status, setStatus] = useState<ArchiveStatus | null>(null);
  const read = () =>
    engine()
      .call<ArchiveStatus>("archive.status")
      .then(setStatus)
      .catch(() => undefined);
  useEffect(() => {
    void read();
  }, [version]);
  return [status, setStatus, read];
}

/** The settings row, with what the backup is doing under its name. */
function BackupRow({ title, icon }: { title: string; icon: IconName }) {
  const [status] = useArchiveStatus();
  const keeps = useServerKeepsBackups();
  // A server that stopped keeping backups still lets the switch be turned off.
  const disabled = keeps === false && !status?.enabled;
  const sub = backupSubtitle(status, disabled ? false : keeps === false ? null : keeps);
  return (
    <button className="list-row" disabled={disabled} onClick={() => navigate("/settings/backup")}>
      <span className="icon-sq">
        <Icon name={icon} size={20} />
      </span>
      <span className="grow">
        {title}
        {sub && (
          <span className="caption" style={{ display: "block" }} data-testid="backup-subtitle">
            {sub}
          </span>
        )}
      </span>
      {!disabled && <Icon name="chevron" size={18} />}
    </button>
  );
}

/** Set when turning on was refused for want of a recovery kit, so coming
 *  back to this screen tries again. */
const TURN_ON_AFTER_KIT = "miisiij.backup.turnOnAfterKit";

function MessageBackup() {
  const [status, setStatus, read] = useArchiveStatus();
  const keeps = useServerKeepsBackups();
  const [busy, setBusy] = useState<BackupBusy>(null);
  const [needsKit, setNeedsKit] = useState<string | null>(null);
  const [note, setNote] = useState<BackupNote>(null);
  const [askOff, setAskOff] = useState(false);
  const [kit, setKit] = useState<string | null>(null);

  const backUpNow = async () => {
    setBusy("now");
    setNote(null);
    try {
      const r = await engine().call<BackupResult>("archive.backup_now");
      setNote({ text: backupResultSentence(r), tone: "info" });
    } catch (e) {
      // A failed attempt is recorded as `last_error`, which the screen shows
      // as the engine wrote it; anything else is said here.
      const s = await engine()
        .call<ArchiveStatus>("archive.status")
        .catch(() => null);
      if (!s?.last_error) setNote({ text: errorWords(e), tone: "bad" });
    }
    await read();
    bumpBackup();
    setBusy(null);
  };

  const turnOn = async () => {
    setBusy("on");
    setNote(null);
    try {
      const s = await engine().call<ArchiveStatus>("archive.set_enabled", { on: true });
      setStatus(s);
      setNeedsKit(null);
      sessionStorage.removeItem(TURN_ON_AFTER_KIT);
      bumpBackup();
      setBusy(null);
      // The first backup right away, so the person sees it work.
      if (s.enabled && s.due) await backUpNow();
      return;
    } catch (e) {
      if ((e as { code?: string }).code === "archive_needs_kit") {
        setNeedsKit(errorWords(e));
        sessionStorage.setItem(TURN_ON_AFTER_KIT, "1");
      } else setNote({ text: errorWords(e), tone: "bad" });
    }
    setBusy(null);
  };

  const turnOff = async () => {
    setAskOff(false);
    setBusy("off");
    setNote(null);
    setNeedsKit(null);
    sessionStorage.removeItem(TURN_ON_AFTER_KIT);
    try {
      setStatus(await engine().call<ArchiveStatus>("archive.set_enabled", { on: false }));
    } catch (e) {
      const s = await engine()
        .call<ArchiveStatus>("archive.status")
        .catch(() => null);
      if (s) setStatus(s);
      // Off here already; only the removal on the server waits.
      if ((e as { code?: string }).code === "network" && s && !s.enabled) setNote({ text: REMOVAL_WAITS, tone: "info" });
      else setNote({ text: errorWords(e), tone: "bad" });
    }
    bumpBackup();
    setBusy(null);
  };

  // Back from making a recovery kit elsewhere: try turning on again, once.
  useEffect(() => {
    if (sessionStorage.getItem(TURN_ON_AFTER_KIT)) {
      sessionStorage.removeItem(TURN_ON_AFTER_KIT);
      void turnOn();
    }
  }, []);

  return (
    <>
      <BackupView
        status={status}
        keeps={keeps}
        busy={busy}
        needsKit={needsKit}
        note={note}
        onSwitch={(v) => (v ? void turnOn() : setAskOff(true))}
        onBackUpNow={() => void backUpNow()}
        onMakeKit={async () => {
          try {
            const r = await engine().call<{ kit: string }>("recovery.create");
            setKit(r.kit);
          } catch (e) {
            notify(errorWords(e), "bad");
          }
        }}
      />
      {askOff && <Confirm title="Turn off message backup?" body={<p>{TURN_OFF_BODY}</p>} confirm="Turn off" danger onClose={() => setAskOff(false)} onConfirm={() => void turnOff()} />}
      {kit && (
        <RecoveryKit
          kit={kit}
          onClose={() => {
            setKit(null);
            // The person is back from the kit: try turning backups on again.
            void turnOn();
          }}
        />
      )}
    </>
  );
}

function RecoveryKit({ kit, onClose }: { kit: string; onClose: () => void }) {
  const [saved, setSaved] = useState(false);
  return (
    <Sheet full title="Write this down" onClose={onClose} closable={saved}>
      <div className="stack" style={{ maxWidth: 560, margin: "0 auto" }}>
        <p>This is your recovery kit. It is shown only now. Write it on paper and keep it somewhere safe, like where you keep your passport.</p>
        <div className="kit" data-testid="recovery-kit">
          {kit}
        </div>
        <p className="caption">Anyone who has this can take over your account. Don't send it in a message or keep it in a photo.</p>
        <button className="btn" onClick={() => void copyText(kit).then((ok) => notify(ok ? "Copied. Paste it into your password manager, then clear your clipboard." : "Copying didn't work here.", ok ? "info" : "warn"))}>
          Copy, for a password manager
        </button>
        <label className="row">
          <input type="checkbox" checked={saved} onChange={(e) => setSaved(e.target.checked)} style={{ width: 22, height: 22 }} />
          <span>I wrote it down</span>
        </label>
        <button className="btn primary block" disabled={!saved} onClick={onClose}>
          Done
        </button>
      </div>
    </Sheet>
  );
}

function Devices() {
  const devicesVersion = useApp((s) => s.devicesVersion);
  const account = useApp((s) => s.account);
  const [list, setList] = useState<Device[] | null>(null);
  const [error, setError] = useState("");
  const [rename, setRename] = useState(account?.device_name ?? "");
  const [linking, setLinking] = useState(false);
  const [revoke, setRevoke] = useState<Device | null>(null);
  const load = () =>
    engine()
      .call<Device[]>("devices.list")
      .then((l) => (setList(l), setError("")))
      .catch((e) => setError(errorWords(e)));
  useEffect(() => {
    void load();
  }, [devicesVersion]);
  return (
    <div className="stack">
      {error && <p className="error-text">{error}</p>}
      <div className="list-section" data-testid="device-list">
        {list?.map((d) => (
          <div key={d.device_id} className="list-row">
            <Icon name={d.current ? "check" : "link"} />
            <span className="grow">
              {d.name || "Unnamed device"}
              {d.current && <span className="caption"> (this device)</span>}
              <span className="caption" style={{ display: "block" }}>
                Added {new Date(d.created_at > 1e12 ? d.created_at : d.created_at * 1000).toLocaleDateString(undefined, { day: "numeric", month: "long", year: "numeric" })}
              </span>
            </span>
            {!d.current && (
              <button className="btn small danger" onClick={() => setRevoke(d)}>
                Remove
              </button>
            )}
          </div>
        ))}
        {!list && !error && <p className="secondary" style={{ padding: 12, margin: 0 }}>Loading.</p>}
      </div>
      <form
        className="row"
        onSubmit={async (e) => {
          e.preventDefault();
          try {
            await engine().call("devices.rename", { name: rename.trim() });
            setState({ account: account ? { ...account, device_name: rename.trim() } : account });
            notify("This device was renamed.");
            void load();
          } catch (err) {
            notify(errorWords(err), "bad");
          }
        }}
      >
        <label htmlFor="dev-rename" className="visually-hidden">
          Name of this device
        </label>
        <input id="dev-rename" className="input grow" value={rename} onChange={(e) => setRename(e.target.value)} maxLength={48} />
        <button className="btn" disabled={!rename.trim()}>
          Rename this device
        </button>
      </form>
      <button className="btn primary" onClick={() => setLinking(true)}>
        Link a new device
      </button>
      {linking && <LinkNew onClose={() => (setLinking(false), void load())} />}
      {revoke && (
        <Confirm
          title={`Remove ${revoke.name || "this device"}?`}
          body={
            <p>
              {revoke.name || "That device"} will be signed out and its copy of your messages deleted the next time it connects. It can't read anything new from now on. Your conversations get new keys.
            </p>
          }
          confirm="Remove the device"
          danger
          onClose={() => setRevoke(null)}
          onConfirm={async () => {
            const d = revoke;
            setRevoke(null);
            try {
              await engine().call("devices.revoke", { device_id: d.device_id });
              notify(`${d.name || "The device"} was removed.`);
              void load();
            } catch (e) {
              notify(errorWords(e), "bad");
            }
          }}
        />
      )}
    </div>
  );
}

function LinkNew({ onClose }: { onClose: () => void }) {
  const [payload, setPayload] = useState("");
  const [scanning, setScanning] = useState(false);
  const [state, setStateL] = useState<"idle" | "busy" | "done">("idle");
  const [error, setError] = useState("");
  const video = useRef<HTMLVideoElement>(null);
  const canScan = "BarcodeDetector" in window;

  useEffect(() => {
    if (!scanning) return;
    let stream: MediaStream | null = null;
    let timer: ReturnType<typeof setInterval> | undefined;
    let gone = false;
    (async () => {
      try {
        stream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: "environment" } });
        if (gone) return stream.getTracks().forEach((t) => t.stop());
        if (video.current) video.current.srcObject = stream;
        const Detector = (window as unknown as { BarcodeDetector: new (o: { formats: string[] }) => { detect(v: HTMLVideoElement): Promise<{ rawValue: string }[]> } }).BarcodeDetector;
        const det = new Detector({ formats: ["qr_code"] });
        timer = setInterval(async () => {
          if (!video.current || video.current.readyState < 2) return;
          const codes = await det.detect(video.current).catch(() => []);
          if (codes[0]?.rawValue) {
            setPayload(codes[0].rawValue);
            setScanning(false);
          }
        }, 300);
      } catch {
        setError("The camera could not start. Paste the code instead.");
        setScanning(false);
      }
    })();
    return () => {
      gone = true;
      clearInterval(timer);
      stream?.getTracks().forEach((t) => t.stop());
    };
  }, [scanning]);

  const approve = async (e?: FormEvent) => {
    e?.preventDefault();
    if (!payload.trim()) return;
    setStateL("busy");
    setError("");
    try {
      await engine().call("link.approve", { payload: payload.trim() });
      // The engine adds the new device everywhere over the next few syncs.
      for (let i = 0; i < 5; i++) {
        await new Promise((r) => setTimeout(r, 1200));
        await engine().call("sync.run").catch(() => undefined);
      }
      setStateL("done");
    } catch (err) {
      setError(errorWords(err));
      setStateL("idle");
    }
  };

  return (
    <Sheet title="Link a new device" onClose={onClose}>
      {state === "done" ? (
        <div className="stack">
          <p>The new device is linked. It will show your conversations in a moment.</p>
          <button className="btn primary" onClick={onClose}>
            Done
          </button>
        </div>
      ) : (
        <form className="stack" onSubmit={approve}>
          <p>On the new device, choose "I already use Miisiij on another device". It shows a code. Scan it here, or paste the text under it.</p>
          {canScan && (
            <button type="button" className="btn" onClick={() => setScanning((s) => !s)}>
              <Icon name="qr" size={20} /> {scanning ? "Stop scanning" : "Scan the code with the camera"}
            </button>
          )}
          {scanning && <video ref={video} className="preview-video" style={{ transform: "none" }} autoPlay playsInline muted aria-label="Camera, looking for the code" />}
          <div className="field">
            <label htmlFor="link-payload">Code from the new device</label>
            <textarea id="link-payload" className="input" rows={3} value={payload} onChange={(e) => setPayload(e.target.value)} spellCheck={false} />
          </div>
          {error && (
            <p className="error-text" role="alert">
              {error}
            </p>
          )}
          <p className="caption">Only link a device you are holding. A linked device can read all your new messages.</p>
          <button className="btn primary" disabled={state === "busy" || !payload.trim()}>
            {state === "busy" ? "Linking" : "Link this device"}
          </button>
        </form>
      )}
    </Sheet>
  );
}

function Assistants() {
  return (
    <div className="stack">
      <p className="secondary">Assistants are off unless you set one up. An assistant runs only when you start it, sees only what you select, and can't send messages or change anything.</p>
      {extensions.map((x) => (
        <div key={x.id} className="card stack">
          <h2 style={{ fontSize: 18 }}>{x.name}</h2>
          <p className="caption" style={{ margin: 0 }}>
            It needs: {x.needs}
          </p>
          {x.Settings && <x.Settings />}
        </div>
      ))}
    </div>
  );
}

function About() {
  const version = useApp((s) => s.version);
  const account = useApp((s) => s.account);
  const [info, setInfo] = useState<DiagInfo | null>(null);
  const prefs = usePrefs();
  useEffect(() => {
    engine()
      .call<DiagInfo>("diag.info")
      .then(setInfo)
      .catch(() => undefined);
  }, []);
  return (
    <div className="stack">
      <Wordmark size={34} />
      <p>Miisiij is a private messenger for a family, run on your own server. Messages, files and calls are end-to-end encrypted.</p>
      <div className="list-section">
        <Row label="Web app">
          <span className="caption tabular">{__APP_VERSION__}</span>
        </Row>
        <Row label="Engine">
          <span className="caption tabular">{version}</span>
        </Row>
        <Row label="Server">
          <span className="caption">{account?.server.replace(/^https?:\/\//, "")}</span>
        </Row>
        {info && (
          <Row label="Stored on this device">
            <span className="caption tabular">
              {info.conversations} conversations, {info.messages} messages, {info.outbox} waiting to send
            </span>
          </Row>
        )}
      </div>
      <h2 className="section-title">Appearance</h2>
      <div className="field">
        <label htmlFor="theme">Theme</label>
        <select id="theme" className="input" value={prefs.theme} onChange={(e) => setPrefs({ theme: e.target.value as "system" | "light" | "dark" })}>
          <option value="system">Same as this device</option>
          <option value="light">Light</option>
          <option value="dark">Dark</option>
        </select>
      </div>
    </div>
  );
}

function AccountDanger() {
  const [ask, setAsk] = useState<null | "out" | "delete">(null);
  const [busy, setBusy] = useState(false);
  const [typed, setTyped] = useState("");
  const account = useApp((s) => s.account);
  const go = async (method: string) => {
    setBusy(true);
    try {
      await engine().call(method);
      await startOver();
    } catch (e) {
      notify(errorWords(e), "bad");
      setBusy(false);
    }
  };
  return (
    <div className="stack">
      <div className="card stack">
        <h2 style={{ fontSize: 18 }}>Sign out of this browser</h2>
        <p style={{ margin: 0 }}>Deletes your messages from this browser. Your account and your other devices keep working. To also free this device's place on the server, remove it later from Linked devices on another device.</p>
        <button className="btn danger" onClick={() => setAsk("out")}>
          Sign out
        </button>
      </div>
      <div className="card stack">
        <h2 style={{ fontSize: 18 }}>Delete your account</h2>
        <p style={{ margin: 0 }}>Deletes your account from the server and signs out every device. People you talk to keep the messages already on their devices. This can't be undone.</p>
        <button className="btn danger solid" onClick={() => setAsk("delete")}>
          Delete my account
        </button>
      </div>
      {ask === "out" && (
        <Confirm
          title="Sign out of this browser?"
          body={<p>Your messages are deleted from this browser now. You can come back by linking this browser to another device or with your recovery kit. Earlier messages won't come back to this browser.</p>}
          confirm="Sign out and delete"
          danger
          busy={busy}
          onClose={() => setAsk(null)}
          onConfirm={() => void go("account.sign_out")}
        />
      )}
      {ask === "delete" && (
        <Sheet title="Delete your account?" onClose={() => setAsk(null)}>
          <div className="stack">
            <p>This deletes the account {account?.username} from the server, signs out all your devices, and deletes your messages from them. Your recovery kit stops working. Nobody can undo this.</p>
            <div className="field">
              <label htmlFor="del-confirm">Type your username to confirm</label>
              <input id="del-confirm" className="input" value={typed} onChange={(e) => setTyped(e.target.value)} autoCapitalize="off" autoCorrect="off" spellCheck={false} />
            </div>
            <div className="sheet-actions">
              <button className="btn" onClick={() => setAsk(null)} disabled={busy}>
                Cancel
              </button>
              <button className="btn danger solid" disabled={busy || typed.trim() !== account?.username} onClick={() => void go("account.delete")}>
                Delete everything
              </button>
            </div>
          </div>
        </Sheet>
      )}
    </div>
  );
}
