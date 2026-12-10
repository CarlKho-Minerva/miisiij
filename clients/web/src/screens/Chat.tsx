import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { extensions } from "@extensions";
import type { Attachment, Message } from "../core/types";
import { appStore, callManager, engine, errorWords, services } from "../app/services";
import { useCall } from "../calls/CallManager";
import { notify, useApp } from "../state/store";
import { navigate } from "../router";
import { RUN_GAP_MS, groupMessages } from "../lib/grouping";
import { noticeSentence } from "../lib/systemNotice";
import { clockTime, sameDay, timerWords } from "../lib/format";
import { RESTORED_LINE } from "../lib/backup";
import { ConvAvatar, Sheet } from "../ui/parts";
import { Icon } from "../ui/Icon";
import { MessageItem, Lightbox, type MessageActions } from "./chat/MessageItem";
import { Composer, type ComposerHandle } from "./chat/Composer";
import { ConvInfo } from "./chat/ConvInfo";
import { PendingJoinBanner } from "./Family";
import type { Extension, ExtensionResult } from "../extensionApi";

const EMPTY: Message[] = [];

export function Chat({ convId }: { convId: string }) {
  const conv = useApp((s) => s.convs.get(convId));
  const loaded = useApp((s) => s.convsLoaded);
  const slice = useApp((s) => s.messages.get(convId));
  const typingMap = useApp((s) => s.typing.get(convId));
  const me = useApp((s) => s.account?.user_id ?? "");
  const pending = useApp((s) => s.pendingJoin);
  // Only a call this device is really in blocks starting another. A call the
  // engine still lists (its end message lost on a bad network) must not.
  const callUi = useCall(services.calls).ui;
  const activeCall = !!callUi && callUi.phase !== "ended" && callUi.phase !== "failed";
  const list = slice?.list ?? EMPTY;
  const scroller = useRef<HTMLDivElement>(null);
  const composer = useRef<ComposerHandle>(null);
  const [replyTo, setReplyTo] = useState<Message | null>(null);
  const [editing, setEditing] = useState<Message | null>(null);
  const [deleting, setDeleting] = useState<Message | null>(null);
  const [media, setMedia] = useState<Attachment | null>(null);
  const [info, setInfo] = useState(false);
  const [dragging, setDragging] = useState(false);
  const [missing, setMissing] = useState(false);
  const [selecting, setSelecting] = useState(false);
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [ext, setExt] = useState<Extension | null>(null);
  const stick = useRef(true);
  const earlier = useRef<{ height: number; top: number } | null>(null);
  const available = extensions.filter((e) => e.available());

  useEffect(() => {
    void appStore()
      .openMessages(convId)
      .catch(() => undefined);
    if (loaded && !conv) {
      void appStore()
        .refreshConv(convId)
        .then((c) => !c && setMissing(true))
        .catch(() => setMissing(true));
    }
  }, [convId, loaded]);

  // Read marking: only while the conversation is really on screen.
  const unread = conv?.unread ?? 0;
  useEffect(() => {
    const mark = () => {
      if (document.hidden || !document.hasFocus()) return;
      if (conv?.unread || list.some((m) => !m.mine && !m.read)) void engine().call("conv.mark_read", { conv_id: convId }).catch(() => undefined);
    };
    mark();
    window.addEventListener("focus", mark);
    document.addEventListener("visibilitychange", mark);
    return () => {
      window.removeEventListener("focus", mark);
      document.removeEventListener("visibilitychange", mark);
    };
  }, [convId, unread, list.length]);

  const items = useMemo(() => groupMessages(list), [list]);
  const byId = useMemo(() => new Map(list.map((m) => [m.id, m])), [list]);
  // The time shows only where the conversation pauses: before a gap of five
  // minutes or more, and under the newest message.
  const pauses = useMemo(() => {
    const out = new Set<string>();
    for (let i = 0; i < list.length; i++) {
      const m = list[i];
      const next = list[i + 1];
      if (!next || next.ts - m.ts >= RUN_GAP_MS || !sameDay(m.ts, next.ts)) out.add(m.id);
    }
    return out;
  }, [list]);

  useLayoutEffect(() => {
    const el = scroller.current;
    if (!el) return;
    if (earlier.current) {
      el.scrollTop = el.scrollHeight - earlier.current.height + earlier.current.top;
      earlier.current = null;
      return;
    }
    if (stick.current) el.scrollTop = el.scrollHeight;
  }, [items]);

  const onScroll = () => {
    const el = scroller.current;
    if (!el) return;
    stick.current = el.scrollHeight - el.scrollTop - el.clientHeight < 120;
    if (el.scrollTop < 80 && slice?.more && !slice.loading) {
      earlier.current = { height: el.scrollHeight, top: el.scrollTop };
      void appStore().loadEarlier(convId);
    }
  };

  const actions: MessageActions = useMemo(
    () => ({
      reply: (m) => {
        setEditing(null);
        setReplyTo(m);
      },
      edit: (m) => {
        setReplyTo(null);
        setEditing(m);
      },
      remove: (m) => setDeleting(m),
      react: (m, emoji, remove) => {
        void engine()
          .call("msg.react", { conv_id: convId, id: m.id, emoji, remove })
          .catch((e) => notify(errorWords(e), "bad"));
      },
      openMedia: (a) => setMedia(a),
      jumpTo: (id) => {
        const el = scroller.current?.querySelector(`[data-msg-id="${CSS.escape(id)}"]`);
        if (el) {
          el.scrollIntoView({ block: "center", behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth" });
          (el as HTMLElement).animate?.([{ opacity: 0.4 }, { opacity: 1 }], { duration: 600 });
        }
      },
    }),
    [convId],
  );

  const onSelect = useCallback((id: string, on: boolean) => {
    setSelected((s) => {
      const n = new Set(s);
      if (on) n.add(id);
      else n.delete(id);
      return n;
    });
  }, []);

  if (missing) {
    return (
      <div className="empty">
        <div className="stack">
          <p>This conversation is not on this device.</p>
          <button className="btn" onClick={() => navigate("/")}>
            Back to conversations
          </button>
        </div>
      </div>
    );
  }
  if (!conv) return <div className="empty" role="status">Opening the conversation.</div>;

  const others = conv.members.filter((m) => !m.me).length;
  const typingNames = [...(typingMap?.keys() ?? [])].filter((u) => u !== me).map((u) => conv.members.find((m) => m.user_id === u)?.name || "Someone");
  // A conversation back from the message backup is read-only until someone
  // in it lets this device in again; it says so where the composer would be.
  const disabled = conv.blocked ? `Sending is paused. ${conv.blocked}` : conv.restored ? RESTORED_LINE : conv.left ? "You are no longer in this conversation." : null;
  const canCall = !conv.blocked && !conv.left && others > 0;

  return (
    <section
      className="grow"
      style={{ display: "flex", flexDirection: "column", minHeight: 0, height: "100%", position: "relative" }}
      aria-label={`Conversation with ${conv.title}`}
      onDragOver={(e) => {
        if (e.dataTransfer.types.includes("Files") && !disabled) {
          e.preventDefault();
          setDragging(true);
        }
      }}
      onDragLeave={(e) => {
        if (e.currentTarget === e.target) setDragging(false);
      }}
      onDrop={(e) => {
        e.preventDefault();
        setDragging(false);
        const files = [...e.dataTransfer.files];
        if (files.length) composer.current?.addFiles(files);
      }}
    >
      <header className="chat-head">
        <button className="round-btn back mobile-only" aria-label="Back to conversations" onClick={() => navigate("/")}>
          <Icon name="back" />
        </button>
        <button className="chat-who" onClick={() => setInfo(true)} aria-label={`About ${conv.title}`}>
          <ConvAvatar conv={conv} size="md" />
          <span className="who-text">
            <h2 className="who-name ellipsis">{conv.title || "Untitled group"}</h2>
            {conv.kind === "group" && <span className="who-sub ellipsis">{`${conv.members.length} ${conv.members.length === 1 ? "person" : "people"}`}</span>}
          </span>
        </button>
        {selecting ? (
          <button className="btn small" onClick={() => (setSelecting(false), setSelected(new Set()))}>
            Cancel
          </button>
        ) : (
          <>
            {available.length > 0 && (
              <button className="round-btn" aria-label="Select messages for an assistant" onClick={() => setSelecting(true)}>
                <Icon name="sparkle" />
              </button>
            )}
            <div className="call-capsule">
              <button aria-label="Video call" disabled={!canCall || activeCall} onClick={() => void callManager().start(convId, true)}>
                <Icon name="video" />
              </button>
              <button aria-label="Voice call" disabled={!canCall || activeCall} onClick={() => void callManager().start(convId, false)}>
                <Icon name="phone" />
              </button>
            </div>
          </>
        )}
      </header>
      {conv.disappear_secs > 0 && (
        <div className="banner timer" role="status">
          <Icon name="timer" size={20} />
          <span className="grow">Messages disappear after {timerWords(conv.disappear_secs)}.</span>
          <button className="btn link" onClick={() => setInfo(true)}>
            Change
          </button>
        </div>
      )}
      {pending && conv.peer === pending.inviterId && <PendingJoinBanner />}
      {conv.blocked && (
        <div className="banner bad" role="alert">
          <Icon name="alert" size={20} />
          <span className="grow">{conv.blocked}</span>
        </div>
      )}
      <div className="scroll" ref={scroller} onScroll={onScroll} aria-label="Messages" tabIndex={0}>
        <div className="chat-list" aria-live="off">
          {slice?.loading && <p className="caption" style={{ textAlign: "center" }}>Loading earlier messages.</p>}
          {!slice?.loading && !list.length && (
            <p className="secondary" style={{ textAlign: "center", marginTop: 40 }}>
              {conv.kind === "group" ? "Say something to the group." : `Say hello to ${conv.title}. Only the two of you can read this.`}
            </p>
          )}
          {items.map((it) =>
            it.type === "day" ? (
              <div key={it.key} className="day-sep" role="separator" aria-label={it.label}>
                <span>{it.label}</span>
              </div>
            ) : it.type === "system" ? (
              <p key={it.key} className="system-note" data-testid="system-note">
                {noticeSentence(it.msg, { me, kind: conv.kind, peerName: conv.title })}{" "}
                <span className="micro">{clockTime(it.msg.ts)}</span>
              </p>
            ) : (
              <MessageItem
                key={it.key}
                m={it.msg}
                first={it.first}
                last={it.last}
                pause={pauses.has(it.msg.id)}
                group={conv.kind === "group"}
                others={others}
                me={me}
                replyTo={it.msg.reply_to ? byId.get(it.msg.reply_to) ?? null : null}
                actions={actions}
                selecting={selecting}
                selected={selected.has(it.msg.id)}
                onSelect={onSelect}
              />
            ),
          )}
        </div>
      </div>
      <div className="typing" aria-live="polite">
        {typingNames.length ? `${typingNames.join(" and ")} ${typingNames.length > 1 ? "are" : "is"} typing` : ""}
      </div>
      {selecting ? (
        <div className="composer" style={{ justifyContent: "space-between", alignItems: "center" }}>
          <span className="secondary" style={{ paddingLeft: 8 }}>
            {selected.size ? `${selected.size} selected` : "Select the messages to use."}
          </span>
          {available.map((x) => (
            <button key={x.id} className="btn primary small" disabled={!selected.size} onClick={() => setExt(x)}>
              {x.name}
            </button>
          ))}
        </div>
      ) : (
        <Composer
          key={convId}
          handle={composer}
          convId={convId}
          disabled={disabled}
          replyTo={replyTo}
          editing={editing}
          onCancelReply={() => setReplyTo(null)}
          onCancelEdit={() => setEditing(null)}
          onSent={() => {
            stick.current = true;
          }}
        />
      )}
      {dragging && <div className="drop-overlay">Drop to add to your message</div>}
      {media && <Lightbox att={media} onClose={() => setMedia(null)} />}
      {info && <ConvInfo conv={conv} onClose={() => setInfo(false)} />}
      {deleting && <DeleteSheet m={deleting} convId={convId} onClose={() => setDeleting(null)} />}
      {ext && (
        <ExtensionRun
          ext={ext}
          messages={list.filter((m) => selected.has(m.id) && m.kind === "text" && !m.deleted)}
          me={me}
          onClose={(done) => {
            setExt(null);
            if (done) {
              setSelecting(false);
              setSelected(new Set());
            }
          }}
        />
      )}
    </section>
  );
}

function DeleteSheet({ m, convId, onClose }: { m: Message; convId: string; onClose: () => void }) {
  const del = async (forEveryone: boolean) => {
    try {
      await engine().call("msg.delete", { conv_id: convId, id: m.id, for_everyone: forEveryone });
    } catch (e) {
      notify(errorWords(e), "bad");
    }
    onClose();
  };
  return (
    <Sheet title="Delete this message?" onClose={onClose}>
      <div className="stack">
        {m.mine && m.state !== "failed" && (
          <button className="btn danger solid block" onClick={() => void del(true)}>
            Delete for everyone
          </button>
        )}
        <button className="btn danger block" onClick={() => void del(false)}>
          Delete on my devices only
        </button>
        <button className="btn block" onClick={onClose}>
          Cancel
        </button>
        {m.mine && m.state !== "failed" && <p className="caption">Deleting for everyone removes it from everyone's devices. Someone may already have read it.</p>}
      </div>
    </Sheet>
  );
}

function ExtensionRun({ ext, messages, me, onClose }: { ext: Extension; messages: Message[]; me: string; onClose: (done: boolean) => void }) {
  const [state, setState] = useState<"confirm" | "running" | "done" | "error">("confirm");
  const [result, setResult] = useState<ExtensionResult | null>(null);
  const [error, setError] = useState("");
  const abort = useRef<AbortController | null>(null);
  const payload = messages.map((m) => ({ from: m.sender === me ? "Me" : m.sender_name, text: m.text, time: new Date(m.ts).toLocaleString() }));
  useEffect(() => () => abort.current?.abort(), []);
  const run = async () => {
    setState("running");
    abort.current = new AbortController();
    try {
      // A frozen copy of plain text: the extension gets nothing else.
      const r = await ext.run({ messages: Object.freeze(payload.map((p) => Object.freeze({ ...p }))) }, abort.current.signal);
      setResult({ title: String(r.title).slice(0, 200), text: String(r.text).slice(0, 20_000) });
      setState("done");
    } catch (e) {
      if ((e as Error).name === "AbortError") return;
      setError((e as Error).message);
      setState("error");
    }
  };
  return (
    <Sheet title={state === "done" && result ? result.title : ext.name} onClose={() => onClose(state === "done")}>
      {state === "confirm" && (
        <div className="stack">
          <p>
            <strong>
              {messages.length} message{messages.length === 1 ? "" : "s"} will leave this device
            </strong>{" "}
            and go to <span className="code-box" style={{ display: "inline", padding: "2px 6px" }}>{ext.destination()}</span>. Miisiij can't protect them once they are there.
          </p>
          <p className="caption">{ext.needs} This is exactly what will be sent:</p>
          <pre className="json" data-testid="extension-preview">{JSON.stringify(payload, null, 2)}</pre>
          <div className="sheet-actions">
            <button className="btn" onClick={() => onClose(false)}>
              Cancel
            </button>
            <button className="btn primary" onClick={() => void run()} disabled={!messages.length}>
              Send and summarise
            </button>
          </div>
        </div>
      )}
      {state === "running" && (
        <p role="status">Waiting for your model.</p>
      )}
      {state === "error" && (
        <p className="error-text" role="alert">
          {error}
        </p>
      )}
      {state === "done" && result && (
        <div className="stack">
          <p style={{ whiteSpace: "pre-wrap" }}>{result.text}</p>
          <p className="caption">Written by your model from the messages you chose. It was not sent to anyone.</p>
        </div>
      )}
    </Sheet>
  );
}
