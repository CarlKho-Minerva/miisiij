# Miisiij look: the values

DESIGN.md describes the idea; this page holds the values, and it wins over
anything else. There are two looks:

1. **Every app screen is flat.** A single-colour page, dark type at large
   sizes, pill chips, round outlined buttons, hairline dividers, solid
   colour accents.
2. **Call screens are dark and minimal** (voice, video, incoming, and the
   floating call tile), whatever the phone's appearance.

## Guardrails

- No blur, no materials, no glass effect, no gradients, no glow, no drop
  shadows on app screens. Layers are separated by contrast or a hairline.
- The page colour is one token, so a warm page and pure white are a
  one-line change.
- One screen, one idea: big title, the list or the conversation, nothing
  decorative.
- Colour appears only where this page says it does.
- The app follows the system appearance; dark is the same flat design on a
  dark page.

## Palettes

The iPhone code holds three palettes behind one constant (`Theme.palette`).
Clay is the default; the other two stay behind the switch. Nothing outside
the design layer may branch on the palette.

### Clay (the default)

A muted, earthy palette: terracotta, warm plaster, linen, wood, sage, iron.
Nothing saturated.

| Token | Light | Dark |
|---|---|---|
| Page (one token; pure white `#FFFFFF` is the alternative) | `#FBF8F3` | `#171411` |
| Surface (grouped blocks, composer field) | `#F1EBE2` | `#221D19` |
| Hairline: divider, outline | `#E7DFD3`, `#D8CEC0` | `#2E2823`, `#3A322C` |
| Text: primary, secondary, tertiary | `#26201C`, `#6B6058`, `#766C63` | `#F5EFE7`, `#B3A89C`, `#8F857A` |
| Selected filter chip, unread badge | clay `#A85A40`, white label | `#C9785C`, label `#1B1512` |
| Floating tab bar | fill `#A85A40`; selected pill `#FBF8F3` with clay icon and label; other icons `#FBF8F3` | fill `#8C4A35`; selected pill `#F5EFE7` |
| Incoming bubble | sand `#EFE6DA`, text `#26201C` | `#2B241E`, text `#F5EFE7` |
| Outgoing bubble | white with a 1 pt `#E7DFD3` outline | `#221D19` with a 1 pt `#3A322C` outline |
| Composer plus, camera and microphone pill, send; a switch that is on | sage `#66775A`, white symbols | `#8FA07F`, symbols `#1B1512` |
| Primary button | `#26201C` pill, label `#FBF8F3` | `#F5EFE7` pill, label `#1B1512` |
| Destructive; End and Decline on calls; Accept | `#B3392F`; `#C2473A`; `#5E7F4F` | `#D9604F`; `#C2473A`; `#5E7F4F` |
| Call screens and the floating voice tile | background `#171411`, control fill `#2B241E`, secondary text `#B3A89C` | the same |

Avatars in this palette, in order of first sight: `#B5654A` terracotta,
`#6C8296` dusty blue, `#7D8B6A` sage, `#B87A78` clay rose, `#B0823A` ochre,
`#7D5A66` mulberry, `#5F8A85` verdigris, `#9A4F3F` brick, `#7A7A45` olive,
`#6E7480` slate, `#8C5A3C` sienna, `#5E7352` moss.

### Colour and black-and-white (behind the switch)

| Token | Colour, light / dark | Black and white, light / dark |
|---|---|---|
| Page | `#FFFFFF` / `#000000` | same |
| Surface (grouped rows, fields) | `#F4F4F5` / `#141416` | same |
| Hairline: divider, outline | `#E5E5E7`, `#D4D4D8` / `#27272A`, `#2C2C2E` | same |
| Text: primary, secondary, tertiary | `#000000`, `#52525B`, `#71717A` / `#FFFFFF`, `#A1A1AA`, `#8A8A93` | same |
| Selected filter chip | fill `#1E9653`, white label / fill `#22B55E`, black label | fill `#0A0A0A`, white label / fill `#FFFFFF`, black label |
| Unselected filter chip | page fill, 1 pt outline, primary text | same |
| Floating tab bar | fill `#7A4EE0`; selected pill white with `#7A4EE0` icon and label; other icons white | fill `#0A0A0A` (dark: `#1C1C1E` with a 1 pt `#2C2C2E` outline); selected pill white with black icon and label; other icons white at 65% |
| Incoming bubble | `#EBE8FD`, black text / `#241F3D`, white text | `#F2F2F4`, black text / `#1C1C1E`, white text |
| Outgoing bubble | white with a 1 pt `#E5E5E7` outline, black text / `#1C1C1E` with a 1 pt `#2C2C2E` outline, white text | `#0A0A0A`, white text / `#FFFFFF`, black text |
| Unread badge | `#DC2626`, white numeral / `#EF4444` | `#158542`, white numeral / `#22B55E`, black numeral |
| Composer plus button | `#1E9653`, white plus / `#22B55E`, black plus | `#0A0A0A`, white plus / `#FFFFFF`, black plus |
| Composer camera and microphone pill, send button | `#1E9653` / `#22B55E` | `#158542` / `#22B55E` |
| Composer field | `#F2F2F4` / `#1C1C1E` | same |
| Primary button (Continue, Show the family code) | black pill, white label / white pill, black label | same |
| Destructive | `#DC2626` / `#EF4444` | same |
| Switch that is on, "connected" marks | `#1E9653` / `#22B55E` | `#158542` / `#22B55E` |

Avatars in these two palettes, in order of first sight:
`#D95F2B` terracotta, `#2F66D0` cobalt, `#1E9653` green, `#D63F7A` rose,
`#B87A14` ochre, `#7A4EE0` violet, `#167E8A` teal, `#C93B3B` crimson,
`#5B7A32` olive, `#5755B8` indigo, `#8C5A3C` sienna, `#8E3A59` plum.

## Type (SF Pro, the system font)

| Role | Size | Weight | Tracking | Line height |
|---|---|---|---|---|
| Screen title ("Chats", "Family", onboarding questions) | 40 | medium | -1.2 | 42 |
| Header name | 17 | semibold | -0.3 | 21 |
| List name | 17 | semibold | -0.2 | 22 |
| List preview | 15 | regular | -0.1 | 20 |
| Message text | 17 | regular | -0.1 | 23 |
| Timestamp | 12 | medium | 0 | 16 |
| Sender label | 13 | medium | 0 | 16 |
| Filter chip | 15 | medium | -0.1 | 18 |
| Tab label | 14 | semibold | -0.1 | 17 |
| Button label | 16 | semibold | -0.2 | 20 |

All of it scales with Dynamic Type. The large, tight, medium-weight title
is the signature of the look.

## Measurements

- Avatars: 48 in the chat list (a group shows three overlapping 24 pt
  circles with a 1.5 pt page-coloured stroke), 40 in the chat header, 32
  beside the last bubble of someone's run in a group.
- List row: at least 72 high, padding 12 by 16, a 0.5 pt divider inset 76
  from the leading edge and 16 from the trailing edge. No card around the
  list.
- Filter chip: 36 high, padding 16, capsule, 8 apart.
- Round outlined button (back, search, settings): 44 in diameter, 1 pt
  outline, page fill, 18 pt medium symbol.
- Chat header: back button, then the avatar, then the name over its
  subtitle, left aligned; at the right one outlined capsule 88 by 44
  holding the video and phone symbols. A hairline under the header.
- Bubbles: radius 20, with 6 on the sender-side bottom corner of the last
  bubble in a run; padding 10 by 14; at most 75% of the width, capped at
  290; 4 apart within a run, 16 between senders.
- The time sits outside, 4 below a bubble, on the sender's side, and only
  where the conversation pauses: under the last bubble before a gap of five
  minutes or more, and under the newest message. The read mark sits inside
  the outgoing bubble at the trailing edge.
- Date separator: centred 13 pt tertiary label with a hairline either side.
- Composer: a hairline above it; 44 pt round plus button; field at least 44
  high with radius 22; a capsule 84 by 44 holding camera and microphone,
  which becomes one 44 pt round send button when there is text.
- Floating tab bar: a capsule 60 high, 12 above the home indicator, holding
  Chats, Family and the new-message pencil. The selected item is a 48 pt
  high pill with icon and label; the others are 48 pt icon targets. No
  shadow.

## Avatars

Twelve flat colours per palette (listed above), white initials, no gradient
and no rim. The order is chosen so that neighbours look different. Each
device keeps its own lasting list of who has which colour: the first time
it sees a person (itself included) it gives them the least-used colour,
taking the earliest in the order when several are equally unused, and never
changes it afterwards. So a family of up to twelve never shows two people in
one colour. The list stays on the device and reveals no user ids.

## Call screens (always dark)

- Video: the remote video fills the screen. Top left a 44 pt rounded square
  (radius 14) to minimise; the name centred at 17 pt semibold; top right a
  red rounded square 52 by 44 to hang up. Controls are flat black at 45%,
  no blur. A timer pill 34 high near the bottom. The self view is 96 by
  132, radius 16, with a 1 pt white 15% outline, and can be dragged to any
  corner. Tapping the video shows the rest of the controls (mute, camera,
  flip, audio, chat, screen share) in one row of the same flat squares.
- Voice: flat `#0A0A0A` (clay: `#171411`). A 112 pt flat avatar, the name at
  28 pt bold, the timer at 15 pt in `#A1A1AA`, a small lock and "End-to-end
  encrypted" in the same grey. One row of labelled round buttons: Speaker
  (or Audio), Mute, Chat in `#1C1C1E` (on: white with a black symbol), and
  End in red. A status pill appears only when something is wrong and opens
  in place.
- Floating tile, while a call runs and its screen is hidden: for video the
  remote video at 108 by 152, radius 20; for voice a flat tile 100 by 120,
  radius 20, with the avatar and the timer. It can be dragged, snaps to the
  nearest corner, never covers the header buttons or the composer, and a tap
  returns to the call.

## Motion

Plain and quick, nothing bounces: tab pill `spring(0.28, 0.88)`, message
insert and send swap `spring(0.26, 0.90)` with opacity and a 6 pt rise,
call present and tile snap `spring(0.34, 0.86)`. Off under Reduce Motion.
