// Hand-drawn line icons. Each is decorative; the button around it carries
// the accessible label.

const paths: Record<string, string> = {
  back: "M15 5l-7 7 7 7",
  close: "M6 6l12 12M18 6L6 18",
  send: "M4 12l16-8-6 16-2.5-6.5z M11.5 13.5L20 4",
  attach: "M20 11.5l-8 8a5 5 0 01-7-7l8.5-8.5a3.3 3.3 0 014.7 4.7L9.7 17.2a1.7 1.7 0 01-2.4-2.4L15 7.1",
  mic: "M12 3a3 3 0 013 3v6a3 3 0 01-6 0V6a3 3 0 013-3z M5 11a7 7 0 0014 0 M12 18v3",
  micOff: "M9 6a3 3 0 016 0v5 M15 12.6A3 3 0 019 12V9 M5 11a7 7 0 0011.6 5.3 M19 11a7 7 0 01-.6 2.8 M12 18v3 M3 3l18 18",
  phone: "M5 4h4l2 5-2.5 1.5a11 11 0 005 5L15 13l5 2v4a2 2 0 01-2 2A16 16 0 013 6a2 2 0 012-2z",
  hangup: "M3 14.5c5-5 13-5 18 0l-2 3-4-1.5v-3a10 10 0 00-6 0v3L5 17.5z",
  video: "M3 7h12a1 1 0 011 1v8a1 1 0 01-1 1H3a1 1 0 01-1-1V8a1 1 0 011-1z M16 10.5l6-3.5v10l-6-3.5",
  videoOff: "M16 10.5l6-3.5v10l-6-3.5 M10 7h5a1 1 0 011 1v5 M16 16a1 1 0 01-1 1H3a1 1 0 01-1-1V8a1 1 0 011-1h1 M2 2l20 20",
  more: "M4.5 12a1.5 1.5 0 103 0 1.5 1.5 0 00-3 0z M10.5 12a1.5 1.5 0 103 0 1.5 1.5 0 00-3 0z M16.5 12a1.5 1.5 0 103 0 1.5 1.5 0 00-3 0z",
  search: "M11 4a7 7 0 110 14 7 7 0 010-14z M16 16l5 5",
  plus: "M12 5v14M5 12h14",
  settings:
    "M12 9a3 3 0 110 6 3 3 0 010-6z M19.4 15a1.7 1.7 0 00.3 1.8l.1.1a2 2 0 11-2.8 2.8l-.1-.1a1.7 1.7 0 00-1.8-.3 1.7 1.7 0 00-1 1.5V21a2 2 0 01-4 0v-.1a1.7 1.7 0 00-1.1-1.5 1.7 1.7 0 00-1.8.3l-.1.1a2 2 0 11-2.8-2.8l.1-.1a1.7 1.7 0 00.3-1.8 1.7 1.7 0 00-1.5-1H3a2 2 0 010-4h.1a1.7 1.7 0 001.5-1.1 1.7 1.7 0 00-.3-1.8l-.1-.1a2 2 0 112.8-2.8l.1.1a1.7 1.7 0 001.8.3H9a1.7 1.7 0 001-1.5V3a2 2 0 014 0v.1a1.7 1.7 0 001 1.5 1.7 1.7 0 001.8-.3l.1-.1a2 2 0 112.8 2.8l-.1.1a1.7 1.7 0 00-.3 1.8V9a1.7 1.7 0 001.5 1H21a2 2 0 010 4h-.1a1.7 1.7 0 00-1.5 1z",
  lock: "M6 11h12v9H6z M8.5 11V8a3.5 3.5 0 017 0v3",
  unlock: "M6 11h12v9H6z M8.5 11V8a3.5 3.5 0 016.8-1.2",
  screen: "M3 5h18v11H3z M8 20h8 M12 16v4",
  speaker: "M4 9h4l5-4v14l-5-4H4z M16 9a4 4 0 010 6 M18.5 6.5a8 8 0 010 11",
  check: "M5 12.5l4.5 4.5L19 7.5",
  checks: "M2 12.5l4.5 4.5L16 7.5 M10 16l1 1L20.5 7.5",
  clock: "M12 3a9 9 0 110 18 9 9 0 010-18z M12 7v5l3 2",
  alert: "M12 3l10 18H2z M12 10v4 M12 17.5v.01",
  reply: "M10 8L4 13l6 5 M4 13h10a6 6 0 016 6",
  smile: "M12 3a9 9 0 110 18 9 9 0 010-18z M8.5 14a4.5 4.5 0 007 0 M9 9.5v.01 M15 9.5v.01",
  edit: "M4 20h4L19 9l-4-4L4 16z M13.5 6.5l4 4",
  trash: "M4 7h16 M9 7V4h6v3 M6 7l1 13h10l1-13",
  download: "M12 4v11 M7 10l5 5 5-5 M5 20h14",
  archive: "M3 5h18v4H3z M5 9v10h14V9 M10 13h4",
  play: "M8 5l11 7-11 7z",
  pause: "M7 5h3v14H7z M14 5h3v14h-3z",
  flip: "M4 8h11l-3-3 M20 16H9l3 3 M15 8a5 5 0 014 5 M9 16a5 5 0 01-4-5",
  file: "M6 3h8l4 4v14H6z M14 3v4h4",
  user: "M12 4a4 4 0 110 8 4 4 0 010-8z M4 21a8 8 0 0116 0",
  users: "M9 5a3.5 3.5 0 110 7 3.5 3.5 0 010-7z M2.5 20a6.5 6.5 0 0113 0 M16 5.5a3.5 3.5 0 010 6.5 M18 14.5a6.5 6.5 0 013.5 5.5",
  link: "M10 14a4 4 0 005.7 0l3-3a4 4 0 00-5.7-5.7l-1 1 M14 10a4 4 0 00-5.7 0l-3 3a4 4 0 005.7 5.7l1-1",
  share: "M12 3v12 M7 8l5-5 5 5 M5 12v8h14v-8",
  copy: "M8 8h12v12H8z M4 16V4h12",
  qr: "M4 4h6v6H4z M14 4h6v6h-6z M4 14h6v6H4z M14 14h2v2h-2z M18 18h2v2h-2z M14 18h2 M18 14h2",
  bell: "M6 16V11a6 6 0 0112 0v5l2 2H4z M10 21h4",
  bellOff: "M6 16V11a6 6 0 019.5-4.9 M18 11v5l2 2H8 M10 21h4 M3 3l18 18",
  shield: "M12 3l8 3v6c0 5-3.5 8-8 9-4.5-1-8-4-8-9V6z M8.5 12l2.5 2.5 4.5-5",
  info: "M12 3a9 9 0 110 18 9 9 0 010-18z M12 11v6 M12 7.5v.01",
  timer: "M12 5a8 8 0 110 16 8 8 0 010-16z M12 9v4l2.5 1.5 M9 2h6",
  waveform: "M3 12h2 M7 8v8 M11 4v16 M15 7v10 M19 10v4",
  camera: "M4 7h3l2-3h6l2 3h3v12H4z M12 10a3 3 0 110 6 3 3 0 010-6z",
  chevron: "M9 6l6 6-6 6",
  down: "M6 9l6 6 6-6",
  chat: "M5 5h14a2 2 0 012 2v8a2 2 0 01-2 2h-8l-4.5 3.5V17H5a2 2 0 01-2-2V7a2 2 0 012-2z",
  compose: "M12 4H6a2 2 0 00-2 2v12a2 2 0 002 2h12a2 2 0 002-2v-6 M17.5 3.5a2.1 2.1 0 013 3L12 15l-4 1 1-4z",
  scan: "M4 8V5a1 1 0 011-1h3 M16 4h3a1 1 0 011 1v3 M20 16v3a1 1 0 01-1 1h-3 M8 20H5a1 1 0 01-1-1v-3 M8 8h3v3H8z M13 8h3v3h-3z M8 13h3v3H8z M13 13h1.5v1.5H13z M15.5 15.5H16V16h-.5z",
  checkCircle: "M12 3a9 9 0 110 18 9 9 0 010-18z M8 12.5l2.7 2.7L16 9.8",
  sparkle: "M12 3l1.8 5.2L19 10l-5.2 1.8L12 17l-1.8-5.2L5 10l5.2-1.8z M19 16l.8 2.2L22 19l-2.2.8L19 22l-.8-2.2L16 19l2.2-.8z",
};

export type IconName = keyof typeof paths;

export function Icon({ name, size = 24, className }: { name: IconName; size?: number; className?: string }) {
  return (
    <svg
      viewBox="0 0 24 24"
      width={size}
      height={size}
      fill="none"
      stroke="currentColor"
      strokeWidth={1.8}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
      className={className}
    >
      <path d={paths[name]} />
    </svg>
  );
}
