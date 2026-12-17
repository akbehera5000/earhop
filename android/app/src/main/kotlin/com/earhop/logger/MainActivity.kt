package com.earhop.logger

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.bluetooth.BluetoothManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.location.LocationManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.text.InputType
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.ViewConfiguration
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast

class MainActivity : Activity() {
    private val handler = Handler(Looper.getMainLooper())
    /** "Auto" follows the earbuds: cool blue for AirPods, violet for Galaxy Buds. */
    private val airpodsAccent = 0xFF4D9EFF.toInt()
    private val accents = linkedMapOf("Auto" to 0, "Blue" to 0xFF2F7BFF.toInt(), "Purple" to 0xFF7B5CFF.toInt(), "Green" to 0xFF1FB86B.toInt(),
        "Orange" to 0xFFFF8A1F.toInt(), "Pink" to 0xFFFF4F8B.toInt())
    private val accent get() = when (val a = getSharedPreferences("earhop", MODE_PRIVATE).getString("accent", "Auto")) {
        "Auto", null -> if (earHopNight()) 0xFFB0A9FF.toInt() else 0xFF5547C5.toInt()
        else -> accents[a]?.takeIf { it != 0 } ?: airpodsAccent
    }
    /** Colours and glass surfaces (Glass.kt), made once per screen build; theme and accent changes recreate the screen. */
    private lateinit var g: Glass
    private val textC get() = g.text
    private val subC get() = g.sub
    private val sepC get() = g.sep
    private val chipC get() = g.fill
    private val green = 0xFF30D158.toInt()
    private val orange = 0xFFFF9F0A.toInt()
    private val red = 0xFFFF453A.toInt()

    // pages, the floating tab bar and the header that appears when the page scrolls
    private val pages = LinkedHashMap<String, LinearLayout>()
    private val navItems = LinkedHashMap<String, Pair<ImageView, TextView>>()
    private lateinit var navRow: LinearLayout
    private lateinit var navGlass: NavGlass
    private var navSlide: android.animation.ValueAnimator? = null
    private lateinit var header: FrameLayout
    private lateinit var navBar: FrameLayout
    // The floating bar and header share a small live sample of the page beneath them.
    private lateinit var headerGlass: NavGlass
    private lateinit var headerBack: ImageView
    private var navBitmap: android.graphics.Bitmap? = null
    private var headerBitmap: android.graphics.Bitmap? = null
    private var blurPending = false
    private lateinit var headerTitle: TextView
    private val tabs = listOf("Home" to R.drawable.ic_nav_home, "Buds" to R.drawable.ic_nav_buds,
        "Clipboard" to R.drawable.ic_tile_clip, "Transfers" to R.drawable.ic_nav_transfers, "Devices" to R.drawable.ic_nav_devices)
    private var currentPage = "Home"
    private var compatibilityState: AirPodsCompatibility.Status? = null
    private var compatibilityBusy = false
    private lateinit var compatibilityStatus: TextView
    private lateinit var compatibilityAction: Button
    private lateinit var compatibilityRestart: Button
    private var settingsReturnPage = "Home"
    private var settingsReturnScroll = 0
    private val detailBackStack = ArrayDeque<Pair<String, Int>>()
    private val settingsPages = listOf("Switching", "Wear & playback", "Clipboard settings", "Pairing", "Connections",
        "Appearance", "Permissions", "Compatibility", "Shortcuts", "Backup", "Support", "Activity")
    private val animateUi get() = android.animation.ValueAnimator.areAnimatorsEnabled()
    private lateinit var content: LinearLayout
    /** Keep switches and segmented controls in step with the settings; run on every refresh. */
    private val syncs = ArrayList<() -> Unit>()

    private lateinit var root: LinearLayout
    private lateinit var scroll: ScrollView
    private lateinit var statusChip: TextView
    private lateinit var errorCard: LinearLayout
    private lateinit var errorText: TextView
    private lateinit var peersBox: LinearLayout
    private var peersSig = "init"
    private lateinit var permsBox: LinearLayout
    private lateinit var permsCard: LinearLayout
    private var permsSig = "init"
    private lateinit var startBtn: Button
    private lateinit var takeBtn: Button
    private lateinit var releaseBtn: Button
    private lateinit var nameField: EditText
    private lateinit var secretField: EditText
    private lateinit var podsField: EditText
    private lateinit var budsField: EditText
    private lateinit var earbudsText: TextView
    /** The earbuds the screen was built for; when automatic detection switches them, the screen is rebuilt. */
    private var shownBuds = false
    private lateinit var logView: TextView
    private lateinit var handoffView: TextView
    private lateinit var earInfo: TextView
    private lateinit var gentleRow: View
    private lateinit var linkText: TextView
    private lateinit var clipText: TextView
    private lateinit var homeClipText: TextView
    private lateinit var clipMethodText: TextView
    private lateinit var clipSetup: LinearLayout
    private var clipSetupSig = "init"
    private lateinit var transferCount: TextView
    private lateinit var activeTransfers: LinearLayout
    private lateinit var transferHistory: LinearLayout
    private lateinit var transferEmpty: LinearLayout
    private val transferViews = HashMap<String, TransferRow>()
    private data class TransferRow(val body: LinearLayout, val image: ImageView, val title: TextView, val details: TextView, val action: Button, val discard: Button, val meter: LinearLayout,
                                   val bar: android.widget.ProgressBar, val percent: TextView)
    private var shownTransfers: List<FileDelivery>? = null
    private lateinit var recentBox: LinearLayout
    private lateinit var sleepBtn: Button
    private lateinit var recentSearch: EditText
    private lateinit var statusBox: LinearLayout
    private lateinit var diagText: TextView
    private var statusSig = ""
    private var diagCollecting = false
    private val diagParts = java.util.concurrent.ConcurrentHashMap<String, String>()
    private var recentSig = "init"
    private var rootCard: LinearLayout? = null
    private lateinit var rootBtn: Button
    private lateinit var rootUseRow: View
    private lateinit var rootFirstRow: View
    private lateinit var rootNote: TextView
    private lateinit var budsCard: LinearLayout
    private var budsSig = ""
    /** The sound controls on the Buds page and, in landscape, under the earbuds card. */
    private var pagePanel: SoundPanel? = null
    private var homeNoise: NoiseSelector? = null
    private var homeNoiseNote: TextView? = null
    private val tabletSoundColumn: LinearLayout?
        get() = side?.takeIf {
            val screen = resources.configuration
            screen.smallestScreenWidthDp >= 600 && screen.screenWidthDp >= 840
        }
    private var sidePanel: SoundPanel? = null
    private var budsExtras: LinearLayout? = null
    // AirPods controls (direct channel): the live noise selector and the settings below it, rebuilt on change.
    private var podsSoundOptions: LinearLayout? = null
    private var podsAdaptive: LinearLayout? = null
    private var podsStatus: TextView? = null
    private var podsSettingsHintCard: View? = null
    private var podsNoise: NoiseSelector? = null
    private var localPodsLocatorButton: View? = null
    private var podsLocator: AirPodsLocator? = null
    private var podsExtras: LinearLayout? = null
    private var budsAdvanced: LinearLayout? = null
    private var podsSig = ""
    private var adaptiveSliderActive = false
    private var adaptiveSlider: android.widget.SeekBar? = null
    private var adaptiveLevelText: TextView? = null
    private lateinit var batteryBox: LinearLayout
    private var batterySig = "init"
    private lateinit var rulesBox: LinearLayout
    private lateinit var onboardCard: LinearLayout
    private var onboardSig = ""
    private lateinit var appRulesBox: LinearLayout
    private lateinit var neverBox: LinearLayout
    private lateinit var historyBox: LinearLayout
    private var historySig = "init"
    private lateinit var healthBox: LinearLayout
    private var healthSig = "init"
    private lateinit var stripBox: LinearLayout
    private var stripSig = "init"
    // Interactive pictures (Infographics.kt). They redraw only when what they show changes.
    private lateinit var homeMap: DeviceMapView
    private var devMap: DeviceMapView? = null
    private var linkLanes: LinkLanesView? = null
    private var clipLanes: LinkLanesView? = null
    private var holdStrip: HoldStripView? = null
    private lateinit var keepBox: LinearLayout
    private var keepSig = "init"
    private lateinit var selfTestText: TextView
    private lateinit var techText: TextView
    private lateinit var timelineBox: LinearLayout
    /** Whether the "Set up from a computer" part of the helper setup is open. */
    private var macHelpOpen = false
    private var appAccessShown = false
    private lateinit var crashCard: LinearLayout
    private val quickTiles = ArrayList<() -> Unit>()
    // dashboard
    private lateinit var hero: LinearLayout
    /** Landscape: the earbuds card sits fixed in this left column; the pages scroll on the right. */
    private var side: LinearLayout? = null
    private val localTitle = if (BuildConfig.TABLET_BUILD) "Tab" else android.os.Build.MANUFACTURER.replaceFirstChar { it.uppercase() }
    private val artworkHome by lazy {
        BuildConfig.TABLET_BUILD || resources.configuration.orientation == android.content.res.Configuration.ORIENTATION_PORTRAIT
    }
    private val wideTablet by lazy {
        val c = resources.configuration
        BuildConfig.TABLET_BUILD && c.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE &&
            c.smallestScreenWidthDp >= 600 && c.screenWidthDp >= 840 && c.screenHeightDp >= 400
    }
    private lateinit var tabletPane: LinearLayout

    private lateinit var clipPreview: LinearLayout
    private lateinit var deviceDetail: LinearLayout
    private lateinit var transferPeers: TextView
    private var selectedPeer: String? = null
    private var selectedClip: ClipSync.Recent? = null
    private val categories = mutableMapOf<String, View>()
    private var heroHue: Glass.Hue? = null
    private lateinit var heroBuds: BudsView
    private lateinit var heroUnit: TextView
    private lateinit var heroWhere: TextView
    private lateinit var heroState: TextView
    private lateinit var stageBox: LinearLayout
    private lateinit var stageBar: DotBar
    private lateinit var stageText: TextView
    private lateinit var heroNote: TextView
    private lateinit var safeBtn: Button
    private lateinit var crashText: TextView

    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()
    private fun round(color: Int, r: Int) = GradientDrawable().apply { setColor(color); cornerRadius = dp(r).toFloat() }
    private val prefs get() = getSharedPreferences("earhop", MODE_PRIVATE)
    private val haptics get() = prefs.getBoolean("haptics", true)
    private fun tap(v: View, strong: Boolean = false) {
        if (!haptics) return
        v.performHapticFeedback(when {
            v is android.widget.Switch && Build.VERSION.SDK_INT >= 34 ->
                if (v.isChecked) HapticFeedbackConstants.TOGGLE_ON else HapticFeedbackConstants.TOGGLE_OFF
            strong && Build.VERSION.SDK_INT >= 30 -> HapticFeedbackConstants.CONFIRM
            strong -> HapticFeedbackConstants.VIRTUAL_KEY
            else -> HapticFeedbackConstants.CLOCK_TICK
        })
    }

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        g = Glass(this, earHopNight(), accent)
        settingsReturnPage = b?.getString("settingsReturnPage") ?: "Home"
        settingsReturnScroll = b?.getInt("settingsReturnScroll") ?: 0
        val backPages = b?.getStringArray("detailBackPages").orEmpty()
        val backPositions = b?.getIntArray("detailBackPositions") ?: intArrayOf()
        detailBackStack.addAll(backPages.toList().zip(backPositions.toList()))
        if (!prefs.getBoolean("onboarded", false) && !prefs.getString("secret", "").isNullOrBlank()) prefs.edit().putBoolean("onboarded", true).apply()
        window.statusBarColor = Color.TRANSPARENT
        window.navigationBarColor = Color.TRANSPARENT
        var flags = View.SYSTEM_UI_FLAG_LAYOUT_STABLE or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
        if (!g.night) flags = flags or View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR or View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR
        @Suppress("DEPRECATION")
        window.decorView.systemUiVisibility = flags
        val frame = FrameLayout(this).apply { background = g.page() }
        scroll = SpringScrollView(this).apply {
            isFillViewport = true
            overScrollMode = View.OVER_SCROLL_NEVER
            isVerticalScrollBarEnabled = false
            onStretch = ::blurSoon
        }
        content = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(16), dp(24), dp(16), dp(120)) }
        scroll.addView(content)
        frame.addView(scroll)
        for (name in tabs.map { it.first } + "Settings" + settingsPages) {
            val p = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; visibility = View.GONE }
            p.addView(pageHead(name))
            pages[name] = p
            content.addView(p, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        }
        val statusScrim = View(this).apply {
            setBackgroundColor(g.bg)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        frame.addView(statusScrim, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, Gravity.TOP))
        // The header: invisible at the top of a page, frosted with the page name once the large title scrolls away.
        header = FrameLayout(this).apply { alpha = 0f; visibility = View.INVISIBLE; isClickable = wideTablet }
        headerGlass = NavGlass(this, g)
        header.addView(headerGlass, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        headerTitle = text("", 16f, textC, true).apply {
            gravity = Gravity.CENTER
            setPadding(dp(50), 0, dp(50), 0)
            maxLines = 2
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        header.addView(headerTitle, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        headerBack = headerButton(R.drawable.ic_back, "Back", ::goBack)
        headerBack.background = g.rowTouch()
        header.addView(headerBack, FrameLayout.LayoutParams(dp(48), dp(48), Gravity.START or Gravity.CENTER_VERTICAL))
        val headerSettings = headerButton(R.drawable.ic_nav_settings, "Settings") { showPage("Settings") }.apply {
            background = g.rowTouch()
        }
        header.addView(headerSettings, FrameLayout.LayoutParams(dp(48), dp(48), Gravity.END or Gravity.CENTER_VERTICAL))
        frame.addView(header, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(48), Gravity.TOP).apply {
            leftMargin = dp(12); rightMargin = dp(12)
        })
        scroll.setOnScrollChangeListener { _, _, y, _, _ ->
            if (artworkHome && ::heroBuds.isInitialized && heroBuds.isShown && heroBuds.model.playing) heroBuds.invalidate()
            val underHeader = if (wideTablet && currentPage == "Home" && ::homeMap.isInitialized) homeMap.height else 0
            val fade = ((y - underHeader - dp(38)) / dp(28).toFloat()).coerceIn(0f, 1f)
            header.alpha = fade
            header.visibility = if (fade > 0f) View.VISIBLE else View.INVISIBLE
            headerBack.visibility = if (fade >= 0.8f && currentPage !in navItems) View.VISIBLE else View.GONE
            headerSettings.visibility = if (fade >= 0.8f && currentPage in navItems) View.VISIBLE else View.GONE
            blurSoon()
        }
        val nav = buildNav()
        if (!wideTablet) frame.addView(nav, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT,
            Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL).apply { leftMargin = dp(12); rightMargin = dp(12) })
        fun reserveNavigation() {
            if (wideTablet) return
            val params = scroll.layoutParams as FrameLayout.LayoutParams
            val space = if (nav.visibility == View.VISIBLE)
                nav.height + (nav.layoutParams as FrameLayout.LayoutParams).bottomMargin + dp(8) else 0
            if (!BuildConfig.TABLET_BUILD) {
                // The phone lens samples the scrolling page. Only the final content needs clearance.
                if (space > 0 && content.paddingBottom != space)
                    content.setPadding(content.paddingLeft, content.paddingTop, content.paddingRight, space)
                return
            }
            if (params.bottomMargin != space) {
                params.bottomMargin = space
                scroll.layoutParams = params
            }
        }
        nav.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> reserveNavigation() }
        // Landscape (phone and tablet): two columns. Left: the earbuds card with Take and Release, fixed (it scrolls on
        // its own only if it does not fit). Right: the page, its header and the tab bar. Portrait keeps one column.
        val landscape = resources.configuration.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE
        val top: View = if (!landscape) frame else {
            frame.background = null
            val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; gravity = Gravity.CENTER_VERTICAL }
            side = col
            val sideScroll = SpringScrollView(this).apply {
                isFillViewport = true; overScrollMode = View.OVER_SCROLL_NEVER; isVerticalScrollBarEnabled = false
                addView(col)
            }
            val pane = if (!wideTablet) sideScroll else LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                tabletPane = this
                addView(sideScroll, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
            }
            val split = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL; background = g.page()
                addView(pane, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 0.42f))
                addView(frame, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 0.58f))
            }
            if (!wideTablet) split else FrameLayout(this).apply {
                addView(split)
                addView(nav, FrameLayout.LayoutParams(dp(84), ViewGroup.LayoutParams.WRAP_CONTENT,
                    Gravity.START or Gravity.CENTER_VERTICAL))
            }
        }
        @Suppress("DEPRECATION")
        top.setOnApplyWindowInsetsListener { _, ins ->
            val l = ins.systemWindowInsetLeft; val r = ins.systemWindowInsetRight
            if (wideTablet) {
                val bottom = dp(16) + ins.systemWindowInsetBottom
                tabletPane.setPadding(dp(108) + l, dp(12) + ins.systemWindowInsetTop, dp(6), bottom)
                content.setPadding(dp(10), dp(8) + ins.systemWindowInsetTop, dp(16) + r, bottom)
                val rail = nav.layoutParams as FrameLayout.LayoutParams
                if (rail.marginStart != dp(12) + l) nav.layoutParams = rail.apply { marginStart = dp(12) + l }
            } else if (landscape) {
                side?.setPadding(dp(16) + l, dp(12) + ins.systemWindowInsetTop, dp(6), dp(12) + ins.systemWindowInsetBottom)
                content.setPadding(dp(10), dp(8) + ins.systemWindowInsetTop, dp(16) + r,
                    if (currentPage in navItems) dp(8) else dp(24) + ins.systemWindowInsetBottom)
            } else content.setPadding(dp(16) + l, dp(14) + ins.systemWindowInsetTop, dp(16) + r,
                if (currentPage in navItems) dp(8) else dp(24) + ins.systemWindowInsetBottom)
            if (!wideTablet) (nav.layoutParams as FrameLayout.LayoutParams).bottomMargin = dp(if (landscape) 10 else 14) + ins.systemWindowInsetBottom
            header.layoutParams = (header.layoutParams as FrameLayout.LayoutParams).apply {
                topMargin = dp(4) + ins.systemWindowInsetTop
                leftMargin = dp(12) + if (landscape) 0 else l
                rightMargin = dp(12) + r
            }
            reserveNavigation()
            nav.requestLayout()
            statusScrim.layoutParams = statusScrim.layoutParams.apply { height = ins.systemWindowInsetTop + dp(4) }
            ins
        }
        setContentView(top)
        frame.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> blurSoon() }
        root = pages.getValue("Home")
        build()
        side?.let { col ->
            (hero.parent as? ViewGroup)?.removeView(hero)
            val tablet = tabletSoundColumn != null
            col.addView(hero, 0, LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                if (tablet) ViewGroup.LayoutParams.WRAP_CONTENT else 0,
                if (tablet) 0f else 1f
            ).apply { if (tablet) bottomMargin = dp(if (wideTablet) 6 else 14) })
            hero.gravity = if (tablet) Gravity.TOP or Gravity.CENTER_HORIZONTAL else Gravity.CENTER
            hero.minimumHeight = 0
            hero.setPadding(dp(18), dp(12), dp(18), dp(14))
            (heroState.layoutParams as? LinearLayout.LayoutParams)?.topMargin = dp(8)
            if (wideTablet) {
                hero.removeView(heroState)
                tabletPane.addView(heroState, 0, lp(0).apply { marginStart = dp(18) })
                hero.setPadding(dp(18), 0, dp(18), 0)
                heroBuds.heightDp = minOf(heroBuds.heightDp, 200f)
                col.setPadding(0, 0, 0, dp(12))
            }
            if (!artworkHome) heroBuds.heightDp = if (tablet) 160f else 184f
            if (tablet) {
                col.gravity = Gravity.TOP
            } else if (Earbuds.isBuds(this)) {
                col.gravity = Gravity.TOP
                val wrap = SpringCard(this, dp(28).toFloat()).apply {
                    orientation = LinearLayout.VERTICAL
                    background = g.surface(28)
                    setPadding(dp(18), dp(14), dp(18), dp(16))
                }
                sidePanel = SoundPanel(wrap, compact = true)
                col.addView(wrap, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                    .apply { topMargin = dp(12) })
            }
        }
        handleScan(intent?.data?.toString())
        val transferIntent = intent.action == FileShare.SHOW_TRANSFERS
        showPage(if (transferIntent) "Transfers" else prefs.getString("page", "Home") ?: "Home", rememberSource = false)
        if (!transferIntent && b != null) scroll.post { scroll.scrollTo(0, b.getInt("pageScroll")) }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putString("settingsReturnPage", settingsReturnPage)
        outState.putInt("settingsReturnScroll", settingsReturnScroll)
        outState.putStringArray("detailBackPages", detailBackStack.map { it.first }.toTypedArray())
        outState.putIntArray("detailBackPositions", detailBackStack.map { it.second }.toIntArray())
        outState.putInt("pageScroll", scroll.scrollY)
        super.onSaveInstanceState(outState)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (intent.action == FileShare.SHOW_TRANSFERS) showPage("Transfers")
    }

    // ---------- building blocks ----------

    private fun text(s: String, size: Float, color: Int, bold: Boolean = false): TextView = QuietText(this).apply {
        text = s; textSize = size; setTextColor(color)
        if (bold) typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
        setLineSpacing(0f, 1.08f)
    }

    /** A section body. Hiding it hides its whole section, title and footer included. */
    private class SectionBody(ctx: Context) : LinearLayout(ctx) {
        override fun setVisibility(v: Int) { super.setVisibility(v); (parent as? View)?.visibility = v }
    }

    private val medium get() = Typeface.create("sans-serif-medium", Typeface.NORMAL)

    /**
     * A card on the current page: a graphite panel with its title inside at the top and an optional footer note at the
     * bottom. Returns the card's body. The body's first child is an invisible anchor, so code that keeps "child 0" while
     * rebuilding a card keeps working.
     */
    private fun card(title: String?, footer: String? = null, parent: LinearLayout = root, compact: Boolean = false): LinearLayout {
        val section = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = g.surface(28)
            setPadding(dp(18), dp(if (compact) 12 else 16), dp(18), dp(if (compact) 10 else 16))
        }
        if (title != null) section.addView(text(title, 17f, textC).apply {
            typeface = medium; setPadding(0, 0, 0, dp(if (compact) 7 else 10)); accessibilityHeading(this)
        })
        val c = SectionBody(this).apply { orientation = LinearLayout.VERTICAL }
        c.addView(View(this).apply { visibility = View.GONE })
        section.addView(c, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        if (footer != null) section.addView(text(footer, 12.5f, subC).apply { setPadding(0, dp(12), 0, 0) })
        parent.addView(section, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(14) })
        return c
    }

    /** A card whose body opens and closes with a tap on its title row, closed at first. Returns the body. */
    private fun expander(title: String, footer: String? = null): LinearLayout {
        val c = card(null)
        val head = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = dp(48)
        }
        head.addView(text(title, 15.5f, textC).apply { typeface = medium }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        val arrow = text("+", 20f, subC)
        head.addView(arrow)
        c.addView(head)
        val body = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; visibility = View.GONE; setPadding(0, dp(10), 0, 0) }
        c.addView(body)
        val note = footer?.let { description ->
            text(description, 12.5f, subC).apply {
                visibility = View.GONE
                setPadding(0, dp(10), 0, 0)
                c.addView(this)
            }
        }
        head.setOnClickListener {
            tap(it)
            val open = body.visibility != View.VISIBLE
            body.visibility = if (open) View.VISIBLE else View.GONE
            arrow.text = if (open) "−" else "+"
            head.contentDescription = "$title, ${if (open) "expanded" else "collapsed"}"
            note?.visibility = body.visibility
            body.animate().cancel()
            body.alpha = if (open && animateUi) 0f else 1f
            if (open) {
                body.animate().alpha(1f).setDuration(160).start()
                refresh()
            }
            blurSoon()
        }
        head.contentDescription = "$title, collapsed"
        return body
    }

    private fun headerButton(icon: Int, desc: String, action: () -> Unit) = ImageView(this).apply {
        setImageResource(icon)
        setColorFilter(textC)
        background = g.circle()
        setPadding(dp(14), dp(14), dp(14), dp(14))
        contentDescription = desc
        isFocusable = true
        setOnClickListener { tap(this); action() }
    }

    /** Large page title and the action appropriate to its navigation level. */
    private fun pageHead(name: String): LinearLayout {
        val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(0, dp(6), 0, dp(if (artworkHome) 6 else 18)) }
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
        fun size() = LinearLayout.LayoutParams(dp(48), dp(48))
        if (name == "Settings" || name in settingsPages) {
            row.addView(headerButton(R.drawable.ic_back, "Back", ::goBack), size().apply { marginEnd = dp(10) })
        }
        row.addView(text(if (name == "Home") "EarHop" else name, if (artworkHome) 23f else 32f, textC).apply {
            typeface = medium
            letterSpacing = -0.025f
            accessibilityHeading(this)
        }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        if (tabs.any { it.first == name })
            row.addView(headerButton(R.drawable.ic_nav_settings, "Settings") { showPage("Settings") }, size())
        col.addView(row)
        if (name == "Home") {
            statusChip = text("Stopped", 12.5f, textC).apply {
                typeface = medium
                setPadding(dp(14), dp(6), dp(14), dp(6))
                // Service controls are in Permissions.
                setOnClickListener { tap(this); if (EhState.running) showPage("Permissions") else toggle() }
                contentDescription = "EarHop service"
            }
            col.addView(statusChip, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                gravity = Gravity.START; topMargin = dp(8)
            })
        }
        return col
    }

    // ---------- pages and tab bar ----------

    private fun buildNav(): FrameLayout {
        navGlass = NavGlass(this, g, vertical = wideTablet)
        val bar = object : FrameLayout(this) {
            private val slop = ViewConfiguration.get(context).scaledTouchSlop
            private val MotionEvent.along get() = if (wideTablet) y else x
            private val MotionEvent.across get() = if (wideTablet) x else y
            private var downX = 0f
            private var downY = 0f
            private var startLeft = 0f
            private var canDrag = false
            private var dragging = false
            private var preview: String? = null

            override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
                super.onMeasure(MeasureSpec.makeMeasureSpec(minOf(dp(354), MeasureSpec.getSize(widthMeasureSpec)),
                    MeasureSpec.EXACTLY), heightMeasureSpec)
            }

            override fun onInterceptTouchEvent(event: MotionEvent): Boolean {
                when (event.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        dragging = false
                        preview = null
                        navGlass.touchX = null
                        downX = event.along
                        downY = event.across
                        val left = navGlass.highlightLeft
                        canDrag = navGlass.highlightWidth > 0 && downX in left..(left + navGlass.highlightWidth)
                    }
                    MotionEvent.ACTION_MOVE -> {
                        if (canDrag && kotlin.math.abs(event.along - downX) > slop &&
                            kotlin.math.abs(event.along - downX) >= kotlin.math.abs(event.across - downY)) {
                            dragging = true
                            navSlide?.cancel()
                            startLeft = navGlass.highlightLeft
                            dragTo(event.along)
                            return true
                        }
                    }
                }
                return super.onInterceptTouchEvent(event)
            }

            private fun dragTo(x: Float) {
                val left = (if (wideTablet) navRow.top else navRow.left).toFloat()
                val right = ((if (wideTablet) navRow.bottom else navRow.right) - navGlass.highlightWidth).toFloat()
                navGlass.highlightLeft = (startLeft + x - downX).coerceIn(left, right.coerceAtLeast(left))
                val center = navGlass.highlightLeft + navGlass.highlightWidth / 2f - left
                val index = tabs.indices.minBy {
                    val item = navRow.getChildAt(it)
                    val middle = if (wideTablet) item.top + item.bottom else item.left + item.right
                    kotlin.math.abs(center - middle / 2f)
                }
                val candidate = tabs[index].first
                if (candidate != preview) {
                    preview = candidate
                    paintNav(candidate)
                }
                navGlass.touchX = x
                navGlass.invalidate()
            }

            override fun onTouchEvent(event: MotionEvent): Boolean {
                if (!dragging) return super.onTouchEvent(event)
                when (event.actionMasked) {
                    MotionEvent.ACTION_MOVE -> dragTo(event.along)
                    MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL, MotionEvent.ACTION_POINTER_DOWN -> {
                        if (event.actionMasked == MotionEvent.ACTION_UP) dragTo(event.along)
                        dragging = false
                        canDrag = false
                        navGlass.touchX = null
                        val destination = preview
                        preview = null
                        if (event.actionMasked == MotionEvent.ACTION_UP && destination != null && destination != currentPage) {
                            tap(this)
                            showPage(destination)
                        } else {
                            paintNav(currentPage)
                            moveIndicator(true)
                        }
                    }
                }
                return true
            }
        }.apply {
            elevation = dp(5).toFloat()
            outlineProvider = object : android.view.ViewOutlineProvider() {
                override fun getOutline(v: View, o: android.graphics.Outline) {
                    o.setRoundRect(0, 0, v.width, v.height, minOf(v.width, v.height) / 2f)
                }
            }
            clipToOutline = true
        }
        navBar = bar
        bar.addView(navGlass, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0))
        navRow = LinearLayout(this).apply { orientation = if (wideTablet) LinearLayout.VERTICAL else LinearLayout.HORIZONTAL }
        for ((name, icon) in tabs) {
            val item = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER
                minimumHeight = dp(50)
                setPadding(dp(2), dp(5), dp(2), dp(5))
                contentDescription = name
                isFocusable = true
                setOnClickListener { if (name != currentPage) { tap(this); showPage(name) } else scroll.smoothScrollTo(0, 0) }
                if (animateUi) Motion.springy(this, 0.96f)
            }
            val img = ImageView(this).apply { setImageResource(icon); importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO }
            item.addView(img, LinearLayout.LayoutParams(dp(22), dp(22)))
            val lab = text(name, 10.5f, subC).apply {
                gravity = Gravity.CENTER
                setPadding(0, dp(2), 0, 0)
                maxLines = 1
                ellipsize = android.text.TextUtils.TruncateAt.END
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            }
            item.addView(lab, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
            navItems[name] = Pair(img, lab)
            navRow.addView(item, if (wideTablet) LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(68))
                else LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        }
        bar.addView(navRow, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
            setMargins(dp(5), dp(5), dp(5), dp(5))
        })
        navRow.addOnLayoutChangeListener { _, left, _, right, _, oldLeft, _, oldRight, _ ->
            val height = navRow.height + dp(5) * 2
            if (navGlass.layoutParams.height != height) {
                navGlass.layoutParams = navGlass.layoutParams.apply { this.height = height }
            }
            // Previewing a bold label relays out the row. Keep the lens under the finger until release.
            if (navGlass.touchX == null && (left != oldLeft || right != oldRight || navGlass.highlightWidth == 0))
                moveIndicator(false)
            blurSoon()
        }
        return bar
    }

    /** Redraws the blurred backdrops once in the next frame (after scrolling, page changes and each refresh). */
    private fun blurSoon() {
        if (blurPending) return
        blurPending = true
        scroll.postOnAnimation { blurPending = false; blurBehind() }
    }

    private fun blurBehind() {
        try {
            if (navBar.isShown) navBitmap = snapshot(navBar, navBitmap)?.also(navGlass::setBackdrop)
            if (header.isShown) headerBitmap = snapshot(header, headerBitmap)?.also(headerGlass::setBackdrop)
        } catch (e: Exception) { }
    }

    /** Captures the page region covered by a glass view, excluding the glass and foreground controls. */
    private fun snapshot(target: View, old: android.graphics.Bitmap?): android.graphics.Bitmap? {
        if (target.width == 0 || target.height == 0) return old
        val s = 0.17f
        val w = Math.max(1, (target.width * s).toInt())
        val h = Math.max(1, (target.height * s).toInt())
        val bmp = if (old != null && old.width == w && old.height == h) old else android.graphics.Bitmap.createBitmap(w, h, android.graphics.Bitmap.Config.ARGB_8888)
        val c = android.graphics.Canvas(bmp)
        c.drawColor(g.bg)
        c.scale(s, s)
        c.translate(-(target.left + target.translationX), -(target.top + target.translationY))
        val frame = target.parent as View
        if (wideTablet && target === navBar) {
            (tabletPane.parent as View).background?.draw(c)
            return bmp
        }
        frame.background?.draw(c)
        c.translate(0f, content.translationY - scroll.scrollY)
        if (target !== navBar || !BuildConfig.TABLET_BUILD) content.draw(c)
        return bmp
    }

    private fun moveIndicator(animate: Boolean) {
        val item = navItems[currentPage]?.first?.parent as? View
        navSlide?.cancel()
        val width = if (wideTablet) item?.height ?: 0 else item?.width ?: 0
        val from = navGlass.highlightLeft
        val x = if (wideTablet) navRow.top + (item?.top ?: 0).toFloat() else navRow.left + (item?.left ?: 0).toFloat()
        val hadSelection = navGlass.highlightWidth > 0
        navGlass.highlightWidth = width
        navGlass.highlightLeft = x
        navGlass.invalidate()
        if (animate && animateUi && hadSelection && width > 0 && from != x) {
            navGlass.highlightLeft = from
            navSlide = android.animation.ValueAnimator.ofFloat(from, x).apply {
                duration = 230
                interpolator = android.view.animation.DecelerateInterpolator()
                addUpdateListener {
                    navGlass.highlightLeft = it.animatedValue as Float
                    navGlass.invalidate()
                }
                start()
            }
        }
    }

    private fun paintNav(highlighted: String) {
        navItems.forEach { (name, views) ->
            val on = name == highlighted
            val color = if (on) textC else if (g.night) 0xFFC4C2CE.toInt() else 0xFF504E5B.toInt()
            views.first.setColorFilter(color)
            views.second.setTextColor(color)
            views.second.typeface = if (on) Typeface.DEFAULT_BOLD else medium
        }
    }

    private fun showPage(name: String, rememberSource: Boolean = true) {
        val target = if (pages.containsKey(name)) name else "Home"
        val previous = currentPage
        if (rememberSource && target == "Settings" && previous in navItems) {
            settingsReturnPage = previous
            settingsReturnScroll = scroll.scrollY
        }
        if (rememberSource && target != previous) {
            if (target == "Settings" || target in navItems) detailBackStack.clear()
            if (target in settingsPages) detailBackStack.addLast(previous to scroll.scrollY)
        }
        // A field from the old page must not keep the keyboard open over the destination.
        currentFocus?.takeIf { it is EditText }?.let {
            (getSystemService(INPUT_METHOD_SERVICE) as android.view.inputmethod.InputMethodManager)
                .hideSoftInputFromWindow(it.windowToken, 0)
            it.clearFocus()
        }
        currentPage = target
        pages.forEach { (n, p) ->
            p.animate().cancel()
            p.alpha = 1f
            p.translationX = 0f
            p.visibility = if (n == target) View.VISIBLE else View.GONE
        }
        navItems.forEach { (n, v) -> (v.first.parent as View).isSelected = n == target }
        navBar.visibility = if (target in navItems) View.VISIBLE else View.GONE
        navGlass.observeLight(animateUi && hasWindowFocus() && target in navItems)
        window.decorView.requestApplyInsets()
        paintNav(target)
        moveIndicator(true)
        headerTitle.text = if (target == "Home") "EarHop" else target
        scroll.scrollTo(0, 0)
        header.alpha = 0f
        header.visibility = View.INVISIBLE
        if (previous != target && animateUi && scroll.isLaidOut) pages[target]?.let { p ->
            val direction = when {
                !rememberSource -> -1
                target == "Settings" || target in settingsPages -> 1
                pages.keys.indexOf(target) >= pages.keys.indexOf(previous) -> 1
                else -> -1
            }
            p.alpha = 0f
            p.translationX = dp(12).toFloat() * direction
            p.animate().alpha(1f).translationX(0f).setDuration(210)
                .setUpdateListener { blurSoon() }
                .setInterpolator(android.view.animation.DecelerateInterpolator()).start()
        }
        if (target == "Transfers") refreshTransfers()
        if (target == "Compatibility" && RootShell.state == "available" && !compatibilityBusy) {
            compatibilityWork("Checking setup…") { AirPodsCompatibility.status() }
        }
        blurSoon()
        prefs.edit().putString("page", target).apply()
    }

    private fun goBack() {
        when (currentPage) {
            in settingsPages -> {
                val (page, y) = detailBackStack.removeLastOrNull() ?: ("Settings" to 0)
                showPage(page, rememberSource = false)
                scroll.post { scroll.scrollTo(0, y) }
            }
            "Settings" -> {
                showPage(settingsReturnPage, rememberSource = false)
                scroll.post { scroll.scrollTo(0, settingsReturnScroll) }
            }
            "Home" -> super.onBackPressed()
            else -> showPage("Home")
        }
    }

    @Deprecated("Used by the Activity on Android versions with the legacy back callback")
    override fun onBackPressed() = goBack()


    private fun accessibilityHeading(view: View) {
        if (Build.VERSION.SDK_INT >= 28) view.isAccessibilityHeading = true
    }

    private fun groupTitle(title: String) = text(title, 14f, subC, true).apply {
        setPadding(dp(4), dp(5), dp(4), dp(9))
        accessibilityHeading(this)
        root.addView(this)
    }

    private fun settingsLink(parent: LinearLayout, title: String, description: String, icon: Int, open: () -> Unit) {
        if (parent.childCount > 1) parent.addView(View(this).apply { setBackgroundColor(sepC) },
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 1).apply {
                marginStart = dp(53)
            })
        parent.addView(LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = dp(66)
            background = g.rowTouch()
            setPadding(dp(2), dp(8), dp(4), dp(8))
            addView(ImageView(this@MainActivity).apply {
                setImageResource(icon)
                setColorFilter(textC)
                background = g.track(13)
                setPadding(dp(9), dp(9), dp(9), dp(9))
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            }, LinearLayout.LayoutParams(dp(38), dp(38)).apply { marginEnd = dp(12) })
            addView(LinearLayout(this@MainActivity).apply {
                orientation = LinearLayout.VERTICAL
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
                addView(text(title, 16f, textC).apply { typeface = medium })
                addView(text(description, 13f, subC), lp(2))
            }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            addView(text("›", 23f, subC).apply {
                setPadding(dp(8), 0, 0, 0)
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            })
            contentDescription = "$title. $description"
            isFocusable = true
            setOnClickListener { tap(this); open() }
            if (animateUi) Motion.springy(this, 0.98f)
        }, lp(0))
    }

    // ---------- controls ----------

    private fun divider(parent: LinearLayout) {
        parent.addView(View(this).apply { setBackgroundColor(sepC) },
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 1).apply { topMargin = dp(10); bottomMargin = dp(10) })
    }

    /** A switch row: title, optional detail, switch on the right. Returns the row. */
    private fun switchRow(parent: LinearLayout, title: String, sub: String?, get: () -> Boolean, track: Boolean = true, set: (Boolean) -> Unit): LinearLayout {
        val row = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = dp(48)
            setPadding(0, dp(6), 0, dp(6))
        }
        val texts = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        texts.addView(text(title, 16f, textC))
        if (sub != null) texts.addView(text(sub, 12.5f, subC).apply { setPadding(0, dp(2), 0, 0) })
        row.addView(texts, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { rightMargin = dp(12) })
        val sw = android.widget.Switch(this).apply {
            isChecked = get()
            // Neutral switch; the state shows on the track's outline (green on, red-grey off).
            thumbDrawable = g.switchThumb(); trackDrawable = g.switchTrack()
            thumbTintList = null; trackTintList = null
            showText = false
            contentDescription = title
            setOnClickListener { tap(this); set(isChecked) }
        }
        row.addView(sw)
        row.setOnClickListener { sw.toggle(); tap(sw); set(sw.isChecked) }
        parent.addView(row)
        // Rows in parts that are rebuilt on every change (rules, Buds controls) do not need syncing.
        if (track) syncs += { val v = get(); if (sw.isChecked != v) sw.isChecked = v }
        return row
    }

    private fun pauseUntil(key: String, choice: Int) {
        val until = when (choice) {
            0 -> System.currentTimeMillis() + 15 * 60_000L
            1 -> System.currentTimeMillis() + 3_600_000L
            2 -> java.util.Calendar.getInstance().apply {
                add(java.util.Calendar.DAY_OF_YEAR, 1); set(java.util.Calendar.HOUR_OF_DAY, 7)
                set(java.util.Calendar.MINUTE, 0); set(java.util.Calendar.SECOND, 0)
            }.timeInMillis
            else -> 0L
        }
        prefs.edit().putLong(key, until).apply()
        refresh()
    }

    private fun shortTime(t: Long): String = java.text.DateFormat.getTimeInstance(java.text.DateFormat.SHORT).format(java.util.Date(t))

    /** Pause buttons (15 min, 1 hour, until tomorrow 7:00) for a pref holding an end time; while paused: the end and Resume. */
    private fun pauseRow(parent: LinearLayout, key: String) {
        parent.addView(text("Pause", 13f, subC).apply { setPadding(dp(2), dp(6), 0, dp(4)) })
        val box = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
        parent.addView(box)
        var sig = ""
        val render = {
            val until = prefs.getLong(key, 0)
            val on = until > System.currentTimeMillis()
            val now = "$on$until"
            if (now != sig) {
                sig = now
                box.removeAllViews()
                if (on) {
                    box.addView(text("Paused until ${shortTime(until)}", 15f, orange, true), LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
                    box.addView(button("Resume", true) { pauseUntil(key, -1) })
                } else {
                    listOf("15 min", "1 hour", "Tomorrow").forEachIndexed { i, label ->
                        box.addView(button(label, false) { pauseUntil(key, i) },
                            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { if (i < 2) rightMargin = dp(6) })
                    }
                }
            }
        }
        syncs += render
        render()
    }

    /** A pop-up to pause a feature, used by the Home tiles (long press). Blurs the screen behind it on Android 12 and later. */
    private fun pauseDialog(title: String, key: String) {
        val paused = prefs.getLong(key, 0) > System.currentTimeMillis()
        val items = if (paused) arrayOf("Resume now") else arrayOf("Pause for 15 minutes", "Pause for 1 hour", "Pause until tomorrow 7:00")
        showAlert(title) {
            setItems(items) { _, i -> pauseUntil(key, if (paused) -1 else i) }
            setNegativeButton("Cancel", null)
        }
    }

    private fun paintCompatibility(message: String? = null) {
        val state = compatibilityState
        compatibilityStatus.text = message ?: when (state) {
            null -> "Check whether Vector is ready."
            AirPodsCompatibility.Status.VECTOR_MISSING -> "Vector is unavailable. Install or enable the Vector root module, then check again."
            AirPodsCompatibility.Status.OTHER_SCOPE -> "Compatibility has a different scope. In Vector, select Bluetooth in the owner profile only."
            AirPodsCompatibility.Status.UNSUPPORTED -> "This compatibility module is for the Galaxy Tab S7+ SM-T970 on Android 13."
            AirPodsCompatibility.Status.MODULE_CONFLICT -> "Another AirPods module is enabled for Bluetooth. Disable it in Vector before enabling EarHop Tablet."
            AirPodsCompatibility.Status.NOT_INSTALLED -> if (BuildConfig.TABLET_BUILD) "Vector cannot see the EarHop Tablet module yet. Reopen Vector and check again."
                else "Vector is ready. LibrePods needs to be installed."
            AirPodsCompatibility.Status.OFF -> "Compatibility is off."
            AirPodsCompatibility.Status.ON -> "Compatibility is enabled for Bluetooth in Vector. If you just enabled it, restart Bluetooth."
        }
        compatibilityAction.text = when (state) {
            AirPodsCompatibility.Status.NOT_INSTALLED, AirPodsCompatibility.Status.OFF -> "Enable compatibility"
            AirPodsCompatibility.Status.ON -> "Disable compatibility"
            else -> "Check setup"
        }
        compatibilityAction.isEnabled = !compatibilityBusy
        compatibilityRestart.visibility = if (state == AirPodsCompatibility.Status.ON ||
            state == AirPodsCompatibility.Status.OFF) View.VISIBLE else View.GONE
        compatibilityRestart.isEnabled = !compatibilityBusy
    }

    private fun compatibilityWork(progress: String, success: String? = null, work: () -> AirPodsCompatibility.Status) {
        if (compatibilityBusy) return
        compatibilityBusy = true
        paintCompatibility(progress)
        Thread({
            val result = runCatching {
                check(RootShell.state == "available" || RootShell.check()) { "Allow root access in your root manager, then try again." }
                work()
            }
            runOnUiThread {
                compatibilityBusy = false
                if (!isDestroyed) {
                    compatibilityState = result.getOrNull() ?: compatibilityState
                    val state = compatibilityState
                    val message = when {
                        result.isFailure -> result.exceptionOrNull()?.message
                        success != null && state == AirPodsCompatibility.Status.ON -> "Compatibility is enabled. $success"
                        success != null && state == AirPodsCompatibility.Status.OFF -> "Compatibility is off. $success"
                        else -> result.exceptionOrNull()?.message
                    }
                    paintCompatibility(message)
                }
            }
        }, "earhop-airpods-compatibility").start()
    }

    private fun showAlert(title: String, configure: AlertDialog.Builder.() -> Unit): AlertDialog {
        val theme = if (g.night) R.style.EarHopAlertDark else R.style.EarHopAlertLight
        return AlertDialog.Builder(this, theme).setTitle(title).apply(configure).create().also {
            blurBehind(it)
            it.show()
        }
    }

    private fun blurBehind(d: android.app.Dialog) {
        if (Build.VERSION.SDK_INT < 31) return
        d.window?.let {
            it.addFlags(android.view.WindowManager.LayoutParams.FLAG_BLUR_BEHIND)
            it.attributes = it.attributes.apply { blurBehindRadius = dp(24) }
        }
    }

    /** A segmented control. Returns the control. */
    private fun segmented(parent: LinearLayout, options: List<Pair<String, String>>, get: () -> String, set: (String) -> Unit): GlassSegments {
        val columns = when {
            resources.configuration.fontScale > 1.5f -> 1
            options.size >= 4 -> 2
            else -> options.size
        }
        val cells = options.map { (_, label) ->
            GlassSegmentLabel(this, g).apply {
                text = label
                textSize = 14f
                setTextColor(subC)
                setLineSpacing(0f, 1.08f)
                gravity = Gravity.CENTER
                minimumHeight = dp(48)
                setPadding(dp(4), dp(6), dp(4), dp(6))
                isFocusable = true
            }
        }
        lateinit var bar: GlassSegments
        fun paint() = bar.select(options.indexOfFirst { it.first == get() })
        bar = GlassSegments(this, g, cells, columns) { index ->
            val value = options[index].first
            if (value != get()) {
                tap(cells[index])
                set(value)
            }
            paint()
        }
        parent.addView(bar, lp(4))
        syncs += ::paint
        paint()
        return bar
    }

    private fun button(label: String, filled: Boolean, onClick: () -> Unit): Button = QuietButton(this).apply {
        Motion.springy(this)
        text = label
        isAllCaps = false
        textSize = 15.5f
        setTextColor(if (filled) g.onPrimary else textC)
        background = if (filled) g.filled() else g.tinted()
        typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        stateListAnimator = null
        minHeight = dp(48); minimumHeight = dp(48)
        setPadding(dp(18), dp(10), dp(18), dp(10))
        setOnClickListener { tap(this, true); onClick() }
    }

    /** A row of equally wide buttons. */
    private fun buttons(parent: LinearLayout, vararg b: Button, top: Int = 10) {
        val r = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        b.forEachIndexed { i, x -> r.addView(x, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { if (i > 0) leftMargin = dp(8) }) }
        parent.addView(r, lp(top))
    }

    private fun field(parent: LinearLayout, label: String, value: String, pw: Boolean = false): EditText {
        parent.addView(text(label, 13f, subC).apply { setPadding(dp(2), dp(8), 0, dp(4)) })
        val e = EditText(this).apply {
            setText(value)
            setTextColor(textC)
            setHintTextColor(subC)
            textSize = 16f
            background = g.input()
            setPadding(dp(14), dp(11), dp(14), dp(11))
            setSingleLine()
            if (pw) inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
        }
        parent.addView(e, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        return e
    }

    /** A status line with a coloured dot in front. */
    private fun status(s: String, color: Int, size: Float = 14f, plain: Boolean = false) = text(s, size, if (color == subC && !plain) subC else textC).apply {
        setCompoundDrawablesRelativeWithIntrinsicBounds(g.dot(color), null, null, null)
        compoundDrawablePadding = dp(8)
        gravity = Gravity.CENTER_VERTICAL
    }

    /** A command or other technical text in a small monospace box, selectable. */
    private fun codeBox(s: String) = text(s, 12f, textC).apply {
        typeface = Typeface.MONOSPACE
        background = g.input()
        setPadding(dp(12), dp(10), dp(12), dp(10))
        setTextIsSelectable(true)
        breakStrategy = android.text.Layout.BREAK_STRATEGY_SIMPLE
        hyphenationFrequency = android.text.Layout.HYPHENATION_FREQUENCY_NONE
    }

    private fun lp(top: Int = 8) = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(top) }

    // ---------- screen ----------

    private fun build() {
        buildHome()
        buildBudsPage()
        buildClipboardPage()
        buildTransfersPage()
        buildDevicesPage()
        root = pages.getValue("Switching")
        buildSwitchingSettings()
        buildSettingsPage()
        buildActivityPage()
        root = pages.getValue("Home")
    }

    private fun buildHome() {
        root = pages.getValue("Home")

        onboardCard = card("Set up EarHop")
        onboardCard.visibility = View.GONE

        // crash from the previous run, if any; the report itself is only copied, never shown
        crashCard = card("EarHop closed unexpectedly last time")
        crashText = text("A short report was saved on this device. Copy it to report the problem.", 13f, subC)
        crashCard.addView(crashText)
        buttons(crashCard, button("Copy report", false) { copy("EarHop crash", prefs.getString("last_crash", "") ?: "") },
            button("Dismiss", false) { prefs.edit().remove("last_crash").apply(); crashCard.visibility = View.GONE })
        crashCard.visibility = View.GONE

        errorCard = card(null)
        errorText = text("", 14f, red)
        errorCard.addView(errorText)
        errorCard.visibility = View.GONE

        // Problems that stop EarHop from working, each with its fix. Hidden when all is well.
        val health = card("Needs attention")
        healthBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        health.addView(healthBox)
        health.visibility = View.GONE

        buildDashboard()

        val actions = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        takeBtn = button("Take ${Earbuds.short(this)}", true) { quick(true) }.apply { minHeight = dp(56); textSize = 16.5f }
        releaseBtn = button("Release", false) { quick(false) }.apply { minHeight = dp(56); textSize = 16.5f }
        actions.addView(takeBtn, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.4f).apply { if (!artworkHome) rightMargin = dp(10) })
        actions.addView(releaseBtn, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        root.addView(actions, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(14) })

        // Sleep timer: pause and let go of the earbuds after a while.
        sleepBtn = button("Sleep timer", false) { sleepDialog() }.apply { minHeight = dp(48) }
        root.addView(sleepBtn, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(14) })
        syncs += { sleepBtn.text = if (EhState.sleepUntil > System.currentTimeMillis()) "Sleep timer: until ${shortTime(EhState.sleepUntil)}" else "Sleep timer" }

        // Large toggles in a grid: switching and clipboard, and noise control with Galaxy Buds. Long press pauses.
        val row1 = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        quickTile(row1, Glass.Hue.INDIGO, "Switching", "autoPausedUntil", { prefs.getBoolean("auto", true) }) {
            prefs.edit().putBoolean("auto", !prefs.getBoolean("auto", true)).apply()
            try { Tiles.refreshAll(applicationContext) } catch (e: Exception) { }
        }
        quickTile(row1, Glass.Hue.EMBER, "Clipboard", "clipPausedUntil", { prefs.getBoolean("clipSync", true) }) {
            setClipSync(!prefs.getBoolean("clipSync", true))
        }
        if (artworkHome) {
            root.removeView(actions)
            root.removeView(sleepBtn)
            homeMap = mapView()
            root.addView(homeMap, lp(0))
        }
        if (!artworkHome) root.addView(row1, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(14) })
        // Noise control on Home: the same glass selector as the Buds page (in landscape it is in the left column).
        if (resources.configuration.orientation != android.content.res.Configuration.ORIENTATION_LANDSCAPE) {
            val nc = if (artworkHome) {
                root.addView(text("Noise control", 17f, textC, true).apply { accessibilityHeading(this) }, lp(12))
                LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; root.addView(this, lp(8)) }
            } else card("Noise control")
            homeNoiseNote = text("", 12.5f, subC).apply { visibility = View.GONE; setPadding(0, 0, 0, dp(6)) }
            nc.addView(homeNoiseNote)
            homeNoise = if (Earbuds.isBuds(this))
                NoiseSelector(this, resources.displayMetrics.density, g.controls(accent), glass = g, confirmedOnly = true) { m -> EhState.budsClient?.setNoise(m); budsSig = "" }
            else NoiseSelector(this, resources.displayMetrics.density, g.controls(accent), AacpProtocol.modes, glass = g, confirmedOnly = true) { m -> EhState.aacpClient?.setNoise(m); podsSig = "" }
            nc.addView(homeNoise)
        }

        if (artworkHome) {
            root.addView(row1, lp(14))
            val pin = button("Pin earbuds", false) {
                EhState.controller?.let { if (it.canPin || it.pinned) it.setPinned(!it.pinned) }
                refresh()
            }
            syncs += {
                val pinned = EhState.controller?.pinned == true
                pin.text = if (pinned) "Unpin earbuds" else "Pin earbuds"
                pin.isEnabled = pinned || EhState.controller?.canPin == true
                pin.alpha = if (pin.isEnabled) 1f else .48f
            }
            for ((b,icon) in listOf(sleepBtn to R.drawable.ic_moon, pin to R.drawable.ic_pin)) {
                b.background = g.rowTouch()
                b.setPadding(dp(10),0,dp(10),0)
                b.compoundDrawablePadding = dp(6)
                b.setCompoundDrawablesRelativeWithIntrinsicBounds(getDrawable(icon)?.mutate()?.apply { setTint(textC) },null,null,null)
            }
            buttons(root,sleepBtn,pin)
            root.addView(actions, lp(8).apply { bottomMargin = dp(14) })
        }

        fun clipboardActions() {
            val homeClip = card("Clipboard")
            homeClipText = text("", 14f, textC)
            homeClip.addView(homeClipText)
            buttons(homeClip, button("Share clipboard", true) { startActivity(Intent(this, ClipActivity::class.java)) },
                button("Open clipboard", false) { showPage("Clipboard") }, top = 14)
        }
        if (side != null) clipboardActions()
        // A map of every device: tap one to open it, tap this device to take or release the earbuds.
        if (!artworkHome) {
            val strip = card("Your devices", "Green rings were heard in the last 15 s; dashed lines are Bluetooth LE. Tap a device to open it, tap this device to take or release the earbuds.")
            homeMap = mapView()
            strip.addView(homeMap)
        }
        stripBox = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }

        if (side == null) clipboardActions()


        val histCard = card("Recent switches")
        historyBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        histCard.addView(historyBox)
    }

    /**
     * One large Home toggle. Tap switches it; long press pauses it ([pauseKey]) for a while. When on it glows in [hue]
     * with a green outline; when off it is graphite with a red-grey outline.
     */
    private fun quickTile(parent: LinearLayout, hue: Glass.Hue, label: String, pauseKey: String?, isOn: () -> Boolean,
                          state: (() -> String)? = null, act: () -> Unit) {
        // Compact: name and switch, the state, and a thin bar. Springs and glows under the finger like every card.
        val t = SpringCard(this, dp(24).toFloat(), 0.95f).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(12), dp(14), dp(12))
            minimumHeight = dp(if (artworkHome) 62 else 92)
        }
        val top = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
        val name = text(label, 15.5f, textC).apply { typeface = medium; maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.END }
        top.addView(name, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        val knob = View(this).apply { importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO }
        top.addView(knob, LinearLayout.LayoutParams(dp(40), dp(24)))
        t.addView(top)
        val st = text("", 13f, subC).apply { maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.END; setPadding(0, dp(8), 0, 0) }
        t.addView(st)
        val bar = DotBar(this, textC, sepC)
        if (!artworkHome) t.addView(bar, lp(6))
        t.setOnClickListener { tap(it, true); act(); refresh() }
        if (pauseKey != null) t.setOnLongClickListener { tap(it, true); pauseDialog("Pause ${label.lowercase()}", pauseKey); true }
        parent.addView(t, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { if (parent.childCount > 0) leftMargin = dp(14) })
        var sig = ""
        quickTiles += {
            val on = isOn()
            val until = if (pauseKey != null) prefs.getLong(pauseKey, 0) else 0L
            val paused = on && until > System.currentTimeMillis()
            val s = state?.invoke() ?: when {
                !on -> "Off"
                paused -> "Paused until ${shortTime(until)}"
                artworkHome && pauseKey == "autoPausedUntil" -> "Automatic"
                artworkHome && ClipSync.lastEvent.endsWith("ready to paste") && System.currentTimeMillis() - ClipSync.lastEventAt in 0..119999 -> "Ready to paste"
                else -> "On"
            }
            val now = "$on$paused$s"
            if (now != sig) {
                sig = now
                val lit = on && !paused
                t.background = if (artworkHome) g.surface(18) else if (lit) g.aurora(24, hue, flip = hue == Glass.Hue.EMBER, outline = g.on) else g.outlined(24, g.off)
                knob.background = g.knob(lit, lit)
                name.setTextColor(if (lit && !artworkHome) Color.WHITE else textC)
                st.text = s
                st.setTextColor(if (lit && !artworkHome) 0xD9FFFFFF.toInt() else if (paused) orange else subC)
                bar.setColors(if (lit) Color.WHITE else textC, if (lit) 0x40FFFFFF else sepC)
                bar.fraction = if (lit) 1f else 0f
                t.contentDescription = "$label: $s${if (pauseKey != null) ". Long press to pause." else ""}"
            }
        }
    }

    private fun buildBudsPage() {
        root = pages.getValue("Buds")
        shownBuds = Earbuds.isBuds(this)
        val eb = card("Earbuds", "Your choice syncs across linked devices. Automatic follows the pair in use.")
        segmented(eb, listOf("auto" to "Automatic", "airpods" to "AirPods Pro", "buds" to "Galaxy Buds"),
            { Earbuds.choice(this) }) { v ->
            EarbudSelection.choose(this, v)
            refresh()
        }
        earbudsText = text("", 14f, textC).apply { setPadding(dp(2), dp(10), 0, 0) }
        eb.addView(earbudsText)
        val pin = switchRow(eb, "Pin earbuds here", "Keeps earbuds here during calls and playback switches. Use Release to let them go.",
            { EhState.controller?.pinned == true }) { EhState.controller?.setPinned(it) }
        syncs += {
            pin.visibility = if (EhState.owner) View.VISIBLE else View.GONE
            val available = EhState.controller?.canPin == true
            pin.isEnabled = available
            pin.getChildAt(pin.childCount - 1).isEnabled = available
        }

        val soundColumn = tabletSoundColumn
        budsCard = card(if (soundColumn == null) "Galaxy Buds" else "Galaxy Buds settings")
        budsCard.visibility = if (shownBuds) View.VISIBLE else View.GONE
        if (shownBuds) {
            val sound = soundColumn?.let { card("Galaxy Buds sound", parent = it, compact = true) } ?: budsCard
            pagePanel = SoundPanel(sound, compact = soundColumn != null)
            if (soundColumn != null) {
                divider(sound)
                switchRow(sound, "Use this tablet’s equalizer", null,
                    { prefs.getBoolean("ownBudsSettings", true) }) { prefs.edit().putBoolean("ownBudsSettings", it).apply() }
            }
            budsExtras = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            budsCard.addView(budsExtras)
            budsAdvanced = card("Galaxy Buds controls").also { (it.parent as View).visibility = View.GONE }
        }

        if (!shownBuds) {
            val pc = card("AirPods Pro")
            val sound = soundColumn?.let { card("AirPods sound", parent = it, compact = true) } ?: pc
            podsStatus = text("", 13f, subC).apply {
                visibility = View.GONE
                setPadding(0, 0, 0, dp(if (soundColumn == null) 12 else 8))
            }
            sound.addView(podsStatus)
            if (soundColumn != null) {
                pc.addView(text("Take the AirPods to this device to change their settings.", 13f, subC))
                podsSettingsHintCard = pc.parent as View
            }
            podsNoise = NoiseSelector(this, resources.displayMetrics.density, g.controls(accent), AacpProtocol.modes, glass = g, confirmedOnly = true) { m -> EhState.aacpClient?.setNoise(m); podsSig = "" }
            sound.addView(podsNoise)
            if (soundColumn != null) {
                localPodsLocatorButton = button("Play locator sound", false) { showAirPodsLocator() }.also { sound.addView(it, lp(6)) }
                podsAdaptive = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }.also { sound.addView(it) }
                podsSoundOptions = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }.also { sound.addView(it) }
            }
            podsExtras = card("AirPods settings").also { (it.parent as View).visibility = View.GONE }
            val find = if (soundColumn == null) {
                card("Find AirPods", "Take both AirPods out before playing a sound here or in Apple Find My.").also {
                    localPodsLocatorButton = button("Play locator sound", false) { showAirPodsLocator() }.also(it::addView)
                }
            } else card("Apple Find My", "Take both AirPods out before playing a sound.")
            find.addView(button("Open Apple Find My", false) {
                try {
                    startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://www.icloud.com/find")))
                } catch (_: android.content.ActivityNotFoundException) {
                    Toast.makeText(this, "No browser is available.", Toast.LENGTH_SHORT).show()
                }
            }, lp())
        }

        val bat = card(if (shownBuds) "Battery" else "AirPods status")
        switchRow(bat, "Low battery alerts", "Alerts at 20% and 10% for each earbud and case",
            { prefs.getBoolean("lowBatteryAlerts", true) }) { prefs.edit().putBoolean("lowBatteryAlerts", it).apply() }
        divider(bat)
        batteryBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        bat.addView(batteryBox)
        if (!shownBuds) {
            val care = card("Battery care")
            switchRow(care, "Battery estimates", "Learn listening and charging times on this device.",
                { prefs.getBoolean("airPodsBatteryEstimates", false) }) {
                prefs.edit().putBoolean("airPodsBatteryEstimates", it).apply()
            }
            val resetRates = button("Reset learned data", false) {
                showAlert("Reset learned battery data?") {
                    setMessage("EarHop will start learning battery estimates again on this device.")
                    setNegativeButton("Cancel", null)
                    setPositiveButton("Reset") { _, _ ->
                        prefs.edit().putLong("airPodsBatteryReset", System.currentTimeMillis()).apply()
                        getSharedPreferences("airpods-battery-estimates", MODE_PRIVATE).edit().clear().apply()
                        EhState.airPodsBatteryEstimates = List(3) { null }
                        refreshBattery()
                    }
                }
            }
            care.addView(resetRates, lp(6))
            divider(care)
            switchRow(care, "Charged notification", "Notify when the parts that were charging reach the target.",
                { prefs.getBoolean("airPodsChargedAlert", false) }) {
                prefs.edit().putBoolean("airPodsChargedAlert", it).apply()
            }
            val target = button("", false) {
                sheet("Charge target") { body, close ->
                    for (level in listOf(80, 90, 100)) {
                        sheetRow(body, null, "$level%", null, null, prefs.getInt("airPodsChargeTarget", 100) == level) {
                            prefs.edit().putInt("airPodsChargeTarget", level).apply()
                            close()
                        }
                    }
                }
            }
            care.addView(target, lp(6))
            syncs += {
                target.text = "Charge target · ${prefs.getInt("airPodsChargeTarget", 100)}%"
                resetRates.visibility = if (prefs.getBoolean("airPodsBatteryEstimates", false)) View.VISIBLE else View.GONE
            }
            switchRow(care, "Case battery reminder", "Notify when you put an AirPod away and the case recently reported 20% or less.",
                { prefs.getBoolean("airPodsCaseReminder", false) }) {
                prefs.edit().putBoolean("airPodsCaseReminder", it).apply()
            }
        }

        val prefsLinks = card("Earbud behavior")
        settingsLink(prefsLinks, "Wear & playback", "Pause on removal, speaker fallback and detection", R.drawable.ic_earbuds) {
            showPage("Wear & playback")
        }
        settingsLink(prefsLinks, "Switching", "Automatic handoff, priorities and app rules", R.drawable.ic_tile_auto) {
            showPage("Switching")
        }

        root = pages.getValue("Wear & playback")
        if (android.os.Build.VERSION.SDK_INT >= 24 && runCatching {
                @Suppress("DEPRECATION")
                packageManager.getPackageInfo("com.earhop.keyboard", 0).versionCode >= 4202
            }.getOrDefault(false)) {
            val voice = card("Voice typing")
            switchRow(voice, "Keep stereo during voice typing",
                "EarHop Keyboard’s on-device voice typing uses this device’s microphone and leaves Bluetooth media playing.",
                { prefs.getBoolean("keepStereoDuringVoiceTyping", false) }) {
                prefs.edit().putBoolean("keepStereoDuringVoiceTyping", it).apply()
            }
        }
        val earCard = card("In-ear detection")
        earInfo = text("", 13f, subC)
        earCard.addView(earInfo)
        divider(earCard)
        switchRow(earCard, "Pause when one earbud is out", "Otherwise only when both are out. Putting it back resumes.",
            { prefs.getBoolean("pauseOnOne", true) }) { prefs.edit().putBoolean("pauseOnOne", it).apply() }
        switchRow(earCard, "Use the speaker when earbuds are out", "Audio you start with the earbuds out of your ears plays on this device's speaker, and moves back to the earbuds when you put one in. Keeps the earbuds connected while they are out.",
            { prefs.getBoolean("speakerFallback", true) }) { prefs.edit().putBoolean("speakerFallback", it).apply() }
        gentleRow = switchRow(earCard, "Gentle scanning while playing", "Less crackle on some phones, slower ear detection",
            { prefs.getBoolean("gentle", false) }) { prefs.edit().putBoolean("gentle", it).apply() }
        val preview = expander("Test playback controls")
        preview.addView(button("Test pause", false) { sendAction(EarService.ACTION_TEST_PAUSE) }, lp(10))
        preview.addView(button("Test speaker for 5 seconds", false) { sendAction(EarService.ACTION_TEST_SPEAKER) }, lp(8))

        root = pages.getValue("Buds")
        val names = expander("Earbud Bluetooth names", "EarHop finds each pair by a part of its Bluetooth name. Changes apply within a few seconds.")
        podsField = field(names, "AirPods name contains", prefs.getString("filter", "AirPods") ?: "AirPods")
        budsField = field(names, "Galaxy Buds name contains", prefs.getString("filterBuds", "Buds2 Pro") ?: "Buds2 Pro")
        names.addView(button("Save names", false) {
            val pn = podsField.text.toString().trim(); val bn = budsField.text.toString().trim()
            if (pn.isEmpty() || bn.isEmpty()) { Toast.makeText(this, "Names cannot be empty", Toast.LENGTH_SHORT).show(); return@button }
            prefs.edit().putString("filter", pn).putString("filterBuds", bn).apply()
            Toast.makeText(this, "Saved", Toast.LENGTH_SHORT).show()
        }, lp(12))
    }

    private fun buildClipboardPage() {
        root = pages.getValue("Clipboard")
        val clip = card("Clipboard sync")
        switchRow(clip, "Sync clipboard", "Copy here, paste on your other devices, and the other way round",
            { prefs.getBoolean("clipSync", true) }) { setClipSync(it) }
        divider(clip)
        switchRow(clip, "Receive clips", "Put copies from your other devices on this clipboard",
            { prefs.getBoolean("clipReceive", true) }) { prefs.edit().putBoolean("clipReceive", it).apply() }
        clipText = text("", 13f, subC).apply { setPadding(dp(2), dp(10), 0, 0) }
        clip.addView(clipText)
        clip.addView(button("Share clipboard now", true) { startActivity(Intent(this, ClipActivity::class.java)) }, lp(12))

        val clipboardLinks = card(null)
        settingsLink(clipboardLinks, "Clipboard settings", "Automatic copies, privacy and connection", R.drawable.ic_nav_settings) {
            showPage("Clipboard settings")
        }
        val recent = card("Recent clips", "Kept only in memory on this device and cleared when EarHop stops; pinned clips are kept, encrypted with your shared secret. Never logged. Tap a text or available file to copy it again.")
        switchRow(recent, "Keep recent clips", null, { ClipSync.keepRecent(this) }) { on ->
            prefs.edit().putBoolean("clipHistory", on).apply(); if (!on) ClipSync.recent.clear(); recentSig = ""; refresh()
        }
        recentSearch = EditText(this).apply {
            hint = "Search clips"; setSingleLine(); textSize = 15f; setTextColor(textC); setHintTextColor(subC)
            background = round(chipC, 14); setPadding(dp(14), dp(10), dp(14), dp(10))
            addTextChangedListener(object : android.text.TextWatcher {
                override fun afterTextChanged(e: android.text.Editable?) { recentSig = ""; refreshRecent() }
                override fun beforeTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
                override fun onTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
            })
        }
        recent.addView(recentSearch, lp(8))
        recentBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        recent.addView(recentBox)

        root = pages.getValue("Clipboard settings")
        // Sending copies from here: one method at a time, each with its own state and setup steps.
        val auto = card("Copy detection", "Choose how EarHop detects copies on this device.")
        switchRow(auto, "Send copies automatically", null, { prefs.getBoolean("clipAutoRoot", true) }) { on ->
            prefs.edit().putBoolean("clipAutoRoot", on).apply()
            if (!on) ClipSync.stopRootWatch() else if (EhState.running) { ClipSync.tryStartAuto(applicationContext); ClipSync.watchHelper(applicationContext) }
            clipSetupSig = ""; refresh()
        }
        val methods = listOf("root" to "Root", "helper" to "Helper", "accessibility" to "Accessibility", "keyboard" to "Keyboard")
        segmented(auto, methods, { ClipSync.autoMethod(this) }) { m ->
            if (m == "root" && !RootShell.hasSu()) Toast.makeText(this, "This device is not rooted. Use Helper or Accessibility.", Toast.LENGTH_LONG).show()
            else if (m == "root" && !prefs.getBoolean("rootGranted", false)) askRoot { ok -> if (ok) ClipSync.setAutoMethod(this, "root") }
            else ClipSync.setAutoMethod(this, m)
            clipSetupSig = ""; handler.postDelayed({ refresh() }, 300)
        }.also { bar -> syncs += { bar.visibility = if (prefs.getBoolean("clipAutoRoot", true)) View.VISIBLE else View.GONE } }
        clipSetup = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        auto.addView(clipSetup)

        val contentOptions = card("What to sync")
        switchRow(contentOptions, "Include images", "Paste copied images on your other devices",
            { prefs.getBoolean("clipImages", true) }) { prefs.edit().putBoolean("clipImages", it).apply() }
        switchRow(contentOptions, "Sync copied files", "Paste copied files on your other devices over Wi-Fi",
            { ClipSync.syncFiles(this) }) { prefs.edit().putBoolean("clipSyncFiles", it).apply() }

        val privacy = card("Clipboard privacy")
        switchRow(privacy, "Sync sensitive copies", "Includes private copies and verification codes. Overrides the password filter.",
            { ClipSync.syncSensitive(this) }) { prefs.edit().putBoolean("clipSyncSensitive", it).apply() }
        val passwordFilter = switchRow(privacy, "Skip password-like text", "Applies when sensitive sync is off",
            { ClipSync.skipPasswords(this) }) { prefs.edit().putBoolean("clipSkipPasswords", it).apply() }

        syncs += { passwordFilter.visibility = if (ClipSync.syncSensitive(this)) View.GONE else View.VISIBLE }
        val excludeBtn = button("", false) { }
        fun showExcluded() {
            val ex = ClipSync.excludedApps(this)
            excludeBtn.text = "Excluded: ${if (ex.isEmpty()) "none" else ex.joinToString { appLabel(it) }}"
        }
        excludeBtn.setOnClickListener { tap(it); pickApps("Never send copies from these apps", "clipExcludeApps") { showExcluded() } }
        showExcluded()
        privacy.addView(text("App exclusions apply when Accessibility detects the copy.", 12.5f, subC), lp(8))
        privacy.addView(excludeBtn, lp(8))

        // Which devices get clips is set per device on the Devices page (tap a device), so it works for any number.
        val sendTo = card("Recipients")
        settingsLink(sendTo, "Manage devices", "Choose which devices receive your clipboard and files", R.drawable.ic_nav_devices) {
            showPage("Devices")
        }

        val method = card("Connection for clips", "Tap a link to use it or not. Green: a device is in reach over it, orange: on but nobody in reach.")
        clipLanes = LinkLanesView(this, g.controls(accent)) { i -> toggleLink("clipTransport", ClipSync.method(this), i) }
            .also { method.addView(it) }
        clipMethodText = text("", 12.5f, subC).apply { setPadding(dp(2), dp(6), 0, 0) }
        method.addView(clipMethodText)

        val test = card("Clipboard connection test", "Checks the connection to your Mac without changing the clipboard.")
        val probeStatus = text(ClipboardProbe.status(), 13f, subC).apply {
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        test.addView(probeStatus)
        test.addView(button("Test clipboard sync", false) {
            probeStatus.text = ClipboardProbe.start(applicationContext)
        }, lp(8))
        syncs += { if (currentPage == "Clipboard settings") probeStatus.text = ClipboardProbe.status() }

        val clipPause = card("Pause", "Stops sending and receiving for a while. It ends by itself.")
        pauseRow(clipPause, "clipPausedUntil")
    }

    private fun buildDevicesPage() {
        root = pages.getValue("Devices")
        val peers = card("Your devices", "Every device paired with the same secret appears here once it is heard, as many as you have. " +
            "The order is the priority: when two devices start playing together, the higher one gets the earbuds. Tap a device to change its type, clips or place.")
        devMap = mapView().also { peers.addView(it, lp(0)) }
        peersBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        peers.addView(peersBox)

        val management = card("Manage devices")
        settingsLink(management, "Pairing", "Device name, QR codes and shared secret", R.drawable.ic_nav_devices) { showPage("Pairing") }
        settingsLink(management, "Connections", "Bluetooth and Wi-Fi for switching, link health and diagnostics", R.drawable.ic_link_ble) {
            showPage("Connections")
        }

        root = pages.getValue("Pairing")
        val setup = card("This device", "Every device needs its own name, for example phone, tab or phone2 (lower case letters, digits and -, up to 20).")
        val pairedSecret = intent?.data?.takeIf { it.scheme == "earhop" }?.getQueryParameter("secret")
        // Tablets default to "tab" so a phone and a tablet never share the default name.
        val defaultName = if (resources.configuration.smallestScreenWidthDp >= 600) "tab" else "phone"
        nameField = field(setup, "Name", prefs.getString("name", defaultName) ?: defaultName)
        buttons(setup, button("phone", false) { nameField.setText("phone") }, button("tab", false) { nameField.setText("tab") }, top = 8)
        setup.addView(text("Shown to your other devices as ${DeviceBook.selfKind(this).title.lowercase().replaceFirstChar { it.uppercase() }}.", 12.5f, subC)
            .apply { setPadding(dp(2), dp(10), 0, 0) })

        val pair = card("Pairing", "Every device uses the same secret; it signs and encrypts everything they send each other. Treat it like a password. " +
            "Scan the QR code on the Mac (Settings, Pairing) or on another phone or tablet, or show this device's code for a new one to scan.")
        pair.addView(text("Shared secret", 13f, subC).apply { setPadding(dp(2), 0, 0, dp(4)) })
        val secretRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
        secretField = EditText(this).apply {
            setText(pairedSecret ?: prefs.getString("secret", "") ?: "")
            setTextColor(textC); setHintTextColor(subC); textSize = 16f
            background = g.input(); setPadding(dp(14), dp(11), dp(14), dp(11)); setSingleLine()
            hint = "Paste or scan the secret"
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
            typeface = Typeface.MONOSPACE
        }
        secretRow.addView(secretField, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        // A flag, not the input type: VISIBLE_PASSWORD shares the PASSWORD bits, so testing the bits never saw "shown"
        // and Hide did nothing (2026-11-13).
        var shown = false
        val eye = button("Show", false) { }
        eye.setOnClickListener {
            tap(it)
            shown = !shown
            val sel = secretField.selectionEnd
            secretField.inputType = InputType.TYPE_CLASS_TEXT or
                (if (shown) InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD else InputType.TYPE_TEXT_VARIATION_PASSWORD)
            secretField.typeface = Typeface.MONOSPACE
            secretField.setSelection(Math.max(0, Math.min(sel, secretField.text.length)))
            eye.text = if (shown) "Hide" else "Show"
            eye.contentDescription = if (shown) "Hide the secret" else "Show the secret"
        }
        eye.contentDescription = "Show the secret"
        secretRow.addView(eye, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp(48)).apply { leftMargin = dp(8) })
        pair.addView(secretRow)
        buttons(pair, button("Scan QR code", false) { scanQr() }, button("Show my QR code", false) { showQr() }, top = 10)
        buttons(pair, button("Paste", false) { paste() }, button("Copy pairing link", false) { copyPairLink() }, top = 8)
        startBtn = button("Start", true) { saveDevice() }
        pair.addView(startBtn, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(52)).apply { topMargin = dp(14) })

        root = pages.getValue("Connections")
        val conn = card("Earbud switching link", "How this device tells your other devices where the earbuds are. Tap a link to use it or not; both on is the most reliable. Green: heard just now, orange: on but nobody heard.")
        linkLanes = LinkLanesView(this, g.controls(accent)) { i -> toggleLink("transport", prefs.getString("transport", "both") ?: "both", i) }
            .also { conn.addView(it) }
        linkText = text("", 13f, subC).apply { setPadding(dp(2), dp(8), 0, 0) }
        conn.addView(linkText)

        val statusCard = card("Status", "Whether each link really works right now, and when each device was last heard. Copy diagnostics asks every device for its status and the end of its log and shares one file. Logs never contain clipboard contents.")
        statusBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        statusCard.addView(statusBox)
        diagText = text("", 12.5f, subC).apply { setPadding(0, dp(8), 0, 0); visibility = View.GONE }
        statusCard.addView(button("Copy diagnostics", false) { collectDiagnostics() }, lp(12))
        statusCard.addView(diagText)

    }

    /** This device's pairing link: the same format as the Mac's QR code. */
    private fun pairLink(): String? {
        val s = prefs.getString("secret", "")?.takeIf { it.isNotBlank() } ?: secretField.text.toString().trim().takeIf { it.isNotEmpty() } ?: return null
        return "earhop://pair?secret=${Uri.encode(s)}&port=47474"
    }

    private fun copyPairLink() {
        val link = pairLink() ?: run { Toast.makeText(this, "Pair this device first: scan or paste the secret.", Toast.LENGTH_LONG).show(); return }
        copy("EarHop pairing link", link)
        Toast.makeText(this, "Pairing link copied. Paste it into Settings on the new device. Keep it private.", Toast.LENGTH_LONG).show()
    }

    /** Shows this device's pairing QR code, for a new phone, tablet, PC or the Mac's Scan With Camera. */
    private fun showQr() {
        val link = pairLink() ?: run { Toast.makeText(this, "Pair this device first: scan or paste the secret.", Toast.LENGTH_LONG).show(); return }
        val size = dp(232)
        val bmp = try {
            com.journeyapps.barcodescanner.BarcodeEncoder().encodeBitmap(link, com.google.zxing.BarcodeFormat.QR_CODE, size, size)
        } catch (e: Exception) { Toast.makeText(this, "Could not draw the code: ${e.message}", Toast.LENGTH_LONG).show(); return }
        sheet("Pair a new device", "Open Pairing on the new device and scan this code.") { body, close ->
            val tile = FrameLayout(this).apply {
                background = round(0xFFFFFFFF.toInt(), 26)
                setPadding(dp(16), dp(16), dp(16), dp(16))
                contentDescription = "Pairing QR code"
            }
            tile.addView(ImageView(this).apply { setImageBitmap(bmp) }, FrameLayout.LayoutParams(size, size))
            body.addView(tile, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                gravity = Gravity.CENTER_HORIZONTAL; topMargin = dp(6)
            })
            body.addView(status("Treat this code like a password: it holds your secret.", orange, 12.5f).apply {
                gravity = Gravity.CENTER; setPadding(0, dp(14), 0, 0)
            }, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { gravity = Gravity.CENTER_HORIZONTAL })
            buttons(body, button("Copy link", false) { copyPairLink() }, button("Done", true) { close() }, top = 18)
        }?.window?.let { w -> w.attributes = w.attributes.apply { screenBrightness = 1f } }
    }

    /**
     * A panel in the app's own look (the graphite card, rounded, over the blurred page) instead of the system's light
     * dialog: a title, an optional note and whatever [build] adds. Rises from the bottom on phones, centred on tablets.
     */
    private fun sheet(title: String, note: String? = null, build: (LinearLayout, () -> Unit) -> Unit): android.app.Dialog? {
        val d = android.app.Dialog(this)
        d.requestWindowFeature(android.view.Window.FEATURE_NO_TITLE)
        val panel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = g.surface(30, strong = true)
            setPadding(dp(22), dp(20), dp(22), dp(20))
        }
        panel.addView(text(title, 20f, textC).apply { typeface = medium })
        if (note != null) panel.addView(text(note, 13.5f, subC).apply { setPadding(0, dp(6), 0, dp(4)) })
        val body = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(0, dp(10), 0, 0) }
        panel.addView(body)
        build(body) { d.dismiss() }
        val scroll = ScrollView(this).apply { isVerticalScrollBarEnabled = false; addView(panel) }
        d.setContentView(scroll)
        val tablet = resources.configuration.smallestScreenWidthDp >= 600
        d.window?.let { w ->
            w.setBackgroundDrawable(android.graphics.drawable.ColorDrawable(android.graphics.Color.TRANSPARENT))
            val width = Math.min(resources.displayMetrics.widthPixels - dp(24), dp(440))
            w.setLayout(width, ViewGroup.LayoutParams.WRAP_CONTENT)
            w.setGravity(if (tablet) Gravity.CENTER else Gravity.BOTTOM)
            w.attributes = w.attributes.apply { y = if (tablet) 0 else dp(16); dimAmount = 0.45f }
            w.addFlags(android.view.WindowManager.LayoutParams.FLAG_DIM_BEHIND)
        }
        blurBehind(d)
        d.show()
        return d
    }

    /** A tappable row in a panel: icon (optional), title, detail and a mark on the right. */
    private fun sheetRow(parent: LinearLayout, icon: Int?, title: String, detail: String?, mark: String?, selected: Boolean = false, click: () -> Unit) {
        val r = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(14), dp(12), dp(14), dp(12))
            // The chosen row: filled and outlined in green (state on the outline), the others plain.
            background = GradientDrawable().apply {
                cornerRadius = dp(18).toFloat()
                setColor(if (selected) chipC else android.graphics.Color.TRANSPARENT)
                if (selected) setStroke(dp(2), green)
            }
            isClickable = true
            setOnClickListener { tap(this); click() }
            contentDescription = title + (if (detail != null) ", $detail" else "") + (if (selected) ", selected" else "")
        }
        if (icon != null) r.addView(ImageView(this).apply { setImageResource(icon); setColorFilter(textC) },
            LinearLayout.LayoutParams(dp(22), dp(22)).apply { rightMargin = dp(14) })
        val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        col.addView(text(title, 16f, textC))
        if (detail != null) col.addView(text(detail, 12.5f, subC).apply { setPadding(0, dp(2), 0, 0) })
        r.addView(col, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        if (mark != null) r.addView(text(mark, 18f, if (selected) textC else subC))
        parent.addView(r, lp(4))
    }

    private fun buildTransfersPage() {
        root = pages.getValue("Transfers")
        val send = card(null)
        transferCount = text("No active transfers", 23f, textC).apply {
            typeface = medium
            accessibilityHeading(this)
        }
        send.addView(button("Choose files to send", true) { chooseTransferFiles() })
        send.addView(transferCount.also { it.textSize = 14f; it.setTextColor(subC) }, lp(9))
        val edges = card("Edge sharing")
        switchRow(edges,"Show portals while dragging","Enable on each device. Drag files or selected text to a device name on either edge. Only available Wi-Fi devices appear.",
            { prefs.getBoolean("edgeSharing",false) }) { on ->
            prefs.edit().putBoolean("edgeSharing",on).apply()
            if (on && !Settings.canDrawOverlays(this)) {
                startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,Uri.parse("package:$packageName")))
            }
            EdgeSharing.refresh(this)
        }
        edges.addView(text("Portal animation", 16f, textC), lp(12))
        segmented(edges, SettingsSync.portalStyles.map { it to it.replaceFirstChar(Char::uppercase) },
            { prefs.getString("portalAnimation", "orbit") ?: "orbit" }) { style ->
            prefs.edit().putString("portalAnimation", style).apply()
        }
        edges.addView(text("Animation syncs across your devices. Portal access stays local.", 13f, subC), lp(6))
        transferEmpty = card("No transfers yet", "From another app, use Share → Send with EarHop.")
        activeTransfers = card("Queue")
        transferHistory = card(null)
        transferHistory.addView(LinearLayout(this).apply {
            val stacked = resources.configuration.fontScale > 1.25f || resources.configuration.screenWidthDp < 330 ||
                resources.configuration.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE
            orientation = if (stacked) LinearLayout.VERTICAL else LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(text("History", 17f, textC, true).apply { accessibilityHeading(this) },
                if (stacked) lp(0) else LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            addView(button("Clear history", false) {
                showAlert("Clear transfer history?") {
                    setMessage("Removes sent, received, and cancelled entries. Your files and current queue stay as they are.")
                    setNegativeButton("Keep history", null)
                    setPositiveButton("Clear history") { _, _ ->
                        FileShare.clearHistory(applicationContext)
                        refreshTransfers()
                    }
                }
            }.apply { setPadding(dp(12), dp(8), dp(12), dp(8)); textSize = 14f },
                LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                    if (stacked) { gravity = Gravity.END; topMargin = dp(4) } else marginStart = dp(8)
                })
        })
    }

    private fun chooseTransferFiles() {
        val picker = Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*")
            .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        try {
            startActivityForResult(picker, reqTransferFiles)
        } catch (_: android.content.ActivityNotFoundException) {
            Toast.makeText(this, "No file picker on this device", Toast.LENGTH_SHORT).show()
        }
    }

    private fun buildSwitchingSettings() {
        val ho = card("Automatic switching", "After 3 failed switches in a row (for example the earbuds were in their case), switching " +
            "pauses for 2 minutes or until a device has the earbuds again. Release and Take are still available. A pinned pair must be released from its current device.")
        switchRow(ho, "Switch automatically", "Take the earbuds when this device starts playing",
            { prefs.getBoolean("auto", true) }) { prefs.edit().putBoolean("auto", it).apply(); try { Tiles.refreshAll(applicationContext) } catch (e: Exception) { } }
        divider(ho)
        pauseRow(ho, "autoPausedUntil")

        val smart = card("Attention & volume", "Calls and meetings take priority over music when the earbuds are unpinned. Shared: change these on one device and they change on all.")
        switchRow(smart, "Follow my attention", "Audio on the device you just unlocked wins, even if another is still playing", { prefs.getBoolean("followAttention", false) }) { prefs.edit().putBoolean("followAttention", it).apply() }
        divider(smart)
        switchRow(smart, "Keep the same volume", "When the earbuds move here, use the volume the other device had", { prefs.getBoolean("volumeHandover", true) }) { prefs.edit().putBoolean("volumeHandover", it).apply() }

        val rulesCard = card("When to switch")
        rulesBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        rulesCard.addView(rulesBox)
        rebuildRules()

        val never = card("Apps that never trigger a switch", "Sound from these apps never brings the earbuds here or keeps them. Take and Release still work. Apps that report their playback are known at once; for other sound EarHop uses the app on screen (usage access, only the app's name is read).")
        neverBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        never.addView(neverBox)

        val appCard = card("Playback app rules")
        appRulesBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        appCard.addView(appRulesBox)
        rebuildAppRules()
    }

    private fun buildSettingsPage() {
        root = pages.getValue("Settings")
        groupTitle("EarHop features")
        val features = card(null)
        settingsLink(features, "Switching", "Automatic handoff, priorities and app rules", R.drawable.ic_tile_auto) { showPage("Switching") }
        settingsLink(features, "Wear & playback", "Ear detection, pause and speaker fallback", R.drawable.ic_earbuds) { showPage("Wear & playback") }
        settingsLink(features, "Clipboard settings", "Copy behavior, privacy and sync connections", R.drawable.ic_tile_clip) { showPage("Clipboard settings") }
        settingsLink(features, "Pairing", "Device name, QR codes and shared secret", R.drawable.ic_nav_devices) { showPage("Pairing") }
        settingsLink(features, "Connections", "Switching links and device health", R.drawable.ic_link_ble) { showPage("Connections") }

        groupTitle("This device")
        val local = card(null)
        settingsLink(local, "Appearance", "Theme and haptic feedback", R.drawable.ic_nav_settings) { showPage("Appearance") }
        settingsLink(local, "Permissions", "Background activity, permissions and root", R.drawable.ic_info) { showPage("Permissions") }
        if (RootShell.hasSu() && getSystemService(android.os.UserManager::class.java)?.isSystemUser == true) {
            settingsLink(local, "Compatibility", "Optional AirPods fix for this rooted device", R.drawable.ic_link_ble) { showPage("Compatibility") }
        }
        settingsLink(local, "Shortcuts", "Quick Settings tiles, widget and automation", R.drawable.ic_nav_home) { showPage("Shortcuts") }
        settingsLink(local, "Backup", "Export or restore EarHop settings", R.drawable.ic_nav_transfers) { showPage("Backup") }
        settingsLink(local, "Support", "Activity, diagnostics and app information", R.drawable.ic_nav_activity) { showPage("Support") }

        root = pages.getValue("Appearance")
        val look = card("Theme")
        var themeChoice = prefs.getString("theme", "system") ?: "system"
        val applyTheme = Runnable {
            if (themeChoice != prefs.getString("theme", "system")) {
                prefs.edit().putString("theme", themeChoice).apply()
                recreate()
            }
        }
        segmented(look, listOf("system" to "Automatic", "light" to "Light", "dark" to "Dark"), { themeChoice }) { v ->
            themeChoice = v
            handler.removeCallbacks(applyTheme)
            if (animateUi) handler.postDelayed(applyTheme, 200) else applyTheme.run()
        }
        val feedback = card("Touch feedback")
        switchRow(feedback, "Haptic feedback", "A light tap when you press buttons and switches", { prefs.getBoolean("haptics", true) }) {
            prefs.edit().putBoolean("haptics", it).apply()
        }

        root = pages.getValue("Permissions")
        val keep = card("Keep EarHop running", "EarHop starts with the phone and whenever you open it. Some phones still stop background " +
            "apps: give EarHop (and Shizuku, if you use it) no battery limits and allow auto-start.")
        keepBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        keep.addView(keepBox)

        if (RootShell.hasSu()) {
            val rc = card("Root", "Used to connect the earbuds when the normal way is blocked, and for sending copies automatically (Clipboard).")
            rootCard = rc
            rootBtn = button("", false) {
                if (!prefs.getBoolean("rootGranted", false)) askRoot { }
                else { prefs.edit().putBoolean("rootGranted", false).putBoolean("useRoot", false).putBoolean("rootFirst", false).apply(); refresh() }
            }
            rc.addView(rootBtn)
            rootUseRow = switchRow(rc, "Use root when blocked", "Only if the normal Bluetooth connect is refused",
                { prefs.getBoolean("useRoot", true) }) { prefs.edit().putBoolean("useRoot", it).apply() }
            rootFirstRow = switchRow(rc, "Always use root first", "Most reliable on a rooted tablet",
                { prefs.getBoolean("rootFirst", false) }) { prefs.edit().putBoolean("rootFirst", it).apply() }
            rootNote = text("Connecting through root does not work on this Android version, so EarHop connects the normal way. Root is still used for the clipboard.", 12.5f, subC)
            rc.addView(rootNote)
        }

        permsCard = card("Permissions")
        permsBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        permsCard.addView(permsBox)

        val service = card("Background service")
        service.addView(button("Stop EarHop", false) { if (EhState.running) toggle() }.also { b ->
            syncs += { b.text = if (EhState.running) "Stop EarHop" else "EarHop is stopped"; b.isEnabled = EhState.running; b.alpha = if (EhState.running) 1f else 0.5f }
        })
        service.addView(text("Stopping lasts until you open EarHop again.", 12.5f, subC).apply { setPadding(dp(2), dp(8), 0, 0) })

        root = pages.getValue("Compatibility")
        val compatibility = card("AirPods direct channel",
            "Use this if AirPods play audio but EarHop can’t read live battery or change noise control.")
        compatibilityStatus = text("", 14f, subC).apply {
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        compatibility.addView(compatibilityStatus)
        val channel = text("", 13f, subC).apply { setPadding(0, dp(6), 0, dp(4)) }
        compatibility.addView(channel)
        syncs += {
            if (currentPage == "Compatibility") {
                val live = when {
                    Earbuds.isBuds(this) || !EhState.owner -> "AirPods aren’t connected to this device."
                    EhState.aacpClient?.connected == true -> "Receiving direct AirPods reports."
                    EhState.aacp == "unavailable" -> "Direct channel unavailable. Restart Bluetooth and reconnect the AirPods."
                    else -> "Waiting for a direct channel report."
                }
                if (channel.text != live) channel.text = live
            }
        }
        compatibilityAction = button("", false) {
            val state = compatibilityState
            val enable = state == AirPodsCompatibility.Status.OFF || state == AirPodsCompatibility.Status.NOT_INSTALLED
            if (!enable && state != AirPodsCompatibility.Status.ON) {
                compatibilityWork("Checking setup…") { AirPodsCompatibility.status() }
            } else {
                val title = if (enable) "Enable AirPods compatibility?" else "Disable AirPods compatibility?"
                showAlert(title) {
                    setMessage(if (enable && BuildConfig.TABLET_BUILD) "Vector will enable EarHop Tablet for the Bluetooth service in your owner profile. Restart Bluetooth to apply it."
                        else if (enable) "EarHop will install the verified LibrePods module if needed and enable it for Bluetooth on this device."
                        else "Vector will stop loading the AirPods compatibility module on this device.")
                    setNegativeButton("Cancel", null)
                    setPositiveButton(if (enable) "Enable" else "Disable") { _, _ ->
                        compatibilityWork(if (enable) "Preparing compatibility…" else "Disabling compatibility…",
                            "Restart Bluetooth to apply the change.") { AirPodsCompatibility.setEnabled(applicationContext, enable) }
                    }
                }
            }
        }
        compatibility.addView(compatibilityAction, lp())
        compatibilityRestart = button("Restart Bluetooth", false) {
            showAlert("Restart Bluetooth?") {
                setMessage("Bluetooth accessories will briefly disconnect.")
                setNegativeButton("Cancel", null)
                setPositiveButton("Restart") { _, _ ->
                    compatibilityWork("Restarting Bluetooth…", "Reconnect the AirPods if needed.") {
                        AirPodsCompatibility.restartBluetooth()
                        AirPodsCompatibility.status()
                    }
                }
            }
        }
        compatibility.addView(compatibilityRestart, lp())
        paintCompatibility()

        val manual = card("Manual setup")
        val compatibilitySteps = if (BuildConfig.TABLET_BUILD) listOf(
            "1. Open Vector on your tablet and turn on EarHop Tablet.",
            "2. Under Scope, select only Bluetooth (com.android.bluetooth) in the owner profile.",
            "3. Restart Bluetooth here, or reboot if Vector asks you to.",
            "4. Connect the AirPods and check for a direct report. Galaxy Buds2 Pro use their existing connection."
        ) else listOf(
            "1. Enable the Vector module in your root manager. Reboot after installing Vector or changing its enabled state.",
            "2. Open the LibrePods release below and install the LibrePods 1.0.4 FOSS APK on the tablet.",
            "3. In Vector → Modules → LibrePods, enable LibrePods. Under Scope, select only Bluetooth (com.android.bluetooth) in the owner profile.",
            "4. Reboot the tablet and reconnect the AirPods. Return here to check that compatibility is enabled and the direct channel connects."
        )
        compatibilitySteps.forEach { step -> manual.addView(text(step, 14f, subC).apply { setPadding(0, 0, 0, dp(10)) }) }
        if (!BuildConfig.TABLET_BUILD) manual.addView(button("Open LibrePods release", false) {
            if (!tryOpen(Intent(Intent.ACTION_VIEW, Uri.parse(AirPodsCompatibility.RELEASE_URL)))) {
                Toast.makeText(this, "Open the LibrePods release on GitHub in a browser.", Toast.LENGTH_LONG).show()
            }
        }, lp())
        manual.addView(button("Check setup again", false) {
            compatibilityWork("Checking setup…") { AirPodsCompatibility.status() }
        }, lp())

        root = pages.getValue("Shortcuts")
        val tiles = card("Quick settings and widget")
        buttons(tiles, button("Add tiles", false) { addTiles() }, button("Add widget", false) { addWidget() }, top = 0)
        val automation = expander("Automation", "Tasker and similar apps send com.earhop.logger.action broadcasts: TAKE, RELEASE, SEND_CLIPBOARD, SEND_TEXT (text), SLEEP (minutes) and SLEEP_CANCEL.")
        switchRow(automation, "Allow other apps to control EarHop", null, { prefs.getBoolean("allowAutomation", false) }) {
            prefs.edit().putBoolean("allowAutomation", it).apply()
        }

        root = pages.getValue("Backup")
        val backup = card("Backup", "The file holds your pairing secret. Keep it private, and delete it once you have restored it.")
        backup.addView(text("Save this device's EarHop settings to a file, or restore them after reinstalling or on a new device.", 13f, subC))
        buttons(backup, button("Export", false) { exportSettings() }, button("Import", false) { importSettings() }, top = 12)

        root = pages.getValue("Support")
        val support = card(null)
        settingsLink(support, "Activity", "Switch history and technical log", R.drawable.ic_nav_activity) { showPage("Activity") }
        settingsLink(support, "Connection diagnostics", "Check links and collect a report", R.drawable.ic_link_wifi) {
            showPage("Connections")
        }

        val about = card("About EarHop")
        val version = try { packageManager.getPackageInfo(packageName, 0).versionName } catch (e: Exception) { "?" }
        about.addView(text("EarHop $version", 17f, textC).apply { typeface = medium })
        about.addView(text("${pretty(prefs.getString("name", "phone") ?: "phone")}, Android ${Build.VERSION.RELEASE}", 13f, subC).apply { setPadding(0, dp(2), 0, 0) })
        // For bug reports: what the service sees, the protocol self test and a summary to copy.
        val adv = expander("Diagnostics and self test")
        techText = text("", 12f, subC).apply { typeface = Typeface.MONOSPACE; setTextIsSelectable(true) }
        adv.addView(techText)
        selfTestText = text("", 13f, subC).apply { setPadding(0, dp(10), 0, 0); visibility = View.GONE }
        adv.addView(selfTestText)
        buttons(adv, button("Run self test", false) { runSelfTest() }, button("Copy diagnostics", false) { copy("EarHop diagnostics", diagnostics()) }, top = 12)
    }

    private fun buildActivityPage() {
        root = pages.getValue("Activity")
        val tl = card("Timeline")
        tl.addView(text("Where the earbuds were in the last hour", 13f, subC).apply { setPadding(dp(2), 0, 0, dp(2)) })
        holdStrip = HoldStripView(this, g.controls(accent), accent).also { tl.addView(it, lp(0)) }
        tl.addView(View(this), LinearLayout.LayoutParams(1, dp(10)))
        timelineBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        tl.addView(timelineBox)

        // The raw log stays available for bug reports, closed by default.
        val log = expander("Technical log", "Never contains clipboard contents or your pairing secret.")
        log.addView(text("Recent decisions", 13f, subC).apply { setPadding(0, 0, 0, dp(4)) })
        handoffView = text("", 12f, subC).apply { typeface = Typeface.MONOSPACE; setPadding(0, 0, 0, dp(12)) }
        log.addView(handoffView)
        segmented(log, listOf("all" to "All", "switch" to "Switching", "clip" to "Clipboard", "problems" to "Problems"),
            { prefs.getString("logFilter", "all") ?: "all" }) { v -> prefs.edit().putString("logFilter", v).apply(); refresh() }
        logView = text("", 11f, subC).apply { typeface = Typeface.MONOSPACE; setPadding(0, dp(8), 0, 0); setTextIsSelectable(true) }
        log.addView(logView)
        buttons(log, button("Copy log", false) { copy("EarHop log", EhLog.dumpAll()) }, button("Share log", false) {
            val i = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, EhLog.dumpAll())
            try { startActivity(Intent.createChooser(i, "Share the EarHop log")) } catch (e: Exception) { }
        })
    }

    // ---------- dashboard ----------

    private fun buildDashboard() {
        val c = SpringCard(this, dp(36).toFloat(), 0.985f).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(22), dp(20), dp(22), dp(22))
            minimumHeight = dp(296)
            clipToOutline = true
        }
        if (artworkHome) {
            c.clipChildren = false
            root.clipChildren = false
            content.clipChildren = false
            content.clipToPadding = false
            c.minimumHeight = 0
            c.setPadding(0,0,0,0)
            c.clipToOutline = false
        }
        hero = c
        root.addView(c, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(14) })

        val top = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
        top.addView(text(if (Earbuds.isBuds(this)) "Galaxy Buds2 Pro" else "AirPods Pro 2", 16f, Color.WHITE).apply { typeface = medium },
            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        top.addView(ImageView(this).apply {
            setImageResource(R.drawable.ic_info); setColorFilter(0xCCFFFFFF.toInt())
            background = round(0x24FFFFFF, 18); setPadding(dp(8), dp(8), dp(8), dp(8))
            contentDescription = "Earbud details"
            isFocusable = true
            setOnClickListener { tap(this); showPage("Buds") }
        }, LinearLayout.LayoutParams(dp(48), dp(48)))
        c.addView(top, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))

        heroBuds = BudsView(this, resources.displayMetrics.density).apply { heightDp = 172f }
        c.addView(heroBuds, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(6) })
        heroUnit = text("", 14f, 0xCCFFFFFF.toInt()).apply { gravity = Gravity.CENTER; setPadding(0, dp(6), 0, 0) }
        c.addView(heroUnit)

        heroState = text("", 13.5f, Color.WHITE).apply { typeface = medium; setPadding(dp(16), dp(7), dp(16), dp(7)) }
        if (artworkHome) {
            heroState.setTextColor(textC)
            heroState.textSize = 26f
            heroState.setPadding(dp(2),0,0,0)
            heroState.compoundDrawablePadding = dp(8)
            heroState.setCompoundDrawablesRelativeWithIntrinsicBounds(getDrawable(R.drawable.ic_wave)?.mutate()?.apply { setTint(accent) },null,null,null)
            c.addView(heroState, 0, lp(0))
            (top.getChildAt(0) as TextView).setTextColor(subC)
            top.getChildAt(0).layoutParams = LinearLayout.LayoutParams(-2,-2)
            (top.getChildAt(1) as ImageView).apply { background = g.rowTouch(); setColorFilter(subC); setPadding(dp(13),dp(13),dp(13),dp(13)) }
            heroBuds.heightDp = minOf(resources.configuration.screenHeightDp * .277f, resources.configuration.screenWidthDp * .62f).coerceIn(190f,270f)
            (heroBuds.layoutParams as LinearLayout.LayoutParams).apply { topMargin = 0; leftMargin = -dp(16); rightMargin = -dp(16) }
        } else c.addView(heroState, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(10) })
        heroWhere = text("", 14f, 0xCCFFFFFF.toInt()).apply { gravity = Gravity.CENTER; setPadding(0, dp(10), 0, 0) }
        c.addView(heroWhere)

        stageBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(0, dp(16), 0, 0); visibility = View.GONE }
        stageBar = DotBar(this, Color.WHITE, 0x40FFFFFF)
        stageBox.addView(stageBar, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        stageText = text("", 13f, 0xCCFFFFFF.toInt()).apply { gravity = Gravity.CENTER; setPadding(0, dp(6), 0, 0) }
        stageBox.addView(stageText, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        c.addView(stageBox, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))

        heroNote = text("", 13f, 0xE6FFFFFF.toInt()).apply { gravity = Gravity.CENTER; setPadding(0, dp(12), 0, 0); visibility = View.GONE }
        c.addView(heroNote)
        if (artworkHome) listOf(heroNote, heroUnit, heroWhere, stageText).forEach { it.setTextColor(subC) }

        safeBtn = button("Resume automatic switching", true) {
            EhState.controller?.clearSafeMode(); refresh()
        }.apply { visibility = View.GONE; setTextColor(Color.BLACK); background = g.filled(color = Color.WHITE) }
        c.addView(safeBtn, lp(14))
    }

    private fun pretty(n: String) = DeviceBook.pretty(n)

    private fun airPodsRoute(now: Long): String? {
        if (EhState.airPodsOwner) return EhState.localAirPodsRoute
        val peer = EhState.holder("airpods", now)?.takeIf { it.prof == "airpods" } ?: return null
        return EhState.peerAirPodsRoute?.takeIf { it.first == peer.name && now - it.third in 0L until 20_000L }?.second
    }

    private fun refreshDashboard(run: Boolean) {
        val now = System.currentTimeMillis()
        val isBuds = Earbuds.isBuds(this)
        val profile = if (isBuds) "buds" else "airpods"
        val remote = EhState.holder(profile, now)
        val holder = remote?.name
        val stage = EhState.stage
        val phase = EhState.phase
        val switching = run && (stage != null || phase == HandoffPhase.CLAIM_PENDING || phase == HandoffPhase.RELEASE_PENDING)
        val hue = when { switching -> Glass.Hue.VIOLET; run && EhState.owner -> Glass.Hue.MAGENTA; else -> Glass.Hue.INDIGO }
        if (!artworkHome && hue != heroHue) { heroHue = hue; hero.background = g.hero(36, hue) }
        val local = EhState.owner
        val device = when {
            !local -> holder?.let(::pretty)
            artworkHome -> localTitle
            else -> "this device"
        }
        val route = if (isBuds) null else airPodsRoute(now)
        val quick = EhState.phonePicture?.takeIf { artworkHome && !isBuds && local && EhState.airPodsOwner &&
            now - EhState.phonePictureAt in 0..2500 }
        val wear = if (quick != null) when {
            quick.left == "wearing" && quick.right == "wearing" -> "both"
            quick.left == "wearing" || quick.right == "wearing" -> "one"
            quick.left != "unknown" && quick.right != "unknown" -> "none"
            else -> EhState.ear.takeIf { EhState.earReading.trusted }
        } else if (local) EhState.ear.takeIf { EhState.earReading.trusted } else remote?.ear
        // The outline says whether the earbuds are here: green yes, red-grey no.
        val heroOn = run && EhState.owner
        if (!artworkHome && heroState.tag != heroOn) { heroState.tag = heroOn; heroState.background = g.statePill(heroOn).also { (it as GradientDrawable).setColor(0x24FFFFFF) } }

        // The picture: both earbuds and the case with their batteries, and where each bud is. Galaxy Buds report every
        // bud and the case over their channel; AirPods give the wear state and the two buds' levels.
        val live = EhState.budsClient?.takeIf { it.connected && EhState.owner }?.snapshot()
        // Battery reports arrive only when a level changes, so a level stays good while the channel is open and for
        // 10 minutes after (it used to vanish after a minute of no change).
        val fresh = isBuds && EhState.showEarbudBattery(true, now)
        val (airPodsLeft, airPodsRight) = if (isBuds) null to null else EhState.airPodsBattery(now)
        val ear = EhState.ear
        val picture = when {
            !run -> BudsPresentation.fallback("unknown", false)
            quick != null -> quick.copy(playing = EhState.budsPresentation.playing)
            artworkHome && isBuds && live != null -> BudsPresentation.local(ear, EhState.budsPresentation.playing,
                live.placeL, live.placeR, null, emptySet())
            EhState.owner -> EhState.budsPresentation
            remote == null -> BudsPresentation.fallback("unknown", false)
            else -> {
                val playing = remote.playing && !remote.call && remote.prof == profile
                val detail = EhState.peerBudsPresentation?.takeIf {
                    it.device == remote.name && it.profile == profile &&
                        ClockGuard.shared.fresh(it.device, it.stamp, now, BudsPresentation.MAX_AGE_MS)
                }
                detail?.picture?.forPeer(remote.ear, playing) ?: BudsPresentation.fallback(remote.ear, false)
            }
        }
        val podsPower = EhState.aacpClient?.takeIf { !isBuds && EhState.owner && it.connected }?.battery
        val lastReportedBuds = isBuds && fresh && EhState.lastReportedBudsBattery(now)
        val sharedPower = EhState.remoteBatteryCharging.takeIf { fresh && !lastReportedBuds && EhState.batDev != null }
        val peerCaseCharging = !isBuds && !EhState.airPodsOwner &&
            EhState.batDev != null && EhState.showEarbudBattery(false, now) && EhState.remoteBatteryCharging.third &&
            EhState.airPodsCase?.let { it.exact && now - it.measuredAt in 0L until 120_000L } == true
        val case = EhState.caseLevel(isBuds).takeIf { fresh || !isBuds } ?: -1
        val output = EhState.mediaOutput
        val waves = run && !switching && picture.playing &&
            (!local || EhState.playing && !EhState.call && output == MediaOutput.EARBUDS)
        val speaker = EhState.playing && output == MediaOutput.SPEAKER
        heroState.text = when {
            !run -> "Stopped"
            switching -> if (phase == HandoffPhase.RELEASE_PENDING) "Releasing" else "Switching"
            EhState.call -> "On a call"
            !local && remote?.call == true -> "Call on $device"
            speaker -> "Playing on speaker"
            waves -> "Playing on $device"
            device == null -> "Disconnected"
            local && phase == HandoffPhase.OWNER_PAUSED_BY_EAR_REMOVAL -> "Paused"
            else -> "Connected to $device"
        }
        heroWhere.text = if (!run) "" else listOfNotNull(
            if (device != null && (speaker || switching || EhState.call)) "Connected to $device" else null,
            if (local && EhState.controller?.pinned == true) "Pinned here" else null,
            when (wear) {
                "both" -> "Both in ear"
                "one" -> "One in ear"
                "none" -> "Out of ears"
                else -> if (device != null) "Wear unknown" else null
            },
            if (speaker) null else when (route) {
                "stereo" -> "Stereo verified"
                "media" -> "Media output selected"
                "call" -> "Call audio verified"
                else -> null
            }
        ).joinToString(" · ")
        heroWhere.visibility = if (heroWhere.text.isEmpty() || (artworkHome && !wideTablet && waves && wear == "both" && EhState.controller?.pinned != true && !switching && !speaker && !EhState.call)) View.GONE else View.VISIBLE
        heroBuds.model = BudsView.Model(
            left = BudsView.Bud(
                if (fresh) EhState.batA else airPodsLeft?.level ?: -1,
                picture.left,
                live?.chargeL == true || sharedPower?.first == true || airPodsLeft?.charging == true),
            right = BudsView.Bud(
                if (fresh) EhState.batB else airPodsRight?.level ?: -1,
                picture.right,
                live?.chargeR == true || sharedPower?.second == true || airPodsRight?.charging == true),
            case = case,
            caseCharging = case >= 0 && if (isBuds) {
                EhState.budsCaseLive && (live?.chargeCase == true || sharedPower?.third == true)
            } else {
                podsPower?.takeIf { it.case == case }?.chargingCase == true || peerCaseCharging
            },
            playing = waves, here = run && EhState.owner, stem = !isBuds,
            lidOpen = if (isBuds) live?.lidOpen == true else quick != null && EhState.phoneLidOpen,
            stowed = !run || (!EhState.owner && holder == null && !switching),
        )
        heroUnit.text = when {
            !run -> "Start EarHop to follow your earbuds"
            EhState.owner && !fresh && Earbuds.isBuds(this) -> "Reading the Buds\u2026 (${EhState.buds})"
            lastReportedBuds -> "Battery last reported by ${pretty(EhState.batDev.orEmpty())}"
            !isBuds && airPodsLeft?.estimated == true && airPodsRight?.estimated == true -> "Bluetooth battery estimates"
            airPodsLeft?.estimated == true -> "Left battery estimated"
            airPodsRight?.estimated == true -> "Right battery estimated"
            !local && holder != null && (fresh && EhState.batDev == holder || airPodsLeft?.peer == holder && airPodsRight?.peer == holder) -> "Battery reported by ${pretty(holder)}"
            else -> ""
        }
        heroUnit.visibility = if (heroUnit.text.isEmpty()) View.GONE else View.VISIBLE

        stageBox.visibility = if (switching) View.VISIBLE else View.GONE
        if (switching) {
            val progress = stage?.step?.progress ?: if (phase == HandoffPhase.RELEASE_PENDING) 2 else 1
            stageBar.fraction = progress / 4f
            stageText.text = stage?.text ?: phase.label
        }

        // Wrong secret, clock and duplicate names are on the Needs attention card; here only the switching state.
        val failure = EhState.lastFailure?.forProfile(isBuds)
        val hold = EhState.holdReason
        // Decided once: setting a view visible and then hidden again in one refresh counts as a change every second.
        val note = when {
            !run -> null
            failure != null && !switching -> "Last switch failed: $failure."
            hold != null && !EhState.owner && !switching -> "Not switching: $hold."
            else -> null
        }
        if (note != null) heroNote.text = note
        val noteVis = if (note != null) View.VISIBLE else View.GONE
        if (heroNote.visibility != noteVis) heroNote.visibility = noteVis
        safeBtn.visibility = if (run && EhState.safeMode) View.VISIBLE else View.GONE

        if (artworkHome) {
            takeBtn.visibility = if (EhState.owner) View.GONE else View.VISIBLE
            releaseBtn.visibility = if (EhState.owner) View.VISIBLE else View.GONE
        }
        takeBtn.isEnabled = !EhState.owner && !switching
        takeBtn.alpha = if (takeBtn.isEnabled) 1f else 0.45f
        takeBtn.text = if (EhState.owner) "Connected here" else "Take ${Earbuds.short(this)}"
        releaseBtn.isEnabled = EhState.owner && !switching
        releaseBtn.alpha = if (releaseBtn.isEnabled) 1f else 0.45f
    }

    /** What the service sees right now, for the Advanced card and bug reports. */
    private fun technical(): String {
        val r = EhState.earReading
        return "state   ${EhState.phase.label}\n" +
            "ears    ${r.ear} via ${r.source} (${r.confidence} confidence)\n" +
            "audio   ${if (EhState.playing) "playing" else "idle"}${if (EhState.call) ", call" else ""}\n" +
            "link    ${EhState.transport}\n" +
            (if (Earbuds.isBuds(this)) "buds    ${EhState.buds}\n" else "beacon  ${EhState.beaconInfo.ifEmpty { "none yet" }}\nscan    ${EhState.scanMode}, direct ${EhState.aacp}\n") +
            "auto    ${if (prefs.getBoolean("auto", true)) "on" else "off"}"
    }

    // ---------- Home: needs attention, devices ----------

    private class Issue(val text: String, val color: Int, val action: String?, val act: (() -> Unit)?)

    private fun issues(run: Boolean): List<Issue> {
        val list = ArrayList<Issue>()
        val now = System.currentTimeMillis()
        val hasSecret = !prefs.getString("secret", "").isNullOrBlank()
        if (!run && hasSecret && prefs.getBoolean("onboarded", false)) list += Issue("EarHop is stopped, so nothing switches or syncs.", orange, "Start") { toggle() }
        if (!required()) list += Issue("Nearby devices or Location permission is missing.", red, "Allow") { checks().firstOrNull { !it.ok }?.fix?.invoke() }
        val bt = (getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager).adapter
        if (bt != null && !bt.isEnabled) list += Issue("Bluetooth is off.", red, "Turn on") { tryOpen(Intent(Settings.ACTION_BLUETOOTH_SETTINGS)) }
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        if (!pm.isIgnoringBatteryOptimizations(packageName)) list += Issue("Android may stop EarHop in the background.", orange, "No battery limits") { askBattery() }
        // Android 13 and later hide a running service's notification (with Take, Release, noise and battery) until
        // EarHop may post notifications. That is separate from notification access, which only reads other apps.
        if (!notificationsAllowed()) list += Issue("EarHop's notification controls are hidden: notifications are not allowed for EarHop.", orange, "Allow") { askNotifications() }
        EhState.duplicates.entries.firstOrNull { now - it.value < 180000 }?.key?.let { dup ->
            list += Issue("Two devices are both named $dup, so EarHop mixes them up. Give each its own name.", red, "Fix name") { showPage("Pairing") }
        }
        EhState.rejected.entries.firstOrNull()?.let { bad ->
            list += if (bad.value == "clock") Issue("${pretty(bad.key)} is ignored: its clock differs by more than 30 seconds. Set both to automatic time.", orange, null, null)
            else Issue("${pretty(bad.key)} sent a status EarHop couldn’t verify. Check its version and pairing.", orange, "Scan QR code") { scanQr() }
        }
        val clipOn = prefs.getBoolean("clipSync", true) && prefs.getBoolean("clipAutoRoot", true) && !ClipSync.paused(this)
        if (run && clipOn) when (ClipSync.autoMethod(this)) {
            "helper" -> if (!ClipSync.helperRunning()) list += Issue(
                if (HelperStarter.granted()) "Clipboard helper stopped. EarHop is starting it again." else "Clipboard helper is not running, so copies here are not sent by themselves.",
                orange, if (HelperStarter.granted()) null else "Set up") { showPage("Clipboard settings") }
            "accessibility" -> if (ClipAccessibilityService.state(this) != "on") list += Issue(
                "The accessibility service is not running, so copies here are not sent by themselves.", orange, "Turn on") { openAccessibility() }
            "root" -> if (!prefs.getBoolean("rootGranted", false)) list += Issue("Root is not granted, so copies here are not sent by themselves.", orange, "Grant root") { askRoot { } }
            "keyboard" -> if (!ClipSync.keyboardDefault(this)) list += Issue(
                "EarHop Keyboard is not your default keyboard, so copies here are not sent by themselves.", orange, "Set up") { showPage("Clipboard settings") }
        }
        return list
    }

    private fun refreshHealth(run: Boolean) {
        val list = issues(run)
        val sig = list.joinToString("|") { it.text + it.action }
        if (sig == healthSig) return
        healthSig = sig
        healthBox.removeAllViews()
        healthBox.visibility = if (list.isEmpty()) View.GONE else View.VISIBLE
        list.forEachIndexed { i, it ->
            if (i > 0) divider(healthBox)
            val r = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
            r.addView(status(it.text, it.color), LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { rightMargin = dp(10) })
            if (it.action != null && it.act != null) r.addView(button(it.action, false) { it.act.invoke() }.apply {
                minHeight = dp(38); minimumHeight = dp(38); setPadding(dp(12), dp(4), dp(12), dp(4)); textSize = 14f
            })
            healthBox.addView(r)
        }
    }

    /** One line for a device: its state word and colour. */
    private fun deviceState(name: String, run: Boolean): Pair<String, Int> {
        val self = prefs.getString("name", "phone") ?: "phone"
        val now = System.currentTimeMillis()
        if (name == self) return when {
            !run -> "Stopped" to subC
            EhState.owner -> "Has earbuds" to green
            EhState.playing -> "Playing" to green
            else -> "This device" to subC
        }
        val p = EhState.peers[name]?.takeIf { now - it.seenAt < 15000 } ?: return "Not seen" to subC
        return when {
            p.call -> "On a call" to orange
            p.owner -> "Has earbuds" to green
            p.playing -> "Playing" to green
            else -> "Online" to green
        }
    }

    /** A device map that opens a device on tap, or takes or releases the earbuds when this device is tapped. */
    private fun mapView() = DeviceMapView(this, g.controls(accent), accent) { name, self ->
        if (self) quick(!EhState.owner) else showDevice(name)
    }

    /** Turns one link (0 Bluetooth LE, 1 Wi-Fi) on or off in [key]. The last link on stays on: returns false then. */
    private fun toggleLink(key: String, cur: String, i: Int): Boolean {
        var ble = cur != "wifi"; var wifi = cur != "ble"
        if (i == 0) ble = !ble else wifi = !wifi
        if (!ble && !wifi) { Toast.makeText(this, "One link must stay on.", Toast.LENGTH_SHORT).show(); return false }
        prefs.edit().putString(key, if (ble && wifi) "both" else if (ble) "ble" else "wifi").apply()
        refresh()
        return true
    }

    private fun refreshPictures(run: Boolean) {
        val self = prefs.getString("name", "phone") ?: "phone"
        val now = System.currentTimeMillis()
        val heard = if (artworkHome) DeviceBook.all(this) else DeviceBook.all(this).filter { n -> EhState.peers[n]?.let { now - it.seenAt < 600_000 } == true }
        val others = heard.ifEmpty { listOf("mac", "phone", "tab").filter { it != self } }.map { n ->
            val p = EhState.peers[n]?.takeIf { now - it.seenAt < 15_000 }
            MapNode(n, if (artworkHome) when (n) { "tab" -> "Tab"; "pc" -> "PC"; else -> pretty(n) } else pretty(n), DeviceBook.kind(this, n).icon, p != null, p?.owner == true, p?.via == "ble")
        }
        val me = MapNode(self, pretty(self), DeviceBook.selfKind(this).icon, run, run && EhState.owner, false)
        homeMap.set(if (artworkHome) me.copy(title = localTitle) else me, others)
        devMap?.set(me, others)
        val fresh = EhState.peers.values.filter { now - it.seenAt < 10_000 }
        // A device counts on a link when it was heard over it lately: Bluetooth LE by its advertisement, Wi-Fi by a
        // current address (the last copy's link alone hid the other link, as "both" delivers over each).
        val bleN = fresh.count { it.via == "ble" || EhState.bleDevices.containsKey(it.name) }
        val wifiN = fresh.count { it.via != "ble" || EhState.wifiHostsOf(it.name).isNotEmpty() }
        fun lanes(mode: String) = listOf(
            Lane("Bluetooth LE", R.drawable.ic_link_ble, mode != "wifi", bleN > 0, if (bleN > 0) "$bleN heard" else "Nobody heard"),
            Lane("Wi-Fi", R.drawable.ic_link_wifi, mode != "ble", wifiN > 0, if (wifiN > 0) "$wifiN heard" else "Nobody heard"))
        linkLanes?.set(lanes(prefs.getString("transport", "both") ?: "both"))
        clipLanes?.set(lanes(ClipSync.method(this)))
    }

    private fun refreshStrip(run: Boolean) {
        refreshPictures(run)
        // This device first, then every other device heard in the last 10 minutes (or mac, phone and tab before any).
        val self = prefs.getString("name", "phone") ?: "phone"
        val now = System.currentTimeMillis()
        val heard = DeviceBook.all(this).filter { n -> EhState.peers[n]?.let { now - it.seenAt < 600_000 } == true }
        val names = listOf(self) + heard.ifEmpty { listOf("mac", "phone", "tab").filter { it != self } }
        val states = names.map { deviceState(it, run) }
        val sig = names.joinToString() + states.joinToString { it.first }
        if (sig == stripSig) return
        stripSig = sig
        stripBox.removeAllViews()
        val share = names.size <= 3
        names.forEachIndexed { i, n ->
            val (st, color) = states[i]
            val cell = SpringCard(this, dp(16).toFloat(), 0.94f).apply {
                orientation = LinearLayout.VERTICAL
                background = round(chipC, 16)
                setPadding(dp(12), dp(10), dp(10), dp(10))
                setOnClickListener { tap(this); if (n == self) showPage("Devices") else showDevice(n) }
                contentDescription = "${pretty(n)}: $st"
            }
            val head = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
            head.addView(ImageView(this).apply {
                setImageResource(if (n == self) DeviceBook.selfKind(this@MainActivity).icon else DeviceBook.kind(this@MainActivity, n).icon)
                setColorFilter(textC)
            }, LinearLayout.LayoutParams(dp(18), dp(18)).apply { rightMargin = dp(6) })
            head.addView(text(pretty(n), 15f, textC, true).apply { maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.END })
            cell.addView(head)
            cell.addView(status(st, color, 12.5f).apply { setPadding(0, dp(4), 0, 0); maxLines = 1 })
            val lpCell = if (share) LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                         else LinearLayout.LayoutParams(dp(128), ViewGroup.LayoutParams.WRAP_CONTENT)
            stripBox.addView(cell, lpCell.apply { if (i > 0) leftMargin = dp(8) })
        }
    }

    /** Every other device known here, as many as there are, in priority order. Tap one for its details. */
    private fun refreshPeers(run: Boolean) {
        val now = System.currentTimeMillis()
        val names = DeviceBook.all(this)
        val rows = names.map { n ->
            val p = EhState.peers[n]?.takeIf { now - it.seenAt < 15000 }
            val kind = DeviceBook.kind(this, n).title
            val what = when {
                p == null -> EhState.peers[n]?.let { "last heard ${ago(now - it.seenAt)}" } ?: "not heard yet"
                p.call -> "on a call"
                p.owner -> "has the earbuds"
                p.playing -> "playing"
                else -> "online"
            } + (if (p != null) (if (p.via == "ble") " over Bluetooth" else " over Wi-Fi") else "") +
                (if (n in ClipSync.excluded(this)) ", no clips" else "")
            Triple(n, "$kind · $what", p != null)
        }
        val sig = "$run" + rows.joinToString()
        if (sig == peersSig) return
        peersSig = sig
        peersBox.removeAllViews()
        if (rows.isEmpty()) peersBox.addView(status("No other device yet. Pair one with the QR code above.", subC))
        rows.forEachIndexed { idx, (name, line, live) ->
            if (idx > 0) divider(peersBox)
            val r = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(0, dp(6), 0, dp(6))
                isClickable = true
                setOnClickListener { tap(this); showDevice(name) }
                contentDescription = "${pretty(name)}, $line. Opens its settings."
            }
            r.addView(ImageView(this).apply {
                setImageResource(DeviceBook.kind(this@MainActivity, name).icon)
                setColorFilter(if (live) textC else subC)
                // State on the outline: green ring while the device is heard, none when it is away.
                background = GradientDrawable().apply {
                    shape = GradientDrawable.OVAL; setColor(chipC)
                    if (live) setStroke(dp(2), green)
                }
                setPadding(dp(9), dp(9), dp(9), dp(9))
            }, LinearLayout.LayoutParams(dp(42), dp(42)).apply { rightMargin = dp(12) })
            val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            col.addView(text(pretty(name), 16f, textC, true))
            col.addView(text(line, 13f, subC).apply { setPadding(0, dp(2), 0, 0) })
            r.addView(col, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            r.addView(text("›", 22f, subC))
            peersBox.addView(r)
        }
    }

    private fun ago(ms: Long): String {
        val s = ms / 1000
        return when { s < 60 -> "$s s ago"; s < 3600 -> "${s / 60} min ago"; s < 86400 -> "${s / 3600} h ago"; else -> "${s / 86400} days ago" }
    }

    /** One device: its type, clips and files, priority and Forget, in an app-style panel. */
    private fun showDevice(name: String) {
        val now = System.currentTimeMillis()
        val p = EhState.peers[name]
        val live = p != null && now - p.seenAt < 15000
        val kind = DeviceBook.kind(this, name)
        val state = when {
            p == null -> "not heard yet"
            !live -> "last heard ${ago(now - p.seenAt)}"
            p.call -> "on a call"
            p.owner -> "has the earbuds"
            p.playing -> "playing"
            else -> "online over ${if (p.via == "ble") "Bluetooth" else "Wi-Fi"}"
        }
        sheet(pretty(name)) { body, close ->
            // Who it is: the icon (green ring while heard), its kind and its state.
            val head = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
            head.addView(ImageView(this).apply {
                setImageResource(kind.icon); setColorFilter(textC)
                background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(chipC); if (live) setStroke(dp(2), green) }
                setPadding(dp(13), dp(13), dp(13), dp(13))
            }, LinearLayout.LayoutParams(dp(54), dp(54)).apply { rightMargin = dp(14) })
            val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            col.addView(text(kind.title, 16f, textC))
            col.addView(text(state.replaceFirstChar { it.uppercase() }, 13f, subC).apply { setPadding(0, dp(2), 0, 0) })
            head.addView(col)
            body.addView(head)

            body.addView(text("Type", 13f, subC).apply { setPadding(dp(2), dp(18), 0, 0) })
            val auto = DeviceBook.override(this, name) == null
            sheetRow(body, kind.icon, kind.title, if (auto) "Automatic" else "Chosen by you", "›") { close(); pickKind(name) }

            divider(body)
            switchRow(body, "Send clipboard and files", "Copies and files from this device go to ${pretty(name)}",
                { name !in ClipSync.excluded(this) }, track = false) { on ->
                val ex = ClipSync.excluded(this).toMutableSet()
                if (on) ex.remove(name) else ex.add(name)
                prefs.edit().putStringSet("clipExclude", ex).apply()
                peersSig = ""
            }
            divider(body)

            val order = RuleStore.priority(this).toMutableList().also { if (name !in it) it.add(name) }
            val pos = order.indexOf(name)
            body.addView(text("Priority: when two devices start playing together, the higher one gets the earbuds.", 12.5f, subC)
                .apply { setPadding(dp(2), dp(10), 0, 0) })
            val up = button("Move up", false) {
                java.util.Collections.swap(order, pos, pos - 1); RuleStore.setPriority(this, order); peersSig = ""; stripSig = ""; close()
            }.apply { isEnabled = pos > 0; alpha = if (pos > 0) 1f else 0.4f }
            val down = button("Move down", false) {
                java.util.Collections.swap(order, pos, pos + 1); RuleStore.setPriority(this, order); peersSig = ""; stripSig = ""; close()
            }.apply { isEnabled = pos < order.size - 1; alpha = if (pos < order.size - 1) 1f else 0.4f }
            buttons(body, up, down, top = 10)

            val bottom = mutableListOf<Button>()
            if (name !in setOf("mac", "phone", "tab")) bottom += button("Forget", false) {
                DeviceBook.forget(this, name); peersSig = ""; stripSig = ""; close()
                Toast.makeText(this, "${pretty(name)} forgotten. It comes back if it is heard again.", Toast.LENGTH_LONG).show()
            }.apply { setTextColor(red) }
            bottom += button("Done", true) { close() }
            buttons(body, *bottom.toTypedArray(), top = 18)
        }
    }

    /** The type of a device: automatic (what it said, or a guess) or one picked here. */
    private fun pickKind(name: String) {
        val guess = DeviceBook.announced(this, name)
        val chosen = DeviceBook.override(this, name)
        sheet("Type of ${pretty(name)}", "Sets its icon and name on this device only.") { body, close ->
            sheetRow(body, (guess ?: DeviceKind.guess(name)).icon, "Automatic",
                if (guess != null) "${guess.title}, as it says" else "${DeviceKind.guess(name).title}, guessed from its name",
                if (chosen == null) "✓" else null, selected = chosen == null) {
                DeviceBook.setOverride(this, name, null); peersSig = ""; stripSig = ""; close(); showDevice(name)
            }
            for (k in DeviceKind.values()) {
                sheetRow(body, k.icon, k.title, null, if (chosen == k) "✓" else null, selected = chosen == k) {
                    DeviceBook.setOverride(this, name, k); peersSig = ""; stripSig = ""; close(); showDevice(name)
                }
            }
            buttons(body, button("Cancel", false) { close(); showDevice(name) }, top = 14)
        }
    }

    // ---------- Buds: battery ----------

    private fun refreshBattery() {
        val isBuds = Earbuds.isBuds(this)
        val model = heroBuds.model
        val l = model.left.battery
        val r = model.right.battery
        val cs = model.case
        val wl = if (model.left.charging) "Charging" else ""
        val wr = if (model.right.charging) "Charging" else ""
        val wc = when {
            model.caseCharging -> "Charging"
            !isBuds && cs >= 0 -> if (EhState.airPodsCase?.exact == false) "Bluetooth estimate" else "Last reported"
            else -> ""
        }
        val source = EhState.batDev?.takeIf { isBuds && (l >= 0 || r >= 0 || cs >= 0) }
            ?.let { "Last reported by ${pretty(it)}" }
        val provenance = when {
            isBuds && cs >= 0 && !EhState.budsCaseLive && source != null -> "$source. Case uses its last known level."
            isBuds && cs >= 0 && !EhState.budsCaseLive -> "Case last reported"
            else -> source
        }
        val now = System.currentTimeMillis()
        val holder = EhState.holder("airpods", now)?.takeIf { it.prof == "airpods" }
        val route = airPodsRoute(now)
        val routeOwner = if (EhState.airPodsOwner) "This device" else holder?.name?.let(::pretty)
        val routeLine = when (route) {
            "stereo" -> "$routeOwner · Stereo verified"
            "media" -> "$routeOwner · Media route selected"
            "call" -> "$routeOwner · Call audio verified"
            else -> routeOwner?.let { "$it · Audio route unverified" } ?: "No AirPods audio route"
        }
        val modeLine = if (!EhState.airPodsOwner) EhState.remoteAirPodsMode(now)?.let { "${it.second} · Last reported by ${pretty(it.first)}" }
            else EhState.aacpClient?.noise()?.let(AacpProtocol::modeLabel)
        val reportLines = if (isBuds) emptyList() else buildList {
            val (left, right) = EhState.airPodsBattery(now)
            val format = java.text.DateFormat.getDateTimeInstance(java.text.DateFormat.SHORT, java.text.DateFormat.SHORT)
            for ((part, reading) in listOf("Left" to left, "Right" to right)) {
                if (reading == null || reading.level < 0) continue
                val detail = when {
                    reading.estimated -> "Bluetooth estimate"
                    reading.peer != null -> "Last reported by ${pretty(reading.peer)}"
                    else -> "Reported by AirPods"
                }
                val time = reading.at?.let { format.format(java.util.Date(it)) } ?: "Report time unavailable"
                add("$part battery · $detail · $time")
            }
            EhState.airPodsCase?.takeIf { cs >= 0 && it.level == cs }?.let {
                add("Case battery · Last seen ${format.format(java.util.Date(it.measuredAt))}")
            }
        }
        val airPodsStatus = if (isBuds) emptyList() else listOfNotNull(routeLine, modeLine)
        val estimateLines = if (isBuds || !prefs.getBoolean("airPodsBatteryEstimates", false)) emptyList()
            else EhState.airPodsBatteryEstimates.mapIndexedNotNull { index, estimate ->
                val result = estimate ?: return@mapIndexedNotNull null
                val part = listOf("Left", "Right", "Case")[index]
                val hours = result.minutes / 60
                val minutes = result.minutes % 60
                val duration = if (hours == 0) "${minutes}m" else if (minutes == 0) "${hours}h" else "${hours}h ${minutes}m"
                val detail = if (result.charging) "to charge target" else "of listening left"
                "$part · About $duration $detail"
            }.ifEmpty { listOf("Battery estimates need more listening or charging data.") }
        val sig = listOf(l, r, cs, wl, wr, wc, provenance, airPodsStatus, reportLines, estimateLines).joinToString("/")
        if (sig == batterySig) return
        batterySig = sig
        batteryBox.removeAllViews()
        airPodsStatus.forEach { batteryBox.addView(text(it, 13f, subC).apply { setPadding(0, 0, 0, dp(8)) }) }
        if (l < 0 && r < 0 && cs < 0) {
            batteryBox.addView(status(if (Earbuds.isBuds(this)) "Shown while the Galaxy Buds are connected to this device." else "Shown while the AirPods are connected to an EarHop device.", subC, 13f))
            return
        }
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        for ((name, v, where) in listOf(Triple("Left", l, wl), Triple("Right", r, wr), Triple("Case", cs, wc))) {
            val t = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL; gravity = Gravity.CENTER
                background = round(chipC, 22); setPadding(dp(10), dp(16), dp(10), dp(12))
                contentDescription = "$name ${if (v >= 0) "$v percent" else "unknown"} $where"
            }
            t.addView(DotText(this, dp(26), if (v in 0..20) red else textC).apply { text = if (v >= 0) "$v%" else "-" },
                LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT))
            // The level as a dotted bar under the number.
            t.addView(DotBar(this, if (v in 0..20) red else textC, sepC).apply { fraction = if (v > 0) v / 100f else 0f },
                LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(10); bottomMargin = dp(6) })
            t.addView(text(if (where.isEmpty()) name else "$name · $where", 12f, subC).apply { gravity = Gravity.CENTER })
            row.addView(t, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { if (name != "Left") leftMargin = dp(10) })
        }
        batteryBox.addView(row)
        reportLines.forEach { batteryBox.addView(text(it, 12f, subC).apply { setPadding(dp(2), dp(6), 0, 0) }) }
        estimateLines.forEach { batteryBox.addView(text(it, 12f, subC).apply { setPadding(dp(2), dp(6), 0, 0) }) }
        if (provenance != null) batteryBox.addView(text(provenance, 12f, subC).apply { setPadding(dp(2), dp(8), 0, 0) })
    }

    // ---------- clipboard ----------

    private fun refreshTransfers() {
        FileShare.initialize(this)
        val rows = FileShare.deliveries()
        if (rows == shownTransfers) return
        val (history, active) = rows.partition { it.state.inHistory }
        val retainedIds = rows.mapTo(HashSet()) { it.id }
        val views = transferViews.iterator()
        while (views.hasNext()) {
            val (id, view) = views.next()
            if (id in retainedIds) continue
            (view.body.parent as? ViewGroup)?.removeView(view.body)
            views.remove()
        }
        val sent = rows.count { it.state == FileState.SENT }
        val received = rows.count { it.state == FileState.RECEIVED }
        val inProgress = active.count { it.state != FileState.FAILED }
        val failed = active.size - inProgress
        transferCount.text = when {
            inProgress > 0 -> "$inProgress in progress"
            failed > 0 -> "$failed need attention"
            else -> "No active transfers"
        }
        transferCount.contentDescription = "${transferCount.text}, $sent sent, $received received"
        transferCount.accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        transferEmpty.visibility = if (rows.isEmpty()) View.VISIBLE else View.GONE
        activeTransfers.visibility = if (active.isEmpty()) View.GONE else View.VISIBLE
        transferHistory.visibility = if (history.isEmpty()) View.GONE else View.VISIBLE

        for ((group, entries) in listOf(activeTransfers to active, transferHistory to history.asReversed())) {
            entries.forEachIndexed { index, file ->
                val row = transferViews.getOrPut(file.id) { makeTransferRow(file) }
                val slot = index + if (group == transferHistory) 2 else 1 // anchor, then the history header
                if (row.body.parent != group || group.indexOfChild(row.body) != slot) {
                    val fresh = row.body.parent == null
                    (row.body.parent as? ViewGroup)?.removeView(row.body)
                    group.addView(row.body, slot, lp(if (group === transferHistory || index > 0) 8 else 0))
                    if (fresh && shownTransfers != null && animateUi && group.isShown) {
                        row.body.alpha = 0f
                        row.body.translationY = dp(8).toFloat()
                        row.body.animate().alpha(1f).translationY(0f).setDuration(180)
                            .setInterpolator(android.view.animation.DecelerateInterpolator()).start()
                    }
                }

                row.title.text = file.name
                row.title.contentDescription = file.name
                val size = if (file.size < 0) "Unknown size" else android.text.format.Formatter.formatShortFileSize(this, file.size)
                val status = if (file.state == FileState.FAILED && !file.incoming && !file.canRetry)
                    "Failed · share again to retry" else file.state.label
                val peer = "${if (file.incoming) "From" else "To"} ${pretty(file.peer)}"
                row.details.text = "$status · $peer · $size"
                val resend = file.state == FileState.FAILED && file.canRetry
                val open = file.canOpen
                if (open && row.image.tag != file.location) FileShare.thumbnail(row.image,file.location!!,file.name)
                if (open) row.body.setOnClickListener { FileShare.openReceived(this,file.id) }
                row.action.visibility = if (open || !file.incoming && (file.state.canCancel || resend)) View.VISIBLE else View.GONE
                row.action.text = when {
                    open -> "Open"
                    resend -> "Retry"
                    else -> "Cancel"
                }
                row.discard.visibility = if (!file.incoming && file.state == FileState.FAILED) View.VISIBLE else View.GONE
                row.action.contentDescription = "${row.action.text} ${file.name} $peer"
                val percent = file.percent
                row.meter.visibility = if (file.state.showsProgress && percent != null) View.VISIBLE else View.GONE
                if (percent != null) {
                    row.bar.contentDescription = "$status ${file.name}"
                    if (row.bar.progress != percent) row.bar.setProgress(percent, animateUi && row.meter.isShown)
                    row.percent.text = "$percent%"
                }
            }
        }
        shownTransfers = rows
        blurSoon()
    }

    private fun makeTransferRow(file: FileDelivery): TransferRow {
        val body = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = g.surface(18, tint = chipC)
            setPadding(dp(12), dp(9), dp(12), dp(9))
        }
        val header = LinearLayout(this).apply { gravity = Gravity.CENTER_VERTICAL }
        val labels = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        val title = text(file.name, 14.5f, textC, true).apply {
            setSingleLine()
            ellipsize = android.text.TextUtils.TruncateAt.MIDDLE
            contentDescription = file.name
        }
        labels.addView(title)
        val details = text("", 12.5f, subC)
        labels.addView(details, lp(3))
        header.addView(labels, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        val action = button("", false) {
            val current = FileShare.deliveries().firstOrNull { it.id == file.id }
            when (current?.state) {
                FileState.RECEIVED, FileState.SENT -> FileShare.openReceived(this, file.id)
                FileState.FAILED -> FileShare.retry(this, file.id)
                else -> FileShare.cancel(file.id)
            }
            refreshTransfers()
        }.apply { textSize = 13f }
        header.addView(action, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp(48)).apply { marginStart = dp(8) })
        body.addView(header)
        val discard = button("Discard", false) {
            FileShare.discard(file.id)
            refreshTransfers()
        }.apply {
            textSize = 13f
            contentDescription = "Discard failed transfer of ${file.name}"
        }
        body.addView(discard, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp(48)).apply { gravity = Gravity.END })

        val meter = LinearLayout(this).apply { gravity = Gravity.CENTER_VERTICAL }
        val bar = android.widget.ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            progressDrawable = android.graphics.drawable.LayerDrawable(arrayOf(g.track(),
                android.graphics.drawable.ScaleDrawable(round(accent, 50), Gravity.START, 1f, -1f))).apply {
                setId(0, android.R.id.background)
                setId(1, android.R.id.progress)
            }
        }
        val percent = text("", 12f, subC).apply {
            typeface = medium
            gravity = Gravity.END
        }
        meter.addView(bar, LinearLayout.LayoutParams(0, dp(9), 1f))
        meter.addView(percent, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            .apply { marginStart = dp(9) })
        body.addView(meter, lp(6))
        val image = ImageView(this).apply {
            visibility = View.GONE
            scaleType = ImageView.ScaleType.CENTER_CROP
            background = round(chipC,10)
            clipToOutline = true
        }
        header.addView(image,0,LinearLayout.LayoutParams(dp(46),dp(46)).apply { marginEnd = dp(10) })
        return TransferRow(body, image, title, details, action, discard, meter, bar, percent)
    }

    private val clipMethods = listOf("ble" to "Bluetooth", "both" to "Both", "wifi" to "Wi-Fi")

    private fun clipMethodWords(m: String) = when (m) {
        "ble" -> "Text over Bluetooth LE only, works without Wi-Fi within about a room. Large images require Wi-Fi."
        "wifi" -> "Everything over Wi-Fi. The devices must be on the same network."
        else -> "Text prefers Bluetooth LE and falls back to Wi-Fi. Images prefer Wi-Fi."
    }

    private fun setClipSync(on: Boolean) {
        prefs.edit().putBoolean("clipSync", on).apply()
        if (!on) ClipSync.stopRootWatch() else if (EhState.running) ClipSync.tryStartAuto(applicationContext)
        refresh()
    }

    /** Opens a page in another app, false when it does not exist on this phone. */
    private fun tryOpen(i: Intent): Boolean = try { startActivity(i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)); true } catch (e: Exception) { false }

    private fun askBattery(pkg: String = packageName) {
        if (pkg == packageName && tryOpen(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$pkg")))) return
        if (!tryOpen(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$pkg")))) openAppSettings()
    }

    /** The phone maker's auto-start list (Vivo, Samsung), else the app's own settings page. */
    private fun openAutostart(pkg: String = packageName) {
        val pages = listOf(
            "com.vivo.permissionmanager" to "com.vivo.permissionmanager.activity.BgStartUpManagerActivity",
            "com.iqoo.secure" to "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager",
            "com.iqoo.secure" to "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity",
            "com.samsung.android.lool" to "com.samsung.android.sm.ui.battery.BatteryActivity",
        )
        for ((p, c) in pages) if (tryOpen(Intent().setComponent(android.content.ComponentName(p, c)))) {
            Toast.makeText(this, "Turn on ${if (pkg == packageName) "EarHop" else "Shizuku"} in this list", Toast.LENGTH_LONG).show()
            return
        }
        tryOpen(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$pkg")))
    }

    /**
     * Opens Accessibility settings scrolled to EarHop clipboard send, with its row highlighted where Settings supports it.
     * (Its own page cannot be opened directly: that needs OPEN_ACCESSIBILITY_DETAILS_SETTINGS, a system-only permission.)
     */
    private fun openAccessibility() {
        val comp = android.content.ComponentName(this, ClipAccessibilityService::class.java).flattenToString()
        val i = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
            .putExtra(":settings:fragment_args_key", comp)
            .putExtra(":settings:show_fragment_args", Bundle().apply { putString(":settings:fragment_args_key", comp) })
        if (!tryOpen(i)) { Toast.makeText(this, "Could not open Accessibility settings", Toast.LENGTH_SHORT).show(); return }
        Toast.makeText(this, if (ClipAccessibilityService.switchedOn(this)) "Tap EarHop clipboard send to change it"
            else "Tap EarHop clipboard send (under Installed apps) and turn it on", Toast.LENGTH_LONG).show()
    }

    /** Updates the accessibility status the moment the setting changes, not only on the next refresh. */
    private val a11yObserver = object : android.database.ContentObserver(handler) {
        override fun onChange(selfChange: Boolean) {
            clipSetupSig = ""; healthSig = ""
            refresh()
            // Android starts or stops the service a moment after the setting changes.
            handler.postDelayed({ clipSetupSig = ""; refresh() }, 700)
        }
    }

    /** Asks the root manager once; on success root is remembered for switching and the clipboard. */
    private fun askRoot(done: (Boolean) -> Unit) {
        if (!RootShell.hasSu()) { done(false); return }
        Toast.makeText(this, "Asking for root... allow it in your root manager", Toast.LENGTH_LONG).show()
        Thread {
            val ok = RootShell.check()
            if (ok) prefs.edit().putBoolean("rootGranted", true).putBoolean("useRoot", true).apply()
            runOnUiThread {
                if (!ok) Toast.makeText(this, "Root was not granted", Toast.LENGTH_SHORT).show()
                done(ok); clipSetupSig = ""; refresh()
            }
        }.start()
    }

    /** Copy to run on the Mac with the phone connected: starts the clipboard helper as the shell user. */
    private fun helperCommand() = "adb shell 'kill $(pidof earhop-clip) 2>/dev/null; CLASSPATH=$(pm path $packageName | cut -d: -f2) " +
        "setsid nohup app_process /system/bin --nice-name=earhop-clip com.earhop.logger.ClipHelper >/dev/null 2>&1 </dev/null &'"

    /**
     * The setup for the chosen automatic sending method: its live state, then the steps still missing. Rebuilt only when
     * something it shows changed.
     */
    private fun keyboardPermitted() =
        packageManager.checkPermission(ClipKeyboardProvider.PERMISSION, ClipSync.KEYBOARD_PACKAGE) == PackageManager.PERMISSION_GRANTED

    private fun refreshClipSetup(run: Boolean) {
        val want = prefs.getBoolean("clipAutoRoot", true) && prefs.getBoolean("clipSync", true)
        val m = ClipSync.autoMethod(this)
        val acc = ClipAccessibilityService.state(this)
        val rootOk = prefs.getBoolean("rootGranted", false)
        val helper = ClipSync.helperRunning()
        val installed = HelperStarter.shizukuInstalled(this)
        val shizuku = HelperStarter.shizukuRunning()
        val allowed = HelperStarter.granted()
        val watching = ClipSync.rootWatching
        val kb = "${ClipSync.keyboardInstalled(this)}${ClipSync.keyboardDefault(this)}${keyboardPermitted()}"
        val sig = "$want$m$acc$rootOk$helper$installed$shizuku$allowed$run$watching${ClipSync.logOk}$kb${ClipSync.syncSensitive(this)}"
        if (sig == clipSetupSig) return
        clipSetupSig = sig
        clipSetup.removeAllViews()
        if (!prefs.getBoolean("clipSync", true)) {
            clipSetup.addView(status("Clipboard sync is off.", subC).apply { setPadding(0, dp(10), 0, 0) }); return
        }
        if (!want) {
            clipSetup.addView(status("Off. Send copies with Share clipboard, the quick settings tile or the notification.", subC).apply { setPadding(0, dp(8), 0, 0) }); return
        }
        fun head(s: String, color: Int) { clipSetup.addView(status(s, color).apply { setPadding(0, dp(12), 0, dp(2)) }) }
        fun note(s: String) { clipSetup.addView(text(s, 12.5f, subC).apply { setPadding(dp(16), dp(2), 0, 0) }) }
        fun step(done: Boolean, title: String, body: String, action: String?, act: (() -> Unit)?) {
            val r = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(0, dp(12), 0, 0) }
            r.addView(text("${if (done) "✓" else "○"}  $title", 15f, if (done) subC else textC).apply { typeface = medium })
            if (!done && body.isNotEmpty()) r.addView(text(body, 12.5f, subC).apply { setPadding(dp(22), dp(2), 0, 0) })
            if (!done && action != null && act != null) r.addView(button(action, true) { act() }, lp(8))
            clipSetup.addView(r)
        }
        when (m) {
            "keyboard" -> {
                val kbInstalled = ClipSync.keyboardInstalled(this)
                val kbDefault = ClipSync.keyboardDefault(this)
                when {
                    !kbInstalled -> head("EarHop Keyboard is not installed.", orange)
                    !kbDefault -> head("EarHop Keyboard is not your default keyboard, so copies here are not sent by themselves.", orange)
                    !keyboardPermitted() -> head("EarHop Keyboard lacks permission to send copies. Check that both apps are installed from the same release.", orange)
                    !run -> head("Start EarHop first.", subC)
                    else -> head("EarHop Keyboard is ready to send text. Use Test clipboard sync to check the Mac connection.", green)
                }
                note(if (ClipSync.syncSensitive(this))
                    "The keyboard can sync private copies, including passwords and verification codes, to your selected devices."
                else "The keyboard skips copies marked private. Copies received from EarHop stay on this device.")
                step(kbInstalled, "Install EarHop Keyboard", "A separate app (\"earhop keyboard.apk\").", null, null)
                if (kbInstalled) step(kbDefault, "Turn it on and make it the default keyboard",
                    "Turn on EarHop Keyboard in the keyboard list, then pick it as the default keyboard.", "Keyboard settings") {
                    tryOpen(Intent(android.provider.Settings.ACTION_INPUT_METHOD_SETTINGS))
                }
                if (kbInstalled && !kbDefault) clipSetup.addView(button("Choose keyboard", false) {
                    (getSystemService(INPUT_METHOD_SERVICE) as android.view.inputmethod.InputMethodManager).showInputMethodPicker()
                }, lp(8))
            }
            "root" -> {
                when {
                    !rootOk -> head("Root is not granted yet.", orange)
                    !run -> head("Starts with EarHop.", subC)
                    watching && ClipSync.watchMode == "root" -> head("Working: copies here are sent automatically (root).", green)
                    else -> head("Starting the root watch.", orange)
                }
                note("Watches Android's log as root for blocked clipboard reads, then sends the copy. No extra app needed.")
                if (!rootOk) step(false, "Grant root", "Your root manager asks once.", "Grant root") { askRoot { ok -> if (ok) ClipSync.setAutoMethod(this, "root") } }
            }
            "accessibility" -> {
                when (acc) {
                    "on" -> head("On and working: EarHop listens for copy messages.", green)
                    "listed" -> head("On in Android settings, but Android has not started it. If this stays, turn it off and on again.", orange)
                    else -> head("Off in Android settings, so copies here are not sent by themselves.", orange)
                }
                // What Android reports, so the screen can be compared with the Accessibility page.
                val sw = ClipAccessibilityService.switchedOn(this)
                clipSetup.addView(text("Android setting: ${if (sw) "On" else "Off"}    Service: ${if (acc == "on") "running" else "not running"}",
                    12.5f, if (acc == "on") subC else orange).apply { setPadding(dp(16), dp(4), 0, 0) })
                note("Notices \"Copied\" messages and Android's clipboard preview, then briefly opens EarHop to send. " +
                    "Apps that copy silently are missed. EarHop never reads the screen; it reads the clipboard only after it opens.")
                if (acc != "on") clipSetup.addView(text("In Accessibility, open EarHop clipboard send (under Installed or Downloaded apps) and turn it on. " +
                    "If it is greyed out: Settings, Apps, EarHop, the three dots, Allow restricted settings, then try again.", 12.5f, subC).apply { setPadding(dp(16), dp(8), 0, 0) })
                clipSetup.addView(button(if (acc == "on") "Accessibility settings" else "Turn on in Accessibility settings", acc != "on") { openAccessibility() }, lp(10))
            }
            else -> {
                when {
                    helper && allowed -> head("Working: the helper sends every copy. EarHop restarts it through Shizuku when needed.", green)
                    helper -> head("Working, until the phone restarts. Set up Shizuku so EarHop can restart it.", green)
                    allowed && run -> head("Not running. EarHop starts it within a minute.", orange)
                    !run -> head("Start EarHop first.", subC)
                    else -> head("Not running. Only Shizuku or a computer can start it.", orange)
                }
                note("A small helper that runs as Android's shell user, which may read the clipboard in the background. Android shows \"Shell pasted\" once per copy.")
                clipSetup.addView(button(if (helper) "Restart helper" else "Start helper now", !helper) {
                    val msg = ClipSync.watchHelper(applicationContext, manual = true)
                    Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()
                    clipSetupSig = ""; handler.postDelayed({ refresh() }, 3000)
                }, lp(10))
                step(installed, "Install Shizuku", "A free open-source app that starts helpers like this one, also after a restart.", "Get Shizuku") {
                    if (!tryOpen(Intent(Intent.ACTION_VIEW, Uri.parse("market://details?id=${HelperStarter.SHIZUKU_PACKAGE}"))))
                        tryOpen(Intent(Intent.ACTION_VIEW, Uri.parse("https://play.google.com/store/apps/details?id=${HelperStarter.SHIZUKU_PACKAGE}")))
                }
                if (installed) step(shizuku, "Start Shizuku",
                    "Open Shizuku and start it with Wireless debugging (it guides you). Turn on its Start on boot option, so it starts by itself after a restart.",
                    "Open Shizuku") { packageManager.getLaunchIntentForPackage(HelperStarter.SHIZUKU_PACKAGE)?.let { tryOpen(it) } }
                if (shizuku) step(allowed, "Allow EarHop in Shizuku", "Shizuku asks once.", "Allow") {
                    HelperStarter.requestPermission { ok ->
                        runOnUiThread {
                            if (ok) Toast.makeText(this, ClipSync.watchHelper(applicationContext, manual = true), Toast.LENGTH_SHORT).show()
                            clipSetupSig = ""; refresh()
                        }
                    }
                }
                if (installed) step(false, "Keep Shizuku running", "No battery limits and auto-start for Shizuku too.", null, null)
                if (installed) buttons(clipSetup, button("Shizuku battery", false) { askBattery(HelperStarter.SHIZUKU_PACKAGE) },
                    button("Shizuku auto-start", false) { openAutostart(HelperStarter.SHIZUKU_PACKAGE) }, top = 8)
                // The computer route is for people who use adb; closed unless opened.
                clipSetup.addView(text("Set up from a computer  ${if (macHelpOpen) "−" else "+"}", 15f, textC).apply {
                    typeface = medium; setPadding(0, dp(18), 0, dp(4))
                    setOnClickListener { tap(this); macHelpOpen = !macHelpOpen; clipSetupSig = ""; refresh() }
                })
                if (macHelpOpen) {
                    clipSetup.addView(text("With this phone connected over USB debugging, run tools/phone_clip.sh, or this command:", 12.5f, subC).apply { setPadding(0, 0, 0, dp(6)) })
                    clipSetup.addView(codeBox(helperCommand()))
                    clipSetup.addView(button("Copy the command", false) { copy("EarHop command", helperCommand()) }, lp(8))
                }
            }
        }
    }

    /** The Status card: rebuilt only when a row changes (ages are coarse, so the page still settles). */
    private fun refreshStatusCard(run: Boolean) {
        if (!statusBox.isShown && statusSig.isNotEmpty()) return
        val rows = if (run) EhState.statusRows() else listOf(StatusRow("EarHop", false, "Stopped"))
        val sig = rows.joinToString("|") { "${it.title}${it.ok}${it.detail}" }
        if (sig == statusSig) return
        statusSig = sig
        statusBox.removeAllViews()
        rows.forEachIndexed { i, r ->
            if (i > 0) divider(statusBox)
            val line = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(0, dp(6), 0, dp(6)) }
            // State on the outline only: green when working, grey when not.
            if (r.ok != null) line.addView(View(this).apply { background = g.dot(if (r.ok) g.on else g.off); contentDescription = if (r.ok) "working" else "not working" },
                LinearLayout.LayoutParams(dp(10), dp(10)).apply { rightMargin = dp(12) })
            val words = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            words.addView(text(r.title, 15f, textC))
            words.addView(text(r.detail, 12f, subC))
            line.addView(words, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            statusBox.addView(line)
        }
    }

    private fun sleepDialog() {
        if (!EhState.running) { Toast.makeText(this, "Start EarHop first", Toast.LENGTH_SHORT).show(); return }
        val on = EhState.sleepUntil > System.currentTimeMillis()
        val mins = listOf(15, 30, 45, 60, 90)
        val items = (if (on) listOf("Cancel the sleep timer") else emptyList()) + mins.map { "In $it minutes" }
        showAlert("Pause and release the earbuds") {
            setItems(items.toTypedArray()) { _, i -> if (on && i == 0) Extras.setSleep(applicationContext, 0) else Extras.setSleep(applicationContext, mins[i - if (on) 1 else 0]); refresh() }
            setNegativeButton("Close", null)
        }
    }

    /** Copy diagnostics: asks every device, waits 15 s, writes one file and opens the share sheet. */
    private fun collectDiagnostics() {
        if (diagCollecting) return
        if (!EhState.running) { Toast.makeText(this, "Start EarHop first", Toast.LENGTH_SHORT).show(); return }
        diagCollecting = true
        diagParts.clear()
        diagText.visibility = View.VISIBLE
        diagText.text = "Collecting from your devices…"
        ClipSync.onDiagnostics = { dev, text -> diagParts[dev] = text; handler.post { diagText.text = "Collecting… received from ${diagParts.keys.sorted().joinToString { pretty(it) }}" } }
        ClipSync.requestDiagnostics(applicationContext)
        handler.postDelayed({
            diagCollecting = false
            ClipSync.onDiagnostics = null
            val self = prefs.getString("name", "phone") ?: "phone"
            val sb = StringBuilder("EarHop diagnostics, ${java.util.Date()}\n\n===== $self (this device) =====\n")
            sb.append(ClipSync.diagnosticsPart(applicationContext)).append("\n")
            for ((dev, part) in diagParts.toSortedMap()) sb.append("\n===== $dev =====\n").append(part).append("\n")
            val missing = EhState.peers.keys.filter { !diagParts.containsKey(it) }.sorted()
            if (missing.isNotEmpty()) sb.append("\nNo reply from: ${missing.joinToString(", ")}\n")
            try {
                val dir = java.io.File(cacheDir, "clip").apply { mkdirs() }
                val stamp = java.text.SimpleDateFormat("yyyy-MM-dd-HHmmss", java.util.Locale.US).format(java.util.Date())
                val f = java.io.File(dir, "earhop-diagnostics-$stamp.txt").apply { writeText(sb.toString()) }
                val uri = Uri.parse("content://$packageName.clip/${f.name}")
                val got = (listOf("this device") + diagParts.keys.sorted().map { pretty(it) }).joinToString(", ")
                diagText.text = "Collected from $got" + if (missing.isEmpty()) "." else ". No reply from ${missing.joinToString { pretty(it) }}."
                startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_STREAM, uri)
                    .putExtra(Intent.EXTRA_SUBJECT, f.name).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION), "Share diagnostics"))
                EhLog.w("diag: collected diagnostics from $got")
            } catch (e: Exception) { diagText.text = "Could not write the file: ${e.message}" }
        }, 15_000)
    }

    private fun refreshRecent() {
        val q = recentSearch.text.toString().trim()
        fun match(r: ClipSync.Recent) = q.isEmpty() || (r.text ?: "").contains(q, ignoreCase = true) || r.dev.contains(q, ignoreCase = true)
        val pins = ClipSync.pinned.toList().filter(::match)
        val list = ClipSync.recent.toList().filter(::match)
        val minute = System.currentTimeMillis() / 60000
        val sig = "${ClipSync.keepRecent(this)}$minute$q" + pins.joinToString { "${it.text}" } + list.joinToString { "${it.at}${it.receipt}${ClipSync.isPinned(it)}" }
        if (sig == recentSig) return
        recentSig = sig
        recentBox.removeAllViews()
        if (pins.isNotEmpty()) {
            recentBox.addView(text("Pinned", 13f, subC).apply { setPadding(0, dp(8), 0, dp(2)) })
            pins.forEach { r -> recentRow(r) }
        }
        if (!ClipSync.keepRecent(this)) return
        if (list.isEmpty()) { recentBox.addView(status(if (q.isEmpty()) "Nothing yet." else "No clip matches.", subC, 13f).apply { setPadding(0, dp(8), 0, 0) }); return }
        if (pins.isNotEmpty()) recentBox.addView(text("Recent", 13f, subC).apply { setPadding(0, dp(12), 0, dp(2)) })
        list.forEach { r -> recentRow(r) }
        recentBox.addView(button("Clear", false) { ClipSync.recent.clear(); recentSig = ""; refresh() }, lp(12))
    }

    private fun recentRow(r: ClipSync.Recent) {
            divider(recentBox)
            val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
            val badge = text(if (r.sent) "↑" else "↓", 15f, textC, true).apply {
                gravity = Gravity.CENTER; background = round(chipC, 14)
            }
            row.addView(badge, LinearLayout.LayoutParams(dp(28), dp(28)).apply { rightMargin = dp(12) })
            val words = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            val preview = when {
                r.kind == "image" -> "Image · ${android.text.format.Formatter.formatShortFileSize(this, r.size.toLong())}"
                r.kind == "file" -> "File: ${r.text ?: ""}"
                r.kind == "link" -> "Link: ${r.text ?: ""}"
                r.text == null -> "Text"
                else -> r.text.replace(Regex("\\s+"), " ").trim().take(90)
            }
            words.addView(text(preview, 14.5f, textC).apply { maxLines = 2; ellipsize = android.text.TextUtils.TruncateAt.END })
            val ago = (System.currentTimeMillis() - r.at) / 60000
            val whenS = if (ago < 1) "just now" else if (ago < 60) "$ago min ago" else shortTime(r.at)
            val delivery = if (r.sent) r.receipt.ifEmpty { "Outgoing" } else "From ${pretty(r.dev)}"
            words.addView(text("$delivery · $whenS", 12f, subC))
            row.addView(words, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            if (r.text != null && r.kind != "image" && (r.kind != "file" || ClipSync.isPinned(r))) {
                val pin = text(if (ClipSync.isPinned(r)) "Unpin" else "Pin", 13f, textC).apply {
                    minimumWidth = dp(48); minimumHeight = dp(48); gravity = Gravity.CENTER
                    setPadding(dp(10), dp(6), dp(10), dp(6)); background = round(chipC, 12)
                    contentDescription = if (ClipSync.isPinned(r)) "Unpin, saved clips are kept after a restart" else "Pin: keep it after a restart"
                    setOnClickListener { tap(it); ClipSync.togglePin(applicationContext, r); recentSig = ""; refreshRecent() }
                }
                row.addView(pin)
            }
            if (r.kind == "file" || r.text != null) row.setOnClickListener {
                tap(it, true)
                val copied = if (r.kind == "file") ClipSync.copyBackFile(applicationContext, r)
                    else { ClipSync.copyBack(applicationContext, requireNotNull(r.text)); true }
                Toast.makeText(this, if (copied) "Copied" else "File is no longer available", Toast.LENGTH_SHORT).show()
            }
            recentBox.addView(row)
    }

    // ---------- Galaxy Buds controls ----------

    /**
     * Noise control (three round buttons) and the equalizer, as live controls that
     * update in place (never rebuilt), so they animate between states.
     */
    inner class SoundPanel(box: LinearLayout, compact: Boolean = false) {
        private val colors = g.controls(accent)
        val status = text("", 13f, subC).apply { visibility = View.GONE; setPadding(0, 0, 0, dp(12)) }
        val noise = NoiseSelector(this@MainActivity, resources.displayMetrics.density, colors, glass = g, confirmedOnly = true) { m -> EhState.budsClient?.setNoise(m); budsSig = "" }
        val eq = EqButtons(this@MainActivity, resources.displayMetrics.density, colors) { i ->
            EhState.budsClient?.setEq(BudsProtocol.EQ_PRESETS[i]); budsSig = ""
        }
        private val noiseLabel = text("Noise control", 13f, subC).apply { setPadding(0, dp(2), 0, dp(6)) }
        private val eqLabel = text("Equalizer", 13f, subC).apply { setPadding(0, dp(if (compact) 12 else 16), 0, dp(8)) }

        init {
            box.addView(status)
            box.addView(noiseLabel)
            box.addView(noise)
            box.addView(eqLabel)
            box.addView(eq)
        }

        fun update(c: BudsClient?, sn: BudsProtocol.State?) {
            val live = c != null && sn != null
            status.visibility = if (live) View.GONE else View.VISIBLE
            status.text = if (EhState.owner) "Waiting for the Galaxy Buds control connection."
                else "Connect your Galaxy Buds here to change their sound."
            noise.enabledChoice = live && sn?.noise != "unknown"
            eq.enabledChoice = live && sn?.eq != "unknown"
            noise.visibility = if (noise.enabledChoice) View.VISIBLE else View.GONE
            eq.visibility = if (eq.enabledChoice) View.VISIBLE else View.GONE
            if (c?.settingPending == true) {
                noise.enabledChoice = false
                eq.enabledChoice = false
            }
            noiseLabel.visibility = noise.visibility
            eqLabel.visibility = eq.visibility
            if (live && sn?.noise == "unknown") {
                status.text = "Waiting for the Buds to report their listening mode."
                status.visibility = View.VISIBLE
            }
            c?.settingMessage?.let {
                status.text = it
                status.visibility = View.VISIBLE
            }
            if (!live) return
            noise.setMode(sn!!.noise)
            eq.setIndex(BudsProtocol.EQ_PRESETS.indexOf(sn.eq))
        }
    }

    /** The AirPods card and the Home noise selector, from what the AirPods reported over their channel. */
    private fun refreshPods() {
        val a = EhState.aacpClient?.takeIf { it.connected }
        localPodsLocatorButton?.visibility = if (EhState.airPodsOwner) View.VISIBLE else View.GONE
        val mode = a?.noise()
        for (n in listOfNotNull(podsNoise, homeNoise)) {
            n.enabledChoice = mode != null
            n.unavailableMode = if (a?.switch(AacpProtocol.ALLOW_OFF) == false) "off" else null
            n.visibility = if (mode == null) View.GONE else View.VISIBLE
            n.setMode(mode.orEmpty())
        }
        val noiseRequest = a?.noiseRequest
        val peerMode = EhState.remoteAirPodsMode()
        val note = when {
            a == null && peerMode != null -> "${peerMode.second} · Last reported by ${pretty(peerMode.first)}"
            a == null && !EhState.airPodsOwner -> "Connect your AirPods here to change their listening mode."
            a == null -> "Waiting for the AirPods control connection."
            mode == null -> "Waiting for the AirPods to report their listening mode."
            noiseRequest == null -> null
            android.os.SystemClock.elapsedRealtime() - noiseRequest.second < 2500 -> "Waiting for AirPods confirmation."
            else -> "The AirPods did not confirm the listening mode."
        }
        for (label in listOfNotNull(homeNoiseNote, podsStatus)) {
            label.text = note.orEmpty()
            label.visibility = if (note == null) View.GONE else View.VISIBLE
        }
        podsSettingsHintCard?.visibility = if (a == null) View.VISIBLE else View.GONE
        val box = podsExtras ?: return
        val s = a?.settings
        val request = a?.oneBudRequest
        val pendingOneBud = request?.takeIf { android.os.SystemClock.elapsedRealtime() - it.second < 7000 }?.first
        val oneBudTimedOut = request != null && pendingOneBud == null
        val conversation = a?.conversationRequest
        val conversationPending = conversation != null &&
            android.os.SystemClock.elapsedRealtime() - conversation.second < 7000
        val reportedLevel = s?.get(AacpProtocol.ADAPTIVE_LEVEL)?.takeIf { it in 0..100 }
        val adaptivePending = a?.pendingSetting(AacpProtocol.ADAPTIVE_LEVEL)?.let {
            android.os.SystemClock.elapsedRealtime() - it.second < 7000
        } == true
        fun advancedStatus(id: Int): String? {
            val request = a?.pendingSetting(id) ?: return null
            val timeout = if (id == AacpProtocol.ADAPTIVE_LEVEL) 7000 else 2500
            return if (android.os.SystemClock.elapsedRealtime() - request.second < timeout)
                "Waiting for AirPods confirmation." else "The AirPods did not confirm the change. Try again."
        }
        val volumeStatus = advancedStatus(AacpProtocol.PERSONAL_VOLUME)
        val adaptiveStatus = advancedStatus(AacpProtocol.ADAPTIVE_LEVEL)
        val cycleStatus = advancedStatus(AacpProtocol.CYCLE)
        fun levelDetail(level: Int) = adaptiveStatus ?: if (mode == "adaptive")
            "Noise filtering strength: $level of 100."
        else "Select Adaptive in Noise control to adjust this level."
        val visibleLevel = reportedLevel
        if (!adaptiveSliderActive && visibleLevel != null) {
            adaptiveSlider?.progress = AacpProtocol.adaptiveLevelIndex(visibleLevel)
            adaptiveLevelText?.text = levelDetail(visibleLevel)
        }
        val extraSettings = listOf(AacpProtocol.PRESS_SPEED, AacpProtocol.HOLD_DURATION, AacpProtocol.SWIPE_WAIT,
            AacpProtocol.VOLUME_SWIPE, AacpProtocol.CHIME_VOLUME, AacpProtocol.ALLOW_OFF)
        val eqClient = EhState.aacpClient?.takeIf { EhState.airPodsOwner }
        val eqStarted = eqClient?.equalizerRequest?.second ?: eqClient?.equalizerCheckAt ?: 0L
        val eqStatus = when {
            eqStarted == 0L || eqClient?.equalizerRequest == null && eqClient?.equalizer != null -> null
            android.os.SystemClock.elapsedRealtime() - eqStarted < 6000 -> "Waiting for AirPods to report their equalizer."
            else -> "The AirPods did not confirm an equalizer setting."
        }
        val sig = if (a == null) "off/$eqStatus" else listOf(
            s!![AacpProtocol.CONVERSATION], s[AacpProtocol.PERSONAL_VOLUME], s[AacpProtocol.ONE_BUD],
            reportedLevel != null, s[AacpProtocol.CYCLE], pendingOneBud, oneBudTimedOut, conversation, conversationPending,
            volumeStatus, adaptiveStatus, mode == "adaptive", cycleStatus, extraSettings.map { s[it] to advancedStatus(it) },
            a.equalizer, eqStatus
        ).joinToString("/")
        if (sig == podsSig || adaptiveSliderActive) return
        podsSig = sig
        box.removeAllViews()
        podsAdaptive?.removeAllViews()
        podsSoundOptions?.removeAllViews()
        adaptiveSlider = null
        adaptiveLevelText = null
        val soundOptions = podsSoundOptions ?: box
        (box.parent as View).visibility = if (a != null || eqStatus != null) View.VISIBLE else View.GONE
        fun toggle(id: Int, label: String, sub: String) {
            val v = a?.switch(id) ?: return
            divider(soundOptions)
            val isConversation = id == AacpProtocol.CONVERSATION
            val detail = when {
                isConversation && conversationPending -> "Waiting for AirPods confirmation."
                isConversation && conversation != null -> "The AirPods did not confirm the change. Try again."
                id == AacpProtocol.PERSONAL_VOLUME && volumeStatus != null -> volumeStatus
                podsSoundOptions == null -> sub
                else -> null
            }
            val row = switchRow(soundOptions, label, detail, { v }, track = false) {
                val sent = a.setSwitch(id, it)
                podsSig = ""
                if (!sent) Toast.makeText(this, "Couldn’t reach the AirPods.", Toast.LENGTH_SHORT).show()
                refreshPods()
            }
            if (isConversation && conversationPending) {
                row.isEnabled = false
                row.getChildAt(row.childCount - 1).isEnabled = false
            }
        }
        toggle(AacpProtocol.CONVERSATION, "Conversation Awareness", "Lowers the media and lets voices in when you start speaking.")
        toggle(AacpProtocol.PERSONAL_VOLUME, "Personalized Volume", "Adjusts the media volume to your surroundings.")
        if (eqStatus != null) box.addView(text(eqStatus, 12.5f, subC))
        if (a == null) return
        airPodsAdvancedSettings(box, a, ::advancedStatus, eqStatus)
        s!![AacpProtocol.ONE_BUD]?.let { value ->
            divider(box)
            val explanation = "Allows noise cancellation when only one AirPod is worn. Transparency is always available."
            val detail = when {
                pendingOneBud != null -> "$explanation Waiting for AirPods confirmation."
                oneBudTimedOut -> "$explanation The AirPods did not confirm the change."
                else -> explanation
            }
            val row = switchRow(box, "Allow ANC with one AirPod", detail, { value == 1 }, track = false) {
                if (!a.setSwitch(AacpProtocol.ONE_BUD, it))
                    Toast.makeText(this, "Couldn’t reach the AirPods.", Toast.LENGTH_SHORT).show()
                podsSig = ""
                refreshPods()
            }
            if (pendingOneBud != null) {
                row.isEnabled = false
                row.getChildAt(row.childCount - 1).isEnabled = false
            }
        }
        visibleLevel?.let { level ->
            val adaptiveBox = podsAdaptive ?: box
            divider(adaptiveBox)
            adaptiveBox.addView(text("Adaptive Audio level", 16f, textC).apply { setPadding(0, dp(8), 0, 0) })
            val levelText = text(levelDetail(level), 12.5f, subC)
            adaptiveLevelText = levelText
            adaptiveBox.addView(levelText)
            val slider = android.widget.SeekBar(this).apply {
                max = AacpProtocol.adaptiveLevels.lastIndex
                progress = AacpProtocol.adaptiveLevelIndex(level)
                contentDescription = "Adaptive Audio level"
                isEnabled = mode == "adaptive" && !adaptivePending
                progressTintList = android.content.res.ColorStateList.valueOf(textC)
                thumbTintList = android.content.res.ColorStateList.valueOf(textC)
                progressBackgroundTintList = android.content.res.ColorStateList.valueOf(sepC)
                setOnSeekBarChangeListener(object : android.widget.SeekBar.OnSeekBarChangeListener {
                    private var dragging = false
                    private val save = Runnable {
                        adaptiveSliderActive = false
                        if (EhState.aacpClient === a && a.connected && !a.set(AacpProtocol.ADAPTIVE_LEVEL, AacpProtocol.adaptiveLevels[progress])) {
                            Toast.makeText(this@MainActivity, "Couldn’t reach the AirPods.", Toast.LENGTH_SHORT).show()
                        }
                        refreshPods()
                    }
                    override fun onProgressChanged(b: android.widget.SeekBar?, p: Int, user: Boolean) {
                        if (!user) return
                        adaptiveSliderActive = true
                        levelText.text = "Noise filtering strength: ${AacpProtocol.adaptiveLevels[p]} of 100."
                        handler.removeCallbacks(save)
                        if (!dragging) handler.postDelayed(save, 250)
                    }
                    override fun onStartTrackingTouch(b: android.widget.SeekBar?) {
                        dragging = true
                        adaptiveSliderActive = true
                        handler.removeCallbacks(save)
                    }
                    override fun onStopTrackingTouch(b: android.widget.SeekBar?) {
                        dragging = false
                        if (AacpProtocol.adaptiveLevels[progress] != a.settings[AacpProtocol.ADAPTIVE_LEVEL]) save.run()
                        else adaptiveSliderActive = false
                    }
                })
            }
            adaptiveSlider = slider
            adaptiveBox.addView(slider, lp(6))
        }
        s[AacpProtocol.CYCLE]?.let { bits ->
            divider(box)
            box.addView(text("Press and hold cycles through", 13f, subC).apply { setPadding(0, dp(10), 0, 0) })
            cycleStatus?.let { box.addView(text(it, 12.5f, subC)) }
            val chosen = AacpProtocol.cycleModes(bits)
            val names = mapOf("off" to "Off", "anc" to "Noise Cancellation", "transparency" to "Transparency", "adaptive" to "Adaptive")
            for (m in AacpProtocol.modes.filter { it != "off" || a.switch(AacpProtocol.ALLOW_OFF) != false }) {
                switchRow(box, names.getValue(m), null, { m in chosen }, track = false) { on ->
                    val next = if (on) chosen + m else chosen - m
                    // The AirPods need at least two modes to switch between.
                    if (next.size < 2) { Toast.makeText(this, "Keep at least two modes", Toast.LENGTH_SHORT).show(); podsSig = ""; return@switchRow }
                    if (!a.set(AacpProtocol.CYCLE, AacpProtocol.cycleBits(next))) {
                        Toast.makeText(this, "Couldn’t reach the AirPods.", Toast.LENGTH_SHORT).show()
                    }
                    podsSig = ""
                    refreshPods()
                }
            }
        }
    }

    private fun airPodsAdvancedSettings(box: LinearLayout, client: AacpClient, settingStatus: (Int) -> String?, eqStatus: String?) {
        fun update(send: () -> Boolean) {
            if (EhState.aacpClient !== client || !EhState.airPodsOwner || !send()) {
                Toast.makeText(this, "Couldn’t reach the AirPods.", Toast.LENGTH_SHORT).show()
            }
            podsSig = ""
            refreshPods()
        }
        fun detail(id: Int) {
            settingStatus(id)?.let { box.addView(text(it, 12.5f, subC)) }
        }
        fun choice(id: Int, title: String, names: List<String>) {
            val value = client.settings[id]?.takeIf { it in names.indices } ?: return
            box.addView(button("$title · ${names[value]}", false) {
                sheet(title) { body, close ->
                    names.forEachIndexed { index, name ->
                        sheetRow(body, null, name, null, null, value == index) {
                            close()
                            update { client.set(id, index) }
                        }
                    }
                }
            }, lp(6))
            detail(id)
        }
        fun toggle(id: Int, title: String, sub: String, allowed: (Boolean) -> Boolean = { true }) {
            val value = client.switch(id) ?: return
            divider(box)
            switchRow(box, title, settingStatus(id) ?: sub, { value }, track = false) { on ->
                if (allowed(on)) update { client.setSwitch(id, on) }
                else { podsSig = ""; refreshPods() }
            }
        }
        val eq = client.equalizer
        val caption = when {
            eq == null -> "Equalizer · Check support"
            !eq.custom -> "Equalizer · Recommended"
            else -> "Equalizer · ${eq.low} / ${eq.mid} / ${eq.high}"
        }
        box.addView(button(caption, false) {
            val current = client.equalizer
            if (current == null) update { client.requestEqualizer() }
            else sheet("AirPods equalizer", "Adjust Low, Mid and High. EarHop waits for the AirPods to report the result.") { body, close ->
                var custom = current.custom
                val sliders = listOf("Low" to current.low, "Mid" to current.mid, "High" to current.high)
                    .map { (name, level) -> airPodsSlider(body, name, 0, level) }
                switchRow(body, "Use custom equalizer", "Turn off to use the recommended sound.", { current.custom }, track = false) {
                    custom = it
                    sliders.forEach { slider -> slider.isEnabled = it }
                }
                sliders.forEach { it.isEnabled = custom }
                body.addView(button("Reset bands to 50", false) { sliders.forEach { it.progress = 50 } }, lp(6))
                body.addView(button("Apply", true) {
                    val next = AacpProtocol.Equalizer(custom, sliders[0].progress, sliders[1].progress, sliders[2].progress)
                    close()
                    if (next != current) update { client.setEqualizer(next) }
                }, lp(6))
            }
        }.apply { isEnabled = eqStatus?.startsWith("Waiting") != true }, lp(6))

        client.settings[AacpProtocol.CHIME_VOLUME]?.takeIf { it in 15..100 }?.let { volume ->
            box.addView(button("Chime Volume · $volume%", false) {
                sheet("Chime Volume", "Adjust supported AirPods sounds from 15% to 100%.") { body, close ->
                    val slider = airPodsSlider(body, "Chime Volume", 15, volume, "%")
                    body.addView(button("Apply", true) {
                        close()
                        update { client.set(AacpProtocol.CHIME_VOLUME, slider.progress) }
                    }, lp(6))
                }
            }, lp(6))
            detail(AacpProtocol.CHIME_VOLUME)
        }
        choice(AacpProtocol.PRESS_SPEED, "Press speed", listOf("Default", "Slower", "Slowest"))
        choice(AacpProtocol.HOLD_DURATION, "Press and hold duration", listOf("Default", "Shorter", "Shortest"))
        toggle(AacpProtocol.VOLUME_SWIPE, "Volume Swipe", "Swipe on the AirPods stem to adjust volume.")
        choice(AacpProtocol.SWIPE_WAIT, "Volume Swipe wait time", listOf("Default", "Longer", "Longest"))
        toggle(AacpProtocol.ALLOW_OFF, "Allow Off mode", "Include Off in the noise control choices.") { on ->
            val cycle = client.settings[AacpProtocol.CYCLE]
            if (on || (client.noise() != "off" && (cycle == null || Integer.bitCount(cycle and 0x0e) >= 2))) true
            else {
                val message = if (client.noise() == "off") "Select another listening mode first."
                    else "Keep at least two other modes in the press-and-hold cycle."
                Toast.makeText(this, message, Toast.LENGTH_SHORT).show()
                false
            }
        }
    }

    private fun airPodsSlider(body: LinearLayout, name: String, minimum: Int, initial: Int, unit: String = ""): android.widget.SeekBar {
        val label = text("$name · $initial$unit", 13f, subC)
        body.addView(label, lp(8))
        return android.widget.SeekBar(this).apply {
            min = minimum; max = 100; progress = initial
            minimumHeight = dp(48)
            contentDescription = name
            progressTintList = android.content.res.ColorStateList.valueOf(textC)
            thumbTintList = android.content.res.ColorStateList.valueOf(textC)
            progressBackgroundTintList = android.content.res.ColorStateList.valueOf(sepC)
            setOnSeekBarChangeListener(object : android.widget.SeekBar.OnSeekBarChangeListener {
                override fun onProgressChanged(bar: android.widget.SeekBar?, value: Int, fromUser: Boolean) {
                    label.text = "$name · $value$unit"
                }
                override fun onStartTrackingTouch(bar: android.widget.SeekBar?) = Unit
                override fun onStopTrackingTouch(bar: android.widget.SeekBar?) = Unit
            })
            body.addView(this, lp())
        }
    }

    private fun showAirPodsLocator() {
        val dialog = showAlert("Find AirPods") {
            val volume = if (Build.VERSION.SDK_INT >= 33) "Media volume goes to maximum while the sound plays."
                else "The sound uses your current media volume."
            setMessage("Take both AirPods out of your ears and leave at least one outside the case. $volume")
            setNegativeButton("Close", null)
            setPositiveButton("Play sound", null)
        }
        dialog.setOnDismissListener { podsLocator?.stop(); podsLocator = null }
        val play = dialog.getButton(AlertDialog.BUTTON_POSITIVE)
        val close = dialog.getButton(AlertDialog.BUTTON_NEGATIVE)
        play.setOnClickListener {
            play.isEnabled = false
            close.text = "Stop"
            dialog.setMessage("Checking the AirPods audio route…")
            podsLocator = AirPodsLocator(this).also { locator ->
                locator.start { message, finished ->
                    runOnUiThread {
                        if (!dialog.isShowing || podsLocator !== locator) return@runOnUiThread
                        dialog.setMessage(message)
                        play.isEnabled = finished
                        if (finished) close.text = "Close"
                    }
                }
            }
        }
    }

    private fun refreshBuds() {
        if (!Earbuds.isBuds(this)) { budsCard.visibility = View.GONE; refreshPods(); return }
        val c = EhState.budsClient
        val live = c != null && c.connected
        val visible = if (live || tabletSoundColumn == null) View.VISIBLE else View.GONE
        if (budsCard.visibility != visible) budsCard.visibility = visible
        val sn = if (live) c!!.snapshot() else null
        pagePanel?.update(if (live) c else null, sn)
        homeNoise?.let { hn ->
            hn.enabledChoice = sn != null && sn.noise != "unknown"
            hn.visibility = if (hn.enabledChoice) View.VISIBLE else View.GONE
            if (sn != null) hn.setMode(sn.noise)
            if (c?.settingPending == true) hn.enabledChoice = false
            homeNoiseNote?.text = if (sn == null) "Take the Buds to this device to change it."
                else "Waiting for the Buds to report their listening mode."
            c?.settingMessage?.let { homeNoiseNote?.text = it }
            homeNoiseNote?.visibility = if (hn.enabledChoice && c?.settingMessage == null) View.GONE else View.VISIBLE
        }
        sidePanel?.update(if (live) c else null, sn)
        // The switches and Find below the sound controls: rebuilt only when they change.
        val box = budsExtras ?: return
        val sig = if (sn == null) "off" else with(sn) { "$touchOn$seamless${c!!.findActive}${c.findMessage}" } + listOf(sn?.voiceDetect, sn?.voiceSeconds, sn?.noise, sn?.ambientLevel, sn?.extraHighAmbient, sn?.oneEarNoise, sn?.holdActions, sn?.hold, sn?.edgeVolume, c?.fitActive, c?.fitMessage, EhState.call, c?.settingPending, prefs.getBoolean("ownBudsSettings", true))
        if (sig == budsSig) return
        budsSig = sig
        box.removeAllViews()
        val advanced = budsAdvanced ?: return
        advanced.removeAllViews()
        (advanced.parent as View).visibility = if (sn?.touchOn != null || sn?.seamless != null || sn?.voiceDetect != null || sn?.oneEarNoise != null || sn?.holdActions != null || sn?.edgeVolume != null || (sn?.noise == "ambient" && sn.ambientLevel != null)) View.VISIBLE else View.GONE
        if (tabletSoundColumn == null) {
            divider(box)
            switchRow(box, "Use this device’s own equalizer", "Applies this device’s equalizer when the Buds connect.",
                { prefs.getBoolean("ownBudsSettings", true) }, track = false) { prefs.edit().putBoolean("ownBudsSettings", it).apply(); budsSig = "" }
        }
        if (sn == null || c == null) return
        fun toggle(parent: LinearLayout, label: String, sub: String?, v: Boolean?, act: (Boolean) -> Unit) {
            if (v == null) return
            divider(parent)
            switchRow(parent, label, sub, { v }, track = false) {
                act(it)
                budsSig = ""
                refreshBuds()
            }.apply {
                isEnabled = !c.settingPending && !c.fitActive
                getChildAt(1).isEnabled = isEnabled
            }
        }
        if (sn.noise == "ambient" && sn.ambientLevel != null) {
            val level = sn.ambientLevel!!
            divider(advanced)
            advanced.addView(button("Ambient Sound level · ${BudsProtocol.AMBIENT_LEVELS[level]}", false) {
                sheet("Ambient Sound level") { body, close ->
                    BudsProtocol.AMBIENT_LEVELS.take(if (sn.extraHighAmbient) 4 else 3).forEachIndexed { index, name ->
                        val selected = index == level
                        sheetRow(body, null, name, null, if (selected) "✓" else null, selected) {
                            close()
                            if (!selected) c.setAmbientLevel(index)
                            budsSig = ""
                            refreshBuds()
                        }
                    }
                }
            }.apply { isEnabled = !c.settingPending }, lp(8))
        }
        toggle(advanced, "Noise controls with one earbud", "Allows noise cancellation and Ambient Sound with one Bud in.", sn.oneEarNoise) { c.setOneEarNoise(it) }
        toggle(advanced, "Voice Detect", "Turns on Ambient sound and lowers media volume when you speak.", sn.voiceDetect) { c.setVoiceDetect(it) }
        if (sn.voiceDetect == true && sn.voiceSeconds != null) {
            advanced.addView(button("Return after ${sn.voiceSeconds} seconds", false) {
                sheet("Return after silence") { body, close ->
                    for (seconds in BudsProtocol.VOICE_SECONDS) {
                        val selected = seconds == sn.voiceSeconds
                        sheetRow(body, null, "$seconds seconds", null, if (selected) "✓" else null, selected) {
                            close()
                            if (!selected) c.setVoiceDuration(seconds)
                            budsSig = ""
                            refreshBuds()
                        }
                    }
                }
            }.apply { isEnabled = !c.settingPending }, lp(8))
        }
        toggle(advanced, "Touch controls", null, sn.touchOn) { c.setTouch(it) }
        sn.holdActions?.let { pair ->
            if (sn.touchOn == true) toggle(advanced, "Touch and hold", null, sn.hold, c::setHoldEnabled)
            if (sn.touchOn == true && sn.hold) {
                for (left in listOf(true, false)) {
                    val title = if (left) "Left touch and hold" else "Right touch and hold"
                    val current = if (left) pair shr 4 else pair and 15
                    val name = BudsProtocol.HOLD_ACTIONS[current] ?: "Other action"
                    advanced.addView(button("$title · $name", false) {
                        sheet(title, "Volume assigns both Buds. Voice assistant and Spotify depend on your device.") { body, close ->
                            BudsProtocol.HOLD_ACTIONS.forEach { (action, label) ->
                                val selected = action == current
                                sheetRow(body, null, label, null, if (selected) "✓" else null, selected) {
                                    close()
                                    if (!selected) c.setHoldAction(left, action)
                                    budsSig = ""
                                    refreshBuds()
                                }
                            }
                        }
                    }.apply { isEnabled = !c.settingPending && !c.fitActive }, lp(8))
                }
            }
        }
        toggle(advanced, "Edge double-tap volume", "Double-tap the left edge to turn volume down, or the right edge to turn it up.",
            sn.edgeVolume, c::setEdgeVolume)
        toggle(advanced, "Quick connect", "Samsung’s automatic switching.", sn.seamless) { c.setSeamless(it) }
        if (sn.holdActions != null) {
            divider(box)
            box.addView(text("Ear-tip Fit Test", 15f, textC).apply { setPadding(0, dp(10), 0, 0) })
            box.addView(text(c.fitMessage.ifEmpty { "Wear both Buds and pause media to check the seal in each ear." }, 13f, subC).apply {
                accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            }, lp(4))
            box.addView(button(if (c.fitActive) "Cancel test" else "Start fit test", false) {
                if (c.fitActive) c.cancelFit() else c.startFit()
                budsSig = ""
                refreshBuds()
            }.apply { isEnabled = c.fitActive || !c.settingPending && !c.findActive && !EhState.call }, lp(8))
        }
        divider(box)
        box.addView(text("Find my Buds", 13f, subC).apply { setPadding(0, dp(10), 0, 0) })
        if (c.findActive) box.addView(button("Stop search", true) { c.findStop(); budsSig = "" }, lp(8))
        else box.addView(button("Ring the Buds", false) { c.findStart(); budsSig = "" }.apply { isEnabled = !c.fitActive }, lp(8))
        if (c.findMessage.isNotEmpty()) box.addView(text(c.findMessage, 12f, subC))
        box.addView(text("Take both Buds out of your ears and leave at least one outside the case. The sound can get loud and stops after a minute. Noise cancellation usually needs both Buds in your ears.", 11.5f, subC).apply { setPadding(0, dp(6), 0, 0) })
    }

    // ---------- onboarding ----------

    private fun refreshOnboarding() {
        if (prefs.getBoolean("onboarded", false)) { onboardCard.visibility = View.GONE; return }
        val hasSecret = !prefs.getString("secret", "").isNullOrBlank() || secretField.text.isNotBlank()
        val perms = required()
        val run = EhState.running
        val owner = EhState.owner
        val sig = "$hasSecret$perms$run$owner"
        onboardCard.visibility = View.VISIBLE
        if (sig == onboardSig) return
        onboardSig = sig
        while (onboardCard.childCount > 1) onboardCard.removeViewAt(1)
        fun step(n: Int, done: Boolean, title: String, body: String, action: String?, act: (() -> Unit)?) {
            onboardCard.addView(text("${if (done) "✓" else "$n."}  $title", 16f, if (done) subC else textC).apply { typeface = medium; setPadding(0, dp(8), 0, 0) })
            onboardCard.addView(text(body, 13f, subC))
            if (!done && action != null && act != null) onboardCard.addView(button(action, true) { act() }, lp(6))
        }
        step(1, hasSecret, "Pair with your Mac", "On the Mac open Settings, Pairing, and scan the QR code. Or paste the secret.", "Scan QR code") { scanQr(); onboardSig = "" }
        step(2, perms, "Allow permissions", "EarHop needs Nearby devices and Location to find your earbuds.", "Allow") {
            checks().firstOrNull { !it.ok }?.fix?.invoke()
        }
        step(3, owner, "Test a handoff", if (!run) "Start EarHop in Pairing, put the earbuds in, then press Take ${Earbuds.short(this)}." else "Press Take ${Earbuds.short(this)}. The earbuds should connect to this device.",
            if (run) "Take ${Earbuds.short(this)}" else "Open Pairing", if (run) ({ quick(true) }) else ({ showPage("Pairing") }))
        onboardCard.addView(button(if (hasSecret && perms && owner) "Finish" else "Skip for now", false) {
            prefs.edit().putBoolean("onboarded", true).apply(); onboardCard.visibility = View.GONE
        }, lp(12))
    }

    // ---------- switching rules ----------

    private fun fmt(min: Int) = String.format("%02d:%02d", min / 60, min % 60)

    private fun flag(box: LinearLayout, label: String, key: String, def: Boolean = false, after: () -> Unit) {
        divider(box)
        switchRow(box, label, null, { prefs.getBoolean(key, def) }, track = false) { prefs.edit().putBoolean(key, it).apply(); after() }
    }

    private fun rebuildRules() {
        val box = rulesBox
        box.removeAllViews()
        box.addView(text("Device priority: if two devices start playing together, the higher one wins. Set the order on the Devices page (tap a device).", 13f, subC))
        box.addView(button("Open Devices", false) { showPage("Devices") }, lp(8))

        divider(box)
        box.addView(text("Quiet hours (no automatic switching)", 16f, textC).apply { setPadding(0, dp(6), 0, 0) })
        box.addView(text("Drag the ends of the arc to set the hours. Tap the middle to turn them on or off.", 12.5f, subC))
        box.addView(QuietClockView(this, g.controls(accent), accent) { s, e, on ->
            prefs.edit().putInt("quietStart", s).putInt("quietEnd", e).putBoolean("quietOn", on).apply()
        }.apply { set(prefs.getInt("quietStart", 22 * 60), prefs.getInt("quietEnd", 7 * 60), prefs.getBoolean("quietOn", false)) }, lp(6))
        flag(box, "Hold during Do Not Disturb", "respectDnd") { }
        flag(box, "Only switch on listed Wi-Fi", "wifiOnly") { rebuildRules() }
        if (prefs.getBoolean("wifiOnly", false)) {
            val names = (prefs.getStringSet("wifiNames", emptySet()) ?: emptySet()).sorted()
            names.forEach { n ->
                box.addView(button("$n   (tap to remove)", false) {
                    prefs.edit().putStringSet("wifiNames", (prefs.getStringSet("wifiNames", emptySet()) ?: emptySet()) - n).apply(); rebuildRules()
                }, lp(4))
            }
            val cur = RuleStore.ssid(this)
            if (cur != null) {
                box.addView(button("Add current network ($cur)", false) {
                    prefs.edit().putStringSet("wifiNames", (prefs.getStringSet("wifiNames", emptySet()) ?: emptySet()) + cur).apply(); rebuildRules()
                }, lp())
            } else {
                box.addView(text("Wi-Fi name not readable. Connect to Wi-Fi and allow Location. Until then every network is allowed.", 12f, subC).apply { setPadding(0, dp(6), 0, 0) })
            }
        }

        flag(box, "Volume profile for this device", "volumeOn") { rebuildRules() }
        if (prefs.getBoolean("volumeOn", false)) {
            val vr = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
            val pct = prefs.getInt("volumePct", 40)
            vr.addView(button("-", false) { prefs.edit().putInt("volumePct", (pct - 5).coerceAtLeast(0)).apply(); rebuildRules() })
            vr.addView(text("Volume on arrival: $pct%", 15f, textC).apply { gravity = Gravity.CENTER }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            vr.addView(button("+", false) { prefs.edit().putInt("volumePct", (pct + 5).coerceAtMost(100)).apply(); rebuildRules() })
            box.addView(vr, lp())
        }
        box.addView(text("These rules stop automatic claiming only. Take and the tiles always work. Each device keeps its own settings.", 12f, subC).apply { setPadding(0, dp(10), 0, 0) })
    }

    private fun appLabel(pkg: String) = try { packageManager.getApplicationLabel(packageManager.getApplicationInfo(pkg, 0)).toString() } catch (e: Exception) { pkg }

    /**
     * Picks apps for a list ([key]) in the app's own panel: a search field, each app with its icon, the chosen ones
     * first with a green ring (state on the outline), and Save with the count. Rows are recycled (ListView), so a phone
     * with hundreds of apps scrolls smoothly; icons are loaded once per app.
     */
    private fun pickApps(title: String, key: String, after: () -> Unit = { rebuildAppRules() }) {
        val pm = packageManager
        val saved = (prefs.getStringSet(key, emptySet()) ?: emptySet()).toMutableSet()
        val all = pm.queryIntentActivities(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0)
            .map { it.activityInfo.packageName to it.loadLabel(pm).toString() }
            .filter { it.first != packageName }.distinctBy { it.first }
            .sortedWith(compareBy({ it.first !in saved }, { it.second.lowercase() }))
        var shown = all
        val icons = HashMap<String, android.graphics.drawable.Drawable?>()
        val d = android.app.Dialog(this)
        d.requestWindowFeature(android.view.Window.FEATURE_NO_TITLE)
        val panel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = g.surface(30, strong = true)
            setPadding(dp(20), dp(20), dp(20), dp(16))
        }
        panel.addView(text(title, 20f, textC).apply { typeface = medium })
        val count = text("", 13f, subC).apply { setPadding(0, dp(4), 0, dp(12)) }
        panel.addView(count)
        val search = EditText(this).apply {
            hint = "Search apps"; setSingleLine(); textSize = 16f
            setTextColor(textC); setHintTextColor(subC)
            background = g.input(); setPadding(dp(16), dp(12), dp(16), dp(12))
        }
        panel.addView(search)
        val save = button("", true) { }
        fun showCount() {
            count.text = if (saved.isEmpty()) "None chosen" else "${saved.size} chosen"
            save.text = if (saved.isEmpty()) "Save" else "Save (${saved.size})"
        }
        val list = android.widget.ListView(this).apply {
            divider = null; selector = android.graphics.drawable.ColorDrawable(Color.TRANSPARENT)
            isVerticalScrollBarEnabled = false; clipToPadding = false
            setPadding(0, dp(8), 0, dp(8))
        }
        val adapter = object : android.widget.BaseAdapter() {
            override fun getCount() = shown.size
            override fun getItem(p: Int) = shown[p]
            override fun getItemId(p: Int) = p.toLong()
            override fun getView(p: Int, convert: View?, parent: ViewGroup): View {
                val row = (convert as? LinearLayout) ?: LinearLayout(this@MainActivity).apply {
                    orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL
                    setPadding(dp(12), dp(10), dp(12), dp(10))
                    addView(ImageView(context), LinearLayout.LayoutParams(dp(38), dp(38)).apply { rightMargin = dp(14) })
                    addView(text("", 16f, textC).apply { maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.END },
                        LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
                    addView(View(context), LinearLayout.LayoutParams(dp(24), dp(24)).apply { leftMargin = dp(10) })
                }
                val (pk, label) = shown[p]
                val on = pk in saved
                (row.getChildAt(0) as ImageView).setImageDrawable(icons.getOrPut(pk) { try { pm.getApplicationIcon(pk) } catch (e: Exception) { null } })
                (row.getChildAt(1) as TextView).text = label
                // The choice: a ring that fills in the accent with a green outline when chosen, an empty grey ring when not.
                row.getChildAt(2).background = GradientDrawable().apply {
                    shape = GradientDrawable.OVAL
                    setColor(if (on) accent else Color.TRANSPARENT)
                    setStroke(dp(2), if (on) green else subC)
                }
                row.background = GradientDrawable().apply { cornerRadius = dp(18).toFloat(); setColor(if (on) chipC else Color.TRANSPARENT) }
                row.contentDescription = "$label, ${if (on) "chosen" else "not chosen"}"
                return row
            }
        }
        list.adapter = adapter
        list.setOnItemClickListener { _, v, p, _ ->
            tap(v)
            val pk = shown[p].first
            if (!saved.add(pk)) saved.remove(pk)
            adapter.notifyDataSetChanged(); showCount()
        }
        val height = (resources.displayMetrics.heightPixels * 0.55f).toInt()
        panel.addView(list, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, height).apply { topMargin = dp(6) })
        search.addTextChangedListener(object : android.text.TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
            override fun onTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
            override fun afterTextChanged(s: android.text.Editable?) {
                val q = s?.toString()?.trim().orEmpty()
                shown = if (q.isEmpty()) all else all.filter { it.second.contains(q, ignoreCase = true) }
                adapter.notifyDataSetChanged()
            }
        })
        val cancel = button("Cancel", false) { d.dismiss() }
        save.setOnClickListener { tap(it); prefs.edit().putStringSet(key, saved.toSet()).apply(); d.dismiss(); after() }
        val bar = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        bar.addView(cancel, LinearLayout.LayoutParams(0, dp(52), 1f).apply { rightMargin = dp(10) })
        bar.addView(save, LinearLayout.LayoutParams(0, dp(52), 1.3f))
        panel.addView(bar, lp(10))
        showCount()
        d.setContentView(panel)
        val tablet = resources.configuration.smallestScreenWidthDp >= 600
        d.window?.let { w ->
            w.setBackgroundDrawable(android.graphics.drawable.ColorDrawable(Color.TRANSPARENT))
            w.setLayout(Math.min(resources.displayMetrics.widthPixels - dp(24), dp(460)), ViewGroup.LayoutParams.WRAP_CONTENT)
            w.setGravity(if (tablet) Gravity.CENTER else Gravity.BOTTOM)
            w.attributes = w.attributes.apply { y = if (tablet) 0 else dp(16); dimAmount = 0.45f }
            w.addFlags(android.view.WindowManager.LayoutParams.FLAG_DIM_BEHIND)
            w.setSoftInputMode(android.view.WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        }
        blurBehind(d)
        d.show()
    }

    private fun rebuildAppRules() {
        val box = appRulesBox
        box.removeAllViews()
        val access = AppRules.hasAccess(this)
        box.addView(text(if (access) "Notification access is on, so EarHop can tell which app is playing."
            else "To tell which app is playing, EarHop needs notification access. It never reads your notifications.", 13f, subC))
        if (!access) box.addView(button("Allow notification access", true) {
            try { startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)) } catch (e: Exception) { }
        }, lp(10))
        val ig = prefs.getStringSet("ignoredApps", emptySet()) ?: emptySet()
        val pf = prefs.getStringSet("preferredApps", emptySet()) ?: emptySet()
        box.addView(button("Preferred apps: ${if (pf.isEmpty()) "none" else pf.joinToString { appLabel(it) }}", false) { pickApps("Claim at once for these apps", "preferredApps") }.apply { isEnabled = access; alpha = if (access) 1f else 0.4f }, lp(10))
        box.addView(text("Preferred apps claim the earbuds without the usual short wait.", 12f, subC).apply { setPadding(0, dp(8), 0, 0) })
        rebuildNeverApps(ig, access)
    }

    /** Settings, Apps that never switch: the list with Remove, Add apps, and what EarHop needs to tell the app. */
    private fun rebuildNeverApps(ig: Set<String>, access: Boolean) {
        val box = neverBox
        box.removeAllViews()
        if (ig.isEmpty()) box.addView(text("None yet. Sound from every app can switch the earbuds.", 13f, subC))
        ig.sortedBy { appLabel(it).lowercase() }.forEachIndexed { i, pk ->
            if (i > 0) divider(box)
            val r = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(0, dp(6), 0, dp(6)) }
            r.addView(ImageView(this).apply { try { setImageDrawable(packageManager.getApplicationIcon(pk)) } catch (e: Exception) { } },
                LinearLayout.LayoutParams(dp(36), dp(36)).apply { rightMargin = dp(12) })
            r.addView(text(appLabel(pk), 16f, textC), LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            r.addView(button("Remove", false) {
                prefs.edit().putStringSet("ignoredApps", (prefs.getStringSet("ignoredApps", emptySet()) ?: emptySet()) - pk).apply(); rebuildAppRules()
            }.apply { contentDescription = "Remove ${appLabel(pk)}" })
            box.addView(r)
        }
        box.addView(button("Add apps", true) { pickApps("Apps that never switch the earbuds", "ignoredApps") }, lp(12))
        val usage = AppRules.hasUsageAccess(this)
        val lines = mutableListOf<String>()
        if (!access) lines += "Notification access is off: EarHop cannot tell which app reports playing."
        if (!usage) lines += "Usage access is off: sound from apps that do not report playing (Instagram, games) still switches."
        if (lines.isNotEmpty()) {
            box.addView(text(lines.joinToString(" "), 12.5f, orange).apply { setPadding(0, dp(10), 0, 0) })
            if (!access) box.addView(button("Allow notification access", false) {
                try { startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)) } catch (e: Exception) { }
            }, lp(8))
            if (!usage) box.addView(button("Allow usage access", false) {
                try { startActivity(Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS)) } catch (e: Exception) { }
            }, lp(8))
        }
    }

    private fun refreshHistory() {
        val list = EhState.history.toList()
        holdStrip?.let { strip ->
            val now = System.currentTimeMillis(); val from = now - 3_600_000L
            val spans = ArrayList<HoldSpan>()
            val ordered = list.reversed()
            ordered.forEachIndexed { i, sw ->
                val end = ordered.getOrNull(i + 1)?.at ?: now
                val who = sw.reason.substringBefore(" ").takeIf { it.isNotBlank() && sw.kind != "claim" }?.let { pretty(it) } ?: "another device"
                if (end > from) spans += HoldSpan(sw.at, end, sw.kind == "claim", who)
            }
            strip.set(spans, from, now)
        }
        val sig = list.joinToString("|") { "${it.at}${it.kind}" }
        if (sig == historySig) return
        historySig = sig
        for (box in listOf(historyBox, timelineBox)) {
            box.removeAllViews()
            if (list.isEmpty()) { box.addView(status("Nothing yet. Switches appear here with the reason.", subC, 13f)); continue }
            val f = java.text.SimpleDateFormat("HH:mm", java.util.Locale.getDefault())
            // Home shows the last five with Undo; the Activity timeline shows all of them.
            val shown = if (box === historyBox) list.take(5) else list
            shown.forEachIndexed { i, it ->
                if (i > 0) divider(box)
                val r = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
                r.addView(View(this).apply { background = g.dot(if (it.kind == "claim") g.on else g.off) }, LinearLayout.LayoutParams(dp(10), dp(10)).apply { rightMargin = dp(12) })
                val words = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
                words.addView(text(if (it.kind == "claim") "Took the ${Earbuds.short(this)}" else "Released", 15f, textC))
                words.addView(text(it.reason, 12f, subC))
                r.addView(words, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
                r.addView(text(f.format(java.util.Date(it.at)), 13f, subC))
                box.addView(r)
            }
            if (box === historyBox) {
                val last = list.first()
                box.addView(button(if (last.kind == "claim") "Undo: release the earbuds" else "Undo: take the earbuds back", false) { quick(last.kind != "claim") }, lp(12))
            }
        }
    }

    // ---------- Settings: keep running, about ----------

    private fun refreshKeep() {
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        val mine = pm.isIgnoringBatteryOptimizations(packageName)
        val shz = HelperStarter.shizukuInstalled(this)
        val shzOk = shz && pm.isIgnoringBatteryOptimizations(HelperStarter.SHIZUKU_PACKAGE)
        val sig = "$mine$shz$shzOk"
        if (sig == keepSig) return
        keepSig = sig
        keepBox.removeAllViews()
        fun line(ok: Boolean?, s: String, action: String, act: () -> Unit) {
            val r = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(0, dp(4), 0, dp(4)) }
            r.addView(status(s, when (ok) { true -> green; false -> orange; null -> subC }, plain = true), LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply { rightMargin = dp(10) })
            r.addView(button(action, false) { act() }.apply { minHeight = dp(38); minimumHeight = dp(38); setPadding(dp(12), dp(4), dp(12), dp(4)); textSize = 14f })
            keepBox.addView(r)
        }
        line(mine, if (mine) "EarHop: no battery limits" else "EarHop: battery limited", if (mine) "Check" else "Fix") { askBattery() }
        line(null, "EarHop auto-start (cannot be checked)", "Open") { openAutostart() }
        if (shz) {
            divider(keepBox)
            line(shzOk, if (shzOk) "Shizuku: no battery limits" else "Shizuku: battery limited", if (shzOk) "Check" else "Fix") { askBattery(HelperStarter.SHIZUKU_PACKAGE) }
            line(null, "Shizuku auto-start (cannot be checked)", "Open") { openAutostart(HelperStarter.SHIZUKU_PACKAGE) }
        }
    }

    private fun runSelfTest() {
        val ok = try { Proto.selfTest() } catch (e: Exception) { false }
        selfTestText.visibility = View.VISIBLE
        selfTestText.text = if (ok) "✓  Protocol self test passed: signatures, versions 1 to 3 and the Bluetooth LE format match the Mac."
            else "✗  Protocol self test failed. Copy diagnostics and the log for a bug report."
        selfTestText.setTextColor(if (ok) green else red)
        EhLog.w("selftest from the app: ${if (ok) "ok" else "FAILED"}")
    }

    /** A summary for bug reports. No secret, no Bluetooth addresses, no clipboard contents. */
    private fun diagnostics(): String {
        val version = try { packageManager.getPackageInfo(packageName, 0).versionName } catch (e: Exception) { "?" }
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        val now = System.currentTimeMillis()
        return buildString {
            appendLine("EarHop $version on Android ${Build.VERSION.RELEASE} (SDK ${Build.VERSION.SDK_INT})")
            appendLine("name ${prefs.getString("name", "?")}, running ${EhState.running}, secret set ${!prefs.getString("secret", "").isNullOrBlank()}")
            appendLine("earbuds ${Earbuds.short(this@MainActivity)} (${prefs.getString("earbudsMode", "auto")}), owner ${EhState.owner}, phase ${EhState.phase.label}")
            appendLine("ears ${EhState.earReading.ear} via ${EhState.earReading.source}, safe mode ${EhState.safeMode}")
            appendLine("link ${EhState.transport} (setting ${prefs.getString("transport", "both")})")
            appendLine("peers " + EhState.peers.values.joinToString { "${it.name} ${(now - it.seenAt) / 1000}s ${it.via}${if (it.owner) " owner" else ""}" })
            appendLine("auto ${prefs.getBoolean("auto", true)}, clip sync ${prefs.getBoolean("clipSync", true)}, clip auto ${prefs.getBoolean("clipAutoRoot", true)} method ${ClipSync.autoMethod(this@MainActivity)}")
            appendLine("helper ${ClipSync.helperRunning()}, shizuku installed ${HelperStarter.shizukuInstalled(this@MainActivity)} running ${HelperStarter.shizukuRunning()} allowed ${HelperStarter.granted()}")
            appendLine("accessibility ${ClipAccessibilityService.state(this@MainActivity)}, root ${RootShell.hasSu()} granted ${prefs.getBoolean("rootGranted", false)}, watch ${ClipSync.watchMode.ifEmpty { "none" }}")
            appendLine("battery unrestricted ${pm.isIgnoringBatteryOptimizations(packageName)}")
            append("permissions " + checks().joinToString { "${it.label}=${if (it.ok) "ok" else "missing"}" })
        }
    }

    // ---------- backup ----------

    private val reqExport = 41
    private val reqImport = 42
    private val reqTransferFiles = 43
    /** Not carried over: per-install grants (root managers ask again) and screen state. */
    private val skipKeys = setOf("last_crash", "asked", "page", "rootGranted")

    private fun exportSettings() {
        val i = Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("application/json")
            .putExtra(Intent.EXTRA_TITLE, "earhop-${prefs.getString("name", "device")}-settings.json")
        try { startActivityForResult(i, reqExport) } catch (e: Exception) { Toast.makeText(this, "No file picker on this device", Toast.LENGTH_SHORT).show() }
    }

    private fun importSettings() {
        val i = Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*")
        try { startActivityForResult(i, reqImport) } catch (e: Exception) { Toast.makeText(this, "No file picker on this device", Toast.LENGTH_SHORT).show() }
    }

    /** The settings as JSON, each value with its type so it restores exactly. */
    private fun settingsJson(): String {
        val all = org.json.JSONObject()
        for ((k, v) in prefs.all) {
            if (k in skipKeys || v == null) continue
            val e = org.json.JSONObject()
            when (v) {
                is String -> e.put("t", "s").put("v", v)
                is Boolean -> e.put("t", "b").put("v", v)
                is Int -> e.put("t", "i").put("v", v)
                is Long -> e.put("t", "l").put("v", v)
                is Float -> e.put("t", "f").put("v", v.toDouble())
                is Set<*> -> e.put("t", "set").put("v", org.json.JSONArray(v.map { it.toString() }))
                else -> continue
            }
            all.put(k, e)
        }
        return org.json.JSONObject().put("earhopSettings", 1).put("prefs", all).toString(2)
    }

    /** Writes the values of a settings file over the current ones. Returns how many were restored. */
    private fun applySettings(json: String): Int {
        val file = org.json.JSONObject(json)
        if (file.optInt("earhopSettings") != 1) throw IllegalArgumentException("this is not an EarHop settings file")
        val all = file.getJSONObject("prefs")
        val ed = prefs.edit()
        var n = 0
        for (k in all.keys()) {
            if (k in skipKeys) continue
            val e = all.getJSONObject(k)
            when (e.getString("t")) {
                "s" -> ed.putString(k, e.getString("v"))
                "b" -> ed.putBoolean(k, e.getBoolean("v"))
                "i" -> ed.putInt(k, e.getInt("v"))
                "l" -> ed.putLong(k, e.getLong("v"))
                "f" -> ed.putFloat(k, e.getDouble("v").toFloat())
                "set" -> { val a = e.getJSONArray("v"); ed.putStringSet(k, (0 until a.length()).map { a.getString(it) }.toSet()) }
                else -> continue
            }
            n++
        }
        ed.commit()
        return n
    }

    private fun backupResult(requestCode: Int, uri: Uri) {
        try {
            if (requestCode == reqExport) {
                contentResolver.openOutputStream(uri, "wt")!!.use { it.write(settingsJson().toByteArray()) }
                Toast.makeText(this, "Settings saved. The file holds your pairing secret, keep it private.", Toast.LENGTH_LONG).show()
                return
            }
            val n = applySettings(contentResolver.openInputStream(uri)!!.use { it.readBytes().toString(Charsets.UTF_8) })
            EhLog.w("settings: restored $n values from a backup file")
            Toast.makeText(this, "Settings restored", Toast.LENGTH_SHORT).show()
            // Restart with the restored name and secret; onResume starts EarHop again when it is ready.
            if (EhState.running) stopService(Intent(this, EarService::class.java))
            handler.postDelayed({ recreate() }, 800)
        } catch (e: Exception) {
            Toast.makeText(this, "Could not ${if (requestCode == reqExport) "save" else "restore"} the settings: ${e.message}", Toast.LENGTH_LONG).show()
        }
    }

    // ---------- pairing ----------

    private fun scanQr() {
        try {
            com.google.zxing.integration.android.IntentIntegrator(this)
                .setDesiredBarcodeFormats(com.google.zxing.integration.android.IntentIntegrator.QR_CODE)
                .setPrompt("Scan an EarHop pairing code: on the Mac in Settings, Pairing, or Show my QR code on another device")
                .setBeepEnabled(false)
                .setOrientationLocked(false)
                .initiateScan()
        } catch (e: Exception) {
            Toast.makeText(this, "Could not open the camera: ${e.message}", Toast.LENGTH_LONG).show()
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == reqTransferFiles) {
            if (resultCode != RESULT_OK || data == null) return
            val clips = data.clipData
            val uris = if (clips == null) listOfNotNull(data.data)
                else (0 until clips.itemCount).mapNotNull { clips.getItemAt(it).uri }
            if (uris.isEmpty()) return
            val send = Intent(this, ShareActivity::class.java).setType("application/octet-stream")
                .setAction(if (uris.size == 1) Intent.ACTION_SEND else Intent.ACTION_SEND_MULTIPLE)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            send.clipData = android.content.ClipData.newUri(contentResolver, "Files to send", uris.first()).apply {
                for (uri in uris.drop(1)) addItem(android.content.ClipData.Item(uri))
            }
            if (uris.size == 1) send.putExtra(Intent.EXTRA_STREAM, uris.first())
            else send.putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(uris))
            startActivity(send)
            return
        }
        if (requestCode == reqExport || requestCode == reqImport) {
            val uri = data?.data
            if (resultCode == RESULT_OK && uri != null) backupResult(requestCode, uri)
            return
        }
        val r =com.google.zxing.integration.android.IntentIntegrator.parseActivityResult(requestCode, resultCode, data)
        if (r == null) { super.onActivityResult(requestCode, resultCode, data); return }
        if (r.contents == null) return
        if (!handleScan(r.contents)) Toast.makeText(this, "That is not an EarHop pairing code", Toast.LENGTH_LONG).show()
    }

    /** Fills in the secret from an earhop://pair?secret=... link (QR code or camera app). True when it was one. */
    private fun handleScan(s: String?): Boolean {
        val u = try { Uri.parse(s ?: return false) } catch (e: Exception) { return false }
        if (u.scheme != "earhop") return false
        val secret = u.getQueryParameter("secret")?.trim().orEmpty()
        if (secret.isEmpty()) return false
        secretField.setText(secret)
        val changed = secret != prefs.getString("secret", "")
        if (changed) {
            Toast.makeText(this, "Paired. Saving...", Toast.LENGTH_SHORT).show()
            showPage("Pairing")
            saveDevice()
        }
        return true
    }

    // ---------- permissions ----------

    private class Check(val label: String, val detail: String, val ok: Boolean, val fix: () -> Unit)

    private fun granted(p: String) = checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED

    private fun btPermissions(): List<String> =
        if (Build.VERSION.SDK_INT >= 31) listOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.BLUETOOTH_ADVERTISE)
        else emptyList()

    private fun checks(): List<Check> {
        val list = ArrayList<Check>()
        if (Build.VERSION.SDK_INT >= 31) {
            val missing = btPermissions().filter { !granted(it) }
            list += Check("Nearby devices", "Find and talk to your earbuds", missing.isEmpty()) { ask(missing) }
        }
        list += Check("Location permission", "Android requires it to scan for Bluetooth", granted(Manifest.permission.ACCESS_FINE_LOCATION)) {
            ask(listOf(Manifest.permission.ACCESS_FINE_LOCATION))
        }
        val lm = getSystemService(Context.LOCATION_SERVICE) as LocationManager
        val locOn = try { lm.isProviderEnabled(LocationManager.GPS_PROVIDER) || lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER) } catch (e: Exception) { true }
        list += Check("Location switched on", "Turn on Location in quick settings, Bluetooth scans need it", locOn) {
            startActivity(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS))
        }
        val bt = (getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager).adapter
        list += Check("Bluetooth switched on", "", bt?.isEnabled == true) { startActivity(Intent(Settings.ACTION_BLUETOOTH_SETTINGS)) }
        if (Build.VERSION.SDK_INT >= 33) {
            list += Check("Notifications", "Shows Take, Release, noise and battery in the notification", notificationsAllowed()) { askNotifications() }
        }
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        list += Check("Run in background", "Battery: No restrictions (needed on some phones)", pm.isIgnoringBatteryOptimizations(packageName)) {
            try { startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName"))) }
            catch (e: Exception) { openAppSettings() }
        }
        list += Check("Notification access (optional)", "Lets ignored and preferred app rules see which app is playing", AppRules.hasAccess(this)) {
            try { startActivity(Intent("android.settings.ACTION_NOTIFICATION_LISTENER_SETTINGS")) } catch (e: Exception) { openAppSettings() }
        }
        return list
    }

    private fun refreshPerms(run: Boolean) {
        val list = checks()
        val sig = "$run" + list.joinToString { "${it.label}${it.ok}" }
        if (sig == permsSig) return
        permsSig = sig
        permsBox.removeAllViews()
        var allOk = true
        list.forEachIndexed { i, c ->
            allOk = allOk && (c.ok || c.label.endsWith("(optional)"))
            if (i > 0) divider(permsBox)
            val r = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
            val t = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            t.addView(text(c.label, 16f, textC))
            if (c.detail.isNotEmpty() && !c.ok) t.addView(text(c.detail, 12f, subC))
            r.addView(t, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            if (c.ok) r.addView(View(this).apply { background = g.dot(g.on); contentDescription = "Allowed" }, LinearLayout.LayoutParams(dp(14), dp(14)))
            else r.addView(button("Allow", true) { c.fix() }.apply { setPadding(dp(14), dp(4), dp(14), dp(4)); minHeight = dp(38); minimumHeight = dp(38) })
            permsBox.addView(r)
        }
        permsCard.visibility = if (allOk && run) View.GONE else View.VISIBLE
    }

    private fun required(): Boolean {
        if (Build.VERSION.SDK_INT >= 31 && btPermissions().any { !granted(it) }) return false
        return granted(Manifest.permission.ACCESS_FINE_LOCATION)
    }

    private fun ask(perms: List<String>) {
        if (perms.isEmpty()) return
        val asked = prefs.getStringSet("asked", emptySet()) ?: emptySet()
        // A second ask after a denial usually shows no dialog, so send the user to the app page instead.
        if (perms.all { it in asked } && perms.any { !shouldShowRequestPermissionRationale(it) }) {
            Toast.makeText(this, "Open Permissions and allow it there", Toast.LENGTH_LONG).show()
            openAppSettings()
            return
        }
        prefs.edit().putStringSet("asked", asked + perms).apply()
        requestPermissions(perms.toTypedArray(), 1)
    }

    /** Notifications allowed: the Android 13 permission where it exists, and not switched off for the app. */
    private fun notificationsAllowed(): Boolean {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
        val perm = Build.VERSION.SDK_INT < 33 || granted(Manifest.permission.POST_NOTIFICATIONS)
        return perm && nm.areNotificationsEnabled()
    }

    /**
     * Asks Android once; after a refusal Android shows no dialog any more, so EarHop opens its own notification
     * settings page instead (Allow notifications is the switch at the top).
     */
    private fun askNotifications() {
        val asked = prefs.getStringSet("asked", emptySet()) ?: emptySet()
        val perm = Manifest.permission.POST_NOTIFICATIONS
        if (Build.VERSION.SDK_INT >= 33 && !granted(perm) && (perm !in asked || shouldShowRequestPermissionRationale(perm))) {
            prefs.edit().putStringSet("asked", asked + perm).apply()
            requestPermissions(arrayOf(perm), 2)
            return
        }
        Toast.makeText(this, "Turn on Allow notifications for EarHop", Toast.LENGTH_LONG).show()
        tryOpen(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
    }

    private fun openAppSettings() {
        startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
    }

    override fun onRequestPermissionsResult(code: Int, perms: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(code, perms, results)
        refresh()
    }

    // ---------- actions ----------

    private fun copy(label: String, s: String) {
        (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText(label, s))
        Toast.makeText(this, "Copied", Toast.LENGTH_SHORT).show()
    }

    private fun paste() {
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val t = cm.primaryClip?.getItemAt(0)?.text?.toString()?.trim()
        if (t.isNullOrEmpty()) Toast.makeText(this, "Clipboard is empty", Toast.LENGTH_SHORT).show()
        else if (!handleScan(t)) secretField.setText(t)
    }

    private fun quick(take: Boolean) {
        if (Build.VERSION.SDK_INT >= 31 && !granted(Manifest.permission.BLUETOOTH_CONNECT)) { ask(btPermissions().filter { !granted(it) }); return }
        Toast.makeText(this, if (take) "Taking the ${Earbuds.short(this)}..." else "Releasing the ${Earbuds.short(this)}...", Toast.LENGTH_SHORT).show()
        TileActions.run(applicationContext, take) { refresh() }
    }

    private fun addTiles() {
        if (Build.VERSION.SDK_INT >= 33) {
            try {
                val sbm = getSystemService(android.app.StatusBarManager::class.java)
                val ex = java.util.concurrent.Executor { it.run() }
                sbm.requestAddTileService(android.content.ComponentName(this, TakeTile::class.java), "Take earbuds",
                    android.graphics.drawable.Icon.createWithResource(this, R.drawable.ic_tile_take), ex) { }
                sbm.requestAddTileService(android.content.ComponentName(this, ReleaseTile::class.java), "Release earbuds",
                    android.graphics.drawable.Icon.createWithResource(this, R.drawable.ic_tile_release), ex) { }
                sbm.requestAddTileService(android.content.ComponentName(this, AutoTile::class.java), "Auto switching",
                    android.graphics.drawable.Icon.createWithResource(this, R.drawable.ic_tile_auto), ex) { }
                sbm.requestAddTileService(android.content.ComponentName(this, ClipTile::class.java), "Send clipboard",
                    android.graphics.drawable.Icon.createWithResource(this, R.drawable.ic_tile_clip), ex) { }
                if (Earbuds.isBuds(this)) sbm.requestAddTileService(android.content.ComponentName(this, NoiseTile::class.java), "Noise control",
                    android.graphics.drawable.Icon.createWithResource(this, R.drawable.ic_tile_noise), ex) { }
                return
            } catch (e: Exception) { EhLog.w("add tiles: ${e.message}") }
        }
        Toast.makeText(this, "Swipe down, tap the pencil, and drag the EarHop tiles into your quick settings", Toast.LENGTH_LONG).show()
    }

    private fun addWidget() {
        try {
            val mgr = android.appwidget.AppWidgetManager.getInstance(this)
            if (mgr.isRequestPinAppWidgetSupported) {
                mgr.requestPinAppWidget(android.content.ComponentName(this, EarWidget::class.java), null, null)
                return
            }
        } catch (e: Exception) { EhLog.w("add widget: ${e.message}") }
        Toast.makeText(this, "Long press the home screen, choose Widgets, and add EarHop", Toast.LENGTH_LONG).show()
    }

    private fun sendAction(a: String) {
        if (!EhState.running) { Toast.makeText(this, "Start EarHop first", Toast.LENGTH_SHORT).show(); return }
        val take = a == EarService.ACTION_TAKE
        val test = a == EarService.ACTION_TEST_PAUSE || a == EarService.ACTION_TEST_SPEAKER
        Toast.makeText(this, when {
            a == EarService.ACTION_TEST_SPEAKER -> "Speaker for 5 seconds..."
            test -> "Pausing playback..."
            take -> "Taking the ${Earbuds.short(this)}..."
            else -> "Releasing the ${Earbuds.short(this)}..."
        }, Toast.LENGTH_SHORT).show()
        if (!test) EhLog.w("handoff: manual ${if (take) "take" else "release"} requested")
        try { startService(Intent(this, EarService::class.java).setAction(a)) } catch (e: Exception) { EhLog.w("action failed ${e.message}") }
    }

    /**
     * This device card's button: Start when stopped; when running, Save, which restarts EarHop only if the name or the
     * secret changed.
     */
    private fun saveDevice() {
        if (!EhState.running) { toggle(); return }
        val n = nameField.text.toString().trim()
        val s = secretField.text.toString().trim()
        if (n == prefs.getString("name", "") && s == prefs.getString("secret", "")) { Toast.makeText(this, "Nothing changed", Toast.LENGTH_SHORT).show(); return }
        if (!DeviceNames.valid(n) || s.isEmpty()) { Toast.makeText(this, "Use a name of lower case letters, digits and - (up to 20), and enter the secret", Toast.LENGTH_LONG).show(); return }
        stopService(Intent(this, EarService::class.java))
        Toast.makeText(this, "Restarting EarHop with the new settings", Toast.LENGTH_SHORT).show()
        handler.postDelayed({ if (!EhState.running) toggle() }, 800)
    }

    private fun toggle() {
        if (EhState.running) {
            prefs.edit().putBoolean("keepRunning", false).apply() // stopped on purpose: no restart after an update or a restart
            stopService(Intent(this, EarService::class.java))
            return
        }
        val n = nameField.text.toString().trim()
        if (!DeviceNames.valid(n)) { Toast.makeText(this, "Use a device name of lower case letters, digits and - (up to 20)", Toast.LENGTH_LONG).show(); showPage("Pairing"); return }
        if (secretField.text.isNullOrBlank()) { Toast.makeText(this, "Enter the shared secret from the Mac", Toast.LENGTH_LONG).show(); showPage("Pairing"); return }
        if (!required()) {
            Toast.makeText(this, "Allow the permissions first", Toast.LENGTH_LONG).show()
            showPage("Permissions")
            return
        }
        prefs.edit().putString("name", n).putString("secret", secretField.text.toString().trim()).apply()
        try {
            val i = Intent(this, EarService::class.java)
            if (Build.VERSION.SDK_INT >= 26) startForegroundService(i) else startService(i)
        } catch (e: Exception) {
            EhState.error = "Could not start: ${e.message}"
        }
    }

    // ---------- refresh ----------

    override fun onResume() {
        super.onResume()
        EdgePortal.owner = java.lang.ref.WeakReference(this)
        EdgeSharing.refresh(this)
        if (currentPage == "Compatibility" && RootShell.state == "available") {
            compatibilityWork("Checking setup…") { AirPodsCompatibility.status() }
        }
        navGlass.observeLight(animateUi && navBar.isShown)
        val crash = prefs.getString("last_crash", null)
        if (crash != null) crashCard.visibility = View.VISIBLE
        // Back from Settings after allowing notification or usage access: show the new state.
        rebuildAppRules()
        // Android 13 and later only ask for log access while EarHop is on screen, so restart an unconfirmed log watch now.
        if (EhState.running && ClipSync.rootWatching && ClipSync.watchMode == "log access" && ClipSync.logOk != true) {
            ClipSync.restartLogWatch(applicationContext)
        }
        startIfReady()
        for (key in listOf(Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, Settings.Secure.ACCESSIBILITY_ENABLED)) {
            contentResolver.registerContentObserver(Settings.Secure.getUriFor(key), false, a11yObserver)
        }
        clipSetupSig = ""
        tick.run()
        EhState.onPhonePicture = {
            if (artworkHome && heroBuds.isShown && EhState.running) refreshDashboard(true)
        }
        handler.post(heroTick)
    }

    /** EarHop should always run: opening the app starts it when it is set up and the permissions are there. */
    private fun startIfReady() {
        if (EhState.running || prefs.getString("secret", "").isNullOrBlank() || !required()) return
        try {
            val i = Intent(this, EarService::class.java)
            if (Build.VERSION.SDK_INT >= 26) startForegroundService(i) else startService(i)
        } catch (e: Exception) { EhLog.w("auto start failed: ${e.message}") }
    }

    override fun onPause() {
        podsLocator?.stop()
        navGlass.observeLight(false)
        try { contentResolver.unregisterContentObserver(a11yObserver) } catch (e: Exception) { }
        handler.removeCallbacks(tick)
        handler.removeCallbacks(heroTick)
        EhState.onPhonePicture = null
        super.onPause()
    }

    private val heroTick = object : Runnable {
        override fun run() {
            if (heroBuds.isShown && EhState.running) refreshDashboard(true)
            handler.postDelayed(this, 250)
        }
    }

    private val tick = object : Runnable {
        override fun run() {
            // Redraw the frosted bar and header only when something on the page really changed.
            try { refresh(); if (Quiet.changed) { Quiet.changed = false; blurSoon() } } catch (e: Exception) { EhLog.w("ui refresh ${e.message}") }
            handler.postDelayed(this, 1000)
        }
    }

    private fun logLines(): String {
        val lines = EhLog.dump().lines()
        val keySwitch = listOf(" claim", " release", " pause", " resume", " hold:", " safe", " handoff", " sm:", "earbuds:")
        val keyProblem = listOf("fail", "error", "could not", "refused", "crash", "denied", "not sent", "timeout")
        val f = when (prefs.getString("logFilter", "all")) {
            "switch" -> lines.filter { l -> keySwitch.any { l.contains(it) } }
            "clip" -> lines.filter { it.contains("clip:") }
            "problems" -> lines.filter { l -> keyProblem.any { l.contains(it, ignoreCase = true) } }
            else -> lines
        }
        return f.takeLast(18).joinToString("\n").ifEmpty { "Nothing yet" }
    }

    private fun refresh() {
        val run = EhState.running
        if (artworkHome) statusChip.visibility = if (run) View.GONE else View.VISIBLE
        statusChip.text = if (run) "Running" else "Stopped"
        if (statusChip.tag != run) { statusChip.tag = run; statusChip.background = g.statePill(run) }
        if (techText.isShown) techText.text = technical()
        startBtn.text = if (run) "Save" else "Start"

        refreshHistory()
        refreshBuds()
        refreshOnboarding()
        if (AppRules.hasAccess(this) != appAccessShown) { appAccessShown = !appAccessShown; rebuildAppRules() }
        val err = EhState.error
        errorCard.visibility = if (err == null) View.GONE else View.VISIBLE
        errorText.text = err ?: ""

        refreshDashboard(run)
        refreshBattery()
        refreshHealth(run)
        refreshStrip(run)
        refreshPeers(run)
        refreshStatusCard(run)
        refreshPerms(run)
        refreshKeep()
        quickTiles.forEach { it() }

        val age = if (EhState.beaconAt == 0L) -1L else (System.currentTimeMillis() - EhState.beaconAt) / 1000
        val buds = Earbuds.isBuds(this)
        gentleRow.visibility = if (buds) View.GONE else View.VISIBLE
        // Plain words here; the raw readings are in Settings, Advanced.
        val earWords = when (EhState.earReading.ear) {
            "both" -> "Both earbuds are in your ears."; "one" -> "One earbud is in your ear."
            "none" -> "The earbuds are out of your ears."; else -> "In-ear status is not known yet."
        }
        earInfo.text = when {
            !run -> "Start EarHop to detect your earbuds."
            buds -> "$earWords Galaxy Buds report this while they are connected to this device." +
                if (EhState.buds.startsWith("refused")) "\nIf it stays unknown, close Galaxy Wearable; switching still works without it." else ""
            age < 0 && EhState.appleSeen == 0 -> "Looking for your AirPods. Keep them close, and check that Location is allowed and switched on."
            age < 0 -> "Apple devices are nearby, but not your AirPods yet. Put the earbuds in your ears and keep them close."
            else -> "$earWords Updated ${age}s ago." +
                if (EhState.aacp == "not supported") "\nOn this phone the second earbud is reported a few seconds late. Both out is always detected at once." else ""
        }
        rootCard?.let {
            val granted = prefs.getBoolean("rootGranted", false)
            rootBtn.text = if (granted) "Root granted (tap to turn off)" else "Grant root access"
            // Root switching hidden once the helper was found not to reach Bluetooth here (fix 3, 2026-11-08).
            val btOk = RootShell.btHelper != false
            rootUseRow.visibility = if (granted && btOk) View.VISIBLE else View.GONE
            rootFirstRow.visibility = if (granted && btOk) View.VISIBLE else View.GONE
            rootNote.visibility = if (granted && !btOk) View.VISIBLE else View.GONE
        }
        linkText.text = if (run) "Working now: ${EhState.transport}" else "Start EarHop to connect"
        linkText.setTextColor(if (run && EhState.transport.contains("nobody")) orange else subC)
        if (Earbuds.isBuds(this) != shownBuds) { recreate(); return }
        val mode = prefs.getString("earbudsMode", "auto") ?: "auto"
        earbudsText.text = when {
            Earbuds.choice(this) != mode -> if (run) "Applying your selection…" else "Your selection applies when EarHop starts."
            mode == "auto" -> "Using ${Earbuds.label(this)} automatically."
            else -> "Using ${Earbuds.label(this)}."
        }

        refreshClipSetup(run)
        if (currentPage == "Transfers") refreshTransfers()
        refreshRecent()
        val autoWorks = prefs.getBoolean("clipAutoRoot", true) && when (ClipSync.autoMethod(this)) {
            "helper" -> ClipSync.helperRunning()
            "accessibility" -> ClipAccessibilityService.state(this) == "on"
            "keyboard" -> ClipSync.keyboardDefault(this) && keyboardPermitted()
            else -> ClipSync.rootWatching && ClipSync.watchMode == "root"
        }
        val ago = (System.currentTimeMillis() - ClipSync.lastEventAt) / 1000
        val last = if (ClipSync.lastEventAt > 0 && ago < 120) "${ClipSync.lastEvent}, ${if (ago < 60) "$ago s" else "${ago / 60} min"} ago." else ""
        val clipOn = prefs.getBoolean("clipSync", true)
        val state = when {
            !clipOn -> "Off. Copies stay on this device."
            ClipSync.paused(this) -> "Paused until ${shortTime(prefs.getLong("clipPausedUntil", 0))}."
            !run -> "Starts with EarHop."
            autoWorks -> "Copies here are sent automatically. Copies from your other devices arrive here."
            else -> "Copies from your other devices arrive here. Send yours with Share clipboard."
        }
        clipText.text = if (last.isNotEmpty()) "$last\n$state" else state
        homeClipText.text = if (last.isNotEmpty() && clipOn) "$last\n$state" else state
        homeClipText.setTextColor(if (clipOn && run && !autoWorks && prefs.getBoolean("clipAutoRoot", true)) orange else textC)
        clipMethodText.text = clipMethodWords(ClipSync.method(this))
        syncs.forEach { it() }
        val key = listOf(" claim:", " release:", " pause:", " resume:", " hold:", " safe:", " handoff:")
        handoffView.text = EhLog.dump().lines().filter { l -> key.any { l.contains(it) } }.takeLast(8).joinToString("\n")
            .ifEmpty { "No handoffs yet. Play audio on this device with the ${Earbuds.short(this)} in your ears." }
        logView.text = logLines()
    }
}
