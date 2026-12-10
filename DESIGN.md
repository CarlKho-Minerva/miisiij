# Miisiij look and feel

One page so every client agrees on the idea. The values (colours, type sizes,
measurements, avatars, call screens, motion) live in one place,
[design/tokens.md](design/tokens.md), and that page wins over anything here.
Screenshots of the iPhone app are in `docs/screenshots/`. The iPhone app
follows tokens.md today; other clients move to it as they are restyled.

## Two looks

Every app screen is flat. The page is a single colour, text is set large and
dark, and layers are told apart by a change of surface or a hairline, never by
blur, glass, gradient, glow or shadow. Titles are big, medium weight and
tightly tracked; buttons are pills or round outlined
circles; lists are plain rows with hairlines or quiet grouped blocks. Colour
appears only where tokens.md puts it: the selected chip, the floating tab bar,
the bubbles, the unread count, the composer's buttons and the avatars. The
app follows the phone's appearance, and dark is the same flat design on a dark
page.

The call screens (voice, video, incoming, and the floating call tile) are dark
and minimal whatever the phone's appearance, so a call always feels like a
call. Controls over video are flat black at 45 percent; nothing is blurred.
A status pill appears only when something is wrong.

The palette is one switch in the iPhone code (`Theme.palette`). The default is
clay, a warm and muted palette (plaster, clay, linen, sage); two other
palettes stay behind the switch. Nothing outside the
design layer may branch on the palette, and the page colour is one token, so
moving between a warm page and pure white is a one-line change.

## The mark

The wordmark is `miisiij`, always lowercase, set like a screen title. The app
icon and the in-app mark are two "i" figures side by side, the double i in the
name read as two people, drawn flat from two circles and two rounded bars.
Wherever the app shows connection health it draws four dots: all four lit is
excellent, three good, two weak, one poor, none lit and pulsing is
reconnecting. Nothing else in the app uses signal bars.

## Avatars

Every person has a flat colour and their initials. Each device gives the
people it meets the least-used colour in a fixed order, so a family never
shares a colour, and the colour never changes afterwards. The list stays on
the device and reveals no user ids.

## Motion

Short springs that do not bounce, and nothing moves under Reduce Motion.

## Voice

Plain words, whole sentences, no exclamation marks. Say what is happening to
the person: "Mira can't hear you. Your microphone is muted by iOS." not
"Audio track error". Technical detail lives behind the connection-health
panel, never in the main flow.

## Rules

No ads, feeds, stories, streaks, badges for engagement, or suggestions of
people. No dark patterns. Empty states are one sentence and one action.
