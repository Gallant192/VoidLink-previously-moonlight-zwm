# VoidLink-random — feature list

Personal fork: https://github.com/Gallant192/VoidLink-previously-moonlight-zwm (branch `random-interval`).
Builds run on GitHub Actions on push; the IPA to install is the `VoidLink-sdk27.ipa` artifact
(executable marked as iOS 27.2 SDK so it fills the iPhone Duo screen — confirmed working 22 Nov 2026).

## Built and installed
- Random trigger interval between keys (`150~350MS`), Random switch + Min/Max sliders.
- Trigger interval sliders up to 10,000 ms.
- Random autotap range (`6000~10000ms` in Autotap timer); turning autotap on defaults to Tap to toggle.
- Button colour (Color row under Button mode in the layout editor).

## Done locally, not built yet (build when the user says so)
- Pulsing glow while a Tap-to-toggle button is on (button's colour, green by default).
- No one-time tip pop-ups: `AlertControllerUtil.showAlert` skips alerts with a "Got it!" /
  "This tip won't be shown again" button and no Cancel (`suppressOneTimeTips`). Questions,
  confirmations and errors still show.

## Bookmarked — come back later
- **Low-power AFK mode.** Locked-screen streaming keeps running because VoidLink has the iOS `audio`
  background mode; video drawing pauses but the PC keeps sending full-bitrate video (~9 GB/h at 20 Mbps).
  Ideas: one-tap switch to 720p/30fps/low bitrate, or lower quality automatically when the phone locks
  (check whether the stream can change bitrate without reconnecting). Settings → Background Session
  defaults to 32,767 min (never).

## Proposed — waiting for the user's go-ahead
- **Trivia pop-up alert** (DMW random trivia event: big pop-up, fastest answer wins). Alert only —
  the user answers by hand. Option A (recommended): PC-side Python watcher (screen capture + template
  match on a screenshot of the pop-up) → push notification to the phone (ntfy app or Discord webhook);
  works with the phone locked. Option B: VoidLink "Watch area" widget that samples a screen region of
  the decoded video and vibrates/rings on change; only while the phone screen is on.
- Ideas list offered 29 Nov 2026 (user hasn't picked yet): auto-reconnect + restore loops, disconnect
  alert, loop stop timer, Stop-all button; later: random hold time, loop counter label, black screen mode.
- **Longer connection timeout (error -106, laptop on Wi-Fi).** -106 = ENet peer timeout: the control
  stream got no reply for 10 s (`enet_peer_timeout(peer, 2, 10000, 10000)` in
  moonlight-common-c `src/ControlStream.c`, submodule from TrueZhuangJia/voidlink-c). Raising it to
  ~30 s (patch the submodule in CI or fork voidlink-c) lets short Wi-Fi dropouts freeze and recover
  instead of ending the session. Sunshine has its own limit: Configuration → Advanced → Ping Timeout
  (default 10000 ms) — raise that on the laptop too.
- **Click-a-spot widget.** A button that clicks a fixed point on the PC screen (e.g. the minimap button)
  from anywhere on the phone. VoidLink has nothing like this yet.
