// A small in-memory mirror of what the engine knows, refreshed from engine
// events. Components read it with useApp(selector).
import { useSyncExternalStore } from "react";
import type { EngineClient } from "../core/client";
import type { Account, CallView, ConnectionStatus, Conversation, EngineEvent, Message } from "../core/types";
import { upsertMessage } from "../lib/grouping";
import type { PendingJoin } from "../app/join";

export type Phase = "loading" | "other_tab" | "fatal" | "onboarding" | "app" | "signed_out";

export interface Notice {
  id: number;
  text: string;
  tone: "info" | "warn" | "bad";
  convId?: string;
}

export interface MessagesSlice {
  list: Message[];
  more: boolean;
  loading: boolean;
}

export interface AppState {
  phase: Phase;
  fatal: { code: string; message: string } | null;
  account: Account | null;
  version: string;
  status: ConnectionStatus;
  convs: Map<string, Conversation>;
  convOrder: string[];
  convsLoaded: boolean;
  messages: Map<string, MessagesSlice>;
  /** conv id -> user id -> time the indicator expires. */
  typing: Map<string, Map<string, number>>;
  calls: Map<string, CallView>;
  notices: Notice[];
  /** Bumped when a person's devices change, so device lists reload. */
  devicesVersion: number;
  /** Bumped when contacts change. */
  contactsVersion: number;
  /** Bumped after a message backup ran or its switch changed, so the
   *  backup screen and its settings row read `archive.status` again. */
  backupVersion: number;
  /** The conversation on screen, for read marking and notifications. */
  openConv: string | null;
  /** A family group this person asked to join, not arrived yet. */
  pendingJoin: PendingJoin | null;
}

type Listener = () => void;

let state: AppState = {
  phase: "loading",
  fatal: null,
  account: null,
  version: "",
  status: { state: "starting", retryAt: null, reconnects: 0 },
  convs: new Map(),
  convOrder: [],
  convsLoaded: false,
  messages: new Map(),
  typing: new Map(),
  calls: new Map(),
  notices: [],
  devicesVersion: 0,
  contactsVersion: 0,
  backupVersion: 0,
  openConv: null,
  pendingJoin: null,
};
const listeners = new Set<Listener>();

export function getState(): AppState {
  return state;
}

export function setState(patch: Partial<AppState> | ((s: AppState) => Partial<AppState>)) {
  const p = typeof patch === "function" ? patch(state) : patch;
  state = { ...state, ...p };
  for (const l of listeners) l();
}

function subscribe(l: Listener): () => void {
  listeners.add(l);
  return () => listeners.delete(l);
}

export function useApp<T>(sel: (s: AppState) => T): T {
  return useSyncExternalStore(
    subscribe,
    () => sel(state),
    () => sel(state),
  );
}

let noticeId = 1;
export function notify(text: string, tone: Notice["tone"] = "info", convId?: string, ttlMs = 6000) {
  const id = noticeId++;
  setState((s) => ({ notices: [...s.notices, { id, text, tone, convId }] }));
  if (ttlMs > 0) setTimeout(() => dismissNotice(id), ttlMs);
}

export function dismissNotice(id: number) {
  setState((s) => ({ notices: s.notices.filter((n) => n.id !== id) }));
}

function sortOrder(convs: Map<string, Conversation>): string[] {
  return [...convs.values()].sort((a, b) => b.last_ts - a.last_ts).map((c) => c.id);
}

/** Handlers the rest of the app hooks into (calls, notifications). */
export interface StoreHooks {
  onIncomingMessage?: (m: Message, conv: Conversation | undefined) => void;
  onCallEvent?: (call: CallView, incoming: boolean) => void;
  onSignedOut?: () => void;
  /** After the conversation list changed (a group may have arrived). */
  onConvsChanged?: () => void;
}

export class AppStore {
  hooks: StoreHooks = {};
  private convRefresh = new Set<string>();
  private refreshScheduled = false;

  constructor(readonly engine: EngineClient) {
    engine.onStatus((status) => setState({ status }));
    engine.onEvents((events) => this.handle(events));
  }

  async loadConversations() {
    const list = await this.engine.call<Conversation[]>("conv.list");
    const convs = new Map(list.map((c) => [c.id, c]));
    setState({ convs, convOrder: sortOrder(convs), convsLoaded: true });
    this.hooks.onConvsChanged?.();
  }

  async loadCalls() {
    const list = await this.engine.call<CallView[]>("call.list");
    setState({ calls: new Map(list.map((c) => [c.call_id, c])) });
    return list;
  }

  async refreshConv(convId: string) {
    const c = await this.engine.call<Conversation | null>("conv.get", { conv_id: convId });
    setState((s) => {
      const convs = new Map(s.convs);
      if (c) convs.set(c.id, c);
      else convs.delete(convId);
      return { convs, convOrder: sortOrder(convs) };
    });
    this.hooks.onConvsChanged?.();
    return c;
  }

  async openMessages(convId: string) {
    const existing = state.messages.get(convId);
    if (existing && existing.list.length) return;
    this.patchMessages(convId, { list: existing?.list ?? [], more: false, loading: true });
    const res = await this.engine.call<{ messages: Message[]; more: boolean }>("msg.list", { conv_id: convId, limit: 60 });
    this.patchMessages(convId, { list: res.messages, more: res.more, loading: false });
  }

  async loadEarlier(convId: string) {
    const cur = state.messages.get(convId);
    if (!cur || !cur.more || cur.loading || !cur.list.length) return;
    this.patchMessages(convId, { ...cur, loading: true });
    const res = await this.engine.call<{ messages: Message[]; more: boolean }>("msg.list", {
      conv_id: convId,
      before_ts: cur.list[0].ts,
      limit: 60,
    });
    const now = state.messages.get(convId) ?? cur;
    const ids = new Set(now.list.map((m) => m.id));
    this.patchMessages(convId, { list: [...res.messages.filter((m) => !ids.has(m.id)), ...now.list], more: res.more, loading: false });
  }

  private patchMessages(convId: string, slice: MessagesSlice) {
    setState((s) => {
      const messages = new Map(s.messages);
      messages.set(convId, slice);
      return { messages };
    });
  }

  private scheduleConvRefresh(convId: string) {
    this.convRefresh.add(convId);
    if (this.refreshScheduled) return;
    this.refreshScheduled = true;
    queueMicrotask(async () => {
      this.refreshScheduled = false;
      const ids = [...this.convRefresh];
      this.convRefresh.clear();
      for (const id of ids) await this.refreshConv(id).catch(() => undefined);
    });
  }

  private async refreshMessage(convId: string, id: string, added: boolean) {
    const loaded = state.messages.get(convId);
    const m = await this.engine.call<Message | null>("msg.get", { conv_id: convId, id }).catch(() => null);
    if (!m) return;
    if (loaded) {
      const cur = state.messages.get(convId) ?? loaded;
      this.patchMessages(convId, { ...cur, list: upsertMessage(cur.list, m) });
    }
    if (added && !m.mine && m.kind === "text") this.hooks.onIncomingMessage?.(m, state.convs.get(convId));
  }

  private removeMessage(convId: string, id: string) {
    const cur = state.messages.get(convId);
    if (!cur) return;
    this.patchMessages(convId, { ...cur, list: cur.list.filter((m) => m.id !== id) });
  }

  private handle(events: EngineEvent[]) {
    for (const e of events) {
      switch (e.t) {
        case "conv_updated":
          this.scheduleConvRefresh(e.conv_id);
          break;
        case "conv_removed":
          setState((s) => {
            const convs = new Map(s.convs);
            convs.delete(e.conv_id);
            const messages = new Map(s.messages);
            messages.delete(e.conv_id);
            return { convs, messages, convOrder: sortOrder(convs) };
          });
          break;
        case "msg_added":
          void this.refreshMessage(e.conv_id, e.id, true);
          this.scheduleConvRefresh(e.conv_id);
          this.clearTyping(e.conv_id);
          break;
        case "msg_updated":
          void this.refreshMessage(e.conv_id, e.id, false);
          break;
        case "msg_removed":
          this.removeMessage(e.conv_id, e.id);
          this.scheduleConvRefresh(e.conv_id);
          break;
        case "typing":
          this.setTyping(e.conv_id, e.user_id, e.on);
          break;
        case "call_incoming":
        case "call_updated": {
          const call = e.call;
          setState((s) => {
            const calls = new Map(s.calls);
            const prev = calls.get(call.call_id);
            // Keep connection details from call.start/accept; events never carry them.
            calls.set(call.call_id, prev ? { ...prev, ...call, url: prev.url, token: prev.token, room: prev.room, identity: prev.identity } : call);
            return { calls };
          });
          this.hooks.onCallEvent?.(state.calls.get(call.call_id)!, e.t === "call_incoming");
          break;
        }
        case "identity_changed":
          notify(`${e.username}'s safety number changed. Check it with them before you trust new messages.`, "bad", undefined, 0);
          break;
        case "security_notice":
          if (e.code === "untrusted") notify(`Something in this conversation failed a security check and was refused. ${e.detail}`, "bad", e.conv_id, 0);
          break;
        case "contact_updated":
          setState((s) => ({ contactsVersion: s.contactsVersion + 1 }));
          void this.loadConversations().catch(() => undefined);
          break;
        case "devices_changed":
          setState((s) => ({ devicesVersion: s.devicesVersion + 1 }));
          break;
        case "signed_out":
          setState({ phase: "signed_out" });
          this.hooks.onSignedOut?.();
          break;
        case "storage_failed":
          setState({ phase: "fatal", fatal: { code: "storage", message: e.message } });
          break;
        case "undecryptable":
          break;
      }
    }
  }

  private setTyping(convId: string, userId: string, on: boolean) {
    setState((s) => {
      const typing = new Map(s.typing);
      const per = new Map(typing.get(convId) ?? []);
      if (on) per.set(userId, Date.now() + 8000);
      else per.delete(userId);
      typing.set(convId, per);
      return { typing };
    });
    if (on) setTimeout(() => this.expireTyping(), 8100);
  }

  private clearTyping(convId: string) {
    if (!state.typing.get(convId)?.size) return;
    setState((s) => {
      const typing = new Map(s.typing);
      typing.delete(convId);
      return { typing };
    });
  }

  private expireTyping() {
    const now = Date.now();
    let changed = false;
    const typing = new Map(state.typing);
    for (const [conv, per] of typing) {
      const next = new Map([...per].filter(([, until]) => until > now));
      if (next.size !== per.size) {
        typing.set(conv, next);
        changed = true;
      }
    }
    if (changed) setState({ typing });
  }
}
