// The signed-in layout. On a phone: Chats or Family with the floating
// capsule bar, or one conversation or settings page alone. Wide: the list
// (with the bar at its foot) on the left and the conversation on the right.
import { useEffect, useRef, useState } from "react";
import { parseInvite, type ParsedInvite } from "../lib/invite";
import { avatarColor } from "../lib/avatarColors";
import { FamilyTab, JoinSheet } from "../screens/Family";
import { navigate, parseRoute, usePath } from "../router";
import { setState, useApp } from "../state/store";
import { ConversationList, StartSheets, type StartDialog } from "../screens/ConversationList";
import { Chat } from "../screens/Chat";
import { Settings } from "../screens/Settings";
import { Icon } from "../ui/Icon";

export function Shell() {
  const path = usePath();
  const route = parseRoute(path);
  const openConv = route.name === "chat" ? route.convId : null;
  const convCount = useApp((s) => s.convOrder.length);
  const me = useApp((s) => s.account?.user_id ?? "");
  // Order of first sight starts with this person.
  if (me) avatarColor(me);

  useEffect(() => {
    setState({ openConv });
  }, [openConv]);

  // Which list the left side shows; remembered while a chat is open.
  const tab = useRef<"chats" | "family">("chats");
  if (route.name === "family") tab.current = "family";
  else if (route.name === "list") tab.current = "chats";

  const [dialog, setDialog] = useState<StartDialog>(null);

  // An invitation link opened while signed in: join without signing up.
  const [joining, setJoining] = useState<ParsedInvite | null>(null);
  useEffect(() => {
    if (location.pathname.startsWith("/i/")) {
      setJoining(parseInvite(location.href));
      history.replaceState(null, "", "/");
    }
  }, []);

  const showMain = route.name === "chat" || route.name === "settings";
  return (
    <div className={`app${showMain ? " show-main" : ""}`}>
      <div className="pane-list">
        <nav className="pane-list-body" aria-label="Conversations">
          {tab.current === "family" ? <FamilyTab onStart={setDialog} /> : <ConversationList activeId={openConv} onStart={setDialog} />}
        </nav>
        <TabBar tab={tab.current} onCompose={() => setDialog("menu")} />
      </div>
      <main className="pane-main">
        {route.name === "chat" && <Chat key={route.convId} convId={route.convId} />}
        {route.name === "settings" && <Settings section={route.section} />}
        {(route.name === "list" || route.name === "family") && (
          <div className="empty wide-only">
            <p className="empty-title">{convCount ? "Choose a conversation." : "Invite someone to start talking."}</p>
          </div>
        )}
      </main>
      <StartSheets dialog={dialog} setDialog={setDialog} />
      {joining && <JoinSheet invite={joining} onClose={() => setJoining(null)} />}
    </div>
  );
}

/** The one solid clay capsule: Chats, Family and the new-message pencil. */
function TabBar({ tab, onCompose }: { tab: "chats" | "family"; onCompose: () => void }) {
  return (
    <div className="tabbar-wrap">
      <div className="tabbar" role="group" aria-label="Sections">
        <button className={`tab${tab === "chats" ? " on" : ""}`} aria-current={tab === "chats" ? "page" : undefined} aria-label="Chats" onClick={() => navigate("/")}>
          <Icon name="chat" size={22} />
          {tab === "chats" && <span aria-hidden="true">Chats</span>}
        </button>
        <button className={`tab${tab === "family" ? " on" : ""}`} aria-current={tab === "family" ? "page" : undefined} aria-label="Family" onClick={() => navigate("/family")}>
          <Icon name="users" size={22} />
          {tab === "family" && <span aria-hidden="true">Family</span>}
        </button>
        <button className="tab" aria-label="Start a conversation, a group or an invitation" aria-haspopup="dialog" onClick={onCompose}>
          <Icon name="compose" size={22} />
        </button>
      </div>
    </div>
  );
}
