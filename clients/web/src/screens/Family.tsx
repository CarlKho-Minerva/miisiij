// The family QR code: start a group, show its invitation as a big QR code,
// scan one, and join from a link while signed in.
import { useEffect, useMemo, useState, type FormEvent, type ReactNode } from "react";
import type { Conversation, InviteInfo } from "../core/types";
import { engine, errorWords } from "../app/services";
import { joinFromInvite, pendingJoinSentence } from "../app/join";
import { getState, notify, useApp } from "../state/store";
import { chatPath, navigate } from "../router";
import { parseInvite, type ParsedInvite } from "../lib/invite";
import { Avatar, GroupAvatar, QR, Sheet, copyText } from "../ui/parts";
import { Icon } from "../ui/Icon";
import { Scanner, canScan } from "../ui/Scanner";

const GROUP_USES = 10;
const GROUP_DAYS = 7;

/** The family code: a big QR code on pure white, the link, and ways to send it. */
export function FamilyCodeView({ conv, compact, after }: { conv: Pick<Conversation, "id" | "title">; compact?: boolean; after?: ReactNode }) {
  const [invite, setInvite] = useState<{ url: string; expires: number } | null>(null);
  const [error, setError] = useState("");
  const [copied, setCopied] = useState(false);
  useEffect(() => {
    engine()
      .call<{ code: string; url: string }>("invite.create", { conv_id: conv.id, max_uses: GROUP_USES, days: GROUP_DAYS })
      .then((r) => setInvite({ url: r.url, expires: Date.now() + GROUP_DAYS * 86_400_000 }))
      .catch((e) => setError(errorWords(e)));
  }, [conv.id]);
  const until = invite ? new Date(invite.expires).toLocaleDateString(undefined, { weekday: "long", day: "numeric", month: "long" }) : "";
  if (error)
    return (
      <p className="error-text" role="alert">
        {error}
      </p>
    );
  if (!invite)
    return (
      <p className="secondary" role="status">
        Making the code.
      </p>
    );
  return (
    <div className="stack family-code" style={{ alignItems: "center", textAlign: "center" }}>
      {!compact && (
        <>
          <h3 style={{ fontSize: 22 }}>{conv.title || "Family"}</h3>
          <p style={{ margin: 0 }}>Scan this with the phone camera to join.</p>
        </>
      )}
      <div style={{ width: "min(340px, 100%)" }}>
        <QR text={invite.url} label={`Code to join ${conv.title || "the group"}`} />
      </div>
      <p className="secondary" style={{ margin: 0 }}>
        Good for {GROUP_USES} people until {until}.
      </p>
      {after}
      <div className="code-box" data-testid="group-invite-url" style={{ width: "100%" }}>
        {invite.url}
      </div>
      <div className="row" style={{ flexWrap: "wrap", width: "100%" }}>
        <button
          className="btn grow"
          onClick={async () => {
            const ok = await copyText(invite.url);
            setCopied(ok);
            if (!ok) notify("Copying didn't work here. Select the link and copy it yourself.", "warn");
          }}
        >
          <Icon name="copy" size={20} /> {copied ? "Copied" : "Copy link"}
        </button>
        {typeof navigator.share === "function" && (
          <button className="btn grow" onClick={() => void navigator.share({ title: `Join ${conv.title} on Miisiij`, url: invite.url }).catch(() => undefined)}>
            <Icon name="share" size={20} /> Share
          </button>
        )}
      </div>
      <p className="caption">Anyone with this code can ask to join while it is valid. The part after # in the link never goes to the server.</p>
    </div>
  );
}

export function GroupInviteSheet({ conv, onClose }: { conv: Pick<Conversation, "id" | "title">; onClose: () => void }) {
  return (
    <Sheet title={`Invite to ${conv.title || "this group"}`} onClose={onClose}>
      <FamilyCodeView conv={conv} />
    </Sheet>
  );
}

/** Starts a family group with only this person in it. */
export async function createFamilyGroup(title: string): Promise<string> {
  const { conv_id } = await engine().call<{ conv_id: string }>("conv.create_group", { title: title.trim() || "Family", user_ids: [] });
  return conv_id;
}

export function StartFamilySheet({ onClose }: { onClose: () => void }) {
  const [name, setName] = useState("Family");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [created, setCreated] = useState<{ id: string; title: string } | null>(null);
  if (created) return <GroupInviteSheet conv={created} onClose={onClose} />;
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    const title = name.trim() || "Family";
    setBusy(true);
    try {
      const conv_id = await createFamilyGroup(title);
      navigate(chatPath(conv_id));
      setCreated({ id: conv_id, title });
    } catch (err) {
      setError(errorWords(err));
      setBusy(false);
    }
  };
  return (
    <Sheet title="Start a family group" onClose={onClose}>
      <form className="stack" onSubmit={submit}>
        <div className="field">
          <label htmlFor="fam-name">Name of the group</label>
          <input id="fam-name" className="input big" value={name} onChange={(e) => setName(e.target.value)} maxLength={64} autoFocus />
        </div>
        <p className="caption">Next you get a code your family can scan to join.</p>
        {error && (
          <p className="error-text" role="alert">
            {error}
          </p>
        )}
        <button className="btn primary block" disabled={busy}>
          {busy ? "Making the group" : "Make the group"}
        </button>
      </form>
    </Sheet>
  );
}

/** Joining from a link while already signed in. */
export function JoinSheet({ invite, onClose }: { invite: ParsedInvite; onClose: () => void }) {
  const account = useApp((s) => s.account);
  const [info, setInfo] = useState<InviteInfo | null>(null);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [waiting, setWaiting] = useState<string | null>(null);
  useEffect(() => {
    if (!account) return;
    engine()
      .call<InviteInfo>("invite.info", { server: account.server, code: invite.code })
      .then(setInfo)
      .catch(() => setInfo({ valid: true }));
  }, [invite.code]);
  const name = info?.inviter?.display_name || info?.inviter?.username || "the person who invited you";
  if (!invite.inviter) {
    return (
      <Sheet title="You already have an account" onClose={onClose}>
        <p>This invitation is for someone new. To talk to the person who sent it, start a conversation with their username.</p>
      </Sheet>
    );
  }
  if (invite.inviter === account?.user_id) {
    return (
      <Sheet title="This is your own invitation" onClose={onClose}>
        <p>Send it to the person you want to invite.</p>
      </Sheet>
    );
  }
  if (waiting) {
    return (
      <Sheet title="Asked to join" onClose={onClose}>
        <div className="stack">
          <p role="status">{waiting}</p>
          <button className="btn primary" onClick={onClose}>
            OK
          </button>
        </div>
      </Sheet>
    );
  }
  const join = async () => {
    setBusy(true);
    try {
      const convId = await joinFromInvite(invite.inviter!, invite.token, info?.inviter?.display_name || info?.inviter?.username || "");
      if (invite.token) {
        const p = getState().pendingJoin;
        setWaiting(p ? pendingJoinSentence(p) : "You will be added to the family group soon.");
      } else {
        onClose();
        navigate(chatPath(convId));
      }
    } catch (e) {
      setError(errorWords(e));
      setBusy(false);
    }
  };
  return (
    <Sheet title={invite.token ? "Join the family group" : `Connect with ${name}`} onClose={onClose}>
      <div className="stack">
        <p>{invite.token ? `${name} invited you to their family group.` : `${name} invited you to Miisiij.`}</p>
        {error && (
          <p className="error-text" role="alert">
            {error}
          </p>
        )}
        <button className="btn primary block" onClick={() => void join()} disabled={busy}>
          {busy ? "Joining" : invite.token ? "Join" : "Connect"}
        </button>
      </div>
    </Sheet>
  );
}

export function ScanSheet({ onClose }: { onClose: () => void }) {
  const [text, setText] = useState("");
  const [error, setError] = useState("");
  const [found, setFound] = useState<ParsedInvite | null>(null);
  if (found) return <JoinSheet invite={found} onClose={onClose} />;
  const use = (value: string) => {
    const p = parseInvite(value);
    if (!p || !p.inviter) return setError("That isn't a Miisiij invitation code.");
    setFound(p);
  };
  return (
    <Sheet title="Scan a code" onClose={onClose}>
      <div className="stack">
        {canScan ? <Scanner onCode={use} label="Camera, looking for a Miisiij code" /> : <p className="secondary">This browser can't scan codes. Paste the link instead.</p>}
        <form
          className="stack"
          onSubmit={(e) => {
            e.preventDefault();
            use(text);
          }}
        >
          <div className="field">
            <label htmlFor="scan-paste">Or paste the link</label>
            <input id="scan-paste" className="input" value={text} onChange={(e) => (setText(e.target.value), setError(""))} autoCapitalize="off" autoCorrect="off" spellCheck={false} />
          </div>
          {error && (
            <p className="error-text" role="alert">
              {error}
            </p>
          )}
          <button className="btn primary" disabled={!text.trim()}>
            Continue
          </button>
        </form>
      </div>
    </Sheet>
  );
}

export function PendingJoinBanner() {
  const p = useApp((s) => s.pendingJoin);
  if (!p) return null;
  return (
    <div className="banner good" role="status" data-testid="pending-join">
      <Icon name="users" size={20} />
      <span className="grow">{pendingJoinSentence(p)}</span>
    </div>
  );
}

/** The Family tab: each group with its people, and the family code. */
export function FamilyTab({ onStart }: { onStart: (d: "family" | "scan") => void }) {
  const convs = useApp((s) => s.convs);
  const order = useApp((s) => s.convOrder);
  const loaded = useApp((s) => s.convsLoaded);
  const [code, setCode] = useState<Conversation | null>(null);
  const groups = useMemo(() => order.map((id) => convs.get(id)!).filter((c) => c && c.kind === "group" && !c.left), [order, convs]);
  return (
    <>
      <header className="screen-head">
        <h1 className="screen-title">Family</h1>
        <span className="grow" />
        <button className="round-btn" aria-label="Scan a code" onClick={() => onStart("scan")}>
          <Icon name="scan" />
        </button>
      </header>
      <PendingJoinBanner />
      <div className="scroll list-scroll family-scroll">
        {loaded && !groups.length && (
          <div className="panel">
            <p className="block-title">No family group yet</p>
            <p>Make one group for everyone. They join by scanning its code with their phone.</p>
            <button className="btn ink block" onClick={() => onStart("family")}>
              Start a family group
            </button>
            <button className="btn block" onClick={() => onStart("scan")}>
              Scan a code
            </button>
          </div>
        )}
        {groups.map((g) => {
          const people = [...g.members].sort((a, b) => Number(a.me) - Number(b.me));
          return (
            <section key={g.id} className="panel family-block" aria-label={g.title || "Family group"}>
              <button className="family-head" onClick={() => navigate(chatPath(g.id))} aria-label={`Open ${g.title || "the group"}, ${g.members.length} ${g.members.length === 1 ? "person" : "people"}`}>
                <GroupAvatar people={g.members.filter((m) => !m.me).map((m) => ({ id: m.user_id, name: m.name || "?" }))} />
                <span className="grow">
                  <span className="family-name ellipsis">{g.title || "Family"}</span>
                  <span className="family-count">
                    {g.members.length} {g.members.length === 1 ? "person" : "people"}
                  </span>
                </span>
                <Icon name="chevron" size={20} />
              </button>
              <ul className="family-people">
                {people.map((m) => (
                  <li key={m.user_id}>
                    <Avatar name={m.name || "?"} id={m.user_id} size="md" />
                    <span className="ellipsis">{m.me ? `${m.name} (you)` : m.name}</span>
                  </li>
                ))}
              </ul>
              <button className="btn ink block" onClick={() => setCode(g)}>
                <Icon name="qr" size={20} /> Show the family code
              </button>
            </section>
          );
        })}
      </div>
      {code && <GroupInviteSheet conv={code} onClose={() => setCode(null)} />}
    </>
  );
}
