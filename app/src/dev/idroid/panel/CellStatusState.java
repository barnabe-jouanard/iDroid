// SPDX-License-Identifier: GPL-3.0-or-later

package dev.idroid.panel;

import java.util.Locale;

/**
 * Pure-Java state machine for mirroring Android cellular status into iOS.
 *
 * Kept free of android.* imports so status transitions, permission gating, subscription
 * switching, mobile-data reporting, and zero-bar preservation are unit-tested on the host
 * (tests/android/CellStatusStateTest.java).
 */
final class CellStatusState {
    static final int INVALID_SUB_ID = -1;
    static final int UNKNOWN_BARS = -1;
    static final int DEFAULT_DBM = -120;

    // Matches android.telephony.ServiceState.STATE_*
    static final int SERVICE_IN_SERVICE = 0;
    static final int SERVICE_OUT_OF_SERVICE = 1;
    static final int SERVICE_EMERGENCY_ONLY = 2;
    static final int SERVICE_POWER_OFF = 3;

    // Matches android.telephony.TelephonyManager.SIM_STATE_*
    static final int SIM_STATE_UNKNOWN = 0;
    static final int SIM_STATE_ABSENT = 1;
    static final int SIM_STATE_READY = 5;

    // Matches android.telephony.TelephonyManager.NETWORK_TYPE_*
    static final int NETWORK_TYPE_UNKNOWN = 0;
    static final int NETWORK_TYPE_GPRS = 1;
    static final int NETWORK_TYPE_EDGE = 2;
    static final int NETWORK_TYPE_UMTS = 3;
    static final int NETWORK_TYPE_CDMA = 4;
    static final int NETWORK_TYPE_EVDO_0 = 5;
    static final int NETWORK_TYPE_EVDO_A = 6;
    static final int NETWORK_TYPE_1xRTT = 7;
    static final int NETWORK_TYPE_HSDPA = 8;
    static final int NETWORK_TYPE_HSUPA = 9;
    static final int NETWORK_TYPE_HSPA = 10;
    static final int NETWORK_TYPE_EVDO_B = 12;
    static final int NETWORK_TYPE_LTE = 13;
    static final int NETWORK_TYPE_EHRPD = 14;
    static final int NETWORK_TYPE_HSPAP = 15;
    static final int NETWORK_TYPE_IWLAN = 18;
    static final int NETWORK_TYPE_NR = 20;

    // Matches android.telephony.TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_*
    static final int OVERRIDE_NONE = 0;
    static final int OVERRIDE_LTE_CA = 1;
    static final int OVERRIDE_LTE_ADVANCED_PRO = 2;
    static final int OVERRIDE_NR_NSA = 3;
    static final int OVERRIDE_NR_NSA_MMWAVE = 4; // Android 11 (API 30)
    static final int OVERRIDE_NR_ADVANCED = 5;

    /** Raw synchronous TelephonyManager / Settings readings for the active subscription. */
    static final class PollReadings {
        boolean airplaneMode;
        int simState = SIM_STATE_UNKNOWN;
        String simOperator = "";
        String simOperatorName = "";
        String netOperator = "";
        String netOperatorName = "";
        String isoCountry = "";
        int polledNetworkType = NETWORK_TYPE_UNKNOWN;
        boolean hasPolledBars;
        int polledBars = UNKNOWN_BARS;
        boolean hasPolledMobileData;
        boolean polledMobileDataEnabled;
        int sdkInt = 31;
    }

    /** Normalized cellular snapshot sent to idroid-telephonyd (no real subscriber IDs). */
    static final class Snapshot {
        final boolean present;
        final boolean ready;
        final boolean dataReady;
        final String carrierName;
        final String operatorName;
        final String mcc;
        final String mnc;
        final String isoCountry;

        final int bars; // -1 = unknown, 0..4 = measured
        final int maxBars;
        final int dbm;
        final boolean inService;
        final boolean emergencyOnly;
        final boolean roaming;
        final boolean airplaneMode;

        final boolean dataAttached;
        final boolean cellularDataPossible;
        final boolean mobileDataEnabled;
        final String networkType;
        final int androidNetworkType;
        final int overrideNetworkType;

        Snapshot(boolean present, boolean ready, boolean dataReady,
                 String carrierName, String operatorName, String mcc, String mnc, String isoCountry,
                 int bars, int maxBars, int dbm, boolean inService, boolean emergencyOnly,
                 boolean roaming, boolean airplaneMode,
                 boolean dataAttached, boolean cellularDataPossible, boolean mobileDataEnabled,
                 String networkType, int androidNetworkType, int overrideNetworkType) {
            this.present = present;
            this.ready = ready;
            this.dataReady = dataReady;
            this.carrierName = carrierName;
            this.operatorName = operatorName;
            this.mcc = mcc;
            this.mnc = mnc;
            this.isoCountry = isoCountry;
            this.bars = bars;
            this.maxBars = maxBars;
            this.dbm = dbm;
            this.inService = inService;
            this.emergencyOnly = emergencyOnly;
            this.roaming = roaming;
            this.airplaneMode = airplaneMode;
            this.dataAttached = dataAttached;
            this.cellularDataPossible = cellularDataPossible;
            this.mobileDataEnabled = mobileDataEnabled;
            this.networkType = networkType;
            this.androidNetworkType = androidNetworkType;
            this.overrideNetworkType = overrideNetworkType;
        }

        static Snapshot unavailable() {
            return new Snapshot(
                    false, false, false,
                    "", "", "", "", "us",
                    UNKNOWN_BARS, 4, DEFAULT_DBM, false, false,
                    false, false,
                    false, false, false,
                    "NONE", NETWORK_TYPE_UNKNOWN, OVERRIDE_NONE);
        }
    }

    private boolean permissionGranted;
    private int activeSubId = INVALID_SUB_ID;
    private long generation;

    // Subscription-scoped cached readings (cleared on subscription switch or permission loss)
    private boolean hasSignal;
    private int bars = UNKNOWN_BARS;
    private int dbm = DEFAULT_DBM;
    private boolean hasServiceState;
    private int serviceState = SERVICE_OUT_OF_SERVICE;
    private boolean roaming;
    private String operatorAlpha = "";
    private String operatorNumeric = "";
    private int networkType = NETWORK_TYPE_UNKNOWN;
    private int overrideNetworkType = OVERRIDE_NONE;
    private boolean hasDisplayInfo;
    private boolean hasMobileDataCallback;
    private boolean mobileDataCallbackEnabled;

    /** API 26-compatible equivalent of SubscriptionManager.isValidSubscriptionId (API 29+). */
    static boolean isValidSubId(int subId) {
        return subId >= 0 && subId != INVALID_SUB_ID;
    }

    boolean isPermissionGranted() {
        return permissionGranted;
    }

    int activeSubId() {
        return activeSubId;
    }

    long generation() {
        return generation;
    }

    /**
     * Updates permission state. When permission is revoked/absent, invalidates all active
     * callbacks (bumping generation) and clears all cached subscription data.
     */
    boolean setPermissionGranted(boolean granted) {
        if (permissionGranted == granted) return false;
        permissionGranted = granted;
        if (!granted) {
            generation++;
            activeSubId = INVALID_SUB_ID;
            clearSubscriptionState();
        }
        return true;
    }

    /**
     * Switches to a new active subscription ID, bumping generation so late callbacks from the
     * previous subscription are ignored and resetting all subscription-specific cached state.
     */
    long switchSubscription(int newSubId) {
        activeSubId = newSubId;
        generation++;
        clearSubscriptionState();
        return generation;
    }

    /** Resets everything on shutdown. */
    void reset() {
        permissionGranted = false;
        activeSubId = INVALID_SUB_ID;
        generation++;
        clearSubscriptionState();
    }

    private void clearSubscriptionState() {
        hasSignal = false;
        bars = UNKNOWN_BARS;
        dbm = DEFAULT_DBM;
        hasServiceState = false;
        serviceState = SERVICE_OUT_OF_SERVICE;
        roaming = false;
        operatorAlpha = "";
        operatorNumeric = "";
        networkType = NETWORK_TYPE_UNKNOWN;
        overrideNetworkType = OVERRIDE_NONE;
        hasDisplayInfo = false;
        hasMobileDataCallback = false;
        mobileDataCallbackEnabled = false;
    }

    private boolean matchesCallback(int subId, long gen) {
        return permissionGranted && gen == generation && subId == activeSubId;
    }

    boolean onSignalStrength(int subId, long gen, int level, int measuredDbm) {
        if (!matchesCallback(subId, gen)) return false;
        hasSignal = true;
        bars = Math.max(0, Math.min(4, level));
        dbm = (measuredDbm < 0 && measuredDbm > -150) ? measuredDbm : DEFAULT_DBM;
        return true;
    }

    boolean onServiceState(int subId, long gen, int state, boolean isRoaming,
                           String alphaShort, String alphaLong, String numeric) {
        if (!matchesCallback(subId, gen)) return false;
        hasServiceState = true;
        serviceState = state;
        roaming = isRoaming;
        String alpha = (alphaShort != null && !alphaShort.isEmpty()) ? alphaShort : alphaLong;
        operatorAlpha = alpha != null ? alpha : "";
        operatorNumeric = numeric != null ? numeric : "";
        return true;
    }

    boolean onDisplayInfo(int subId, long gen, int netType, int overrideType) {
        if (!matchesCallback(subId, gen)) return false;
        hasDisplayInfo = true;
        networkType = netType;
        overrideNetworkType = overrideType;
        return true;
    }

    /**
     * Fallback for PhoneStateListener.onDataConnectionStateChanged on API 26-30.
     * Once TelephonyDisplayInfo has reported (API 30+), avoid overwriting a live 5G override
     * with OVERRIDE_NONE.
     */
    boolean onDataConnectionNetworkType(int subId, long gen, int netType) {
        if (!matchesCallback(subId, gen)) return false;
        if (hasDisplayInfo) return false;
        networkType = netType;
        overrideNetworkType = OVERRIDE_NONE;
        return true;
    }

    boolean onMobileDataState(int subId, long gen, boolean enabled) {
        if (!matchesCallback(subId, gen)) return false;
        hasMobileDataCallback = true;
        mobileDataCallbackEnabled = enabled;
        return true;
    }

    Snapshot buildSnapshot(PollReadings poll) {
        if (!permissionGranted || poll == null) {
            return Snapshot.unavailable();
        }

        boolean airplane = poll.airplaneMode;
        boolean simPresent = poll.simState != SIM_STATE_ABSENT && poll.simState != SIM_STATE_UNKNOWN;
        boolean simReady = poll.simState == SIM_STATE_READY;

        String simOp = nonNull(poll.simOperator);
        String simOpName = nonNull(poll.simOperatorName);
        String netOp = nonNull(poll.netOperator);
        String netOpName = nonNull(poll.netOperatorName);
        String iso = nonNull(poll.isoCountry).toLowerCase(Locale.US);

        String numeric = !operatorNumeric.isEmpty() ? operatorNumeric
                : (!netOp.isEmpty() ? netOp : simOp);
        String mcc = numeric.length() >= 3 ? numeric.substring(0, 3) : "";
        String mnc = numeric.length() > 3 ? numeric.substring(3) : "";

        String carrierName = !operatorAlpha.isEmpty() ? operatorAlpha
                : (!netOpName.isEmpty() ? netOpName : simOpName);
        if (carrierName.isEmpty() && simReady) carrierName = "Carrier";

        int liveNetType = networkType != NETWORK_TYPE_UNKNOWN ? networkType : poll.polledNetworkType;
        int liveOverride = overrideNetworkType;

        boolean knownSignal = hasSignal || poll.hasPolledBars;
        int liveBars = hasSignal ? bars
                : (poll.hasPolledBars ? Math.max(0, Math.min(4, poll.polledBars)) : UNKNOWN_BARS);

        // Preserve explicit ServiceState once received; only infer registration while unknown.
        boolean inService;
        boolean emergencyOnly;
        if (airplane) {
            inService = false;
            emergencyOnly = false;
        } else if (hasServiceState) {
            inService = simReady && serviceState == SERVICE_IN_SERVICE;
            emergencyOnly = serviceState == SERVICE_EMERGENCY_ONLY;
        } else {
            emergencyOnly = false;
            inService = simReady && !carrierName.isEmpty()
                    && ((knownSignal && liveBars > 0)
                        || (liveNetType != NETWORK_TYPE_UNKNOWN && liveNetType != NETWORK_TYPE_IWLAN));
        }

        // Preserve Android's actual mobile data toggle independently of SIM readiness/registration.
        boolean mobileDataEnabled = poll.hasPolledMobileData
                ? poll.polledMobileDataEnabled
                : (hasMobileDataCallback && mobileDataCallbackEnabled);

        String ratName = mapNetworkType(liveNetType, liveOverride, poll.sdkInt);
        boolean dataPossible = simReady && !airplane && inService && mobileDataEnabled;
        boolean dataAttached = dataPossible && !"NONE".equals(ratName);

        // Preserve measured 0..4 verbatim; report -1 only when unknown or out of service.
        int reportedBars = inService ? (knownSignal ? liveBars : UNKNOWN_BARS) : 0;

        return new Snapshot(
                simPresent,
                simReady,
                dataAttached,
                carrierName,
                carrierName,
                mcc,
                mnc,
                iso.isEmpty() ? "us" : iso,
                reportedBars,
                4,
                dbm,
                inService,
                emergencyOnly,
                inService && roaming,
                airplane,
                dataAttached,
                dataPossible,
                mobileDataEnabled,
                dataAttached ? ratName : "NONE",
                liveNetType,
                liveOverride);
    }

    static String mapNetworkType(int netType, int overrideType, int sdkInt) {
        if (netType == NETWORK_TYPE_IWLAN) {
            // IWLAN carries IMS/Wi-Fi calling over Wi-Fi rather than cellular data.
            return "NONE";
        }
        if (sdkInt >= 30) {
            if (overrideType == OVERRIDE_NR_NSA_MMWAVE || overrideType == OVERRIDE_NR_ADVANCED) {
                return "5G+";
            }
            if (overrideType == OVERRIDE_NR_NSA) return "5G";
            if (overrideType == OVERRIDE_LTE_ADVANCED_PRO || overrideType == OVERRIDE_LTE_CA) {
                return "LTE";
            }
        }
        switch (netType) {
            case NETWORK_TYPE_NR:
                return "5G";
            case NETWORK_TYPE_LTE:
                return "LTE";
            case NETWORK_TYPE_HSPAP:
                return "4G";
            case NETWORK_TYPE_UMTS:
            case NETWORK_TYPE_HSDPA:
            case NETWORK_TYPE_HSUPA:
            case NETWORK_TYPE_HSPA:
            case NETWORK_TYPE_EVDO_0:
            case NETWORK_TYPE_EVDO_A:
            case NETWORK_TYPE_EVDO_B:
            case NETWORK_TYPE_EHRPD:
                return "3G";
            case NETWORK_TYPE_EDGE:
                return "E";
            case NETWORK_TYPE_GPRS:
            case NETWORK_TYPE_CDMA:
            case NETWORK_TYPE_1xRTT:
                return "GPRS";
            default:
                return "NONE";
        }
    }

    private static String nonNull(String s) {
        return s != null ? s : "";
    }
}
