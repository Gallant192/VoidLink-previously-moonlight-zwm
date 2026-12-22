# VoidLink-random — feature list

Personal fork: https://github.com/Gallant192/VoidLink-previously-moonlight-zwm (branch `random-interval`).
Builds run on GitHub Actions on push; the IPA to install is the `VoidLink-sdk27.ipa` artifact
(executable marked as iOS 27.2 SDK so it fills the iPhone Duo screen — confirmed working 22 Nov 2026).

## Built and installed
- Random trigger interval between keys (`150~350MS`), Random switch + Min/Max sliders.
- Trigger interval sliders up to 10,000 ms.
- Random autotap range (`6000~10000ms` in Autotap timer); turning autotap on defaults to Tap to toggle.
- Button colour (Color row under Button mode in the layout editor).
- Built 29 Nov 2026 (`builds/VoidLink-v5-glow-notips-sdk27.ipa`), not yet confirmed on the phone:
  - Pulsing glow while a Tap-to-toggle button is on (button's colour, green by default).
  - No one-time tip pop-ups: `AlertControllerUtil.showAlert` skips alerts with a "Got it!" /
    "This tip won't be shown again" button and no Cancel (`suppressOneTimeTips`). Questions,
    confirmations and errors still show.

## Done locally, not built yet (build when the user says so)
- **Picture in Picture / portrait fix (8 Dec 2026).** The stream sometimes came back from the home screen in portrait:
  the Picture in Picture window was tall with black bars, and back in the app the video was squeezed into the middle
  with the buttons moved. Turning the phone sideways fixed it. Fix: `restoreLandscapeIfNeeded` in
  `StreamFrameViewController.m` asks iOS for landscape again when the app becomes active, when PiP closes,
  and whenever the stream screen turns portrait. Not tested on the phone.

## Separate build: VoidLink Watch (branch `trivia-watch`, 21 Dec 2026)
- Own app (`com.voidlink.tf.triviawatch.iOS`), installs next to the normal VoidLink. Includes the landscape fix.
- Function button **Popup Watch** (command `TRIVIAWATCH`), code in `VoidLink/TriviaWatcher.swift`.
- **Main feature: anti-macro check alarm.** Reads text in a chosen screen area about once a second. When the popup's
  wording shows up: looping siren (media volume, ignores silent mode), notification + vibration every 3 s, flashing
  red frame with a stop button. Lasts until stopped or the popup closes. Autotap buttons pause while it is open.
- Alert only, on purpose: it is a CAPTCHA, so the user answers it. No solving, and no picture of it is saved.
- v5: a single matching anti-macro phrase is enough (it used to take two), so chat with such a phrase can set it off.
- Second: a popup containing "trivia alert" gets a normal alert for up to 2 minutes and is saved with a picture.
  Nothing else alerts (v4, 22 Dec 2026; "any new text" caused too many false alarms).
- Warns after about a minute if it stops seeing the game. Not known yet: whether it works with the phone locked.
  If not, Plan C is a watcher on the laptop + desktop that alerts through ntfy.
- Needs Frame Pacing = Queue Buffering.
- v1 (21 Dec 2026): tapping a file in the profile import picker did nothing on the FlareStore-signed copy. v2 opens files
  as copies, shows import errors, and lists .bin files placed in Files > On My iPhone > VoidLink Watch. The siren also
  works when notifications are blocked.
- v3: alarm sound choice (Vibrate only, Soft chime, Siren, own audio file). Own files are added with the picker or pasted
  into the app's folder in Files. Quiet alerts use a silent sound file, because notifications without a sound don't vibrate.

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
