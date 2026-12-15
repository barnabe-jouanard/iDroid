// SPDX-License-Identifier: GPL-3.0-or-later

package dev.idroid.panel;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Activity;
import android.app.role.RoleManager;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.OutcomeReceiver;
import android.os.SystemClock;
import android.provider.ContactsContract;
import android.telecom.Call;
import android.telecom.CallAudioState;
import android.telecom.CallEndpoint;
import android.telecom.CallEndpointException;
import android.telecom.DisconnectCause;
import android.telecom.TelecomManager;
import android.telecom.VideoProfile;
import android.telephony.TelephonyCallback;
import android.telephony.TelephonyManager;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.Iterator;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Bridges Android Telecom calls (TelephonyInCallService / TelecomManager) with iOS's native
 * CallKit provider in idroid-telephonyd over TelephonyLink's 0x03xx voice-call domain.
 *
 * Real cellular voice audio stays natively in Android's modem <-> audio HAL. While a voice
 * call is dialing, active, or holding, this class notifies AudioLink and MicLink to pause
 * guest media playback and guest microphone capture so nothing contends with the cellular
 * voice path; during ringing, guest audio stays open so iOS plays its native ringtone.
 */
final class CallLink {
    private static final String TAG = "iDroidCallLink";
    static final int REQUEST_PERMISSIONS = 407;
    static final int REQUEST_DIALER_ROLE = 408;

    private static final long PENDING_DIAL_TTL_MS = 15_000L;

    interface FallbackListener {
        void onCallsChanged();
    }

    static final class TrackedCall {
        final String uuid;
        final Call call;
        final String direction;  // "incoming" or "outgoing"
        String handle;
        String displayName;
        String state;            // "ringing", "dialing", "active", "holding", "disconnected"
        long connectedAtMs;
        boolean endedLocally;
        Call.Callback callback;

        TrackedCall(String uuid, Call call, String direction, String handle, String displayName, String state) {
            this.uuid = uuid;
            this.call = call;
            this.direction = direction;
            this.handle = handle;
            this.displayName = displayName;
            this.state = state;
        }
    }

    private static final class PendingDial {
        final String uuid;
        final String normalized;
        final long createdAtMs;

        PendingDial(String uuid, String normalized, long createdAtMs) {
            this.uuid = uuid;
            this.normalized = normalized;
            this.createdAtMs = createdAtMs;
        }
    }

    private static final Object lock = new Object();
    private static final Map<String, TrackedCall> byUuid = new HashMap<>();
    private static final Map<Call, TrackedCall> byCall = new HashMap<>();
    private static final List<PendingDial> pendingDials = new ArrayList<>();
    private static final CopyOnWriteArrayList<FallbackListener> fallbackListeners = new CopyOnWriteArrayList<>();
    private static final Handler mainHandler = new Handler(Looper.getMainLooper());
    private static final ExecutorService lookupExec = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "call-contact-lookup");
        t.setDaemon(true);
        return t;
    });

    private static Context appContext;
    private static volatile TelephonyInCallService boundService;
    private static volatile boolean inVoiceCall;
    private static volatile boolean muted;
    private static List<CallEndpoint> availableEndpoints = Collections.emptyList();
    private static CallEndpoint activeEndpoint;
    @SuppressWarnings("deprecation")
    private static CallAudioState legacyAudioState;
    private static boolean registered;

    // Non-ROLE_DIALER fallback state (used only when TelephonyInCallService is not bound).
    private static Object fallbackCallback; // TelephonyCallback on API 31+
    private static BroadcastReceiver phoneStateReceiver;
    private static String fallbackUuid;
    private static String fallbackDirection;
    private static String fallbackHandle;
    private static String fallbackDisplayName;
    private static String fallbackState;
    private static long fallbackConnectedAtMs;
    private static boolean fallbackEndedLocally;

    private static final TelephonyLink.FrameHandler handler = new TelephonyLink.FrameHandler() {
        @Override
        public void onFrame(int type, int flags, byte[] payload) {
            handleGuestFrame(type, payload);
        }

        @Override
        public void onGuestConnected() {
            sendCallSnapshot();
            sendAudioEndpoints();
        }

        @Override
        public void onGuestDisconnected() {
            // Keep any live Android cellular call alive; if one is active, show fallback UI
            // so the user never loses control if iOS shuts down mid-call.
            Context ctx = appContext;
            if (ctx != null && hasAnyCall()) {
                FallbackCallActivity.launch(ctx);
            }
        }
    };

    private CallLink() { }

    static void start(Context c) {
        Context app = c.getApplicationContext();
        synchronized (lock) {
            appContext = app;
            if (!registered) {
                registered = true;
                TelephonyLink.registerHandler(TelephonyLink.DOMAIN_CALL, handler);
            }
        }
        registerFallbackCallMonitor(app);
    }

    /** Re-registers the fallback call-state monitor after runtime phone permissions are granted. */
    static void refresh() {
        Context app;
        synchronized (lock) {
            app = appContext;
        }
        if (app != null) registerFallbackCallMonitor(app);
    }

    static void stop() {
        // Keep the CallLink handler registered while TelephonyInCallService may still be bound;
        // just clear media mute if no real call is live.
        recomputeVoiceCallState();
    }

    private static void registerFallbackCallMonitor(Context app) {
        if (app.checkSelfPermission(Manifest.permission.READ_PHONE_STATE) != PackageManager.PERMISSION_GRANTED) {
            return;
        }
        synchronized (lock) {
            if (phoneStateReceiver == null) {
                BroadcastReceiver rx = new BroadcastReceiver() {
                    @Override
                    public void onReceive(Context context, Intent intent) {
                        if (intent == null || !TelephonyManager.ACTION_PHONE_STATE_CHANGED.equals(intent.getAction())) {
                            return;
                        }
                        if (boundService != null) return;
                        String stateStr = intent.getStringExtra(TelephonyManager.EXTRA_STATE);
                        @SuppressWarnings("deprecation")
                        String number = intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER);
                        if (TelephonyManager.EXTRA_STATE_RINGING.equals(stateStr)) {
                            handleFallbackCallState(TelephonyManager.CALL_STATE_RINGING, number);
                        } else if (TelephonyManager.EXTRA_STATE_OFFHOOK.equals(stateStr)) {
                            handleFallbackCallState(TelephonyManager.CALL_STATE_OFFHOOK, number);
                        } else if (TelephonyManager.EXTRA_STATE_IDLE.equals(stateStr)) {
                            handleFallbackCallState(TelephonyManager.CALL_STATE_IDLE, null);
                        }
                    }
                };
                try {
                    IntentFilter filter = new IntentFilter(TelephonyManager.ACTION_PHONE_STATE_CHANGED);
                    if (Build.VERSION.SDK_INT >= 33) {
                        app.registerReceiver(rx, filter, Context.RECEIVER_EXPORTED);
                    } else {
                        app.registerReceiver(rx, filter);
                    }
                    phoneStateReceiver = rx;
                } catch (RuntimeException e) {
                    Log.w(TAG, "Cannot register PHONE_STATE fallback receiver", e);
                }
            }
            if (Build.VERSION.SDK_INT >= 31 && fallbackCallback == null) {
                TelephonyManager tm = app.getSystemService(TelephonyManager.class);
                if (tm != null) {
                    FallbackCallStateCallback cb = new FallbackCallStateCallback();
                    try {
                        tm.registerTelephonyCallback(mainHandler::post, cb);
                        fallbackCallback = cb;
                    } catch (RuntimeException e) {
                        Log.w(TAG, "Cannot register TelephonyCallback.CallStateListener", e);
                    }
                }
            }
        }
    }

    @android.annotation.TargetApi(31)
    private static final class FallbackCallStateCallback extends TelephonyCallback
            implements TelephonyCallback.CallStateListener {
        @Override
        public void onCallStateChanged(int state) {
            if (boundService != null) return;
            handleFallbackCallState(state, null);
        }
    }

    private static void handleFallbackCallState(int state, String incomingNumber) {
        if (boundService != null) return;
        Context app;
        String uuidToSend = null;
        String handleToSend = null;
        String nameToSend = null;
        String stateToSend = null;
        String reasonToSend = null;
        boolean isNewIncoming = false;
        boolean needsContactLookup = false;

        synchronized (lock) {
            app = appContext;
            if (state == TelephonyManager.CALL_STATE_RINGING) {
                if (fallbackUuid == null) {
                    fallbackUuid = UUID.randomUUID().toString().toUpperCase(java.util.Locale.US);
                    fallbackDirection = "incoming";
                    fallbackState = "ringing";
                    fallbackHandle = (incomingNumber != null && !incomingNumber.isEmpty()) ? incomingNumber : "";
                    fallbackDisplayName = "";
                    fallbackConnectedAtMs = 0;
                    fallbackEndedLocally = false;
                    isNewIncoming = true;
                } else if (incomingNumber != null && !incomingNumber.isEmpty()
                        && (fallbackHandle == null || fallbackHandle.isEmpty())) {
                    fallbackHandle = incomingNumber;
                } else {
                    return;
                }
                uuidToSend = fallbackUuid;
                handleToSend = fallbackHandle;
                nameToSend = fallbackDisplayName;
                stateToSend = "ringing";
                needsContactLookup = !fallbackHandle.isEmpty() && fallbackDisplayName.isEmpty();
            } else if (state == TelephonyManager.CALL_STATE_OFFHOOK) {
                if (fallbackUuid == null) {
                    String claimed = claimPendingDialUuid(incomingNumber != null ? incomingNumber : "");
                    fallbackUuid = claimed;
                    fallbackDirection = "outgoing";
                    fallbackHandle = (incomingNumber != null && !incomingNumber.isEmpty()) ? incomingNumber : "";
                    fallbackDisplayName = "";
                    fallbackEndedLocally = false;
                }
                if ("active".equals(fallbackState)) return;
                fallbackState = "active";
                if (fallbackConnectedAtMs == 0) fallbackConnectedAtMs = System.currentTimeMillis();
                uuidToSend = fallbackUuid;
                handleToSend = fallbackHandle;
                nameToSend = fallbackDisplayName;
                stateToSend = "active";
            } else if (state == TelephonyManager.CALL_STATE_IDLE) {
                if (fallbackUuid == null) {
                    // Clean up any unclaimed pending outgoing dial if the call aborted before OFFHOOK.
                    if (!pendingDials.isEmpty()) {
                        PendingDial pd = pendingDials.remove(0);
                        uuidToSend = pd.uuid;
                        handleToSend = pd.normalized;
                        nameToSend = "";
                        stateToSend = "disconnected";
                        reasonToSend = "remote";
                    } else {
                        return;
                    }
                } else {
                    uuidToSend = fallbackUuid;
                    handleToSend = fallbackHandle != null ? fallbackHandle : "";
                    nameToSend = fallbackDisplayName != null ? fallbackDisplayName : "";
                    stateToSend = "disconnected";
                    reasonToSend = fallbackEndedLocally ? "local"
                            : ("ringing".equals(fallbackState) ? "unanswered" : "remote");
                    fallbackUuid = null;
                    fallbackDirection = null;
                    fallbackHandle = null;
                    fallbackDisplayName = null;
                    fallbackState = null;
                    fallbackConnectedAtMs = 0;
                    fallbackEndedLocally = false;
                }
            } else {
                return;
            }
        }

        recomputeVoiceCallState();
        if (isNewIncoming) {
            sendRawIncomingCall(uuidToSend, handleToSend, nameToSend);
        } else {
            sendRawCallState(uuidToSend, stateToSend, handleToSend, nameToSend, reasonToSend, 0);
        }
        if (needsContactLookup && app != null) {
            resolveFallbackContactNameAsync(app, uuidToSend, handleToSend);
        }
    }

    private static void resolveFallbackContactNameAsync(Context app, String uuid, String number) {
        if (app.checkSelfPermission(Manifest.permission.READ_CONTACTS) != PackageManager.PERMISSION_GRANTED) return;
        lookupExec.execute(() -> {
            Uri uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number));
            try (Cursor cur = app.getContentResolver().query(
                    uri, new String[]{ContactsContract.PhoneLookup.DISPLAY_NAME}, null, null, null)) {
                if (cur != null && cur.moveToFirst()) {
                    final String name = cur.getString(0);
                    if (name != null && !name.isEmpty()) {
                        mainHandler.post(() -> {
                            String curState;
                            String curHandle;
                            synchronized (lock) {
                                if (!uuid.equals(fallbackUuid)) return;
                                fallbackDisplayName = name;
                                curState = fallbackState;
                                curHandle = fallbackHandle != null ? fallbackHandle : number;
                            }
                            if ("ringing".equals(curState)) sendRawIncomingCall(uuid, curHandle, name);
                            else sendRawCallState(uuid, curState, curHandle, name, null, 0);
                        });
                    }
                }
            } catch (RuntimeException ignored) { }
        });
    }

    static boolean isInVoiceCall() {
        return inVoiceCall;
    }

    static boolean isMuted() {
        return muted;
    }

    static boolean hasAnyCall() {
        synchronized (lock) {
            return !byUuid.isEmpty();
        }
    }

    static List<TrackedCall> snapshotCalls() {
        synchronized (lock) {
            return new ArrayList<>(byUuid.values());
        }
    }

    static void addFallbackListener(FallbackListener l) {
        if (l != null) fallbackListeners.addIfAbsent(l);
    }

    static void removeFallbackListener(FallbackListener l) {
        fallbackListeners.remove(l);
    }

    static boolean isDefaultDialer(Context c) {
        if (Build.VERSION.SDK_INT >= 29) {
            RoleManager rm = c.getSystemService(RoleManager.class);
            if (rm != null && rm.isRoleAvailable(RoleManager.ROLE_DIALER)) {
                return rm.isRoleHeld(RoleManager.ROLE_DIALER);
            }
        }
        TelecomManager tm = c.getSystemService(TelecomManager.class);
        return tm != null && c.getPackageName().equals(tm.getDefaultDialerPackage());
    }

    static String[] allCallPermissions() {
        List<String> perms = new ArrayList<>();
        perms.add(Manifest.permission.CALL_PHONE);
        perms.add(Manifest.permission.READ_PHONE_STATE);
        perms.add(Manifest.permission.ANSWER_PHONE_CALLS);
        perms.add(Manifest.permission.READ_CALL_LOG);
        perms.add(Manifest.permission.READ_CONTACTS);
        if (Build.VERSION.SDK_INT >= 26) {
            perms.add(Manifest.permission.READ_PHONE_NUMBERS);
        }
        return perms.toArray(new String[0]);
    }

    static String[] missingCallPermissions(Context c) {
        List<String> missing = new ArrayList<>();
        for (String p : allCallPermissions()) {
            if (c.checkSelfPermission(p) != PackageManager.PERMISSION_GRANTED) {
                missing.add(p);
            }
        }
        return missing.toArray(new String[0]);
    }

    static boolean hasCoreCallPermissions(Context c) {
        return c.checkSelfPermission(Manifest.permission.CALL_PHONE) == PackageManager.PERMISSION_GRANTED
                && c.checkSelfPermission(Manifest.permission.READ_PHONE_STATE) == PackageManager.PERMISSION_GRANTED;
    }

    static void requestDialerRole(Activity a) {
        if (Build.VERSION.SDK_INT >= 29) {
            RoleManager rm = a.getSystemService(RoleManager.class);
            if (rm != null && rm.isRoleAvailable(RoleManager.ROLE_DIALER)
                    && !rm.isRoleHeld(RoleManager.ROLE_DIALER)) {
                Intent i = rm.createRequestRoleIntent(RoleManager.ROLE_DIALER);
                a.startActivityForResult(i, REQUEST_DIALER_ROLE);
                return;
            }
        }
        @SuppressWarnings("deprecation")
        Intent fallback = new Intent(TelecomManager.ACTION_CHANGE_DEFAULT_DIALER)
                .putExtra(TelecomManager.EXTRA_CHANGE_DEFAULT_DIALER_PACKAGE_NAME, a.getPackageName());
        a.startActivityForResult(fallback, REQUEST_DIALER_ROLE);
    }

    static void attachService(TelephonyInCallService service) {
        synchronized (lock) {
            appContext = service.getApplicationContext();
            boundService = service;
            if (!registered) {
                registered = true;
                TelephonyLink.registerHandler(TelephonyLink.DOMAIN_CALL, handler);
            }
        }
        sendAudioEndpoints();
    }

    static void detachService(TelephonyInCallService service) {
        synchronized (lock) {
            if (boundService == service) {
                boundService = null;
            }
        }
    }

    static void onCallAdded(TelephonyInCallService service, Call call) {
        if (call == null) return;
        start(service);
        String handle = extractHandle(call);
        String displayName = extractDisplayName(call);
        int rawState = getCallState(call);
        String state = mapState(rawState);
        boolean incoming = rawState == Call.STATE_RINGING || isIncomingCall(call);
        String direction = incoming ? "incoming" : "outgoing";

        String uuid = incoming ? UUID.randomUUID().toString().toUpperCase(java.util.Locale.US)
                : claimPendingDialUuid(handle);

        TrackedCall tc = new TrackedCall(uuid, call, direction, handle, displayName, state);
        if ("active".equals(state)) tc.connectedAtMs = System.currentTimeMillis();

        Call.Callback cb = new Call.Callback() {
            @Override
            public void onStateChanged(Call c, int newState) {
                handleCallStateChanged(c, newState);
            }

            @Override
            public void onDetailsChanged(Call c, Call.Details details) {
                handleCallDetailsChanged(c, details);
            }

            @Override
            public void onCallDestroyed(Call c) {
                onCallRemoved(c);
            }
        };
        tc.callback = cb;
        call.registerCallback(cb, mainHandler);

        synchronized (lock) {
            // TelephonyInCallService owns call tracking when ROLE_DIALER is active; clear any
            // non-ROLE_DIALER fallback state so nothing is ever double-reported.
            fallbackUuid = null;
            fallbackDirection = null;
            fallbackHandle = null;
            fallbackDisplayName = null;
            fallbackState = null;
            fallbackConnectedAtMs = 0;
            fallbackEndedLocally = false;
            byUuid.put(uuid, tc);
            byCall.put(call, tc);
        }

        recomputeVoiceCallState();
        notifyFallbackListeners();

        if ("ringing".equals(state)) {
            sendIncomingCall(tc);
        } else {
            sendCallState(tc, null, 0);
        }
        sendAudioEndpoints();

        // Enrich caller name from Android Contacts if Telecom didn't supply one.
        if ((displayName == null || displayName.isEmpty()) && handle != null && !handle.isEmpty()) {
            resolveContactNameAsync(service.getApplicationContext(), tc);
        }

        // Bring UI up: native iOS MainActivity when iOS is running, or safe FallbackCallActivity
        // when iOS is stopped (so the user never misses a real call while holding ROLE_DIALER).
        if (TelephonyLink.isGuestConnected()) {
            if ("ringing".equals(state)) {
                service.showIncomingNotification(tc, true);
                wakeMainActivity(service);
            } else {
                service.showOngoingNotification(tc, true);
            }
        } else {
            if ("ringing".equals(state)) {
                service.showIncomingNotification(tc, false);
            } else {
                service.showOngoingNotification(tc, false);
            }
            FallbackCallActivity.launch(service);
        }
    }

    static void onCallRemoved(Call call) {
        if (call == null) return;
        TrackedCall tc;
        synchronized (lock) {
            tc = byCall.remove(call);
            if (tc != null) {
                byUuid.remove(tc.uuid);
            }
        }
        if (tc == null) return;
        if (tc.callback != null) {
            try { call.unregisterCallback(tc.callback); } catch (RuntimeException ignored) { }
        }
        if (!"disconnected".equals(tc.state)) {
            tc.state = "disconnected";
            DisconnectCause cause = call.getDetails() != null ? call.getDetails().getDisconnectCause() : null;
            sendCallState(tc, mapDisconnectReason(tc, cause), cause != null ? cause.getCode() : 0);
        }
        recomputeVoiceCallState();
        notifyFallbackListeners();
        updateServiceNotification();
    }

    private static void handleCallStateChanged(Call call, int newState) {
        TrackedCall tc;
        synchronized (lock) {
            tc = byCall.get(call);
        }
        if (tc == null) return;
        String mapped = mapState(newState);
        if (mapped.equals(tc.state)) return;
        tc.state = mapped;
        if ("active".equals(mapped) && tc.connectedAtMs == 0) {
            tc.connectedAtMs = System.currentTimeMillis();
        }
        DisconnectCause cause = "disconnected".equals(mapped) && call.getDetails() != null
                ? call.getDetails().getDisconnectCause() : null;
        String reason = "disconnected".equals(mapped) ? mapDisconnectReason(tc, cause) : null;
        int code = cause != null ? cause.getCode() : 0;

        recomputeVoiceCallState();
        notifyFallbackListeners();
        sendCallState(tc, reason, code);
        sendAudioEndpoints();
        updateServiceNotification();
    }

    private static void handleCallDetailsChanged(Call call, Call.Details details) {
        TrackedCall tc;
        synchronized (lock) {
            tc = byCall.get(call);
        }
        if (tc == null || details == null) return;
        String newHandle = extractHandle(call);
        String newName = extractDisplayName(call);
        boolean changed = false;
        if (newHandle != null && !newHandle.isEmpty() && !newHandle.equals(tc.handle)) {
            tc.handle = newHandle;
            changed = true;
        }
        if (newName != null && !newName.isEmpty() && !newName.equals(tc.displayName)) {
            tc.displayName = newName;
            changed = true;
        }
        if (changed) {
            notifyFallbackListeners();
            sendCallState(tc, null, 0);
            updateServiceNotification();
        }
    }

    static void onAvailableEndpointsChanged(List<CallEndpoint> endpoints) {
        synchronized (lock) {
            availableEndpoints = endpoints != null ? new ArrayList<>(endpoints) : Collections.emptyList();
        }
        sendAudioEndpoints();
        notifyFallbackListeners();
    }

    static void onActiveEndpointChanged(CallEndpoint endpoint) {
        synchronized (lock) {
            activeEndpoint = endpoint;
        }
        sendAudioEndpoints();
        notifyFallbackListeners();
    }

    static void onMuteStateChanged(boolean isMuted) {
        muted = isMuted;
        sendAudioEndpoints();
        notifyFallbackListeners();
    }

    @SuppressWarnings("deprecation")
    static void onLegacyAudioStateChanged(CallAudioState state) {
        synchronized (lock) {
            legacyAudioState = state;
        }
        if (state != null) muted = state.isMuted();
        sendAudioEndpoints();
        notifyFallbackListeners();
    }

    // ---- Direct control helpers (used by both guest CallKit and FallbackCallActivity) ----

    static void answerCall(String uuid) {
        TrackedCall tc = findCall(uuid);
        if (tc != null) {
            tc.call.answer(VideoProfile.STATE_AUDIO_ONLY);
            return;
        }
        // Fallback when not default dialer.
        Context ctx = appContext;
        if (ctx != null && ctx.checkSelfPermission(Manifest.permission.ANSWER_PHONE_CALLS) == PackageManager.PERMISSION_GRANTED) {
            TelecomManager tm = ctx.getSystemService(TelecomManager.class);
            if (tm != null) {
                try {
                    @SuppressWarnings("deprecation")
                    boolean ok = acceptRingingFallback(tm);
                    Log.i(TAG, "acceptRingingCall fallback=" + ok);
                } catch (SecurityException e) {
                    Log.w(TAG, "acceptRingingCall denied", e);
                }
            }
        }
    }

    @SuppressLint("MissingPermission")
    @SuppressWarnings("deprecation")
    private static boolean acceptRingingFallback(TelecomManager tm) {
        tm.acceptRingingCall();
        return true;
    }

    static void rejectOrEndCall(String uuid, boolean preferReject) {
        TrackedCall tc = findCall(uuid);
        if (tc != null) {
            tc.endedLocally = true;
            if (preferReject && "ringing".equals(tc.state)) {
                tc.call.reject(false, null);
            } else {
                tc.call.disconnect();
            }
            return;
        }
        Context ctx = appContext;
        synchronized (lock) {
            if (fallbackUuid != null && (uuid == null || uuid.isEmpty() || uuid.equalsIgnoreCase(fallbackUuid))) {
                fallbackEndedLocally = true;
            }
        }
        if (Build.VERSION.SDK_INT >= 28 && ctx != null
                && ctx.checkSelfPermission(Manifest.permission.ANSWER_PHONE_CALLS) == PackageManager.PERMISSION_GRANTED) {
            TelecomManager tm = ctx.getSystemService(TelecomManager.class);
            if (tm != null) {
                try {
                    @SuppressWarnings("deprecation")
                    boolean ignored = tm.endCall();
                } catch (SecurityException e) {
                    Log.w(TAG, "endCall denied", e);
                }
            }
        }
    }

    static void setHeld(String uuid, boolean hold) {
        TrackedCall tc = findCall(uuid);
        if (tc == null) return;
        if (hold) tc.call.hold();
        else tc.call.unhold();
    }

    static void setMuted(boolean m) {
        muted = m;
        TelephonyInCallService svc = boundService;
        if (svc != null) {
            svc.setMuted(m);
        }
        notifyFallbackListeners();
    }

    static void setSpeaker(boolean speaker) {
        setAudioEndpoint(null, speaker ? "speaker" : "earpiece");
    }

    static boolean isSpeakerActive() {
        synchronized (lock) {
            if (Build.VERSION.SDK_INT >= 34 && activeEndpoint != null) {
                return activeEndpoint.getEndpointType() == CallEndpoint.TYPE_SPEAKER;
            }
            if (legacyAudioState != null) {
                return legacyAudioState.getRoute() == CallAudioState.ROUTE_SPEAKER;
            }
        }
        return false;
    }

    static void setAudioEndpoint(String endpointId, String routeType) {
        TelephonyInCallService svc = boundService;
        if (svc == null) return;
        if (Build.VERSION.SDK_INT >= 34) {
            CallEndpoint target = null;
            synchronized (lock) {
                if (endpointId != null && !endpointId.isEmpty()) {
                    for (CallEndpoint ep : availableEndpoints) {
                        if (endpointId.equals(ep.getIdentifier().toString())) {
                            target = ep;
                            break;
                        }
                    }
                }
                if (target == null && routeType != null) {
                    int wantType = parseEndpointType(routeType);
                    for (CallEndpoint ep : availableEndpoints) {
                        if (ep.getEndpointType() == wantType) {
                            target = ep;
                            break;
                        }
                    }
                }
            }
            if (target != null) {
                final CallEndpoint chosen = target;
                svc.requestCallEndpointChange(chosen, mainHandler::post, new OutcomeReceiver<Void, CallEndpointException>() {
                    @Override
                    public void onResult(Void result) {
                        Log.i(TAG, "Switched call endpoint to " + chosen.getEndpointName());
                    }

                    @Override
                    public void onError(CallEndpointException error) {
                        Log.w(TAG, "requestCallEndpointChange failed: " + error.getMessage());
                    }
                });
                return;
            }
        }
        @SuppressWarnings("deprecation")
        int route = CallAudioState.ROUTE_EARPIECE;
        if ("speaker".equals(routeType)) route = CallAudioState.ROUTE_SPEAKER;
        else if ("bluetooth".equals(routeType)) route = CallAudioState.ROUTE_BLUETOOTH;
        else if ("wired".equals(routeType)) route = CallAudioState.ROUTE_WIRED_HEADSET;
        setLegacyAudioRoute(svc, route);
    }

    @SuppressWarnings("deprecation")
    private static void setLegacyAudioRoute(TelephonyInCallService svc, int route) {
        try {
            svc.setAudioRoute(route);
        } catch (RuntimeException e) {
            Log.w(TAG, "setAudioRoute failed", e);
        }
    }

    // ---- Guest -> Host frame handling ----

    private static void handleGuestFrame(int type, byte[] payload) {
        JSONObject json;
        try {
            String text = payload != null && payload.length > 0
                    ? new String(payload, StandardCharsets.UTF_8) : "{}";
            json = new JSONObject(text);
        } catch (JSONException e) {
            Log.w(TAG, "Invalid JSON for call frame 0x" + Integer.toHexString(type), e);
            return;
        }
        String uuid = json.optString("uuid", "");
        switch (type) {
            case TelephonyLink.MSG_CALL_DIAL:
                placeOutgoingCall(uuid, json.optString("handle", ""));
                break;
            case TelephonyLink.MSG_CALL_ANSWER:
                mainHandler.post(() -> answerCall(uuid));
                break;
            case TelephonyLink.MSG_CALL_REJECT:
                mainHandler.post(() -> rejectOrEndCall(uuid, true));
                break;
            case TelephonyLink.MSG_CALL_END:
                mainHandler.post(() -> rejectOrEndCall(uuid, false));
                break;
            case TelephonyLink.MSG_CALL_HOLD: {
                boolean held = json.optBoolean("held", false);
                mainHandler.post(() -> setHeld(uuid, held));
                break;
            }
            case TelephonyLink.MSG_CALL_MUTE: {
                boolean m = json.optBoolean("muted", false);
                mainHandler.post(() -> setMuted(m));
                break;
            }
            case TelephonyLink.MSG_CALL_DTMF: {
                String digitStr = json.optString("digit", "");
                boolean start = json.optBoolean("start", true);
                if (!digitStr.isEmpty()) {
                    char d = digitStr.charAt(0);
                    mainHandler.post(() -> {
                        TrackedCall tc = findCall(uuid);
                        if (tc == null) return;
                        if (start) tc.call.playDtmfTone(d);
                        else tc.call.stopDtmfTone();
                    });
                }
                break;
            }
            case TelephonyLink.MSG_CALL_SET_AUDIO_ENDPOINT: {
                String epId = json.optString("endpointId", "");
                String epType = json.optString("type", "");
                mainHandler.post(() -> setAudioEndpoint(epId, epType));
                break;
            }
            case TelephonyLink.MSG_CALL_SILENCE_RINGER:
                mainHandler.post(CallLink::silenceRinger);
                break;
            default:
                Log.w(TAG, "Unhandled call frame type=0x" + Integer.toHexString(type));
                break;
        }
    }

    @SuppressLint("MissingPermission")
    private static void placeOutgoingCall(String uuid, String rawNumber) {
        Context ctx = appContext;
        if (ctx == null || rawNumber == null || rawNumber.trim().isEmpty()) {
            sendFailedDial(uuid, rawNumber);
            return;
        }
        String number = rawNumber.trim();
        if (ctx.checkSelfPermission(Manifest.permission.CALL_PHONE) != PackageManager.PERMISSION_GRANTED) {
            Log.w(TAG, "CALL_PHONE permission missing; cannot place outgoing call");
            sendFailedDial(uuid, number);
            return;
        }
        TelecomManager tm = ctx.getSystemService(TelecomManager.class);
        if (tm == null) {
            sendFailedDial(uuid, number);
            return;
        }
        PendingDial pending = null;
        if (uuid != null && !uuid.isEmpty()) {
            pending = new PendingDial(uuid, normalizeNumber(number), SystemClock.uptimeMillis());
            synchronized (lock) {
                prunePendingDials();
                pendingDials.add(pending);
            }
        }
        try {
            Uri uri = Uri.fromParts("tel", number, null);
            Bundle extras = new Bundle();
            extras.putBoolean(TelecomManager.EXTRA_START_CALL_WITH_SPEAKERPHONE, false);
            tm.placeCall(uri, extras);
            Log.i(TAG, "Placed outgoing call via TelecomManager uuid=" + uuid);
        } catch (RuntimeException e) {
            if (pending != null) {
                synchronized (lock) {
                    pendingDials.remove(pending);
                }
            }
            Log.e(TAG, "TelecomManager.placeCall failed", e);
            sendFailedDial(uuid, number);
        }
    }

    private static void sendFailedDial(String uuid, String handle) {
        if (uuid == null || uuid.isEmpty()) return;
        try {
            JSONObject obj = new JSONObject();
            obj.put("uuid", uuid);
            obj.put("state", "disconnected");
            obj.put("handle", handle != null ? handle : "");
            obj.put("reason", "failed");
            obj.put("cause", DisconnectCause.ERROR);
            TelephonyLink.sendJson(TelephonyLink.MSG_CALL_STATE, obj);
        } catch (JSONException ignored) { }
    }

    @SuppressLint("MissingPermission")
    private static void silenceRinger() {
        Context ctx = appContext;
        if (ctx == null) return;
        TelecomManager tm = ctx.getSystemService(TelecomManager.class);
        if (tm == null) return;
        try {
            tm.silenceRinger();
        } catch (SecurityException ignored) { }
    }

    // ---- Host -> Guest frame emitters ----

    private static void sendIncomingCall(TrackedCall tc) {
        sendRawIncomingCall(tc.uuid, tc.handle, tc.displayName);
    }

    private static void sendRawIncomingCall(String uuid, String handle, String displayName) {
        try {
            JSONObject obj = new JSONObject();
            obj.put("uuid", uuid);
            obj.put("handle", handle != null ? handle : "");
            obj.put("displayName", displayName != null ? displayName : "");
            obj.put("hasVideo", false);
            TelephonyLink.sendJson(TelephonyLink.MSG_CALL_INCOMING, obj);
        } catch (JSONException ignored) { }
    }

    private static void sendCallState(TrackedCall tc, String reason, int causeCode) {
        sendRawCallState(tc.uuid, tc.state, tc.handle, tc.displayName, reason, causeCode);
    }

    private static void sendRawCallState(String uuid, String state, String handle, String displayName,
            String reason, int causeCode) {
        try {
            JSONObject obj = new JSONObject();
            obj.put("uuid", uuid);
            obj.put("state", state);
            obj.put("handle", handle != null ? handle : "");
            obj.put("displayName", displayName != null ? displayName : "");
            if (reason != null) obj.put("reason", reason);
            if (causeCode != 0) obj.put("cause", causeCode);
            TelephonyLink.sendJson(TelephonyLink.MSG_CALL_STATE, obj);
        } catch (JSONException ignored) { }
    }

    private static void sendCallSnapshot() {
        try {
            JSONArray arr = new JSONArray();
            synchronized (lock) {
                for (TrackedCall tc : byUuid.values()) {
                    JSONObject item = new JSONObject();
                    item.put("uuid", tc.uuid);
                    item.put("handle", tc.handle != null ? tc.handle : "");
                    item.put("displayName", tc.displayName != null ? tc.displayName : "");
                    item.put("direction", tc.direction);
                    item.put("state", tc.state);
                    item.put("connectedAtMs", tc.connectedAtMs);
                    arr.put(item);
                }
                if (byUuid.isEmpty() && fallbackUuid != null && fallbackState != null) {
                    JSONObject item = new JSONObject();
                    item.put("uuid", fallbackUuid);
                    item.put("handle", fallbackHandle != null ? fallbackHandle : "");
                    item.put("displayName", fallbackDisplayName != null ? fallbackDisplayName : "");
                    item.put("direction", fallbackDirection != null ? fallbackDirection : "outgoing");
                    item.put("state", fallbackState);
                    item.put("connectedAtMs", fallbackConnectedAtMs);
                    arr.put(item);
                }
            }
            JSONObject root = new JSONObject();
            root.put("calls", arr);
            TelephonyLink.sendJson(TelephonyLink.MSG_CALL_SNAPSHOT, root);
        } catch (JSONException ignored) { }
    }

    private static void sendAudioEndpoints() {
        try {
            JSONArray arr = new JSONArray();
            String activeId = "";
            synchronized (lock) {
                if (Build.VERSION.SDK_INT >= 34 && !availableEndpoints.isEmpty()) {
                    if (activeEndpoint != null) activeId = activeEndpoint.getIdentifier().toString();
                    for (CallEndpoint ep : availableEndpoints) {
                        JSONObject item = new JSONObject();
                        item.put("id", ep.getIdentifier().toString());
                        item.put("name", ep.getEndpointName() != null ? ep.getEndpointName().toString() : "");
                        item.put("type", formatEndpointType(ep.getEndpointType()));
                        arr.put(item);
                    }
                } else if (legacyAudioState != null) {
                    @SuppressWarnings("deprecation")
                    int mask = legacyAudioState.getSupportedRouteMask();
                    @SuppressWarnings("deprecation")
                    int cur = legacyAudioState.getRoute();
                    if ((mask & CallAudioState.ROUTE_EARPIECE) != 0) {
                        arr.put(endpointJson("earpiece", "iPhone", "earpiece"));
                    }
                    if ((mask & CallAudioState.ROUTE_SPEAKER) != 0) {
                        arr.put(endpointJson("speaker", "Speaker", "speaker"));
                    }
                    if ((mask & CallAudioState.ROUTE_BLUETOOTH) != 0) {
                        arr.put(endpointJson("bluetooth", "Bluetooth", "bluetooth"));
                    }
                    if ((mask & CallAudioState.ROUTE_WIRED_HEADSET) != 0) {
                        arr.put(endpointJson("wired", "Headphones", "wired"));
                    }
                    if (cur == CallAudioState.ROUTE_SPEAKER) activeId = "speaker";
                    else if (cur == CallAudioState.ROUTE_BLUETOOTH) activeId = "bluetooth";
                    else if (cur == CallAudioState.ROUTE_WIRED_HEADSET) activeId = "wired";
                    else activeId = "earpiece";
                } else {
                    arr.put(endpointJson("earpiece", "iPhone", "earpiece"));
                    arr.put(endpointJson("speaker", "Speaker", "speaker"));
                    activeId = "earpiece";
                }
            }
            JSONObject root = new JSONObject();
            root.put("muted", muted);
            root.put("activeId", activeId);
            root.put("endpoints", arr);
            TelephonyLink.sendJson(TelephonyLink.MSG_AUDIO_ENDPOINTS, root);
        } catch (JSONException ignored) { }
    }

    private static JSONObject endpointJson(String id, String name, String type) throws JSONException {
        JSONObject o = new JSONObject();
        o.put("id", id);
        o.put("name", name);
        o.put("type", type);
        return o;
    }

    // ---- Internal helpers ----

    private static void recomputeVoiceCallState() {
        boolean active = false;
        synchronized (lock) {
            for (TrackedCall tc : byUuid.values()) {
                if ("dialing".equals(tc.state) || "active".equals(tc.state) || "holding".equals(tc.state)) {
                    active = true;
                    break;
                }
            }
            if (!active && ("dialing".equals(fallbackState) || "active".equals(fallbackState)
                    || "holding".equals(fallbackState))) {
                active = true;
            }
        }
        inVoiceCall = active;
        AudioLink.setCallMuted(active);
        MicLink.setCallActive(active);
    }

    private static void updateServiceNotification() {
        TelephonyInCallService svc = boundService;
        if (svc == null) return;
        TrackedCall primary = null;
        synchronized (lock) {
            for (TrackedCall tc : byUuid.values()) {
                if ("ringing".equals(tc.state)) {
                    primary = tc;
                    break;
                }
                if (primary == null) primary = tc;
            }
        }
        if (primary == null) {
            svc.clearNotifications();
        } else if ("ringing".equals(primary.state)) {
            svc.showIncomingNotification(primary, TelephonyLink.isGuestConnected());
        } else {
            svc.showOngoingNotification(primary, TelephonyLink.isGuestConnected());
        }
    }

    private static void wakeMainActivity(Context c) {
        try {
            Intent i = new Intent(c, MainActivity.class)
                    .setAction(MainActivity.ACTION_INCOMING_CALL)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK
                            | Intent.FLAG_ACTIVITY_SINGLE_TOP
                            | Intent.FLAG_ACTIVITY_REORDER_TO_FRONT);
            c.startActivity(i);
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot bring MainActivity to front for incoming call", e);
        }
    }

    private static void notifyFallbackListeners() {
        mainHandler.post(() -> {
            for (FallbackListener l : fallbackListeners) {
                try { l.onCallsChanged(); } catch (RuntimeException ignored) { }
            }
        });
    }

    private static TrackedCall findCall(String uuid) {
        synchronized (lock) {
            if (uuid != null && !uuid.isEmpty()) {
                TrackedCall tc = byUuid.get(uuid);
                if (tc != null) return tc;
                for (TrackedCall item : byUuid.values()) {
                    if (uuid.equalsIgnoreCase(item.uuid)) return item;
                }
                return null;
            }
            return byUuid.isEmpty() ? null : byUuid.values().iterator().next();
        }
    }

    private static String claimPendingDialUuid(String handle) {
        String norm = normalizeNumber(handle);
        synchronized (lock) {
            prunePendingDials();
            for (Iterator<PendingDial> it = pendingDials.iterator(); it.hasNext(); ) {
                PendingDial pd = it.next();
                if (pd.normalized.isEmpty() || norm.isEmpty()
                        || pd.normalized.equals(norm)
                        || norm.endsWith(pd.normalized)
                        || pd.normalized.endsWith(norm)) {
                    it.remove();
                    return pd.uuid;
                }
            }
            if (!pendingDials.isEmpty()) {
                return pendingDials.remove(0).uuid;
            }
        }
        return UUID.randomUUID().toString().toUpperCase(java.util.Locale.US);
    }

    private static void prunePendingDials() {
        long cutoff = SystemClock.uptimeMillis() - PENDING_DIAL_TTL_MS;
        for (Iterator<PendingDial> it = pendingDials.iterator(); it.hasNext(); ) {
            if (it.next().createdAtMs < cutoff) it.remove();
        }
    }

    private static String normalizeNumber(String s) {
        if (s == null) return "";
        StringBuilder sb = new StringBuilder(s.length());
        for (int i = 0; i < s.length(); i++) {
            char ch = s.charAt(i);
            if ((ch >= '0' && ch <= '9') || ch == '+' || ch == '*' || ch == '#') sb.append(ch);
        }
        return sb.toString();
    }

    private static int getCallState(Call call) {
        if (Build.VERSION.SDK_INT >= 31) return call.getDetails().getState();
        @SuppressWarnings("deprecation")
        int s = call.getState();
        return s;
    }

    private static boolean isIncomingCall(Call call) {
        if (Build.VERSION.SDK_INT >= 29 && call.getDetails() != null) {
            return call.getDetails().getCallDirection() == Call.Details.DIRECTION_INCOMING;
        }
        return getCallState(call) == Call.STATE_RINGING;
    }

    private static String extractHandle(Call call) {
        if (call.getDetails() == null || call.getDetails().getHandle() == null) return "";
        String ssp = call.getDetails().getHandle().getSchemeSpecificPart();
        return ssp != null ? ssp : "";
    }

    private static String extractDisplayName(Call call) {
        Call.Details d = call.getDetails();
        if (d == null) return "";
        if (Build.VERSION.SDK_INT >= 30 && d.getContactDisplayName() != null && !d.getContactDisplayName().isEmpty()) {
            return d.getContactDisplayName();
        }
        if (d.getCallerDisplayName() != null && !d.getCallerDisplayName().isEmpty()) {
            return d.getCallerDisplayName();
        }
        return "";
    }

    private static String mapState(int androidState) {
        switch (androidState) {
            case Call.STATE_RINGING:
                return "ringing";
            case Call.STATE_DIALING:
            case Call.STATE_CONNECTING:
            case Call.STATE_SELECT_PHONE_ACCOUNT:
            case Call.STATE_PULLING_CALL:
                return "dialing";
            case Call.STATE_ACTIVE:
                return "active";
            case Call.STATE_HOLDING:
                return "holding";
            case Call.STATE_DISCONNECTING:
            case Call.STATE_DISCONNECTED:
            default:
                return "disconnected";
        }
    }

    private static String mapDisconnectReason(TrackedCall tc, DisconnectCause cause) {
        if (tc.endedLocally) return "local";
        if (cause == null) return "remote";
        switch (cause.getCode()) {
            case DisconnectCause.LOCAL:
                return "local";
            case DisconnectCause.MISSED:
                return "unanswered";
            case DisconnectCause.REJECTED:
                return "declined";
            case DisconnectCause.ANSWERED_ELSEWHERE:
                return "answeredElsewhere";
            case DisconnectCause.ERROR:
            case DisconnectCause.BUSY:
            case DisconnectCause.RESTRICTED:
                return "failed";
            case DisconnectCause.REMOTE:
            default:
                return "remote";
        }
    }

    private static String formatEndpointType(int type) {
        if (Build.VERSION.SDK_INT >= 34) {
            switch (type) {
                case CallEndpoint.TYPE_SPEAKER: return "speaker";
                case CallEndpoint.TYPE_BLUETOOTH: return "bluetooth";
                case CallEndpoint.TYPE_WIRED_HEADSET: return "wired";
                case CallEndpoint.TYPE_EARPIECE:
                default: return "earpiece";
            }
        }
        return "earpiece";
    }

    private static int parseEndpointType(String type) {
        if (Build.VERSION.SDK_INT >= 34) {
            if ("speaker".equals(type)) return CallEndpoint.TYPE_SPEAKER;
            if ("bluetooth".equals(type)) return CallEndpoint.TYPE_BLUETOOTH;
            if ("wired".equals(type)) return CallEndpoint.TYPE_WIRED_HEADSET;
            return CallEndpoint.TYPE_EARPIECE;
        }
        return 1;
    }

    private static void resolveContactNameAsync(Context app, TrackedCall tc) {
        if (app.checkSelfPermission(Manifest.permission.READ_CONTACTS) != PackageManager.PERMISSION_GRANTED) return;
        final String num = tc.handle;
        lookupExec.execute(() -> {
            Uri uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(num));
            try (Cursor cur = app.getContentResolver().query(
                    uri, new String[]{ContactsContract.PhoneLookup.DISPLAY_NAME}, null, null, null)) {
                if (cur != null && cur.moveToFirst()) {
                    final String name = cur.getString(0);
                    if (name != null && !name.isEmpty()) {
                        mainHandler.post(() -> {
                            synchronized (lock) {
                                if (byUuid.get(tc.uuid) != tc) return;
                                tc.displayName = name;
                            }
                            if ("ringing".equals(tc.state)) sendIncomingCall(tc);
                            else sendCallState(tc, null, 0);
                            notifyFallbackListeners();
                            updateServiceNotification();
                        });
                    }
                }
            } catch (RuntimeException ignored) { }
        });
    }
}
