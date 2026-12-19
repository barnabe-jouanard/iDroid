// SPDX-License-Identifier: GPL-3.0-or-later
package dev.idroid.panel;

/** Covers permission gating, mobile-data reporting, SIM switching, service states, and 0-bar signal. */
public final class CellStatusStateTest {
    private static void check(boolean cond, String msg) {
        if (!cond) throw new AssertionError(msg);
    }

    private static CellStatusState.PollReadings readyPoll() {
        CellStatusState.PollReadings p = new CellStatusState.PollReadings();
        p.simState = CellStatusState.SIM_STATE_READY;
        p.simOperator = "20820";
        p.simOperatorName = "CarrierA";
        p.netOperator = "20820";
        p.netOperatorName = "CarrierA";
        p.isoCountry = "fr";
        p.polledNetworkType = CellStatusState.NETWORK_TYPE_NR;
        p.hasPolledMobileData = true;
        p.polledMobileDataEnabled = true;
        p.sdkInt = 31;
        return p;
    }

    private static void testPermissionGatingAndRevocation() {
        CellStatusState st = new CellStatusState();
        // Permission denied at startup: callbacks ignored and snapshot unavailable.
        check(!st.onSignalStrength(1, 0, 4, -85), "callback accepted without permission");
        CellStatusState.Snapshot denied = st.buildSnapshot(readyPoll());
        check(!denied.present && !denied.ready && !denied.inService && !denied.emergencyOnly,
                "denied snapshot must be unavailable");
        check(denied.bars == CellStatusState.UNKNOWN_BARS, "denied bars must be -1");
        check(denied.carrierName.isEmpty(), "denied carrier must be empty");
        check(!denied.mobileDataEnabled && !denied.dataAttached, "denied data must be off");

        // Grant permission and receive live state.
        st.setPermissionGranted(true);
        long gen = st.switchSubscription(1);
        check(st.onServiceState(1, gen, CellStatusState.SERVICE_IN_SERVICE, false, "CarrierA", "CarrierA", "20820"),
                "service state should be accepted");
        check(st.onSignalStrength(1, gen, 4, -85), "signal should be accepted");
        CellStatusState.Snapshot live = st.buildSnapshot(readyPoll());
        check(live.present && live.ready && live.inService && live.bars == 4, "live snapshot should be active");

        // Revoke permission: clears state, invalidates generation, returns unavailable.
        st.setPermissionGranted(false);
        check(!st.onSignalStrength(1, gen, 3, -90), "stale callback after revocation must be rejected");
        CellStatusState.Snapshot revoked = st.buildSnapshot(readyPoll());
        check(!revoked.present && !revoked.ready && !revoked.inService && revoked.bars == CellStatusState.UNKNOWN_BARS,
                "revoked snapshot must be unavailable");
        check(revoked.carrierName.isEmpty() && !revoked.mobileDataEnabled, "revoked fields must be cleared");
    }

    private static void testMobileDataToggleIndependentOfRegistration() {
        CellStatusState st = new CellStatusState();
        st.setPermissionGranted(true);
        long gen = st.switchSubscription(1);
        st.onServiceState(1, gen, CellStatusState.SERVICE_IN_SERVICE, false, "CarrierA", "CarrierA", "20820");
        st.onSignalStrength(1, gen, 4, -85);
        st.onDisplayInfo(1, gen, CellStatusState.NETWORK_TYPE_NR, CellStatusState.OVERRIDE_NONE);

        // Mobile data disabled while SIM is ready and registered.
        CellStatusState.PollReadings offPoll = readyPoll();
        offPoll.polledMobileDataEnabled = false;
        CellStatusState.Snapshot off = st.buildSnapshot(offPoll);
        check(off.present && off.ready && off.inService && off.bars == 4,
                "voice/signal status must stay live when mobile data is disabled");
        check(!off.mobileDataEnabled && !off.dataAttached && !off.cellularDataPossible,
                "mobile data off must clear mobileDataEnabled, dataAttached, and cellularDataPossible");
        check("NONE".equals(off.networkType), "data badge must be NONE when mobile data is off");

        // Re-enable mobile data -> attached & 5G restored.
        CellStatusState.PollReadings onPoll = readyPoll();
        onPoll.polledMobileDataEnabled = true;
        CellStatusState.Snapshot on = st.buildSnapshot(onPoll);
        check(on.mobileDataEnabled && on.dataAttached && on.cellularDataPossible,
                "mobile data on must restore attachment");
        check("5G".equals(on.networkType), "networkType should be 5G");

        // Callback-only mobile data state when synchronous poll is unavailable.
        CellStatusState.PollReadings unknownPoll = readyPoll();
        unknownPoll.hasPolledMobileData = false;
        st.onMobileDataState(1, gen, false);
        check(!st.buildSnapshot(unknownPoll).mobileDataEnabled, "callback mobileData=false must apply");
        st.onMobileDataState(1, gen, true);
        check(st.buildSnapshot(unknownPoll).mobileDataEnabled, "callback mobileData=true must apply");
    }

    private static void testSubscriptionSwitchResetsAndRejectsStaleCallbacks() {
        CellStatusState st = new CellStatusState();
        st.setPermissionGranted(true);
        long gen1 = st.switchSubscription(1);
        st.onServiceState(1, gen1, CellStatusState.SERVICE_IN_SERVICE, true, "SimOne", "SimOne", "20820");
        st.onSignalStrength(1, gen1, 4, -82);
        st.onDisplayInfo(1, gen1, CellStatusState.NETWORK_TYPE_NR, CellStatusState.OVERRIDE_NR_ADVANCED);
        st.onMobileDataState(1, gen1, true);

        // Switch default data subscription to SIM 2.
        long gen2 = st.switchSubscription(2);
        check(gen2 > gen1 && st.activeSubId() == 2, "generation must advance on SIM switch");

        // Late callbacks from SIM 1 (or old generation) must be ignored.
        check(!st.onSignalStrength(1, gen1, 4, -80), "late SIM 1 signal must be ignored");
        check(!st.onServiceState(1, gen1, CellStatusState.SERVICE_IN_SERVICE, true, "SimOne", "SimOne", "20820"),
                "late SIM 1 service state must be ignored");
        check(!st.onDisplayInfo(2, gen1, CellStatusState.NETWORK_TYPE_NR, CellStatusState.OVERRIDE_NR_ADVANCED),
                "stale generation on SIM 2 must be ignored");
        check(!st.onMobileDataState(1, gen1, true), "late SIM 1 mobile data callback must be ignored");

        // SIM 2 poll without SIM 2 callbacks yet must NOT retain SIM 1's operator, roaming, bars, or 5G+.
        CellStatusState.PollReadings sim2Poll = new CellStatusState.PollReadings();
        sim2Poll.simState = CellStatusState.SIM_STATE_READY;
        sim2Poll.simOperator = "310410";
        sim2Poll.simOperatorName = "SimTwo";
        sim2Poll.polledNetworkType = CellStatusState.NETWORK_TYPE_LTE;
        sim2Poll.hasPolledMobileData = true;
        sim2Poll.polledMobileDataEnabled = true;
        sim2Poll.sdkInt = 31;

        CellStatusState.Snapshot s2 = st.buildSnapshot(sim2Poll);
        check("SimTwo".equals(s2.carrierName), "SIM 2 must not retain SIM 1 carrier name");
        check("310".equals(s2.mcc) && "410".equals(s2.mnc), "SIM 2 must not retain SIM 1 MCC/MNC");
        check(!s2.roaming, "SIM 2 must not retain SIM 1 roaming flag");
        check(s2.bars == CellStatusState.UNKNOWN_BARS, "SIM 2 must not retain SIM 1 bars");
        check("LTE".equals(s2.networkType), "SIM 2 must not retain SIM 1 5G+ override");
    }

    private static void testExplicitEmergencyAndOutOfServiceStates() {
        CellStatusState st = new CellStatusState();
        st.setPermissionGranted(true);
        long gen = st.switchSubscription(1);
        // Supply residual signal + LTE RAT before service-state loss.
        st.onSignalStrength(1, gen, 3, -95);
        st.onDisplayInfo(1, gen, CellStatusState.NETWORK_TYPE_LTE, CellStatusState.OVERRIDE_NONE);

        // Before ServiceState arrives, inference marks inService=true.
        CellStatusState.Snapshot inferred = st.buildSnapshot(readyPoll());
        check(inferred.inService && !inferred.emergencyOnly, "inferred registration before first ServiceState");

        // Explicit EMERGENCY_ONLY must NOT be overridden to inService even with ready SIM + 3 bars + LTE.
        st.onServiceState(1, gen, CellStatusState.SERVICE_EMERGENCY_ONLY, false, "CarrierA", "CarrierA", "20820");
        CellStatusState.Snapshot emerg = st.buildSnapshot(readyPoll());
        check(!emerg.inService && emerg.emergencyOnly, "explicit emergency-only must be preserved");
        check(emerg.bars == 0 && !emerg.dataAttached && !emerg.cellularDataPossible,
                "emergency-only must not report attached data or registered bars");
        check(emerg.mobileDataEnabled, "mobileDataEnabled stays independent of registration");

        // Explicit OUT_OF_SERVICE and POWER_OFF must stay out of service.
        st.onServiceState(1, gen, CellStatusState.SERVICE_OUT_OF_SERVICE, false, "", "", "");
        CellStatusState.Snapshot oos = st.buildSnapshot(readyPoll());
        check(!oos.inService && !oos.emergencyOnly && oos.bars == 0 && !oos.dataAttached,
                "explicit out-of-service must be preserved");

        st.onServiceState(1, gen, CellStatusState.SERVICE_POWER_OFF, false, "", "", "");
        CellStatusState.Snapshot pwr = st.buildSnapshot(readyPoll());
        check(!pwr.inService && !pwr.emergencyOnly && pwr.bars == 0 && !pwr.dataAttached,
                "explicit power-off must be preserved");

        // Airplane mode clears both inService and emergencyOnly.
        st.onServiceState(1, gen, CellStatusState.SERVICE_EMERGENCY_ONLY, false, "CarrierA", "CarrierA", "20820");
        CellStatusState.PollReadings airPoll = readyPoll();
        airPoll.airplaneMode = true;
        CellStatusState.Snapshot air = st.buildSnapshot(airPoll);
        check(air.airplaneMode && !air.inService && !air.emergencyOnly && !air.dataAttached,
                "airplane mode must clear service and data");
    }

    private static void testMeasuredZeroBarsVsUnknown() {
        CellStatusState st = new CellStatusState();
        st.setPermissionGranted(true);
        long gen = st.switchSubscription(1);
        st.onServiceState(1, gen, CellStatusState.SERVICE_IN_SERVICE, false, "CarrierA", "CarrierA", "20820");

        // Unknown initial signal -> -1 (distinct from measured 0).
        CellStatusState.PollReadings pollNoSig = readyPoll();
        pollNoSig.hasPolledBars = false;
        CellStatusState.Snapshot unknown = st.buildSnapshot(pollNoSig);
        check(unknown.inService && unknown.bars == CellStatusState.UNKNOWN_BARS,
                "unknown signal must report -1, got " + unknown.bars);

        // Polled 0 bars -> 0 (never bumped to 2).
        CellStatusState.PollReadings pollZero = readyPoll();
        pollZero.hasPolledBars = true;
        pollZero.polledBars = 0;
        CellStatusState.Snapshot polled0 = st.buildSnapshot(pollZero);
        check(polled0.inService && polled0.bars == 0, "polled 0 bars must stay 0, got " + polled0.bars);

        // Callback measured 0..4 preserved verbatim.
        for (int lvl = 0; lvl <= 4; lvl++) {
            st.onSignalStrength(1, gen, lvl, -115 + lvl * 8);
            CellStatusState.Snapshot s = st.buildSnapshot(pollNoSig);
            check(s.inService && s.bars == lvl, "measured level " + lvl + " became " + s.bars);
        }
    }

    private static void testRatMappingAcrossSdkLevels() {
        check("LTE".equals(CellStatusState.mapNetworkType(
                CellStatusState.NETWORK_TYPE_LTE, CellStatusState.OVERRIDE_NR_ADVANCED, 29)),
                "API 29 must ignore API 30+ override values");
        check("5G+".equals(CellStatusState.mapNetworkType(
                CellStatusState.NETWORK_TYPE_LTE, CellStatusState.OVERRIDE_NR_ADVANCED, 31)),
                "API 31 NR_ADVANCED should map to 5G+");
        check("5G".equals(CellStatusState.mapNetworkType(
                CellStatusState.NETWORK_TYPE_LTE, CellStatusState.OVERRIDE_NR_NSA, 30)),
                "API 30 NR_NSA should map to 5G");
        check("5G+".equals(CellStatusState.mapNetworkType(
                CellStatusState.NETWORK_TYPE_LTE, CellStatusState.OVERRIDE_NR_NSA_MMWAVE, 30)),
                "API 30 NR_NSA_MMWAVE (4) should map to 5G+");
        check("4G".equals(CellStatusState.mapNetworkType(
                CellStatusState.NETWORK_TYPE_HSPAP, CellStatusState.OVERRIDE_NONE, 26)),
                "HSPAP should map to 4G");
        check("3G".equals(CellStatusState.mapNetworkType(
                CellStatusState.NETWORK_TYPE_UMTS, CellStatusState.OVERRIDE_NONE, 26)),
                "UMTS should map to 3G");
        check("E".equals(CellStatusState.mapNetworkType(
                CellStatusState.NETWORK_TYPE_EDGE, CellStatusState.OVERRIDE_NONE, 26)),
                "EDGE should map to E");
        check("GPRS".equals(CellStatusState.mapNetworkType(
                CellStatusState.NETWORK_TYPE_GPRS, CellStatusState.OVERRIDE_NONE, 26)),
                "GPRS should map to GPRS");
        check("NONE".equals(CellStatusState.mapNetworkType(
                CellStatusState.NETWORK_TYPE_UNKNOWN, CellStatusState.OVERRIDE_NONE, 26)),
                "UNKNOWN should map to NONE");
        check("NONE".equals(CellStatusState.mapNetworkType(
                CellStatusState.NETWORK_TYPE_IWLAN, CellStatusState.OVERRIDE_NONE, 31)),
                "IWLAN must not map to LTE");
        check("NONE".equals(CellStatusState.mapNetworkType(
                CellStatusState.NETWORK_TYPE_IWLAN, CellStatusState.OVERRIDE_LTE_CA, 31)),
                "IWLAN with override must still map to NONE");
    }

    private static void testApi30DisplayOverrideAndSubIdValidation() {
        check(!CellStatusState.isValidSubId(CellStatusState.INVALID_SUB_ID), "INVALID_SUB_ID must be invalid");
        check(!CellStatusState.isValidSubId(-42), "negative subId must be invalid");
        check(CellStatusState.isValidSubId(0), "subId 0 must be valid");
        check(CellStatusState.isValidSubId(1), "subId 1 must be valid");

        // API 30: TelephonyDisplayInfo reports LTE + NR_NSA -> 5G; subsequent
        // onDataConnectionStateChanged(LTE) must NOT overwrite the live 5G override.
        CellStatusState st = new CellStatusState();
        st.setPermissionGranted(true);
        long gen = st.switchSubscription(1);
        st.onServiceState(1, gen, CellStatusState.SERVICE_IN_SERVICE, false, "CarrierA", "CarrierA", "20820");
        st.onSignalStrength(1, gen, 4, -85);

        CellStatusState.PollReadings api30Poll = readyPoll();
        api30Poll.sdkInt = 30;
        api30Poll.polledNetworkType = CellStatusState.NETWORK_TYPE_LTE;

        // Before display info arrives, data-connection fallback updates networkType.
        check(st.onDataConnectionNetworkType(1, gen, CellStatusState.NETWORK_TYPE_LTE),
                "pre-displayInfo data connection network type should be accepted");
        check("LTE".equals(st.buildSnapshot(api30Poll).networkType), "expected LTE before displayInfo");

        // DisplayInfo arrives with LTE + NR_NSA -> 5G.
        check(st.onDisplayInfo(1, gen, CellStatusState.NETWORK_TYPE_LTE, CellStatusState.OVERRIDE_NR_NSA),
                "API 30 displayInfo should be accepted");
        check("5G".equals(st.buildSnapshot(api30Poll).networkType), "API 30 NR_NSA must map to 5G");

        // Later data-connection callback must NOT clobber NR_NSA back to OVERRIDE_NONE (LTE).
        check(!st.onDataConnectionNetworkType(1, gen, CellStatusState.NETWORK_TYPE_LTE),
                "data connection callback must not clobber live displayInfo override");
        check("5G".equals(st.buildSnapshot(api30Poll).networkType),
                "5G override must stay preserved after data-connection callback");

        // Android 11 mmWave 5G (OVERRIDE_NR_NSA_MMWAVE = 4) over LTE -> 5G+, also preserved.
        check(st.onDisplayInfo(1, gen, CellStatusState.NETWORK_TYPE_LTE, CellStatusState.OVERRIDE_NR_NSA_MMWAVE),
                "API 30 mmWave displayInfo should be accepted");
        check("5G+".equals(st.buildSnapshot(api30Poll).networkType), "API 30 mmWave override must map to 5G+");
        check(!st.onDataConnectionNetworkType(1, gen, CellStatusState.NETWORK_TYPE_LTE),
                "data connection callback must not clobber live mmWave override");
        check("5G+".equals(st.buildSnapshot(api30Poll).networkType),
                "5G+ mmWave override must stay preserved after data-connection callback");
    }

    private static void testIwlanDoesNotAdvertiseLteOrDataAttached() {
        CellStatusState st = new CellStatusState();
        st.setPermissionGranted(true);
        long gen = st.switchSubscription(1);
        st.onServiceState(1, gen, CellStatusState.SERVICE_IN_SERVICE, false, "CarrierA", "CarrierA", "20820");
        st.onSignalStrength(1, gen, 3, -95);
        st.onDisplayInfo(1, gen, CellStatusState.NETWORK_TYPE_IWLAN, CellStatusState.OVERRIDE_NONE);

        CellStatusState.PollReadings poll = readyPoll();
        poll.polledNetworkType = CellStatusState.NETWORK_TYPE_IWLAN;
        poll.hasPolledMobileData = true;
        poll.polledMobileDataEnabled = true;

        CellStatusState.Snapshot snap = st.buildSnapshot(poll);
        check(snap.inService && snap.bars == 3, "IWLAN must preserve cellular voice registration and bars");
        check(snap.mobileDataEnabled && snap.cellularDataPossible,
                "IWLAN with mobile data enabled keeps cellularDataPossible=true");
        check(!snap.dataAttached && !snap.dataReady,
                "IWLAN must not falsely mark cellular data attached");
        check("NONE".equals(snap.networkType),
                "IWLAN must not advertise LTE badge, got " + snap.networkType);
    }

    public static void main(String[] args) {
        testPermissionGatingAndRevocation();
        testMobileDataToggleIndependentOfRegistration();
        testSubscriptionSwitchResetsAndRejectsStaleCallbacks();
        testExplicitEmergencyAndOutOfServiceStates();
        testMeasuredZeroBarsVsUnknown();
        testRatMappingAcrossSdkLevels();
        testApi30DisplayOverrideAndSubIdValidation();
        testIwlanDoesNotAdvertiseLteOrDataAttached();
        System.out.println("CellStatusState OK");
    }
}
