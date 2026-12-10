import { useEffect, useImperativeHandle, useRef, useState, type KeyboardEvent, type Ref } from "react";
import type { Attachment, Message } from "../../core/types";
import { engine, errorWords } from "../../app/services";
import { notify } from "../../state/store";
import { fileMeta, voiceMeta, type FileMeta } from "../../lib/media";
import { clockDuration, fileSize } from "../../lib/format";
import { levelFromTimeDomain } from "../../lib/waveform";
import { Icon } from "../../ui/Icon";

interface Pending {
  id: string;
  file: File;
  preview: string | null;
  status: "ready" | "sending" | "failed";
  error?: string;
}

export interface ComposerHandle {
  addFiles(files: File[]): void;
  focus(): void;
}

const touch = () => matchMedia("(pointer: coarse)").matches;

export function Composer({
  convId,
  disabled,
  replyTo,
  editing,
  onCancelReply,
  onCancelEdit,
  onSent,
  handle,
}: {
  convId: string;
  disabled: string | null;
  replyTo: Message | null;
  editing: Message | null;
  onCancelReply: () => void;
  onCancelEdit: () => void;
  onSent: () => void;
  handle: Ref<ComposerHandle>;
}) {
  const draftKey = `miisiij.draft.${convId}`;
  const [text, setText] = useState(() => sessionStorage.getItem(draftKey) ?? "");
  const [files, setFiles] = useState<Pending[]>([]);
  const [recording, setRecording] = useState(false);
  const area = useRef<HTMLTextAreaElement>(null);
  const fileInput = useRef<HTMLInputElement>(null);
  const cameraInput = useRef<HTMLInputElement>(null);
  const lastTyping = useRef(0);
  const typingOn = useRef(false);

  useImperativeHandle(handle, () => ({
    addFiles: (list) => addFiles(list),
    focus: () => area.current?.focus(),
  }));

  useEffect(() => {
    if (editing) {
      setText(editing.text);
      area.current?.focus();
    }
  }, [editing?.id]);

  useEffect(() => {
    if (replyTo) area.current?.focus();
  }, [replyTo?.id]);

  useEffect(() => {
    if (!editing) sessionStorage.setItem(draftKey, text);
    const el = area.current;
    if (el) {
      el.style.height = "auto";
      el.style.height = `${Math.min(180, el.scrollHeight)}px`;
    }
  }, [text]);

  useEffect(
    () => () => {
      if (typingOn.current) void engine().call("conv.typing", { conv_id: convId, on: false }).catch(() => undefined);
      files.forEach((f) => f.preview && URL.revokeObjectURL(f.preview));
    },
    [],
  );

  const typing = (value: string) => {
    const now = Date.now();
    if (!value) {
      if (typingOn.current) {
        typingOn.current = false;
        void engine().call("conv.typing", { conv_id: convId, on: false }).catch(() => undefined);
      }
      return;
    }
    if (now - lastTyping.current > 4000) {
      lastTyping.current = now;
      typingOn.current = true;
      void engine().call("conv.typing", { conv_id: convId, on: true }).catch(() => undefined);
    }
  };

  const addFiles = (list: File[]) => {
    if (disabled) return;
    setFiles((cur) => [
      ...cur,
      ...list.map((file) => ({
        id: Math.random().toString(36).slice(2),
        file,
        preview: file.type.startsWith("image/") ? URL.createObjectURL(file) : null,
        status: "ready" as const,
      })),
    ]);
  };

  const removeFile = (id: string) =>
    setFiles((cur) => {
      const f = cur.find((x) => x.id === id);
      if (f?.preview) URL.revokeObjectURL(f.preview);
      return cur.filter((x) => x.id !== id);
    });

  const uploadOne = async (blob: Blob, meta: FileMeta): Promise<Attachment> => {
    const bytes = await blob.arrayBuffer();
    return engine().upload(bytes, meta as unknown as Record<string, unknown>);
  };

  const send = async () => {
    if (disabled) return;
    const body = text.trim();
    if (editing) {
      if (!body) return;
      try {
        await engine().call("msg.edit", { conv_id: convId, id: editing.id, text: body });
        setText("");
        onCancelEdit();
      } catch (e) {
        notify(`The edit could not be saved. ${errorWords(e)}`, "bad");
      }
      return;
    }
    const ready = files.filter((f) => f.status !== "sending");
    if (!body && !ready.length) return;
    setText("");
    sessionStorage.removeItem(draftKey);
    typing("");
    const reply = replyTo?.id ?? null;
    onCancelReply();
    let first = true;
    if (!ready.length) {
      try {
        await engine().call("msg.send", { conv_id: convId, text: body, reply_to: reply });
      } catch (e) {
        setText(body);
        notify(`The message could not be sent. ${errorWords(e)}`, "bad");
      }
      onSent();
      return;
    }
    for (const f of ready) {
      setFiles((cur) => cur.map((x) => (x.id === f.id ? { ...x, status: "sending" } : x)));
      try {
        const meta = await fileMeta(f.file);
        const att = await uploadOne(f.file, meta);
        await engine().call("msg.send", { conv_id: convId, text: first ? body : "", reply_to: first ? reply : null, attachments: [att] });
        first = false;
        removeFile(f.id);
      } catch (e) {
        const code = (e as { code?: string }).code;
        const error = code === "network" ? "No connection. Try again when you're online." : code === "too_large" ? "Too large for this server." : errorWords(e);
        setFiles((cur) => cur.map((x) => (x.id === f.id ? { ...x, status: "failed", error } : x)));
      }
    }
    if (first && body) setText(body);
    onSent();
  };

  const onKey = (e: KeyboardEvent<HTMLTextAreaElement>) => {
    if (e.key === "Enter" && !e.shiftKey && !e.nativeEvent.isComposing && !touch()) {
      e.preventDefault();
      void send();
    }
    if (e.key === "Escape") {
      if (editing) {
        setText("");
        onCancelEdit();
      } else if (replyTo) onCancelReply();
    }
  };

  if (disabled) {
    return (
      <div className="composer" role="status">
        <p className="secondary" style={{ margin: 8 }}>
          {disabled}
        </p>
      </div>
    );
  }

  const hasContent = text.trim().length > 0 || files.length > 0;
  return (
    <>
      {(replyTo || editing) && (
        <div className="composer-extra">
          <Icon name={editing ? "edit" : "reply"} size={18} />
          <span className="grow ellipsis">
            {editing ? "Editing your message" : `Replying to ${replyTo!.mine ? "yourself" : replyTo!.sender_name}: ${replyTo!.text || "attachment"}`}
          </span>
          <button
            className="icon-btn"
            aria-label={editing ? "Cancel editing" : "Cancel reply"}
            onClick={() => {
              if (editing) {
                setText("");
                onCancelEdit();
              } else onCancelReply();
            }}
          >
            <Icon name="close" />
          </button>
        </div>
      )}
      {files.length > 0 && (
        <div className="pending-files" aria-label="Files to send">
          {files.map((f) => (
            <div key={f.id} className="pending-file">
              {f.preview ? <img src={f.preview} alt="" /> : <Icon name="file" />}
              <span className="grow">
                <span className="ellipsis" style={{ display: "block" }}>
                  {f.file.name || "Photo"}
                </span>
                <span className={f.status === "failed" ? "bad-text" : "caption"}>{f.status === "sending" ? "Sending" : f.status === "failed" ? f.error : fileSize(f.file.size)}</span>
              </span>
              {f.status !== "sending" && (
                <button className="icon-btn" aria-label={`Remove ${f.file.name || "file"}`} onClick={() => removeFile(f.id)}>
                  <Icon name="close" />
                </button>
              )}
            </div>
          ))}
        </div>
      )}
      <div className="composer">
        {recording ? (
          <VoiceRecorder
            onCancel={() => setRecording(false)}
            onDone={async (blob, mime) => {
              setRecording(false);
              try {
                const vm = await voiceMeta(blob);
                const ext = mime.includes("mp4") ? "m4a" : mime.includes("ogg") ? "ogg" : "webm";
                const att = await uploadOne(blob, { mime, name: `voice-message.${ext}`, voice: true, ...vm });
                await engine().call("msg.send", { conv_id: convId, text: "", attachments: [att] });
                onSent();
              } catch (e) {
                notify(`The voice message could not be sent. ${errorWords(e)}`, "bad");
              }
            }}
          />
        ) : (
          <>
            <button className="round-btn sage" aria-label="Attach photos, videos or files" onClick={() => fileInput.current?.click()}>
              <Icon name="plus" />
            </button>
            <input
              ref={fileInput}
              type="file"
              multiple
              hidden
              data-testid="file-input"
              onChange={(e) => {
                addFiles([...(e.target.files ?? [])]);
                e.target.value = "";
              }}
            />
            <input
              ref={cameraInput}
              type="file"
              accept="image/*,video/*"
              capture="environment"
              hidden
              onChange={(e) => {
                addFiles([...(e.target.files ?? [])]);
                e.target.value = "";
              }}
            />
            <label htmlFor={`composer-${convId}`} className="visually-hidden">
              Message
            </label>
            <textarea
              id={`composer-${convId}`}
              ref={area}
              rows={1}
              value={text}
              placeholder="Message"
              onChange={(e) => {
                setText(e.target.value);
                typing(e.target.value);
              }}
              onKeyDown={onKey}
              onPaste={(e) => {
                const pasted = [...e.clipboardData.files];
                if (pasted.length) {
                  e.preventDefault();
                  addFiles(pasted);
                }
              }}
              enterKeyHint="send"
            />
            {hasContent || editing ? (
              <button className="round-btn sage send-btn" aria-label={editing ? "Save edit" : "Send"} onClick={() => void send()}>
                <Icon name={editing ? "check" : "send"} />
              </button>
            ) : (
              <div className="media-capsule">
                <button aria-label="Take or choose a photo or video" onClick={() => cameraInput.current?.click()}>
                  <Icon name="camera" />
                </button>
                <button aria-label="Record a voice message" onClick={() => setRecording(true)}>
                  <Icon name="mic" />
                </button>
              </div>
            )}
          </>
        )}
      </div>
    </>
  );
}

function pickMime(): string {
  for (const m of ["audio/webm;codecs=opus", "audio/mp4", "audio/ogg;codecs=opus", "audio/webm"]) {
    if (typeof MediaRecorder !== "undefined" && MediaRecorder.isTypeSupported(m)) return m;
  }
  return "";
}

function VoiceRecorder({ onCancel, onDone }: { onCancel: () => void; onDone: (blob: Blob, mime: string) => void }) {
  const [elapsed, setElapsed] = useState(0);
  const [bars, setBars] = useState<number[]>([]);
  const [error, setError] = useState("");
  const rec = useRef<MediaRecorder | null>(null);
  const chunks = useRef<Blob[]>([]);
  const cancelled = useRef(false);
  const cleanup = useRef<() => void>(() => undefined);

  useEffect(() => {
    let stream: MediaStream | null = null;
    let ctx: AudioContext | null = null;
    let timer: ReturnType<typeof setInterval> | undefined;
    let gone = false;
    cancelled.current = false;
    chunks.current = [];
    (async () => {
      try {
        stream = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true } });
      } catch (e) {
        setError((e as Error).name === "NotAllowedError" ? "The browser has blocked your microphone. Allow it in the address bar's site settings." : "Your microphone could not start.");
        return;
      }
      if (gone) {
        stream.getTracks().forEach((t) => t.stop());
        return;
      }
      const mime = pickMime();
      const r = new MediaRecorder(stream, mime ? { mimeType: mime } : undefined);
      rec.current = r;
      r.ondataavailable = (e) => e.data.size && chunks.current.push(e.data);
      r.onstop = () => {
        cleanup.current();
        if (!cancelled.current && chunks.current.length) onDone(new Blob(chunks.current, { type: r.mimeType || mime }), (r.mimeType || mime || "audio/webm").split(";")[0]);
      };
      r.start(250);
      ctx = new AudioContext();
      const an = ctx.createAnalyser();
      an.fftSize = 1024;
      ctx.createMediaStreamSource(stream).connect(an);
      const buf = new Float32Array(an.fftSize);
      const started = Date.now();
      timer = setInterval(() => {
        an.getFloatTimeDomainData(buf);
        setBars((b) => [...b.slice(-79), levelFromTimeDomain(buf)]);
        setElapsed(Date.now() - started);
      }, 100);
    })();
    cleanup.current = () => {
      clearInterval(timer);
      stream?.getTracks().forEach((t) => t.stop());
      void ctx?.close();
    };
    return () => {
      gone = true;
      cancelled.current = true;
      if (rec.current?.state === "recording") rec.current.stop();
      else cleanup.current();
    };
  }, []);

  if (error) {
    return (
      <div className="recording" role="alert">
        <span className="grow bad-text">{error}</span>
        <button className="btn small" onClick={onCancel}>
          Close
        </button>
      </div>
    );
  }
  return (
    <>
      <button
        className="round-btn"
        aria-label="Discard recording"
        onClick={() => {
          cancelled.current = true;
          rec.current?.stop();
          onCancel();
        }}
      >
        <Icon name="trash" />
      </button>
      <div className="recording" role="status" aria-label={`Recording, ${clockDuration(elapsed)}`}>
        <span className="rec-dot" />
        <span className="tabular">{clockDuration(elapsed)}</span>
        <span className="live-bars" aria-hidden="true">
          {bars.map((v, i) => (
            <i key={i} style={{ height: `${Math.max(8, v * 100)}%` }} />
          ))}
        </span>
      </div>
      <button className="round-btn sage send-btn" aria-label="Send voice message" onClick={() => rec.current?.state === "recording" && rec.current.stop()} disabled={elapsed < 500}>
        <Icon name="send" />
      </button>
    </>
  );
}
