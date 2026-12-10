import { memo, useEffect, useRef, useState } from "react";
import type { Attachment, Message } from "../../core/types";
import { engine, errorWords } from "../../app/services";
import { notify } from "../../state/store";
import { clockDuration, clockTime, fileSize } from "../../lib/format";
import { deliveryState } from "../../lib/grouping";
import { fetchAttachment, kindOf, thumbUrl, useAttachmentUrl } from "../../lib/media";
import { decodeWaveform, resampleBars } from "../../lib/waveform";
import { Icon } from "../../ui/Icon";
import { Avatar } from "../../ui/parts";

export const QUICK_REACTIONS = ["👍", "❤️", "😂", "😮", "😢", "🙏"];

function download(att: Attachment) {
  return fetchAttachment(att, (a) => engine().download(a));
}

export interface MessageActions {
  reply(m: Message): void;
  edit(m: Message): void;
  remove(m: Message): void;
  react(m: Message, emoji: string, remove: boolean): void;
  openMedia(att: Attachment): void;
  jumpTo(id: string): void;
}

const STATE_WORDS = { sending: "Sending", sent: "Sent", delivered: "Delivered", read: "Read", failed: "Not sent" } as const;

export const MessageItem = memo(function MessageItem({
  m,
  first,
  last,
  group,
  others,
  me,
  replyTo,
  actions,
  selecting,
  selected,
  onSelect,
  pause,
}: {
  m: Message;
  first: boolean;
  last: boolean;
  /** The conversation pauses after this message (or it is the newest): show the time. */
  pause: boolean;
  group: boolean;
  others: number;
  me: string;
  replyTo: Message | null | undefined;
  actions: MessageActions;
  selecting: boolean;
  selected: boolean;
  onSelect: (id: string, on: boolean) => void;
}) {
  const [menu, setMenu] = useState(false);
  const [picker, setPicker] = useState(false);
  const [custom, setCustom] = useState("");
  const state = m.mine ? deliveryState(m, others) : null;
  const mediaOnly = !m.text && m.attachments.length > 0 && m.attachments.every((a) => kindOf(a) === "image" || kindOf(a) === "video");
  const reactions = summarise(m.reactions, me);
  const label = `${m.mine ? "You" : m.sender_name}, ${clockTime(m.ts)}`;

  const tail =
    !m.deleted && ((m.edited && !m.deleted) || m.expire_secs > 0 || (state && state !== "failed")) ? (
      <span className="bubble-tail">
        {m.edited && <span>Edited</span>}
        {m.expire_secs > 0 && (
          <span aria-label="Disappearing message" title="Disappearing message">
            <Icon name="timer" size={14} />
          </span>
        )}
        {state && state !== "failed" && (
          <span className={`tick ${state}`} aria-label={STATE_WORDS[state]} title={STATE_WORDS[state]} data-testid="delivery">
            <Icon name={state === "sending" ? "clock" : state === "sent" ? "checkCircle" : "checks"} size={16} />
            <span className="visually-hidden">{STATE_WORDS[state]}</span>
          </span>
        )}
      </span>
    ) : null;

  const bubble = (
    <div className={`bubble${m.deleted ? " deleted" : ""}${mediaOnly && !m.deleted ? " media-only" : ""}${state === "failed" ? " failed" : ""}${last ? " run-end" : ""}`}>
      {m.deleted ? (
        "This message was deleted."
      ) : (
        <>
          {m.reply_to && (
            <button className="reply-quote" onClick={() => actions.jumpTo(m.reply_to!)} aria-label="Go to the message this replies to">
              {replyTo ? `${replyTo.mine ? "You" : replyTo.sender_name}: ${replyTo.deleted ? "deleted message" : replyTo.text || (replyTo.attachments.length ? "Attachment" : "")}` : "An earlier message"}
            </button>
          )}
          {m.attachments.map((a) => (
            <AttachmentView key={a.blob_id} att={a} onOpen={() => actions.openMedia(a)} />
          ))}
          {m.text && <Linkified text={m.text} />}
          {tail}
        </>
      )}
    </div>
  );
  const withAvatar = group && !m.mine;

  return (
    <div
      className={`msg ${m.mine ? "mine" : "theirs"}${first ? " first" : ""}${withAvatar ? " with-avatar" : ""}${menu ? " menu-open" : ""}`}
      data-msg-id={m.id}
      data-testid="message"
      aria-label={label}
      role="article"
      // Focusable, so keyboard users reach the actions (shown on focus).
      tabIndex={0}
      onContextMenu={(e) => {
        if (matchMedia("(hover: none)").matches) {
          e.preventDefault();
          setMenu((v) => !v);
        }
      }}
    >
      {group && first && !m.mine && <span className="sender">{m.sender_name}</span>}
      <div className="msg-row">
        {withAvatar && (last ? <Avatar name={m.sender_name || "?"} id={m.sender} size="small" /> : <span className="avatar-slot" />)}
        {selecting && (
          <input type="checkbox" checked={selected} onChange={(e) => onSelect(m.id, e.target.checked)} aria-label={`Select message from ${label}`} style={{ width: 22, height: 22 }} />
        )}
        {bubble}
      </div>
      {!m.deleted && !selecting && (
        <div className="msg-actions" role="toolbar" aria-label="Message actions">
          <button className="icon-btn" aria-label="Reply" onClick={() => actions.reply(m)}>
            <Icon name="reply" />
          </button>
          <button className="icon-btn" aria-label="React" aria-expanded={picker} onClick={() => setPicker((v) => !v)}>
            <Icon name="smile" />
          </button>
          {m.mine && m.text && (
            <button className="icon-btn" aria-label="Edit" onClick={() => actions.edit(m)}>
              <Icon name="edit" />
            </button>
          )}
          <button className="icon-btn" aria-label="Delete" onClick={() => actions.remove(m)}>
            <Icon name="trash" />
          </button>
        </div>
      )}
      {picker && (
        <div className="emoji-picker" role="group" aria-label="Choose a reaction">
          {QUICK_REACTIONS.map((e) => (
            <button
              key={e}
              aria-label={`React with ${e}`}
              onClick={() => {
                actions.react(m, e, !!m.reactions[me]?.includes(e));
                setPicker(false);
                setMenu(false);
              }}
            >
              {e}
            </button>
          ))}
          <form
            onSubmit={(ev) => {
              ev.preventDefault();
              const v = [...custom.trim()].slice(0, 2).join("");
              if (v) actions.react(m, v, false);
              setCustom("");
              setPicker(false);
            }}
          >
            <input aria-label="Any emoji, from your keyboard" placeholder="Other" value={custom} onChange={(e) => setCustom(e.target.value)} />
          </form>
        </div>
      )}
      {reactions.length > 0 && (
        <div className="reactions">
          {reactions.map((r) => (
            <button key={r.emoji} className={`reaction${r.mine ? " mine" : ""}`} aria-label={`${r.emoji} ${r.count}${r.mine ? ", including you. Remove yours" : ". Add yours"}`} onClick={() => actions.react(m, r.emoji, r.mine)}>
              {r.emoji} {r.count > 1 ? r.count : ""}
            </button>
          ))}
        </div>
      )}
      {(pause || state === "failed") && (
        <div className="msg-meta">
          {state === "failed" ? (
            <span className="failed" role="status">
              Not sent. Delete it and try again.
            </span>
          ) : (
            <span className="tabular">{clockTime(m.ts)}</span>
          )}
        </div>
      )}
    </div>
  );
});

function summarise(r: Record<string, string[]>, me: string): { emoji: string; count: number; mine: boolean }[] {
  const map = new Map<string, { count: number; mine: boolean }>();
  for (const [user, list] of Object.entries(r)) {
    for (const e of list) {
      const cur = map.get(e) ?? { count: 0, mine: false };
      cur.count++;
      if (user === me) cur.mine = true;
      map.set(e, cur);
    }
  }
  return [...map].map(([emoji, v]) => ({ emoji, ...v }));
}

function Linkified({ text }: { text: string }) {
  const parts = text.split(/(https?:\/\/[^\s<]+[^\s<.,;:!?)\]'"])/g);
  return (
    <span>
      {parts.map((p, i) =>
        i % 2 === 1 ? (
          <a key={i} href={p} target="_blank" rel="noopener noreferrer nofollow">
            {p}
          </a>
        ) : (
          p
        ),
      )}
    </span>
  );
}

export function AttachmentView({ att, onOpen }: { att: Attachment; onOpen: () => void }) {
  const kind = kindOf(att);
  if (kind === "voice") return <VoicePlayer att={att} />;
  if (kind === "image" || kind === "video") return <MediaThumb att={att} kind={kind} onOpen={onOpen} />;
  return <FileView att={att} />;
}

function MediaThumb({ att, kind, onOpen }: { att: Attachment; kind: "image" | "video"; onOpen: () => void }) {
  const thumb = thumbUrl(att);
  const { url } = useAttachmentUrl(att);
  const [failed, setFailed] = useState(false);
  // Small images: fetch the full file right away so it shows sharp.
  useEffect(() => {
    if (kind === "image" && att.size < 2_000_000 && !url) void download(att).catch(() => setFailed(true));
  }, [att.blob_id]);
  const w = att.width || 320;
  const h = att.height || 240;
  const scale = Math.min(1, 320 / Math.max(w, h));
  const src = kind === "image" ? url ?? thumb : thumb;
  return (
    <button className="att-image" onClick={onOpen} aria-label={kind === "image" ? `Photo ${att.name || ""}. Open full size` : `Video ${att.name || ""}, ${clockDuration(att.duration_ms ?? 0)}. Play`} style={{ width: Math.round(w * scale), aspectRatio: `${w} / ${h}`, position: "relative" }}>
      {src ? <img src={src} alt="" width={Math.round(w * scale)} data-testid={kind === "image" ? "image" : "video-thumb"} /> : <span className="secondary">{failed ? "Couldn't load" : kind === "image" ? "Photo" : "Video"}</span>}
      {kind === "video" && (
        <span style={{ position: "absolute", inset: 0, display: "grid", placeItems: "center", color: "#fff" }}>
          <span style={{ background: "rgba(0,0,0,.5)", borderRadius: "50%", width: 52, height: 52, display: "grid", placeItems: "center" }}>
            <Icon name="play" />
          </span>
        </span>
      )}
    </button>
  );
}

function FileView({ att }: { att: Attachment }) {
  const { url, loading, error } = useAttachmentUrl(att);
  const save = async () => {
    try {
      const u = url ?? (await download(att));
      const a = document.createElement("a");
      a.href = u;
      a.download = att.name || "file";
      document.body.appendChild(a);
      a.click();
      a.remove();
    } catch (e) {
      notify(`The file could not be downloaded. ${errorWords(e)}`, "bad");
    }
  };
  return (
    <button className="att-file" onClick={() => void save()} aria-label={`File ${att.name}, ${fileSize(att.size)}. Download`} data-testid="file">
      <span className="file-icon">
        <Icon name={loading ? "clock" : "file"} />
      </span>
      <span className="grow">
        <span className="ellipsis" style={{ display: "block", fontWeight: 600 }}>
          {att.name || "File"}
        </span>
        <span style={{ fontSize: 13, opacity: 0.8 }}>{loading ? "Downloading" : error ? "Couldn't download. Tap to try again." : fileSize(att.size)}</span>
      </span>
      <Icon name="download" size={20} />
    </button>
  );
}

function VoicePlayer({ att }: { att: Attachment }) {
  const { url, loading } = useAttachmentUrl(att);
  const audio = useRef<HTMLAudioElement | null>(null);
  const [playing, setPlaying] = useState(false);
  const [pos, setPos] = useState(0);
  const duration = att.duration_ms || 0;
  const bars = resampleBars(decodeWaveform(att.waveform), 40);

  useEffect(() => () => audio.current?.pause(), []);

  const ensure = async (): Promise<HTMLAudioElement | null> => {
    if (audio.current) return audio.current;
    try {
      const u = url ?? (await download(att));
      const a = new Audio(u);
      a.ontimeupdate = () => setPos(a.currentTime * 1000);
      a.onended = () => {
        setPlaying(false);
        setPos(0);
      };
      a.onpause = () => setPlaying(false);
      a.onplay = () => setPlaying(true);
      audio.current = a;
      return a;
    } catch (e) {
      notify(`The voice message could not be played. ${errorWords(e)}`, "bad");
      return null;
    }
  };

  const toggle = async () => {
    const a = await ensure();
    if (!a) return;
    if (a.paused) await a.play().catch(() => undefined);
    else a.pause();
  };

  const seek = async (ms: number) => {
    setPos(ms);
    const a = await ensure();
    if (a) a.currentTime = ms / 1000;
  };

  const frac = duration ? pos / duration : 0;
  return (
    <div className="voice" data-testid="voice">
      <button className="icon-btn" onClick={() => void toggle()} aria-label={playing ? "Pause voice message" : "Play voice message"} style={{ color: "inherit" }}>
        <Icon name={loading ? "clock" : playing ? "pause" : "play"} />
      </button>
      <div className="bars">
        {bars.map((v, i) => (
          <i key={i} className={i / bars.length < frac ? "played" : ""} style={{ height: `${Math.max(10, v * 100)}%` }} />
        ))}
        <input type="range" min={0} max={duration || 1} step={100} value={pos} onChange={(e) => void seek(Number(e.target.value))} aria-label="Position in voice message" aria-valuetext={`${clockDuration(pos)} of ${clockDuration(duration)}`} />
      </div>
      <span className="micro tabular" style={{ color: "inherit", opacity: 0.8 }}>
        {clockDuration(playing || pos ? pos : duration)}
      </span>
    </div>
  );
}

export function Lightbox({ att, onClose }: { att: Attachment; onClose: () => void }) {
  const { url, error } = useAttachmentUrl(att);
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (!url) void download(att).catch(() => undefined);
    ref.current?.focus();
    const key = (e: KeyboardEvent) => e.key === "Escape" && onClose();
    window.addEventListener("keydown", key);
    return () => window.removeEventListener("keydown", key);
  }, []);
  const video = kindOf(att) === "video";
  return (
    <div className="lightbox" role="dialog" aria-modal="true" aria-label={att.name || (video ? "Video" : "Photo")} ref={ref} tabIndex={-1} onClick={(e) => e.target === e.currentTarget && onClose()}>
      <div className="bar">
        {url && (
          <a className="icon-btn" href={url} download={att.name || (video ? "video" : "photo")} aria-label="Save">
            <Icon name="download" />
          </a>
        )}
        <button className="icon-btn" onClick={onClose} aria-label="Close">
          <Icon name="close" />
        </button>
      </div>
      {error ? (
        <p style={{ color: "#fff" }}>This file could not be downloaded. {error}</p>
      ) : !url ? (
        <p style={{ color: "#fff" }} role="status">
          Downloading and decrypting.
        </p>
      ) : video ? (
        <video src={url} controls autoPlay playsInline data-testid="lightbox-video" />
      ) : (
        <img src={url} alt={att.name || "Photo"} data-testid="lightbox-image" />
      )}
    </div>
  );
}
