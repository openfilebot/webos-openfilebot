# UX scenario

Text for LG's official template (version 4.3 or later). Every update must keep this in step with the
app. LG checks one against the other.

## Structure

```
Main screen (plan)
├── Video, Audio, Pictures, Documents, Other files ── Door ── Viewer
├── Search ── Door ── Viewer
├── Sign in / wallet
└── Settings ── Choose a PIN
```

## Keys everywhere

| Key | Does |
|---|---|
| Arrows | Move the selection. Held, they go faster. |
| OK, or a click with the pointer | Opens or presses what is selected |
| Back | One screen back. On the main screen it goes to the TV's Home. No message is shown. |
| Wheel | Moves through the list or page in its own direction |
| Any other key | Nothing |

## Screens

1. **Main screen.** Five rooms and a row of buttons: Search, Sign in, Settings, Refresh. Each room
   shows how much is in it and how much is open to this viewer.
2. **A room.** One kind of media. At the top are Back and, except in Other files, a switch between
   Everything and Open to me. In Documents, Left and Right jump between letters.
3. **The door.** Full title and details. It opens at once when it can. Otherwise it gives the reason
   and what can be done.
4. **Video.** Full screen. OK, Up or Down shows the controls. Left and Right skip 10 seconds. Play
   and Pause each do both. Stop leaves. The controls leave after 5 seconds. At the end, the next part
   of a series follows, or the room returns.
5. **Audio.** The same controls, and a list of tracks for albums. The screen goes dark after one
   minute. Any key brings it back.
6. **Pictures.** Left and Right for the next one. OK zooms, and the arrows then move around.
7. **Documents.** Up and Down scroll, Left and Right turn pages. OK changes the text size, or the page
   width in a PDF.
8. **Search.** Letters on the left, results on the right. The TV's virtual keyboard is not used.
9. **Sign in.** Scan the code with a wallet app and approve on the phone (a code lasts five
   minutes), or choose "Use this TV" to create a wallet on the TV itself (showing 12 recovery words
   once and an address QR code for sending membership tokens). Afterwards this screen shows the
   signed-in wallet and Sign out.
10. **Settings.** PIN lock, remember where I stopped, forget saved places, text size, privacy.

## For the reviewer

- **Adult content.** The app shows what communities publish and cannot tell what is for adults. The
  PIN lock (Settings, first line) covers the whole app, when it opens and when it comes back.
- **Test account.** *Add before submitting: a phone wallet that belongs to a community with one
  published item of each kind, with its recovery phrase given only through Seller Lounge.*
- **Without an account.** Everything marked "Open to all" plays without signing in.
