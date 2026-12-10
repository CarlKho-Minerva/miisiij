// System notices arrive as tags. This turns each into one plain sentence.
import type { Message } from "../core/types";
import { durationWords, timerWords } from "./format";

export interface NoticeContext {
  /** This device's user id. */
  me: string;
  /** "direct" or "group". */
  kind: "direct" | "group";
  /** In a direct conversation, the other person's name. */
  peerName?: string;
}

function who(id: string, name: string | undefined, ctx: NoticeContext, capital: boolean): string {
  if (id && id === ctx.me) return capital ? "You" : "you";
  return name && name.trim() ? name : capital ? "Someone" : "someone";
}

export function noticeSentence(m: Pick<Message, "system" | "sender" | "sender_name" | "text" | "subject_name">, ctx: NoticeContext): string {
  const actor = who(m.sender, m.sender_name, ctx, true);
  const subject = who(m.text, m.subject_name, ctx, false);
  const mine = m.sender === ctx.me;
  const peer = ctx.peerName && ctx.peerName.trim() ? ctx.peerName : "them";
  const isGroup = ctx.kind === "group";
  switch (m.system) {
    case "member_added":
      return `${actor} added ${subject}.`;
    case "member_removed":
      return `${actor} removed ${subject}.`;
    case "member_left":
      return `${actor} left.`;
    case "removed":
      return mine ? "You were removed from this conversation." : `${actor} removed you.`;
    case "device_added":
      return mine ? "You added a new device." : `${actor} added a new device.`;
    case "device_removed":
      return mine ? "You removed a device." : `${actor} removed a device.`;
    case "timer_changed": {
      const secs = Number(m.text) || 0;
      if (secs <= 0) return `${actor} turned off disappearing messages.`;
      return `${actor} set messages to disappear after ${timerWords(secs)}.`;
    }
    case "call_missed":
    case "call_missed_video": {
      const what = m.system === "call_missed_video" ? "video call" : "call";
      if (mine) return isGroup ? `Nobody answered your ${what}.` : `${capitalise(peer)} missed your ${what}.`;
      return `You missed a ${what} from ${actor}.`;
    }
    case "call_ended":
    case "call_ended_video": {
      const what = m.system === "call_ended_video" ? "video call" : "call";
      const length = durationWords(Number(m.text) || 0);
      if (isGroup) return `${actor} started a ${what}. It lasted ${length}.`;
      return mine ? `You called ${peer}. The ${what} lasted ${length}.` : `${actor} called you. The ${what} lasted ${length}.`;
    }
    case "call_unanswered":
    case "call_unanswered_video": {
      const what = m.system === "call_unanswered_video" ? "video call" : "call";
      if (isGroup) return mine ? `You started a ${what}. Nobody answered.` : `${actor} started a ${what}. Nobody answered.`;
      return mine ? `You called ${peer}. There was no answer.` : `${actor} called. There was no answer.`;
    }
    case "call_failed":
      return "The call could not connect.";
    case "call_failed_video":
      return "The video call could not connect.";
    default:
      return "Something changed in this conversation.";
  }
}

function capitalise(s: string): string {
  return s.charAt(0).toUpperCase() + s.slice(1);
}
