# Miisiij privacy disclosure

Miisiij is a private messenger run on a server its owner controls. This page
says, in plain words, what is kept where and who can see it. The technical
detail is in THREAT_MODEL.md.

## The short version

Your messages, photos, voice messages and calls are encrypted on your device
and can only be opened on the devices of the people you sent them to. The
server passes them along without being able to read them. That includes the
person who runs the server.

Miisiij has not been checked by an independent security reviewer. Until it
has, treat it as careful work that is unproven, not as a guarantee.

## What stays on your device

- Everything you send and receive, in a store that is encrypted on disk. The
  key to it is in your phone's keychain. In a browser, it is kept by the
  browser, which is weaker.
- Your identity key and your conversation keys.
- Names you give your devices, which contacts you have verified, what you
  have read, which conversations you muted. These sync between your own
  devices through an encrypted conversation that only your devices are in.
- Search. It runs on your device over messages already decrypted there. The
  words you search for never leave it.
- Call diagnostics: numbers about connection quality and audio devices. No
  sound, no pictures, no message text, no names. They stay on your device
  unless you preview a report and choose to send it.

## What the server holds

- Your username and display name.
- Your public identity key and one certificate per device.
- Encrypted messages waiting for a device that is offline, for up to 30
  days, deleted as soon as that device confirms it has them.
- Encrypted attachments, for up to 30 days, and which account uploaded each
  one until it expires. The server uses that only to give every account its
  own share of the attachment space. It still cannot open the attachment.
  If you delete your account, the record of who uploaded it is cleared, and
  the attachment stays for the people you sent it to until it expires.
- A list of which devices belong to which conversation, so it knows where to
  deliver. It does not know a conversation's name or anything said in it.
- Your recovery data, if you created a recovery kit. It is encrypted with a
  key that exists only in the kit you wrote down.
- Your message backup, only if you turned it on. It is one encrypted file
  holding your conversations' names and members, the names of the people in
  them, and your text messages with their edits and reactions. It does not
  hold photos or other attachment files, messages set to disappear, or
  messages deleted for everyone. Your devices and your recovery kit can open
  it; the server cannot. Anyone who gets your recovery kit could read it
  too. The server knows that it exists, when it was last replaced and its
  size, rounded up so that it says little about how much you wrote. It is
  kept until you turn backup off or delete your account.
- A push token for your phone, so it can be woken. The wake-up carries no
  message and no name.
- A diagnostics report, only if you sent one. Kept 14 days. You can delete
  yours from the app.
- If this server lets people start without an invitation and you started
  that way: for two days, a scrambled form of your network address (a keyed
  hash) and a count, so it can limit how many accounts one network makes in
  a day. The address itself is not stored. Someone who held both the
  server's database and the key kept beside it could check whether a given
  address made an account in those two days.

## What the server can see but does not keep

- That a message of roughly a certain size went from one device to a
  conversation at a certain time.
- That a call is in progress in a conversation, and which devices joined.
- Your network address, as any server you connect to can. It is used to
  limit how often one address can call the server, held in memory only.

Request logs record the kind of request, the result and how long it took.
They do not record who made it, the address path with any name in it, or any
content.

## What Miisiij does not do

- No advertising, no tracking, no usage analytics, no "engagement" numbers.
- No phone number is needed and no address book is uploaded. People find each
  other by invitation link or family code. On a server that lets people
  start without an invitation, typing an exact username finds only someone
  you already share a conversation with, and a stranger cannot even tell
  whether your name is taken. On an invitation-only server, anyone with an
  account there can find you by your exact username, unless the owner has
  limited it the same way.
- No message, attachment, call, or search is processed by an AI service. The
  app works with no AI at all. The optional assistant features are off until
  you turn one on, run only when you press the button, and show you exactly
  what would leave your device and where it would go before each use.

## What others can still learn

- Apple or Google learn that your phone received a wake-up, and when. They
  do not learn from whom or what it said.
- The company hosting the server, and networks in between, can see that your
  device talks to this server, and how much.
- Anyone you send something to can keep it, copy it or show it to others.
  Disappearing messages remove them from honest apps; they cannot prevent a
  screenshot.

## Your controls

- Turn read receipts off in Privacy and security.
- Compare safety numbers with someone to be sure nobody is in between.
- See and remove your linked devices.
- Message backup is off unless you turn it on. It needs a recovery kit
  first, so a new phone can open it. Turning it off removes the copy on the
  server.
- Sign out wipes a device. Delete account removes your account, devices,
  waiting messages, recovery data, message backup and push tokens from the
  server. Messages already delivered to other people stay on their devices.

## The web version

A website is only as trustworthy as the server that delivers it each time
you open it. If the server were taken over, it could deliver a version that
copies your keys. The installed phone and desktop apps do not have this
weakness. Use the web version on a computer you trust, and prefer the
installed apps.
