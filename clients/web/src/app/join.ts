// Joining through an invitation once signed in (or right after signing up):
// `invite.join` connects to the inviter and, for a family link, asks to be
// let into the group. The group arrives later, when one of the inviter's
// devices is online; until then the app says so.
import { getState, setState } from "../state/store";
import { engine } from "./services";

export interface PendingJoin {
  inviterId: string;
  inviterName: string;
  since: number;
  /** Groups this person was already in when they asked to join. */
  knownGroups: string[];
}

const KEY = "miisiij.pendingJoin";

export function loadPendingJoin(): PendingJoin | null {
  try {
    const p = JSON.parse(localStorage.getItem(KEY) ?? "null") as PendingJoin | null;
    // A request that never came through in two weeks is not coming.
    return p && Date.now() - p.since < 14 * 86_400_000 ? p : null;
  } catch {
    return null;
  }
}

export function setPendingJoin(p: PendingJoin | null) {
  try {
    if (p) localStorage.setItem(KEY, JSON.stringify(p));
    else localStorage.removeItem(KEY);
  } catch {
    /* private mode */
  }
  setState({ pendingJoin: p });
}

/** Returns the id of the direct conversation with the inviter. */
export async function joinFromInvite(inviter: string, token: string | null, inviterName: string): Promise<string> {
  const { conv_id } = await engine().call<{ conv_id: string }>("invite.join", token ? { inviter, token } : { inviter });
  if (token) {
    // Remember which groups existed, so the new one can be recognised.
    const knownGroups = [...getState().convs.values()].filter((c) => c.kind === "group").map((c) => c.id);
    setPendingJoin({ inviterId: inviter, inviterName, since: Date.now(), knownGroups });
  }
  return conv_id;
}

export function pendingJoinSentence(p: PendingJoin): string {
  return `You will be added to the family group as soon as ${p.inviterName || "the person who invited you"}'s phone is online.`;
}

/** True if a group that includes the inviter has arrived. */
export function joinArrived(p: PendingJoin): string | null {
  for (const c of getState().convs.values()) {
    if (c.kind === "group" && !c.left && !(p.knownGroups ?? []).includes(c.id) && c.members.some((m) => m.user_id === p.inviterId)) return c.id;
  }
  return null;
}
