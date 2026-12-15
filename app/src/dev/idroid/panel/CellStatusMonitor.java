// SPDX-License-Identifier: GPL-3.0-or-later

package dev.idroid.panel;

import android.Manifest;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.os.Build;
import android.provider.Settings;
import android.telephony.CellSignalStrength;
import android.telephony.ServiceState;
import android.telephony.SignalStrength;
import android.telephony.SubscriptionInfo;
import android.telephony.SubscriptionManager;
import android.telephony.TelephonyCallback;
import android.telephony.TelephonyDisplayInfo;
import android.telephony.TelephonyManager;
import android.util.Log;

import org.json.JSONException;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Mirrors Android's live cellular SIM, signal strength (0..4 bars), carrier name,
 * service state, and data radio access technology (5G+/5G/LTE/4G/3G/E/GPRS) over
 * TelephonyLink (0x01xx frames) so SpringBoard's native Status Bar and Control Center
 * reflect live cellular status.
 */
final class CellStatusMonitor implements TelephonyLink.FrameHandler {
    private static final String TAG = "iDroidCellStatus";

    static final int REQUEST_PERMISSIONS = 411;

    private static CellStatusMonitor instance;

    private final Context app;
    private final Object lock = new Object();
    private final ExecutorService exec = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "cell-status");
        t.setDaemon(true);
        return t;
    });

    private boolean started;
    private Object telephonyCallback; // TelephonyCallback on API 31+
    private SubscriptionManager.OnSubscriptionsChangedListener subListener;
    private BroadcastReceiver receiver;

    // Cached live state (guarded by lock)
    private int bars = 0;
    private int dbm = -120;
    private int serviceState = ServiceState.STATE_OUT_OF_SERVICE;
    private boolean roaming = false;
    private String operatorAlpha = "";
    private String operatorNumeric = "";
    private int networkType = TelephonyManager.NETWORK_TYPE_UNKNOWN;
    private int overrideNetworkType = TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_NONE;

    private String lastSimJson;
    private String lastSignalJson;
    private String lastDataJson;

    private CellStatusMonitor(Context c) {
        app = c;
    }

    static boolean isSupported(Context c) {
        PackageManager pm = c.getPackageManager();
        return pm != null && pm.hasSystemFeature(PackageManager.FEATURE_TELEPHONY);
    }

    static String[] missingPermissions(Context c) {
        List<String> missing = new ArrayList<>(2);
        if (c.checkSelfPermission(Manifest.permission.READ_PHONE_STATE)
                != PackageManager.PERMISSION_GRANTED) {
            missing.add(Manifest.permission.READ_PHONE_STATE);
        }
        if (c.checkSelfPermission(Manifest.permission.READ_PHONE_NUMBERS)
                != PackageManager.PERMISSION_GRANTED) {
            missing.add(Manifest.permission.READ_PHONE_NUMBERS);
        }
        return missing.toArray(new String[0]);
    }

    static synchronized void start(Context c) {
        if (instance == null) instance = new CellStatusMonitor(c.getApplicationContext());
        instance.begin();
    }

    static synchronized void stop() {
        if (instance != null) instance.shutdown();
    }

    /** Re-queries TelephonyManager (e.g., right after runtime permissions are granted). */
    static void refresh() {
        CellStatusMonitor cur;
        synchronized (CellStatusMonitor.class) {
            cur = instance;
        }
        if (cur != null) cur.rebindAndPublish();
    }

    private void begin() {
        synchronized (lock) {
            if (started) return;
            started = true;
            lastSimJson = null;
            lastSignalJson = null;
            lastDataJson = null;
        }
        TelephonyLink.registerHandler(TelephonyLink.DOMAIN_STATUS, this);
        registerListeners();
        exec.execute(() -> publishAll(true));
    }

    private void shutdown() {
        synchronized (lock) {
            if (!started) return;
            started = false;
        }
        TelephonyLink.registerHandler(TelephonyLink.DOMAIN_STATUS, null);
        unregisterListeners();
    }

    private void rebindAndPublish() {
        synchronized (lock) {
            if (!started) return;
        }
        unregisterListeners();
        registerListeners();
        exec.execute(() -> publishAll(true));
    }

    private TelephonyManager activeTelephonyManager() {
        TelephonyManager tm = app.getSystemService(TelephonyManager.class);
        if (tm == null) return null;
        int subId = SubscriptionManager.getDefaultDataSubscriptionId();
        if (!SubscriptionManager.isValidSubscriptionId(subId)) {
            subId = SubscriptionManager.getDefaultVoiceSubscriptionId();
        }
        if (SubscriptionManager.isValidSubscriptionId(subId)) {
            return tm.createForSubscriptionId(subId);
        }
        return tm;
    }

    private void registerListeners() {
        TelephonyManager tm = activeTelephonyManager();
        if (tm != null && Build.VERSION.SDK_INT >= 31) {
            registerApi31Callback(tm);
        }

        SubscriptionManager sm = app.getSystemService(SubscriptionManager.class);
        if (sm != null) {
            SubscriptionManager.OnSubscriptionsChangedListener listener =
                    new SubscriptionManager.OnSubscriptionsChangedListener() {
                        @Override
                        public void onSubscriptionsChanged() {
                            exec.execute(() -> publishAll(false));
                        }
                    };
            try {
                sm.addOnSubscriptionsChangedListener(exec, listener);
                synchronized (lock) {
                    subListener = listener;
                }
            } catch (SecurityException e) {
                Log.w(TAG, "Subscription listener requires READ_PHONE_STATE");
            }
        }

        BroadcastReceiver r = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                exec.execute(() -> publishAll(false));
            }
        };
        IntentFilter f = new IntentFilter();
        f.addAction(Intent.ACTION_AIRPLANE_MODE_CHANGED);
        f.addAction("android.intent.action.ACTION_DEFAULT_DATA_SUBSCRIPTION_CHANGED");
        f.addAction("android.intent.action.ACTION_DEFAULT_VOICE_SUBSCRIPTION_CHANGED");
        if (Build.VERSION.SDK_INT >= 33) {
            app.registerReceiver(r, f, Context.RECEIVER_NOT_EXPORTED);
        } else {
            app.registerReceiver(r, f);
        }
        synchronized (lock) {
            receiver = r;
        }
    }

    private void registerApi31Callback(TelephonyManager tm) {
        if (Build.VERSION.SDK_INT < 31) return;
        class Callback extends TelephonyCallback implements
                TelephonyCallback.SignalStrengthsListener,
                TelephonyCallback.ServiceStateListener,
                TelephonyCallback.DisplayInfoListener {
            @Override
            public void onSignalStrengthsChanged(SignalStrength s) {
                updateSignal(s);
            }

            @Override
            public void onServiceStateChanged(ServiceState ss) {
                updateServiceState(ss);
            }

            @Override
            public void onDisplayInfoChanged(TelephonyDisplayInfo info) {
                updateDisplayInfo(info);
            }
        }
        Callback cb = new Callback();
        try {
            tm.registerTelephonyCallback(exec, cb);
            synchronized (lock) {
                telephonyCallback = cb;
            }
        } catch (SecurityException e) {
            Log.w(TAG, "Full TelephonyCallback requires READ_PHONE_STATE; falling back to signal-only");
            class SignalOnly extends TelephonyCallback implements TelephonyCallback.SignalStrengthsListener {
                @Override
                public void onSignalStrengthsChanged(SignalStrength s) {
                    updateSignal(s);
                }
            }
            SignalOnly scb = new SignalOnly();
            try {
                tm.registerTelephonyCallback(exec, scb);
                synchronized (lock) {
                    telephonyCallback = scb;
                }
            } catch (SecurityException ignored) { }
        }
    }

    private void unregisterListeners() {
        Object cb;
        SubscriptionManager.OnSubscriptionsChangedListener sl;
        BroadcastReceiver r;
        synchronized (lock) {
            cb = telephonyCallback;
            telephonyCallback = null;
            sl = subListener;
            subListener = null;
            r = receiver;
            receiver = null;
        }
        if (cb != null && Build.VERSION.SDK_INT >= 31) {
            TelephonyManager tm = app.getSystemService(TelephonyManager.class);
            if (tm != null) {
                try {
                    tm.unregisterTelephonyCallback((TelephonyCallback) cb);
                } catch (RuntimeException ignored) { }
            }
        }
        if (sl != null) {
            SubscriptionManager sm = app.getSystemService(SubscriptionManager.class);
            if (sm != null) {
                try {
                    sm.removeOnSubscriptionsChangedListener(sl);
                } catch (RuntimeException ignored) { }
            }
        }
        if (r != null) {
            try {
                app.unregisterReceiver(r);
            } catch (IllegalArgumentException ignored) { }
        }
    }

    private void updateSignal(SignalStrength s) {
        if (s == null) return;
        int lvl = Math.max(0, Math.min(4, s.getLevel()));
        int measuredDbm = -120;
        if (Build.VERSION.SDK_INT >= 29) {
            List<CellSignalStrength> cells = s.getCellSignalStrengths();
            if (cells != null && !cells.isEmpty()) {
                int v = cells.get(0).getDbm();
                if (v < 0 && v > -150) measuredDbm = v;
            }
        }
        synchronized (lock) {
            bars = lvl;
            dbm = measuredDbm;
        }
        publishAll(false);
    }

    private void updateServiceState(ServiceState ss) {
        if (ss == null) return;
        synchronized (lock) {
            serviceState = ss.getState();
            roaming = ss.getRoaming();
            String alpha = ss.getOperatorAlphaShort();
            if (alpha == null || alpha.isEmpty()) alpha = ss.getOperatorAlphaLong();
            if (alpha != null) operatorAlpha = alpha;
            String num = ss.getOperatorNumeric();
            if (num != null) operatorNumeric = num;
        }
        publishAll(false);
    }

    private void updateDisplayInfo(TelephonyDisplayInfo info) {
        if (info == null) return;
        synchronized (lock) {
            networkType = info.getNetworkType();
            overrideNetworkType = info.getOverrideNetworkType();
        }
        publishAll(false);
    }

    @Override
    public void onFrame(int type, int flags, byte[] payload) {
        // Cellular status is host -> guest only.
    }

    @Override
    public void onGuestConnected() {
        exec.execute(() -> publishAll(true));
    }

    private boolean isAirplaneMode() {
        return Settings.Global.getInt(app.getContentResolver(),
                Settings.Global.AIRPLANE_MODE_ON, 0) != 0;
    }

    private boolean hasPerm(String p) {
        return app.checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED;
    }

    private void publishAll(boolean force) {
        TelephonyManager tm = activeTelephonyManager();
        boolean airplane = isAirplaneMode();

        int simState = TelephonyManager.SIM_STATE_UNKNOWN;
        String simOperator = "";
        String simOperatorName = "";
        String netOperator = "";
        String netOperatorName = "";
        String isoCountry = "";
        String phoneNumber = "";
        String iccid = "";
        int liveNetType;
        int liveOverride;
        int liveBars;
        int liveDbm;
        int liveServiceState;
        boolean liveRoaming;
        String cachedAlpha;
        String cachedNumeric;

        synchronized (lock) {
            liveNetType = networkType;
            liveOverride = overrideNetworkType;
            liveBars = bars;
            liveDbm = dbm;
            liveServiceState = serviceState;
            liveRoaming = roaming;
            cachedAlpha = operatorAlpha;
            cachedNumeric = operatorNumeric;
        }

        if (tm != null) {
            try { simState = tm.getSimState(); } catch (SecurityException ignored) { }
            try {
                String s = tm.getSimOperator();
                if (s != null) simOperator = s;
            } catch (SecurityException ignored) { }
            try {
                String s = tm.getSimOperatorName();
                if (s != null) simOperatorName = s;
            } catch (SecurityException ignored) { }
            try {
                String s = tm.getNetworkOperator();
                if (s != null) netOperator = s;
            } catch (SecurityException ignored) { }
            try {
                String s = tm.getNetworkOperatorName();
                if (s != null) netOperatorName = s;
            } catch (SecurityException ignored) { }
            try {
                String s = tm.getNetworkCountryIso();
                if (s == null || s.isEmpty()) s = tm.getSimCountryIso();
                if (s != null) isoCountry = s.toLowerCase(Locale.US);
            } catch (SecurityException ignored) { }
            if (liveNetType == TelephonyManager.NETWORK_TYPE_UNKNOWN && hasPerm(Manifest.permission.READ_PHONE_STATE)) {
                try {
                    liveNetType = tm.getDataNetworkType();
                } catch (SecurityException ignored) { }
            }
            if (liveBars == 0 && Build.VERSION.SDK_INT >= 28) {
                try {
                    SignalStrength ss = tm.getSignalStrength();
                    if (ss != null) {
                        liveBars = Math.max(0, Math.min(4, ss.getLevel()));
                    }
                } catch (SecurityException ignored) { }
            }
            if (hasPerm(Manifest.permission.READ_PHONE_NUMBERS)
                    || hasPerm(Manifest.permission.READ_PHONE_STATE)) {
                try {
                    SubscriptionManager sm = app.getSystemService(SubscriptionManager.class);
                    if (sm != null && Build.VERSION.SDK_INT >= 33) {
                        int subId = SubscriptionManager.getDefaultDataSubscriptionId();
                        if (!SubscriptionManager.isValidSubscriptionId(subId)) {
                            subId = SubscriptionManager.getDefaultVoiceSubscriptionId();
                        }
                        if (SubscriptionManager.isValidSubscriptionId(subId)) {
                            String num = sm.getPhoneNumber(subId);
                            if (num != null) phoneNumber = num;
                        }
                    }
                } catch (SecurityException ignored) { }
            }
        }

        // Enrich from SubscriptionManager when READ_PHONE_STATE is granted.
        if (hasPerm(Manifest.permission.READ_PHONE_STATE)) {
            SubscriptionManager sm = app.getSystemService(SubscriptionManager.class);
            if (sm != null) {
                try {
                    List<SubscriptionInfo> subs = sm.getActiveSubscriptionInfoList();
                    if (subs != null && !subs.isEmpty()) {
                        SubscriptionInfo chosen = subs.get(0);
                        int defSub = SubscriptionManager.getDefaultDataSubscriptionId();
                        for (SubscriptionInfo si : subs) {
                            if (si.getSubscriptionId() == defSub) {
                                chosen = si;
                                break;
                            }
                        }
                        if (chosen.getCarrierName() != null && chosen.getCarrierName().length() > 0) {
                            simOperatorName = chosen.getCarrierName().toString();
                        }
                        if (isoCountry.isEmpty() && chosen.getCountryIso() != null) {
                            isoCountry = chosen.getCountryIso().toLowerCase(Locale.US);
                        }
                        if (Build.VERSION.SDK_INT >= 29) {
                            String m = chosen.getMccString();
                            String n = chosen.getMncString();
                            if (m != null && n != null && simOperator.isEmpty()) {
                                simOperator = m + n;
                            }
                        }
                        if (chosen.getIccId() != null) iccid = chosen.getIccId();
                    }
                } catch (SecurityException ignored) { }
            }
        }

        boolean simPresent = simState != TelephonyManager.SIM_STATE_ABSENT
                && simState != TelephonyManager.SIM_STATE_UNKNOWN;
        boolean simReady = simState == TelephonyManager.SIM_STATE_READY;

        String numeric = !cachedNumeric.isEmpty() ? cachedNumeric
                : (!netOperator.isEmpty() ? netOperator : simOperator);
        String mcc = numeric.length() >= 3 ? numeric.substring(0, 3) : "";
        String mnc = numeric.length() > 3 ? numeric.substring(3) : "";

        String carrierName = !cachedAlpha.isEmpty() ? cachedAlpha
                : (!netOperatorName.isEmpty() ? netOperatorName : simOperatorName);
        if (carrierName.isEmpty() && simReady) carrierName = "Carrier";

        // Infer IN_SERVICE when TelephonyCallback ServiceState wasn't granted yet but SIM + network exist.
        boolean inService = !airplane && simReady && (
                liveServiceState == ServiceState.STATE_IN_SERVICE
                        || (!carrierName.isEmpty() && (liveBars > 0 || liveNetType != TelephonyManager.NETWORK_TYPE_UNKNOWN)));
        boolean emergencyOnly = !airplane && liveServiceState == ServiceState.STATE_EMERGENCY_ONLY;

        String ratName = mapNetworkType(liveNetType, liveOverride);
        boolean dataAttached = inService && !"NONE".equals(ratName);
        if (inService && liveBars == 0) {
            // Avoid showing 0 bars while genuinely registered and awaiting the first SignalStrength callback.
            liveBars = 2;
        }

        try {
            JSONObject simJson = new JSONObject();
            simJson.put("present", simPresent);
            simJson.put("ready", simReady);
            simJson.put("slot", 1);
            simJson.put("voiceReady", inService);
            simJson.put("dataReady", dataAttached);
            simJson.put("carrierName", carrierName);
            simJson.put("operatorName", carrierName);
            simJson.put("mcc", mcc);
            simJson.put("mnc", mnc);
            simJson.put("isoCountry", isoCountry.isEmpty() ? "us" : isoCountry);
            simJson.put("phoneNumber", phoneNumber);
            simJson.put("iccid", iccid);

            JSONObject sigJson = new JSONObject();
            sigJson.put("bars", inService ? liveBars : 0);
            sigJson.put("maxBars", 4);
            sigJson.put("dbm", liveDbm);
            sigJson.put("inService", inService);
            sigJson.put("emergencyOnly", emergencyOnly);
            sigJson.put("roaming", liveRoaming);
            sigJson.put("airplaneMode", airplane);

            JSONObject dataJson = new JSONObject();
            dataJson.put("attached", dataAttached);
            dataJson.put("cellularDataPossible", simReady && !airplane);
            dataJson.put("networkType", inService ? ratName : "NONE");
            dataJson.put("androidNetworkType", liveNetType);
            dataJson.put("overrideNetworkType", liveOverride);
            dataJson.put("roaming", liveRoaming);

            sendIfChanged(TelephonyLink.MSG_SIM_STATE, simJson, force, 0);
            sendIfChanged(TelephonyLink.MSG_SIGNAL_STATE, sigJson, force, 1);
            sendIfChanged(TelephonyLink.MSG_DATA_STATUS, dataJson, force, 2);
        } catch (JSONException e) {
            Log.e(TAG, "Failed to serialize cellular status", e);
        }
    }

    private void sendIfChanged(int msgType, JSONObject obj, boolean force, int slot) {
        String s = obj.toString();
        synchronized (lock) {
            String prev = slot == 0 ? lastSimJson : (slot == 1 ? lastSignalJson : lastDataJson);
            if (!force && s.equals(prev)) return;
            if (!TelephonyLink.sendJson(msgType, obj)) return;
            if (slot == 0) lastSimJson = s;
            else if (slot == 1) lastSignalJson = s;
            else lastDataJson = s;
        }
    }

    @SuppressWarnings("deprecation")
    private static String mapNetworkType(int netType, int overrideType) {
        if (Build.VERSION.SDK_INT >= 30) {
            if (overrideType == TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_NR_ADVANCED) {
                return "5G+";
            }
            if (overrideType == TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_NR_NSA) {
                return "5G";
            }
            if (overrideType == TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_LTE_ADVANCED_PRO
                    || overrideType == TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_LTE_CA) {
                return "LTE";
            }
        }
        switch (netType) {
            case TelephonyManager.NETWORK_TYPE_NR:
                return "5G";
            case TelephonyManager.NETWORK_TYPE_LTE:
            case TelephonyManager.NETWORK_TYPE_IWLAN:
                return "LTE";
            case TelephonyManager.NETWORK_TYPE_HSPAP:
                return "4G";
            case TelephonyManager.NETWORK_TYPE_UMTS:
            case TelephonyManager.NETWORK_TYPE_HSDPA:
            case TelephonyManager.NETWORK_TYPE_HSUPA:
            case TelephonyManager.NETWORK_TYPE_HSPA:
            case TelephonyManager.NETWORK_TYPE_EVDO_0:
            case TelephonyManager.NETWORK_TYPE_EVDO_A:
            case TelephonyManager.NETWORK_TYPE_EVDO_B:
            case TelephonyManager.NETWORK_TYPE_EHRPD:
                return "3G";
            case TelephonyManager.NETWORK_TYPE_EDGE:
                return "E";
            case TelephonyManager.NETWORK_TYPE_GPRS:
            case TelephonyManager.NETWORK_TYPE_CDMA:
            case TelephonyManager.NETWORK_TYPE_1xRTT:
                return "GPRS";
            default:
                return "NONE";
        }
    }
}
