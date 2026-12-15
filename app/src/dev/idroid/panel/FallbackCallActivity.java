// SPDX-License-Identifier: GPL-3.0-or-later

package dev.idroid.panel;

import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.Typeface;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.util.List;
import java.util.Locale;

/**
 * Minimal safety-net call screen shown ONLY when iDroid holds RoleManager.ROLE_DIALER
 * and a real cellular call arrives while iOS is NOT booted. Never shown while iOS is
 * running (native iOS InCallService.app owns all call UI whenever iOS is live).
 */
public final class FallbackCallActivity extends Activity implements CallLink.FallbackListener {
    private TextView callerView;
    private TextView statusView;
    private LinearLayout ringingBar;
    private LinearLayout activeBar;
    private Button muteBtn;
    private Button speakerBtn;
    private String currentUuid;
    private final Handler ticker = new Handler(Looper.getMainLooper());
    private final Runnable tick = new Runnable() {
        @Override
        public void run() {
            refreshUi();
            ticker.postDelayed(this, 1000);
        }
    };

    static void launch(Context c) {
        Intent i = new Intent(c, FallbackCallActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        try {
            c.startActivity(i);
        } catch (RuntimeException ignored) { }
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(true);
            setTurnScreenOn(true);
        } else {
            @SuppressWarnings("deprecation")
            int flags = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED
                    | WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON;
            getWindow().addFlags(flags);
        }
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setGravity(Gravity.CENTER_HORIZONTAL);
        root.setBackgroundColor(Color.parseColor("#111318"));
        root.setFitsSystemWindows(true);
        int pad = dp(24);
        root.setPadding(pad, dp(64), pad, dp(48));

        TextView note = new TextView(this);
        note.setText(R.string.telephony_fallback_subtitle);
        note.setTextColor(Color.parseColor("#9AA4B2"));
        note.setTextSize(14);
        note.setGravity(Gravity.CENTER);
        root.addView(note);

        callerView = new TextView(this);
        callerView.setTextColor(Color.WHITE);
        callerView.setTextSize(32);
        callerView.setTypeface(Typeface.DEFAULT_BOLD);
        callerView.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams callerLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        callerLp.topMargin = dp(20);
        root.addView(callerView, callerLp);

        statusView = new TextView(this);
        statusView.setTextColor(Color.parseColor("#B6C0CC"));
        statusView.setTextSize(18);
        statusView.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams statusLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        statusLp.topMargin = dp(8);
        root.addView(statusView, statusLp);

        View spacer = new View(this);
        root.addView(spacer, new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1));

        ringingBar = new LinearLayout(this);
        ringingBar.setOrientation(LinearLayout.HORIZONTAL);
        ringingBar.setGravity(Gravity.CENTER);
        Button decline = makeButton(getString(R.string.telephony_decline), Color.parseColor("#D93025"));
        decline.setOnClickListener(v -> CallLink.rejectOrEndCall(currentUuid, true));
        Button answer = makeButton(getString(R.string.telephony_answer), Color.parseColor("#1E8E3E"));
        answer.setOnClickListener(v -> CallLink.answerCall(currentUuid));
        ringingBar.addView(decline, btnParams());
        ringingBar.addView(answer, btnParams());
        root.addView(ringingBar, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT));

        activeBar = new LinearLayout(this);
        activeBar.setOrientation(LinearLayout.VERTICAL);
        activeBar.setGravity(Gravity.CENTER_HORIZONTAL);
        LinearLayout toggles = new LinearLayout(this);
        toggles.setOrientation(LinearLayout.HORIZONTAL);
        toggles.setGravity(Gravity.CENTER);
        muteBtn = makeButton(getString(R.string.telephony_mute), Color.parseColor("#2B313C"));
        muteBtn.setOnClickListener(v -> CallLink.setMuted(!CallLink.isMuted()));
        speakerBtn = makeButton(getString(R.string.telephony_speaker), Color.parseColor("#2B313C"));
        speakerBtn.setOnClickListener(v -> CallLink.setSpeaker(!CallLink.isSpeakerActive()));
        toggles.addView(muteBtn, btnParams());
        toggles.addView(speakerBtn, btnParams());
        activeBar.addView(toggles, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT));

        Button end = makeButton(getString(R.string.telephony_end_call), Color.parseColor("#D93025"));
        end.setOnClickListener(v -> CallLink.rejectOrEndCall(currentUuid, false));
        LinearLayout.LayoutParams endLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, dp(56));
        endLp.topMargin = dp(16);
        activeBar.addView(end, endLp);
        root.addView(activeBar, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT));

        setContentView(root);
    }

    @Override
    protected void onStart() {
        super.onStart();
        CallLink.addFallbackListener(this);
        refreshUi();
        ticker.postDelayed(tick, 1000);
    }

    @Override
    protected void onStop() {
        ticker.removeCallbacks(tick);
        CallLink.removeFallbackListener(this);
        super.onStop();
    }

    @Override
    public void onCallsChanged() {
        refreshUi();
    }

    private void refreshUi() {
        if (TelephonyLink.isGuestConnected()) {
            // Native iOS InCallService.app takes over once iOS is live.
            startActivity(new Intent(this, MainActivity.class)
                    .setAction(MainActivity.ACTION_INCOMING_CALL)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP));
            finish();
            return;
        }
        List<CallLink.TrackedCall> calls = CallLink.snapshotCalls();
        if (calls.isEmpty()) {
            finish();
            return;
        }
        CallLink.TrackedCall tc = calls.get(0);
        currentUuid = tc.uuid;
        String label = (tc.displayName != null && !tc.displayName.isEmpty())
                ? tc.displayName
                : (tc.handle != null && !tc.handle.isEmpty()
                        ? tc.handle : getString(R.string.telephony_unknown_caller));
        callerView.setText(label);

        boolean ringing = "ringing".equals(tc.state);
        ringingBar.setVisibility(ringing ? View.VISIBLE : View.GONE);
        activeBar.setVisibility(ringing ? View.GONE : View.VISIBLE);

        if (ringing) {
            statusView.setText(R.string.telephony_incoming_call);
        } else if ("dialing".equals(tc.state)) {
            statusView.setText(R.string.telephony_dialing);
        } else if ("holding".equals(tc.state)) {
            statusView.setText(R.string.telephony_on_hold);
        } else if (tc.connectedAtMs > 0) {
            long sec = Math.max(0L, (System.currentTimeMillis() - tc.connectedAtMs) / 1000L);
            statusView.setText(String.format(Locale.US, "%02d:%02d", sec / 60, sec % 60));
        } else {
            statusView.setText(R.string.telephony_ongoing_call);
        }

        muteBtn.setBackgroundColor(CallLink.isMuted() ? Color.parseColor("#3B82F6") : Color.parseColor("#2B313C"));
        speakerBtn.setBackgroundColor(CallLink.isSpeakerActive() ? Color.parseColor("#3B82F6") : Color.parseColor("#2B313C"));
    }

    private Button makeButton(String text, int bgColor) {
        Button b = new Button(this);
        b.setText(text);
        b.setTextColor(Color.WHITE);
        b.setAllCaps(false);
        b.setTextSize(16);
        b.setBackgroundColor(bgColor);
        return b;
    }

    private LinearLayout.LayoutParams btnParams() {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(56), 1);
        lp.leftMargin = dp(8);
        lp.rightMargin = dp(8);
        return lp;
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }
}
