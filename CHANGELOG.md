# Changelog

## 2026-12-14 · Windows 1.4.19

- Windows Portal now ships alongside the Buds controls, fit test, battery reporting and stereo checks from 1.4.18. The tray keeps separate controls for AirPods and Buds.

## 2026-12-13 · Multiple portal destinations (Mac, Android and tablet 1.5.19)

- Phone and tablet discover each other directly. Choose a named destination on either edge when several devices are available.

## 2026-12-13 · Portal transfer estimates (Mac and Android phone 1.5.18)

- Both devices show transfer speed and estimated time remaining below the progress bar.

## 2026-12-13 · Portal controls (Mac and Android phone 1.5.17)

- See progress on the sending device and cancel the current portal file from either device.

## 2026-12-13 · Portal progress (Mac and Android phone 1.5.16)

- Watch incoming portal files transfer in the receiving popup. Open becomes available for three seconds once the file is saved.

## 2026-12-13 · Clear transfer history (Mac 1.5.15)

- Clear the History list from Transfers in Settings or the menu bar. Files, active transfers and failed sends stay available.

## 2026-12-13 · Hidden Mac launch (1.5.14)

- Show edge targets and incoming transfers when EarHop starts hidden at login.

## 2026-12-13 · Finder edge compatibility (Mac 1.5.13)

- Accept ordinary Finder file drags when the source offers only the generic operation. Keep originals in place.

## 2026-12-13 · Edge sharing and file previews (Mac and Android 1.5.12)

- Enable Edge sharing in Transfers on both devices to send files and selected text over paired Wi-Fi. Drop at either edge to see an arrival with Open or Copy.
- Open accessible files from transfer history. Images have small previews. Android caches sent files locally, and clearing history releases those copies. Mac uses the original file location.

## 2026-12-13 · Buds2 Pro media route confirmation (EarHop Tablet 1.5.11)

- Wait for the selected Buds2 Pro media output before reporting a Tab S7+ handoff as successful.

## 2026-12-13 · AirPods route confirmation (Android 1.5.10, Mac 1.5.11)

- Tab S7+ media handoffs wait for Android to select the AirPods output before reporting success. The tablet uses its selected media route and the Vivo uses its existing stereo probe.
- Android can retry the first still-connecting AirPods media request sooner when the previous holder was a tablet. Call, manual, and second-attempt timeouts retain their existing limits.
- The Mac keeps the last reported case battery through a brief gap in owner updates, with a longer window while a device is taking the AirPods.

## 2026-12-13 · AirPods and clipboard recovery (EarHop Tablet 1.5.9)

- Open the AirPods control channel for the pair connected for media. Close it when that media link drops so an ended connection does not appear as a direct-channel timeout.
- Retry Bluetooth clipboard writes that end early using the normal transport recovery. Reserve pairing backoff for an authentication error or an unpaired write that actually times out.
- Bring the Android 1.5.8 transport recovery changes to the signed tablet build.

## 2026-12-12 · Android handoff and transport recovery (Android 1.5.8)

- Start checking the Vivo's stereo route when the AirPods' media connection appears, and shorten the release wait when fresh confirmation arrives. Log how long the Bluetooth link takes separately from stereo confirmation.
- Keep call audio pending for up to 12 seconds after ringing when an AirPods connection is present or accepted. Stop waiting if the call ends, and only confirm the actual call route.
- Replace queued background snapshots with newer ones, prioritize handoff messages, and prefer the freshest reachable Wi-Fi address. Continue to carry offline text over Bluetooth.
- Skip the unsupported speaker routing method after Android denies it, and verify that the existing A2DP fallback takes effect.

## 2026-12-12 · Route rebuild during live handoff (Mac 1.5.8)

- Use sustained playback state to cancel a pending audio move. The live check found that a system key event during a short Core Audio gap could cancel the first attempt.

## 2026-12-12 · Mac handoff and transfer recovery (Mac 1.5.7)

- Keep a media handoff active while Core Audio rebuilds its output. Respect a confirmed external output, calls and pinning, and log the exact reason a claim was cancelled.
- Use fresh AirPods release evidence as it arrives to shorten the Mac connection delay. Continue to require in-ear detection and verify stereo before announcing the move.
- Give a newly reconnected, unworn pair the full idle period before releasing it again. The shared rule and tests are updated on all three platforms.
- Replace queued battery and presentation snapshots with the latest values, preserve Bluetooth-only clipboard retries, and label peer control separately in the transport log. Use a delayed file receipt to avoid sending the same file again.

## 2026-12-09 · Late Bluetooth release (Mac, Android and EarHop Tablet 1.5.6)

- An idle device that briefly reconnects to the earbuds mid-handoff now yields when the original holder’s release report arrives late. Confirmed wear is still required.

## 2026-12-09 · Wear-resume handoff fix (Mac, Android and EarHop Tablet 1.5.5)

- When reinserted earbuds have a reachable peer, give that peer time to request the pair before resuming the previous player. Keep playback paused on the previous device while a newer request settles. If no request arrives, resume the local player as usual after a brief wait.

## 2026-12-09 · Wear-gated handoff (Mac, Android and EarHop Tablet 1.5.4)

- Automatic earbud switching requires a trusted in-ear reading. Use the current owner's report when available. Play locally while the pair is out or its wear state is unknown.
- Keep a confirmed in-ear reading through the short handoff gap and cancel on a fresh removal report. Explicit Take and Release remain available.

## 2026-12-09 · EarHop Tablet 1.5.3

- Add a separate signed build for the Galaxy Tab S7+ SM-T970 on Android 13. It updates the tablet's existing EarHop package in place and keeps its settings and pairing.
- Include an EarHop-owned Vector module scoped to the owner profile's Bluetooth service. It selects Classic Basic mode for the AirPods control socket on the verified Samsung Bluetooth build. The tablet APK requires no LibrePods installation.
- Keep AirPods and Galaxy Buds2 Pro on their existing control clients. When Android runs out of BLE advertising slots, keep receiving peer status and wait before retrying the advertisement.

## 2026-12-09 · Handoff priority and route confirmation (Mac and Android 1.5.2)

- Pin keeps the earbuds on the current device during calls and media switches. When unpinned, calls take priority over media. Manual Release clears the pin.
- Confirm stereo media output on Mac and Vivo before announcing a move. The Tab S7+ retains its existing ordinary media connection behavior.
- Keep the move notice informational. Remove the reverse action and reject older reverse requests.
- Reconcile stale Mac audio-device reports after release, wait for a late holder within the same bounded window, and keep release messages on the configured handoff transport.

## 2026-12-08 · Handoff recovery (Mac and Android 1.5.1)

- Ordinary media handoff starts without checking wear and completes when the selected earbuds connect over Bluetooth. EarHop requests the audio route separately and shows a move only when the earbuds are selected for output.
- Keep the receiver’s request active through a short playback gap. If an idle third device picks up the earbuds during a switch, wait within the same handoff and verify that it releases them, with one retry when needed.

## 2026-12-08 · Reconnect on playback (Mac and Android 1.5)

- If the last owner is unreachable and wear is unknown, starting media on the built-in speaker can try the selected, paired earbuds once. EarHop confirms wear and stereo before reporting a move. It returns to speaker playback when the check fails.
- Reachable owners and call return keep the confirmed-wear policy. Calls, pinning, and wear-based pause and resume keep their own rules.

## 2026-12-08 · Phone and tablet media handoff (Android 1.4.49)

- Automatic music and video handoff can take or yield AirPods and Galaxy Buds without a confirmed wear report on Android phones and tablets. Call priority, call return, wear-based playback, and speaker fallback keep their existing checks.

## 2026-12-08 · Mac media handoff (Mac 1.4.48)

- The Mac can take or yield AirPods and Galaxy Buds during ordinary playback without waiting for a wear report. Call priority, call return, wear pause and resume, and speaker fallback keep their existing rules.

## 2026-12-08 · Tab S7+ media handoff (Android 1.4.48)

- On the SM-T970, let automatic music and video handoffs proceed without an in-ear report. Keep the existing rules for calls, wear-based pause and resume, and speaker fallback.

## 2026-12-07 · Shared earbud animation (Mac and Android 1.4.47)

- Follow the connected device’s wear and routed playback on Mac and Android. Share per-bud placement when the owner can identify it.
- Shorten the case and earbud transitions and space the earbuds farther from the Android case.

## 2026-12-07 · Closed case illustration (Mac and Android 1.4.46)

- Show AirPods and Galaxy Buds stowed in the closed case when disconnected from all devices. Keep the normal placement during an active handoff or connection.

## 2026-12-07 · Shared earbud wear for handoff (Mac and Android 1.4.45, Windows source)

- The device holding the active pair provides the wear reading for automatic media handoff. Receiving devices can use that reading even when their own says out or unknown. Keep manual Take and the existing signed status format.

## 2026-12-07 · Tab S7+ AirPods Take (Android 1.4.44)

- Give the final manual AirPods connection attempt up to 4.5 extra seconds on the SM-T970, then report the verified outcome.

## 2026-12-06 · AirPods handoff rollback (1.4.43)

- Restore the AirPods handoff behavior from before 1.4.42 on macOS and Android. Keep Android's manual-pause protection.

## 2026-12-06 · AirPods stereo handoff (1.4.42)

- Select an available AirPods stereo route earlier on Mac and Vivo while retaining the existing verification interval. Android waits for an in-progress Bluetooth connection instead of sending a duplicate connect.

## 2026-12-06 · Android AirPods manual pause protection (1.4.41)

- Keep manually paused audio paused when AirPods are removed and reinserted. Resume only the media session EarHop paused on removal.

## 2026-12-06 · Adaptive level requires Adaptive mode (Android 1.4.40)

- Enable the slider only after the AirPods confirm Adaptive listening mode. Offer 0, 50 and 100 for noise filtering strength so the earbuds can confirm the selected level.

## 2026-12-06 · Android Adaptive Audio level confirmation (1.4.38)

- Read back the confirmed Adaptive Audio level when the AirPods only report it after reopening the control connection.
- Explain that this level applies in Adaptive listening mode.

## 2026-12-06 · AirPods handoff and one-AirPod ANC confirmation (1.4.37)

- Retry an unsuccessful AirPods media connection once before reporting a failure. Continue to verify stereo and honor calls and wear state.
- Android refreshes the AirPods control channel once when the one-AirPod ANC setting needs confirmation.

## 2026-12-06 · Mac Galaxy Buds touch confirmation (1.4.36)

- Confirm the Touch controls switch from the full Galaxy Buds reply or the next matching status report.

## 2026-12-06 · Galaxy Buds touch controls in the Mac popover (1.4.34)

- Turn Touch controls on or off from the connected Galaxy Buds card in the menu bar. The switch reflects the setting reported by the Buds.

## 2026-12-06 · Galaxy Buds manual pause protection (1.4.33)

- Mac browser playback resumes only the media element EarHop paused on removal. Android resumes only the matching media session and track that reported a fresh pause after EarHop asked it to pause.
- Removing and reinserting the Buds after a manual pause leaves playback paused. Players that cannot be verified have no automatic wear resume.

## 2026-12-06 · Faster Vivo-to-Mac Galaxy Buds handoff (1.4.32)

- For ordinary Galaxy Buds media handoff, shorten the first Bluetooth page timeout on the Mac, then fall back to the normal timeout once on a reported failure. Use a shorter guard after a confirmed release and keep selected stereo verification.

## 2026-12-06 · Mac Galaxy Buds speaker and handoff fixes (1.4.31)

- Fade the Mac speakers before switching back to the Buds. Restore the original speaker volume after the switch without changing the Buds volume.
- Arm wear resume only when EarHop paused active playback. Keep manually paused media paused.
- Retain recent verified wear evidence across a directed Buds release from the phone so a playback-triggered handoff can finish.

## 2026-12-06 · Mac Galaxy Buds speaker playback (1.4.30)

- When you restart playback on the Mac speakers with the Buds out, reinserting them changes the output without sending a second Play command.

## 2026-12-06 · Mac Galaxy Buds speaker timing (1.4.29)

- Give the Galaxy Buds2 Pro an extra half second to settle before switching between the Mac speakers and the earbuds. After returning to the Buds, wait another half second before issuing an automatic Play command.

## 2026-12-06 · Handoff route settling (1.4.28)

- Allow a short audio gap while the receiving device activates Bluetooth audio. Continue to cancel immediately for calls or confirmed earbud removal.
- Log why a media claim was cancelled.

## 2026-12-06 · Speaker fallback and claim cancellation (1.4.27)

- Cancel media handoff when playback stops, a call takes priority, or the request is no longer eligible. Respect Quiet Hours in the status sent to peers.
- Retry a failed speaker or earbud route once while the same wear and output conditions still hold.
- Apply the wear requirement to automatic release by an idle Mac.

## 2026-12-06 · Speaker playback and handoff (1.4.26)

- Keep playback running while an ordinary automatic handoff verifies wear and the next route. Stop repeated media claims during the same session.
- Route connected, unworn earbuds to the built-in speakers after wear settles and confirm the route before showing speaker fallback. Honor external outputs and keep call priority.
- Only pause on connection loss or peer release when the earbuds actually carried audio.

## 2026-12-06 · File transfers (1.4.25)

- Open received files from notifications and transfer history on Mac and Android. Mac also offers Show in Finder. Android 8 and 9 use a scoped file provider for received files.
- Keep explicit transfer history and saved-file receipts across restarts. Interrupted sends can retry from the beginning with their staged copy.
- Discard failed sends to release staged storage. Mac retry uses the queued copy even if the original moves or changes.

## 2026-12-06: Clipboard history and keyboard (1.4.24 and EarHop Keyboard 4.2-earhop3)

- Restore pasteable files from clipboard history while their source is available. Show when a file has expired.
- Preserve a newer clipboard item during the keyboard’s attachment paste fallback.
- Give clipboard selection actions their own keyboard toolbar.

## 2026-12-06: AirPods Pro 2 route, wear, and battery reliability (1.4.23)

- Android gives connected AirPods more time for call routing and clears a call-route failure when a late route is verified. Unknown wear reports cannot trigger playback actions.
- Mac verifies stereo independently from call status. Changing earbud pairs clears the previous pair's switch error.
- Both apps choose AirPods battery readings per part and distinguish Bluetooth estimates from device readings. macOS does not expose an earbud report timestamp, so EarHop shows when that time is unavailable.

## 2026-12-06: Galaxy Buds2 Pro reliability on Mac and Android (1.4.22)

- Android ties handoff errors to the active earbud pair, clears them after success, and names the correct pair during call routing.
- Mac and Android require valid checksums for Buds status reports and wait for confirmation when restoring a device's equalizer.
- Android retains shared Buds battery readings through a brief peer interruption and labels them as last reported. A reported release clears the old readings.

## 2026-12-06: AirPods sound controls and battery care on Android (1.4.21)

- Added AirPods Chime Volume, three-band EQ, stem press timing, Volume Swipe and its wait time, and a dedicated Allow Off mode control. Settings use AirPods readback.
- Added opt-in charge-target notifications, low-case reminders, and learned listening and charging estimates with a local reset.

## 2026-12-06: AirPods status on Mac and Android (1.4.20)

- AirPods status shows the device's audio route, the report time for each available battery reading, and the last confirmed listening mode.
- Mac Earbuds settings show the connected AirPods model and firmware when macOS supplies them. Listening modes, wear playback and firmware updates stay with Apple.

## 2026-12-06: AirPods Pro 2 battery and controls on Mac and Android (1.4.19)

- Android retains battery levels for parts omitted from a direct power report, clears parts reported as disconnected, and ages charging separately for each part.
- Personalized Volume, Adaptive Audio level, and the press-and-hold listening-mode cycle show when the AirPods have confirmed a change or failed to report back.
- Mac and Android show the listening mode last confirmed by the active peer. The Mac discards older peer battery packets and shares a newly observed exact case report promptly.

## 2026-12-06: Galaxy Buds2 Pro touch gestures and fit test (1.4.18)

- Assign a touch-and-hold action to either earbud and enable edge double-tap volume separately.
- Run a cancellable Ear-tip Fit Test with separate left and right results from the Buds.

## 2026-12-06: Galaxy Buds2 Pro sound controls (1.4.17)

- Adjust Ambient Sound level while Ambient Sound is active. Extra high appears when the Buds report it is enabled.
- Enable noise controls with one earbud. EarHop shows changes once the Buds confirm them.

## 2026-12-06: Galaxy Buds2 Pro Voice Detect (1.4.16)

- Turn on Voice Detect and set the return time to 5, 10, or 15 seconds from the Galaxy Buds controls on macOS, Android, and Windows.
- Keep the last setting reported by the Buds while the new choice waits for confirmation.

## 2026-12-06: Galaxy Buds2 Pro battery and controls (1.4.15)

- Refresh battery readings only when the Buds report battery data. Keep the last case level when the case stops reporting and label cached readings.
- Keep noise, equalizer and touch controls on their confirmed value while an update is pending. Show a timeout if the Buds do not confirm the request.

## 2026-12-06: macOS 1.4.14

- Resume the same Helium or Chrome video after a phone call once EarHop verifies stereo on the Mac. Skip playback if the video changed or was paused before the call.

## 2026-12-06: Galaxy Buds2 Pro handoff (1.4.13)

- Send confirmed release directly to the device that requested the Buds and continue broadcasting status for earlier versions.
- Give the Mac a short window to verify disconnection. Windows checks the selected stereo route before reporting a media move and retries failed releases for incoming calls.

## 2026-12-05: macOS 1.4.12

- Keep last-reported Galaxy Buds percentages visible through short peer status interruptions. Clear them on a reported release, a change of earbud owner or pair, or after 40 seconds without peer status.

## 2026-12-05: Stereo voice typing controls

- Mac adds the existing voice-typing stereo toggle to the EarHop pop-up.
- Android adds the option under Wear & playback for EarHop Keyboard 4.2-earhop2. On-device dictation checks its built-in microphone route before accepting audio.

## 2026-12-05: Android Conversation Awareness

- Read the setting back from the AirPods after a change. Show the last confirmed value while waiting for the report.

## 2026-12-05: Verified earbud controls and voice typing

- Mac and Android identify shared and last-reported battery readings. Android uses the same charging reports in the battery card and earbud illustration.
- Android waits for a listening-mode report before highlighting a choice. Pair-specific advanced controls appear only for reported settings.
- Add an opt-in Mac setting that selects the built-in microphone while AirPods are the verified stereo output. Apps that select their own microphone keep that selection.

## 2026-12-05: Audio handoff on Mac and Android

- Confirm the destination audio route separately from Bluetooth connection. Log route timing and attempts.
- Add a short, silent Move back action for confirmed media switches.
- Return to the interrupted player after a call only when the player can still be identified and playback has not changed.
- Identify Kaset playback even while its window is in the background and check the track before resuming.

## 2026-12-05: Clipboard reliability on Mac and Android

- Confirm when a copy is ready to paste, preserve the newest copy during reconnect, and keep clipboard files separate from explicit saves.

## 2026-12-05: macOS 1.4.4 and Android 1.4.5

- Recover late connections to the original earbuds during Automatic fallback. Retry failed call-priority releases twice and retain stereo confirmation.
- Share active pins between updated Macs and Android devices. Keep calls and manual Take and Release available.
- Improve battery sharing and charging display, wait for AirPods listening-mode confirmation on Android, and send battery and settings over both links when Both is selected.

## 2026-12-05: Earbud pinning on macOS and Android

- Add Pin earbuds here to the Buds screen for the connected AirPods or Galaxy Buds. It holds automatic releases on this device while allowing priority calls and manual Release. The pin ends when ownership changes and lasts only for the current session.

## 2026-12-03: macOS 1.4.2

- Separate Buds, Clipboard, Transfers and Devices in the menu bar and organize Settings by task.
- Show transfer progress, delivery confirmation, Cancel and Resend. Sync copied files as pasteable clipboard items.
- Improve Automatic switching for AirPods Pro 2 and Galaxy Buds2 Pro. Verify stereo before resuming and update earbud ownership sooner after a handoff.
- Add optional One player at a time for Chrome, Helium and Kaset. Pause for local dictation and resume when stereo is ready. Restore the previous Mac player after an Android call.

## 2026-12-03: Android 1.4.3 AirPods compatibility setup

- Fix LibrePods installation on rooted tablets whose package manager rejects a bare stdin argument. Show module setup and the live AirPods connection separately, with manual setup steps in Compatibility.

## 2026-12-03: Windows 1.4.6

- Add a dedicated Transfers page, live queue and progress, confirmation, cancellation, resend and clearable history. Show activity in the tray flyout.
- Sync copied files into the clipboard over Wi-Fi, and add controls for copied files and sensitive clipboard items.
- Follow the Windows theme by default, with optional light and dark themes, high-contrast resources, and Windows 11 Mica and Acrylic.
- Add an opt-in One player at a time setting for apps that expose Windows media controls.

## 2026-12-03: Android 1.4.2 rooted AirPods compatibility

- Settings → Compatibility lets the rooted owner profile install, enable or disable the verified LibrePods module through an existing Vector installation. Scope is limited to Bluetooth. Bluetooth can be restarted from the same page.

## 2026-12-03: Android AirPods control recovery

- Time out and retry a stalled AirPods control connection. Show recent shared left and right levels for up to two minutes after taking the AirPods.

## 2026-12-03: Android tablet landscape

- Put the active earbuds’ sound controls below the animated case on tablets in landscape. Add the Galaxy Buds equalizer preference and touch switch, and put AirPods conversation, volume and locator controls within reach. Use tighter card padding on wide screens.

## 2026-12-03: Automatic earbud switching

- Confirm stereo before resuming media after an Automatic handoff, including when the other pair connects. Briefly refresh Bluetooth ownership announcements when a pair moves.

- Qualify media in Automatic mode using the same system sound and notification filtering as manual earbud profiles.
- Keep ownership scoped to the selected pair, ignore stale detection across handoffs and adopt a confirmed Android fallback on the next status update.
- Keep the pre-call Mac player eligible for return after a call with Galaxy Buds2 Pro selected by Automatic.

## 2026-12-03: Mac popover and Settings

- Add a sliding Liquid Glass selector for Buds, Clipboard, Transfers and Devices in the menu bar popover.
- Give file sending, live progress, Cancel, Resend and history a dedicated Transfers tab. Enable sending when a linked Wi-Fi destination is available.
- Group Settings by task and add dedicated Playback and Transfers pages.
- Blend the Settings title bar with its content and reuse a crisper draggable glass selector for Mac navigation, earbud profiles and other segmented choices.

## 2026-12-03: EarHop Android redesign

- Put daily actions first on Home, Buds, Clipboard, Transfers and Devices. Organize preferences into task-specific pages with shortcuts from the relevant tabs.
- Use live OriginOS-inspired glass for the floating navigation and scrolling header. Keep the status bar legible while content scrolls, and adapt settings controls and transfer history actions to large text.

## 2026-12-03: AirPods handoff and locator fixes

- Cancel a connection attempt when the user selects a different pair. Send confirmed AirPods releases over the encrypted device link, and keep the last case level during the handoff.
- Verify the Android call audio route, and allow the Mac to restore the pre-call player when Automatic selected AirPods.
- Save Android Adaptive Audio adjustments from touch, keyboard or accessibility. Preserve the current locator volume on Android versions that cannot safely restore it after a disconnect.

## 2026-12-03: Galaxy Buds2 Pro reliability fixes

- Report whether locator Stop was sent or confirmed, scope shared battery readings to the connected pair, and leave uncertain wear placement unknown.
- Keep paused Mac media off the speakers after a failed Buds handoff and clean up the Android command worker.

## 2026-12-03: Resumed playback on Mac

- One player at a time recognizes resumed tracks and videos in Chrome, Helium, and Kaset even when macOS keeps the paused audio source open.

## 2026-12-03: Kaset playback switching

- One player at a time supports Kaset alongside Chrome and Helium.

## 2026-12-03: Faster Helium pause

- One player at a time pauses Helium’s active tab first and expires stale pause requests.

## 2026-12-03: Mac playback controls and Kaset resume

- Kaset receives its direct Play command first after a call when it was the pre-call player.
- The Mac popover can pause media in Chrome or Helium when another app starts playing.

## 2026-12-03: Galaxy Buds2 Pro playback after calls

- Galaxy Buds2 Pro return to the Mac after an Android call and resume the music EarHop paused once stereo is confirmed.

## 2026-12-03: AirPods playback after calls

- Resume Mac playback after the AirPods return in stereo following a phone call.

## 2026-12-03: 50 ms handoff playback delay

- AirPods Pro 2 and Galaxy Buds2 Pro now hold incoming media for 50 ms after stereo confirmation on Mac and Android.

## 2026-12-03: Galaxy Buds2 Pro playback delay on both devices

- During incoming media handoffs, hold playback for another 500 ms after stereo confirmation on Mac and Android.

## 2026-12-03: Continuous Galaxy Buds2 Pro handoff playback

- Removed the incoming playback hold on Mac and Android. Both apps still verify stereo.

## 2026-12-03: Continuous Android playback during AirPods handoff

- AirPods media handoffs to Android keep playback running while EarHop verifies stereo.

## 2026-12-03: Android AirPods locator volume

- The locator raises Android media volume to maximum while playing, then restores the previous level. The tone uses its original 50% gain.

## 2026-12-03: AirPods playback delay on Mac

- In AirPods mode, an incoming Mac media handoff holds playback and resumes it half a second after stereo is confirmed, using explicit media commands.

## 2026-12-03: Galaxy Buds2 Pro handoff reliability

* Android verifies that media is actually routed to the Buds before reporting a successful media handoff.
* The Mac repeats the Bluetooth release announcement and waits for stereo or peer release before proceeding with an incoming Buds media claim.

## 2026-12-03: Galaxy Buds playback delay on Mac

* After a media handoff to the Mac, resume the held player once the selected Galaxy Buds stereo route has been confirmed for another half second.

## 2026-12-03: Continuous Mac playback during Galaxy Buds handoff

* Removed EarHop’s pause for the Galaxy Buds2 Pro connection chime on Mac. Stereo confirmation still runs during the handoff.

## 2026-12-02: Mac dictation pause stability

* Brief microphone dropouts during voice typing no longer issue a second Pause.
* Playback gives the AirPods a longer stereo settling window after microphone use.

## 2026-12-02: AirPods call and accessibility fixes

* Detected Mac calls can claim the AirPods before local media starts.
* Android exposes Adaptive Audio through TalkBack and keeps retrying the AirPods control channel after transient failures.
* The Mac cancels dictation auto-resume when it observes a different playback source.

## 2026-12-02: Android and Mac appearance consistency

* Android confirmations and the AirPods locator use the in-app appearance. The Share UI honors the same appearance preference.
* Mac Settings artwork follows EarHop’s selected accent, including device details and appearance previews.

## 2026-12-02: Pause Mac AirPods media for microphone input

* When microphone capture starts during AirPods playback, EarHop issues an explicit Pause. EarHop resumes that playback when the microphone closes and the AirPods return to stable stereo.
* Voice input no longer claims earbuds on either platform. Call priority requires recognized duplex call audio on Mac or a system call signal or call notification with communication audio on Android.


## 2026-12-02: AirPods battery, handoff, and Android controls

* Refresh the Mac's Bluetooth release announcement briefly, and confirm an already established AirPods route without waiting out the full reconnect delay.
* Keep battery readings visible through short peer status gaps and prefer fresh exact case readings over estimates.
* Use confirmed AirPods control values on Android, show when one-AirPod ANC confirmation times out, and update the battery display without rebuilding the controls.
* Show charging in the Android Home picture and respect disabled animations for its sound waves.

## 2026-12-02: Continuous Mac playback during AirPods handoff

* Mac playback continues while the AirPods connect and EarHop confirms stereo output.

## 2026-12-02: AirPods stereo and chime timing

* AirPods media handoffs wait for steady stereo on the selected output throughout the chime hold.
* Android retries an idle Bluetooth connection request sooner while preserving its timeout when a link is coming up.

## 2026-12-02: AirPods handoff and display reliability

* Mac AirPods media handoffs hold playback across native reconnects, and Android checks the active audio route before reporting success.
* Delayed volume handover checks that the same earbuds still hold the output. Android prioritizes direct wear reports over late beacons.
* Approximate battery readings follow the physical left and right AirPod. Confirmed case placement and connection phases drive the AirPods picture and progress display.

## 2026-12-02: AirPods wear animation

* The Mac and Android pictures now move whichever AirPod left your ear when the beacon identifies its side.

## 2026-12-02: AirPods case battery across devices

* Mac and Android hide the left and right AirPod percentages once the AirPods disconnect from every EarHop device.

* EarHop shares the last valid AirPods case percentage across connected devices, keeps it during handoff, and hides it when the AirPods disconnect.

## 2026-12-02: Native AirPods ear detection on Mac

* macOS handles AirPods wear-triggered pause and resume. EarHop shows its wear playback controls only for Galaxy Buds on Mac.

## 2026-12-02: Find AirPods

* Android can play a short locator sound through connected AirPods after confirming their stereo route and that neither earbud is worn. Mac opens Apple Find My.
* Android labels the single-AirPod ANC setting explicitly and shows when a requested value is awaiting confirmation.

## 2026-12-02: AirPods Pro handoff

* Explicitly selected AirPods use sustained media detection, verify the new connection, and briefly hold supported players for the connection chime. Mac media handoffs verify stereo output.
* Android closes the AirPods control channel before releasing the pair and can reopen it on the next connection.

## 2026-12-02: Galaxy Buds noise mode across devices

* Galaxy Buds keep their current noise mode when they move between Android and Mac. The optional per-device preset applies only to the equalizer.

## 2026-12-02: Buds chimes and wear detection

* For explicitly selected Galaxy Buds2 Pro, requests to connect start 350 ms earlier after the old device releases. When the media player supports the hold, playback stays paused through connection verification and for another 350 ms.
* The Mac refreshes live Galaxy Buds2 Pro wear status during playback and while waiting for reinsertion, so pausing can use a fresh single-bud report.
* Bluetooth handoff accepts a new playback status after a quick app restart, even when the previous process sent fewer than 300 statuses.

## 2026-12-02: Galaxy Buds2 Pro handoff

* The explicitly selected Buds2 Pro profile filters charger and system sounds on Mac. Android uses media evidence and waits for sustained sound when player details are unavailable.
* The selected profile lets the old device release, then pauses for 1.1 seconds and verifies a stable connection before reporting success. Mac media handoffs verify stereo output.
* Buds controls discard stale connection callbacks, apply the latest sound settings, and wait for a fresh wear report before offering to ring.

## 2026-12-02: Android navigation and settings

* Transfers has its own tab with a file picker, live queue, and history. Transfer notifications open it directly. Clear history removes finished entries from the Android list.
* The floating Android tab bar uses an OriginOS-inspired live lens. Drag the highlight to preview another tab and release to open it. The glass rim responds to touch, device tilt, and ambient light when supported.
* Clear history has room to wrap, with consistent spacing above and between history entries.
* Earbud switching rules are grouped with Buds. Clipboard content, privacy, and history are grouped on Clipboard. Settings groups appearance, permissions, background behavior, shortcuts, backup, and support.
* Page transitions, the tab highlight, and progress updates use short animations that respect Android's animation setting.

## 2026-12-02: Glass file preparation card on Android

* The Android share sheet shows an OriginOS-inspired preparation card with live blur confined to the card, a highlighted rim, and a compact progress meter. A solid surface keeps the percentage and checked-file count readable when blur is unavailable.

## 2026-12-02: Keyboard editing, clipboard search and dictation review

* The correction strip shows the original spelling and offers Undo or Always keep. Kept spellings can be removed in Corrections & suggestions.
* Holding Shift while sliding on the spacebar extends selection. Keyboard Undo can restore the last matching plain-text paste or deletion.
* Recent EarHop copies appear in the paste strip, and pinned clipboard entries can be searched from the clipboard panel.
* Offline dictation opens an editable draft with punctuation, newline, insert and discard controls.
* The keyboard launcher icon defaults to hidden. Settings remain available from the keyboard and Android input settings.

## 2026-12-01: Keyboard word and tap personalization

* Undoing autocorrect or selecting the exact typed word teaches EarHop Keyboard to keep that spelling. Repeated
  unfamiliar words can earn protection through local history. Automatic correction continues for other words.
* The keyboard learns small, per-layout tap offsets from accepted words. These adjust suggestion scoring after
  enough consistent samples. Private fields do not use or train the personalization model.

## 2026-12-01: Paste copied files on another device

* Clipboard copies of files arrive as pasteable attachments on Mac and Android. Copies with multiple files keep
  the files together. EarHop temporarily holds their bytes in a private cache.
* Explicit file sends from EarHop and the system Share menu still save to Downloads.
* Copied images keep their image type on Android, and an image accompanied by alternate text is synced as an image.

## 2026-12-01: Keyboard clipboard privacy and confirmed delivery

* Clipboard settings now offer **Sync sensitive copies** on Mac and Android. Copies marked private are filtered
  until enabled. When enabled, OS-provided sensitive copies sync to paired devices and the password heuristic is bypassed.
* **Sync copied files** sends regular Finder file copies and readable Android clipboard attachments over Wi-Fi.
  EarHop Keyboard also forwards single clipboard images when **Include images** is enabled.
* Sensitive copies never enter keyboard history. Legacy history stays available locally and must be copied again
  before it can be sent. Keyboard Clipboard settings include retention and a confirmed clear-history action.
* Selected history clips send in order per destination. Automatic sync still keeps only the most recent copy.
  The keyboard streams text through a private file descriptor and reports delivery after the receiving app applies it.
* Clipboard settings and the keyboard can test the encrypted round trip without changing the clipboard. Wake and
  unlock trigger a quiet check. Delayed text cannot overwrite a newer clipboard item, and rapid copy-back uses an
  authenticated reference to the prior clip even when Bluetooth clock estimates are coarse.

## 2026-12-01: Clipboard text survives Bluetooth reconnection

* Both mode prefers encrypted Bluetooth LE for clipboard text, with Wi-Fi as a backup. EarHop keeps the newest text
  in memory for up to five minutes while waiting for peer discovery and confirmation. Newer copies replace older
  pending text, and repeated or out-of-order packets cannot apply an older copy from the same peer.
* Ordinary Bluetooth failures retry sooner for text and receipts, while pairing errors still wait for pairing.
  Mac Bluetooth connections and write deadlines are tracked per peer so a slow peer does not block another.
* The existing encrypted Bluetooth framing also carries long text. Transfers use chunks that fit the negotiated link
  and reset their inactivity timeout as writes complete. File transfers continue to use Wi-Fi.

## 2026-12-01: File transfer controls and progress

* The Mac menu bar popover and Android Settings show file progress as a percentage, delivery counts, Cancel for
  pending sends and Resend after failure. Android's progress notification opens the Settings card.
* A transfer at 100% says "Awaiting confirmation" until the recipient acknowledges it. Cancel stops the current
  attempt and clears future retries for that delivery. The rest of the queue continues.
* Android Share shows a compact preparation sheet with a horizontal progress bar and a file count.

## 2026-12-01: Reliable file batches between Mac and Android

* Clipboard now shows one queue entry per file and destination, with progress, confirmation counts and manual Retry.
  Android posts a progress notification that opens Clipboard.
* One file is active per destination. EarHop uses a fresh Wi-Fi route for each attempt and waits for an encrypted
  receipt after writing. Unconfirmed attempts retry after 5 and 15 seconds. Android stages files while Share still
  has permission to read them.
* Receivers validate the encrypted stream and byte count, publish a complete file before acknowledging it, and
  acknowledge retries of completed files without publishing a duplicate during the same session.
* Verified 10 mixed files each way on the Mac and phone, including a 16 MiB file in each batch. Both senders
  confirmed all deliveries and all 20 saved files matched their SHA-256 hashes.

## 2026-12-01: EarHop Keyboard (separate app) sends copies automatically

* New method for sending copies from Android: "Keyboard" (Clipboard page, Send copies automatically). EarHop Keyboard
  is a separate GPL-3.0 app, a fork of HeliBoard 4.2 kept outside this repository
  (`../earhop-keyboard`, app id `com.earhop.keyboard`). Android lets the default keyboard read the clipboard in the
  background, so while it is the default keyboard it hands every copy to EarHop; no Shizuku helper, root or
  accessibility service needed. Only one method runs at a time, as before.
* EarHop side: signature permission `com.earhop.permission.CLIP`, `ClipKeyboardProvider` (authority
  `com.earhop.logger.keyboard`, checks the permission itself because `call()` is not covered by the manifest
  attribute), `ClipSync.onKeyboard`. Both apps must be signed with the EarHop key.
* The keyboard skips items marked sensitive and EarHop's own writes (label starting with "EarHop"); EarHop's echo
  guard checks again. Clip contents are never logged.
* Received text is now labelled "EarHop from <device>" (was "EarHop"), so the keyboard tags it "from mac". All
  checks use startsWith("EarHop"), so the echo guard is unchanged.
* Keyboard extras: long press a clip to select, then select more, All, Pin or Unpin, Send (again, through EarHop),
  Delete (one or many, pinned too), Done. A quick toolbar row (clipboard, emoji, one-handed, floating, settings,
  voice) shows when a field opens. Floating keyboard and text shortcuts were already in HeliBoard.

## 2026-12-01: Android notification noise buttons fit

* The expanded notification put four noise modes in one row: "Noise cancelling" wrapped and was cut, "Transparency"
  was cut short. Noise control is now two rows of two with the full names at one size (Galaxy Buds: Off and Noise
  cancelling, then Ambient across the second row). Every button is one line and shrinks its text only if it must.
  Checked on the phone.

## 2026-12-01: apps that never switch the earbuds (Mac and Android)

* Mac (Settings, Switching): the list shows each app with its icon and name, Remove, Ignore for apps playing now, and
  Add from running apps or from Applications (Choose). Replaces the bundle id text box. An ignored app now counts with
  its helper processes (`SoundFilter.ignored`): browsers play from "<app id>.helper", which an exact match missed.
* Android (Settings): its own card, "Apps that never switch the earbuds", with app icons, Remove and Add apps. Apps
  that report their playback (media session) are judged by that; other sound (Instagram, games) is put down to the
  app on screen, from usage access, which the owner turns on in Settings (`AppRules.fromIgnored`, `foregroundApp`).
  Only the package name of the app in front is read. Without usage access such sound still switches, as before.
* Android app picker (never switch, preferred, clipboard excluded apps): the plain system checklist is now a panel in
  EarHop's look with search, app icons, chosen apps first with a green ring, and Save with the count. Rows are
  recycled, so long app lists scroll smoothly.
* Tests: Mac self test checks for the helper match, Android `appsThatNeverSwitch`. Installed on both; not yet tried
  with a real ignored app.

## 2026-12-01: Android interactive pictures

* New `Infographics.kt`, drawn only when their data changes or a finger is on them (no timers, no animation loops):
  * Device map on Home and Devices: this device and every other one, green rings for devices heard in the last 15 s,
    dashed lines for Bluetooth LE, a badge on the device holding the earbuds. Tap a device to open it; tap this
    device to take or release the earbuds.
  * Link lanes for the switching link (Devices) and the clipboard link (Clipboard): tap Bluetooth LE or Wi-Fi to use
    it or not; the last link on stays on. Outline green when a device is heard over it, orange when nobody is.
  * Quiet hours clock (Settings, Switching rules): drag the ends of the arc to set the hours (15 minute steps, a tick
    each step), tap the middle to turn quiet hours on or off.
  * Hold strip (Activity): where the earbuds were over the last hour; touch and drag to read the time and who had them.
* Every picture answers a touch with a press effect and a haptic tick, and has a spoken description.
* Installed on the phone and checked by screenshots. While checking, a tap landed on Low battery alerts and switched it
  off and on again; it reads as on.

## 2026-12-01: Mac Settings redesigned, smooth scrolling

* Scrolling stuttered because every Settings page redrew on each log line and each link status update, several times a
  second. Pages now draw from `SettingsFeed`: setting changes show at once, live facts at most once a second and not
  during a scroll. Log lines are no longer published, which also spares the popover.
* The page title no longer overlaps the content after scrolling: the title bar keeps its own background.
* New groups: Overview / Earbuds, Switching, Devices / Clipboard, Notifications / Pairing, Connection / General,
  Activity (History and Log together). Every page starts with a picture of what it controls: battery rings, a map of
  your devices, a timeline of how a switch is timed, a quiet hours clock, link lanes, the pairing QR code.
* New sidebar icons: flat solid tiles with a white symbol at one point size, centred, in plain rows (the sidebar's Label
  icon slot clipped the tile and resized the symbol). One card and row style (`SettingsKit.swift`), state colours only
  on outlines.
* New settings: a Notifications page (switch notices, low battery, clips, files) and "Play a sound with
  notifications" (`notifySound`).
* Built and rendered with the snapshot mode; scrolling smoothness not yet checked by the owner.

## 2026-12-01: reliable detection and switching (Mac and Android)

* AirPods beacon: a bud that is not reporting (battery 0xF) gives an unknown reading, not "one out". This caused
  4 pauses and resumes in 30 s with both AirPods in. "Out" from the beacon must hold 1 s; "back in" is immediate. The
  last reading stays 30 s when beacons stop (closed case), so the Mac no longer sends a status every few seconds.
* Owning the earbuds: a loss counts after 2 s, at once when EarHop let them go or another device reports having them.
  A short drop of the Mac's connection check no longer pauses as "lost the earbuds".
* Automatic earbuds: no change while a connect or release is running.
* Both pairs connected to one device: the sound follows the pair EarHop uses (Mac sound output; Android active audio
  device through a hidden call, skipped with one log line if the phone refuses it). The other pair stays connected.
* Chimes: the 1.5 s settle before connecting also runs when a device held the earbuds in the last 3 s, so a missed
  "let go" message no longer cuts the old device's disconnect chime.
* The claim fallback to the other pair now resets the ear state like any other change of pair.
* Tests on both apps; installed on the Mac and the phone. Confirmed working by the owner on the real devices.
  Windows unchanged.

## 2026-12-01: steady earbuds detection, no pause and play when the pair changes

* With both pairs connected to the Mac and the AirPods worn, the Mac flipped between the pairs every 2 to 4 s. A
  moment without an AirPods reading counted as "not worn", so it picked the Buds; the Buds channel said "out", so it
  paused and moved the sound to the speakers; then it picked the AirPods again and resumed.
* New rule on Mac and Android (`AutoPair.pick`, `Earbuds.autoPick`), starting from the current pair and using only
  positive readings: change only when the other pair is in your ears (own reading, or the holding device's status) and
  the current one is not; otherwise keep a pair that is worn or connected here. AirPods seen only by their own beacon
  count when they are connected here or nobody holds earbuds, so other people's AirPods do not move you off yours.
* A new pick must hold for 3.5 s, and pairs never change within 10 s of the last change.
* Fix the same day: when the phone took the Buds, the Mac let go and, in the seconds nobody held them, picked the
  AirPods only because they were connected to it (their beacon said out of your ears), then switched back 10 s later
  and paused. Now the holding device's pair comes before "connected here", and a pair connected here that its own
  reading shows out of your ears is never picked for being connected.
* A change of pair resets the ear state (`HandoffCore.earbudsChanged`, `EarPolicy.newPair`): the new pair's first
  reading is a baseline, not an earbud removal, so changing pairs no longer pauses and resumes.
* Tests on both apps. Installed on the Mac and the phone; not yet confirmed with a real change of earbuds. Windows is
  unchanged.

## 2026-12-01: earbuds picture: closed case, smoother and lighter

* The case was drawn open whenever a bud was out, so with both buds in your ears it looked open while closed. Neither
  app can read the real lid, so the lid is now closed and tips open for 2.5 s when a bud goes into or comes out of the
  case, easing open and shut. Mac and Android, both pairs.
* The buds bob and show sound waves only while audio plays here; worn and quiet, the picture is still and draws nothing.
* Android: frames follow the display (`postInvalidateOnAnimation`, smooth at 90 and 120 Hz) instead of a fixed 33 ms
  timer, 30 a second in Battery Saver; easing goes by elapsed time, not frame count; no allocations per frame.
  Builds and tests pass; the look is not yet checked on the devices.

## 2026-12-01: Mac follows a change of earbuds at once

* Taking the Buds out and putting the AirPods in while the Buds stayed connected to the Mac: the Mac switched to the
  AirPods, then 2 s later back to the Buds because they were still connected here, and showed the Buds until the 120 s
  "out of ears" release. Automatic now prefers the pair in your ears: Buds connected but not worn (Buds channel) and
  AirPods in your ears (their beacon) picks the AirPods. Mac self test checks; not yet confirmed on the real earbuds.
* Same on Android, one rule on both apps (`AutoPair.pick`, `Earbuds.autoPick`): the phone kept the AirPods (connected,
  out of your ears) while the Mac held the Buds in your ears, for 2 minutes until its "out of ears" release, so it
  showed the AirPods and did not switch. A pair connected here but not worn now gives way when the other pair is seen
  in your ears: by this device's own reading, or by the device holding it (its status `ear`). Tests on both apps.

## 2026-11-30: Galaxy Buds case level stays

* The Galaxy Buds report case level 0 once the case is closed, which cleared the level and dimmed the case picture.
  Mac and Android now keep the last real case level until the Buds report a new one. Tests: Mac self test and
  `BudsProtocolTest`. Not yet confirmed on the real Buds.

## 2026-11-30: menu bar battery only while the earbuds are in use

* The Mac's menu bar kept showing the earbuds' battery after they were disconnected and put in the case: the AirPods
  keep broadcasting their battery from the case. It now shows only while the earbuds are connected to this Mac, worn
  (in-ear reading one or both), or held by another device. The popover and Settings still show the last levels.
  Built and installed; not yet seen on the real Mac.

## 2026-11-30: no delay for apps without a media session

* After the notification fix, sound from apps that do not report as media players (Instagram, voice messages, some
  browsers and games) waited 4 s before switching. Now only sound that starts within 3 s after a notification that
  can make a sound (or up to 1 s before the listener hears it) waits 4 s; other sound counts after the usual 1 s, as
  before. The notification listener (`EarMediaListener`) notes such notifications, skipping ongoing, silent and
  EarHop's own. Unit test `onlyNotificationSoundsWait`. Confirmed on the phone: a notification does not switch, and
  playback from other apps switches without the delay.
* The Mac's Galaxy Buds switches were not slowed by the change: connecting took 5.5 s, within the 2.5 to 5.5 s seen all
  day, plus the 1.5 s settle wait.

## 2026-11-30: Mac notifications for switches and files

* Switch notifications piled up in Notification Center: each one now replaces the last (one fixed id). They can still
  be turned off with "Notify when the earbuds switch" (Settings, General).
* New "Notify me when a file arrives" (Settings, Clipboard, on by default). Off: the file is still saved in Downloads,
  only the notification is skipped. Built and installed; not yet tried on the Mac.

## 2026-11-30: notification sounds no longer switch the earbuds; case level kept

* Short sounds took the earbuds. Mac: alert and notification sounds come from systemsoundserverd, and an equalizer
  (CoreEQ) carries other apps' sound; neither counts as playback now (`SoundFilter`, self test). Android: apps play
  notification and UI sounds on the music stream, so "music active" was not enough. A media app reporting playing
  (media session, through notification access) counts at once; other sound on the music stream counts only after
  4 s (`AppRules.realPlaying`, unit test). A first version read the players' usage instead: Android 17 shows apps an
  empty player list, so nothing counted as playing and nothing switched (fixed within the hour; checked on the phone:
  YouTube counts at once and the phone took the Buds).
* The case battery disappeared a while after the buds were taken out (the case reports only while open). Mac and
  Android now keep the last case level for that pair until a new reading arrives.
* Confirmed on the real devices: a notification sound on the Mac and on the phone no longer switches the earbuds,
  and playback still does.

## 2026-11-30: same battery levels on the Mac and the phone

* The Mac showed the case at 80 %, the phone at 84 %. The phone reads exact levels over the AirPods' direct channel;
  the Mac's beacon has 10 % steps. The Mac now uses levels another device with the same earbuds shared in the last
  2 minutes over its own beacon (its own exact macOS levels still come first), and does not share those back as its
  own. Built and installed; not yet seen on the real Mac.

## 2026-11-30: clear sound right after a switch

* Audio playing when the earbuds connected sometimes stayed muffled until a new video started, and the earbuds' connect
  chime did not play. It began with the faster switching: the new device connected as soon as the old one announced
  it had let go, which can be before the earbuds' link to the old device is down (phone connected 0.3 s before the
  Mac's disconnect finished; Mac connected 0.07 s after the phone's). Mac and Android now wait 1.5 s after the other
  device lets go before connecting (stage "Letting the AirPods settle"). Not when nobody held the earbuds. Windows
  unchanged for now. A pause and play after the switch also cleared it, but was not wanted.
* Tested: self tests, Android unit tests, builds, and real switches between the phone and the Mac with YouTube
  playing (chime heard, sound clear).

## 2026-11-30: exact AirPods battery on the Mac

* While the AirPods are connected to the Mac, the battery for left, right and case comes from macOS (exact percent)
  instead of the beacon's 10 % steps. Checked on the real Mac and AirPods.
* Noise control and the press and hold modes were tried through macOS (`setListeningMode:`): macOS gives apps no
  current mode, and a mode sent from EarHop did not change the AirPods. So the Mac has no AirPods noise controls; use
  Control Center or the Android app.

## 2026-11-30: AirPods controls on Android

* While the AirPods are connected to an Android device, EarHop reads and changes their settings through their direct
  channel (no root): noise control (Off, Noise Cancellation, Transparency, Adaptive) on the Buds page, Home, the
  Noise control tile and the notification; Conversation Awareness; Personalized Volume; noise control with one AirPod;
  Adaptive Audio level; which modes press and hold cycles (shown only when the AirPods report it); exact battery per
  bud (the beacon's 10 % steps wait while it is fresh). Every value shown is one the AirPods reported.
* Checked on the phone: the AirPods reported noise mode, Conversation Awareness, Personalized Volume, Adaptive level,
  one-AirPod noise control and the battery. Changing each setting from the app is not yet tried on the real AirPods.
* Fixed: the notification's Off and Noise cancelling pills (Galaxy Buds) shared one request code, so Off sent Noise
  cancelling.
* Off did nothing on the AirPods: they refuse Off unless their "Allow Off" option (setting 0x34) is on. Choosing Off
  now turns that on first when the AirPods have not reported it on. Off also got its own icon (a crossed ring); it
  looked like noise cancelling. Confirmed on the phone: after "Allow Off" the AirPods report Off (also after
  reconnecting). The control channel read buffer is 4 KB now (some packets are over 512 bytes).
* The noise selector jumped back and forth with quick taps: the AirPods confirm a change about a second late, so an
  old confirmation arrived after a newer choice. For 2.5 s after a pick the choice is shown (`shownNoise`). Each new
  wobble also stops the one still running (noise and equalizer selectors). Installed on the phone, look not yet checked.
* The case battery was missing: the direct channel reports the case as disconnected while both buds are out of it,
  and its exact bud levels had switched off the beacon reading too. The beacon's case level (case open) is used again
  while the channel has none. Installed on the phone, not yet seen on screen.
* `AacpProtocol` (pure, 6 unit tests). The direct channel log keeps only the opcode of unknown packets (some carry
  Bluetooth addresses).

## 2026-11-30: faster switching between devices

* Logs of today's switches: from pressing play to sound in the AirPods took 4 to 10 s. About 1 s is the minimum play
  time (kept, reliability). The rest was mostly news from the phone reaching the Mac late over Bluetooth LE: 1.1 to
  5.7 s, while the Mac to phone direction took 0.4 s. Both devices were set to "Bluetooth LE only", so Wi-Fi never
  carried it. Connecting the AirPods took 1 to 4.5 s (macOS and the AirPods).
* Android advertises a change at the fastest rate (about 10 a second) for 6 s, then goes back to Balanced. Not while
  the device streams to the earbuds (owner and playing), so the audio link gets no extra radio traffic.
* All three cores: when this device's own ear reading is unknown (no beacon heard for a moment), the device holding
  the same earbuds reports whether they are worn, and that counts for taking them. The Mac once waited 7 s on
  "earbuds are not in your ears" with the AirPods in both ears. Simulator tests on Mac, Android and Windows.
* Built and installed on the Mac and the phone; not yet measured on real switches.

## 2026-11-30: Android reads each AirPod directly, right bud included

* The AirPods' beacon reports the bud that broadcasts it at once, but the other bud late or not at all. In a test of
  about seven right bud removals, both the phone and the Mac saw only two in the beacon. The Mac still paused every
  time because macOS itself does ear detection over Apple's private channel when the AirPods are connected to it.
* Android now opens that channel too (L2CAP PSM 0x1001, classic Bluetooth), which reports each bud instantly. The old
  code called the public `createL2capChannel`, which opens Bluetooth LE channels only, so it could never connect and
  marked the channel unsupported. It now uses the hidden classic socket (`createInsecureL2capSocket`, with the
  BluetoothSocket constructors as a fallback) through AndroidHiddenApiBypass (Apache-2.0). No root: checked on the
  phone (Android 17), "aacp: connected" and the AirPods answered; right and left removals then paused and resumed
  reliably (the owner's test). Where Android refuses, the beacon stays in use as before. Approach known from the
  LibrePods discussions (facts only, no code).

## 2026-11-30: A paused browser on the Mac no longer takes the earbuds

* The Mac paused a browser when it handed the AirPods to the phone; the browser kept its output open, closed it, and
  opened it again 12 s later without making a sound. The Mac counted that as new playback and, newest playback winning,
  took the AirPods back from the phone (01:30:12 and 01:31:30 in the log).
* Apps EarHop pauses (`MediaControl.pausePlayback`) are remembered. Their open output does not count as playing again
  until the user presses a media key, or presses a key or clicks while that app (or the app its audio process belongs
  to, "net.x.browser" for "net.x.browser.helper") is in front, or EarHop plays them itself (`PausedApps`). A first
  version released them on any key or click; typing on the Mac during a test (in another app) released them and the
  Mac took the AirPods again at 01:51:41. The Mac now logs "audio: playing apps ..." with full bundle ids whenever it
  starts counting as playing. Candidates on this Mac for the "helper" seen: the Helium browser and the Claude app.
* Android itself reads both buds: since the last install the right bud paused the phone every time the phone held the
  AirPods (01:51:24, 01:52:13); the misses were the Mac taking them.

## 2026-11-30: Android ear detection while playing

* Report: on Android only the left AirPod paused. The phone's log shows it reads both buds (left out 0x29, right out
  0x22/0x23, "one" within about 0.6 s). In both right bud tests the Mac had just taken the AirPods: a browser on the
  Mac ("helper") kept its audio output open after a pause, the Mac counted that as playing, and newest playback won.
  The phone, no longer holding the AirPods, rightly did nothing. Open item: the Mac taking open but silent browser
  output for playback.
* Fixed on Android: with "Gentle scanning while playing" on, the AirPods scan restarted at every start and stop of
  playback (six restarts in 17 s). Android stops an app's scan after 5 starts in 30 s, so ear detection went deaf for up
  to 30 s. The scan mode now changes only after playback stayed on or off for 10 s. Gentle scanning itself still makes
  detection slower by design.

## 2026-11-30: Clips go only to addresses on a network the device is on

* Clips went to every address a device was heard from in the last 10 minutes, so after a change of network (another
  Wi-Fi, the phone's hotspot, mobile data) every clip also went to the old addresses and failed: over 250 failures in
  the Mac log ("Network is unreachable", "Socket is not connected", 20 s timeouts). Both apps now send only to
  addresses on one of their current IPv4 networks (`LocalNets` on the Mac in Link.swift and on Android in UdpLink.kt;
  IPv6 addresses are let through). Status packets are unchanged. Tests: three Mac self test checks, one Android unit
  test. Checked live: the Mac and the phone share the phone's hotspot and clips still reach the phone.

## 2026-11-30: Phone heard steadily over Bluetooth

* The Mac logged "phone went quiet" 262 times. 184 of them were the Mac itself: asleep, with its Bluetooth off between
  short wake-ups ("bluetooth state 4"). The rest were a weak link: the phone advertised at medium power (-7 dBm) and,
  whenever it had heard nobody for a minute (395 times in its log), dropped to the low power rate of about once a
  second, so the Mac caught it only in bursts.
* Android now always advertises at the balanced rate (about 4 a second) and high transmit power. Only the scan still
  slows down when nobody is around. Checked on the phone with Android's Bluetooth record.

## 2026-11-30: Automatic earbuds follow a switch of pairs

* Seen in the Mac log: the AirPods were in both ears (their beacon, high confidence) while every device was still set to
  the Galaxy Buds, because no device had connected the AirPods yet. The Mac tried the Buds three times, failed, and went
  into safe mode until the pair was picked by hand on each device.
* Automatic now also: (Mac) switches to the AirPods when no device holds any earbuds and the AirPods are in your ears
  nearby (`AutoPair.pick`); (Mac and Android) when the active pair does not connect and no device holds earbuds, the
  claim tries the other pair once, and if it connects it becomes the active pair. The other devices follow, since they
  take the pair from the device holding the earbuds. Picking a pair by hand still turns Automatic off on that device.
* Tests: four self test checks on the Mac (`AutoPair`), one Android unit test (`Earbuds.autoPick`). Not yet tried on
  the real earbuds.

## 2026-11-30: Mac CPU use from 30 % to about 1 %

* The earbuds picture in the popover animates at 30 frames a second while a bud is in an ear, and it kept animating
  while the popover was closed (the closed popover stays loaded). With the earbuds in all day EarHop used 27 to 37 %
  CPU and about 350 MB. The animation now runs only while the popover is open (`AppState.popoverShown`, set from
  NSPopover's will show and did close notifications), and the device rows are published only when they change
  instead of four times a second. Measured on the Mac after the change, AirPods in both ears, popover closed: 1.2 to
  1.4 % CPU, 16 MB.
* The earbuds picture follows the display's refresh rate (up to 120 Hz on ProMotion, lower when macOS adapts; 30 Hz
  in Low Power Mode) instead of a fixed 30 frames a second. Its easing is now per second rather than per frame, so the
  buds move at the same speed at any rate. SwiftUI's own animations already followed the display.

## 2026-11-15: Windows 1.4.5, connect and release straight to the driver, AirPods ear detection

* Fixed: on the owner's PC every connect and release still failed with "Specified cast is not valid" (Galaxy Buds2 Pro
  and AirPods Pro), so the PC only got the earbuds through Bluetooth settings, the Buds channel fallback (16 s) or the
  earbuds moving by themselves, and a release never let go ("0 profiles asked"). The one-shot connect and disconnect
  now go straight to the Bluetooth audio driver: the earbuds' audio interfaces are found with SetupAPI (by Bluetooth
  address, or by name for the hands-free one) and the property is sent with DeviceIoControl(IOCTL_KS_PROPERTY), with
  no COM object. Tried in Parallels: the enumeration finds the drivers and a non-Bluetooth driver answers
  ERROR_SET_NOT_FOUND, as it should. The old COM route stays only as a fallback when no interface is found.
* Windows: AirPods ear detection and battery from their proximity beacon (port of Beacon.swift with its tests: Pro
  models, -75 dBm floor, strongest pair within 8 dB, fresh for 4 s). Taking an AirPod out now pauses on the PC, and the
  Earbuds page shows the ear state.
* Self test: 180 checks.

## 2026-11-15: Windows installer (EarHop-Setup-1.4.4.exe)

* Windows: EarHop installs itself. Named EarHop-Setup-x.y.z.exe, the exe shows a Fluent setup window and installs per
  user (no administrator rights, no certificate) to %LOCALAPPDATA%\Programs\EarHop: Start menu entry, optional desktop
  shortcut, start at sign-in, and an entry in Settings, Apps, Installed apps. Running it again updates in place and
  keeps the settings. "EarHop.exe --uninstall" (from Installed apps) removes the app, shortcuts, Send to entry and
  start-up entry, and asks whether to keep the settings and the secret. Tried in Parallels: install, start, uninstall.
* Not MSIX: a self-signed MSIX needs its certificate installed on every PC first, and the packaged app's sandbox
  redirects %APPDATA% and needs extra declarations for Bluetooth, start-up and the Send to menu.

## 2026-11-15: Windows 1.4.4, Bluetooth clipboard, faster Buds connect, flyout fixes

* Windows: clipboard over Bluetooth LE (ClipBle): the GATT service EAC1B000 with the encrypted inbox (B001) and name
  (B002), and a client with one queue per device, 172 byte chunks (smaller when the MTU is smaller), BleHealth backoff
  and Wi-Fi as each device's fallback. Routing follows ClipRoute ("both", "ble", "wifi"; Clipboard page, Method).
  ClipChunks, ClipRoute and BleHealth are in EarHop.Core with the Mac's checks (169 in all).
* Fixed: every Buds connect and release logged "Specified cast is not valid" and never reached the Bluetooth audio
  driver ("0 endpoint(s) accepted", "0 profiles asked"), so a claim took 18 to 31 s through the fallback and a release
  left the Buds connected. The driver calls now go through the raw COM tables on an MTA thread and log the exact
  HRESULT of any refusal. Tested in Parallels: STA fails with that cast error, MTA reaches IKsControl.
* A refused connect request now goes to the Buds channel fallback at once instead of waiting 6 s; the first request
  waits 4 s.
* Fixed: "Only one usage of each socket address" on the Buds status channel: the claim's open and the regular open ran
  together. Opens are serialized, and an address still in use is tried again once after 1.2 s.
* Fixed: NullReferenceException in TrayApp.ToggleFlyout when the flyout lost the focus while it opened.
* Flyout: smaller picture, Buds controls folded into one line, refreshed once a second and only changed parts are
  rebuilt (the glow animation restarted on every refresh before, which made it lag).
* The status advertisement goes straight to the GATT advertisement (this PC's publisher refused the 128 bit service
  UUID) and retries every minute when Bluetooth is off.
* Kept: the 1 to 2 s "waiting for playback to settle" before a claim is HandoffCore's MinPlay and Quiet guard against
  false switches; not shortened.
* Not tried on real hardware yet: Bluetooth clipboard, the connect timing, the release (Parallels has no Bluetooth).

## 2026-11-14: Windows 1.4.3, Buds channel, connect fallback, network check, black UI

* Windows: Galaxy Buds status channel (port of BudsProtocol in BudsWear.swift, with the Mac's 16 protocol checks in
  the self test). While the Buds are connected here it reads battery, which bud is in an ear, noise control,
  equalizer and touch lock; the ear reading goes into HandoffCore, so "pause when an earbud comes out" works on the
  PC; the battery is shared with the other devices ("batt") like the Mac. The channel is closed before a release.
* Windows: connecting the earbuds asks every endpoint of the pair, also the "not present" ones Windows keeps for
  earbuds that are on another device, and the hands-free ones when no music endpoint accepts. When the earbuds did not
  come after 6 s, the Bluetooth link is opened through the Buds channel and the request is sent again (three tries in
  all, each logged with the endpoint states).
* Windows: Automatic earbuds (the pair connected here, else the one the holding device reports), like the Mac.
* Windows: detects when Windows Firewall keeps the other devices out (no Allow rule for this EarHop.exe on the current
  network type, or a Block rule) and shows it in the flyout and Connection page with a button to the Windows page.
  EarHop changes nothing itself.
* Windows UI: black background everywhere, monochrome Fluent icons in the navigation, battery and Buds controls in
  the flyout, smooth scrolling, a compact navigation pane and stacked setting rows on narrow windows.
* Not tried on real hardware yet: the Buds channel, the connect fallback, ear pause (Parallels has no Bluetooth).

## 2026-11-14: Windows 1.4.2, Fluent UI, status over Bluetooth LE, hello

* Windows: new Fluent Design 2 interface in WPF. The tray icon opens a flyout like the Mac popover (earbuds picker, a
  live picture of Galaxy Buds2 Pro or AirPods Pro that changes with the choice, Take and Release, why it is not
  switching, Switching and Clipboard tiles, the other devices, Settings, Copy Log, Quit), with Acrylic on Windows 11.
  Settings is a Windows 11 style window with Mica and pages for General, Devices, Earbuds, Switching, Clipboard,
  Pairing (name, secret, pairing link, QR code, new secret), Connection, History and Log. Follows light or dark mode.
  The WinForms settings form is gone.
* Windows: sends its status over Bluetooth LE too (the v4 payload as a 128 bit service UUID; GATT service
  advertisement when the publisher refuses), so devices set to Connection "Bluetooth" hear the PC. Backs off for a
  minute when the radio is off. Not yet tried on a PC with a Bluetooth radio.
* Windows: sends the "hello" control message (start, new device, every 10 minutes), so the PC shows as a Windows PC on
  the other devices; reads their hello for icons and "batt" for the earbud battery.
* Tried in Parallels Windows 11 (arm64) against the Mac app over Wi-Fi: the PC and the Mac hear each other, the Mac
  shows the PC as a Windows PC, text goes both ways. Not tried there: Bluetooth, real earbuds, playing detection (the
  VM has no working audio output).
* Note: the separate rewrite in "EarHop Windows" on the Desktop used its own status and clip formats and a hex-only
  secret, so the other devices could not understand it. It is replaced by this app.

## 2026-11-13: Mac popover earbuds selector, stuck menu bar tooltip

* Popover: the earbuds choice (Automatic, AirPods, Galaxy Buds) is a horizontal selector under the header, like
  Settings, Earbuds, instead of a menu on the name.
* Fixed: the menu bar tooltip "EarHop (live)" could stay stuck to the pointer after opening the popover. The button's
  image, title and tooltip were set again four times a second; while macOS showed that tooltip, the popover opening
  left its window behind. The button now has no tooltip (VoiceOver reads the same words as its label) and is only
  changed when what it shows changes.

## 2026-11-13: Android Devices page for any number of devices, pairing QR, scanner crash

* Fixed: Scan QR code crashed EarHop as the camera opened (NoClassDefFoundError: androidx.core.content.ContextCompat,
  seen twice in the phone's crash log). The scanner library uses androidx.core without bringing it; it is now a
  dependency (`androidx.core:core:1.12.0`). Checked on the phone: the scanner opens and asks for the camera.
* Devices page: This device (name, and the kind it announces), Pairing (secret with Show and Hide, Scan QR code,
  Show my QR code, Paste, Copy pairing link, Save), Your devices (every device known, any number, with icon, kind,
  state and link; green ring while heard), switching link, status and tiles.
* Tap a device for its type (automatic from its hello, or chosen), clipboard and files on or off, Move up or down in
  priority, and Forget. The priority list now takes any device name (it was limited to mac, tab and phone), so the
  Settings rule list and the Clipboard "Send to" card point to Devices instead.
* Show my QR code draws this device's pairing code (zxing BarcodeEncoder, screen brightened while shown), so a new phone,
  tablet or the Mac's Scan With Camera can pair from it.
* Home, Your devices: this device plus every device heard in the last 10 minutes; more than three scroll sideways.
* Polish after testing on the phone: Hide works again (the check read the input type, whose "visible password" bits
  include the "password" bits, so it never saw the secret as shown; now a flag), Scan QR code is a plain button (Save
  is the one main action), the QR code, device details and type picker are app-style panels (graphite card over the
  blurred page, rising from the bottom on phones, centred on tablets) instead of the system's light dialogs, and the
  scanner follows how the device is held (`fullUser` in place of the library's fixed landscape). Checked on the phone:
  Show then Hide, the three panels, the scanner upright, no crash.
* Android sends the "hello" message (phone or tablet by screen size) at start, when a device joins and every 10
  minutes, and saves what others announce. Checked: the Mac logged "phone is a Android phone" and "tab is a Android
  tablet". New `Devices.kt` (DeviceKind, DeviceBook, Hello) and `DevicesTest` (kind guesses, ids shared with the Mac,
  names).

## 2026-11-13: Mac Settings and popover redesign, any number of devices

* Settings has nine pages, each setting on exactly one: General, Devices, Earbuds, Switching, Clipboard, Pairing,
  Connection, History, Log. The sidebar uses coloured icon tiles like System Settings, section notes are left aligned,
  and the window title names the page. The Buds controls moved into Earbuds (they were split over AirPods and Buds),
  Network and Status became Pairing and Connection, Apps moved into Switching, and the duplicated "calls" switches
  are one ("Calls and meetings come first").
* Devices page: every device ever heard, any number and any kind, in priority order (up and down arrows), with its icon,
  kind, link and last heard. Details opens a sheet per device: type (automatic or chosen), send clipboard and files to
  it, links and clock, Forget.
* Device kinds: a new "hello" control message (`{"type","app","version"}`, encrypted like a clip) tells the others what a
  device is (mac, phone, tablet, iphone, ipad, windows, linux, other). The Mac sends it at start, when a device joins
  and every 10 minutes, and saves what others announce (`deviceKinds`; hand-picked kinds in `deviceKindOverrides`).
  Devices that never announce get a guess from their name. Older apps ignore the message, so nothing else changes.
* Pairing: Scan With Camera reads another device's pairing QR code with the Mac's camera (Core Image, nothing saved;
  `NSCameraUsageDescription` added), Paste Pairing Link and Copy Pairing Link, and New Secret now asks first.
* Popover: the ... menu is gone. The earbuds name is the switcher (Automatic, AirPods, Galaxy Buds2 Pro), Undo sits
  next to the last switch for 10 minutes, Settings, Copy Log and Quit are a footer row, and Live moved to Settings,
  Switching, Testing. The device row is a wrapping grid of every device heard since start (dimmed when away); a chip
  opens Settings, Devices.
* Test mode no longer reads the paired Bluetooth list (macOS stopped the snapshot run for it). `--snapshot` now also
  renders the popover with six devices and every Settings page. Self test: hello, kind guesses, iPhone spelling.

## 2026-11-12: EarHop for Windows (new, not yet tried on a real PC)

* New `windows/` app for Windows 10 (2004) and 11: a tray app built with .NET 8 and published as one self-contained
  `dist/EarHop-Windows-1.4.1.exe`. Built on the Mac with `windows/build.sh`.
* `windows/EarHop.Core` is a line by line port of HandoffCore, the v4 protocol (Wi-Fi packet, Bluetooth LE payload,
  ClockGuard, PeerOrder, NameBook), the clipboard codec, file streams and receipts. `windows/EarHop.Tests` runs on the
  Mac: every protocol vector from AGENTS.md, the Mac's and Android's clipboard frames, every simulator timeline (also
  with the real Buds timing), a PC without an ear reading, and real UDP, clip and file transfers over loopback
  (140 checks). `tests/run.sh` runs it when the .NET SDK is installed.
* Windows specifics: playing means an app's audio session produced sound in the last 2 s (a paused browser is silent,
  so it does not count); a call means the microphone is in use while playing, for 2 s; the earbuds are connected and
  released through the Bluetooth audio driver's one-shot connect and disconnect (KSPROPSETID_BtAudio, what the Sound
  settings Connect button uses); Pause and Play are explicit, through Windows media sessions, and Play goes only to the
  apps EarHop paused. No ear reading yet, so an unknown ear counts as in (`requireEar` off, like Android).
* Clipboard and files over Wi-Fi only: text, images, links, files (Send files in the tray menu, Explorer's Send to,
  a "Send to" panel with round device buttons), receipts and diagnostics replies. Items marked private by password
  managers are never sent. The PC listens to Bluetooth LE status but does not advertise its own, so the other devices
  need Connection set to Both.

## 2026-11-08: Mac Share menu and file notifications

* Mac: EarHop is in the Share menu (Finder, Preview and other apps). A small sandboxed extension
  (`mac/ShareExtension`, built and signed by `package.sh`) hands the files to EarHop with `earhop://send-files`, and
  EarHop shows a "Send to" panel like the Android share sheet (round device buttons in a row, `SharePicker.swift`) (Wi-Fi, like the Send file button). Folders are skipped.
* Mac: notifications now have a delegate, so they also show while the popover or Settings is open, and clicking a
  "file received" notification shows the file in Finder. The app logs whether macOS allows its notifications
  ("notifications: not allowed in System Settings" was the reason received files gave no notice).
* Mac: a Bluetooth clipboard write that timed out was taken for a missing pairing ("needs pairing again", no Bluetooth
  tries for 6 hours) even with a device that had just worked over Bluetooth. A timeout now counts as a pairing problem
  only for a device that has not worked over Bluetooth since EarHop started; otherwise it is an ordinary failure with
  the short backoff (`BleHealth.knownGood`).

## 2026-11-08, clipboard over Bluetooth, pairing requests, root toast, video popups, hardening (Mac and Android)

* Clipboard route (setting "Both", the default): text and small messages over Bluetooth; a device Bluetooth cannot
  reach gets them over Wi-Fi instead. Images over Wi-Fi (Bluetooth only for a device with no Wi-Fi route, when small).
  "Bluetooth" and "Wi-Fi" modes stay strict. Pure rule `ClipRoute`, tested on both apps.
* Fixed: text from the tablet reached the phone late or never. Bluetooth sends went one after the other, and every
  send to the Mac (pairing broken on one side) hung 30 s first. Each device now has its own queue (Android) and
  copied text goes first (both apps).
* Fixed: repeated pairing requests. A device that refuses for lack of pairing gets no Bluetooth tries for 6 hours,
  until Android reports a new pairing, or until a message from it arrives over Bluetooth; other failures wait 2 to 10
  minutes (`BleHealth`, tested). A paired device gets 10 s instead of 30 s to accept a write. A send that collides with
  the other device connecting at the same moment is retried once after 1.5 s.
* Fixed: the "EarHop granted root access" toast. Root commands share one open root shell instead of a new `su` each
  time (one toast when EarHop starts). The root Bluetooth helper is checked once; on the tablet it cannot reach
  Bluetooth, so switching no longer tries it and Settings says so.
* Fixed: videos going into picture-in-picture by themselves. Android clears the clipboard an hour after the last copy;
  EarHop took that for a copy and opened its send screen. That clear is now ignored (`ClipRules.isAutoClear`, tested)
  and every automatic opening of the send screen is marked as not a user action, so the video app stays.
* Fixed: after an update or restart in the background the tablet heard no device over Bluetooth until EarHop was
  opened (scan results withheld without "while in use" location). BLUETOOTH_SCAN is now declared `neverForLocation`.
* Fixed: a clip delivered over and over during a stuck Bluetooth write got a receipt every time (1,400 queued sends
  from the phone to the Mac). One receipt per clip every 3 s, and a cap of 30 waiting control messages per device.
* Hardening 2 to 7: repeated failure lines are written once per 5 minutes with a count (`LogRepeat`); settings stamps
  more than a minute in the future are refused; Buds noise and equalizer are applied only after 5 s of holding them;
  every switching timeline also runs with real connect times (7 s) on both apps; the Mac checks the earbuds' audio
  device is alive and logs when IOBluetooth still disagrees after 5 s.
* Checked on the devices: text in all six directions over Bluetooth in "Both" and "Bluetooth"; Wi-Fi mode between
  the Mac and each Android device; an image from the Mac over Wi-Fi to both. Not possible here: phone and tablet over
  Wi-Fi (the hotspot blocks traffic between them). Not tried: AirPods beacon with `neverForLocation`.

## 2026-11-08, logic audit fixes (Mac and Android)

* Fixed: playing on the Mac and then on the phone sometimes sent the Buds to the tablet first. When the Mac let go, the
  Buds reconnected by themselves to the idle tablet, which kept them because the phone's playback had started before
  the tablet got them. A device that gets the earbuds without asking, within 15 s of another device letting go, now
  hands them on at once to the device that is playing and waiting for them. A manual connect is not affected.
  New simulator tests on both apps (sim13, sim14, `strayReconnectIsHandedOn`, `manualConnectWhileAnotherPlaysIsKept`);
  the first fails without the fix.
* Fixed: the same shared settings (low battery alerts, pause when one is out, sleep timer, link) were "applied" again
  every few minutes on every device. Each device echoed the others' stamps, which grew a little every time, so an old
  value could beat a newer change. An equal value is no longer taken. Tested on both apps.
* Fixed: the volume handover overwrote the device's own volume profile 1.5 s after it was set, and a stray connection
  of a second or two passed its volume on to the other devices. The profile now wins, and a device reports its volume
  only after holding the earbuds 5 s.
* Root connect on the tablet: it crashed on every try (no Bluetooth adapter in the root helper on this Android
  version). It now fails cleanly; still not working, the normal connect is used.
* Not yet tried on the real devices: the stray handover (the logs show the cause; the fix is covered by tests only).

## 2026-11-08, 360 Audio and head tracking removed (Mac and Android)

* The 360 Audio and head tracking controls are gone from the Mac popover, the Mac Settings, and the Android Buds page.
  The Mac renderer that captured the Mac's sound is removed: on the owner's Mac it froze EarHop and left the sound
  output on BlackHole. At launch the Mac app now puts the output back if that test left it there (done on the owner's
  Mac: output back on the Buds). Microphone and audio capture usage texts removed from Info.plist.
* Tested: Mac self test, 104 Android unit tests, both apps build. Not tried yet on the phone or tablet.
* Mac popover: the equalizer is six round buttons side by side (Off, Bass, Soft, Dynamic, Clear, Treble), like the
  noise control, each with a small bar icon of its sound; a custom preset from Galaxy Wearable shows a note.
* Mac popover: when the Buds are on another device, the picture shows the battery levels (left, right, case, charging)
  that device shares, and the wear state from its status. Tested: levels from the phone arrived on the Mac.
* Android: the equalizer is six round buttons side by side like the noise control (was a slider), on phone and tablet.
  Checked on screen on both (the first build drew the bar icons too large and they overlapped; fixed).

## 2026-11-08, stage 3 of the list: features (Mac and Android 1.4.0)

* Files and photos between devices over Wi-Fi, any size, streamed and encrypted per 1 MB record; Android share target
  "Send with EarHop" and direct share targets "Send to <device>". Tested: 3 MB from the tablet to the Mac, checksum equal.
* Open a link on another device ("continue on"): opens at once on the Mac, a tap-to-open notification on Android.
  Tested both.
* Searchable clipboard history with pins; pins are saved encrypted with the shared secret. Tested across a restart.
* Battery levels shared by the device with the earbuds; low battery alerts at 20 % and 10 % per bud and case on every
  device; the Mac menu bar shows the level also when another device has the earbuds. Tested: levels on the tablet.
* Follow my attention (off by default), meeting apps count as calls on the Mac, volume handover, per-device Galaxy Buds
  noise and equalizer, sleep timer.
* Automation: earhop:// links and AppleScript on the Mac (tested), Tasker broadcasts on Android (off by default).
* Shared settings: a change on one device applies on all (tested, tablet to Mac and phone).
* docs/PORTING.md for Windows or Linux apps.
* tests/run.sh now fails when the Mac self test fails (a pipe hid its result before).
* Not tried on the real devices yet: sending files from the Mac, direct share targets from a real share sheet, follow
  my attention, volume handover, Buds per-device settings, battery alerts firing, meeting apps, Tasker broadcasts,
  automatic image sync from the phone. All have the code and, where pure, unit tests.

## 2026-11-08, stage 2 of the list: status, diagnostics, receipts, exclude apps (Mac and Android 1.3.1)

* Status page on every device (Mac: Settings, Status; Android: Devices, Status): Bluetooth LE advertising and scan, the
  Bluetooth clipboard service, the Wi-Fi link and clipboard port, each working or not; every device with when and how it
  was last heard, its Wi-Fi addresses and its clock. Ages are coarse so the Android page still settles.
* Copy diagnostics: asks every device for its status and the end of its log over the link and makes one file (Mac:
  Downloads, Android: share sheet). Tested from the phone: parts from the phone, the Mac and the tablet.
* Delivery receipts: every clip is confirmed by each device; the recent list shows "Delivered to Mac ✓, Tablet ✓".
  Devices that did not confirm get it again after 5 and 15 s; after 60 s it says not delivered. Tested: receipts from
  both devices, and the retries with the tablet paused.
* Exclude apps for the clipboard (Mac: the app in front; Android: the app the accessibility method saw).
* Fixed: a message arriving over Bluetooth LE and Wi-Fi at the same moment could be handled twice.
* Tests: receipts, the recipient field (Mac self test and Android, 97 tests).

## 2026-11-08, stage 1 of the fix list: new link format, pairing, fixes (Mac and Android 1.3.0)

All devices must run 1.3.0: the link format changed (a 1.3 device still reads older devices; older devices cannot read
1.3).

* Free device names (lower case letters, digits and -, up to 20), any number of devices. Bluetooth LE carries a 16 bit
  id derived from the name with the secret; an unknown id's name is read once from that device and remembered.
* Clocks no longer need to agree. Each device learns how far every other device's clock is off and checks status and
  clips against that. A recorded Bluetooth status replayed later is refused, and is never taken for a restart.
* Bluetooth clipboard sends need a paired link: the first send between two devices pairs them once. After that the
  first Bluetooth send works at once (tested: five sends to the phone a minute apart, all first attempt, 1 to 2.5 s;
  phone and tablet both ways).
* Speaker fallback no longer keeps the earbuds forever: out of the ears for 2 minutes lets go, unless sound is playing
  on the speakers (then it waits until that has been quiet for 2 minutes).
* The Bluetooth watchdog backs off while nobody is around: 2, 4, 8, then every 10 minutes.
* The Wi-Fi clipboard port accepts only the user's devices (addresses from signed status packets), at most 4 at once,
  and drops a connection that sends nothing within 10 s.
* New switch "Skip password-like text" (Mac and Android), off by default so such text syncs.
* Android: the screen settles. The once-a-second refresh re-set every text and toggled a note visible and back, so the
  page redrew constantly and test tools could not read it. Measured on the tablet: 3 frames in 10 s while idle (was 20).
* Android: two-column layout in landscape (earbuds card left, page right), on the phone and the tablet.
* Android: the notification controls were hidden because "post notifications" was not allowed (notification access is a
  different permission). Home now shows it under Needs attention with a direct link. Checked: the controls appear.
* Android: the "state" log line is only written on change (some phones rate limit app logs and dropped the important lines);
  the log is mirrored to /sdcard/Android/data/com.earhop.logger/files/earhop.log for adb.
* Removed unused code (systemEnabled in the accessibility service).
* Tests: v4 vectors in Swift, Kotlin and Python; ClockGuard, replay, device names, speaker hold, echo prevention, fresh
  addresses, Bluetooth watchdog and password-like text (95 Android tests, Mac self test, Python self test).
* Not done (owner's choice): catching silent copies on the phone.

## 2026-11-08, clipboard sync fixed on Bluetooth, Wi-Fi and Both (Mac and Android 1.2.5)

* Fixed (Android): after Android's Bluetooth was switched off and on, EarHop heard no other device and had no Bluetooth
  clipboard service until it was restarted (the phone had been in that state for two days). EarHop now notices
  Bluetooth coming back and sets up its scan, advertisement and clipboard service again, and a watchdog does the same
  if nobody was heard for 2 minutes. Tested by switching the tablet's Bluetooth off and on.
* Fixed (both): Wi-Fi clips went to old addresses from other networks when the switching link was "Bluetooth". Wi-Fi
  status packets now also go out whenever clipboard sync is on, so every device knows the others' current address
  (with "Bluetooth" they do not count for switching). Clips go only to addresses heard in the last 10 minutes.
* Fixed (Android): the phone as a hotspot never broadcast on its hotspot network. It now broadcasts on every network.
* Fixed (Android): a received image came straight back to the sender, because Android's clipboard preview looked like a
  new copy. Clips EarHop put on the clipboard itself are never sent again automatically.
* Bluetooth clipboard sends use each device's newest Bluetooth address (Android changes it every minute), and the Mac
  log says which services it found when the clipboard service is missing.
* Android: the accessibility copy trigger showed "not running" on some phones while it ran. It now shows On when the
  service is connected.
* Tested on the Mac, phone and tablet: text in all six directions with Bluetooth, Wi-Fi and Both, images from the Mac
  and from the phone. dist/EarHop-1.2.5.dmg and dist/earhop new.apk (1.2.5).

## 2026-10-31, speaker fallback (Mac and Android 1.2.4)

* New on both: with the earbuds connected but out of your ears, audio you start plays on the device's own speakers, and
  moves back to the earbuds, without stopping, as soon as you put one in. Audio already playing when you take the
  earbuds out is still paused (not moved). Calls are left alone. On by default: "Use the speaker(s) when earbuds are
  out" (Android: Buds, In-ear detection; Mac: Settings). With it on, a device keeps the earbuds while they are out
  instead of letting go after 2 minutes, so it notices when you put them back in.
* Mac: switches the system sound output between the built-in speakers and the earbuds (CoreAudio); the popover says
  "On speakers". Switches back to the earbuds if EarHop quits while on the speakers. Tested: out and back on this Mac.
* Android: changes the active audio device through the hidden A2DP call (none = speaker, the earbuds = back); root is
  the last resort when switched on. Confirmed by reading where the music stream plays. Tested on the phone: music
  went bt_a2dp -> speaker -> bt_a2dp. Buds, In-ear detection has "Test speaker (5 seconds)". The card says "playing on
  the speaker" while it is.
* Unit tests (SpeakerPolicyTest, 6 cases) and Mac self test cases for the rules.
* Fixed (Mac): speaker fallback never switched. After EarHop's pause, Music and other players keep their output open, so
  the Mac still saw "playing" and never noticed you pressing play again. The Mac now moves the output to the speakers
  while it is silent, once EarHop has paused because both buds came out, so the next play is heard there; when a bud
  goes back in, the output returns to the earbuds before the resume command is sent.
* Fixed (Mac): putting the buds back in more than 3 s after the pause did not resume ("audio is already playing"), for
  the same reason. The Mac trusts its own pause until the buds are back; the resume is an explicit play command, never a
  toggle.
* Mac version is now 1.2.4 (was still 1.0.0); dist/EarHop-1.2.4.dmg and dist/earhop new.apk (1.2.4) built.

## 2026-10-31, Mac: live earbuds picture on the main card; Android 1.2.3

* Mac: the main card shows the same live picture as the phone (BudsPicture.swift): both buds and the case, worn buds
  floating with sound waves while playing here, buds in the case sitting in it, a battery ring and level per bud, the
  case level, and a bolt while charging. Uses the accent colour for rings and waves; Reduce Motion turns off bobbing
  and waves. It replaces the icon and the battery chips.
* Mac: the menu bar popover never grows past the screen: it is as tall as its content up to the screen's usable height,
  and scrolls beyond that (it used to run off the bottom with Diagnostics and the footer out of reach).
* Both: the lid stays closed when no bud is known to be out, and the levels of buds in the case sit beside the case
  instead of over the open lid.

## 2026-10-31, Mac: claims of Galaxy Buds no longer fail; Android 1.2.2: letting go drops the call link too

* Fixed (Mac): claiming Galaxy Buds always "failed" with "the Buds did not accept the connection", although macOS had
  connected them (its Bluetooth log showed HFP, AVRCP and A2DP up). On this macOS IOBluetooth's isConnected() kept
  answering false for the Buds, for the device made from the address and for the one from the paired list. The
  connection check now also looks for the earbuds' Bluetooth audio device in CoreAudio (its ID carries the address).
  Tested: the Mac took the Buds from the tablet and from the phone, opened the wear channel and read the batteries.
  The Mac's wear channel retries after 2, 4, 8 and then every 15 s instead of up to a minute.
* Android: letting go now also disconnects the call link (HFP), best effort. With only the music link dropped the
  Buds stayed tied to the phone and came back to it within 2 s (seen when the tablet tried to take them).

## 2026-10-31, Android 1.2.1: switching and Buds controls fixed, live earbuds picture

* Fixed: on Galaxy Buds the wear state turned "unknown" 2 minutes after the Buds last reported, although the channel was
  open and the Buds were in your ears (they only report on a change). Unknown wear broke automatic switching and
  pause/resume. While the channel is open the last report now stays valid.
* Fixed: noise control, touch controls, equalizer and battery disappeared for long stretches. The wear channel retried
  only every minute after a refusal and its connect could hang; it now retries after 2, 4, 8 and then every 15 s, and a
  connect that hangs is ended after 12 s. Battery levels stay shown while the channel is open (they used to vanish after
  a minute without change).
* New: the earbuds card shows a live picture of both buds and the case. Worn buds float and bob, with sound waves while
  playing; buds in the case sit in it; buds that are out rest beside it. Each bud has a battery ring and level, the
  case shows its level, and charging shows a bolt.

## 2026-10-31, Android 1.2.0: new look, production build

* New design language: an AMOLED black page with a faint dot grid, dark graphite cards, and glowing colour cards for
  what matters most (the earbuds card glows magenta while the earbuds are here, indigo while they are elsewhere, violet
  while switching; Switching and Clipboard tiles glow indigo and ember when on). Battery levels in dot-matrix digits with
  dotted level bars. Centred page titles between round buttons, white pill buttons, pill switches.
* Colours are decoration only: on and off states are shown by outlines, green for on and red-grey for off (switches,
  tiles, the Running chip, the earbuds state pill, status rings). The accent colour setting was removed.
* Production app instead of a debug build: a release APK signed with EarHop's own key, shrunk with R8 (432 KB instead
  of 1.4 MB), not debuggable. Debug output moved out of sight: raw readings, the self test and Copy diagnostics are in
  Settings, Advanced; the log and decisions are in Activity, Technical log; a crash shows a short note with Copy report
  instead of the stack trace; in-ear status is described in words; the computer setup for the clipboard helper is folded.
* New: Settings, Backup: Export and Import of all EarHop settings as a file (root permission is not carried over).
* Activity has a Timeline of every switch with its reason. Home's left round button shares the clipboard.
* One-time step: the release key differs from the debug key, so Android will not update the old build in place.
  Export the settings (or keep them with adb, see README), uninstall the old EarHop, install the new one, Import.

## 2026-10-29, Android redesign, one clipboard method at a time

* Fixed: the Accessibility setup said On while the service was off in Android settings. The status now needs the
  saved setting, Android's live list of enabled services and the running service to agree, updates the moment the
  setting changes, and shows both facts ("Android setting: On/Off, Service: running/not running"). A button always
  opens Accessibility settings scrolled to EarHop clipboard send. Note: updating the APK turned the service off on the
  phone, so turn it on again after an update.
* Automatic sending is Root, Helper or Accessibility, one at a time (Root is always shown; on a device without root it
  says so and keeps the current method). Switching stops the other method
  (including the helper, through Shizuku), so a copy is never sent twice.
* New Liquid Glass style look: flat frosted glass cards with a light rim (no gradients) on a plain AMOLED black
  background (plain light grey in light mode); the tab bar and the header show the page under them, blurred live
  (real blur on Android 12 and later, a softer scaled-down image before), frosted header on scroll, glass tab bar with
  a sliding highlight, haptic feedback (can be turned off in Appearance).
* Home: Needs attention card with one-tap fixes, large toggles for Switching, Clipboard and Noise (long press to pause),
  your devices at a glance, clipboard summary, recent switches.
* Buds: battery for left, right and case; earbud names under Advanced, applied without a restart.
* Clipboard: per-method status and setup steps, recent clips (memory only, tap to copy again), clearer names.
* Devices: scan the Mac's QR code inside EarHop; Save restarts EarHop only when the name or secret changed.
* Settings: Keep EarHop running shows battery status for EarHop and Shizuku; About has version, self test and Copy
  diagnostics (no secret or addresses). Activity: log filters and Share log.
* Checked on the phone (dark and light). Not yet tried: the tablet, QR scanning, copy detection with real copies.

## 2026-10-29, optional accessibility clipboard trigger

* Added an opt-in Android accessibility service for automatic phone clipboard sending when the shell-user helper is
  unavailable. It checks copy confirmation event text only, then briefly opens EarHop's existing send screen. Android
  accessibility access must also be enabled by the user. Detection is heuristic and may miss copies; it has not yet
  been verified on the real phone.

## 2026-10-29, always on, automatic earbuds, Shizuku helper, new Android sections

* Morning report "EarHop was idle": the phone log shows the service ran all night, but a call at 10:06 to 10:09 tried
  three times to take the Buds while no device had them (in the case), which put switching into safe mode until Resume
  at 10:14. Safe mode now ends by itself after 2 minutes, or at once when a device has the earbuds. Two new simulator
  tests on each platform.
* Automatic earbuds on Mac and Android (Auto, AirPods, Buds): the pair connected to this device, else the pair the
  device holding the earbuds reports. For that the status carries the profile (protocol v3 on Wi-Fi, two spare signed
  flag bits on Bluetooth LE; v1 and v2 still accepted; new test vectors in Python, Swift and Kotlin). Android switches
  live without restarting the service. The tablet must get this APK: until then it refuses the new Wi-Fi packets
  (Bluetooth LE still works).
* Clipboard helper: EarHop starts it through Shizuku whenever it is missing (checked every minute), once Shizuku is
  installed, started and has allowed EarHop. The Clipboard section shows the helper's state, a Start helper button and
  the Shizuku steps. Not yet tested: Shizuku is not installed on the phone.
* Android sections: Home (summary and main switches for earbuds and clipboard), Buds, Clipboard (new), Devices,
  Settings (with Keep EarHop running: battery and auto-start buttons), Activity. EarHop starts whenever the app opens,
  and the Running chip opens Settings instead of stopping it. Version 1.1.0. Checked on the phone with screenshots.

## 2026-10-29, notification labels and a single icon

* The robot icon on the phone was a cached icon: it went away after a phone restart. The extra large icon added
  for the phone is removed again, so the notification shows one icon.
* Clearer button labels: "Take Buds" (or "Release"), "Share clipboard" (send this device's clipboard to the others) and
  "Auto switch: On" or "Off" (automatic earbud switching), at 12 sp so they fit on the phone. The collapsed notification
  was checked on the phone; the expanded one with the new labels was not.

## 2026-10-29, phone notification

* The notification buttons were cut off on the phone ("Auto switching: on" wrapped to two lines). Labels are now
  "Take Buds", "Send clip" and "Auto: on", one line each with an ellipsis if needed. Checked on the phone.
* The phone shows a generic Android robot as EarHop's icon in the notification shade (the tablet shows it correctly). The app now
  also ships bitmap icons (`tools/make_android_icon.swift` draws them from the same design) and, on that phone only, a large
  icon in the notification, which shows on the right. The robot on the left stayed through a version bump (now
  versionCode 4, versionName 1.0.1) and even with bitmap-only icons, so the phone replaces the icon itself, possibly
  because it is a debug build installed over USB or because of a cached icon that a restart clears. Not solved yet.

## 2026-10-29, one Shell toast per copy

* The owner saw "Shell pasted from your clipboard" twice per copy. Likely cause: some apps write the clipboard twice for
  one copy, and the helper read each write (Android shows the toast once per read of each new clip). The helper now
  waits until the clipboard is quiet for 0.8 s and reads once, and logs every read (`read: clip from <time>`, no
  contents) in `/data/local/tmp/earhop-clip.log`. Waiting for the owner's next copy to confirm.

## 2026-10-29, earbud switching card, pauses, fewer clipboard toasts

* Mac popover: the Connection card is now "Earbud switching" (it only carries the earbud status, the clipboard has its
  own card). New in it: Auto (automatic switching on or off), Calls, Ear pause, and a pause menu (15 minutes, 1 hour,
  until tomorrow 7:00). Off or paused, `Controller.tick` makes no automatic decisions, like the Android app; Take and
  Release still work. Settings: the page is now "Earbud Link" with an Automatic switching section. `autoSwitch` is
  saved; a pause is not (a restart resumes).
* Android: an Earbud switching card on Home (Switch automatically and Pause), Pause rows for the clipboard on Home and
  Devices, and Pause in Settings, Automatic switching (`autoPausedUntil`, `clipPausedUntil`). The Devices card
  "Connection" is now "Earbud switching link".
* "Shell pasted from your clipboard": Android shows it whenever the helper reads a clip. The helper now checks the clip's
  description first and skips clips EarHop itself put there (label EarHop), sensitive ones, and unchanged ones, so it
  reads only your own new copies. Not verified: the phone was locked during testing, and Android blocks every clipboard
  read (description included) while locked. The one toast per own copy remains unless "Show clipboard access" is turned
  off in Android's privacy settings.
* The helper log (`/data/local/tmp/earhop-clip.log`) notes changes with sizes only, never contents.

## 2026-10-29, Mac clipboard card and settings

* The popover screenshot showed the old build still running: `build_app.sh` installed into /Applications but left the
  running copy alone. It now restarts EarHop after installing.
* Popover Clipboard card: on/off switch, its own Bluetooth / Both / Wi-Fi switch (same style as Connection), a live dot
  per link with how many devices it reaches, the last three clips (click to copy again), Send now, an Auto switch and a
  Pause menu (15 minutes, 1 hour, until tomorrow 7:00).
* Settings, Clipboard: the method with live dots, Send copies automatically, Receive clips, Include images, Notify me,
  Send to per device, Recent clips (off, 5, 10, 20; memory only, never saved), Pause and Resume, Send clipboard now.
* Checked with `--snapshot` renders (light and dark) and the self test. The live popover was not checked by eye after
  the restart.

## 2026-10-29, clipboard helper for the phone, clipboard settings

* Root cause of "copying on the phone never syncs": checked with adb, the phone (Android 16) never writes
  "Denying clipboard access" to the system log, so the log watch could never fire there, with or without log access.
  New `ClipHelper`: started once from the Mac (`tools/phone_clip.sh`), it runs as the shell user, which Android lets
  read the clipboard in the background, and passes each new text to the app through `ClipHelperProvider`
  (`content call`; the provider accepts only the shell user and root). A first version used a local socket, which
  SELinux denied. Tested on the phone: a copy was noticed, sent once over Bluetooth and Wi-Fi, and arrived on the Mac.
  The helper must be started again after the phone restarts. Text over 100 KB through the helper is not tested.
* Found while testing: with EarHop open on screen, its clipboard listener re-sent the same clip about every second
  (the phone reports a change whenever the clipboard is read). The listener now skips clips already sent or received.
* Installing a new APK stopped EarHop until Start was pressed. `RestartReceiver` now starts it after an update or a
  phone restart unless it was stopped on purpose (tested after an update on the phone).
* Clipboard settings on both apps: its own method (Bluetooth, Both, Wi-Fi), separate from the handoff connection;
  Receive clips; Send to per device; on the Mac also Send copies automatically and Notify when a clip arrives. Mac: a
  Clipboard card in the popover (switch, method, last event, Send now) and a Settings, Clipboard page. Android: a
  Clipboard card on Home and the full card on Devices. The settings UI is built and installed but not checked by eye.

## 2026-10-29, phone clipboard: log access and big clips

* Phone log 00:26 to 00:29: the log watch caught a copy once (00:27:46), then nothing after a restart at 00:28:27.
  Android 13 and later show other apps' log lines only after "Allow access to all device logs?", and ask only while the app
  is on screen; a watch started in the background silently sees only EarHop's own lines. EarHop now checks this a few
  seconds after the watch starts (`clip: log access works` or a warning), restarts an unconfirmed watch whenever EarHop is
  opened so Android can ask, and shows "Allow log access when Android asks" with an Ask again button. Each detected copy
  logs `clip: copy noticed`.
* The 96 KB clip at 00:27:46 was not sent: over 64 KB cannot go over Bluetooth and "Bluetooth only" ruled out Wi-Fi. Both
  apps now use Wi-Fi for clips Bluetooth cannot carry (images, text over 64 KB) even in "Bluetooth only", with addresses
  from Bonjour discovery as well as from status packets.

## 2026-10-28, automatic clipboard sending without root

* The phone (not rooted) could only send copies by hand, because Android blocks background clipboard access. EarHop now
  also watches the system log without root when it has two one-time permissions: READ_LOGS (granted once with
  `adb shell pm grant com.earhop.logger android.permission.READ_LOGS`) and "Display over other apps" (Settings), which lets
  it open the invisible send screen from the background. Android 13 and later may ask to allow log access when EarHop
  starts. Devices, Clipboard, Send copies automatically shows both steps, with a button to copy the command and one to
  open the setting, and starts automatic sending once both are done. Rooted devices keep using root.

## 2026-10-28, clipboard reaching the tablet

* Every Bluetooth clipboard send to the tablet timed out while the phone worked (Mac log 10:54 to 11:07, all devices on
  "Bluetooth only"). Likely cause: Android restarted the status advertisement every 5 s and the tablet takes a new
  random Bluetooth address on each restart, so connections to it never completed. Android now restarts the advertisement
  only when the status changes (or once a minute).
* Mac and Android retry a failed Bluetooth clipboard send once with the device's newest address, and log each step
  ("failed while connecting", "while finding the clipboard service", "while writing") to show where a send stops.

## 2026-10-28, automatic clipboard sending on the rooted tablet

* Android 13 does not tell a background app that the clipboard changed, so automatic sending did not work on the Galaxy
  tablet (Android 13). On rooted devices EarHop now reads the system log as root, where Android records that it refused
  EarHop clipboard access each time something is copied, then opens its invisible send screen as root, which reads the
  clipboard with focus and sends it. Silent, debounced, and clips that just arrived from another device are not sent back.
  Switch: Devices, Clipboard, Send automatically (root). Not yet verified on the tablet, which may word the log line
  differently; the first matching lines are copied into the EarHop log (`clip: system log: ...`) to check.

## 2026-10-28, clipboard sync

* Copy on one device, paste on the others. Text goes over Bluetooth LE and Wi-Fi at the same time (the first copy to
  arrive wins, the other is recognised by its id); images go over Wi-Fi only (up to 10 MB). Every clip is encrypted with
  AES-256-GCM using a key derived from the shared secret, and clips older than 5 minutes are refused.
* Bluetooth LE: each device runs a small GATT service; the sender connects for a moment, writes 180 byte chunks and
  disconnects (text up to 64 KB). Status advertising on Android is now connectable for this. Wi-Fi: TCP port 47475.
* Mac (`Clipboard.swift`): watches the clipboard, never sends items password managers mark as concealed or transient.
  Settings, Connection, Clipboard; the popover shows the last clip.
* Android (`ClipCodec.kt`, `ClipSync.kt`): clips from the Mac arrive automatically. Android 10 and later block background
  clipboard reading, so sending uses the Send clipboard tile, the notification button, Share, Send to my devices, or the
  Send clipboard now button (automatic if Android allows it). Items marked sensitive are never sent. Images are shared to
  other apps through a small file provider.
* Tests: both apps read each other's encrypted sample clip, refuse a wrong secret and tampering, reassemble chunks out of
  order, and pass a Wi-Fi loopback test. Bluetooth LE between real devices is not yet verified.
* Android: a solid strip behind the status bar so scrolled content no longer runs under the clock.

## 2026-10-28, Android redesign, notification and tiles

* Real app icon: an adaptive icon (blue to violet tile, white earbuds and a swap arrow, monochrome layer for themed icons)
  replaces the plain vector that the phone showed as the Android robot. New white notification icon and tile icons.
* Notification: collapsed it shows the earbuds, where they are and what is happening, with battery on the right. Expanded it
  adds battery bars (left, right, case), Off / Noise cancelling / Ambient pills for Galaxy Buds on this device, Take or Release,
  and Auto switching on or off. The buttons work without opening the app (`NotifUi.kt`, `EarActionReceiver`).
* Quick settings tiles show live state (where the earbuds are, battery, "Not on this device"); new Noise control tile cycles
  Off, Noise cancelling, Ambient. The service refreshes the tiles when the state changes.
* App: five pages (Home, Buds, Devices, Settings, Activity) behind a floating pill tab bar; iOS style grouped sections with
  titles above rounded cards; system grey and black backgrounds; real switches instead of "ON (tap to turn off)" buttons;
  segmented controls for earbuds, connection mode and theme; battery tiles in the Buds controls; quick noise control on Home;
  the status pill on Home starts and stops EarHop. Checked on the emulator in light and dark mode.

## 2026-10-28, connection mode switch on the Mac

* The popover has a Connection card: a three way switch (Bluetooth, Both, Wi-Fi) with a live dot per link (green working,
  orange nobody heard, grey off). Settings has a new Connection page with the same switch, what each mode means, when each
  device was last heard and over which link, and a warning if the Mac's name blocks Bluetooth LE.

## 2026-10-28, Bluetooth LE first, and no more music restarting on the Mac

* Fixed: after the Mac let go of the earbuds, the music paused and then started again on the speakers by itself. The pause
  worked, but browsers keep their audio output open after pausing, so 6 s later EarHop thought the audio was still playing
  and pressed the Play/Pause key, which restarted it (logs 08:58, 08:59, 09:38, 09:40 on 2026-10-28, "apps: helper").
  EarHop now never presses the toggle key on its own; only explicit Pause and Play commands are sent (the key only in the
  "Play/Pause key only" setting). The Accessibility banner shows only in that mode.
* Links: Bluetooth LE is now the main link and Wi-Fi runs alongside it. Every status goes out over both at once and the
  receiver keeps the newest copy, so a failing link costs nothing and there is no 10 s failover gap. Settings: "Bluetooth LE
  and Wi-Fi" (default), "Bluetooth LE only" (for testing), "Wi-Fi only". The status shows which links bring news right now.
* Both links carry one sequence number (Bluetooth LE its low 16 bits); `PeerOrder` (Swift and Kotlin, with tests) keeps only
  newer copies, treats repeats as "still here", and accepts a restarted device. Android merges peers under a lock.
* Android advertising is Balanced (Low power after a minute with no Bluetooth peer), scanning Low latency (Balanced in low
  power). The Mac no longer advertises in bursts.
* First real evidence: on 2026-10-28 09:40 the phone's status reached the Mac over Bluetooth LE.

## 2026-10-28, installable Mac app (1.0.0)

* `mac/make_dmg.sh` builds `dist/EarHop-1.0.0.dmg`: a universal (Apple silicon and Intel) EarHop.app with an icon, version
  1.0.0, minimum macOS 13, an Applications shortcut and an install guide. `build_app.sh` and the DMG share `package.sh`.
* The Mac connects the earbuds itself through macOS Bluetooth; Homebrew `blueutil` is no longer required and is only used as a
  second try when installed. The paired device list comes from macOS. (In-app connect is not yet verified on the real Buds.)
* Signed with the local "EarHop Local Signing" certificate; not notarized (needs an Apple Developer ID).

## 2026-10-28, code review fixes

* Mac: a call needs the microphone and the speaker busy together for 2 s (ends 2 s after the microphone is free). Dictation or an
  idle open microphone no longer takes the earbuds from the phone (`CallDetector`, with self tests).
* AirPods (both apps): only beacons within 8 dB of the strongest smoothed signal count, so someone else's AirPods nearby cannot
  pause or resume you; battery is read from the strongest source (`Beacon.pick`, `BeaconPick.pick`, with tests).
* Android drops duplicate and late copies of a status (same rule as the Mac: no newer sequence number and timestamp).
* Bluetooth LE fallback (both apps and tools/earhop_tool.py): bytes 13..15 now carry a signed minute stamp, so a recorded
  advertisement is refused after 2 minutes (new shared vector `ea0000071707e997e90831cf5fb05515`; older builds cannot read it).
  A peer's sequence number is forgotten after 30 s of silence, so a restarted device is heard at once. With no device heard for
  a minute the fallback goes to low power (Android low power scan and advertising, Mac 3 s advertising bursts every 30 s).
* Mac: the global hotkey handler is installed once (toggling the setting no longer makes one press take and release); the log
  rotates at 2 MB to earhop.log.1 and Copy log reads across the rotation; earbud wording follows the active pair.
* Android: the log is also written to files/earhop.log (rotated at 1 MB) and Copy log reads it, so it survives restarts and
  crashes; the Wi-Fi name and Do Not Disturb are checked twice a second (0.5 s cache) instead of four times; voice chat audio
  mode counts as a call only after 2 s (ringing and phone calls still at once); Take and Release report only their own result;
  the detection card has Galaxy Buds text and hides the AirPods only scanning option in Buds mode.

## 2026-10-27, no more 2 second ping-pong (reliability over speed)

* Cause found in the logs: the tablet was also named "phone", so the Mac saw one "phone" flick between playing and stopped every
  second; and when the Mac let go, its audio dropped out and restarted on the speakers, which the phone took as "Mac started playing"
  and handed the Buds back after about 2 s.
* A device that just let go or lost the earbuds no longer announces "playing" until its audio has really stopped.
* An owner only yields to playback that started after it got the earbuds, and only after 1 s of steady playback (was 0.4 s).
* Playback must last 1 s again before claiming (Mac and Android), reverting the 0.6 s speed change.
* When the earbuds leave unexpectedly, "playing in the last 1.5 s" counts for the pause, because the output drops out at that moment.
* Both apps detect two devices using one name and say so (Mac banner, Android dashboard, log). Tablets now default to the name "tab".
* New addresses of a peer are logged once instead of on every packet.
* Simulators now model the audio dropout; new tests for the ping-pong and a flickering peer fail on the old rules and pass now.

## 2026-10-27, pairing problems are visible

* Both apps report a device whose packets are refused because of a different secret or a clock more than 30 s off: a log line
  (`link: packets from phone refused: ...`), a banner in the Mac popover with a Pair button, and a note on the Android dashboard.
  The packets themselves are still never accepted. Self tests cover both reasons.
* Mac: when the audio is really still playing 6 s after an explicit pause (or still stopped after a play), the Play/Pause key is
  sent once. Pause lines now name the app producing the sound.

## 2026-10-27, faster switching

* Mac claims no longer wait for `blueutil --connect` to exit; EarHop watches the link every 0.1 s and moves on the moment it is up
  (blueutil kept running about 0.8 s after the Buds were connected). The log line `claim: link up X s after connect started` shows it.
* Playback must last 0.6 s instead of 1 s before a device claims (Mac default and Android). Mac setting: Handoff, Ignore sounds shorter than.
* Explicit pause and play are judged failed only after 6 s without effect, and never when a newer command was sent. The earlier
  2.5 s check could mistake stale audio output for a failed pause and press the toggle key, which may restart the music.

## 2026-10-27, reliability and redesign (Claude Opus)

Everything below passes the automated tests. None of it has been verified on the real devices yet; see HANDOFF.md section 9.

### Handoff safety
* New `HandoffCore` (Swift and Kotlin, line for line the same rules): an explicit state machine with the nine states from the
  integration brief, a pure function of one snapshot per tick, so every decision can be replayed in tests.
* Fixed the double pause: after EarHop paused or let go, the "lost the earbuds" rule pressed Play/Pause a second time and
  restarted music on the Mac speakers (seen in the Mac log on 2026-10-27 at 20:10:48, 20:11:29 and 20:12:10). The same guard now
  covers a pause before a release, so an earbud removal during a handoff also gives one pause only.
* Mac: explicit Pause and Play commands through the system media service instead of the Play/Pause toggle, verified after
  each use; the key is used once as a fallback only if the explicit command had no effect.
* Fixed grab back: an idle owner only lets go for playback that started after it got the earbuds, so a Quick Connect move or a
  manual take is not undone by audio that was already playing elsewhere.
* Claim blocking after a release now needs 2 s of real quiet, counted from 4 s after the release, so the playing flicker while
  sound moves to the speakers does not count as a new start.
* Automatic claims wait up to 8 s for the current owner to let go before connecting; Galaxy Buds get 12 s per attempt.
* Failed claims back off (2, 4, 8 s) before safe mode, so they can never loop quickly.
* A call on Android claims even when no music plays; the Mac still needs playback with the microphone (dictation is not a call).
* Every decision explains itself: `sm:` transition lines with all inputs, `hold:` lines saying why a device is not switching, and
  failure reasons with the next step.

### Ear detection
* Ear readings carry a source (`buds-rfcomm`, `airpods-beacon`, `airpods-direct`, `last-known`, `assumed`) and a confidence.
  Only medium or high confidence readings pause or resume.
* Android AirPods beacon: "none" is high confidence; a later "one" must hold for 1 s before replacing "none", because the second
  bud often reports late.
* Resume right after EarHop's own pause trusts the pause for 3 s even if the output still looks busy (both platforms).

### Galaxy Buds channel
* The status channel is closed before EarHop disconnects the Buds (the open channel made the Mac disconnect take about 10 s);
  in-process disconnect on the Mac with blueutil as a fallback.
* Frame checksums are checked. Bad frames are dropped only after one frame on the connection has passed, so a wrong checksum
  assumption cannot silence the Buds. Lengths over 600 bytes are treated as junk instead of stalling the parser.
* Exponential reconnect back off (2 s up to 60 s) on both platforms; a stale status (2 minutes) is no longer trusted.

### Network
* Peers are also reached directly at the address their last signed packet came from, and the Mac sends a subnet broadcast on
  every active interface. Unsigned packets are never accepted.
* Mac logs sleep, wake and network changes and announces its state at once afterwards; Android logs network changes.

### Interface
* Mac popover redesigned: one main card (earbuds, where they are, Playing, Paused, Ready or Switching), a four stage switching
  bar, why it is not switching, the last failure, battery and case chips, large Take and Release buttons, devices, recent
  events, and a Diagnostics section. The accent follows the earbuds (blue for AirPods, violet for Galaxy Buds) unless you
  pick a colour. The menu bar icon shows the earbuds, switching and safe mode.
* Mac Settings: a "Now" section on the Handoff page, and Permissions and control (Accessibility, Bluetooth, Local network,
  pause and play method) on the General page.
* Android: a matching dashboard card with switching stages, failure and hold reasons, chips, a safe mode Resume button (safe
  mode was not visible before) and Diagnostics. The notification shows the live state. New Auto switching tile. The home screen
  widget shows where the earbuds are. Take and Release from tiles, widget and shortcuts now go through the handoff controller.

### Tests
* Mac self test: 13 simulator timelines from the brief (Mac to phone, phone to Mac, pause then start within 2 s, stuck playing
  owner, 7 s disconnect, silent holder and safe mode, call, manual take while gated, removal during handoff, Quick Connect,
  ear pause and resume, low confidence, near tie), Buds frame fixtures, bad HMAC, stale and replayed packets.
* Android: `HandoffSimTest` (13 tests, the same timelines) and 6 new Buds frame tests. 48 tests in total.
* `tests/run.sh` now runs Python, Mac and Android tests.

### Sources
No external code was copied in this change. The Galaxy Buds frame layout and status offsets were taken earlier from the
MIT licensed omarchy-galaxy-buds-pro project (facts only; see HANDOFF.md section 5). The other repositories listed in the
integration brief (LibrePods, CAPod, OpenPods, GalaxyBudsClient, LiveBudsCli, MagicPodsCore, Budsy and others) were not
consulted for this change. Comparing the Buds offsets against them, and against frames captured from the real Buds, is still open.
