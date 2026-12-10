// One person: safety number, block or unblock, report, remove from a group.
import { useEffect, useState } from "react";
import type { Contact } from "../../core/types";
import { appStore, engine, errorWords } from "../../app/services";
import { notify, useApp } from "../../state/store";
import { navigate } from "../../router";
import { Confirm, Sheet } from "../../ui/parts";
import { Icon } from "../../ui/Icon";

export const REPORT_ADDRESS = "carl@themildlyusefulcompany.com";

/** A mailto link with only the reported person's username and user id. */
export function reportHref(username: string, userId: string): string {
  const body = `Reported username: ${username}\nReported user id: ${userId}\n\nWhat happened (in your own words):\n\n`;
  return `mailto:${REPORT_ADDRESS}?subject=${encodeURIComponent("Miisiij report")}&body=${encodeURIComponent(body)}`;
}

export function useContact(userId: string): Contact | null {
  const version = useApp((s) => s.contactsVersion);
  const [c, setC] = useState<Contact | null>(null);
  useEffect(() => {
    engine()
      .call<Contact | null>("contacts.get", { user_id: userId })
      .then(setC)
      .catch(() => setC(null));
  }, [userId, version]);
  return c;
}

export async function setBlocked(userId: string, blocked: boolean) {
  await engine().call("contacts.block", { user_id: userId, blocked });
  await appStore().loadConversations().catch(() => undefined);
}

/** Block, unblock and report, for a person shown by name. */
export function BlockReport({ userId, name, afterBlock }: { userId: string; name: string; afterBlock?: () => void }) {
  const contact = useContact(userId);
  const [ask, setAsk] = useState(false);
  const blocked = !!contact?.blocked;
  return (
    <div className="stack">
      {blocked ? (
        <button
          className="btn"
          onClick={async () => {
            try {
              await setBlocked(userId, false);
              notify(`${name} is unblocked.`);
            } catch (e) {
              notify(errorWords(e), "bad");
            }
          }}
        >
          Unblock {name}
        </button>
      ) : (
        <button className="btn danger" onClick={() => setAsk(true)}>
          Block {name}
        </button>
      )}
      <a className="btn danger" href={reportHref(contact?.username ?? "", userId)} data-testid="report-link">
        Report {name}
      </a>
      <p className="caption">
        Reporting opens an email to the people who run Miisiij with only {name}'s username and user id. Messages are end-to-end encrypted, so nothing from your conversation is attached unless you paste it in yourself.
      </p>
      {ask && (
        <Confirm
          title={`Block ${name}?`}
          body={<p>You will not get messages or calls from {name}. They are not told.</p>}
          confirm="Block"
          danger
          onClose={() => setAsk(false)}
          onConfirm={async () => {
            setAsk(false);
            try {
              await setBlocked(userId, true);
              notify(`${name} is blocked.`);
              afterBlock?.();
            } catch (e) {
              notify(errorWords(e), "bad");
            }
          }}
        />
      )}
    </div>
  );
}

export function PersonSheet({
  userId,
  name,
  onClose,
  onSafety,
  onRemove,
}: {
  userId: string;
  name: string;
  onClose: () => void;
  onSafety: () => void;
  onRemove?: () => void;
}) {
  return (
    <Sheet title={name} onClose={onClose}>
      <div className="stack">
        <button className="btn" onClick={onSafety}>
          <Icon name="shield" size={18} /> Safety number
        </button>
        {onRemove && (
          <button className="btn danger" onClick={onRemove}>
            Remove {name} from the group
          </button>
        )}
        <BlockReport userId={userId} name={name} afterBlock={onClose} />
      </div>
    </Sheet>
  );
}

export function leaveAfterBlock(onClose: () => void) {
  onClose();
  navigate("/");
}
