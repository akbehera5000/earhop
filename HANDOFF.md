# EarHop handoff and debugging brief

Written for another engineer (or model) to take over. It describes what EarHop is, how it is built, what has been tried, what is known to be broken, and how to debug it. Everything marked "untested" has not been run on real hardware. Read section 9 first if you only have a few minutes.

Style rules from the user: no em dashes anywhere (chat or files), the code is public on GitHub by the owner's choice (2026-10-29), but never publish secrets, Bluetooth addresses, device serials or personal details, ask before big work, be honest about what was and was not tested.

## 1. What EarHop is

One person, one pair of earbuds, three devices. The earbuds should follow the user automatically and pause and resume on ear removal.

- Mac (Apple silicon) (Swift menu bar app)
- Android phone, the device that receives calls
- An Android tablet, rooted
- Earbuds: AirPods Pro 2 (model id 0x2024) and, since later, Samsung Galaxy Buds2 Pro (its Bluetooth address is in `~/.earhop/config.json`, not in this repository)

Apple's auto switching does not work with Android, and Galaxy Buds only switch among Samsung devices, so EarHop adds this over the local network. No cloud, no accounts.

Key behaviour wanted:
- Play on a device, and the earbuds connect there. The device that started playing most recently wins.
- Old owner pauses and lets go. New owner connects.
- Pause when an earbud is removed, resume when it goes back in.
- A device receiving a call gets priority (mostly the phone).
- Wi-Fi UDP is primary, Bluetooth LE is the fallback, mDNS/Bonjour discovery.

## 2. Repo layout

Root: `~/Desktop/EarHop/earhop` (not a git repository).

```
HANDOFF.md                this file
tools/earhop_tool.py      Python selftest, listen, send (protocol reference implementation)
tests/run.sh              runs python selftest and the Swift --selftest
mac/                      Swift Package (macOS 13+, tools 5.9)
  build_app.sh            builds, bundles, signs ~/Applications/EarHop.app
  Sources/EarHop/*.swift
android/                  Gradle project (AGP 8.5.2, Kotlin 1.9.24, compileSdk 34, minSdk 26)
  app/src/main/kotlin/com/earhop/logger/*.kt
  app/src/test/kotlin/com/earhop/logger/*.kt   (JUnit, 29 tests)
dist/earhop new.apk       latest Android build (the user installs this on the phone and the Tab)
dist/EarHop-logger-debug.apk   old build, ignore
```

Runtime files on the Mac: `~/.earhop/config.json` (settings and the shared secret, mode 0600), `~/.earhop/earhop.log` (the log; the main debugging source).

### Mac source files (mac/Sources/EarHop)
- `main.swift`: AppDelegate, 0.25 s tick loop, status send (on change or 1 s heartbeat), transport failover, `--selftest`.
- `Controller.swift`: the handoff rule, call priority, pause and resume policy, claim and release actions, peers.
- `Config.swift`: Config (Codable, tolerant decoder), Log (file plus `Log.tail`, `copyToPasteboard`).
- `Protocol.swift`: Status, Proto v1/v2 (HMAC), BLE payload.
- `Link.swift`, `Discovery.swift`, `BleLink.swift`: UDP, Bonjour, BLE fallback transport.
- `BlueUtil.swift`: wrapper for the `blueutil` CLI plus instant `IOBluetoothDevice.isConnected()` check.
- `Beacon.swift`, `EarMonitor.swift`: AirPods proximity beacon parsing and scanning (CoreBluetooth).
- `BudsWear.swift`: Galaxy Buds control channel over IOBluetooth RFCOMM. Also contains `BudsProtocol` (framing, state, commands, find my earbuds safety).
- `AudioMonitor.swift`: playing detection (CoreAudio), per-process outputs, the Play/Pause media key (CGEvent), Accessibility permission helpers.
- `AppState.swift`, `PopoverView.swift`, `SettingsView.swift`, `Glass.swift`, `Support.swift` (Notifier, hotkey, QR, AutoGate, Wi-Fi name).
- `Info.plist`: Bluetooth, local network, Bonjour keys.

### Android source files (android/.../logger)
- `MainActivity.kt`: whole UI built in code (glass style), permissions, rules, Buds controls card, onboarding, history, tiles hint.
- `EarService.kt`: foreground service, 250 ms loop, owns UdpLink, BleLink, EarScanner, AacpClient, BudsClient, HandoffController.
- `HandoffController.kt`: the same handoff rule as the Mac, pause and resume, claim and release workers.
- `EarPolicy.kt` (pure, unit tested): pause and resume rules on ear removal.
- `EarScanner.kt`: AirPods beacon scan, per source tracking. `AacpClient.kt`: experimental AirPods direct channel (refused on non-root, gives up).
- `Claimer.kt`: connect and disconnect via hidden `BluetoothA2dp.connect/disconnect` by reflection, optional root fallback.
- `RootShell.kt`, `RootBt.kt`: root helper using `su` and `app_process`.
- `BudsProtocol.kt` (pure, unit tested), `BudsClient.kt`: Galaxy Buds control channel (RFCOMM, UUID 2e73a4ad-332d-41fc-90e2-16bef06523f2).
- `Tiles.kt` (quick settings tiles and `TileActions`), `Widget.kt` (home screen widget, receiver, shortcut activity).
- `Rules.kt` (RuleStore, AppRules, EarMediaListener), `AutoGate.kt` (pure, unit tested), `Earbuds.kt` (active profile), `Proto.kt`, `UdpLink.kt`, `BleLink.kt`, `EhLog.kt` (EhLog, EhState, PeerState, history), `EarHopApp.kt` (crash recorder).

## 3. Wire protocol (identical in Swift, Kotlin, Python)

UDP broadcast and unicast, port 47474, one JSON datagram, about 1 per second and immediately on change. Signed with HMAC-SHA256 using a shared secret (Mac Settings > Network shows it and a QR code; the Android app takes it by pasting or by the `earhop://pair?secret=...` link).

Canonical string v1: `1|dev|ts|seq|playing|ear|owner`. v2 adds `|call`. Test vector: secret `test-secret`, canonical `1|mac|1700000000000|7|1|both|0`, hmac `389cb0b6b95b236ec9f8ee2a76263d87cf0f876d590b14c976960cbe424b4c00`. Packets rejected on bad JSON, bad signature, or `abs(now-ts) > 30000`. Replay protection by seq and ts. Device names must be `mac`, `phone`, `tab` (BLE fallback needs these exact names).

Fields: `dev`, `ts`, `seq`, `playing` (0/1), `ear` (both, one, none, unknown), `owner` (0/1), `call` (0/1).

Per peer the receiver tracks `playingSince` and `lastPlayingAt` from when it first saw playing=1 (receive time, not sender time).

BLE fallback: 16 byte payload in a service UUID (magic 0xEA, dev code, seq, flags, 8 byte truncated HMAC over bytes 0..4 and 13..15, a signed minute stamp in 13..15; refused when more than 2 minutes off). Since 2026-10-28 both links run together by default (no failover); see item 28 in section 7.

## 4. The handoff rule (as implemented now)

Since 2026-10-27 the rule lives in one pure state machine per platform, kept line for line identical: `HandoffCore.swift` and `HandoffCore.kt`. It takes one snapshot per tick (playing, an `EarReading` with source and confidence, owner, call, peers, auto gate) and returns actions (claim, release, pause, resume, info, safe mode). `Controller.swift` and `HandoffController.kt` only carry out those actions (Bluetooth, media keys, stages for the UI, logging). States: idle, ownerIdle, playingWithoutEarbuds, claimPending, ownerPlaying, ownerPausedByEarRemoval, releasePending, lostOwnership, callPriority, safeMode. Every state change logs an `sm:` line with all inputs; `hold:` lines say why a playing device is not claiming. The deterministic simulators (`SimTests.swift`, `HandoffSimTest.kt`) replay the brief's timelines; change the rule only with a simulator test.

Additions on top of the rule below: no second pause within 6 s of EarHop's own pause or 15 s of its own release; an idle owner only releases for playback that started after it became the owner; automatic claims wait up to 8 s for the owner peer to let go; failed claims back off 2, 4, 8 s; claimBlocked clears after 2 s of quiet counted from 4 s after the block; only medium or high confidence ear readings pause or resume; resume trusts EarHop's own pause for 3 s.

The original description, still accurate in its basics:

Inputs per device each tick: `playing`, `ear`, `owner`, `inCall`, fresh peers (seen in last 5 s).

CLAIM when all true: not owner, cooled down (2 s), not busy, not in safe mode, `claimBlocked` false, no auto-gate hold, owner peer not busy, not outranked, ear is both or one (or unknown on Android when requireEar is off), and local playing for at least `need` (1 s Android, max(debounce 0.5, minPlay 1) on Mac).

- `ownerPeerBusy`: a peer that owns the earbuds and either is playing and started before us (newest playback wins, 1 s margin), or was playing within `quietSeconds` (2 s).
- `outranked`: a non-owner peer with higher priority (config order, default mac, tab, phone) is playing and ear not none, AND started within 2.5 s of our start (priority only breaks a tie; this was changed late, see section 7).
- `claimBlocked` (added late): set when this device releases the earbuds or loses them while playing. Cleared once this device has been not playing for 1.5 s. Stops it grabbing the earbuds back while its audio is stale or still running.
- Auto gate (`AutoGate`): quiet hours, Wi-Fi name list, Do Not Disturb (Android only). Holds automatic claims only. Manual Take always works.

RELEASE when this device owns the earbuds and:
- out of ears for `releaseAfterOutSeconds` (120 s), or
- another device started playing after us (`playingSince > ours + 1 s`, peer playing for 0.4 s): pause local playback first, then release, or
- this device is idle (quiet 2 s) and another device has been playing 0.4 s.

PAUSE on loss: if owner flips true to false while playing, send pause and set `claimBlocked`.

CALL: a peer with `call=1` makes the owner pause and release. A local call (Android: AudioManager mode in call or communication; Mac: microphone in use) claims if not owner.

SAFE MODE: after 3 failed claims in a row auto claiming stops until the user resumes it.

Claim worker: connect (Mac: `blueutil --connect`; Android: hidden A2DP `connect` by reflection), then poll ownership every 150 ms for 6 s (Mac Buds profile 15 s), retry once.

Ear pause and resume:
- Mac `Controller.tick`: on a transition from not-out to out while `playing` or played within 6 s: arm `pausedByUs`, remember `pausedFromNone` and `pausedByKey` (whether we sent the key). If playing, send the Play/Pause media key. Resume when ears are back in (none-case: one bud back is enough; one-bud case: both needed), within `resumeWithinSeconds` (120 s): resume if `!playing` or we sent the pause key ourselves.
- Android `EarPolicy`: same idea, unit tested (13 tests). Android pauses with a media key plus a 1.5 s audio focus grab, resumes with KEYCODE_MEDIA_PLAY then a PLAY_PAUSE retry if nothing plays after 1.5 s.
- "Pause when one earbud is out" is a per-device setting (default on).

## 5. Earbud state sources

AirPods Pro 2: proximity beacon (manufacturer data, Apple 0x004C, type 0x07, payload `07 len 01 model(LE) status battery case ...`; status bits 0x02 and 0x08 are the two in-ear flags). Findings on the phone: the primary bud shows removal immediately, the secondary bud removal arrives 24 to 33 s late or never, and the direct channel (AACP L2CAP 0x1001) is refused for non-root apps. So one-bud detection on Android for AirPods is unreliable; both-out is reliable. On the Mac the beacon works well.

Galaxy Buds2 Pro: no beacon. Wear status comes from Samsung's serial channel (RFCOMM, UUID 2e73a4ad-332d-41fc-90e2-16bef06523f2) only while the Buds are connected to that device. Framing: 0xFD, 2 length bytes little endian (low 10 bits = id + payload + 2 crc), id, payload, CRC16 XModem little endian, 0xDD. Extended status id 0x61: payload[2],[3] battery L/R, [6] placement nibbles (left high, right low; 1 wearing, 2 idle, 3 or 4 case, 0 disconnected), [7] case battery, [9] equalizer, [10] touch bits, [12] noise (0 off, 1 anc, 2 ambient), [19] quick connect (0 = on), [35] spatial audio (revision >= 1). Status id 0x60 uses offsets shifted by one. Commands: 120 noise, 134 equalizer, 124 spatial, 144 touch lock, 175 quick connect (inverted), 160/161 find start/stop, 162 mute. Offsets follow the MIT licensed project https://github.com/akafrmn/omarchy-galaxy-buds-pro (GalaxyBudsClient is GPL, facts only were used). Working on the Mac: the channel opened and reported one, none and both correctly in the log. Controls (noise, EQ, find) are implemented but untested on hardware.

Mac with Buds: if the channel is not open, ear is assumed `both`. The channel closes when the Buds go into the case or leave the Mac; the last known state is kept 20 s.

## 6. Known platform facts and constraints

- Android hidden `BluetoothA2dp.connect/disconnect` works on the phone, probably blocked on the tablet; there is an optional root fallback (button greyed out when no `su` binary exists). Root path is untested on the Tab.
- Location permission is required for BLE scans on all Android versions. Battery restrictions on some phones can kill the service (needs "No restrictions").
- macOS: posting the Play/Pause media key needs the Accessibility permission (shown as "Device Control and Data Access" on recent macOS). TCC keys the grant to the code signature. The build script now creates a self-signed identity "EarHop Local Signing" so the signature is stable across rebuilds (it was ad hoc and reset every build). The new identity required one fresh grant. `tccutil reset Accessibility com.earhop.mac` was run once.
- Running `blueutil` from the Claude sandbox aborts (no Bluetooth permission); run via the app bundle. Use `EARHOP_NO_BT=1` for the self test.
- Samsung Buds2 Pro connect to one device at a time; connecting from a second device is slow and can fail until the first device releases. Samsung's "Quick connect" (auto switch) can fight EarHop and is exposed as a toggle.
- Language support (localisation) is not implemented. Instant one-bud detection on the rooted Tab was not possible.

## 7. History of significant bugs and fixes (so you do not redo them)

**2026-12-03, Windows Transfers and Fluent UI.** Windows now tracks each outgoing file per peer through a serial queue, byte progress, acknowledgement, retry and cancellation. Incoming encrypted streams validate the declared size before accepting the file. Clipboard files use the shared `clip-file` kind with a UUID in the `after` field, then set a Windows file-drop clipboard entry. Only explicit transfers enter the persisted history. The Windows build uses the Windows project version and publishes from a clean staging directory, so a failed compilation can no longer publish a stale executable.


**2026-12-03, in-app Android AirPods compatibility.** Settings → Compatibility manages the optional external module through Vector on rooted owner profiles. EarHop downloads the pinned upstream APK and verifies its digest before installation. Scope and module state are device-local. Users can restart Bluetooth from the page.

**2026-12-03, Tab S7 Plus AirPods controls.** The tablet’s Android 13 Bluetooth stack logged a classic L2CAP channel mode mismatch. Neither socket security mode delivered an AirPods report. A six-second timeout now prevents the socket from staying stuck, and recent shared per-bud battery remains visible for two minutes after the tablet takes the AirPods. A missing beacon does not overwrite those readings.

**2026-12-03, tablet landscape.** The wide left column sizes the dashboard to its content and hosts the existing pair-specific sound controls beneath it. Galaxy Buds get noise and EQ, and AirPods get noise and Adaptive Audio level when reported. The tablet panel also hosts Galaxy Buds touch and local EQ preference and AirPods Conversation Awareness, Personalized Volume and the local locator action. The wide sound cards use compact vertical padding. Keep advanced settings on Buds.

**2026-12-03, Automatic stereo and ownership.** Media handoffs in Automatic use the verified route for the actual active pair. A fallback must also confirm its own stereo route before playback is restored. Android uses a short Bluetooth advertisement burst on gaining ownership, and the Mac refreshes the acquisition advertisement briefly. Measure peer receipt from the peer ownership log, not from the end of the state machine's cooldown display.

**2026-12-03, Automatic earbuds.** All profiles use the media evidence gate. Changing the active pair resets the ownership baseline without a playback pause, and the Mac chooses before constructing its status sample. Candidate detections are reset while a handoff is active. Android adopts a locally verified fallback pair after the claim completes. The Mac skips unconfigured pairs, scopes peer wear evidence to the peer reporting that profile, and keeps its call return ticket for Auto-selected Buds.

**2026-12-03, Mac popover and Settings.** The popover selector owns Buds, Clipboard, Transfers and Devices. The Transfers tab gets live destinations from the same Wi-Fi peers as file sending. Its shared queue view keeps active items and failed sends visible ahead of recent history. Settings has a full Transfers view and a Playback page for media controls, wear behavior and the sleep timer. Use the existing `--snapshot` command to render each tab in light and dark, including empty and populated Transfers. The shared Mac `GlassSegments` control keeps selected labels above the glass layer. Settings uses a transparent native title bar with no divider.

* **2026-12-03, Galaxy Buds2 Pro audit fixes.** Wait for a verified locator Stop response and send Stop before closing an active Android search channel. Shut down the Android writer with the client. Include the profile in the shared battery message, and show peer readings only from a matching current owner. Leave ambiguous one-bud placement unknown. Keep Mac media paused if a Buds handoff fails.

* **2026-12-03, Resumed playback on Mac.** Track players EarHop paused. If Core Audio still lists the source, query the player for actual playback before treating a resume like a new start.

* **2026-12-03, Mac playback controls and Kaset resume.** Try Kaset’s targeted Play event first for an identified Kaset session. One player at a time uses Core Audio to detect a newly active app and sends browser-specific Pause only to an older Chrome or Helium player. The switch defaults off and is local to the Mac. Chrome and Helium require macOS Automation permission and their JavaScript from Apple Events setting.

* **2026-12-03, Galaxy Buds2 Pro playback after calls.** Use the Mac’s existing post-call playback recovery for both fixed earbud profiles. Galaxy Buds claims still confirm stereo and hold playback for the existing 50 ms before resuming.

* **2026-12-03, AirPods playback after calls.** Mac tracks the explicit pause ticket while it yields, waits for a fresh call-ended peer status, and then uses the existing media handoff to reclaim the AirPods before resuming.

* **2026-12-03, 50 ms handoff playback delay.** Replace the 500 ms incoming media hold with 50 ms for both fixed earbud profiles, and enable the existing Android transient audio-focus hold for AirPods media claims. Keep the Bluetooth connection and stereo confirmation timings separate.

* **2026-12-03, Galaxy Buds2 Pro playback delay on both devices.** Hold incoming media with explicit Mac Pause or transient Android audio focus, then require another 500 ms of stable stereo before resuming. Keep calls, outgoing release, and AirPods timing separate.

* **2026-12-03, Continuous Galaxy Buds2 Pro handoff playback.** Removed the explicit Mac pause and half-second hold and the Android chime audio-focus hold. Both apps still verify stereo during claims. The Mac AirPods media hold is separate.

* **2026-12-03, Continuous Android playback during AirPods handoff.** Limit the incoming media audio-focus hold to fixed Galaxy Buds. An AirPods media claim still verifies the selected stereo output and retries as before.

* **2026-12-03, Android AirPods locator volume.** Keep the locator track gain at 0.50. Save the AirPods media volume, raise it to the Android maximum during playback, and restore it on stop. If the output changes, keep the restore pending until Android can confirm the AirPods are selected again. Respect system volume limits.

* **2026-12-03, Mac AirPods handoff playback delay.** When the AirPods profile takes over for Mac media, issue one explicit Pause before the route moves, then wait another 500 ms after stereo is stable before sending Play. A stereo dropout resets the wait. The additional delay applies when EarHop obtained a playback hold.

* **2026-12-03, Galaxy Buds2 Pro handoff reliability.** The Mac repeats signed release beacons for both earbud profiles. An incoming Mac Buds media claim no longer exits the peer wait for a partial Bluetooth link. Android verifies the selected A2DP stereo route with the existing silent track, retries route activation if needed, and preserves the Buds-specific teardown timing.

* **2026-12-03, Galaxy Buds media start delay.** Fixed-profile media claims on Mac hold the player with an explicit Pause and require an extra 500 ms of confirmed stereo before Play. A newer command or media key cancels the pending Play.

* **2026-12-03, Continuous Mac playback during Galaxy Buds handoff.** Removed the incoming chime pause and Play command from the Mac while preserving stereo link confirmation and wear pause/resume.

* **2026-12-02, Follow-up AirPods audit fixes.** Android noise actions use the displayed mode list. Direct control failures close the socket before a capped backoff and no longer write or consult a permanent unsupported flag. Mac call priority can claim before media starts. Dictation auto-resume cancels when Core Audio detects a different playback source, and arms only with an identified source.

* **2026-12-02, UI appearance boundaries.** Android’s custom shell used the app theme while platform alerts inherited a fixed light context and Share read OS night mode directly. Resolve appearance in `earHopNight` and route short alerts through `showAlert`. On Mac, pass both control tint and the SwiftUI accent at the Settings root. See [DESIGN.md](DESIGN.md) for both platform contracts.

* **2026-12-02, Mac AirPods microphone overlap.** Starting microphone capture pauses media that was already playing through the selected AirPods route. Use Core Audio input streams backed by a recording device, ignoring CoreEQ and other device-less audio taps. A short playback lookback and a separate default input device check cover the stream interruption at the start of dictation. Send one explicit Pause per capture onset and require half a second of continuous microphone silence before treating capture as closed. Resume once the mic closes and the selected AirPods return to steady stereo. A release, newer media command, or media key takes precedence, and recovery expires if stereo does not return within five seconds. Meeting-only output and an already-open microphone do not trigger a pause. Mac call priority uses input and output from the same recognized call app. Android uses telephony modes or communication mode plus an active call notification. Suppress new media claims on the recording device during non-call capture.

* **2026-12-02, AirPods audit follow-up.** A Mac release gets a short Bluetooth advertisement refresh window. The reconnect settle wait can end once the target already sees the AirPods. Otherwise a fixed AirPods media claim allows 2.25 seconds for audio-profile teardown. A fast release report followed by the previous one-second wait stalled the first reconnect in both directions. Media route verification remains in place. The battery display tolerates up to 10 seconds of missing peer status and still hides immediately on an explicit disconnect. Exact case reports take precedence over estimates within two minutes of each other. Android keeps reported settings separate from commands, times out one-AirPod ANC confirmation, and updates the battery row independently of the controls.

* **2026-12-02, Continuous Mac playback during AirPods handoff.** A Mac AirPods media claim checks selected stereo output while playback continues. Galaxy Buds keep their existing chime hold.

* **2026-12-02, AirPods stereo stability.** While taking AirPods for media in the fixed profile, Mac waits for the selected AirPods output to report stable stereo and checks the physical format when Core Audio exposes it. An active AirPods microphone blocks media confirmation; calls keep their own route. Android confirms the real A2DP route with a stereo silent track while audio mode is normal. A dropped sample resets the chime window. On the first Android attempt, the controller retries a connect request that remained disconnected for 2.4 seconds, while a connection in progress keeps its existing timeout. For 12 seconds after a verified Mac media claim, an unclaimed local dropout gets up to four seconds while a bud is still worn and playback is active. A published peer takeover or explicit release still wins.

* **2026-12-02, AirPods handoff and display reliability.** The Mac starts its explicit playback hold after the old owner releases, even if macOS connects the AirPods itself. Android verifies the default media route with a silent AudioTrack before confirming a fixed AirPods media claim. The existing hold and retry bounds remain. Delayed volume writes recheck the ownership session and output. Android prefers the direct wear count until the channel is lost. Fallback batteries and available case-placement flags are mapped to physical side, and handoff progress uses typed phases.

* **2026-12-02, AirPods left and right animation.** The one-bud picture had assumed the left was always worn. Map flags 0x02 and 0x08 to physical sides via the beacon's 0x20 broadcasting-bud bit. Android still uses its direct channel for wear counts. Its primary and secondary roles can swap. A fresh both-worn beacon can map the first direct removal packet before the swap. A side-specific beacon takes precedence, and the display stays neutral without enough evidence. Sources: https://mrtz.app/work/poddeck/ and https://github.com/AlexAli29/auricle/blob/main/docs/PROTOCOL.md.

* **2026-12-02, AirPods battery after disconnect.** Mac and Android now gate the left and right percentages on the same ownership check as the case. Cached readings may bridge a handoff, but none of the three percentages are visible without a local or fresh remote AirPods owner.

* **2026-12-02, AirPods case battery.** AirPods case readings travel separately from the periodic earbud battery report. The authenticated control message retains the original measurement timestamp when forwarded. Missing case reports, older samples and nearby rounded values do not replace an exact reading. The Mac, Android and Windows surfaces show the last known percentage while an EarHop device reports owning AirPods.

* **2026-12-02, native AirPods ear detection on Mac.** EarHop skips its wear-triggered pause and resume when the Mac uses AirPods, including when automatic pair selection picks them. The menu bar and Switching settings show those controls only for Galaxy Buds. Wear readings still feed handoff, speaker fallback and timed release. The shared preference remains available for Galaxy Buds and Android.

* **2026-12-02, Find AirPods.** Mac opens Apple's Find My. The local Android sound requires direct wear reports and an A2DP route matching the connected AirPods. Android verifies the actual track routing with silent samples before playing, keeps the system volume, and stops when the route or wear status changes. The phone's AirPods Pro 2 saved a single-AirPod ANC change without echoing the write or responding to a repeated subscription. The next control connection reported the saved setting. Show the requested value as pending until the AirPods report it.

* **2026-12-02, explicitly selected AirPods Pro.** Reuse the fixed-pair media qualification from Buds2 Pro. For AirPods, wait one second after the previous owner releases, then verify a stable link and give media players that support the hold another 350 ms after link confirmation. macOS verifies stereo for media. On Android, close the direct control socket before releasing and allow it to reopen after a short hold. Automatic pair selection keeps its existing policy.

* **2026-12-02, Galaxy Buds noise mode.** A saved Mac preset reapplied ANC five seconds after the phone handed over Buds set to Off. The Mac and Android connection callbacks now restore only the optional local equalizer. Noise controls issue a command only when explicitly selected, and both apps read the current mode from the Buds.

* **2026-12-02, Buds chime and single-bud pause.** The fixed Buds path waits 750 ms after the peer releases. For media-triggered claims, it starts the new connection with a media hold and preserves another 350 ms of silence after stable audio-link confirmation. Mac uses explicit media commands. Android uses transient audio focus. Releases caused by calls and other profiles keep their previous path. The Mac did not get a single-bud update during a live removal. It now requests an extended status on connection, and schedules refreshes 650 ms apart during fixed-Buds playback or while waiting for the bud to return. The existing wear policy still requires a trusted placement report.
  During the live check, restarting the Mac before it had sent 300 statuses left the phone holding its older state. Receivers now use authenticated v4 timestamps to detect a short restart and ignore stale copies beyond Bluetooth's one-second timestamp resolution. The packet format and legacy restart rule are unchanged.

* **2026-12-02, explicitly selected Galaxy Buds2 Pro.** The real Mac log counted `com.apple.PowerChime` as playback. Filter system sources and qualify short starts before the first playing status is sent. Android trusts active media sessions and waits for continuous sound without one. It rejects playback metadata that shows only transient audio. The automatic pair selection path keeps its existing detection. During fixed Buds handoffs, use a 1.1-second settle period after the owner lets go. Confirm about 600 ms of connection, using the Mac's stereo output for media. A peer that still advertises ownership after the release wait blocks a competing claim. Retain placement while the same Buds control channel is open, but require a report from the new channel before ringing.
  Two live handoffs completed in each direction with the shorter timer over Bluetooth LE. The old owner's release and the new device's connect request were about 1.1 to 1.5 s apart. Phone tests confirmed ANC, Ambient Sound, Off, EQ changes, touch controls, and Samsung Quick Connect. Test settings were restored.

1. Beacon model byte order was wrong in the original brief (little endian). Added model 0x2024.
2. Claim rule let the current owner block claims. Replaced with "newest playback wins".
3. Resume window of 30 s was too short, now 120 s.
4. Gentle scanning (duty cycled scan) delayed detection, default off.
5. Audio crackle on the Mac while scanning: caused by continuous scanning; user confirmed fixed.
6. Android crashes: location permission only checked on old SDKs, service started before permissions, null notification icon. Fixed with a permission checklist and guarded start.
7. Root fallback regression: any normal connect that returned false also tried `su`, blocking the claim worker up to about 35 s. Root is now opt-in, only used when the normal call throws (blocked), plus an "always root first" option.
8. Mac Buds: ear was hardcoded `both`, so one-bud and resume never worked. Replaced by the Samsung wear channel.
9. Mac thought it was playing after pausing (the code treated an empty per-process output list as "playing"). Fixed: when macOS lists output apps, trust the list.
10. Phone never claimed the Buds because the Mac (higher priority) looked like it was still playing and `outranked` blocked the phone. Fixed: priority only breaks a tie within 2.5 s.
11. My own bug: after losing the Buds the Mac sent a second "pause again" key 1.5 s later, which restarted the music on the speakers, after which the Mac re-claimed the Buds. Removed the retry and added `claimBlocked`.
12. Safe mode message said "after 0 failed handoffs" (count was reset before the message). Fixed.
13. Accessibility permission loop: ad hoc signature changed every build, so the toggle never stuck. Fixed with the stable signing identity; Settings link updated for the renamed pane (not verified, no screenshot access in the sandbox).
14. (Opus, 2026-10-27) Double pause on the Mac: after "pause (phone started playing)" and the release, the "lost earbuds" rule saw `playing` still true (output stays busy after a pause) and sent a second Play/Pause, restarting music on the speakers (log 20:10:48, 20:11:29, 20:12:10). The restarted audio then pulled the Buds back when the phone paused. Fix: no lost-earbuds pause when EarHop released the earbuds itself (busy or within 15 s) or sent a pause within 6 s. Selftest "no second pause after losing earbuds" added. Same guard on Android.
15. (Opus) Slow Mac release: `blueutil --disconnect` took about 10 s whenever EarHop's own Buds wear channel (RFCOMM) was open, about 1 s when it was already closed. Fix: `beforeRelease` closes the wear channel and holds it closed 5 s (`BudsWear.suspend`), then `BlueUtil.disconnect` closes the link in-process with `IOBluetoothDevice.closeConnection()` and only falls back to blueutil after 3 s. The release log line now shows how long it took.
16. (Opus) Grab-back: `claimBlocked` now clears only after 2 s of quiet, counted from at least 4 s after the release (`blockedAt`), so the playing flicker while macOS moves sound from the Buds to the speakers does not count. The Mac logs "audio is still playing on this Mac after letting go" 3 s after a release if its audio did not stop.
17. (Opus) Claim waits for the owner to let go: automatic claims (both platforms) first wait up to 8 s while a fresh peer reports owner=1, then connect. Android waits 12 s per attempt for Galaxy Buds (6 s for AirPods) and skips connect if already owner. Manual Take does not wait. Log lines say Buds or AirPods according to the active profile.
18. (Opus, second pass) Explicit state machine `HandoffCore` on both platforms, with simulators. Writing them found two more bugs: a pause before a release could follow an ear removal pause within the same second (toggle restarts audio), and an idle owner released for audio that was already playing when it got the earbuds (a Quick Connect move was undone). Both fixed and covered.
19. (Opus) Mac pause and play use explicit MediaRemote commands (`MediaControl` in `AudioMonitor.swift`), checked 2.5 s later; on no effect it falls back once to the toggle key and keeps using the key. Setting: General, Pause and play with. Not verified on hardware: the framework is present on recent macOS and answers, but no command was observed acting on real playback yet.
20. (Opus) Ear readings carry source and confidence. Mac Buds: buds-rfcomm high, last-known low (20 s after the channel closes), assumed both low. Android AirPods: none high, one and both medium, direct high; a "one" must hold 1 s to replace "none".
21. (Opus) Buds frames: checksum checked (either byte order), bad frames dropped only after one frame on the connection passed; length over 600 is junk. Android closes the Buds channel before release like the Mac. Exponential reconnect back off on both.
22. (Opus) Network: unicast to the address of the last signed packet from each peer; Mac sends directed broadcasts on every interface and logs sleep, wake and network changes; Android logs network changes.
23. (Opus) UI: new Mac popover and Android dashboard (main card, switching stages, hold and failure reasons, chips, diagnostics), profile accent, Android safe mode Resume (it had no safe mode UI before), Auto switching tile, status widget, live notification text. Tiles, widget and shortcuts now go through the controller. `EarHop --snapshot <folder>` renders the popover states to PNG for layout checks.
24. (Opus) The self test no longer writes into `~/.earhop/earhop.log` (its fake decisions were mixed into the real log).
25. (Opus) Incident, 2026-10-27 21:47: the first `--snapshot` run saved its sample settings into the real `~/.earhop/config.json` (secret and both earbud addresses became "x"), so the Buds could not connect and phone packets failed the signature check. Fixed with `Config.readOnly` (set in self test and snapshot mode, verified by checksum). The addresses were restored; the old secret was not recoverable on the Mac, so a new secret was generated at 22:08 and the phone and tab must be paired again with the QR code.
26. (Opus) 2 s ping-pong after a switch (23:22 logs): two devices were named "phone" (the tablet kept the default), and the old owner's audio dropped out and restarted on the speakers when it let go, which looked like a new start. Fixed with `advertisedPlaying` (no "playing" while claim blocked), owners yield only to playback newer than their ownership, 1 s steady playback for yielding and claiming, pause on loss uses "played in the last 1.5 s", duplicate name detection on both apps, "tab" as the tablet default. Simulators model the dropout; the ping-pong test fails without the fix.
27. (Opus, 2026-10-28) Code review fixes: Mac `CallDetector` (mic and speaker together for 2 s); AirPods beacon source picking by signal strength (8 dB window) on both; Android status order filter; BLE payload v2 with a signed minute stamp in bytes 13..15 (all three implementations share the vector `ea0000071707e997e90831cf5fb05515`, so every device must run the new build for the BLE fallback), BLE sequence reset after 30 s silence and low power after 60 s; Mac hotkey handler once, log rotation; Android log file, gate cache 0.5 s, 2 s voice chat confirmation, manual result only for manual actions. Tests: Mac self test, 55 Android unit tests, Python selftest.
28. (Opus, 2026-10-28) The Mac restarted music after a release: `MediaControl` pressed the toggle key when output looked busy 6 s after an explicit pause, but browsers keep output open after pausing. EarHop never presses the key on its own now. Links: Bluetooth LE and Wi-Fi together by default (`transport` setting both, ble, wifi), one shared sequence number, `PeerOrder` merge with tests. The phone reached the Mac over Bluetooth LE at 09:40 that morning (first real proof).

29. (Opus, 2026-10-29) "Idle in the morning": the service kept running, but a call at 10:06 tried 3 times to take the
    Buds while they were in their case, so safe mode paused automatic switching until Resume. Safe mode now ends by
    itself after 2 minutes, or at once when any device has the earbuds (both cores, sims 7b, 7c and
    `safeModeEndsByItself`, `safeModeEndsWhenEarbudsAreSeenAgain`).
30. (Opus, 2026-10-29) Protocol v3: the status carries the earbud profile ("airpods" or "buds"): Wi-Fi canonical
    `3|dev|ts|seq|playing|ear|owner|call|prof`, Bluetooth LE flags bit5 (known) and bit6 (Buds). v1 and v2 are still
    accepted. With it both apps detect the earbuds automatically (connected here, else the holder's profile); a pair
    chosen by hand still works. Android switches the Buds channel or AirPods scanner live, without a restart.
31. (Opus, 2026-10-29) The phone's clipboard helper dies with every restart. EarHop now starts it through Shizuku
    (`HelperStarter`, Apache-2.0 library) whenever it is missing (`ClipSync.watchHelper`, every minute, at most every
    90 s), once the user installed Shizuku, started it with Wireless debugging and allowed EarHop.
32. (Opus, 2026-10-29) Android app pages: Home (summary and main switches for audio and clipboard), Buds (automatic
    earbuds, controls, in-ear detection, names), Clipboard (sync, automatic sending and helper with Shizuku steps,
    method, pause, send to), Devices, Settings (switching, keep running: battery and auto-start pages), Activity.
    EarHop starts when the app opens; the Running chip no longer stops it.
33. (Codex, 2026-10-29) Added an opt-in accessibility copy trigger for the unrooted phone. It matches a small set of
    copy confirmation strings from accessibility events and opens `ClipActivity` with automatic sending enabled.
    It does not request window-content access and does not log event text or clipboard contents. The user must enable
    both the EarHop option and the service in Android Accessibility settings. Detection and foreground launch are
    heuristic and have not been checked on the real phone.
34. (2026-10-29) Android redesign and clipboard method fixes. The accessibility status showed On whenever EarHop was
    listed in Android's enabled services string, which stays set after a crash or an adb change; it now needs the service
    to be bound (`ClipAccessibilityService.connected`, `state()` returns on, listed or off). Automatic sending has one
    method at a time (`clipAutoMethod`: root, helper, accessibility; `ClipSync.autoMethod` and `setAutoMethod`): choosing
    another method stops the root watch, stops the helper through Shizuku and makes `onHelper` ignore helper copies, so
    two methods never send the same copy. Root is always offered; without su it only explains that. The accessibility service also
    listens for window changes of System UI's clipboard preview and for announcements. New look (`Glass.kt`): glass cards,
    an AMOLED black page (owner's choice, no gradient), a header that appears on scroll and a tab bar with a sliding highlight, both showing the page under them blurred
    (`MainActivity.blurBehind`: the page drawn small into a bitmap, RenderEffect blur on Android 12+), haptics.
    Regrouped pages, a Needs attention card on Home, Home toggles (long press pauses), a device strip, a battery card,
    recent clips (memory only), QR pairing in the app (ZXing Android Embedded, Apache-2.0), self test, Copy diagnostics,
    log filters and Share log. Earbud names apply live (`EarService.detectEarbuds`). Checked on the phone with
    screenshots of every page in dark and light mode; the tablet, QR scanning and real copy detection are untested.
35. (2026-10-31) Android 1.2.0, new look and production build. Design from a reference picture the owner chose: dot
    grid page (`Glass.page`, one repeated bitmap tile), glowing colour cards (`Glass.aurora`, `Glass.hero` with dotted
    orbits), dot-matrix digits and dotted bars (`DotViews.kt`: `DotText`, `DotBar`). Owner rule (global CLAUDE.md, added
    2026-10-30): state colours (green on, red-grey off) only on outlines, decorative colours only in backgrounds, so
    switches, tiles and status rings show state by their outline and text is never coloured for decoration. Cards now
    hold their title inside (`card()`), `expander()` makes a closed card. Debug output moved to Settings, Advanced and
    Activity, Technical log. New Backup card (Export, Import through the system file picker; `skipKeys` leaves out
    `rootGranted`, crash text and screen state). Release build: R8 with `-keep class com.earhop.logger.**` because
    `app_process` starts `RootBt` and `ClipHelper` by name and several classes use reflection; signing from
    `~/.earhop/android-signing.properties` (key `~/.earhop/earhop-release.jks`, never in the repository; back both up,
    losing them means every device must uninstall again). The release key differs from the debug key, so the first
    install needs an uninstall, which erases the settings: export first. Checked on the emulator (every page, dark and
    light, release APK, no crash); not yet on the phone or tablet, and the dot-matrix battery has not been seen with
    real earbuds.
* **2026-11-08, clipboard sync failed on every method (1.2.5).** Three separate faults, found with adb on both Android
    devices and the Mac log. (1) Bluetooth: the phone's Bluetooth had been switched off and on two days after EarHop
    started. That removes every app's scan and GATT server registration for good, while EarHop's advertisement came
    back on its next minute restart. So the Mac and tablet still heard the phone (switching kept working), but the phone
    heard nobody ("No other devices seen yet") and the Mac found "no clipboard service" on it. Seen in
    `dumpsys bluetooth_manager --print`: no EarHop scanner and no EarHop GATT server. Fix: `EarService` listens for
    `BluetoothAdapter.ACTION_STATE_CHANGED` and on STATE_ON calls `recoverBluetooth()` (BleLink.restart with fresh
    scanner and advertiser objects, ClipGatt reopened, AirPods scan restarted); `BleLink` also has `onScanFailed` and a
    watchdog that sets everything up again when nobody was heard for 2 minutes. Tested by switching the tablet's
    Bluetooth off and on: the link and clipboard service were back in 2 s and clips went both ways over Bluetooth.
    Keep the one minute advertisement restart: the BLE payload's signed minute stamp is refused after 2 minutes.
    (2) Wi-Fi: addresses are learned only from Wi-Fi status packets, and with the switching link on "Bluetooth" none were
    sent, so clips went to four old addresses from other networks. Now Wi-Fi status packets also go out whenever
    clipboard sync is on (images and long text always use Wi-Fi); in "Bluetooth" mode the receivers only learn the
    address from them and do not feed them to the handoff. Learned addresses carry the time last heard; clips go to
    addresses heard within 10 minutes (else only the newest). Android broadcasts on every interface too (the phone was
    the hotspot, where the Wi-Fi manager's broadcast address is empty). (3) Echo: a received image put on the phone's
    clipboard made Android show its clipboard preview, the accessibility trigger took it for a copy and sent the image
    back. Automatic sends now skip clips labelled EarHop, anything within 3 s of EarHop's own write, and images equal to
    the last received or sent one. Also: Bluetooth sends look up the newest Bluetooth identifier just before connecting
    (Android takes a new address on each minute restart); the Mac logs what services it found when the clipboard
    service is missing; the accessibility card shows On when the service is connected (some phones leave it out of
    `getEnabledAccessibilityServiceList`). Tested on the Mac, phone and tablet: text in all six directions over
    Bluetooth only, Wi-Fi only and Both, images from the Mac to both and from the phone over Wi-Fi. Not tested by hand:
    a real copy in another app on the phone (the automatic trigger), and the watchdog after a Bluetooth process crash.
* **2026-11-08, stage 1 of the owner's fix list (1.3.0).** Protocol v4 (AGENTS.md section 6): free names with a 16 bit
    HMAC id on Bluetooth LE and a name book; sender clocks with per-device learned offsets (ClockGuard) instead of a
    30 s window; restarts only taken with a newer sender clock (replay). Bluetooth clipboard characteristics need
    encryption, so devices pair once; verified that the first send to the phone then works every time. Findings:
    (a) the tablet never settled because MainActivity re-set texts each second, toggled heroNote visible then gone in
    one refresh, and repainted segmented controls; measured with gfxinfo and `uiautomator events`. (b) the phone's
    notification was posted but hidden: POST_NOTIFICATIONS was not granted (notification access was). (c) the phone's
    `persist.log.ratelimit=1` dropped EarHop's lines because of a state line every 5 s. Speaker fallback hold is now a
    core rule (`HandoffInput.onSpeaker`) with tests on both platforms. Watchdog backoff is `BleWatchdog`.
* **2026-11-08, stage 2 (1.3.1).** Control messages over the clip channel (`to`, `ack`, `diag-req`, `diag`), `Receipts`,
    Status page (Mac StatusView.swift, Android status card from `EarService.statusRows`), Copy diagnostics, Exclude apps.
    Found while testing: copies of one message over both links arriving together were both handled, because the
    duplicate check and the record were two steps; now one (`firstTime`).
* **2026-11-08, stage 3 (1.4.0).** Files (FileTransfer.swift/.kt, "EHF1" streams on port 47475, records sealed with the
    position as associated data; the Android share screen opens the input stream itself because the read permission
    ends with it), links (`link` kind), pins (PinStore, pins.bin), `batt`/`vol`/`settings` control messages
    (SettingsSync, BatteryAlerts), attention (`att` in the status, core rules on both platforms), sleep timer,
    earhop:// and AppleScript (EarHop.sdef, Scripting.swift), AutomationReceiver. Found: tests/run.sh piped the Mac
    self test into tail, so its failure never stopped the run; now checked with pipefail and the exact last line.
* **2026-11-08, 360 Audio and head tracking removed again (both apps).** The Buds do not render 360 Audio; the playing
    device must, and only Samsung devices do. A Mac renderer was tried (macOS audio tap, then the BlackHole virtual
    device, rendered with AVAudioEnvironmentNode and steered by the Buds' motion stream, message 194 and 195). On this
    Mac both captures stalled inside coreaudiod: the tap gave no callbacks, BlackHole's AudioDeviceStart failed with a
    Mach IPC error and the cleanup call never returned, which froze EarHop's main thread and stopped switching. The
    test also left the Mac's output on BlackHole (no sound). The owner asked to remove the feature from all apps. Left
    in: reading the spatial flag in the Buds status (log only) and `OutputRestore` at Mac launch, which puts the output
    back once if the saved key `spatialRestoreOutputUID` shows it was left on BlackHole. Do not add system audio
    capture back without a way to time out calls into coreaudiod.

* **2026-11-08, earbuds reconnecting by themselves to a third device.** Mac to phone sometimes went Mac, tab, phone.
  Logs: the Mac released at 11:16:07.7, the tablet became owner at 11:16:12 with no claim of its own (the Buds
  reconnected to it), the phone's connect then pulled them over at 11:16:17. The idle owner rule only lets go for
  playback that started after `ownerSince`, and the phone had started before, so the tablet would have kept them if the
  phone's connect had failed. Both cores now mark ownership that arrives without a claim in the last 30 s and within
  15 s of a peer (or this device) letting go as `strayOwner`, and release it while idle if a fresh peer plays without
  the earbuds. Manual connects stay: the device that lost the earbuds advertises `playing=0` (claim blocked).
* **2026-11-08, settings sync echo.** `SettingsSync.merge` took remote values equal to ours whenever the converted
  stamp was newer; clock offset errors made every round trip grow the stamp, so the 5 minute full broadcasts bounced
  the same keys forever. Equal values are skipped now (`localValues`).
* **2026-11-08, volume handover vs profile.** The handover ran 1.5 s after the profile and won; a stray 2 s owner sent
  its volume. Profile wins; volume is reported after 5 s of ownership.
* **2026-11-08, RootBt adapter null.** In `app_process` as root on the tablet both the system context's
  BluetoothManager and `getDefaultAdapter()` return no adapter. Unsolved; it now prints "no Bluetooth adapter".

* **2026-11-08, clipboard queue blocked by one device.** Android sent Bluetooth clips one device after the other on a
  single thread; the Mac (bonded on one side only: the Mac listed the tablet, the tablet had no Mac) failed every
  write after a 30 s wait, so the phone's copy waited behind it and the receipts expired. Now: a queue per device
  (priority: text first), `BleHealth` backoff (pairing refusal 6 h or until a bond event or a Bluetooth message from
  it), Wi-Fi as the per-device fallback, 10 s write wait when bonded.
* **2026-11-08, phone and tablet cannot reach each other over the hotspot.** No ping either way (IPv4 or IPv6, ARP
  incomplete on the tablet) while both reach the Mac. Not an app fault; their clips go over Bluetooth.
* **2026-11-08, root toast.** Magisk shows a toast per `su` session; EarHop started one per noticed copy and per
  switch (rootFirst). `RootShell` keeps one shell; `RootShell.btHelperWorks` probes `RootBt probe` once.
* **2026-11-08, picture-in-picture.** Android 13 clears the clipboard 1 h after the last copy; the denied read it causes
  looked like a copy, `ClipActivity` opened and the video app saw the user leaving. Clear skipped, and automatic
  launches use FLAG_ACTIVITY_NO_USER_ACTION (`am start -f 0x10040000` as root).
* **2026-11-08, scans withheld after a background restart.** Location "while in use" only: a service restarted by an
  update had 0 scan results until the app was opened. `neverForLocation` on BLUETOOTH_SCAN.
* **2026-11-08, receipt flood.** A clip delivered repeatedly to the phone during a 30 s stuck write produced one
  receipt per copy; 1,440 sends drained at 10 per second. Receipts limited to one per clip per 3 s; queues capped at
  30 control messages per device. (The Mac log has times but no dates: "Bluetooth off" lines at the same times were
  from an earlier day, not part of this.)
* **2026-11-08, no notice for received files on the Mac.** macOS had EarHop's notifications off, and the app had no
  notification delegate or log of the permission. Now it logs "notifications: ..." at start, shows notifications also
  while active, and a click on "file received" reveals the file. Sending from the Mac's Share menu was missing: a
  sandboxed share extension (`mac/ShareExtension`) passes the file paths to EarHop through `earhop://send-files`.
* **2026-11-08, false "needs pairing again" on the Mac.** Any Bluetooth write that timed out counted as a pairing
  refusal and stopped Bluetooth tries to that device for 6 hours, although the phone had just worked over Bluetooth
  (seen twice in 5 minutes; Bluetooth from the phone cleared it 2 to 30 s later). A timeout now means pairing only for a
  device with no Bluetooth success since EarHop started (`BleHealth.knownGood`); otherwise it is an ordinary failure.
* **2026-11-30, automatic earbuds stuck on the old pair.** After switching from the Galaxy Buds to the AirPods, no device
  had connected the AirPods yet, so Automatic kept the Buds everywhere; the Mac failed three claims and paused. Fix: the
  Mac picks the AirPods when they are worn nearby and nobody holds earbuds, and a failed claim tries the other pair once
  on the Mac and Android. Also on this day: the popover's earbuds picture animated at 30 fps while closed (30 % CPU);
  it now runs only while the popover is open.
* **2026-11-30, right AirPod removal rarely paused on Android.** The AirPods beacon reports the broadcasting bud at once
  and the other one late or not at all (2 of about 7 right removals seen, on the phone and the Mac alike). The Mac never
  noticed because macOS does ear detection itself over Apple's private channel. `AacpClient` was meant to read that
  channel but used `createL2capChannel`, which is Bluetooth LE only, so it always failed and switched itself off. It now
  opens a classic L2CAP socket on PSM 0x1001 through the hidden `createInsecureL2capSocket` (AndroidHiddenApiBypass).
  Result on the phone, no root: 4 right and 4 left removals in a row, each paused within about 0.2 s of the packet and
  resumed on return. The tablet has not received this build yet.
* **2026-11-30, slow switches.** The phone's status reached the Mac 1.1 to 5.7 s late over Bluetooth LE (Mac to phone:
  0.4 s; clocks compared with adb), and both devices were on "Bluetooth LE only". The phone now advertises a change
  at LOW_LATENCY for 6 s (never while it streams to the earbuds), and a device whose own ear reading is unknown uses the
  owner's reading of the same pair for claiming (`earInForClaim`, all three cores). Known and unchanged: an owner lets
  go for a newcomer whose ear reading is unknown even when that newcomer then does not claim (sim "owner ear").
* **2026-11-30, notification noise pills.** Off and Noise cancelling used one PendingIntent request code (30 plus the
  mode's length, both 3) with FLAG_UPDATE_CURRENT, so both sent Noise cancelling. Each pill has its own code now. Same
  day: AirPods controls through the direct channel (`AacpProtocol`); reports confirmed on the phone, changes untried.
* **2026-11-30, AirPods noise control on the Mac does not work.** macOS's private `listeningMode` and
  `listeningModeConfigs` return 0 inside EarHop, and `setListeningMode:` is accepted but did not change the AirPods
  (tried on the real Mac). The Mac keeps only the exact battery (`AirPodsControl`). Do not add Mac noise buttons back
  unless a call is proven to change the AirPods by ear. Probes from a command line binary crash (TCC): test in the app.
* **2026-11-30, muffled audio after a switch.** After the faster switching, the new device connected the moment the old
  one announced "let go" (the Mac announces it when it closes the link, about 0.3 s before the link is down). The
  earbuds skipped their connect chime and the playing stream stayed muffled until a new stream started. The claim now
  waits 1.5 s after a holder lets go (Mac `performClaim`, Android `HandoffController.claim`; Windows not yet). Do not
  remove this wait to win speed. Confirmed on real phone and Mac switches. A pause and play after the claim also
  fixed it; the owner did not want that.
* **2026-11-30, notification sounds switched the earbuds.** Mac: systemsoundserverd (alerts, notifications) and the
  CoreEQ equalizer counted as playing apps; they are filtered by `SoundFilter`. Android: `isMusicActive` is true for
  notification and UI sounds that apps play on the music stream. Playing now needs a media session in PLAYING
  (notification access), or sound that did not start with a notification, or 4 s of music (`AppRules.realPlaying`,
  notifications noted by `EarMediaListener`). Do not use `getActivePlaybackConfigurations`: on
  Android 17 it returns an empty list to apps, which stopped all switching. Never lower `minPlay` instead (mistake 11).
* **2026-12-01, changes of earbuds and random pause and play.** Several causes, fixed together on Mac and Android:
  1. Pair pick by "connected" alone kept the old pair for 2 minutes; a missing AirPods reading counted as "out" and
     flipped the Mac between both pairs every 2 to 4 s, pausing and resuming. Now one rule from the current pair with
     positive readings only (`AutoPair.pick`, `Earbuds.autoPick`), a 3.5 s confirm, 10 s between changes, the holding
     device's pair before "connected here", and no change while a claim or release runs.
  2. A change of pair read as an earbud removal: `HandoffCore.earbudsChanged` / `EarPolicy.newPair` make the new pair's
     first reading a baseline.
  3. AirPods beacon with status 0x22 and one bud's battery 0xF while both were in: a bud not reporting, read as "one
     out" (4 pauses in 30 s). Now unknown (`Beacon.parse`, `BeaconPick.inEar`). "Out" from the beacon must hold 1 s;
     the last reading stays 30 s when beacons stop, instead of flipping to unknown and sending a status each time.
  4. The Mac's connection check dropped for a moment with nobody taking the AirPods and paused as "lost the earbuds".
     `OwnerFilter`: a loss counts after 2 s, at once when EarHop let go or another device reports it has them.
  5. Both pairs connected: the sound went to the pair connected last. Mac `OutputRoute.follow`, Android
     `Claimer.makeActive` (hidden setActiveDevice; logged once and skipped if the phone refuses it).
  6. The 1.5 s settle before a claim also runs when a device held the earbuds in the last 3 s (a missed "let go").
  Covered by Mac self test checks and Android unit tests; confirmed by the owner on the Mac and phone. Windows not
  changed.
* **2026-12-01, a keyboard instead of the clipboard workarounds.** Android only lets the focused app or the default
  input method read the clipboard. EarHop Keyboard (`../earhop-keyboard`, GPL-3.0 HeliBoard fork, never copied into
  EarHop) is a default input method, so it hears every copy and hands it to `ClipKeyboardProvider`, guarded by the
  signature permission `com.earhop.permission.CLIP`. `ContentProvider.call()` is not checked against the provider's
  `android:permission`; the provider checks `checkCallingPermission` itself, keep that. Install EarHop before the
  keyboard: a signature permission defined after the keyboard was installed may not be granted until the keyboard is
  reinstalled. Method `clipAutoMethod` "keyboard"; it works only while EarHop Keyboard is the default keyboard.

* **2026-12-01, four connection slots dropped files from bursts.** Mac and Android used to start a TCP connection
  per shared file at once, and file receipts had no retry outbox. Each destination now has its own FIFO, with a
  5 s connect deadline, 30 s inactivity timeout and a 15 s receipt deadline that starts after writing. A failed or
  unconfirmed attempt retries after 5 s and then 15 s. Each retry resolves the current Wi-Fi route and encodes a
  fresh header with the original delivery ID. Android keeps a private staged source for manual Retry until all
  destinations confirm or the app process starts a new staging session.
* EHF1 framing is unchanged. Receivers verify the declared byte count and save before sending the existing encrypted
  acknowledgement over Wi-Fi. Incoming IDs are tracked by sender for the lifetime of the app process. A legacy sender
  that cannot declare a byte count must update or share from a source with a known size. Active queues do not persist
  across app restarts.
* Ran the Python protocol self test, Mac self test, 153 Android unit tests and 184 Windows core checks. Tests cover
  FIFO and peer isolation, incorrect and duplicate receipts, retry scheduling and exhaustion, manual retry,
  duplicate receive admission, and ten encrypted streams over loopback with a separate early-terminator rejection.
* Installed the Mac app and signed Android release on the connected phone with existing app data preserved. On the
  real devices, sent 10 mixed files each way over Wi-Fi with a 16 MiB file per batch. Both senders confirmed 10 of 10,
  each receiver saved exactly 10, and all 20 SHA-256 hashes matched. Live interruption and retransmission were not
  exercised. Rebuilt the Mac DMG and copied the signed APK to dist.

* **2026-12-01, file transfers visible while sending.** The Mac popover shows live percentages and surfaces active
  and failed transfers, with a control to reveal the full list. Android has a File transfers card at the top of Settings.
  Share keeps its URI grants while a preparation sheet shows a horizontal meter, then returns to the source app.
* Cancel stops the socket or receipt wait and suppresses automatic retries. The next file to that peer starts after the
  previous sender stops. A recipient that had already saved the file keeps it. Resend keeps the failed transfer's ID,
  and Android releases its staged source when all destinations either confirm or are cancelled.
* Checked Mac popover snapshots in light and dark mode. On the connected Android phone, verified the preparation meter
  with ten files, resent a failed file after Wi-Fi returned, and confirmed that cancelling an active 96 MiB send left
  no final file on the Mac. Both platforms cover cancellation and retry in automated checks.

* **2026-12-01, plain-text clipboard offline.** Keep Bluetooth LE primary in Both mode. Text queued while the peer is
  missing stays in memory for up to five minutes, with attempts per reachable peer and encrypted acknowledgement.
  A new copy replaces the previous pending text. Recipients apply text on the clipboard thread before acknowledging it,
  and discard stale same-sender text. Android's trusted default keyboard does not use the old post-paste suppression
  window, so copying immediately after pasting a received item works. Signature permission and the sensitive-copy opt-in
  still apply. Bluetooth text and receipt failures get short backoff, except explicit pairing failures. On Mac each
  peer has its own GATT connection and deadline, so a stalled device cannot block the others.
* Final builds passed the full automated suite. On the Mac and attached phone, turned off phone Wi-Fi and verified
  four short-text round trips, exact 70,000-byte text in both directions, and latest-copy recovery after a Bluetooth
  interruption in both directions. With phone Bluetooth off and Wi-Fi back on, verified text both ways over Wi-Fi.
  Restored both radios and left clipboard images off on the tested devices.

* **2026-12-02, Android navigation.** Transfers is a destination in the bottom bar with a system document picker, a queue, and session history. It uses the same authenticated ShareActivity flow as Android Share and the file-progress notification routes here. Earbud switching controls live on Buds. Settings links to feature screens and groups app-wide controls. Existing preference names and transfer states are retained.

* **2026-12-02, Android share preparation UI.** `ShareActivity.showPreparation` uses a card-sized floating window with Android 12+ compositor background blur, a lit rim, and a solid fallback when cross-window blur is unavailable. The window samples the source app and keeps the meter and text sharp. Public Android APIs provide blur across apps. Refraction and chromatic dispersion require access to backdrop pixels that this share window does not have. Progress measures files checked for staging. The existing transfer notification reports network sending separately.
* **2026-12-02, Android floating navigation.** `NavGlass` reuses the visible page sample for both lenses. Android 13+ draws blur, refraction, and a responsive rim with AGSL. Older devices use a solid surface. Dragging the active highlight previews tabs and commits on release. A cancelled gesture restores the current tab. The Transfers history header wraps its action and reserves a gap before the first item.

* **2026-12-02, keyboard editing and review.** The correction strip validates the current word and cursor before Undo or Always keep. The keyboard stores one bounded, validated plain-text edit for Undo and falls back to the editor shortcut when it cannot restore that edit. The pinned clipboard search and offline dictation review share an editor panel inside the IME touch region. The launcher component defaults to disabled and the input-method settings component stays available.

* **2026-12-01, copied files stay on the clipboard.** Clipboard-originated files use the encrypted `clip-file`
  stream kind so an older receiver cannot silently save them to Downloads. One batch ID groups files from a single
  copy. The receiver acknowledges after applying native file URLs on Mac or read-only content URIs on Android.
  The clipboard uses private cache storage. Explicit sends retain the `file` stream kind and save to Downloads.
  The installed builds passed live tests for images and two readable clipboard files in both directions, with no
  Downloads copies. An explicit Android send reached Mac Downloads and preserved the Mac clipboard.

* **2026-12-01, keyboard clipboard privacy and explicit sends.** The signed keyboard bridge carries bounded UTF-8
  through a read-only file descriptor on new builds. The **Sync sensitive copies** preference allows copies explicitly
  marked sensitive when the default EarHop Keyboard or focused clipboard activity can read them. The legacy shell
  helper retains its sensitive-copy filter. **Sync copied files** uses the Wi-Fi transfer queue, and single Android
  clipboard images use the image route. Keyboard history version 4 rejects new sensitive copies,
  removes a matching saved text when Android marks it sensitive, and preserves legacy history locally without
  granting permission to send it. Clear history is a confirmed action in keyboard Clipboard settings. Retention and
  automatic sync remain separate. Explicit keyboard sends use a FIFO per peer, while automatic sync keeps the latest.
* Tested on the installed Mac and Android builds with a synthetic marked six-digit copy and concealed Mac text.
  Both stayed local with the switch off and synced over Bluetooth with phone Wi-Fi off after enabling it. Also
  verified images in both clipboards and matching file bytes in Downloads in both directions.
* Clipboard text carries an optional encrypted causal reference to the previous received clip. A stale retry now
  receives a separate rejection instead of an applied receipt, while a duplicate that was actually applied can be
  acknowledged again. Test Sync is an encrypted nonce round trip that does not touch the clipboard. The keyboard
  shows waiting or an actual receipt, and wake or unlock starts a quiet link check.
* Live on the connected phone and Mac, ordinary short text passed in both directions without Wi-Fi. The keyboard
  hid a marked test clip from history and did not auto-send it. The keyboard test reported a round trip without
  changing either clipboard. Two explicit selections queued while disconnected and arrived in order after Bluetooth
  returned. A newer Android copy won over an older Mac copy after reconnection. Exact 70,000-byte text also passed
  both ways without Wi-Fi. The full app tests and six keyboard
  bridge tests passed. The Mac sleep/wake transition was not exercised on hardware.

## 8. What is built (feature list)

Both apps: handoff, call priority, safe mode, quiet hours, Wi-Fi list, volume profile per device, device priority editor, handoff history with undo, ignored and preferred apps (Android, needs notification access), Wi-Fi/BLE/mDNS transports, onboarding wizard, theme and accent colours, accessibility labels, earbud profile switch (AirPods or Galaxy Buds2 Pro), AirPods battery and case battery, Galaxy Buds controls (noise, equalizer, touch, quick connect, safe find my Buds). Android only: quick settings tiles Take and Release, home screen widget, long press app shortcuts, glass UI with AMOLED black dark mode, optional root. Mac only: menu bar battery, global hotkey (Control Option Command E), Copy log button, launch at login.

## 9. Known problems right now (the reason for this brief)

The user reports the apps still do not perform properly. Most recent reports, in order:

A. (Fixes 14 to 17 applied 2026-10-27, untested on hardware.) Mac to Android switch with Buds2 Pro was slow, the Buds disconnected from the Mac, audio paused, then the Mac audio resumed without Buds, and pausing on the phone made the Buds jump back to the Mac. Fixes were applied for the Mac side (sections 7.11 and 4 `claimBlocked`, faster release at 0.4 s) but NOT confirmed by the user.
B. Android phone not claiming when the user plays. Fix applied (7.10) but not confirmed. No Android log has been seen for this since the fix. The Mac log only shows the Mac's side.
C. Auto switching between Mac and Android still unreliable; pause behaviour still not right. Treat these as open.
D. One-bud removal pause works on the Mac with Buds, but resume was unreliable before the playing detection fix; unconfirmed after.
E. Buds controls (noise, EQ, find, battery card) are brand new and completely untested on real Buds.

Suspects worth checking first:
- Race at handoff: the phone's claim timer (1 s) versus the Mac's release timer (0.4 s). The Buds may take several seconds to leave the Mac, and the phone's connect attempt can fail during that window; check Android's 6 s wait loop and the single retry.
- Peers flapping: the Mac log shows `peer: phone went quiet` then `joined` every few minutes. A fresh peer needs a packet within 5 s. If the phone goes quiet at the moment of the switch, neither device sees the other's playing flag.
- Playing detection accuracy on both platforms (Mac uses per-process output list via `kAudioProcessPropertyIsRunningOutput` on macOS 14.2+, falling back to device-running; Android uses `AudioManager.isMusicActive` and optionally media sessions).
- The Samsung wear channel on the phone and the Mac competes with Galaxy Wearable and with Quick connect.
- The Mac media key depends on Accessibility. Check the log for `media key blocked`.
- Android `claimBlocked` could keep a device blocked if `isMusicActive` stays true (some apps hold audio focus), which would also look like "not claiming".
- Samsung Quick connect on the Buds can move the Buds on its own.

## 10. How to build and test

Mac:
```
cd ~/Desktop/EarHop/earhop/mac
swift build -c release
EARHOP_NO_BT=1 .build/release/EarHop --selftest      # prints "selftest OK"
bash build_app.sh                                      # installs ~/Applications/EarHop.app
open ~/Applications/EarHop.app
```
Tools installed: blueutil (/opt/homebrew/bin/blueutil), openjdk@17, gradle, Android SDK (platform 34, build tools 34.0.0, emulator, AVD `earhop_test`).

Android:
```
cd ~/Desktop/EarHop/earhop/android
export JAVA_HOME=$(/usr/libexec/java_home -v 17)
./gradlew -q assembleDebug testDebugUnitTest
cp app/build/outputs/apk/debug/app-debug.apk "../dist/earhop new.apk"
```
Unit tests: HandoffSimTest (13), EarPolicyTest (13), AutoGateTest (4), BudsProtocolTest (18), 48 in total. Mac self test includes 13 simulator timelines, Buds frame fixtures and packet security checks. Everything: `bash tests/run.sh` (Python, Mac, Android). The emulator `earhop_test` boots headless with `emulator -avd earhop_test -no-window`; the new APK starts there without crashing (light and dark checked on 2026-10-27).

The emulator (`earhop_test`) has no Bluetooth adapter, so it only verifies UI and crashes. All handoff, Buds, root and BLE behaviour needs the real devices.

## 11. How to debug (what to ask the user for)

1. Mac log: `~/.earhop/earhop.log`, or the Copy log button (popover or Settings > Log). Look for lines starting `claim:`, `release:`, `pause:`, `resume:`, `info:`, `peer:`, `buds:`, `blueutil`, `transport:`.
2. Android log: the app's Copy log button (Activity card). Look for `handoff:`, `claim:`, `peer ... playing=`, `state:`, `buds:`, `root:`, `owner:`.
3. Ask the user to run one scenario while collecting both logs with timestamps: Buds on Mac playing, then start audio on the phone, note the wall clock time, then pause on the phone. Compare, line by line, when each side saw the other's `playing`, when the Mac released, when the phone attempted `connect`, and when ownership flipped.
4. Verify the clocks of the devices are within a few seconds (messages older than 30 s are dropped).
5. Check Mac Settings > Handoff and the Android "Automatic switching" card for stray settings (auto off, quiet hours, Wi-Fi only, ignored apps, volume profile).

The Mac config is `~/.earhop/config.json` (do not paste the `secret` anywhere). Relevant keys: `liveMode` (must be true to act), `earbuds` (airpods or buds), `budsAddress`, `airpodsAddress`, `priority`, `pauseWhenOneOut`, `ignoredApps`, `cooldownSeconds`, `debounceSeconds`, `quietSeconds`, `minPlaySeconds`.

## 12. Not done and not verified

- Everything from items 14 to 24 in section 7 is verified by tests and builds only, not on the real Mac, phone, tablet, AirPods or Buds. The first real check should be the Mac to phone and back scenario in section 11 with both logs.
- MediaRemote explicit pause and play on recent macOS (item 19). Watch for `media: explicit commands work on this Mac` or `had no effect`.
- Galaxy Buds frame checksum rule against real frames (watch for `buds: frame checksums verified`).
- The research repositories named in CLAUDE_OPUS_INTEGRATION_BRIEF.md were not consulted yet; no external code is in the project.

- Language support, Windows or Linux agents, firmware flashing (deliberately skipped), the Linux-only codec control from the Buds project.
- Instant one-bud detection for AirPods on Android (needs root and a patched Bluetooth stack, not feasible).
- BLE fallback and mDNS discovery between real devices.
- Root connect and release on the Tab.
- Buds noise, equalizer, find my Buds, battery on real hardware.
- Stable verification that the Accessibility prompt now appears and sticks after the signing change.
- Any end to end handoff reliability testing after the late fixes in section 7.
