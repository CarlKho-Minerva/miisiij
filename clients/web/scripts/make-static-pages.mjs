// Writes the two static pages the App Store listing links to, as real
// files in public/ (so the build serves them at /privacy/ and /support/):
//   public/privacy/index.html  from the repository's PRIVACY.md
//   public/support/index.html
// Plain HTML with the design tokens and no script. Runs before every build.
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";

const ROOT = new URL("../../../", import.meta.url);
const PUBLIC = new URL("../public/", import.meta.url);

const esc = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

function inline(text) {
  let s = esc(text);
  s = s.replace(/`([^`]+)`/g, "<code>$1</code>");
  s = s.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
  s = s.replace(/(^|[\s(])\*([^*\s][^*]*)\*/g, "$1<em>$2</em>");
  s = s.replace(/\[([^\]]+)\]\((https?:\/\/[^)\s]+|mailto:[^)\s]+)\)/g, '<a href="$2">$1</a>');
  return s;
}

/** Enough Markdown for PRIVACY.md: headings, paragraphs, lists, emphasis, links. */
export function markdownToHtml(md) {
  const out = [];
  let para = [];
  let list = null;
  const flushPara = () => {
    if (para.length) out.push(`<p>${inline(para.join(" "))}</p>`);
    para = [];
  };
  const flushList = () => {
    if (list) out.push(`<${list.tag}>${list.items.map((i) => `<li>${inline(i)}</li>`).join("")}</${list.tag}>`);
    list = null;
  };
  for (const raw of md.split("\n")) {
    const line = raw.replace(/\s+$/, "");
    const h = line.match(/^(#{1,4})\s+(.*)$/);
    const bullet = line.match(/^\s*[-*]\s+(.*)$/);
    const numbered = line.match(/^\s*\d+\.\s+(.*)$/);
    if (!line.trim()) {
      flushPara();
      flushList();
    } else if (h) {
      flushPara();
      flushList();
      out.push(`<h${h[1].length}>${inline(h[2])}</h${h[1].length}>`);
    } else if (bullet || numbered) {
      flushPara();
      const tag = bullet ? "ul" : "ol";
      if (!list || list.tag !== tag) {
        flushList();
        list = { tag, items: [] };
      }
      list.items.push((bullet ?? numbered)[1]);
    } else if (list && /^\s+/.test(raw)) {
      list.items[list.items.length - 1] += " " + line.trim();
    } else {
      flushList();
      para.push(line.trim());
    }
  }
  flushPara();
  flushList();
  return out.join("\n");
}

function page(title, body) {
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<meta name="referrer" content="no-referrer">
<title>${esc(title)} · miisiij</title>
<link rel="icon" href="/icon.svg" type="image/svg+xml">
<style>
:root{--page:#FBF8F3;--surface:#F1EBE2;--ink:#26201C;--ink2:#6B6058;--hairline:#E7DFD3;--link:#A85A40;color-scheme:light}
@media (prefers-color-scheme:dark){:root{--page:#171411;--surface:#221D19;--ink:#F5EFE7;--ink2:#B3A89C;--hairline:#2E2823;--link:#C9785C;color-scheme:dark}}
*{box-sizing:border-box}
body{margin:0;background:var(--page);color:var(--ink);font:17px/1.55 -apple-system,BlinkMacSystemFont,"SF Pro Text","Segoe UI",Roboto,system-ui,sans-serif;-webkit-text-size-adjust:100%}
main{max-width:680px;margin:0 auto;padding:28px 20px 72px}
.mark{display:inline-flex;align-items:center;gap:10px;font-weight:500;font-size:22px;letter-spacing:-0.02em;text-decoration:none;color:var(--ink)}
.mark svg{width:30px;height:30px;border-radius:8px}
h1{font-size:40px;font-weight:500;letter-spacing:-0.03em;line-height:1.05;margin:36px 0 12px}
h2{font-size:22px;font-weight:600;letter-spacing:-0.015em;line-height:1.2;margin:40px 0 8px}
h3{font-size:17px;font-weight:600;margin:24px 0 6px}
p,li{color:var(--ink)}
ul,ol{padding-left:22px}
li{margin:6px 0}
a{color:var(--link)}
code{font:15px ui-monospace,"SF Mono",Menlo,monospace;background:var(--surface);border-radius:6px;padding:1px 5px}
.lead{color:var(--ink2);font-size:19px;line-height:1.45}
footer{margin-top:56px;padding-top:16px;border-top:1px solid var(--hairline);color:var(--ink2);font-size:15px}
</style>
</head>
<body>
<main>
<a class="mark" href="/"><svg viewBox="0 0 1024 1024" aria-hidden="true"><rect width="1024" height="1024" fill="#A85A40"/><g fill="#FBF8F3"><circle cx="389.6" cy="286.4" r="81.6"/><rect x="308" y="416" width="163.2" height="403.2" rx="81.6"/><circle cx="634.4" cy="347.6" r="81.6"/><rect x="552.8" y="477.2" width="163.2" height="342" rx="81.6"/></g></svg>miisiij</a>
${body}
<footer><a href="/privacy/">Privacy</a> · <a href="/support/">Support</a></footer>
</main>
</body>
</html>
`;
}

// In a build that has only clients/web (the server's Docker image), there
// is no PRIVACY.md: keep the page generated from it last time, which is
// checked in under public/privacy/.
let privacy = null;
try {
  privacy = markdownToHtml(readFileSync(new URL("PRIVACY.md", ROOT), "utf8"));
} catch {
  if (!existsSync(new URL("privacy/index.html", PUBLIC))) {
    console.error("PRIVACY.md is missing and there is no generated privacy page to keep.");
    process.exit(1);
  }
  console.log("PRIVACY.md is not here; keeping public/privacy/index.html as generated before.");
}

const support = `<h1>Support</h1>
<p class="lead">Miisiij is a private messenger for families.</p>
<h2>How to join</h2>
<p>You need an invitation from someone who already uses Miisiij. On their iPhone, they can open the Family tab and choose "Show the family code", or tap the new-message button and choose "Invite someone".</p>
<p>Install Miisiij and open it. If someone shows you a code on their screen, tap "Scan a code". If they sent you a link, tap "Paste an invitation link".</p>
<p>Choose a username and a name. You're now connected to the person who invited you.</p>
<h2>How to delete your account</h2>
<p>Open Settings and choose "Delete my account". In a browser, you'll find it under "Sign out or delete account".</p>
<p>Once you confirm, Miisiij deletes your account from the server and signs you out of all your devices. You can't undo this.</p>
<p>If you only want to remove one device, sign out on that device or remove it under "Linked devices" in Settings on another device.</p>
<h2>How to block or report someone</h2>
<p>Open the conversation, tap the person's name at the top and choose "Block and report".</p>
<p>Someone you've blocked can't message or call you. They aren't told you've blocked them. If you report someone, we receive an email with their username.</p>
<h2>If calls do not connect</h2>
<p>Check that you're both online. If the connection drops, Miisiij keeps the call open for a while.</p>
<p>Make sure Miisiij has permission to use your microphone and, for video calls, your camera. On a phone, look in the system settings for Miisiij. In a browser, look in the site settings next to the address.</p>
<p>Try another network. Some office, school and hotel networks block calls. Miisiij tries a slower route when this happens, but a few networks block that too.</p>
<p>Check that you're both using the latest version of the app.</p>
<p>After a call, open "Diagnostics" in Settings for a technical record you can share with us. It never contains what was said, names or contacts.</p>
<h2>Contact</h2>
<p>Questions: <a href="mailto:carl@themildlyusefulcompany.com">carl@themildlyusefulcompany.com</a></p>`;

for (const [dir, title, body] of [
  ["privacy", "Privacy", privacy],
  ["support", "Support", support],
]) {
  if (body === null) continue;
  mkdirSync(new URL(`${dir}/`, PUBLIC), { recursive: true });
  writeFileSync(new URL(`${dir}/index.html`, PUBLIC), page(title, body));
}
console.log(`wrote public/support/index.html${privacy !== null ? " and public/privacy/index.html" : ""}`);
