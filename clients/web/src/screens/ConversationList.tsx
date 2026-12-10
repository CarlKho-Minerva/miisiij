import { useEffect, useMemo, useState, type FormEvent } from "react";
import type { Contact, Conversation, LookupResult, Message } from "../core/types";
import { engine, errorWords } from "../app/services";
import { notify, useApp } from "../state/store";
import { chatPath, navigate } from "../router";
import { listTime } from "../lib/format";
import { Avatar, ConvAvatar, Dots, QR, Sheet, copyText } from "../ui/parts";
import { Icon } from "../ui/Icon";
import { noticeSentence } from "../lib/systemNotice";
import { PendingJoinBanner, ScanSheet, StartFamilySheet } from "./Family";

export function linkWords(state: string): { level: number; pulse: boolean; label: string } {
  switch (state) {
    case "online":
      return { level: 4, pulse: false, label: "Connected" };
    case "connecting":
    case "starting":
      return { level: 0, pulse: true, label: "Connecting" };
    default:
      return { level: 0, pulse: true, label: "Waiting for network. Messages you send are kept and go out when you are back online." };
  }
}

function preview(c: Conversation, me: string): string {
  const m = c.last;
  if (!m) return c.kind === "group" ? "New group" : "No messages yet";
  if (m.kind === "system") return noticeSentence(m, { me, kind: c.kind, peerName: c.title });
  if (m.deleted) return "This message was deleted.";
  const who = m.mine ? "You: " : c.kind === "group" ? `${m.sender_name}: ` : "";
  if (m.text) return who + m.text;
  const a = m.attachments[0];
  if (!a) return who;
  return who + (a.voice ? "Voice message" : a.mime.startsWith("image/") ? "Photo" : a.mime.startsWith("video/") ? "Video" : a.name || "File");
}

export type StartDialog = null | "new" | "group" | "invite" | "menu" | "family" | "scan";
type Filter = "all" | "unread" | "groups";

export function ConversationList({ activeId, onStart }: { activeId: string | null; onStart: (d: StartDialog) => void }) {
  const convs = useApp((s) => s.convs);
  const order = useApp((s) => s.convOrder);
  const loaded = useApp((s) => s.convsLoaded);
  const status = useApp((s) => s.status);
  const me = useApp((s) => s.account?.user_id ?? "");
  const [query, setQuery] = useState("");
  const [searching, setSearching] = useState(false);
  const [filter, setFilter] = useState<Filter>("all");
  const [hits, setHits] = useState<Message[]>([]);
  const link = linkWords(status.state);

  useEffect(() => {
    const q = query.trim();
    if (!q) return setHits([]);
    const t = setTimeout(() => {
      engine()
        .call<Message[]>("msg.search", { query: q, limit: 30 })
        .then(setHits)
        .catch(() => setHits([]));
    }, 180);
    return () => clearTimeout(t);
  }, [query]);

  const all = useMemo(() => order.map((id) => convs.get(id)!).filter((c) => c && (!c.left || c.restored)), [order, convs]);
  const hasGroup = all.some((c) => c.kind === "group");
  const visible = useMemo(() => {
    let list = all;
    if (filter === "unread") list = list.filter((c) => c.unread > 0);
    else if (filter === "groups") list = list.filter((c) => c.kind === "group");
    const q = query.trim().toLowerCase();
    if (!q) return list;
    return list.filter((c) => c.title.toLowerCase().includes(q) || c.members.some((m) => m.name.toLowerCase().includes(q)));
  }, [all, filter, query]);

  const closeSearch = () => {
    setSearching(false);
    setQuery("");
  };

  return (
    <>
      <header className="screen-head">
        <h1 className="screen-title">Chats</h1>
        {status.state !== "online" && (
          <span className="link-state" role="status">
            <Dots level={link.level} reconnecting={link.pulse} label={link.label} />
            <span className="visually-hidden">{link.label}</span>
          </span>
        )}
        <span className="grow" />
        <button className="round-btn" aria-label={searching ? "Close search" : "Search people and messages"} aria-expanded={searching} onClick={() => (searching ? closeSearch() : setSearching(true))}>
          <Icon name={searching ? "close" : "search"} />
        </button>
        <button className="round-btn" aria-label="Settings" onClick={() => navigate("/settings")}>
          <Icon name="settings" />
        </button>
      </header>
      {status.state === "offline" && (
        <div className="banner warn" role="status">
          No connection right now. Messages you send are kept and go out when you are back online.
        </div>
      )}
      <PendingJoinBanner />
      {searching && (
        <div className="search" role="search">
          <label htmlFor="search" className="visually-hidden">
            Search people and messages
          </label>
          <input
            id="search"
            className="input"
            type="search"
            placeholder="Search people and messages"
            value={query}
            autoFocus
            onChange={(e) => setQuery(e.target.value)}
            onKeyDown={(e) => e.key === "Escape" && closeSearch()}
          />
        </div>
      )}
      <div className="chips" role="group" aria-label="Show">
        {(
          [
            ["all", "All"],
            ["unread", "Unread"],
            ["groups", "Groups"],
          ] as const
        ).map(([k, label]) => (
          <button key={k} className={`chip${filter === k ? " on" : ""}`} aria-pressed={filter === k} onClick={() => setFilter(k)}>
            {label}
          </button>
        ))}
      </div>
      <div className="scroll list-scroll">
        {loaded && !all.length && !query && (
          <div className="empty">
            <div className="stack">
              <p>No conversations yet.</p>
              <button className="btn ink" onClick={() => onStart("family")}>
                Start a family group
              </button>
              <button className="btn" onClick={() => onStart("scan")}>
                Scan a code
              </button>
            </div>
          </div>
        )}
        {loaded && all.length > 0 && !visible.length && !query && <p className="list-note">{filter === "unread" ? "Nothing unread." : "No groups yet."}</p>}
        {query && !visible.length && !hits.length && <p className="list-note">Nothing matches.</p>}
        <ul className="list conv-list" aria-label="Conversations">
          {visible.map((c) => (
            <li key={c.id}>
              <button
                className="conv-row"
                aria-current={c.id === activeId}
                aria-label={`${c.title || "Untitled group"}${c.unread ? `, ${c.unread} unread` : ""}${c.muted ? ", muted" : ""}`}
                aria-describedby={`prev-${c.id}`}
                onClick={() => navigate(chatPath(c.id))}
              >
                <ConvAvatar conv={c} />
                <span className="conv-text">
                  <span className="conv-line">
                    <span className="name ellipsis">{c.title || "Untitled group"}</span>
                    <span className="when tabular">{listTime(c.last_ts)}</span>
                  </span>
                  <span className="conv-line">
                    <span id={`prev-${c.id}`} className="preview ellipsis">
                      {preview(c, me)}
                    </span>
                    {c.muted && (
                      <span title="Muted" aria-label="Muted" className="muted-mark">
                        <Icon name="bellOff" size={16} />
                      </span>
                    )}
                    {c.unread > 0 && (
                      <span className="badge" aria-label={`${c.unread} unread`}>
                        {c.unread > 99 ? "99+" : c.unread}
                      </span>
                    )}
                  </span>
                </span>
              </button>
            </li>
          ))}
        </ul>
        {loaded && all.length > 0 && !hasGroup && !query && filter === "all" && (
          <div className="panel">
            <p>Bring everyone together in one group, with a code they can scan.</p>
            <button className="btn ink" onClick={() => onStart("family")}>
              Start a family group
            </button>
          </div>
        )}
        {hits.length > 0 && (
          <>
            <h2 className="section-title list-pad">Messages</h2>
            <ul className="list conv-list" aria-label="Messages that match">
              {hits.map((m) => (
                <li key={m.id}>
                  <button className="conv-row hit" onClick={() => navigate(chatPath(m.conv_id))}>
                    <span className="conv-text">
                      <span className="conv-line">
                        <span className="name ellipsis">
                          {m.mine ? "You" : m.sender_name} <span className="in-conv">in {convs.get(m.conv_id)?.title || "a conversation"}</span>
                        </span>
                        <span className="when tabular">{listTime(m.ts)}</span>
                      </span>
                      <span className="preview ellipsis">{m.text || m.attachments[0]?.name}</span>
                    </span>
                  </button>
                </li>
              ))}
            </ul>
          </>
        )}
      </div>
    </>
  );
}

/** The sheets the pencil and the empty states open. */
export function StartSheets({ dialog, setDialog }: { dialog: StartDialog; setDialog: (d: StartDialog) => void }) {
  const close = () => setDialog(null);
  return (
    <>
      {dialog === "menu" && (
        <Sheet title="Start something" onClose={close}>
          <div className="list-section">
            <button className="list-row" onClick={() => setDialog("new")}>
              <Icon name="user" /> <span className="grow">New conversation</span>
            </button>
            <button className="list-row" onClick={() => setDialog("group")}>
              <Icon name="users" /> <span className="grow">New group</span>
            </button>
            <button className="list-row" onClick={() => setDialog("invite")}>
              <Icon name="link" /> <span className="grow">Invite someone</span>
            </button>
            <button className="list-row" onClick={() => setDialog("family")}>
              <Icon name="users" /> <span className="grow">Start a family group</span>
            </button>
            <button className="list-row" onClick={() => setDialog("scan")}>
              <Icon name="qr" /> <span className="grow">Scan a code</span>
            </button>
          </div>
        </Sheet>
      )}
      {dialog === "new" && <NewConversation onClose={close} />}
      {dialog === "group" && <NewGroup onClose={close} />}
      {dialog === "invite" && <InviteSheet onClose={close} />}
      {dialog === "family" && <StartFamilySheet onClose={close} />}
      {dialog === "scan" && <ScanSheet onClose={close} />}
    </>
  );
}

/** Looks someone up and handles the identity-changed warning. */
export function useLookup() {
  const [result, setResult] = useState<LookupResult | null>(null);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const lookup = async (username: string) => {
    const u = username.trim().replace(/^@/, "").toLowerCase();
    if (!u) return null;
    setBusy(true);
    setError("");
    try {
      const r = await engine().call<LookupResult>("users.lookup", { username: u });
      setResult(r);
      return r;
    } catch (e) {
      const code = (e as { code?: string }).code;
      setError(code === "not_found" ? `Nobody uses the username ${u} on this server.` : errorWords(e));
      setResult(null);
      return null;
    } finally {
      setBusy(false);
    }
  };
  return { result, setResult, error, busy, lookup };
}

export function IdentityWarning({ person, onAccept, onCancel }: { person: LookupResult; onAccept: () => void; onCancel: () => void }) {
  const name = person.display_name || person.username;
  return (
    <Sheet full title="" onClose={onCancel}>
      <div className="stack" style={{ maxWidth: 520, margin: "10vh auto 0" }} role="alertdialog" aria-labelledby="idw-title" aria-describedby="idw-body">
        <span className="bad-text">
          <Icon name="alert" size={48} />
        </span>
        <h1 id="idw-title">{name}'s identity has changed</h1>
        <div id="idw-body" className="stack">
          <p>
            The account called {person.username} now has a different identity key than before. This happens when someone sets up Miisiij again from scratch. It can also mean someone else is pretending to be {name}.
          </p>
          <p>Before you continue, ask {name} in person or on a call whether they set up Miisiij again.</p>
        </div>
        <button className="btn ink block" onClick={onCancel} autoFocus>
          Don't continue
        </button>
        <button className="btn danger block" onClick={onAccept}>
          I checked with {name}. Continue
        </button>
      </div>
    </Sheet>
  );
}

function NewConversation({ onClose }: { onClose: () => void }) {
  const [username, setUsername] = useState("");
  const { result, error, busy, lookup } = useLookup();
  const [warn, setWarn] = useState(false);
  const [startError, setStartError] = useState("");

  const start = async (r: LookupResult) => {
    try {
      const { conv_id } = await engine().call<{ conv_id: string }>("conv.create_direct", { user_id: r.user_id });
      onClose();
      navigate(chatPath(conv_id));
    } catch (e) {
      setStartError(errorWords(e));
    }
  };

  const submit = async (e: FormEvent) => {
    e.preventDefault();
    const r = await lookup(username);
    if (!r) return;
    if (r.identity_changed) setWarn(true);
    else await start(r);
  };

  if (warn && result) {
    return (
      <IdentityWarning
        person={result}
        onCancel={onClose}
        onAccept={async () => {
          try {
            await engine().call("security.accept_identity_change", { username: result.username, user_id: result.user_id });
            setWarn(false);
            await start(result);
          } catch (e) {
            setStartError(errorWords(e));
            setWarn(false);
          }
        }}
      />
    );
  }

  return (
    <Sheet title="New conversation" onClose={onClose}>
      <form className="stack" onSubmit={submit}>
        <div className="field">
          <label htmlFor="nc-user">Their username</label>
          <input id="nc-user" className="input big" value={username} onChange={(e) => setUsername(e.target.value)} autoFocus autoCapitalize="off" autoCorrect="off" spellCheck={false} />
        </div>
        <div className="error-text" role="alert">
          {error || startError}
        </div>
        <button className="btn primary block" disabled={busy || !username.trim()}>
          {busy ? "Looking them up" : "Start conversation"}
        </button>
        <p className="caption">Only people on this server can be found, and only by their exact username.</p>
      </form>
    </Sheet>
  );
}

function NewGroup({ onClose }: { onClose: () => void }) {
  const [title, setTitle] = useState("");
  const [contacts, setContacts] = useState<Contact[]>([]);
  const [picked, setPicked] = useState<Set<string>>(new Set());
  const [extra, setExtra] = useState("");
  const { error, busy, lookup } = useLookup();
  const [err, setErr] = useState("");
  const [creating, setCreating] = useState(false);
  const me = useApp((s) => s.account?.user_id);

  useEffect(() => {
    engine()
      .call<Contact[]>("contacts.list")
      .then((list) => setContacts(list.filter((c) => c.user_id !== me)))
      .catch(() => undefined);
  }, [me]);

  const add = async (e: FormEvent) => {
    e.preventDefault();
    const r = await lookup(extra);
    if (!r) return;
    if (r.identity_changed) {
      setErr(`${r.display_name || r.username}'s identity has changed. Start a one-to-one conversation with them first to check it.`);
      return;
    }
    setContacts((cs) => (cs.some((c) => c.user_id === r.user_id) ? cs : [...cs, { user_id: r.user_id, username: r.username, display_name: r.display_name, verified: r.verified, first_seen: Date.now() }]));
    setPicked((p) => new Set(p).add(r.user_id));
    setExtra("");
  };

  const create = async () => {
    if (!title.trim()) return setErr("Give the group a name.");
    if (!picked.size) return setErr("Choose at least one person.");
    setCreating(true);
    try {
      const { conv_id } = await engine().call<{ conv_id: string }>("conv.create_group", { title: title.trim(), user_ids: [...picked] });
      onClose();
      navigate(chatPath(conv_id));
    } catch (e) {
      setErr(errorWords(e));
      setCreating(false);
    }
  };

  return (
    <Sheet title="New group" onClose={onClose}>
      <div className="stack">
        <div className="field">
          <label htmlFor="g-title">Group name</label>
          <input id="g-title" className="input" value={title} onChange={(e) => setTitle(e.target.value)} maxLength={64} autoFocus />
        </div>
        <fieldset className="list-section" style={{ padding: 0, margin: 0 }}>
          <legend className="visually-hidden">People in the group</legend>
          {contacts.length === 0 && <p className="secondary" style={{ padding: 12, margin: 0 }}>Add people by username below.</p>}
          {contacts.map((c) => (
            <label key={c.user_id} className="list-row">
              <input
                type="checkbox"
                checked={picked.has(c.user_id)}
                onChange={(e) =>
                  setPicked((p) => {
                    const n = new Set(p);
                    if (e.target.checked) n.add(c.user_id);
                    else n.delete(c.user_id);
                    return n;
                  })
                }
                style={{ width: 22, height: 22 }}
              />
              <Avatar name={c.display_name || c.username} id={c.user_id} size="small" />
              <span className="grow">
                {c.display_name || c.username} <span className="caption">{c.username}</span>
              </span>
            </label>
          ))}
        </fieldset>
        <form className="row" onSubmit={add}>
          <label htmlFor="g-add" className="visually-hidden">
            Add by username
          </label>
          <input id="g-add" className="input grow" placeholder="Add by username" value={extra} onChange={(e) => setExtra(e.target.value)} autoCapitalize="off" autoCorrect="off" spellCheck={false} />
          <button className="btn" disabled={busy || !extra.trim()}>
            Add
          </button>
        </form>
        <div className="error-text" role="alert">
          {error || err}
        </div>
        <button className="btn primary block" onClick={() => void create()} disabled={creating}>
          {creating ? "Creating the group" : `Create group${picked.size ? ` with ${picked.size} ${picked.size === 1 ? "person" : "people"}` : ""}`}
        </button>
      </div>
    </Sheet>
  );
}

export function InviteSheet({ onClose }: { onClose: () => void }) {
  const [invite, setInvite] = useState<{ code: string; url: string } | null>(null);
  const [error, setError] = useState("");
  const [copied, setCopied] = useState(false);
  const [n, setN] = useState(0);
  useEffect(() => {
    setInvite(null);
    setCopied(false);
    engine()
      .call<{ code: string; url: string }>("invite.create", { max_uses: 1, days: 7 })
      .then(setInvite)
      .catch((e) => setError(errorWords(e)));
  }, [n]);
  const canShare = typeof navigator.share === "function";
  return (
    <Sheet title="Invite someone" onClose={onClose}>
      {error && (
        <p className="error-text" role="alert">
          {error}
        </p>
      )}
      {!invite && !error && <p className="secondary" role="status">Making a link.</p>}
      {invite && (
        <div className="stack">
          <p>Send this link to one person. It works once, for 7 days. When they open it, you will be connected straight away.</p>
          <QR text={invite.url} label="Invitation link as a QR code" />
          <div className="code-box" data-testid="invite-url">
            {invite.url}
          </div>
          <div className="row" style={{ flexWrap: "wrap" }}>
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
            {canShare && (
              <button className="btn primary grow" onClick={() => void navigator.share({ title: "Join me on Miisiij", text: "Here is your invitation to Miisiij.", url: invite.url }).catch(() => undefined)}>
                <Icon name="share" size={20} /> Share
              </button>
            )}
          </div>
          <p className="caption">The part after # in the link tells their app who you are. It never goes to the server.</p>
          <button className="btn link" onClick={() => setN((x) => x + 1)}>
            Make another link
          </button>
        </div>
      )}
    </Sheet>
  );
}
