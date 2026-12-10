import { useEffect, useState } from "react";
import type { Contact, Conversation } from "../../core/types";
import { engine, errorWords } from "../../app/services";
import { notify, useApp } from "../../state/store";
import { navigate } from "../../router";
import { TIMER_CHOICES, timerWords } from "../../lib/format";
import { Avatar, Confirm, Sheet, Switch } from "../../ui/parts";
import { Icon } from "../../ui/Icon";
import { IdentityWarning, useLookup } from "../ConversationList";
import { BlockReport, PersonSheet, leaveAfterBlock } from "./Person";
import { GroupInviteSheet } from "../Family";

export function SafetyNumber({ userId, name, onClose }: { userId: string; name: string; onClose: () => void }) {
  const [digits, setDigits] = useState<string | null>(null);
  const [verified, setVerified] = useState(false);
  const [error, setError] = useState("");
  const contactsVersion = useApp((s) => s.contactsVersion);
  useEffect(() => {
    engine()
      .call<{ digits: string }>("security.safety_number", { user_id: userId })
      .then((r) => setDigits(r.digits))
      .catch((e) => setError(errorWords(e)));
    engine()
      .call<Contact | null>("contacts.get", { user_id: userId })
      .then((c) => setVerified(!!c?.verified))
      .catch(() => undefined);
  }, [userId, contactsVersion]);
  const groups = digits ? (digits.match(/\d{5}/g) ?? digits.split(/\s+/)) : [];
  return (
    <Sheet title={`Safety number with ${name}`} onClose={onClose}>
      <div className="stack">
        <p>
          Compare these numbers with {name}, in person or on a call. If they match on both devices, nobody is listening in on your conversation.
        </p>
        {error && <p className="error-text">{error}</p>}
        {digits && (
          <div className="safety card" aria-label={`Safety number: ${groups.join(" ")}`} data-testid="safety-number">
            {groups.map((g, i) => (
              <span key={i}>{g}</span>
            ))}
          </div>
        )}
        <label className="row">
          <span className="grow">
            <strong>Mark as verified</strong>
            <span className="caption" style={{ display: "block" }}>
              Turn this on after the numbers matched. It syncs to your other devices.
            </span>
          </span>
          <Switch
            label="Mark as verified"
            checked={verified}
            onChange={async (v) => {
              try {
                await engine().call("security.set_verified", { user_id: userId, verified: v });
                setVerified(v);
              } catch (e) {
                notify(errorWords(e), "bad");
              }
            }}
          />
        </label>
      </div>
    </Sheet>
  );
}

export function ConvInfo({ conv, onClose }: { conv: Conversation; onClose: () => void }) {
  const [safety, setSafety] = useState<{ id: string; name: string } | null>(null);
  const [leave, setLeave] = useState(false);
  const [title, setTitle] = useState(conv.title);
  const [adding, setAdding] = useState("");
  const { result, error, busy, lookup } = useLookup();
  const [warn, setWarn] = useState(false);
  const [removeWho, setRemoveWho] = useState<{ id: string; name: string } | null>(null);
  const [person, setPerson] = useState<{ id: string; name: string } | null>(null);
  const [inviting, setInviting] = useState(false);

  const run = async (method: string, args: Record<string, unknown>, ok?: string) => {
    try {
      await engine().call(method, { conv_id: conv.id, ...args });
      if (ok) notify(ok);
    } catch (e) {
      notify(errorWords(e), "bad");
    }
  };

  const addMember = async (userId: string) => {
    await run("conv.add_members", { user_ids: [userId] });
    setAdding("");
  };

  if (warn && result) {
    return (
      <IdentityWarning
        person={result}
        onCancel={() => setWarn(false)}
        onAccept={async () => {
          await engine().call("security.accept_identity_change", { username: result.username, user_id: result.user_id }).catch(() => undefined);
          setWarn(false);
          await addMember(result.user_id);
        }}
      />
    );
  }
  if (safety) return <SafetyNumber userId={safety.id} name={safety.name} onClose={() => setSafety(null)} />;
  if (inviting) return <GroupInviteSheet conv={conv} onClose={() => setInviting(false)} />;
  if (person)
    return (
      <PersonSheet
        userId={person.id}
        name={person.name}
        onClose={() => setPerson(null)}
        onSafety={() => (setSafety(person), setPerson(null))}
        onRemove={conv.kind === "group" && !conv.left ? () => (setRemoveWho(person), setPerson(null)) : undefined}
      />
    );

  return (
    <Sheet title={conv.kind === "group" ? conv.title || "Group" : conv.title} onClose={onClose}>
      <div className="stack">
        {conv.kind === "group" && !conv.left && (
          <form
            className="row"
            onSubmit={(e) => {
              e.preventDefault();
              if (title.trim() && title.trim() !== conv.title) void run("conv.rename", { title: title.trim() }, "Group renamed.");
            }}
          >
            <label htmlFor="g-rename" className="visually-hidden">
              Group name
            </label>
            <input id="g-rename" className="input grow" value={title} onChange={(e) => setTitle(e.target.value)} maxLength={64} />
            <button className="btn small">Rename</button>
          </form>
        )}
        <h3 className="section-title">{conv.kind === "group" ? `${conv.members.length} people` : "Person"}</h3>
        <div className="list-section">
          {conv.members.map((m) =>
            m.me ? (
              <div key={m.user_id} className="list-row">
                <Avatar name={m.name || "?"} id={m.user_id} size="md" />
                <span className="grow ellipsis">{`${m.name || "You"} (you)`}</span>
              </div>
            ) : (
              <button key={m.user_id} className="list-row" onClick={() => setPerson({ id: m.user_id, name: m.name || "Someone" })} aria-label={`${m.name || "Someone"}: safety number, block or report`}>
                <Avatar name={m.name || "?"} id={m.user_id} size="md" />
                <span className="grow ellipsis">{m.name || "Someone"}</span>
                <Icon name="chevron" size={18} />
              </button>
            ),
          )}
        </div>
        {conv.kind === "group" && !conv.left && (
          <button className="btn primary" onClick={() => setInviting(true)}>
            <Icon name="qr" size={20} /> Invite to this group
          </button>
        )}
        {conv.kind === "direct" && conv.peer && (
          <>
            <button className="btn" onClick={() => setSafety({ id: conv.peer!, name: conv.title || "them" })}>
              <Icon name="shield" size={18} /> Safety number
            </button>
            <BlockReport userId={conv.peer} name={conv.title || "them"} afterBlock={() => leaveAfterBlock(onClose)} />
          </>
        )}
        {conv.kind === "group" && !conv.left && (
          <form
            className="stack"
            onSubmit={async (e) => {
              e.preventDefault();
              const r = await lookup(adding);
              if (!r) return;
              if (r.identity_changed) setWarn(true);
              else await addMember(r.user_id);
            }}
          >
            <div className="row">
              <label htmlFor="g-addm" className="visually-hidden">
                Add someone by username
              </label>
              <input id="g-addm" className="input grow" placeholder="Add someone by username" value={adding} onChange={(e) => setAdding(e.target.value)} autoCapitalize="off" autoCorrect="off" spellCheck={false} />
              <button className="btn" disabled={busy || !adding.trim()}>
                Add
              </button>
            </div>
            {error && <p className="error-text">{error}</p>}
          </form>
        )}
        <h3 className="section-title">Settings</h3>
        <div className="list-section">
          <label className="list-row">
            <Icon name="bellOff" />
            <span className="grow">Mute notifications</span>
            <Switch label="Mute notifications" checked={conv.muted} onChange={(v) => void run("conv.set_muted", { muted: v })} />
          </label>
          <div className="list-row" style={{ flexWrap: "wrap" }}>
            <Icon name="timer" />
            <label htmlFor="timer" className="grow" style={{ minWidth: 140 }}>
              Disappearing messages
            </label>
            <select id="timer" className="input" style={{ width: "auto", minHeight: 40 }} value={conv.disappear_secs} disabled={conv.left || !!conv.blocked} onChange={(e) => void run("conv.set_disappearing", { secs: Number(e.target.value) })}>
              {TIMER_CHOICES.map((s) => (
                <option key={s} value={s}>
                  {s === 0 ? "Off" : `After ${timerWords(s)}`}
                </option>
              ))}
            </select>
          </div>
        </div>
        <p className="caption">Disappearing messages are deleted from every device in the conversation after the time you choose, counted from when each person reads them.</p>
        {!conv.left && (
          <button className="btn danger" onClick={() => setLeave(true)}>
            {conv.kind === "group" ? "Leave group" : "Delete conversation"}
          </button>
        )}
      </div>
      {leave && (
        <Confirm
          title={conv.kind === "group" ? "Leave this group?" : "Delete this conversation?"}
          body={
            <p>
              {conv.kind === "group"
                ? "You will stop getting its messages and the others will see that you left. Its messages are deleted from this device."
                : "This removes the conversation and its messages from your devices. The other person keeps their copy."}
            </p>
          }
          confirm={conv.kind === "group" ? "Leave and delete" : "Delete"}
          danger
          onClose={() => setLeave(false)}
          onConfirm={async () => {
            try {
              await engine().call("conv.leave", { conv_id: conv.id, delete_history: true });
            } catch (e) {
              setLeave(false);
              notify((e as { code?: string }).code === "network" ? "Could not leave right now. Try again when you are connected." : errorWords(e), "bad");
              return;
            }
            setLeave(false);
            onClose();
            navigate("/");
          }}
        />
      )}
      {removeWho && (
        <Confirm
          title={`Remove ${removeWho.name}?`}
          body={<p>They will stop getting new messages in this group. Everyone in the group will see that you removed them.</p>}
          confirm="Remove"
          danger
          onClose={() => setRemoveWho(null)}
          onConfirm={async () => {
            await run("conv.remove_members", { user_ids: [removeWho.id] });
            setRemoveWho(null);
          }}
        />
      )}
    </Sheet>
  );
}
