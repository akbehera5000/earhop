package com.earhop.logger;

import android.app.*;
import android.content.*;
import android.net.Uri;
import android.os.*;
import android.view.*;
import android.widget.*;
import java.lang.ref.WeakReference;
import java.util.*;

public final class EdgePortal extends ContextThemeWrapper {
    static WeakReference<Activity> owner = new WeakReference<>(null);
    private static EdgePortal active;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final List<FrameLayout> edges = new ArrayList<>();
    private ClipData items;
    private String destination;
    private WindowManager windows;

    private static final int ARRIVAL_MS = 3000;
    private FrameLayout arrival;
    private Button actionButton;
    private Dialog glass;

    private FrameLayout selected;
    private String route;
    private float dropHeight;
    private boolean sending, waiting;
    private DragAndDropPermissions grant;
    private Grant grantActivity;

    private EdgePortal(Context context) {
        super(context,android.R.style.Theme_DeviceDefault_DayNight);
        windows = getSystemService(WindowManager.class);
    }

    static void enable(Context context, boolean on) {
        if (!on) {
            if (active != null) active.close();
        } else if (active == null) {
            active = new EdgePortal(context.getApplicationContext());
            try {
                active.showEdge(false);
                active.showEdge(true);
            } catch (RuntimeException e) {
                active.close();
                Toast.makeText(context,"Could not display edge targets",Toast.LENGTH_SHORT).show();
            }
        }
    }

    private String progressId;
    private ProgressBar progress;
    private TextView progressTitle;
    private TextView progressStats;

    static void endProgress(String id) {
        if (active != null && id.equals(active.progressId)) active.dismissArrival();
    }

    static void receive(Uri uri, String name, String mime, boolean left, float height, String peer, String id, Integer percent, String stats, boolean outgoing) {
        if (active != null) active.arrived(uri,name,mime,left,height,peer,id,percent,stats,outgoing);
    }

    // Android binds a drag URI grant to an Activity even for a service-owned window.
    public static final class Grant extends Activity {
        @Override protected void onCreate(Bundle state) {
            super.onCreate(state);
            if (active == null || !active.waiting || state != null) { finish(); return; }
            getWindow().clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND);
            getWindow().addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE | WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE);
            active.grantActivity = this;
            try {
                DragEvent event = getIntent().getParcelableExtra("drop");
                active.grant = requestDragAndDropPermissions(event);
                active.transmit();
            } catch (RuntimeException e) { active.finishDrop("Try again"); }
        }
    }

    private void close() {
        active = null;
        dismissArrival();
        selected = null;
        if (!sending) finishDrop("");
        for (FrameLayout edge : edges) windows.removeView(edge);
        edges.clear();

    }

    private void dismissArrival() {
        if (glass != null) {
            glass.dismiss();
            glass = null;
        } else if (arrival != null) windows.removeView(arrival);
        if (actionButton != null) windows.removeView(actionButton);
        arrival = null;
        actionButton = null;
        progressId = null;
        progress = null;
        progressTitle = null;
        progressStats = null;
    }

    private void updateProgress(int percent, String peer, String stats, boolean outgoing) {
        progressStats.setText(stats);
        progress.setProgress(percent, android.animation.ValueAnimator.areAnimatorsEnabled());
        progressTitle.setText(percent + (outgoing ? "% · To " : "% · From ") + peer);
    }

    private void arrived(Uri uri, String name, String mime, boolean left, float height, String peer, String id, Integer percent, String stats, boolean outgoing) {
            if (getSystemService(KeyguardManager.class).isKeyguardLocked()) {
                if (id != null) endProgress(id);
                return;
            }
            boolean inProgress = percent != null;
            boolean same = id != null && id.equals(progressId);
            if (inProgress && arrival != null) {
                if (same) updateProgress(percent, peer, stats, outgoing);
                return;
            }
            dismissArrival();
            boolean text = uri == null && !inProgress;
            int direction = left ? 1 : -1;
            int gravity = Gravity.TOP | (left ? Gravity.LEFT : Gravity.RIGHT);
            int available = edges.get(0).getHeight();
            int center = Math.max(dp(140),Math.min(available-dp(140),Math.round(available*height)));
            int width = Math.min(dp(396),getResources().getDisplayMetrics().widthPixels-dp(12));
            int inset = Math.min(dp(64), Math.max(dp(12),width-dp(320)));
            int cardWidth = width-inset;
            int buttonWidth = dp(84);
            int cardHeight = Math.max(dp(100),Math.round(88*getResources().getDisplayMetrics().scaledDensity));
            var params = new WindowManager.LayoutParams(width,dp(280),WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE,
                android.graphics.PixelFormat.TRANSLUCENT);
            params.gravity = gravity;
            params.y = center-dp(140);
            params.alpha = .78f;
            FrameLayout stage = new FrameLayout(this);
            arrival = stage;
            PortalView ring = new PortalView(this);
            stage.addView(ring,new FrameLayout.LayoutParams(dp(88),dp(272),Gravity.CENTER_VERTICAL | (left ? Gravity.LEFT : Gravity.RIGHT)));
            ring.setPivotX(left ? 0 : dp(44));
            ring.setScaleX(left ? 1 : -1);
            LinearLayout card = new LinearLayout(this);
            card.setGravity(Gravity.CENTER_VERTICAL);
            card.setPadding(dp(16),dp(8),buttonWidth+dp(20),dp(10));
            var bg = new android.graphics.drawable.GradientDrawable();
            boolean dark = (getResources().getConfiguration().uiMode &
                android.content.res.Configuration.UI_MODE_NIGHT_MASK) == android.content.res.Configuration.UI_MODE_NIGHT_YES;
            int ink = dark ? 0xffffffff : 0xff111318;
            int surface = dark ? 0xff202126 : 0xfff3f4f8;
            int accent = dark ? 0xffe2e7ed : 0xff313844;
            bg.setColor(surface);
            bg.setCornerRadius(dp(30));
            bg.setStroke(dp(1),dark ? 0x48ffffff : 0xbdffffff);
            card.setBackground(bg);
            ImageView icon = new ImageView(this);
            if (!text && !inProgress) {
                icon.setImageResource(android.R.drawable.ic_menu_save);
                icon.setColorFilter(ink);
                card.addView(icon,dp(44),dp(44));
            }
            LinearLayout details = new LinearLayout(this);
            details.setOrientation(LinearLayout.VERTICAL);
            if (!text && !inProgress) details.setPadding(dp(10),0,0,0);
            TextView title = new TextView(this);

            title.setText((text ? "Text from " : "File from ")+peer);
            title.setTextColor(accent);
            title.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
            title.setTextSize(13);
            title.setMaxLines(1);
            title.setEllipsize(android.text.TextUtils.TruncateAt.END);
            details.addView(title);
            TextView label = new TextView(this);
            label.setText(name);
            label.setMaxLines(inProgress ? 1 : 2);
            label.setEllipsize(android.text.TextUtils.TruncateAt.END);
            label.setTextColor(ink);
            label.setTextSize(16);
            label.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
            details.addView(label);
            if (inProgress) {
                progressId = id;
                progressTitle = title;
                progress = new ProgressBar(this,null,android.R.attr.progressBarStyleHorizontal);
                progress.setProgressTintList(android.content.res.ColorStateList.valueOf(accent));
                progress.setContentDescription((outgoing ? "Sending " : "Receiving ") + name);
                details.addView(progress,LinearLayout.LayoutParams.MATCH_PARENT,dp(12));
                progressStats = new TextView(this);
                progressStats.setTextColor(accent);
                progressStats.setTextSize(12);
                progressStats.setFontFeatureSettings("tnum");
                progressStats.setMaxLines(2);
                details.addView(progressStats);
                updateProgress(percent, peer, stats, outgoing);
            }
            card.addView(details,LinearLayout.LayoutParams.MATCH_PARENT,LinearLayout.LayoutParams.WRAP_CONTENT);
            int anchor = Gravity.CENTER_VERTICAL | (left ? Gravity.RIGHT : Gravity.LEFT);
            stage.addView(card,new FrameLayout.LayoutParams(cardWidth,cardHeight,anchor));
            View timer = new View(this);
            timer.setBackgroundColor(accent);
            timer.setPivotX(0);
            timer.setVisibility(View.INVISIBLE);
            var track = new FrameLayout.LayoutParams(cardWidth-dp(48),dp(2),anchor);
            track.leftMargin = track.rightMargin = dp(24);
            timer.setTranslationY(cardHeight/2f-dp(8));
            stage.addView(timer,track);
            try { windows.addView(stage,params); }
            catch (RuntimeException e) { arrival = null; return; }
            boolean motion = android.animation.ValueAnimator.areAnimatorsEnabled();
            if (motion && !same) {
                ring.pulse(true);
                card.setTranslationX(-direction*width*.58f);
                card.setScaleX(.12f);
                card.setScaleY(.12f);
                card.setAlpha(0);
                card.animate().translationX(0).scaleX(1).scaleY(1).alpha(1).setStartDelay(100)
                    .setDuration(480).setInterpolator(new android.view.animation.PathInterpolator(.18f,.8f,.3f,1.06f));
                ring.animate().alpha(0).scaleY(.1f).setStartDelay(550).setDuration(300)
                    .withEndAction(() -> ring.pulse(false));
            } else ring.setVisibility(View.GONE);
            if (Build.VERSION.SDK_INT >= 29 && (mime.startsWith("image/") || mime.startsWith("video/"))) new Thread(() -> {
                try {
                    var bitmap = getContentResolver().loadThumbnail(uri,new android.util.Size(dp(96),dp(96)),null);
                    main.post(() -> { if (stage == arrival) { icon.clearColorFilter(); icon.setImageBitmap(bitmap); } });
                } catch (Exception ignored) { /* Keep the file icon for unsupported previews. */ }
            }).start();
            stage.postDelayed(() -> {
                if (arrival != stage) return;
                // Only a Window can request live backdrop blur across app boundaries.
                if (Build.VERSION.SDK_INT >= 31 && windows.isCrossWindowBlurEnabled()) {
                    var dialog = new Dialog(this,android.R.style.Theme_Translucent_NoTitleBar);
                    var window = dialog.getWindow();
                    window.setType(WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY);
                    window.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND);
                    window.addFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE | WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL);
                    if (inProgress) window.addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE);
                    window.setWindowAnimations(0);
                    var layout = window.getAttributes();
                    // Dialog coordinates include system bars, unlike the portal overlay.
                    int[] position = new int[2];
                    stage.getLocationOnScreen(position);
                    layout.gravity = Gravity.TOP | Gravity.LEFT;
                    layout.x = position[0] + (left ? inset : 0);
                    layout.y = position[1] + (stage.getHeight()-cardHeight)/2;
                    // Window alpha would mix the sharp backdrop back into the blurred surface.
                    layout.alpha = 1f;
                    window.setAttributes(layout);
                    window.setLayout(cardWidth,cardHeight);
                    stage.removeView(card);
                    stage.removeView(timer);
                    card.setBackground(null);
                    bg.setColor(dark ? 0x98303135 : 0xbdf6f7fa);
                    window.setBackgroundDrawable(bg);
                    var content = new FrameLayout(this);
                    content.addView(card,cardWidth,cardHeight);
                    track.gravity = Gravity.CENTER;
                    content.addView(timer,track);
                    dialog.setContentView(content);
                    try {
                        window.setBackgroundBlurRadius(dp(48));
                        dialog.show();
                    } catch (RuntimeException e) {
                        dialog.dismiss();
                        dismissArrival();
                        return;
                    }
                    glass = dialog;
                    windows.removeView(stage);
                }
                var button = new Button(this);
                button.setAllCaps(false);
                button.setTextSize(15);
                button.setPadding(0,0,0,0);
                button.setTextColor(surface);
                var pill = new android.graphics.drawable.GradientDrawable();
                pill.setColor(ink);
                pill.setCornerRadius(dp(24));
                button.setBackground(new android.graphics.drawable.RippleDrawable(
                    android.content.res.ColorStateList.valueOf(0x44082242),pill,null));
                button.setText(inProgress ? "Cancel" : text ? "Copy" : "Open");
                button.setContentDescription(inProgress ? "Cancel transfer of "+name : text ? "Copy text from "+peer : "Open "+name);
                var buttonParams = new WindowManager.LayoutParams(buttonWidth,dp(48),WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                    WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE,android.graphics.PixelFormat.TRANSLUCENT);
                buttonParams.gravity = gravity;
                buttonParams.x = left ? width-buttonWidth-dp(12) : inset+dp(12);
                buttonParams.y = center-dp(24);
                button.setOnClickListener(v -> {
                    if (stage != arrival) return;
                    if (inProgress) {
                        FileShare.INSTANCE.cancelPortal(getApplicationContext(), id, null);
                        dismissArrival();
                        return;
                    }
                    if (text) {
                        try {
                            ClipSync.INSTANCE.copyBack(this,name);
                        } catch (RuntimeException e) {
                            Toast.makeText(this,"Couldn’t copy text",Toast.LENGTH_SHORT).show();
                        }
                        dismissArrival();
                        return;
                    }
                    try {
                        startActivity(new Intent(Intent.ACTION_VIEW).setDataAndType(uri,mime)
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK));
                    } catch (ActivityNotFoundException | SecurityException e) {
                        Toast.makeText(this,"Open the file from Downloads",Toast.LENGTH_SHORT).show();
                    }
                    dismissArrival();
                });
                try { windows.addView(button,buttonParams); actionButton = button; }
                catch (RuntimeException e) { dismissArrival(); return; }
                if (inProgress) return;
                if (motion) {
                    timer.setVisibility(View.VISIBLE);
                    timer.animate().scaleX(0).setDuration(ARRIVAL_MS)
                        .setInterpolator(new android.view.animation.LinearInterpolator());
                }
                main.postDelayed(() -> { if (arrival == stage) dismissArrival(); },ARRIVAL_MS);
            },motion && !same ? 850 : 0);
    }

    private void transmit() {
        waiting = false;
        sending = true;
        ClipData data = items;
        new Thread(() -> {
            try {
                slideOut(data.getItemAt(0).getUri());
                EdgeSharing.send(this,data,destination,route,dropHeight,
                    ok -> main.post(() -> finishDrop(ok ? "Queued" : "Try again")));
            } catch (RuntimeException e) {
                main.post(() -> finishDrop("Try again"));
            }
        }).start();
    }

    private void resetEdge(FrameLayout edge) {
        var params = (WindowManager.LayoutParams) edge.getLayoutParams();
        params.flags |= WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE;
        params.alpha = 0;
        windows.updateViewLayout(edge, params);
        PortalView portal = (PortalView) edge.getChildAt(0);
        portal.animate().cancel();
        portal.pulse(false);
        while (edge.getChildCount() > 2) edge.removeViewAt(2);
    }

    private TextView newCue() {
        TextView cue = new TextView(this);
        cue.setGravity(Gravity.CENTER);
        cue.setTextSize(14);
        cue.setTypeface(null, android.graphics.Typeface.BOLD);
        cue.setTextColor(android.graphics.Color.WHITE);
        cue.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        var shape = new android.graphics.drawable.GradientDrawable();
        shape.setColor(0xee171637);
        shape.setCornerRadius(dp(18));
        cue.setBackground(shape);
        cue.setMaxLines(2);
        cue.setEllipsize(android.text.TextUtils.TruncateAt.END);
        return cue;
    }

    private int slot(float y, int height, int count) {
        return Math.max(0, Math.min(count - 1, (int)(y * count / Math.max(1,height))));
    }

    private void showEdge(boolean right) {
        var params = new WindowManager.LayoutParams(dp(88), WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE,
            android.graphics.PixelFormat.TRANSLUCENT);
        params.gravity = (right ? Gravity.RIGHT : Gravity.LEFT) | Gravity.TOP;
        params.alpha = 0;
        FrameLayout edge = new FrameLayout(this);
        PortalView portal = new PortalView(this);
        edge.addView(portal, dp(88), dp(272));
        TextView cue = newCue();
        edge.addView(cue, dp(88), dp(52));
        List<String> targets = new ArrayList<>();
        List<TextView> labels = new ArrayList<>();
        edge.setOnDragListener((v,e) -> {
            if (selected != null || !edges.contains(edge)) return false;
            if (sending) return false;
            switch (e.getAction()) {
                case DragEvent.ACTION_DRAG_STARTED:
                    targets.clear();
                    targets.addAll(EdgeSharing.peers(this));
                    if (targets.isEmpty() || e.getClipDescription() == null || e.getClipDescription().getMimeTypeCount() == 0
                        || e.getClipDescription().hasMimeType("application/vnd.android.activity")
                        || e.getClipDescription().hasMimeType("application/vnd.android.shortcut")) return false;
                    params.flags &= ~WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE;
                    params.alpha = 1;
                    labels.clear();
                    for (int i = 0; i < targets.size(); i++) {
                        TextView label = i == 0 ? cue : newCue();
                        labels.add(label);
                        if (i > 0) edge.addView(label, dp(88), dp(52));
                        String name = ClipSync.INSTANCE.pretty(targets.get(i));
                        label.setText(right ? name+" →" : "← "+name);
                        label.setAlpha(1);
                        label.setY(targets.size() == 1 ? v.getHeight()/2f - dp(150)
                            : (i+.5f)*v.getHeight()/targets.size() - dp(26));
                    }
                    portal.setY((v.getHeight()-portal.getHeight())/2f);
                    portal.setAlpha(targets.size() == 1 ? 1f : 0f);
                    portal.animate().cancel();
                    portal.setPivotX(0);
                    portal.setTranslationX(right ? v.getWidth() : 0);
                    portal.setScaleX(0);
                    portal.setScaleY(.3f);
                    portal.animate().scaleX(right ? -.78f : .78f).scaleY(.78f).setStartDelay(0).setDuration(200);
                    portal.pulse(true);
                    if (portal.aurora() && targets.size() == 1) portal.setAlpha(.48f);
                    windows.updateViewLayout(v, params);
                    break;
                case DragEvent.ACTION_DRAG_ENTERED:
                    v.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK);
                    portal.setAlpha(1f);
                    portal.animate().scaleX(right ? -1 : 1).scaleY(1).setDuration(160);
                    break;
                case DragEvent.ACTION_DRAG_LOCATION:
                    if (portal.aurora()) {
                        float distance = right ? v.getWidth()-e.getX() : e.getX();
                        portal.setAlpha(1f-.52f*Math.max(0f, Math.min(1f,distance/v.getWidth())));
                    }
                    portal.follow(e.getY()-portal.getHeight()/2f);
                    if (targets.size() == 1) {
                        float top = e.getY() - cue.getHeight() - dp(100);
                        cue.setY(top < 0 ? e.getY() + dp(100) : top);
                    } else {
                        int index = slot(e.getY(),v.getHeight(),targets.size());
                        for (int i = 0; i < labels.size(); i++) labels.get(i).setAlpha(i == index ? 1f : .5f);
                    }
                    break;
                case DragEvent.ACTION_DRAG_EXITED:
                    if (targets.size() > 1) portal.setAlpha(0f);
                    else if (portal.aurora()) portal.setAlpha(.48f);
                    for (TextView label : labels) label.setAlpha(1f);
                    portal.animate().scaleX(right ? -.78f : .78f).scaleY(.78f).setDuration(160);
                    break;
                case DragEvent.ACTION_DROP:
                    try {
                        items = e.getClipData();
                        int index = slot(e.getY(),v.getHeight(),targets.size());
                        destination = targets.get(index);
                        if (items == null || items.getItemCount() == 0 || !EdgeSharing.peers(this).contains(destination))
                            throw new IllegalArgumentException();
                        cue.setY(labels.get(index).getY());
                        cue.setAlpha(1);
                        while (edge.getChildCount() > 2) edge.removeViewAt(2);
                        selected = edge;
                        waiting = true;
                        for (FrameLayout other : edges) if (other != edge) resetEdge(other);
                        params.flags |= WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE;
                        params.alpha = .78f;
                        windows.updateViewLayout(v, params);
                        route = right ? "Right edge" : "Left edge";
                        dropHeight = Math.max(0f, Math.min(1f, e.getY()/Math.max(1,v.getHeight())));
                        v.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
                        cue.setText("Sending");
                        if (portal.aurora()) {
                            portal.animate().cancel();
                            portal.animate().scaleX(right ? -1.16f : 1.16f).scaleY(1.16f).alpha(0f).setDuration(360);
                        }
                        if (EdgeSharing.hasFiles(items)) {
                            Activity activity = owner.get();
                            if (activity == null || activity.isDestroyed()) {
                                startActivity(new Intent(this, Grant.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                    .putExtra("drop", e));
                                edge.postDelayed(() -> {
                                    if (selected == edge && !sending && waiting) finishDrop("Try again");
                                }, 3000);
                                return true;
                            }
                            grant = activity.requestDragAndDropPermissions(e);
                        }
                        transmit();
                    } catch (RuntimeException ex) {
                        finishDrop("Try again");
                        return false;
                    }
                    break;
                case DragEvent.ACTION_DRAG_ENDED:
                    resetEdge(edge);
                    break;
            }
            return true;
        });
        windows.addView(edge, params);
        edges.add(edge);
    }

    private void slideOut(Uri uri) {
        if (Build.VERSION.SDK_INT < 29 || uri == null || !android.animation.ValueAnimator.areAnimatorsEnabled()) return;
        try {
            var bitmap = getContentResolver().loadThumbnail(uri, new android.util.Size(dp(88),dp(88)), null);
            main.post(() -> {
                if (selected == null) return;
                ImageView photo = new ImageView(this);
                photo.setImageBitmap(bitmap);
                photo.setY(dropHeight * selected.getHeight() - dp(44));
                selected.addView(photo, dp(88), dp(88));
                int direction = route.equals("Right edge") ? 1 : -1;
                photo.animate().translationX(direction*dp(40)).scaleX(.04f).scaleY(.04f)
                    .rotation(direction*35).alpha(0).setDuration(360)
                    .setInterpolator(new android.view.animation.PathInterpolator(.25f,0,.4f,1));
            });
        } catch (java.io.IOException | RuntimeException ignored) {
            // A missing thumbnail must not prevent sending the original.
        }
    }

    private void finishDrop(String message) {
        items = null;
        sending = waiting = false;
        if (grant != null) { grant.release(); grant = null; }
        if (grantActivity != null) { grantActivity.finish(); grantActivity = null; }
        FrameLayout edge = selected;
        if (edge == null) return;
        ((TextView) edge.getChildAt(1)).setText(message);
        PortalView portal = (PortalView) edge.getChildAt(0);
        if (!portal.aurora()) portal.animate().scaleX(0).scaleY(0).setStartDelay(200).setDuration(320);
        edge.postDelayed(() -> {
            if (selected != edge) return;
            resetEdge(edge);
            edge.getChildAt(0).animate().setStartDelay(0);
            selected = null;
        }, 900);
    }

    private int dp(int value) { return Math.round(value * getResources().getDisplayMetrics().density); }
}
