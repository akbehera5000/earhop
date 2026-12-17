package com.earhop.logger

import android.os.SystemClock

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.bluetooth.BluetoothA2dp
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.drawable.Icon
import android.media.AudioManager
import android.os.Build
import android.os.IBinder

/** Foreground service: once a second compute status, broadcast it, track peers. Every step is guarded so one failure cannot crash the app. */
class EarService : Service() {
    private var link: UdpLink? = null
    private var ble: BleLink? = null
    private var ears: EarScanner? = null
    private var aacp: AacpClient? = null
    private var lastAirPodsReleaseNotice = 0L
    private var pinAnnouncement: Pair<String, Long>? = null
    private var nextAirPodsRouteSend = Long.MAX_VALUE
    private var lastAirPodsRouteCheck = 0L
    private var lastAirPodsRoute: String? = null
    private var buds: BudsClient? = null
    private var a2dp: BluetoothA2dp? = null
    private var headset: android.bluetooth.BluetoothHeadset? = null
    private var thread: Thread? = null
    // Coalesce wear bursts and wake the existing loop without running playback actions on Bluetooth threads.
    private val wearChanged = java.util.concurrent.ArrayBlockingQueue<Unit>(1)
    @Volatile private var running = false
    private var controller: HandoffController? = null
    private var wake: android.os.PowerManager.WakeLock? = null
    private var wifiLock: android.net.wifi.WifiManager.WifiLock? = null
    private var netCallback: android.net.ConnectivityManager.NetworkCallback? = null
    private var btReceiver: android.content.BroadcastReceiver? = null
    private var lastStateLine = ""
    private var extras: Extras? = null
    private val startedAt = System.currentTimeMillis()
    /** The active earbuds; both can change while running (see detectEarbuds). */
    @Volatile private var useBuds = false
    @Volatile private var filter = ""
    private var lastEarbudCheck = 0L
    private var pendingPair: Pair<Boolean, Long>? = null
    private var ownerFilter = OwnerFilter()
    private var pairSwitchedAt = 0L
    @Volatile private var speaker = SpeakerPolicy()
    private var speakerRoute: SpeakerRoute? = null
    private val tabletMediaRoute = MediaRouteHold()
    private val speakerWorker = java.util.concurrent.Executors.newSingleThreadExecutor()
    @Volatile private var routing = false

    companion object {
        const val ACTION_TAKE = "com.earhop.logger.TAKE"
        const val ACTION_RELEASE = "com.earhop.logger.RELEASE"
        const val ACTION_TEST_PAUSE = "com.earhop.logger.TEST_PAUSE"
        const val ACTION_TEST_SPEAKER = "com.earhop.logger.TEST_SPEAKER"
    }

    override fun onBind(i: Intent?): IBinder? = null

    private fun handleAction(action: String?) {
        try {
            val filter = Earbuds.filter(this)
            val bm = getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
            val c = Claimer(this, bm.adapter, { a2dp }) { headset }
            val ctl = controller
            when {
                ctl != null -> ctl.manual(action == ACTION_TAKE)
                action == ACTION_TAKE -> if (c.take(filter) != true) EhLog.w("claim failed: connect from Bluetooth settings instead")
                action == ACTION_RELEASE -> c.release(filter)
            }
        } catch (e: Exception) {
            EhLog.w("claim error: ${e.message}")
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action
        if (action == ACTION_TEST_PAUSE) {
            if (running) controller?.testPause()
            return START_STICKY
        }
        if (action == ACTION_TEST_SPEAKER) {
            if (running) testSpeaker()
            return START_STICKY
        }
        if (action == ACTION_TAKE || action == ACTION_RELEASE) {
            if (running) Thread { handleAction(action) }.start()
            return START_STICKY
        }
        if (running) return START_STICKY

        if (!startForegroundSafely()) {
            EhState.error = "Could not start. Grant Bluetooth and location permission, then press Start."
            stopSelf()
            return START_NOT_STICKY
        }

        val p = getSharedPreferences("earhop", MODE_PRIVATE)
        p.edit().putBoolean("keepRunning", true).apply()
        val name = p.getString("name", if (resources.configuration.smallestScreenWidthDp >= 600) "tab" else "phone")
            ?: "phone"
        val secret = p.getString("secret", "") ?: ""
        useBuds = Earbuds.isBuds(this)
        filter = Earbuds.filter(this)
        EhState.error = null
        EhLog.w("service start dev=$name selftest=${Proto.selfTest()}")

        try {
            link = UdpLink(this, 47474, secret, name) { s -> NameBook.add(s.dev); onPeer(s, "wifi"); EdgeSharing.heard(this,s.dev) }
            link?.start()
        } catch (e: Exception) {
            EhLog.w("wifi link failed: ${e.message}")
            link = null
        }
        NameBook.setup(secret, p.getStringSet("knownDevices", emptySet()) ?: emptySet())
        NameBook.onChange = { all ->
            getSharedPreferences("earhop", MODE_PRIVATE).edit().putStringSet("knownDevices", all.filter { it !in setOf("mac", "phone", "tab") }.toSet()).apply()
        }
        try { ble = BleLink(this, secret, name) { s -> onPeer(s, "ble") } } catch (e: Exception) { EhLog.w("ble init failed: ${e.message}") }
        ble?.onUnknownId = { id, d -> ClipSync.lookupName(id, d) }
        EhState.statusRows = { statusRows() }
        try { openA2dp() } catch (e: Exception) { EhLog.w("a2dp failed: ${e.message}") }
        startEarbudParts()

        // Keep the CPU and Wi-Fi awake so packets keep flowing with the screen off.
        try {
            wake = (getSystemService(Context.POWER_SERVICE) as android.os.PowerManager)
                .newWakeLock(android.os.PowerManager.PARTIAL_WAKE_LOCK, "earhop:loop").apply { setReferenceCounted(false); acquire() }
            @Suppress("DEPRECATION")
            wifiLock = (applicationContext.getSystemService(Context.WIFI_SERVICE) as android.net.wifi.WifiManager)
                .createWifiLock(android.net.wifi.WifiManager.WIFI_MODE_FULL_HIGH_PERF, "earhop:wifi").apply { setReferenceCounted(false); acquire() }
        } catch (e: Exception) { EhLog.w("lock failed: ${e.message}") }

        try {
            val bm = getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
            val route = SpeakerRoute(this, bm.adapter) { a2dp }
            speakerRoute = route
            controller = HandoffController(this, name, Claimer(this, bm.adapter, { a2dp }) { headset }, route,
                filter, { f -> isOwner(f) }) { isOwner(filter) }
        } catch (e: Exception) { EhLog.w("controller failed: ${e.message}") }

        // Clipboard sync (Bluetooth LE and Wi-Fi).
        EhState.wifiPeers = { skip -> link?.peerHostsExcept(skip) ?: emptyList() }
        EhState.wifiHostsOf = { dev -> link?.hostsOf(dev) ?: emptyList() }
        try { ClipSync.start(this) } catch (e: Exception) { EhLog.w("clip: start failed ${e.message}") }
        // Check the root Bluetooth helper once in the background, so no switch waits for it (or tries it when it fails).
        getSharedPreferences("earhop", MODE_PRIVATE).let { p ->
            if (p.getBoolean("rootGranted", false) && p.getBoolean("useRoot", false)) Thread { RootShell.btHelperWorks(this) }.start()
        }
        extras = Extras(this).also { x ->
            ClipSync.onControl = onControl@{ _, item ->
                when (item.kind) {
                    "airpods-release" -> receiveRelease(item, secret, "airpods")
                    "buds-release" -> if (useBuds && item.to == name) receiveRelease(item, secret, "buds")
                    "audio-move" -> android.os.Handler(mainLooper).post { receiveMove(item, name) }
                    BudsPresentation.KIND -> {
                        val now = System.currentTimeMillis()
                        val (profile, picture) = BudsPresentation.decode(item.data.toString(Charsets.UTF_8)) ?: return@onControl
                        val peer = EhState.peers[item.dev] ?: return@onControl
                        val previous = EhState.peerBudsPresentation
                        if (!EhState.owner && peer.owner && peer.prof == profile && now - peer.seenAt in 0L until 5000L &&
                            (previous?.device != item.dev || previous.stamp < item.ts) &&
                            ClockGuard.shared.fresh(item.dev, item.ts, now, BudsPresentation.MAX_AGE_MS)) {
                            EhState.peerBudsPresentation = PeerBudsPresentation(item.dev, profile, item.ts, picture)
                        }
                    }
                    "earbuds-pin" -> {
                        val fields = item.data.toString(Charsets.UTF_8).split(",")
                        if (fields.size == 2 && fields[0] in setOf("airpods", "buds") && fields[1] in setOf("0", "1")) {
                            controller?.receivePin(item.dev, fields[0], fields[1] == "1", item.ts)
                        }
                    }
                    else -> x.onControl(item)
                }
            }
        }
        controller?.onMediaMove = { peer, profile ->
            android.os.Handler(mainLooper).post { if (running) announceMove(peer, profile) }
        }
        ble?.onRecovered = { ClipSync.restartGatt() }

        // When Android's Bluetooth is switched off and on (or its process restarts), every scan and the clipboard
        // service registered before are gone and must be set up again; only advertising would come back by itself.
        try {
            val r = object : android.content.BroadcastReceiver() {
                override fun onReceive(c: Context, i: Intent) {
                    if (i.action == Intent.ACTION_USER_PRESENT) {
                        unlockedAt = System.currentTimeMillis()
                        ClipSync.flushCopy(applicationContext)
                        ClipboardProbe.start(applicationContext, quiet = true)
                        return
                    }
                    val st = i.getIntExtra(android.bluetooth.BluetoothAdapter.EXTRA_STATE, -1)
                    if (st == android.bluetooth.BluetoothAdapter.STATE_ON) {
                        EhLog.w("bluetooth: on again, setting up scans and the clipboard service")
                        android.os.Handler(mainLooper).postDelayed({ if (running) recoverBluetooth() }, 1500)
                    } else if (st == android.bluetooth.BluetoothAdapter.STATE_OFF) EhLog.w("bluetooth: off")
                }
            }
            val f = android.content.IntentFilter(android.bluetooth.BluetoothAdapter.ACTION_STATE_CHANGED)
            f.addAction(Intent.ACTION_USER_PRESENT)
            if (Build.VERSION.SDK_INT >= 33) registerReceiver(r, f, Context.RECEIVER_EXPORTED) else registerReceiver(r, f)
            btReceiver = r
        } catch (e: Exception) { EhLog.w("bluetooth: state receiver failed ${e.message}") }

        // Log network changes: a switch of Wi-Fi network or a lost connection explains peers going quiet.
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager
            val cb = object : android.net.ConnectivityManager.NetworkCallback() {
                override fun onAvailable(n: android.net.Network) {
                    link?.networkChanged()
                    EhLog.w("network: available")
                }
                override fun onLinkPropertiesChanged(n: android.net.Network, properties: android.net.LinkProperties) {
                    link?.networkChanged()
                }
                override fun onLost(n: android.net.Network) {
                    link?.networkChanged()
                    EhLog.w("network: lost, Bluetooth LE takes over after 10 s")
                }
            }
            cm.registerDefaultNetworkCallback(cb)
            netCallback = cb
        } catch (e: Exception) { EhLog.w("network: callback failed ${e.message}") }

        running = true
        EhState.running = true
        EdgeSharing.refresh(this)
        thread = Thread({
            var seq = 0
            var lastKey = ""
            var lastSendAt = 0L
            var picturePublishedAt = 0L
            var pictureSent: String? = null
            var lastLogAt = 0L
            val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val audioPrefs = getSharedPreferences("earhop", MODE_PRIVATE)
            var lastVolumeRecovery = 0L
            var airPodsWereConnected = false
            var hadLocalMediaLink = false
            while (running) {
                try {
                    val audioNow = System.currentTimeMillis()
                    if (audioNow - lastVolumeRecovery >= 1000) {
                        lastVolumeRecovery = audioNow
                        AirPodsLocator.recoverVolume(audioPrefs, am)
                    }
                    // Apply a newer explicit selection before the tick can start a handoff for the old pair.
                    val selectionChanged = Earbuds.choice(this) != audioPrefs.getString("earbudsMode", "auto")
                    if (audioNow - lastEarbudCheck >= 2000 || controller?.autoClaimedPair != null ||
                        (selectionChanged && controller?.handoffPending() != true)) {
                        lastEarbudCheck = audioNow
                        detectEarbuds()
                        ShareTargets.publish(this, EhState.peers.keys.filter { it != name }.sorted())
                    }
                    val localMediaLink = isOwner(filter)
                    if (hadLocalMediaLink && !localMediaLink) aacp?.mediaLinkLost()
                    hadLocalMediaLink = localMediaLink
                    val reading = if (useBuds) (buds?.reading() ?: EarReading.UNKNOWN) else (ears?.reading ?: EarReading.UNKNOWN)
                    val ear = reading.ear
                    EhState.earReading = reading
                    EhState.wornAirPod = if (!useBuds && ear == "one") ears?.wornSide else null
                    val profile = if (useBuds) "buds" else "airpods"
                    val mode = am.mode
                    val call = AppRules.isCall(mode, EarMediaListener.hasActiveCall)
                    val peerOwns = EhState.holder(profile, audioNow) != null
                    val localOutput = if (localMediaLink) speakerRoute?.musicOutput(filter) else null
                    val deferOwnership = !useBuds && !call && controller?.pinned != true && !speaker.onSpeaker &&
                        localOutput != MediaOutput.EARBUDS && (peerOwns || controller?.core?.holdingMediaIntent == true)
                    val owner = ownerFilter.update(localMediaLink && !deferOwnership, audioNow,
                        controller?.letGoAt ?: 0L, peerOwns || deferOwnership)
                    if (call && EhState.budsClient?.fitActive == true) EhState.budsClient?.cancelFit()
                    val voiceInput = !owner && !call && (mode == AudioManager.MODE_IN_COMMUNICATION ||
                        runCatching { am.activeRecordingConfigurations.isNotEmpty() }.getOrDefault(false))
                    val media = AppRules.handoffPlaying(this, am, audioNow, suppress = voiceInput)
                    val playing = !AirPodsLocator.isActive && AppRules.effectivePlaying(this, media)
                    ears?.setGentle(getSharedPreferences("earhop", MODE_PRIVATE).getBoolean("gentle", false) && owner && playing)
                    if (owner != EhState.owner && EhState.running) EhLog.w("owner: ${EhState.owner} -> $owner")
                    EhState.playing = playing; EhState.ear = ear; EhState.owner = owner; EhState.call = call
                    EhState.airPodsOwner = !useBuds && owner
                    if (audioNow - lastAirPodsRouteCheck >= 1000) {
                        lastAirPodsRouteCheck = audioNow
                        publishAirPodsRoute(am, call, audioNow)
                    }
                    val airPodsConnected = EhState.airPodsConnected()
                    if (airPodsConnected && !airPodsWereConnected) EhState.airPodsHandoffUntil = 0
                    airPodsWereConnected = airPodsConnected
                    EhState.airPodsInCase = if (EhState.airPodsOwner) ears?.inCase.orEmpty() else emptySet()
                    // Send at once when something changed, otherwise once a second as a heartbeat.
                    // Stale audio right after letting go is not announced as playing (see HandoffCore.advertisedPlaying).
                    val mediaOutput = localOutput ?: if (owner || playing) speakerRoute?.musicOutput(filter) ?: MediaOutput.UNKNOWN else MediaOutput.UNKNOWN
                    EhState.mediaOutput = mediaOutput
                    val verifiedEarbudOutput = mediaOutput == MediaOutput.EARBUDS
                    val returnToInterruptedPlayer = controller?.wantsCallReturn(audioNow, playing, call) == true
                    val movingMedia = playing || returnToInterruptedPlayer
                    controller?.onSpeaker = speaker.onSpeaker && mediaOutput == MediaOutput.SPEAKER
                    controller?.mediaOutput = mediaOutput
                    controller?.attention = attention()
                    controller?.tick(movingMedia, reading, owner, call, EhState.peers.values, AppRules.preferredPlaying(this))
                    val wantsEarbuds = if (owner) playing && verifiedEarbudOutput else
                        controller?.canAdvertiseMedia == true &&
                            (returnToInterruptedPlayer || playing || controller?.core?.holdingMediaIntent == true)
                    // The Tab can finish A2DP after wear proof expires. Report actual playback without reopening the claim.
                    val tabletPlaying = tabletMediaRoute.update(isTabS7Plus(android.os.Build.MODEL) && !useBuds &&
                        owner && localMediaLink && !peerOwns && !call && playing && verifiedEarbudOutput &&
                        reading.trusted && (ear == "one" || ear == "both") && controller?.handoffPending() == false,
                        SystemClock.elapsedRealtime(), 250)
                    if (tabletPlaying && EhState.confirmTabletMediaRoute())
                        EhLog.w("AirPods: tablet media output confirmed after the initial wait")
                    val shown = controller?.core?.advertisedPlaying(wantsEarbuds, tabletPlaying) ?: wantsEarbuds
                    val wireEar = if (reading.trusted && (owner || !shown || ear != "none")) ear else "unknown"
                    val key = "$shown|$wireEar|$owner|$call|$useBuds|${attention()}"
                    val now = System.currentTimeMillis()
                    val releaseNow = SystemClock.elapsedRealtime()
                    val pendingRelease = controller?.airPodsReleasedForHandoffUntil?.let { it > releaseNow } == true
                    val peerTookAirPods = pendingRelease && EhState.peers.values.any {
                        it.owner && it.prof == "airpods" && now - it.seenAt in 0L until 5000L
                    }
                    if (peerTookAirPods) controller?.airPodsReleasedForHandoffUntil = 0
                    val released = pendingRelease && !peerTookAirPods && !useBuds && !owner &&
                        releaseNow - lastAirPodsReleaseNotice >= 1000
                    val budsRelease = controller?.budsRelease?.takeIf { useBuds && !owner && now - it.at in 0 until 5000 }
                    if (controller?.budsRelease?.let { now - it.at >= 5000 } == true) controller?.budsRelease = null
                    if (released || budsRelease != null || key != lastKey || now - lastSendAt >= 1000) {
                        lastKey = key
                        lastSendAt = now
                        seq++
                        val st = Status(name, now, seq, shown, wireEar, owner, call, if (useBuds) "buds" else "airpods", att = attention())
                        sendStatus(st)
                        if (budsRelease != null && controller?.budsRelease === budsRelease) {
                            controller?.budsRelease = null
                            ClipSync.sendControl(this, "buds-release", Proto.encode(st, secret), budsRelease.peer)
                        }
                        if (released) {
                            lastAirPodsReleaseNotice = releaseNow
                            val target = controller?.releasedTo?.takeIf { it.profile == "airpods" }?.peer
                            ClipSync.sendControl(this, "airpods-release", Proto.encode(st, secret), target)
                        }
                    }
                    val animate = owner && shown && !call
                    val placement = buds?.takeIf { useBuds && owner && reading.trusted && it.connected }?.snapshot()
                    val picture = BudsPresentation.local(wireEar, animate, placement?.placeL, placement?.placeR,
                        EhState.wornAirPod, EhState.airPodsInCase)
                    EhState.budsPresentation = picture
                    if (owner) {
                        val needed = animate || picture != BudsPresentation.fallback(wireEar, false)
                        val data = picture.encode(profile)
                        if (needed && (pictureSent != data || now - picturePublishedAt >= 8000) ||
                            !needed && pictureSent != null) {
                            ClipSync.sendControl(this, BudsPresentation.KIND, data.toByteArray(), null)
                            picturePublishedAt = now
                            pictureSent = if (needed) data else null
                        }
                    } else pictureSent = null
                    extras?.let { x -> x.batteryTick(); x.volumeTick(owner); x.settingsTick(); x.sleepTick(owner, controller) }
                    val pinned = owner && controller?.pinned == true
                    pinAnnouncement?.first?.let { previous ->
                        if (!pinned || previous != profile) {
                            ClipSync.sendControl(this, "earbuds-pin", "$previous,0".toByteArray(), null)
                            pinAnnouncement = null
                        }
                    }
                    if (pinned && audioNow - (pinAnnouncement?.second ?: 0L) >= 5000) {
                        ClipSync.sendControl(this, "earbuds-pin", "$profile,1".toByteArray(), null)
                        pinAnnouncement = profile to audioNow
                    }
                    speakerTick(reading, owner, call, mediaOutput, recoverPlayback = !useBuds && localMediaLink &&
                        !peerOwns && playing && controller?.canAdvertiseMedia == true)
                    updateNotification()
                    // Only when it changes (and once every 10 minutes): a line every 5 s used up the log quota on phones
                    // that rate limit app logs, and the lines that matter were dropped.
                    val stateLine = "state: playing=$playing ear=$ear owner=$owner call=$call"
                    if (stateLine != lastStateLine || now - lastLogAt >= 600_000) {
                        lastStateLine = stateLine
                        lastLogAt = now
                        EhLog.w(stateLine)
                    }
                } catch (e: Exception) {
                    EhLog.w("loop error: ${e.javaClass.simpleName} ${e.message}")
                }
                try { wearChanged.poll(250, java.util.concurrent.TimeUnit.MILLISECONDS) } catch (e: InterruptedException) { break }
            }
        }, "earhop-loop")
        thread?.start()
        return START_STICKY
    }

    /**
     * Speaker fallback: audio started while the connected earbuds are out of your ears plays on this device's speaker,
     * and moves back to the earbuds when one goes back in. Runs whether or not automatic switching is on.
     */
    private fun speakerTick(reading: EarReading, owner: Boolean, call: Boolean, output: MediaOutput, recoverPlayback: Boolean) {
        val route = speakerRoute ?: return
        if (routing) return
        val enabled = getSharedPreferences("earhop", MODE_PRIVATE).getBoolean("speakerFallback", true)
        val act = speaker.update(SystemClock.elapsedRealtime(), enabled, owner, reading, output,
            call || controller?.handoffPending() == true, recoverPlayback)
        EhState.onSpeaker = speaker.onSpeaker && output == MediaOutput.SPEAKER
        if (act == null) return
        val target = filter
        val policy = speaker
        val recovering = act == SpeakerPolicy.Action.TO_EARBUDS && !policy.onSpeaker
        routing = true
        speakerWorker.execute {
            val toSpeaker = act == SpeakerPolicy.Action.TO_SPEAKER
            val wanted = if (toSpeaker) MediaOutput.SPEAKER else MediaOutput.EARBUDS
            fun stillValid(): Boolean {
                if (target != filter || policy !== speaker || EhState.call || !EhState.owner ||
                    controller?.handoffPending() == true) return false
                if (recovering && (!EhState.playing || controller?.canAdvertiseMedia != true)) return false
                val wear = EhState.earReading
                val enabledNow = getSharedPreferences("earhop", MODE_PRIVATE).getBoolean("speakerFallback", true)
                val selected = route.musicOutput(target)
                if (selected != output && selected != wanted) return false
                return if (toSpeaker) enabledNow && wear.trusted && wear.ear == "none"
                       else (!recovering && !enabledNow) || wear.trusted && wear.ear != "none"
            }
            try {
                if (!stillValid()) {
                    policy.cancelled(act)
                    return@execute
                }
                val ok = route.musicOutput(target) == wanted ||
                    if (toSpeaker) route.toSpeaker(target, ::stillValid) else route.toEarbuds(target, ::stillValid)
                if (!ok && !stillValid()) {
                    policy.cancelled(act)
                    return@execute
                }
                if (target != filter || policy !== speaker) return@execute
                val exhausted = policy.routed(act, ok)
                EhState.onSpeaker = policy.onSpeaker && route.musicOutput(target) == MediaOutput.SPEAKER
                if (exhausted && toSpeaker && stillValid() && route.musicOutput(target) == MediaOutput.EARBUDS) {
                    // Some phones refuse changing the active output while A2DP stays connected.
                    val released = controller?.releaseForSpeaker(target)
                    EhLog.w("speaker: out-of-ear Bluetooth release requested, result=$released")
                }
            } catch (e: Exception) {
                policy.routed(act, false)
                EhLog.w("speaker: route failed (${e.javaClass.simpleName})")
            }
            finally { routing = false }
        }
    }

    /** Settings, Test speaker: media to the speaker for 5 seconds, then back to the earbuds. */
    private fun testSpeaker() {
        val route = speakerRoute ?: return
        speakerWorker.execute {
            EhLog.w("speaker: test, media to the speaker for 5 s")
            if (route.toSpeaker(filter)) { Thread.sleep(5000); route.toEarbuds(filter) }
        }
    }

    /** Starts the parts that belong to the active earbuds: the Galaxy Buds channel, or the AirPods scanner and channel. */
    /** The Status card: whether each link really works, and when each device was last heard and how. */
    private fun statusRows(): List<StatusRow> {
        val now = System.currentTimeMillis()
        // Coarse on purpose: the card changes only when this does, so the screen still settles.
        fun ago(t: Long) = if (t <= 0L) "never" else ((now - t) / 1000).let { if (it < 15) "just now" else if (it < 60) "under a minute ago" else "${it / 60} min ago" }
        val bt = (getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager).adapter?.isEnabled == true
        val b = ble
        val rows = ArrayList<StatusRow>()
        rows += StatusRow("Bluetooth", bt, if (bt) "On" else "Off")
        rows += StatusRow("Bluetooth LE advertising", b?.active == true && b.advertisingOk, when {
            b?.advertisingOk == true -> "Other devices can hear this device"
            b?.advertisingCapacityLimited == true -> "Android has no free advertising slot. Scanning still works."
            else -> "Not advertising"
        })
        rows += StatusRow("Bluetooth LE scan", b?.active == true && !b.scanFailed && (b.lastScanStart > 0L),
            if (b?.scanFailed == true) "Failed, being set up again" else "Running since ${ago(b?.lastScanStart ?: 0L)}")
        rows += StatusRow("Heard over Bluetooth LE", now - (b?.lastPeerAt ?: 0L) < 15_000, "Last device ${ago(b?.lastPeerAt ?: 0L)}")
        rows += StatusRow("Bluetooth clipboard service", ClipSync.gattUp, if (ClipSync.gattUp) "Ready for clips over Bluetooth" else "Not registered")
        rows += StatusRow("Wi-Fi link", now - (link?.lastHeard ?: 0L) < 15_000, "Last device ${ago(link?.lastHeard ?: 0L)}")
        rows += StatusRow("Wi-Fi clipboard port", ClipSync.portOpen, if (ClipSync.portOpen) "Listening" else "Not listening")
        rows += StatusRow("Switching link now", null, EhState.transport)
        for ((dev, ps) in EhState.peers.toSortedMap()) {
            val hosts = EhState.wifiHostsOf(dev).mapNotNull { it.hostAddress }
            val off = ClockGuard.shared.offset(dev)
            val clock = when { off == null -> "clock unknown"; Math.abs(off) < 2000 -> "clock in step"; else -> "clock ${if (off > 0) "ahead" else "behind"} by ${Math.abs(off) / 1000} s" }
            val refused = EhState.clockRefused[dev]?.takeIf { now - it < 300_000 }?.let { ", copies refused for the clock ${ago(it)}" } ?: ""
            val bleAt = EhState.bleDevices[dev]?.second ?: 0L
            rows += StatusRow(ClipSync.pretty(dev), now - ps.seenAt < 15_000,
                "Heard ${ago(ps.seenAt)} over ${if (ps.via == "ble") "Bluetooth LE" else "Wi-Fi"} · Bluetooth LE ${ago(bleAt)} · " +
                    (if (hosts.isEmpty()) "no Wi-Fi address" else "Wi-Fi ${hosts.joinToString(", ")}") + " · $clock$refused")
        }
        return rows
    }

    @Volatile private var unlockedAt = 0L
    /** Follow my attention: the user unlocked this device in the last 30 s (Android tells apps about unlocking only). */
    private fun attention(): Boolean = System.currentTimeMillis() - unlockedAt < 30_000

    /** Sets up everything that registers with Android's Bluetooth again, after it came back on. */
    private fun recoverBluetooth() {
        try { ble?.restart("Bluetooth came back") } catch (e: Exception) { EhLog.w("ble restart failed: ${e.message}") }
        if (ble?.active != true) ClipSync.restartGatt() // otherwise ble.onRecovered did it
        ears?.let { e -> try { e.stop(); e.start() } catch (x: Exception) { EhLog.w("ear: restart failed ${x.message}") } }
    }

    private fun startEarbudParts() {
        if (useBuds) {
            try {
                buds = BudsClient(this, { Earbuds.filter(this) }) { isOwner(filter) }.also { c ->
                    val p = getSharedPreferences("earhop", MODE_PRIVATE)
                    c.onWearChanged = { wearChanged.offer(Unit) }
                    c.onEqualizerChoice = { value ->
                        if (p.getBoolean("ownBudsSettings", true)) p.edit().putString("budsEq", value).apply()
                    }
                    c.ownEqualizer = {
                        if (p.getBoolean("ownBudsSettings", true)) p.getString("budsEq", null) else null
                    }
                    c.start()
                }
            } catch (e: Exception) { EhLog.w("buds init failed: ${e.message}") }
        } else {
            try { ears = EarScanner(this, -75, false).also { it.start() } } catch (e: Exception) { EhLog.w("ear scan failed: ${e.message}") }
            try {
                aacp = AacpClient({ connectedEarbuds(filter) }) { e ->
                    if (ears?.setAacp(e) == true) wearChanged.offer(Unit)
                }.also { it.start(); EhState.aacpClient = it }
            } catch (e: Exception) { EhLog.w("aacp init failed: ${e.message}") }
        }
    }

    private fun stopEarbudParts() {
        EhState.airPodsBeaconBattery = null
        try { buds?.stop() } catch (e: Exception) { }
        try { aacp?.stop() } catch (e: Exception) { }
        try { ears?.stop() } catch (e: Exception) { }
        buds = null; aacp = null; ears = null; EhState.aacpClient = null
    }

    /**
     * Which earbuds to use: chosen by hand ("airpods" or "buds"), or automatic (the default): the pair connected to this
     * device, else the pair of the device that has the earbuds (it says so in its status), else no change.
     */
    @SuppressLint("MissingPermission")
    private fun detectEarbuds() {
        val p = getSharedPreferences("earhop", MODE_PRIVATE)
        val wear = EhState.earReading
        if (EhState.owner && !Earbuds.automatic(this) && !speaker.onSpeaker && wear.trusted &&
            wear.ear != "none" && speakerRoute?.musicOutput(Earbuds.otherFilter(this)) == MediaOutput.EARBUDS) {
            controller?.claimer?.makeActive(filter)
        }
        // Earbud names edited on the Buds page apply at once.
        Earbuds.filter(this).let { if (it != filter && Earbuds.isBuds(this) == useBuds) {
            speaker = SpeakerPolicy()
            filter = it
            controller?.filter = it
        } }
        val mode = Earbuds.choice(this)
        // Let an in-flight handoff finish with its original pair.
        if (controller?.handoffPending() == true) {
            pendingPair = null
            return
        }
        if (p.getString("earbudsMode", "auto") != mode && (mode == "auto" || useBuds == (mode == "buds"))) {
            pendingPair = null
            p.edit().putString("earbudsMode", mode).apply()
        }
        val confirmedPair = controller?.takeAutoClaimedPair()?.takeIf { mode == "auto" }
            ?.takeIf { isOwner(Earbuds.otherFilter(this)) }
        val want: Boolean = when (mode) {
            "airpods" -> false
            "buds" -> true
            else -> if (confirmedPair != null) {
                confirmedPair == "buds"
            } else {
                val names = try { a2dp?.connectedDevices?.mapNotNull { it.name } ?: emptyList() } catch (e: Exception) { emptyList() }
                val budsName = p.getString("filterBuds", "Buds2 Pro") ?: "Buds2 Pro"
                val podsName = p.getString("filter", "AirPods") ?: "AirPods"
                val now = System.currentTimeMillis()
                val owners = EhState.peers.values.filter { it.owner && now - it.seenAt < 5000 }
                val holder = owners.filter { it.prof == "buds" || it.prof == "airpods" }
                    .maxWithOrNull(compareBy({ it.seenAt }, { it.name }))
                // This device's own reading covers only the active pair (its Buds channel or AirPods scanner runs).
                val r = EhState.earReading
                val worn = r.trusted && (r.ear == "both" || r.ear == "one")
                val out = r.trusted && r.ear == "none"
                Earbuds.autoPick(useBuds, names.any { it.contains(budsName, ignoreCase = true) }, names.any { it.contains(podsName, ignoreCase = true) },
                    holder?.prof, budsWorn = useBuds && worn, airpodsWorn = !useBuds && worn,
                    holderWorn = holder != null && (holder.ear == "both" || holder.ear == "one"),
                    nobodyHolds = owners.isEmpty(),
                    budsOut = useBuds && out, airpodsOut = !useBuds && out) ?: useBuds
            }
        }
        // Switch only when the new pick holds for 3.5 s, and not within 10 s of the last switch: one odd reading must
        // never change the pair (each change used to pause and resume the audio).
        val now = System.currentTimeMillis()
        if (want == useBuds) { pendingPair = null; return }
        if (mode == "auto" && confirmedPair == null) {
            val pend = pendingPair
            if (pend == null || pend.first != want) { pendingPair = want to now; return }
            if (now - pend.second < 3500 || now - pairSwitchedAt < 10_000) return
        }
        pendingPair = null; pairSwitchedAt = now
        controller?.earbudsChanged()
        ownerFilter = OwnerFilter()
        EhState.owner = false
        controller?.airPodsReleasedForHandoffUntil = 0
        controller?.budsRelease = null
        EhState.airPodsHandoffUntil = 0
        controller?.letGoAt = now
        EhLog.w("earbuds: switching to ${if (want) "Galaxy Buds2 Pro" else "AirPods"} ($mode)")
        stopEarbudParts()
        p.edit().putString("earbudsMode", mode).putString("earbuds", if (want) "buds" else "airpods").apply()
        useBuds = want
        speaker = SpeakerPolicy()
        filter = Earbuds.filter(this)
        controller?.filter = filter
        startEarbudParts()
    }

    /**
     * Bluetooth LE is the main link and Wi-Fi runs alongside it ("both", the default): every status goes out over both at
     * once and receivers keep the newest copy (PeerOrder), so a failing link costs nothing and there is no failover gap.
     * "ble" uses Bluetooth LE only (for testing it), "wifi" uses Wi-Fi only.
     */
    private fun sendStatus(st: Status) {
        val mode = getSharedPreferences("earhop", MODE_PRIVATE).getString("transport", "both") ?: "both"
        val b = ble
        val wantBle = mode != "wifi" && b != null
        if (b != null && wantBle != b.active) {
            try { b.setActive(wantBle) } catch (e: Exception) { EhLog.w("ble switch failed: ${e.message}") }
            EhLog.w("transport: Bluetooth LE ${if (wantBle) "on" else "off"} (mode $mode)" +
                if (wantBle && !b.supported) ", needs the device name mac, phone or tab" else "")
        }
        // Wi-Fi also runs when the handoff uses Bluetooth only but clipboard sync is on: its packets tell the other
        // devices this one's current address (clips go to it directly). Their handoff ignores them in that mode.
        if (mode != "ble" || clipNeedsWifi()) link?.send(st)
        if (b != null && b.active) try { b.advertise(st, announceOwnership = Earbuds.automatic(this)) } catch (e: Exception) { EhLog.w("ble advertise failed: ${e.message}") }
        // Which links actually bring news from other devices right now.
        val now = System.currentTimeMillis()
        val viaBle = b != null && b.active && now - b.lastPeerAt < 10000
        val viaWifi = mode != "ble" && now - (link?.lastHeard ?: 0L) < 10000
        val label = when {
            viaBle && viaWifi -> "Bluetooth LE + Wi-Fi"
            viaBle -> "Bluetooth LE"
            viaWifi -> "Wi-Fi"
            mode == "wifi" -> "Wi-Fi (nobody heard)"
            mode == "ble" -> "Bluetooth LE (nobody heard)"
            else -> "Bluetooth LE + Wi-Fi (nobody heard)"
        }
        if (label != EhState.transport) { EhLog.w("transport: $label"); EhState.transport = label }
    }

    /** Images and long text always travel over Wi-Fi, so the clipboard needs current Wi-Fi addresses whenever it is on. */
    private fun clipNeedsWifi(): Boolean = getSharedPreferences("earhop", MODE_PRIVATE).getBoolean("clipSync", true)

    private fun announceMove(peer: String, profile: String) {
        val token = java.util.UUID.randomUUID()
        ClipSync.sendControl(this, "audio-move", "offer|$profile|$token".toByteArray(), peer)
    }

    private fun receiveMove(item: ClipItem, self: String) {
        if (item.to != self || EhState.call || !running ||
            !ClockGuard.shared.fresh(item.dev, item.ts, System.currentTimeMillis(), 25_000)) return
        val (verb, profile) = AudioMove.parse(item.data.toString(Charsets.UTF_8)) ?: return
        val release = controller?.releasedTo ?: return
        if (verb != "offer" || profile != (if (useBuds) "buds" else "airpods") ||
            release.peer != item.dev || release.profile != profile ||
            System.currentTimeMillis() - release.at >= 25_000) return
        showMoveBanner(item.dev)
    }

    private fun showMoveBanner(peer: String) {
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel("audio_moves", "Audio moves", NotificationManager.IMPORTANCE_HIGH).apply {
            setSound(null, null)
            enableVibration(false)
        })
        val title = if (peer == "phone") "phone" else ClipSync.pretty(peer)
        val notification = Notification.Builder(this, "audio_moves").setSmallIcon(R.drawable.ic_stat_earhop)
            .setContentTitle("Moved to $title").setOnlyAlertOnce(true).setAutoCancel(true)
            .setTimeoutAfter(20_000).build()
        runCatching { nm.notify(72, notification) }
    }

    @Synchronized
    private fun receiveRelease(item: ClipItem, secret: String, profile: String) {
        val now = System.currentTimeMillis()
        val status = Proto.decode(item.data, item.data.size, secret, now) ?: return
        if (status.dev != item.dev || status.v != 4 || status.owner || status.prof != profile ||
            !ClockGuard.shared.fresh(item.dev, status.ts, now, 5000)) return
        onPeer(status, "handoff")
        if (profile != "airpods") return
        val peer = EhState.peers[item.dev] ?: return
        if (!peer.owner && peer.ts == status.ts && !EhState.airPodsConnected(now)) {
            EhState.airPodsHandoffUntil = SystemClock.elapsedRealtime() + 15_000
        }
    }

    @Synchronized
    private fun onPeer(s: Status, via: String) {
        // "Bluetooth" only: Wi-Fi packets (sent for the clipboard) only tell addresses, they do not count for the handoff.
        if (via == "wifi" && getSharedPreferences("earhop", MODE_PRIVATE).getString("transport", "both") == "ble") return
        val now = System.currentTimeMillis()
        // v4 carries the sender's clock: refuse copies far off its learned offset (replayed recordings).
        if (s.v >= 4 && !ClockGuard.shared.check(s.dev, s.ts, now,
                if (via == "ble") ClockGuard.BLE_TOLERANCE else ClockGuard.WIFI_TOLERANCE, s.seq)) {
            EhState.clockRefused[s.dev] = now
            return
        }
        val prev = EhState.peers[s.dev]
        // The same status arrives over Bluetooth LE and Wi-Fi, often several times. Only a newer copy changes anything;
        // an older or repeated copy still shows the device is alive.
        val (take, fullSeq) = PeerOrder.accept(prev?.seq, s.seq, via == "ble",
            if (s.v >= 4) s.ts else Long.MAX_VALUE, if ((prev?.v ?: 0) >= 4) prev!!.ts else Long.MIN_VALUE)
        val verified = via == "handoff" && !s.owner && s.prof == "airpods"
        if (!take) {
            if (prev != null) {
                // The same release can arrive in a BLE advertisement before the direct message.
                val same = verified && !prev.owner && prev.prof == s.prof && prev.seq == s.seq
                EhState.peers[s.dev] = prev.copy(seenAt = now, verifiedReleaseAt = if (same) now else prev.verifiedReleaseAt)
            }
            return
        }
        val since = if (!s.playing) 0L else (prev?.playingSince?.takeIf { it != 0L } ?: now)
        val last = if (s.playing) now else (prev?.lastPlayingAt ?: 0L)
        if (!s.owner || prev?.prof != s.prof) {
            controller?.invalidatePin(s.dev, s.ts)
            if (EhState.peerAirPodsRoute?.first == s.dev) EhState.peerAirPodsRoute = null
        }
        val old = EhState.peers.put(s.dev, PeerState(s.dev, s.playing, s.ear, s.owner, s.call, via, now, since, last, fullSeq, s.ts,
            s.prof.ifEmpty { prev?.prof ?: "" }, s.v, s.att, verifiedReleaseAt = when {
                verified -> now
                s.owner || s.prof != "airpods" -> null
                else -> prev?.verifiedReleaseAt
            }))
        if (old == null || old.playing != s.playing || old.ear != s.ear || old.owner != s.owner || old.call != s.call) {
            EhLog.w("peer ${s.dev} ($via): playing=${s.playing} ear=${s.ear} owner=${s.owner} call=${s.call}")
        }
    }

    @SuppressLint("MissingPermission")
    private fun openA2dp() {
        val bm = getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
        bm.adapter?.getProfileProxy(this, object : BluetoothProfile.ServiceListener {
            override fun onServiceConnected(profile: Int, proxy: BluetoothProfile) { a2dp = proxy as BluetoothA2dp }
            override fun onServiceDisconnected(profile: Int) { a2dp = null }
        }, BluetoothProfile.A2DP)
        bm.adapter?.getProfileProxy(this, object : BluetoothProfile.ServiceListener {
            override fun onServiceConnected(profile: Int, proxy: BluetoothProfile) { headset = proxy as android.bluetooth.BluetoothHeadset }
            override fun onServiceDisconnected(profile: Int) { headset = null }
        }, BluetoothProfile.HEADSET)
    }

    @SuppressLint("MissingPermission")
    private fun connectedEarbuds(filter: String) = try {
        a2dp?.connectedDevices?.firstOrNull { it.name?.contains(filter, ignoreCase = true) == true }
    } catch (e: Exception) {
        null
    }

    private fun isOwner(filter: String) = connectedEarbuds(filter) != null

    private var lastNote = ""

    @SuppressLint("MissingPermission")
    private fun publishAirPodsRoute(audio: AudioManager, call: Boolean, now: Long) {
        val owns = EhState.airPodsOwner
        if (!owns) EhState.airPodsStereoProbedAt = 0L
        val route = if (!owns) null else runCatching {
            val target = a2dp?.connectedDevices?.firstOrNull { it.name?.contains(filter, ignoreCase = true) == true }
                ?: return@runCatching null
            if (call && Build.VERSION.SDK_INT >= 31) {
                val device = audio.communicationDevice
                if (device?.type == android.media.AudioDeviceInfo.TYPE_BLUETOOTH_SCO &&
                    device.address.equals(target.address, true)) "call" else null
            } else if (!call && Build.VERSION.SDK_INT >= 33 && audio.mode == AudioManager.MODE_NORMAL) {
                val attrs = android.media.AudioAttributes.Builder().setUsage(android.media.AudioAttributes.USAGE_MEDIA).build()
                val device = audio.getAudioDevicesForAttributes(attrs).singleOrNull()
                if (device?.type == android.media.AudioDeviceInfo.TYPE_BLUETOOTH_A2DP &&
                    device.address.equals(target.address, true)) {
                    if (lastAirPodsRoute == "stereo" || EhState.airPodsStereoProbedAt > 0 &&
                        android.os.SystemClock.elapsedRealtime() - EhState.airPodsStereoProbedAt in 0L until 5_000L) "stereo" else "media"
                } else null
            } else null
        }.getOrNull()
        EhState.localAirPodsRoute = route
        if (route == "call" && EhState.confirmAirPodsCallRoute())
            EhLog.w("claim: AirPods call audio confirmed after the initial wait")
        if (owns && (route != lastAirPodsRoute || now >= nextAirPodsRouteSend)) {
            // Repeat the transition once after the ownership heartbeat can reach the other devices.
            nextAirPodsRouteSend = when {
                route != lastAirPodsRoute -> now + 2000
                route == null -> Long.MAX_VALUE
                else -> now + 10_000
            }
            ClipSync.sendControl(this, "airpods-route", (route ?: "unverified").toByteArray(), null)
        }
        lastAirPodsRoute = route
    }
    private var lastWidget = ""
    private var lastTileKey = ""

    /** Keeps the notification, the widget and the quick settings tiles in step with what EarHop is doing. */
    private fun updateNotification() {
        val sig = NotifUi.signature(this)
        if (sig != lastNote) {
            lastNote = sig
            try { (getSystemService(NOTIFICATION_SERVICE) as NotificationManager).notify(1, NotifUi.build(this)) } catch (e: Exception) { }
        }
        val holder = EhState.peers.values.firstOrNull { it.owner && System.currentTimeMillis() - it.seenAt < 5000 }?.name
        val text = EhState.stage?.text ?: when {
            EhState.safeMode -> "Safe mode: automatic switching paused"
            EhState.owner -> "${Earbuds.label(this)} on this device \u00B7 ${EhState.phase.label}"
            holder != null -> "${Earbuds.label(this)} on $holder \u00B7 ready to switch"
            else -> "Ready \u00B7 ${EhState.transport}"
        }
        if (text != lastWidget) { lastWidget = text; EarWidget.push(this, text) }
        val tileKey = "${EhState.owner}|${EhState.budsClient?.takeIf { it.connected }?.snapshot()?.noise}|${EhState.aacpClient?.takeIf { it.connected }?.noise()}|${getSharedPreferences("earhop", MODE_PRIVATE).getBoolean("auto", true)}"
        if (tileKey != lastTileKey) { lastTileKey = tileKey; Tiles.refreshAll(this) }
    }

    private fun startForegroundSafely(): Boolean = try {
        val nm = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        nm.createNotificationChannel(NotificationChannel("earhop", "EarHop", NotificationManager.IMPORTANCE_LOW))
        val n: Notification = NotifUi.build(this)
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(1, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        } else {
            startForeground(1, n)
        }
        true
    } catch (e: Exception) {
        EhLog.w("foreground start failed: ${e.javaClass.simpleName} ${e.message}")
        false
    }

    override fun onDestroy() {
        // Never leave media stuck on the speaker with the earbuds connected.
        if (speaker.onSpeaker && EhState.earReading.trusted && EhState.earReading.ear != "none") {
            speakerRoute?.let { r -> Thread { runCatching {
                if (r.musicOutput(filter) == MediaOutput.SPEAKER) r.toEarbuds(filter)
            } }.start() }
        }
        running = false
        EhState.running = false
        EdgeSharing.refresh(this)
        EhState.airPodsHandoffUntil = 0
        EhState.peers.clear()
        thread?.interrupt()
        try { wake?.release() } catch (e: Exception) { }
        try { wifiLock?.release() } catch (e: Exception) { }
        try { aacp?.stop() } catch (e: Exception) { }
        try { buds?.stop() } catch (e: Exception) { }
        try { ears?.stop() } catch (e: Exception) { }
        try { ble?.setActive(false) } catch (e: Exception) { }
        try { link?.stop() } catch (e: Exception) { }
        try { btReceiver?.let { unregisterReceiver(it) } } catch (e: Exception) { }
        try { netCallback?.let { (getSystemService(Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager).unregisterNetworkCallback(it) } } catch (e: Exception) { }
        EhState.controller = null
        try { ClipSync.stop(this) } catch (e: Exception) { }
        EarWidget.push(this, "EarHop is stopped. Open it to start.")
        EhLog.w("service stopped")
        super.onDestroy()
    }
}

/**
 * Starts EarHop again after an update of the app or a phone restart, if it was running and not stopped on purpose.
 * Installing a new EarHop used to leave the phone without handoff until Start was pressed.
 */
class RestartReceiver : android.content.BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        val a = intent.action
        if (a != Intent.ACTION_MY_PACKAGE_REPLACED && a != Intent.ACTION_BOOT_COMPLETED) return
        if (!ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE).getBoolean("keepRunning", false)) return
        try {
            val i = Intent(ctx, EarService::class.java)
            if (android.os.Build.VERSION.SDK_INT >= 26) ctx.startForegroundService(i) else ctx.startService(i)
        } catch (e: Exception) { EhLog.w("restart after ${if (a == Intent.ACTION_BOOT_COMPLETED) "boot" else "update"} failed: ${e.message}") }
    }
}
