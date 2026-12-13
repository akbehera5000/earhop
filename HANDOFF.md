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

### 2026-12-14 · Windows Portal integration

Windows 1.4.19 merges the Portal 1.4.13 tag with Windows 1.4.18. Keep the addressed release from HandoffAction.Release.To through ConfirmedRelease, including Buds call retries. Use the single authenticated HandoffRelease decoder. Check both the selected output and the Buds microphone session before accepting a stereo route. The fit test is a sibling of the Buds controls and must hide when switching to AirPods.


### 2026-12-13 · Portal discovery with multiple peers

Single-peer checks previously hid both Mac targets and only the Mac sent discovery offers. Android now probes from signed Wi-Fi status even in Bluetooth-only switching mode. Both platforms answer targeted offers and keep only eligible Wi-Fi peers heard in the last 12 seconds. Freeze the sorted target list when a drag starts and recheck the named destination on release. Verify zero, one and two peers. Samsung My Files supports global drags while DocumentsUI can hide overlays.

### 2026-12-13 · Portal speed and remaining time

Each endpoint measures its own bytes using monotonic elapsed time. Start with the first valid sample, then blend 30% of each new reading into the previous rate. Reset on each attempt. These values stay out of the transfer journal and wire format.

### 2026-12-13 · Two-way portal cancellation

Send edge-cancel as a targeted encrypted control with the local row ID. Outgoing rows use the file UUID and receiving rows use in:<sender>:<UUID>. Validate the target and peer before cancelling a portal row. Abort the local stream and leave cleanup to the existing staging path. A receiver cancellation must stop sender retries as well. Test both buttons in both directions.

### 2026-12-13 · Portal progress

Use the existing half-second receiver callbacks and a validated edge route. Key progress to the incoming transfer. Skip quick copies, clipboard files and ordinary sends. Start the three-second action timer only after saving. Verify with a large file in both directions and compare checksums.

### 2026-12-13 · Clear Mac transfer history

FileDelivery.inHistory scopes the list and the confirmed removal together, including collapsed rows. Keep pending retries in Needs Attention. Clear only the journal rows, never the files or the live duplicate tracker.

### 2026-12-13 · Edge sharing

Launch with `open -gj /Applications/EarHop.app` after quitting, wait for peer discovery and drag selected text to either edge without opening the menu. Both drop panels and the incoming panel need `canHide = false`. Setting only `hidesOnDeactivate = false` leaves them hidden at launch. Keep the app itself inactive. Drag a file back twice and check that the whole Open button fits after the animation. Size the window before attaching the new hosting view so the 480 × 300 animation does not determine the 330 × 100 card layout.

Finder can advertise only NSDragOperation.generic for file URLs. Accept it for both files and text, prefer copy and reject move-only or delete-only drags. Edge offers and replies are targeted Wi-Fi control frames. File drops use the normal queue with an optional edge position in the encrypted after field. Reserve clipboard batches for clip-file. Edge text is separate from automatic clipboard sync. Never install a competing global drop target alongside the test app. On Vivo the glass window must have full alpha to prevent unblurred text leaking through. Use screen coordinates for the settled card and attach content before requesting blur. Android share grants expire after staging, so sent history uses an evictable private cache link. Mac history stores the original URL independently of staging. Legacy sends without source references cannot be reconstructed safely.

**2026-12-13, three-device explicit file sharing audit.** Mac 1.5.11, Vivo 1.5.10 and Tab 1.5.11-tablet each sent a unique PNG to the other two devices through the normal Send picker. All six sends were confirmed and saved bytes matched their sources by SHA-256. Both Android-to-Mac notifications opened the exact file in the Mac's registered image viewer. Vivo and Tab notification taps reached their native image choosers, and the owner confirmed the image rendered on both after selection. The full automated suite passed. Large-file throughput and live cancellation or restart during transfer were outside this run. The consolidated Windows implementation brief is in `docs/WINDOWS_CODEX_HANDOFF_FINAL.md`.

**2026-12-13, Buds2 Pro route confirmation on the Tab S7+ (1.5.11-tablet).** Both earbud profiles now use the tablet's selected media output check before completing a media handoff. The Mac-to-Tab live Buds2 Pro claim reached A2DP first, then confirmed the media route about 650 ms later. EarHop reported success only after confirmation, 6.261 seconds from claim on the first attempt. The signed tablet APK installed in place and the repository suite passed.

**2026-12-13, three-device clipboard audit.** Mac 1.5.11, Vivo 1.5.10, and Tab 1.5.11-tablet exchanged exact plain text across all six directions over Bluetooth while in combined mode. One Tab acknowledgment failed during Bluetooth setup and succeeded on retry about 3.4 seconds later. With Vivo Bluetooth disabled, a Mac copy reached Vivo over Wi-Fi and the reverse copy reached the Mac over Wi-Fi. The first fallback probe took nearly ten seconds to arrive, around the time Bluetooth was re-enabled. After a second test with both Vivo radios disabled, only the newer of two Mac copies appeared in the Vivo logs after reconnect and the exact newer text pasted. The original Mac pasteboard and enabled radio states were restored. No clipboard code changed in this audit.

**2026-12-13, AirPods route confirmation (Android 1.5.10, Mac 1.5.11).** The Tab S7+ checked Bluetooth ownership before completing a normal media claim. The live Vivo-to-Tab trace showed a successful claim while the selected output had yet to move. The tablet now waits for a stable selected AirPods media route and can ask the existing A2DP router to activate it if playback remains on the speaker. After a tablet releases, an ordinary Android AirPods media claim with no connection after 3.6 seconds in its first attempt can issue its one retry early while A2DP is still connecting. The second attempt retains the full window. macOS keeps the last reported case level through up to three seconds of missing owner updates, or eight seconds while an AirPods handoff is active. That grace period only applies to the case display.

Installed retest: Tab to Vivo reached verified stereo in 3.600 seconds on the first attempt and did not use the early retry. Vivo to Tab confirmed its selected AirPods output in 5.034 seconds on the first attempt. Tab to the updated Mac reached verified stereo in 3.641 seconds on the first attempt. Mac to Tab confirmed the output in 10.411 seconds, on its second Bluetooth attempt. The tablet reported success after route confirmation in both incoming tests. The repository suite passed, including 229 Android tests.

**2026-12-13, Galaxy Buds2 Pro audit on the same builds.** The Vivo and Tab opened the Samsung status channel and received checksum-verified wear reports. The Tab showed both Buds in-ear and its 60% case report reached the Mac along with both bud levels. The Tab confirmed Ambient Sound and the return to Noise Cancelling. A paused-media ear-tip test returned Good fit for both sides. First-attempt moves were Vivo to Tab in 4.225 seconds to selected output, Tab to Mac in 4.397 seconds to verified stereo, Mac to Vivo in 5.561 seconds to verified stereo, and Vivo to Mac in 5.093 seconds to verified stereo. The Tab logged a privileged adapter route rejection and recovered through its A2DP path. The Buds tablet path still completes Bluetooth ownership before doing its final output check. No premature success was observed in that tested move. A separate call, a charging cycle, and fresh hardware checks of the other advanced controls were outside this retest.

**2026-12-13, tablet AirPods and clipboard recovery (1.5.9-tablet).** On the installed 1.5.6 tablet, control attempts timed out after the media connection had already dropped. The client now selects the connected AirPods and retires the socket when the local media link drops. Bluetooth clipboard sends distinguish a completed, failed write from an unpaired write that reached its idle deadline. The existing pairing backoff still applies to explicit authentication errors. Bluetooth LE handoff and the separate clipboard transport preference are preserved.

On the installed 1.5.9 tablet, direct reports included both AirPods' battery and wear state. Transparency and Noise cancelling were both confirmed by the AirPods. Disconnecting and reconnecting in Android Bluetooth settings reopened the direct channel. An automatic tablet-to-Mac move reached verified stereo on the first attempt in 4.820 seconds from the Mac claim. The tablet and Mac exchanged text over Wi-Fi in combined mode. The tablet received a copied image and a byte-identical clipboard file from the Mac. The file stayed in the clipboard cache. The tablet paired with the Vivo. The Mac's Bluetooth clipboard link still needed pairing after the first retest.

**2026-12-12, Vivo handoff and transport recovery (Android 1.5.8).** Apply the same release settle evidence as macOS on each poll. On phones, start the AirPods stereo probe as soon as A2DP connects and retain the existing stable selected-route requirement inside the probe. The Tab S7+ media confirmation path is unchanged. Keep a call pending up to 12 seconds after ringing when the AirPods media request was accepted or the media link is already connected. An ended call cancels the attempt and A2DP ownership alone cannot confirm call audio. The Bluetooth queue now replaces superseded snapshots per peer and prioritizes release, pin and move controls. Network changes invalidate cached interface checks and TCP falls back to subsequent reachable addresses after a send fails. Cache an adapter-level permission denial for the life of the speaker router and retain A2DP route verification. On the installed Vivo release, AirPods media reached confirmed stereo on the first attempt in 7.305 seconds. The WhatsApp call route confirmed on its first attempt in 17.171 seconds from the claim, and the owner confirmed Mac playback resumed after hang-up. A2DP verified speaker playback with both buds out and earbud playback on reinsertion without a second adapter denial. The Vivo received and acknowledged a Wi-Fi test file on the first attempt with matching checksum, and the built-in clipboard test got a Bluetooth reply from the Mac. Network changes during a transfer and the tablet variant were not exercised live.

**2026-12-12, live Mac handoff follow-up (1.5.8).** During a worn Vivo-to-Mac move, the 1.5.7 release settle followed the fresh owner report, but the action worker cancelled as playback stopped immediately after Core Audio selected the new route. The next claim reached stereo. Remove the worker's shortcut based on the latest generic system-defined key event and an instantaneous playing sample. The core's sustained-quiet cancellation already covers playback stops while allowing the route to rebuild. The installed 1.5.8 passed both AirPods directions against the existing Vivo build. The Mac reached stereo on the first claim in 8.027 seconds and the Vivo in 7.104 seconds. The owner confirmed the return sounded clean. The Mac-to-Vivo test file sent on 1.5.7 was acknowledged on the first try and matched the source checksum. The shared idle dwell is covered in the Swift, Kotlin and C# suites. The Tab, Windows desktop, Buds2 Pro and an intentionally delayed transfer receipt were not retested live.

**2026-12-12, Mac handoff cancellation and transfer retries (1.5.7).** Core Audio can retain a disappearing endpoint ID after its properties are unavailable. Treat that output as unknown, give transient output changes 0.5 seconds during a pending claim, and record the actual cancellation reason. An actual external output still blocks a new claim. Reconsider the AirPods settle time as a release arrives: 0.75 seconds after a verified release, 1.25 seconds for a fresh same-pair owner status reporting release, or 2.25 seconds if the holder went quiet. This precedes the existing selected stereo and in-ear checks. The unworn idle dwell now starts no earlier than the current connection, preventing an immediate repeated release on reconnect. The Kotlin and C# cores carry the same dwell rule. Mac Bluetooth coalesces periodic full snapshots per peer, does not count Bluetooth power-off against individual peers, and uses normal backoff for text if that peer has a Wi-Fi path. File logs distinguish a write failure from an expired receipt and the Mac accepts a late receipt during the retry delay.

**2026-12-09, late release after an unsolicited reconnect (1.5.6).** In the reverse AirPods test, the Mac briefly took the AirPods before receiving the Tab's Bluetooth release report. Its ownership transition missed the handoff marker and treated the connection as deliberate. The Vivo reported a timeout before its original connection completed. When the matching old holder's release arrives within five seconds of an unsolicited idle connection, and another peer's media request predates that connection, the shared cores now apply the same yield path as when the report arrives first. Confirmed local wear and pin priority still apply.

**2026-12-09, wear-resume arbitration (1.5.5).** The Tab stayed on its speaker when the Vivo reported both AirPods out. After reinsertion, the Tab sent media intent, but the Vivo resumed its wear-paused player before the intent could settle and treated its own resume as newer playback. The shared Android core and Mac core now give a reachable same-pair peer 2.5 seconds from confirmed wear to report its media intent. The owner keeps its wear pause while a fresh, newer request is eligible to take the pair or a release is in progress. With no request, the previous local player can resume. Local pin and standalone wear resume keep their behavior. For macOS AirPods, Apple still manages native Automatic Ear Detection. Live AirPods test at 09:39–09:40 IST: the Tab held on its speaker with both out, the Vivo released without resuming on insertion, and the Tab selected its earbud output. The Mac automatically picked up the pair briefly and yielded. The Tab completed after one retry in 12.2 seconds from its request. The owner confirmed the audio sounded clean.

**2026-12-09, wear-gated switching (Mac and Android 1.5.4, Tablet 1.5.4-tablet).** Automatic media and call moves require a fresh current-owner in-ear report or, without an owner, trusted local wear for the active pair. Both-out or unknown leaves the requested audio on its existing output. The owner only releases automatically for media or calls when it has local trusted wear. An existing automatic claim can bridge up to 15 seconds of disconnect or initial report delay. A holder's trusted out-of-ear report cancels it. Explicit Take and Release bypass wear and keep the existing pin rules. Mac and Vivo continue to confirm stereo. The Tab keeps its own Vector module and ordinary media connection check. The consolidated Windows brief carries these rules.

**2026-12-09, dedicated EarHop Tablet (1.5.3-tablet).** Build with `cd android && ./gradlew -PearhopTablet=true assembleRelease testDebugUnitTest`. This produces a distinct tablet APK using the existing package and signature to preserve the enrolled tablet's state. The ordinary Android build excludes the Vector entry and native library. The tablet's integrated module is opt-in through Settings → Compatibility and scopes only to `com.android.bluetooth/0`. It requires Vector API 102, model SM-T970, Android 13 and the validated T970XXS7DXH1 Bluetooth APEX build ID. It negotiates Basic mode only for the matching outgoing Classic AirPods control socket. Bluetooth authentication, unrelated L2CAP channels, advertising and the Buds2 Pro RFCOMM control path retain their platform behavior. Disable EarHop Tablet in Vector and restart Bluetooth to roll back the native compatibility change. Advertising status and the direct AirPods report remain separate. EarHop and Nearby Sharing both received advertising capacity errors with LibrePods absent. The tablet retries at a reduced rate when Android reports this and keeps scanning. Existing transport preferences are preserved. The final tablet APK received live left/right battery, both-in-ear and confirmed Transparency/Noise Cancellation on the connected AirPods. The Mac received the tablet’s BLE ownership report after the Bluetooth restart. The standard APK was verified to exclude the Vector module. Galaxy Buds2 Pro control code remains shared. The paired Buds did not establish a live link during this test.

**2026-12-09, handoff priorities and release recovery (Mac and Android 1.5.2).** A local or reported same-pair pin outranks calls, and calls outrank media. Keep explicit Take and Release and call-end return to the exact interrupted player. Moved to notices are informational. Reject reverse commands from old peers. Ordinary Mac and Vivo media claims verify selected stereo or an A2DP stereo probe. Tab S7+ keeps its ordinary media link check in this APK. A separate tablet app and Windows parity are follow-up work. The Mac can accept an explicit Bluetooth disconnect after audio leaves the earbuds even if Core Audio still lists them, and briefly filters that stale ownership. The receiver continues waiting within the same bounded window if a new holder appears. Release and pin messages follow the switching transport. AirPods release notices repeat briefly if a receiver has yet to report ownership. Vivo can request the call profile once while retaining actual call-route confirmation. Live all-device handoff, both pairs, audible transition quality, and call-route timing remain to be checked.

**2026-12-08, ordinary media handoff (Mac and Android 1.5.1).** Supersedes 1.5's tentative reconnect wear gate. The normal claim uses a confirmed Bluetooth connection and requests output without requiring a stereo format check. A move banner still requires the earbuds to be the selected output. Keep the requester visible during a short route-related playback gap and recheck the current holder before connecting or retrying, using one bounded release window. An idle device that gets an incidental connection can yield without a wear report, verify release, and retry once while the requester is still active. Keep call priority, exact-player call resume checks, wear pause/resume, and speaker fallback.

**2026-12-08, reconnect on playback (Mac and Android 1.5).** Keep the 1.4.47 wear rules for handoff between reachable devices. After the selected pair's last owner report expires, sustained media on the built-in speaker can issue one connection request if local wear is unknown and the pair is already bonded. The existing control channel supplies a fresh wear check before requesting or confirming stereo. Cancel if an owner reappears, a call takes priority, playback stops, or the output changes. Roll back the route and release the tentative link on failure. Mac and Android may briefly activate a system-selected Bluetooth route during connection before EarHop can restore the speaker.

**2026-12-08, Android phone media handoff without a wear report (Android 1.4.49).** Android applies the same ordinary playback policy as the Mac and Tab S7+ on phones. An unknown wear report from a tablet holding the pair no longer stops the phone from requesting it. Pinning, selected output, ownership, stereo confirmation, call checks and wear-based playback still use their existing logic.

**2026-12-08, Mac media handoff without a wear report (Mac 1.4.48).** The Mac uses the same ordinary playback policy as the Tab S7+ for taking and yielding AirPods and Galaxy Buds. A missing or out-of-ear report does not cancel a media claim. Call priority, call return, pinning, output checks, wear pause and resume, and speaker fallback keep their existing rules. Peers still apply their own switching policies.

**2026-12-08, Tab S7+ media handoff without a wear report (Android 1.4.48).** The SM-T970 bypasses the wear gate for taking, yielding, and cancelling an ordinary playback handoff. It still publishes real wear readings and uses its existing output and peer ownership checks. The other devices retain their original policy, including their right to keep an active connection. Calls, call return, wear pause and resume, and speaker fallback retain their existing checks.

**2026-12-07, synchronized earbud illustration (Mac and Android 1.4.47).** Use the selected pair's current owner for wear and routed playback on both screens. Ordinary signed status handles both worn, both out, and play/pause. The optional authenticated picture message carries exact per-bud placement and a pause correction where available, expires after 16 seconds, prefers Wi-Fi and uses the existing Bluetooth control path when needed. Newer ordinary wear/stop reports override stale detail. The message never changes handoff decisions. The Mac uses a matching Now Playing session when available to stop waves on pause. Both renderers use the same response timing, and Android separates the buds and their rings farther from the case. The full suite passed. Signed builds were installed on the Mac and Vivo. Inspected Mac peer-playback snapshots and the connected, idle AirPods on the Vivo. The Mac also logged the Vivo’s live wear and idle status. A complete physical playing, pause and one-bud sequence across both hosts remains unverified.

**2026-12-07, disconnected earbud illustration (Mac and Android 1.4.46).** Both illustrations move the buds toward the slots, fade them from view and present one closed silhouette when no device holds the pair. During a claim or release, keep the existing placement rather than closing the case between hosts. The model feeds the same battery data into the controls. The signed updates were installed on Mac and Vivo. Inspected light and dark Mac snapshots for AirPods and Galaxy Buds, and the disconnected AirPods illustration and accessibility label on the Vivo. The full suite passed. Live transitions were not timed.

**2026-12-07, owner-reported wear for handoff.** The current owner shares wear using the existing authenticated status frame. While a fresh matching owner exists, its reading decides media eligibility on the receiving side and the owner releases based on its own trusted wear. A receiving device no longer vetoes that decision with its local beacon. A claim armed from the owner can carry that wear evidence across the disconnect gap on Mac and Android. A fresh owner reporting both out blocks a switch. No owner falls back to local wear and existing bootstrap rules. Manual Take remains independent. Windows sends wear changes immediately over UDP as well as Bluetooth and uses owner wear in its core. The Windows laptop’s local WPods integration remains the source of its direct data. The full suite passed, including 215 Windows checks, and Windows cross-built on the Mac. Signed 1.4.45 was installed on the Mac and Vivo and the peers rediscovered each other over Bluetooth. Live wear handoff and the rooted tablet remain unverified.

**2026-12-07, Tab S7+ late manual AirPods connection (Android 1.4.44).** The SM-T970 completed a manual Bluetooth connection about 3.5 seconds after the final normal polling window expired. Allow 4.5 extra seconds only on the final manual AirPods attempt for this model after requesting a connection. Keep the existing ownership check, cancellation and automatic stereo handoff. Android Bluetooth also rejected advertising on the tablet before the update. EarHop and Nearby Sharing both received error 2 after cycling Bluetooth, so that failure extends beyond EarHop.

**2026-12-06, AirPods handoff rollback (Mac and Android 1.4.43).** Restored the Mac's retry-only output selection and Android's earlier connection confirmation and activation sequence. The Android 1.4.41 manual-pause protection stays in place. The new version allows an in-place update. The full suite passed, and both signed builds were installed and launched. Live handoff was not retested.

**2026-12-06, AirPods handoff audit (Mac and Android 1.4.42).** Prior successful logged claims took 6.0 to 8.0 seconds on Mac and 4.6 to 10.5 seconds on Vivo. Logs also showed an Android route timeout and playback cancellation. The Mac selects the available, verified physical stereo output on the first attempt when its built-in speakers are still selected. Android requests route activation ahead of the first A2DP probe, drops redundant connection samples and avoids reissuing connect while the target is already connecting. The existing stable-route confirmation, call priority and wear gates are preserved.

The full repository suite passed and the signed builds were installed on the Mac and Vivo. The Vivo received both bud levels, wear status, and the confirmed ANC setting over the direct channel. The Mac displayed the shared case reading and briefly hid it once during a Bluetooth LE peer interruption. That display behavior still needs a repeatable check. Claim times measure stereo route confirmation. Audible latency, crackle, and post-call return require listening tests on hardware.

**2026-12-06, Android AirPods wear resume (1.4.41).** Removed the six-second lookback that armed resume even after a manual pause. AirPods now use the existing session-specific wear pause and resume path used by Galaxy Buds. The player must report a fresh pause on the same track and session. Simulated manual pauses before either one-bud or both-bud removal stay paused, while active playback still pauses and resumes once. Signed Android 1.4.41 installed on the Vivo and the full repository suite passed. The user confirmed both live sequences worked.

**2026-12-06, Adaptive level mode gate (Android 1.4.40).** Vivo and AirPods Pro 2 reported 0 after attempted writes in constant Noise Cancellation. After the same pair confirmed Adaptive mode, the Vivo sent 50 and the AirPods reported 50 on AACP readback. Guard the slider and setter with confirmed Adaptive mode and display the protocol value as noise filtering strength. A live write of 76 returned 100, so the UI now sends only the three documented levels (0, 50 and 100). Installed 1.4.40 confirmed all three values from the Vivo UI on the live pair. Verified that the slider is disabled in Noise Cancellation, then restored the original mode and level. The full suite passed.

**2026-12-06, Adaptive Audio level (Android 1.4.38).** The Vivo wrote AutoANC Strength (0x2E) but received no setting update while the control socket stayed open. Reuse the bounded readback used for Conversation Awareness and one-AirPod ANC. Preserve the level request across the intentional AACP refresh and continue to display the reported value. The slider explains that the level is audible only in Adaptive mode.

**2026-12-06, AirPods handoff and one-AirPod ANC (Mac and Android 1.4.37).** Both devices had AirPods media claims that stopped after a failed first connection request. Allow one retry through the existing claim path, preserving call, removal, playback and peer-ownership checks. On the Mac retry, select the available AirPods stereo route if the built-in speaker is still selected. The Vivo firmware kept setting 0x1B but only reported it after AACP reopened. The Android setting path uses the existing timed socket readback for one-AirPod ANC, retains the request across that intentional reconnect, and commits only the AirPods report. Full and targeted tests passed. Signed Mac and Vivo builds were installed, and live AACP reports were observed on the Vivo. One-ear ANC and post-update handoff in both directions still need a live retest.

**2026-12-06, Mac Buds touch confirmation (1.4.36).** On SM-R510 revision 14, the touch acknowledgment carries seven Boolean values after the setting ID. The first is master enabled, followed by the existing playback and call gesture flags. The Mac accepts the complete verified reply or matching extended status. A short or malformed acknowledgment cannot change the UI. The wire test observed the full On and Off replies, while an immediate status poll did not produce an extended report. On installed 1.4.36, the Mac popover confirmed Off and On on the live pair, and the original On state was restored. The full test suite passed.

**2026-12-06, Mac Buds touch toggle (1.4.34).** The popover uses the same Galaxy Buds Touch controls command and readback as Settings. The row appears with a reported value and is disabled while a write is pending.

**2026-12-06, Galaxy Buds manual-pause ownership (Mac and Android 1.4.33).** A macOS output stream can stay open after Helium pauses, and acceptance of a MediaRemote Pause cannot prove it interrupted anything. For wear events, Helium and Chrome now pause a running media element through the existing browser automation and resume only the same marked element. Kaset requires a live player read. Other Mac players can receive an explicit Pause but are not resumed without player confirmation. Android no longer authorizes Buds resume from the six-second recent-play window. It targets the playing media session directly and checks the original session, track, and fresh paused timestamp before resuming. The call and AirPods paths retain their existing behavior. The full suite and signed Mac package self-test passed. The installed Mac and Vivo logs each showed one pause and resume when playback was active at removal and no Play on reinsertion in the manual-pause sequence.

**2026-12-06, incoming Galaxy Buds timing (Mac 1.4.32).** Live baseline from Mac playback detection to confirmed stereo was 7.4, 9.2 and 13.1 seconds. The slow trace included a 5.125-second native Bluetooth page timeout before the system retried. Ordinary incoming Buds media uses a 2.56-second initial page timeout and a single normal-timeout fallback after a reported failure, only if the Buds are still disconnected and the peer has released them. The Mac uses a 200 ms guard after an authenticated release from the actual holder and retains 750 ms when only ordinary ownership status is available. Wear protection, call return, and selected stereo verification remain in place. The full suite and signed package self-test passed. Mac 1.4.32 was installed alongside Vivo 1.4.28. Post-update hardware timing is pending.

**2026-12-06, Galaxy Buds speaker fade and wear resume (Mac 1.4.31).** The local speaker fallback fades the Mac’s built-in output over about 270 ms before returning to the Buds. It restores the speaker’s level after the route moves and does not copy the temporary level to peers. Wear resume requires active playback at removal and an accepted explicit pause in the default mode. A user playback action invalidates the pause ticket. The Mac uses the Vivo’s recent confirmed Buds wear report for up to five seconds across a fresh, authenticated release addressed to this Mac. A contrary wear report, owner, or call takes precedence. The existing Vivo release packet is sufficient. The simulator covers manual pause, automatic resume, and a directed release followed by route acquisition, expiration, or removal. The full test suite and the signed Mac package self-test passed. The installed Mac reconnected to the Buds and received live wear reports. Physical reinsertion and listening checks remain pending.

**2026-12-06, media route settling (1.4.28).** On the live Vivo-to-Mac Buds2 Pro path, the Vivo released and the Mac connected, but EarHop rolled the route back while audio was settling. During Bluetooth connection and route confirmation, the media core now allows up to four seconds without reported playback. Before connecting, the one-second playback-stop check still applies. Calls, confirmed removal and blocked or changed output still cancel immediately. Claim logs report the cancellation reason. The full suite passed. On installed 1.4.28, the Galaxy Buds2 Pro moved from Vivo to Mac on the first attempt with stereo confirmed after 4.1 seconds from the claim. The Vivo then retook the Buds and its active media track used the Bluetooth route.

**2026-12-06, speaker fallback and claim cancellation (1.4.27).** Media intent respects the local gate before it is sent to peers. Pending media claims cancel after sustained loss of playback intent or when a fresh call takes priority. The idle Mac checks the same wear evidence as other media release paths. Speaker routing distinguishes queued, cancelled, failed and verified requests, and retries a failed direction once while it remains eligible. The full suite passed, including simulated removal, reinsertion, cancelled routing, and the bounded retry. The installed Mac and Vivo completed 12-second and 24-second speaker samples respectively. The tests verified the selected route and did not measure audible glitches. Follow-up live testing with the Galaxy Buds2 Pro verified both directions on the Mac and Vivo with speaker fallback enabled. Both devices played from their built-in speaker when the Buds were connected and unworn, then switched back on reinsertion. The user reported clean transitions on both. The Mac logged the return about 1.5 seconds after first-bud wear. AirPods Pro 2 were not part of this live check.

**2026-12-06, protected speaker playback (1.4.26).** Media handoff requires stable, trusted wear and a compatible selected output. Media claims keep local playback and audio focus while connecting, try once per playback or confirmed reinsertion, and preserve the current player if the move fails. Call priority and manual take are independent. Connection loss only pauses playback that used the affected pair. Speaker fallback reacts to settled wear and the actual selected output, including before playback starts. Android uses its media output query on supported releases and can release the unworn pair when the OS refuses an in-place switch. Unverified routing does not count as success. The full suite passed. A 12-second Mac playback sample stayed on the built-in speakers across four route checks without a claim. A 24-second Vivo media stream stayed on the built-in speaker route without a claim or audio-focus request from EarHop. Vivo media was muted, so this verified routing rather than audible quality. Physical removal and reinsertion with the earbuds connected remains unverified.

**2026-12-06, explicit file transfers (1.4.25).** Mac and Android keep local transfer journals with saved-file locations and delivery IDs. Interrupted explicit sends become retryable after restart and start over from the staged source. Received copies remain deduplicated after restart, including when Android history is cleared. Clipboard transfers remain session-scoped. Both apps open received files from notifications and transfer history. Mac provides Show in Finder, and Android uses native viewer dispatch with a Downloads fallback and a scoped provider on Android 8 and 9. Discarding a failed send releases its staged copy when the other destinations finish. The full suite passed. On the installed Mac and Vivo builds, received PNG notifications opened the matching files, and replay after normal process restart did not save duplicates. Android history reopened its persisted file. A Mac send from the device picker reached the Vivo byte-for-byte and released its private staged copy after acknowledgement. Android 8 and 9 and interruption during a live send were not exercised.

**2026-12-06, clipboard history and keyboard (1.4.24 and EarHop Keyboard 4.2-earhop3).** Recent copied files keep in-memory references to the original Mac file or private Android cache. A missing file reports that it is unavailable, and file references are kept out of persisted pins. The keyboard uses a unique temporary clipboard label for attachment paste and restores only while its temporary item is still current. Selection mode replaces the regular keyboard clipboard heading and search controls with the selection toolbar.

**2026-12-06, AirPods Pro 2 reliability (1.4.23).** The phone now gives an already connected AirPods link up to five seconds for call audio and reconciles a late confirmed call route. macOS requires stereo evidence for stereo status and leaves call routing unverified. The Mac also scopes asynchronous switch errors to the earbud selection that started the operation. Android accepts only the known AACP wear values and chooses exact, shared, or estimated battery per bud. macOS keeps each battery value's source and uses an unknown timestamp for macOS getter reads. The case shows when EarHop last saw its level. Existing wire formats are unchanged. The audit observed call audio selecting the AirPods about 250 ms after the old Android deadline. Live call and charging retests remain pending.

**2026-12-06, Galaxy Buds2 Pro reliability on Mac and Android (1.4.22).** The RFCOMM parser drops bad-checksum status frames immediately, including its first placement report. Non-status frames retain the startup compatibility behavior. Automatic EQ restore reuses manual confirmation and a status poll, skips a preset already reported by the Buds, and only logs success on readback. Android scopes handoff errors to the attempted pair and clears them when the pair changes or the handoff succeeds. Shared Buds battery stays visible for up to 40 seconds from the last owner announcement, beyond the previous 10-second cutoff, with last-reported labels and without live charging indicators in that grace period. A release, switch to AirPods, or fresh replacement owner ends the grace period. No packet or switching-rule changes. Live validation of these fixes on paired hardware remains pending.

**2026-12-06, Android AirPods controls and battery care (1.4.21).** Chime Volume, stem speed/hold duration, swipe and Allow Off use the same confirmed AACP setting path. Turning Allow Off off removes it from Home and Buds selection, the quick tile and the mode-cycle editor. Custom EQ uses a separate validated report; the user requests support in the AirPods settings card, and an unacknowledged write can reopen just the control socket once for readback. See [PodTide's published protocol reference](https://github.com/Stormlyd/PodTide/blob/main/app/src/main/java/eu/darken/capod/pods/core/apple/aap/protocol/DefaultAapDeviceProfile.kt). Battery Care uses local exact reports, remembers learned rates per pair and part, and keeps notifications and estimation opt-in. It does not infer cell health or use shared or rounded battery to learn. Verify chime behavior, three-band EQ persistence, stem controls and charging notification delivery on the Vivo and Tab before making hardware compatibility claims.

**2026-12-06, AirPods status (Mac and Android 1.4.20).** AirPods status distinguishes a Bluetooth owner from a verified or selected audio route. The new authenticated `airpods-route` message expires after 20 seconds, and an optional `age=L:R` tail in AirPods `batt` preserves battery sample ages at the receiver. Case retains its existing timestamp. Mac reads connected model and firmware from System Information by paired address. Android uses the current audio policy route and the existing handoff media probe where available. This telemetry does not change claim, release or tablet compatibility. Windows integration remains in the Windows-local handoff.

**AirPods Ear Tip Fit Test investigation.** The Windows LibrePods reference uses a distinct AACP measurement exchange with an acknowledgment and an acoustic stimulus followed by per-ear seal and confidence results. The Android client does not yet receive or interpret those results. Prove the separate left/right results on the unrooted Vivo and on the Tab with its existing compatibility setup before exposing a control. The proof must include route and in-ear checks and cancellation on removal, call or disconnect. Source: [LibrePods Windows Fit Test state machine](https://github.com/raab-ing/librepods-windows/blob/main/windows/shared/fittest.h).

**2026-12-06, AirPods Pro 2 reporting (Mac and Android 1.4.19).** Android merges the components actually present in a power report, preserves true zero, distinguishes a disconnected part from an omitted part, and expires charging per component. Personalized Volume, Adaptive Audio level, and stem mode-cycle changes hold the last confirmed value until report or timeout. The existing Conversation Awareness readback remains in place. An optional `mode=...` field at the end of AirPods `batt` lets a fresh, active peer show a read-only confirmed mode. The Galaxy Buds wire format stays the same. macOS still owns local AirPods listening controls and wear playback. The Windows implementation is a separate handoff in `docs/WINDOWS_AIRPODS_PRO_2_HANDOFF.md`, including the owner's existing WPods bridge and both earbud profiles. Firmware display, case-open preview and Fit Test are follow-up work requiring real capability checks.

**2026-12-06, Galaxy Buds2 Pro touch gestures and fit test (1.4.18).** The verified SM-R510 report gives packed hold actions in byte 11 and edge volume in byte 32. Writes 0x92 and 0x95 use matching readback. Hold enable writes 0x90 and waits for the hold bit in extended status, preserving other gesture flags. Samsung pairs left/right Volume; when leaving Volume, the other earbud falls back to Noise controls. Fit test sends 0x9D with 1, accepts a verified 0x9E result for both sides only during a test, and sends 0x9D with 0 on completion, cancellation or timeout. The fit test checks both earbuds are worn and uses a 20-second timeout. References: [Galaxy Buds Manager protocol IDs](https://github.com/heyaaakash/galaxy-buds-manager/blob/7662e2f/Sources/Protocol/BudsMessageId.swift), [GalaxyBudsClient fit results](https://github.com/timschneeb/GalaxyBudsClient/blob/da9da27/GalaxyBudsClient/Message/Decoder/FitTestDecoder.cs). The automated suites and all builds passed. On revision-14 Buds2 Pro connected to the Mac, the edge volume setting confirmed On → Off → On. The Mac fit-test panel and connected controls were inspected. Physical gesture effects, fit results and live Windows/Android controls still need validation.

**2026-12-06, Galaxy Buds2 Pro sound controls (1.4.17).** Mac, Android and Windows add Ambient Sound level and noise controls with one earbud. Verified SM-R510 extended reports provide values at offsets 23 and 28. Commands 0x84 and 0x6F use the existing serialized setting confirmation and status refresh. Extra high is selectable only when an eligible report enables it. EarHop’s pause-on-removal behavior is independent. Protocol reference: [Galaxy Buds Manager](https://github.com/heyaaakash/galaxy-buds-manager/blob/7662e2f/Sources/Protocol/BudsMessageId.swift). On physical revision-14 Buds2 Pro connected to the Mac, the one-earbud setting confirmed Off → On → Off and Ambient Sound confirmed Medium → Low → Medium. The original noise mode was restored. All automated suites passed. Audible one-earbud behavior and live Android, tablet and Windows control changes were not verified.

**2026-12-06, Galaxy Buds2 Pro Voice Detect (1.4.16).** Mac, Android and Windows use the existing RFCOMM settings flow to send 0x7A (enabled) and 0x7B (5/10/15 seconds as indices 0/1/2). The controls require a verified extended SM-R510 report with the respective fields and retain the confirmed values until a matching response. If no reply arrives quickly, EarHop requests a fresh extended report. The Buds handle speech detection and audio effects. Protocol facts were cross-checked against [Galaxy Buds Manager](https://github.com/heyaaakash/galaxy-buds-manager/blob/7662e2f/Sources/Protocol/Decoders/ExtendedStatusDecoder.swift) and the [GalaxyBudsClient SM-R510 fixture](https://github.com/timschneeb/GalaxyBudsClient/blob/da9da27/GalaxyBudsClient.Tests/Buds2Pro/ExtendedStatusUpdateTests.cs). No reference-app code was copied. On physical revision-14 Buds2 Pro connected to the Mac, EarHop read Off and 10 seconds, then confirmed On and 5 seconds. The full automated suite passed. Audible timing and tablet/Windows hardware remain unverified.

**2026-12-06, Galaxy Buds2 Pro battery and controls (1.4.15).** Verified status frames update the battery timestamp. The compatible `batt` payload appends the reading age and whether the case level was in the latest report, so periodic sharing does not make old readings new. The case keeps its last level when the Buds report zero. The existing control panels retain the confirmed value until the Buds send a matching setting response; a timeout leaves the old value in place. Windows checks the battery sender against recent Buds ownership and sends the explicit pair identifier. Existing handoff and AirPods paths are unchanged. Live on the Mac and Vivo: the owner confirmed matching left/right readings and a successful listening-mode change from the Mac. The Mac also received battery readings after the phone took ownership. Protocol, Mac, Android and Windows tests passed. The tablet and Windows hardware were unavailable for this check.

**2026-12-06, Mac browser playback after a phone call (1.4.14).** The Galaxy Buds2 Pro returned with confirmed stereo, but MediaRemote did not supply the PID for Helium's paused video. EarHop now identifies a single playing media element in the Helium or Chrome tab found through the existing browser automation. After the call it requests Play only for the same element and source with a matching pause timestamp. This requires existing macOS Automation permission and the browser's Allow JavaScript from Apple Events setting. The Kaset and native player paths are unchanged. In a live Buds2 Pro call on the phone, Helium audio returned 0.4 seconds after the Mac confirmed stereo on the first attempt.

**2026-12-06, Galaxy Buds2 Pro verified handoff (1.4.13).** The source sends a fresh, signed release status directly to the intended receiver after it confirms disconnect. Updated clients accept the packet through the existing status ordering, and older peers still use ordinary status broadcasts. Mac gives Buds2 Pro teardown up to 2.5 additional seconds before reporting a release failure. Windows requires the selected multimedia endpoint to report stereo music format for a Buds2 Pro media claim, and retries a failed call-priority release up to twice. Existing Mac and Android post-call playback rules are unchanged. Hardware timing and Windows endpoint behavior need a live pass.

**Galaxy Buds2 Pro multipoint retired.** The Mac and Vivo each accepted the test registration, but the second connection displaced the first in either order. Turning off Quick Connect did not establish two audio links. Quick Connect was restored. The owner dropped the feature, and the prototype was removed from the Mac and Android source. EarHop continues to use single-device handoff for this pair.

**2026-12-05, remote Galaxy Buds battery flicker (Mac 1.4.12).** During a Vivo call, gaps in peer status outlasted the 5-second routing ownership deadline and hid the Mac battery display even while the phone still held the Buds. The popover, Settings and menu bar use the battery sender’s last reported ownership for up to 40 seconds. A release, a new owner or a pair change supersedes that report. Handoff, battery alerts and broadcasts still use their original freshness rules.

**2026-12-05, stereo voice typing controls (1.4.11).** The Mac pop-up and Settings use the same toggle. Android places the toggle in Wear & playback and exposes the preference to EarHop Keyboard 4.2-earhop2 through the existing signature-protected provider. The keyboard reads it when recording starts, selects the built-in mic, and checks the actual recording route before passing samples to its on-device recognizer. The setting is scoped to EarHop Keyboard dictation because Android's preferred input applies to the caller's recorder.

**2026-12-05, Android Conversation Awareness (1.4.10).** AirPods Pro 2 accepted the setting write but did not echo it. Requesting notifications again on the same socket did not produce a fresh report. Reopening only the control channel read the updated value, and the Vivo confirmed both Off and On in about one second. The UI holds the last reported value while waiting and shows an error if the confirmation is missing. The user confirmed Conversation Awareness worked in the live listening check.

**2026-12-05, verified earbud controls (1.4.9).** Android's battery card and illustration use the same reported percentages and charging flags. Recent peer readings and the retained AirPods case are labeled. The Android listening-mode selector updates from the earbud report. Advanced AirPods and Galaxy controls appear for settings that the connected pair reports. The Mac uses Control Center for AirPods listening modes because EarHop cannot confirm Mac-side AirPods commands.

The optional Mac Earbuds setting **Keep stereo during voice typing** selects the built-in mic when the AirPods are the selected stereo output and no capture is active. It preserves an explicitly chosen alternative input, and when possible restores the input it replaced as the option turns off or the output changes. EarHop does not open an audio capture stream. Apps that select their own microphone may override the default; the AirPods' microphone with stereo is outside this feature.

Live on the MacBook with AirPods Pro 2: Core Audio reported the built-in input running during dictation and the selected AirPods output at 48 kHz, two channels. The listener confirmed clear audio while dictating. Turning the option off restored the AirPods input. The Vivo ran the signed release APK, and simulated Android offline views and macOS light/dark popovers were visually inspected. Protocol, Mac self-test, Android unit tests and 195 Windows checks passed.

**2026-12-05, audio moves (1.4.8).** Mac and Android report the selected audio route separately from Bluetooth link state. Successful media handoffs offer Move back on the previous device. Call return checks that the interrupted player still matches and no newer playback took over before issuing Play. Mac self-test, Android unit tests and Windows self-test passed.

| Pair | Direction | Claim to verified stereo | First attempt |
| --- | --- | ---: | --- |
| AirPods Pro 2 | Vivo → Mac | 5.8 s | Yes |
| AirPods Pro 2 | Mac → Vivo | 8.9 s | Yes |
| Galaxy Buds2 Pro | Vivo → Mac | Initial claim timed out after 34.3 s. Later claims verified stereo in 8.6 s and 7.4 s. | Yes on the repeated handoff |
| Galaxy Buds2 Pro | Mac → Vivo | 3.1 s | Yes |

The timings start at the receiver's claim and end when EarHop verifies stereo. The listener confirmed clean audio both ways with both pairs. During the Galaxy Buds call test, the Vivo confirmed the call route on the first attempt in 4.7 s and the Mac verified stereo on return in 7.4 s. The Mac initially skipped Play because MediaRemote could not identify the interrupted player. Kaset recovery now reads the player directly with the existing Automation grant and checks that the same process and track are still paused before issuing Play.

A 2.35 s Android notification-class test sound did not trigger a handoff while the Buds were on Mac. Automated tests also cover notification sounds, mic-only input and dictation keeping the interrupted player.

**2026-12-05, clipboard-only release.** Keep the pre-multipoint Bluetooth handoff and playback behavior on both platforms.

**2026-12-05, handoff and sync audit fixes.** Automatic fallback checks the original pair for a late connection and confirms stereo before media resumes. A failed priority-call release can retry twice, one second after each failed attempt. Mac AirPods can leave the pre-connect settle wait as soon as the Bluetooth link arrives, and the later stereo check still applies. Updated Mac and Android apps honor short-lived encrypted pin announcements from the current owner. Windows and older apps still use local-only pinning. In Both transport mode, battery and shared settings go over Wi-Fi as well as Bluetooth. Android keeps direct or shared battery readings ahead of beacon estimates and highlights only reported AirPods listening modes. The Mac displays peer-reported charging. Local AirPods charging and listening mode still depend on macOS, and the unverified direct Mac channel is outside these builds.

**2026-12-05, earbud pin controls.** The Buds screen offers Pin earbuds here while the current device owns the active pair. Release, a remote priority call, ownership loss, pair change, pausing or disabling automatic switching, and restart clear the local pin. Updated peers defer automatic media claims for the matching pair. A pin announcement expires after at most twelve seconds without refresh.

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

* **2026-12-05, clipboard delivery.** Mac and Android retain the latest text or image in memory for up to five
  minutes and retry per peer after reconnect. Images use the same ordering and apply-before-ack path as text.
  Copied files keep the original copy timestamp across attempts, and an outdated batch cannot replace a newer
  clipboard. A completed copy produces native paste data. Explicit file Send still saves to Downloads and
  shows progress, Cancel and Retry. Clipboard shows a short status locally and a per-item state in history.
  Android automatic capture still depends on data exposed to the focused app or the selected keyboard.
  Signed Mac and Vivo 1.4.7 builds were installed. After re-pairing, exact text passed both directions with Wi-Fi
  disabled on both devices, including after a Mac sleep/wake and a Vivo Bluetooth disconnect/reconnect.
  Only the newest of two interrupted copies arrived. On the local network, images and two-file batches were
  readable from the receiving system clipboard in both directions. An explicit Android send reached Mac Downloads
  with exact bytes and preserved the Mac clipboard.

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
