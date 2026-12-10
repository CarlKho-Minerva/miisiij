// The three ways in, one question per screen, in plain words:
// an invitation (link or typed code), linking to a device you already use,
// or a recovery kit.
import { useEffect, useRef, useState, type FormEvent, type ReactNode } from "react";
import type { ArchiveRestoreResult, InviteInfo } from "../core/types";
import { defaultDeviceName, engine, errorWords } from "../app/services";
import { enterApp } from "../app/Root";
import { notify } from "../state/store";
import { QR, Wordmark, copyText } from "../ui/parts";
import { Icon } from "../ui/Icon";
import { chatPath, navigate } from "../router";
import { APP_STORE_URL, isAppleMobile, parseFragment, parseInvite } from "../lib/invite";
import { joinFromInvite } from "../app/join";
import { doorFrom, isSignupRefusal, suggestFamilyName, welcomeCopy, type Door } from "../lib/welcome";
import { FamilyCodeView, createFamilyGroup } from "./Family";
import { restoreWords } from "../lib/backup";

type Step =
  | { s: "start" }
  | { s: "code" }
  | { s: "landing"; code: string; inviter: string | null; token: string | null }
  | { s: "invite-check"; code: string; inviter: string | null; token: string | null }
  | { s: "invite-name"; code: string; inviter: string | null; token: string | null; info: InviteInfo }
  | { s: "invite-username"; code: string; inviter: string | null; token: string | null; info: InviteInfo; displayName: string }
  | { s: "invite-done"; info: InviteInfo; inviter: string | null }
  | { s: "link" }
  | { s: "restore" }
  | { s: "new-username"; error?: string; username?: string }
  | { s: "new-name"; username: string }
  | { s: "new-refused"; message: string }
  | { s: "new-family"; displayName: string }
  | { s: "new-code"; convId: string; title: string };

const USERNAME = /^[a-z0-9_]{3,24}$/;

function initialStep(): Step {
  const m = location.pathname.match(/^\/i\/([A-Za-z0-9_-]+)/);
  if (m) {
    const { inviter, token } = parseFragment(location.hash);
    // On an iPhone, offer the app first. The link (and its fragment) stays as it is.
    const standalone = (navigator as Navigator & { standalone?: boolean }).standalone === true;
    if (isAppleMobile() && !standalone && !("__TAURI_INTERNALS__" in window)) return { s: "landing", code: m[1], inviter, token };
    return { s: "invite-check", code: m[1], inviter, token };
  }
  return { s: "start" };
}

function Screen({ title, lead, children, step, back }: { title: string; lead?: ReactNode; children: ReactNode; step?: [number, number]; back?: () => void }) {
  const h = useRef<HTMLHeadingElement>(null);
  useEffect(() => h.current?.focus(), [title]);
  return (
    <div className="onboard">
      <div className="inner">
        <div className="onboard-top">
          {back ? (
            <button className="round-btn" aria-label="Back" onClick={back}>
              <Icon name="back" />
            </button>
          ) : (
            <span className="brand">
              <Wordmark size={26} />
            </span>
          )}
          {step && (
            <div className="progress" aria-label={`Step ${step[0]} of ${step[1]}`}>
              {Array.from({ length: step[1] }, (_, i) => (
                <i key={i} className={i < step[0] ? "on" : ""} />
              ))}
            </div>
          )}
        </div>
        <h1 ref={h} tabIndex={-1} className="onboard-title">
          {title}
        </h1>
        {lead && <p className="lead">{lead}</p>}
        {children}
      </div>
    </div>
  );
}

export function Onboarding() {
  const [step, setStep] = useState<Step>(initialStep);
  // Served by a Miisiij server: that server. In the desktop app (no web
  // origin of its own) the person enters the address once.
  const servedByServer = location.protocol === "http:" || location.protocol === "https:";
  const [server, setServer] = useState(() => localStorage.getItem("miisiij.server") || (servedByServer ? location.origin : ""));
  const [editServer, setEditServer] = useState(false);

  // Whether this server lets a person start a family without an invitation.
  // Asked once per server when the welcome screen shows; never waited for.
  const [doors, setDoors] = useState<Record<string, Door>>({});
  const door: Door = doors[server] ?? "closed";
  useEffect(() => {
    if (step.s !== "start" || !server || editServer || server in doors) return;
    let live = true;
    engine()
      .call<{ open_signup?: boolean }>("server.info", { server })
      .then((info) => live && setDoors((d) => ({ ...d, [server]: doorFrom({ ok: true, info }) })))
      .catch(() => live && setDoors((d) => ({ ...d, [server]: doorFrom({ ok: false }) })));
    return () => {
      live = false;
    };
  }, [step.s, server, editServer]);
  const welcome = welcomeCopy(door);

  const otherWays = (
    <div className="choices">
      <button className="choice" onClick={() => setStep({ s: "link" })}>
        <span className="grow">
          <strong>I already use Miisiij on another device</strong>
          <span className="secondary">Add this browser to your account.</span>
        </span>
        <Icon name="chevron" size={20} />
      </button>
      <button className="choice" onClick={() => setStep({ s: "restore" })}>
        <span className="grow">
          <strong>I have a recovery kit</strong>
          <span className="secondary">Get your account back with the words you saved.</span>
        </span>
        <Icon name="chevron" size={20} />
      </button>
    </div>
  );

  const saveServer = (s: string) => {
    const v = s.trim().replace(/\/+$/, "");
    setServer(v);
    localStorage.setItem("miisiij.server", v);
  };

  const serverLine = (
    <div className="caption" style={{ textAlign: "center" }}>
      {editServer ? (
        <form
          className="stack"
          onSubmit={(e) => {
            e.preventDefault();
            setEditServer(false);
          }}
        >
          <div className="field">
            <label htmlFor="server">Server address</label>
            <input id="server" className="input" value={server} onChange={(e) => saveServer(e.target.value)} autoCapitalize="off" autoCorrect="off" spellCheck={false} inputMode="url" />
          </div>
          <button className="btn small">Done</button>
        </form>
      ) : (
        <>
          Server: {server.replace(/^https?:\/\//, "")}{" "}
          <button className="btn link" onClick={() => setEditServer(true)}>
            Change
          </button>
        </>
      )}
    </div>
  );

  switch (step.s) {
    case "start":
      if (!server) return <AskServer onServer={saveServer} />;
      return (
        <Screen title="Welcome" lead={welcome.lead}>
          <div className="onboard-actions">
            {welcome.startNew && (
              <button className="btn ink block choice-main" onClick={() => setStep({ s: "new-username" })}>
                Start a new family
              </button>
            )}
            <button className={`btn block choice-main${welcome.startNew ? "" : " ink"}`} onClick={() => setStep({ s: "code" })}>
              I have an invitation
              <span className="visually-hidden">. Someone sent you a link or a code.</span>
            </button>
            {otherWays}
          </div>
          {serverLine}
        </Screen>
      );
    case "code":
      return <EnterCode back={() => setStep({ s: "start" })} onCode={(c, inviter, token, srv) => {
        if (srv) saveServer(srv);
        setStep({ s: "invite-check", code: c, inviter, token });
      }} />;
    case "invite-check":
      return <CheckInvite server={server} code={step.code} inviter={step.inviter} back={() => setStep({ s: "start" })} onValid={(info) => setStep({ s: "invite-name", code: step.code, inviter: step.inviter, token: step.token, info })} />;
    case "landing":
      return <Landing onContinue={() => setStep({ s: "invite-check", code: step.code, inviter: step.inviter, token: step.token })} family={!!step.token} />;
    case "invite-name":
      return (
        <AskName
          info={step.info}
          back={() => setStep({ s: "start" })}
          onName={(displayName) => setStep({ ...step, s: "invite-username", displayName })}
        />
      );
    case "invite-username":
      return (
        <AskUsername
          server={server}
          code={step.code}
          displayName={step.displayName}
          back={() => setStep({ ...step, s: "invite-name" })}
          onDone={async () => {
            if (step.inviter) {
              try {
                const inviterName = step.info.inviter?.display_name || step.info.inviter?.username || "";
                const conv_id = await joinFromInvite(step.inviter, step.token, inviterName);
                await enterApp(true);
                navigate(chatPath(conv_id), true);
                return;
              } catch (e) {
                notify(`You are signed up, but the conversation with ${step.info.inviter?.display_name || "the person who invited you"} could not start yet. ${errorWords(e)}`, "warn");
              }
              await enterApp(true);
              navigate("/", true);
            } else {
              setStep({ s: "invite-done", info: step.info, inviter: null });
            }
          }}
        />
      );
    case "invite-done":
      return <InviteDone info={step.info} />;
    case "new-username":
      return <NewUsername initial={step.username} error={step.error} back={() => setStep({ s: "start" })} onNext={(username) => setStep({ s: "new-name", username })} />;
    case "new-name":
      return (
        <NewName
          server={server}
          username={step.username}
          back={() => setStep({ s: "new-username", username: step.username })}
          onTaken={(error) => setStep({ s: "new-username", username: step.username, error })}
          onRefused={(message) => {
            setDoors((d) => ({ ...d, [server]: "closed" }));
            setStep({ s: "new-refused", message });
          }}
          onCreated={(displayName) => setStep({ s: "new-family", displayName })}
        />
      );
    case "new-refused":
      return (
        <Screen title="A new family can't start here" lead={step.message} back={() => setStep({ s: "start" })}>
          <div className="onboard-actions">
            <button className="btn ink block choice-main" onClick={() => setStep({ s: "code" })}>
              I have an invitation
            </button>
            {otherWays}
          </div>
        </Screen>
      );
    case "new-family":
      return <NewFamily displayName={step.displayName} onMade={(convId, title) => setStep({ s: "new-code", convId, title })} />;
    case "new-code":
      return <NewFamilyCode convId={step.convId} title={step.title} />;
    case "link":
      return <LinkDevice server={server} back={() => setStep({ s: "start" })} serverLine={serverLine} />;
    case "restore":
      return <Restore server={server} back={() => setStep({ s: "start" })} serverLine={serverLine} />;
  }
}

function Landing({ onContinue, family }: { onContinue: () => void; family: boolean }) {
  // The same https link, fragment included: iOS opens the installed app
  // for it through the association file the server serves.
  const href = location.href;
  return (
    <Screen title={family ? "You're invited to a family group" : "You're invited"} lead="Miisiij is a private messenger for families.">
      <div className="stack">
        <a className="btn primary block" href={href}>
          Open in the Miisiij app
        </a>
        <a className="btn block" href={APP_STORE_URL} target="_blank" rel="noopener noreferrer">
          Get Miisiij for iPhone
        </a>
        <p className="caption" style={{ textAlign: "center" }}>
          The iPhone app is on its way. You can continue here in the browser.
        </p>
        <button className="btn link" onClick={onContinue}>
          Continue in this browser
        </button>
      </div>
    </Screen>
  );
}

function AskServer({ onServer }: { onServer: (s: string) => void }) {
  const [text, setText] = useState("");
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    let v = text.trim().replace(/\/+$/, "");
    if (!v) return;
    if (!/^https?:\/\//.test(v)) v = `https://${v}`;
    setBusy(true);
    setError("");
    try {
      await engine().call("server.info", { server: v });
      onServer(v);
    } catch (err) {
      setError(`Miisiij could not reach ${v.replace(/^https?:\/\//, "")}. Check the address with the person who runs your server. ${errorWords(err)}`);
    }
    setBusy(false);
  };
  return (
    <Screen title="Your family's server" lead="Type the address of the Miisiij server your family uses. You only do this once.">
      <form className="stack" onSubmit={submit}>
        <div className="field">
          <label htmlFor="first-server">Server address</label>
          <input id="first-server" className="input big" placeholder="family.example.com" value={text} onChange={(e) => (setText(e.target.value), setError(""))} autoFocus autoCapitalize="off" autoCorrect="off" spellCheck={false} inputMode="url" />
          <div className="error-text" role="alert">
            {error}
          </div>
        </div>
        <button className="btn primary block" disabled={busy || !text.trim()}>
          {busy ? "Checking the server" : "Continue"}
        </button>
      </form>
    </Screen>
  );
}

function EnterCode({ back, onCode }: { back: () => void; onCode: (code: string, inviter: string | null, token: string | null, server: string | null) => void }) {
  const [text, setText] = useState("");
  const [error, setError] = useState("");
  const submit = (e: FormEvent) => {
    e.preventDefault();
    const p = parseInvite(text);
    if (!p) return setError("That doesn't look like an invitation. Paste the whole link, or type the code exactly as you got it.");
    onCode(p.code, p.inviter, p.token, p.server);
  };
  return (
    <Screen title="Your invitation" lead="Paste the link you were sent, or type the code." step={[1, 3]} back={back}>
      <form className="stack" onSubmit={submit}>
        <div className="field">
          <label htmlFor="invite">Link or code</label>
          <input id="invite" className="input big" value={text} onChange={(e) => (setText(e.target.value), setError(""))} autoFocus autoCapitalize="off" autoCorrect="off" spellCheck={false} aria-invalid={!!error} aria-describedby="invite-err" />
          <div id="invite-err" className="error-text" role="alert">
            {error}
          </div>
        </div>
        <button className="btn primary block" disabled={!text.trim()}>
          Continue
        </button>
      </form>
    </Screen>
  );
}

function CheckInvite({ server, code, inviter, back, onValid }: { server: string; code: string; inviter: string | null; back: () => void; onValid: (i: InviteInfo) => void }) {
  const [error, setError] = useState("");
  const [tries, setTries] = useState(0);
  useEffect(() => {
    let live = true;
    engine()
      .call<InviteInfo>("invite.info", { server, code })
      .then((info) => {
        if (!live) return;
        if (!info.valid) setError("This invitation has expired or was already used. Ask the person who sent it for a new one.");
        else {
          if (inviter && info.inviter && info.inviter.user_id !== inviter) {
            notify("The server and the invitation link disagree about who invited you. Miisiij will trust the link.", "warn");
          }
          onValid(info);
        }
      })
      .catch((e) => live && setError(errorWords(e)));
    return () => {
      live = false;
    };
  }, [server, code, tries]);
  return (
    <Screen title={error ? "This invitation can't be used" : "Checking your invitation"} step={[1, 3]} back={back}>
      {error ? (
        <>
          <p className="error-text" role="alert">
            {error}
          </p>
          <button className="btn primary block" onClick={() => (setError(""), setTries((t) => t + 1))}>
            Try again
          </button>
        </>
      ) : (
        <p className="secondary" role="status" style={{ textAlign: "center" }}>
          One moment.
        </p>
      )}
    </Screen>
  );
}

function AskName({ info, back, onName }: { info: InviteInfo; back: () => void; onName: (n: string) => void }) {
  const [name, setName] = useState("");
  const who = info.inviter?.display_name || info.inviter?.username;
  return (
    <Screen title={who ? `${who} invited you` : "You're invited"} lead="What should people call you?" step={[2, 3]} back={back}>
      <form
        className="stack"
        onSubmit={(e) => {
          e.preventDefault();
          if (name.trim()) onName(name.trim());
        }}
      >
        <div className="field">
          <label htmlFor="dname">Your name</label>
          <input id="dname" className="input big" value={name} maxLength={64} onChange={(e) => setName(e.target.value)} autoFocus autoComplete="given-name" />
          <span className="caption">For example, your first name. You can change it later.</span>
        </div>
        <button className="btn primary block" disabled={!name.trim()}>
          Continue
        </button>
      </form>
    </Screen>
  );
}

function suggestUsername(name: string): string {
  return name
    .toLowerCase()
    .normalize("NFKD")
    .replace(/[̀-ͯ]/g, "")
    .replace(/[^a-z0-9_]+/g, "_")
    .replace(/^_+|_+$/g, "")
    .slice(0, 24);
}

function AskUsername({ server, code, displayName, back, onDone }: { server: string; code: string; displayName: string; back: () => void; onDone: () => Promise<void> }) {
  const [username, setUsername] = useState(() => suggestUsername(displayName));
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    const u = username.trim().toLowerCase();
    if (!USERNAME.test(u)) return setError("Use 3 to 24 letters, numbers or underscores, with no spaces.");
    setBusy(true);
    setError("");
    try {
      await engine().call("account.register", { server, invite: code, username: u, display_name: displayName, device_name: defaultDeviceName() });
      await onDone();
    } catch (err) {
      setError(errorWords(err));
      setBusy(false);
    }
  };
  return (
    <Screen title="Pick a username" lead="People who know it can find you. Nobody else can." step={[3, 3]} back={busy ? undefined : back}>
      <form className="stack" onSubmit={submit}>
        <div className="field">
          <label htmlFor="uname">Username</label>
          <input id="uname" className="input big" value={username} onChange={(e) => (setUsername(e.target.value.toLowerCase()), setError(""))} autoFocus autoCapitalize="off" autoCorrect="off" spellCheck={false} maxLength={24} aria-invalid={!!error} aria-describedby="uname-err" />
          <div id="uname-err" className="error-text" role="alert">
            {error}
          </div>
        </div>
        <button className="btn primary block" disabled={busy || !username.trim()}>
          {busy ? "Setting up your account" : "Create my account"}
        </button>
      </form>
    </Screen>
  );
}

function InviteDone({ info }: { info: InviteInfo }) {
  const [busy, setBusy] = useState(false);
  const inviter = info.inviter;
  const start = async () => {
    setBusy(true);
    try {
      if (inviter) {
        const found = await engine().call<{ user_id: string; identity_changed: boolean }>("users.lookup", { username: inviter.username });
        const { conv_id } = await engine().call<{ conv_id: string }>("conv.create_direct", { user_id: found.user_id });
        await enterApp(true);
        navigate(chatPath(conv_id), true);
        return;
      }
    } catch (e) {
      notify(errorWords(e), "warn");
    }
    await enterApp(true);
    navigate("/", true);
  };
  return (
    <Screen title="You're in" lead={inviter ? `Say hello to ${inviter.display_name || inviter.username}.` : "Your account is ready."}>
      <button className="btn primary block" onClick={() => void start()} disabled={busy}>
        {inviter ? `Message ${inviter.display_name || inviter.username}` : "Open Miisiij"}
      </button>
      {inviter && (
        <button className="btn link" onClick={() => void enterApp(true).then(() => navigate("/", true))}>
          Not now
        </button>
      )}
    </Screen>
  );
}

function LinkDevice({ server, back, serverLine }: { server: string; back: () => void; serverLine: ReactNode }) {
  const [name, setName] = useState(defaultDeviceName());
  const [payload, setPayload] = useState<string | null>(null);
  const [error, setError] = useState("");
  const [copied, setCopied] = useState(false);
  const polling = useRef(false);

  useEffect(() => {
    if (!payload) return;
    polling.current = true;
    let timer: ReturnType<typeof setTimeout>;
    const poll = async () => {
      if (!polling.current) return;
      try {
        const { done } = await engine().call<{ done: boolean }>("link.poll");
        if (done) {
          polling.current = false;
          await enterApp(true);
          navigate("/", true);
          return;
        }
      } catch (e) {
        const code = (e as { code?: string }).code;
        if (code !== "network") {
          polling.current = false;
          setError(code === "not_found" || code === "state" ? "This code expired. Make a new one." : errorWords(e));
          setPayload(null);
          return;
        }
      }
      timer = setTimeout(poll, 2000);
    };
    timer = setTimeout(poll, 2000);
    return () => {
      polling.current = false;
      clearTimeout(timer);
    };
  }, [payload]);

  const start = async (e: FormEvent) => {
    e.preventDefault();
    setError("");
    try {
      const res = await engine().call<{ payload: string }>("link.start", { server, device_name: name.trim() || defaultDeviceName() });
      setPayload(res.payload);
    } catch (err) {
      setError(errorWords(err));
    }
  };

  const cancel = async () => {
    polling.current = false;
    await engine().call("link.cancel").catch(() => undefined);
    setPayload(null);
  };

  if (payload) {
    return (
      <Screen
        title="Scan this with your other device"
        lead={
          <>
            On the device you already use, open Settings, then Linked devices, then Link a new device. Scan this code, or copy the text below and paste it there.
          </>
        }
        back={() => void cancel()}
      >
        <QR text={payload} label="Code for linking this device" />
        <div className="code-box" data-testid="link-payload">
          {payload}
        </div>
        <button
          className="btn block"
          onClick={async () => {
            setCopied(await copyText(payload));
          }}
        >
          {copied ? "Copied" : "Copy the text"}
        </button>
        <p className="secondary" role="status" style={{ textAlign: "center" }}>
          Waiting for your other device. This code works for 10 minutes.
        </p>
      </Screen>
    );
  }
  return (
    <Screen title="Link this browser" lead="Give this browser a name so you can tell your devices apart." back={back}>
      <form className="stack" onSubmit={start}>
        <div className="field">
          <label htmlFor="devname">Name for this device</label>
          <input id="devname" className="input big" value={name} onChange={(e) => setName(e.target.value)} maxLength={48} />
        </div>
        {error && (
          <p className="error-text" role="alert">
            {error}
          </p>
        )}
        <button className="btn primary block">Show the code</button>
      </form>
      {serverLine}
    </Screen>
  );
}

function Restore({ server, back, serverLine }: { server: string; back: () => void; serverLine: ReactNode }) {
  const [kit, setKit] = useState("");
  const [revoke, setRevoke] = useState(false);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [restored, setRestored] = useState(false);
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    setBusy(true);
    setError("");
    try {
      await engine().call("recovery.restore", { server, kit: kit.trim(), device_name: defaultDeviceName(), revoke_others: revoke });
      // The account is back; earlier messages come next, from the backup.
      setRestored(true);
    } catch (err) {
      const code = (err as { code?: string }).code;
      setError(code === "crypto" || code === "bad_input" || code === "not_found" ? "That recovery kit didn't work. Check every word and try again." : errorWords(err));
      setBusy(false);
    }
  };
  if (restored) return <RestoreMessages />;
  return (
    <Screen title="Use your recovery kit" lead="Type or paste the recovery kit you saved. Your conversations come back as the people in them open their apps. Earlier messages come back too if you had message backup on." back={busy ? undefined : back}>
      <form className="stack" onSubmit={submit}>
        <div className="field">
          <label htmlFor="kit">Recovery kit</label>
          <textarea id="kit" className="input" rows={4} value={kit} onChange={(e) => setKit(e.target.value)} autoCapitalize="off" autoCorrect="off" spellCheck={false} aria-describedby="kit-err" />
        </div>
        <label className="row">
          <input type="checkbox" checked={revoke} onChange={(e) => setRevoke(e.target.checked)} style={{ width: 22, height: 22 }} />
          <span>Sign out all my other devices. Do this if a device was lost or stolen.</span>
        </label>
        <div id="kit-err" className="error-text" role="alert">
          {error}
        </div>
        <button className="btn primary block" disabled={busy || !kit.trim()}>
          {busy ? "Restoring your account" : "Restore my account"}
        </button>
      </form>
      {serverLine}
    </Screen>
  );
}

/** After the kit: fetch the message backup once and say what came back
 *  (docs/ENGINE_API.md, "Message archive", step 3). The worker follows the
 *  pending rule on the answer by itself. */
function RestoreMessages() {
  const [result, setResult] = useState<ArchiveRestoreResult | null>(null);
  const [error, setError] = useState("");
  const [tries, setTries] = useState(0);
  const [opening, setOpening] = useState(false);
  useEffect(() => {
    let live = true;
    engine()
      .call<ArchiveRestoreResult>("archive.restore")
      .then((r) => live && setResult(r))
      .catch((e) => live && setError(errorWords(e)));
    return () => {
      live = false;
    };
  }, [tries]);
  const open = async () => {
    setOpening(true);
    await enterApp(true);
    navigate("/", true);
  };
  if (error) {
    return (
      <Screen title="Your messages could not come back yet" lead="Your account is back.">
        <p className="error-text" role="alert">
          {error}
        </p>
        <div className="stack">
          <button className="btn primary block" onClick={() => (setError(""), setTries((t) => t + 1))}>
            Try again
          </button>
          <button className="btn block" disabled={opening} onClick={() => void open()}>
            Continue without them
          </button>
        </div>
      </Screen>
    );
  }
  if (!result) {
    return (
      <Screen title="Getting your messages back" lead="Your account is back. Miisiij is looking for a backup of your messages.">
        <p className="secondary" role="status" style={{ textAlign: "center" }}>
          One moment.
        </p>
      </Screen>
    );
  }
  const words = restoreWords(result);
  return (
    <Screen title={words.title} lead={words.lead}>
      <button className="btn primary block" disabled={opening} onClick={() => void open()}>
        Open Miisiij
      </button>
    </Screen>
  );
}

// ---- starting a family of your own, without an invitation

function NewUsername({ initial, error: given, back, onNext }: { initial?: string; error?: string; back: () => void; onNext: (u: string) => void }) {
  const [username, setUsername] = useState(initial ?? "");
  const [error, setError] = useState(given ?? "");
  const submit = (e: FormEvent) => {
    e.preventDefault();
    const u = username.trim().toLowerCase();
    if (!USERNAME.test(u)) return setError("Use 3 to 24 letters, numbers or underscores, with no spaces.");
    onNext(u);
  };
  return (
    <Screen title="Pick a username" lead="Your family finds you by it. Nobody else can." step={[1, 3]} back={back}>
      <form className="stack" onSubmit={submit}>
        <div className="field">
          <label htmlFor="new-uname">Username</label>
          <input id="new-uname" className="input big" value={username} onChange={(e) => (setUsername(e.target.value.toLowerCase()), setError(""))} autoFocus autoCapitalize="off" autoCorrect="off" spellCheck={false} maxLength={24} aria-invalid={!!error} aria-describedby="new-uname-err" />
          <div id="new-uname-err" className="error-text" role="alert">
            {error}
          </div>
        </div>
        <button className="btn primary block" disabled={!username.trim()}>
          Continue
        </button>
      </form>
    </Screen>
  );
}

function NewName({
  server,
  username,
  back,
  onTaken,
  onRefused,
  onCreated,
}: {
  server: string;
  username: string;
  back: () => void;
  onTaken: (error: string) => void;
  onRefused: (message: string) => void;
  onCreated: (displayName: string) => void;
}) {
  const [name, setName] = useState("");
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    const displayName = name.trim();
    if (!displayName) return;
    setBusy(true);
    setError("");
    try {
      // No invitation: this asks the server to let a new family start.
      await engine().call("account.register", { server, username, display_name: displayName, device_name: defaultDeviceName() });
      onCreated(displayName);
    } catch (err) {
      const code = (err as { code?: string }).code;
      if (code === "username_taken") return onTaken(errorWords(err));
      if (isSignupRefusal(code) || code === "invite_invalid") return onRefused(errorWords(err));
      setError(errorWords(err));
      setBusy(false);
    }
  };
  return (
    <Screen title="What should people call you?" lead="For example, your first name. You can change it later." step={[2, 3]} back={busy ? undefined : back}>
      <form className="stack" onSubmit={submit}>
        <div className="field">
          <label htmlFor="new-dname">Your name</label>
          <input id="new-dname" className="input big" value={name} maxLength={64} onChange={(e) => (setName(e.target.value), setError(""))} autoFocus autoComplete="given-name" aria-describedby="new-dname-err" />
          <div id="new-dname-err" className="error-text" role="alert">
            {error}
          </div>
        </div>
        <button className="btn primary block" disabled={busy || !name.trim()}>
          {busy ? "Making your keys and your account" : "Create my account"}
        </button>
        <p className="caption">Your keys are made in this browser and never leave it.</p>
      </form>
    </Screen>
  );
}

async function openApp(path: string) {
  try {
    await enterApp(true);
  } catch (e) {
    notify(errorWords(e), "bad");
  }
  navigate(path, true);
}

function NewFamily({ displayName, onMade }: { displayName: string; onMade: (convId: string, title: string) => void }) {
  const [title, setTitle] = useState(() => suggestFamilyName(displayName));
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    const t = title.trim() || "Family";
    setBusy(true);
    setError("");
    try {
      onMade(await createFamilyGroup(t), t);
    } catch (err) {
      setError(`The family group could not be made. ${errorWords(err)} You can try again, or make it later from the Family tab.`);
      setBusy(false);
    }
  };
  return (
    <Screen title="What is your family called?" lead="This names your family group. Everyone you bring in sees it." step={[3, 3]}>
      <form className="stack" onSubmit={submit}>
        <div className="field">
          <label htmlFor="new-family">Name of the family</label>
          <input id="new-family" className="input big" value={title} maxLength={64} onChange={(e) => (setTitle(e.target.value), setError(""))} autoFocus aria-describedby="new-family-err" />
          <div id="new-family-err" className="error-text" role="alert">
            {error}
          </div>
        </div>
        <button className="btn primary block" disabled={busy}>
          {busy ? "Making the family" : "Make the family"}
        </button>
        <button type="button" className="btn link" disabled={busy} onClick={() => void openApp("/")}>
          Skip for now
        </button>
      </form>
    </Screen>
  );
}

function NewFamilyCode({ convId, title }: { convId: string; title: string }) {
  const [busy, setBusy] = useState(false);
  return (
    <Screen title="Your family code" lead={`Your family scans it with the phone camera, or opens the link, to join ${title}. You can show it again from the Family tab.`}>
      <FamilyCodeView
        conv={{ id: convId, title }}
        compact
        after={
          <button
            className="btn primary block"
            disabled={busy}
            onClick={() => {
              setBusy(true);
              void openApp(chatPath(convId));
            }}
          >
            Open the family chat
          </button>
        }
      />
    </Screen>
  );
}
