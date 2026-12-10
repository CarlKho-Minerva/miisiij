// Shared building blocks: dots, wordmark, dialogs, avatars, switches, QR.
import { useEffect, useId, useMemo, useRef, type ReactNode } from "react";
import { encode } from "uqr";
import { Icon } from "./Icon";
import { initials } from "../lib/format";
import { avatarColor } from "../lib/avatarColors";
import type { Conversation } from "../core/types";

/** The four dots. level 0..4; reconnecting pulses. */
export function Dots({ level, reconnecting, label, big }: { level: number; reconnecting?: boolean; label: string; big?: boolean }) {
  const cls = `dots ${reconnecting ? "pulse" : `l${Math.max(0, Math.min(4, Math.round(level)))}`}${big ? " big" : ""}`;
  return (
    <span className={cls} role="img" aria-label={label} title={label}>
      <i />
      <i />
      <i />
      <i />
    </span>
  );
}

export function Wordmark({ size = 22 }: { size?: number }) {
  return (
    <span className="wordmark" style={{ fontSize: size }} aria-label="miisiij">
      miisiij
    </span>
  );
}

/** A flat circle in the person's lasting colour, with white initials.
 *  `id` is the person's user id; the colour is chosen on first sight. */
export function Avatar({ name, id, size }: { name: string; id?: string | null; size?: "small" | "md" | "large" }) {
  return (
    <span className={`avatar${size ? " " + size : ""}`} style={{ background: avatarColor(id ?? null) }} aria-hidden="true">
      {initials(name)}
    </span>
  );
}

/** A group: up to three overlapping circles of the other members. */
export function GroupAvatar({ people, size }: { people: { id: string; name: string }[]; size?: "md" }) {
  const shown = people.slice(0, 3);
  return (
    <span className={`group-avatar${size ? " " + size : ""} n${Math.max(1, shown.length)}`} aria-hidden="true">
      {shown.map((p) => (
        <span key={p.id} className="avatar mini" style={{ background: avatarColor(p.id) }}>
          {initials(p.name)}
        </span>
      ))}
    </span>
  );
}

/** The picture for a conversation: the other person, or the group's people. */
export function ConvAvatar({ conv, size }: { conv: Pick<Conversation, "kind" | "title" | "peer" | "members">; size?: "md" }) {
  if (conv.kind === "group") {
    const others = conv.members.filter((m) => !m.me).map((m) => ({ id: m.user_id, name: m.name || "?" }));
    return <GroupAvatar people={others.length ? others : [{ id: "", name: conv.title || "Group" }]} size={size} />;
  }
  return <Avatar name={conv.title || "?"} id={conv.peer} size={size} />;
}

/** A modal sheet on the native <dialog> element, which traps focus and
 *  closes on Escape. */
export function Sheet({
  title,
  onClose,
  children,
  full,
  labelledBy,
  closable = true,
}: {
  title?: string;
  onClose: () => void;
  children: ReactNode;
  full?: boolean;
  labelledBy?: string;
  closable?: boolean;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  const id = useId();
  useEffect(() => {
    const d = ref.current;
    if (d && !d.open) d.showModal();
    return () => d?.close();
  }, []);
  return (
    <dialog
      ref={ref}
      className={`sheet${full ? " full" : ""}`}
      aria-labelledby={labelledBy ?? (title ? id : undefined)}
      onCancel={(e) => {
        e.preventDefault();
        if (closable) onClose();
      }}
      onClick={(e) => {
        if (closable && e.target === ref.current) onClose();
      }}
    >
      {title !== undefined && (
        <div className="sheet-head">
          <h2 id={id} className="grow">
            {title}
          </h2>
          {closable && (
            <button className="icon-btn" onClick={onClose} aria-label="Close">
              <Icon name="close" />
            </button>
          )}
        </div>
      )}
      <div className="sheet-body">{children}</div>
    </dialog>
  );
}

export function Switch({ checked, onChange, label, disabled }: { checked: boolean; onChange: (v: boolean) => void; label: string; disabled?: boolean }) {
  return (
    <span className="switch">
      <input type="checkbox" role="switch" checked={checked} disabled={disabled} aria-label={label} onChange={(e) => onChange(e.target.checked)} />
      <span />
    </span>
  );
}

/** A QR code drawn as SVG from uqr's module matrix. */
export function QR({ text, label }: { text: string; label: string }) {
  const svg = useMemo(() => {
    const { data, size } = encode(text, { ecc: "M", border: 2 });
    let d = "";
    for (let y = 0; y < size; y++) for (let x = 0; x < size; x++) if (data[y][x]) d += `M${x} ${y}h1v1h-1z`;
    return { d, size };
  }, [text]);
  return (
    <svg className="qr" viewBox={`0 0 ${svg.size} ${svg.size}`} role="img" aria-label={label} shapeRendering="crispEdges">
      <rect width={svg.size} height={svg.size} fill="#fff" />
      <path d={svg.d} fill="#000" />
    </svg>
  );
}

export function Confirm({
  title,
  body,
  confirm,
  danger,
  onConfirm,
  onClose,
  busy,
}: {
  title: string;
  body: ReactNode;
  confirm: string;
  danger?: boolean;
  onConfirm: () => void;
  onClose: () => void;
  busy?: boolean;
}) {
  return (
    <Sheet title={title} onClose={onClose}>
      <div className="stack">{body}</div>
      <div className="sheet-actions">
        <button className="btn" onClick={onClose} disabled={busy}>
          Cancel
        </button>
        <button className={`btn ${danger ? "danger solid" : "primary"}`} onClick={onConfirm} disabled={busy}>
          {confirm}
        </button>
      </div>
    </Sheet>
  );
}

/** Copies text and says so in a live region. */
export async function copyText(text: string): Promise<boolean> {
  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    return false;
  }
}
