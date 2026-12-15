// SPDX-License-Identifier: GPL-3.0-or-later

package dev.idroid.panel;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Person;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.IBinder;
import android.telecom.Call;
import android.telecom.CallAudioState;
import android.telecom.CallEndpoint;
import android.telecom.InCallService;
import android.util.Log;

import java.util.List;

/**
 * Android Telecom InCallService enabling iDroid to hold RoleManager.ROLE_DIALER so that
 * real cellular calls route cleanly into iOS's native InCallService.app / MobilePhone.app
 * without Android's stock Phone overlay popping up over iOS.
 */
public final class TelephonyInCallService extends InCallService {
    private static final String TAG = "iDroidInCall";
    private static final String CHANNEL_INCOMING = "incoming_calls";
    private static final String CHANNEL_ONGOING = "ongoing_calls";
    private static final int NOTIF_ID = 41;

    static final String ACTION_ANSWER = "dev.idroid.panel.CALL_ANSWER";
    static final String ACTION_DECLINE = "dev.idroid.panel.CALL_DECLINE";
    static final String ACTION_END = "dev.idroid.panel.CALL_END";
    static final String EXTRA_UUID = "uuid";

    @Override
    public void onCreate() {
        super.onCreate();
        ensureChannels();
        CallLink.attachService(this);
    }

    @Override
    public IBinder onBind(Intent intent) {
        CallLink.attachService(this);
        return super.onBind(intent);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && intent.getAction() != null) {
            String uuid = intent.getStringExtra(EXTRA_UUID);
            if (ACTION_ANSWER.equals(intent.getAction())) {
                CallLink.answerCall(uuid);
            } else if (ACTION_DECLINE.equals(intent.getAction())) {
                CallLink.rejectOrEndCall(uuid, true);
            } else if (ACTION_END.equals(intent.getAction())) {
                CallLink.rejectOrEndCall(uuid, false);
            }
        }
        return START_NOT_STICKY;
    }

    @Override
    public boolean onUnbind(Intent intent) {
        clearNotifications();
        CallLink.detachService(this);
        return super.onUnbind(intent);
    }

    @Override
    public void onDestroy() {
        clearNotifications();
        CallLink.detachService(this);
        super.onDestroy();
    }

    @Override
    public void onCallAdded(Call call) {
        super.onCallAdded(call);
        Log.i(TAG, "onCallAdded");
        CallLink.onCallAdded(this, call);
    }

    @Override
    public void onCallRemoved(Call call) {
        super.onCallRemoved(call);
        Log.i(TAG, "onCallRemoved");
        CallLink.onCallRemoved(call);
    }

    @Override
    public void onAvailableCallEndpointsChanged(List<CallEndpoint> availableEndpoints) {
        super.onAvailableCallEndpointsChanged(availableEndpoints);
        CallLink.onAvailableEndpointsChanged(availableEndpoints);
    }

    @Override
    public void onCallEndpointChanged(CallEndpoint callEndpoint) {
        super.onCallEndpointChanged(callEndpoint);
        CallLink.onActiveEndpointChanged(callEndpoint);
    }

    @Override
    public void onMuteStateChanged(boolean isMuted) {
        super.onMuteStateChanged(isMuted);
        CallLink.onMuteStateChanged(isMuted);
    }

    @Override
    @SuppressWarnings("deprecation")
    public void onCallAudioStateChanged(CallAudioState audioState) {
        super.onCallAudioStateChanged(audioState);
        CallLink.onLegacyAudioStateChanged(audioState);
    }

    private void ensureChannels() {
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm == null) return;
        // Silent high-importance channel: when iOS is running, iOS plays its own native ringtone.
        NotificationChannel incoming = new NotificationChannel(
                CHANNEL_INCOMING, getString(R.string.telephony_channel_incoming),
                NotificationManager.IMPORTANCE_HIGH);
        incoming.setSound(null, null);
        incoming.enableVibration(false);
        nm.createNotificationChannel(incoming);

        NotificationChannel ongoing = new NotificationChannel(
                CHANNEL_ONGOING, getString(R.string.telephony_channel_ongoing),
                NotificationManager.IMPORTANCE_LOW);
        ongoing.setSound(null, null);
        nm.createNotificationChannel(ongoing);
    }

    void showIncomingNotification(CallLink.TrackedCall tc, boolean iosRunning) {
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm == null) return;
        String caller = (tc.displayName != null && !tc.displayName.isEmpty())
                ? tc.displayName
                : (tc.handle != null && !tc.handle.isEmpty() ? tc.handle : getString(R.string.telephony_unknown_caller));

        Intent uiIntent = iosRunning
                ? new Intent(this, MainActivity.class).setAction(MainActivity.ACTION_INCOMING_CALL)
                : new Intent(this, FallbackCallActivity.class);
        uiIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        PendingIntent fullScreen = PendingIntent.getActivity(this, 100, uiIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        PendingIntent answerPi = PendingIntent.getService(this, 101,
                new Intent(this, TelephonyInCallService.class)
                        .setAction(ACTION_ANSWER).putExtra(EXTRA_UUID, tc.uuid),
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        PendingIntent declinePi = PendingIntent.getService(this, 102,
                new Intent(this, TelephonyInCallService.class)
                        .setAction(ACTION_DECLINE).putExtra(EXTRA_UUID, tc.uuid),
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        Notification.Builder base = new Notification.Builder(this, CHANNEL_INCOMING)
                .setSmallIcon(R.drawable.ic_launcher_monochrome)
                .setContentTitle(caller)
                .setContentText(getString(R.string.telephony_incoming_call))
                .setCategory(Notification.CATEGORY_CALL)
                .setOngoing(true)
                .setContentIntent(fullScreen)
                .setFullScreenIntent(fullScreen, true);

        Notification plainFallback = new Notification.Builder(this, CHANNEL_INCOMING)
                .setSmallIcon(R.drawable.ic_launcher_monochrome)
                .setContentTitle(caller)
                .setContentText(getString(R.string.telephony_incoming_call))
                .setCategory(Notification.CATEGORY_CALL)
                .setOngoing(true)
                .setContentIntent(fullScreen)
                .setFullScreenIntent(fullScreen, true)
                .addAction(new Notification.Action.Builder(null, getString(R.string.telephony_decline), declinePi).build())
                .addAction(new Notification.Action.Builder(null, getString(R.string.telephony_answer), answerPi).build())
                .build();

        if (Build.VERSION.SDK_INT >= 31) {
            Person person = new Person.Builder().setName(caller).setImportant(true).build();
            base.setStyle(Notification.CallStyle.forIncomingCall(person, declinePi, answerPi));
            postCallNotification(base.build(), plainFallback);
        } else {
            postCallNotification(plainFallback, plainFallback);
        }
    }

    void showOngoingNotification(CallLink.TrackedCall tc, boolean iosRunning) {
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm == null) return;
        String caller = (tc.displayName != null && !tc.displayName.isEmpty())
                ? tc.displayName
                : (tc.handle != null && !tc.handle.isEmpty() ? tc.handle : getString(R.string.telephony_unknown_caller));

        Intent uiIntent = iosRunning
                ? new Intent(this, MainActivity.class)
                : new Intent(this, FallbackCallActivity.class);
        uiIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        PendingIntent openPi = PendingIntent.getActivity(this, 103, uiIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        PendingIntent endPi = PendingIntent.getService(this, 104,
                new Intent(this, TelephonyInCallService.class)
                        .setAction(ACTION_END).putExtra(EXTRA_UUID, tc.uuid),
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        Notification plainFallback = new Notification.Builder(this, CHANNEL_ONGOING)
                .setSmallIcon(R.drawable.ic_launcher_monochrome)
                .setContentTitle(caller)
                .setContentText(getString(R.string.telephony_ongoing_call))
                .setCategory(Notification.CATEGORY_CALL)
                .setOngoing(true)
                .setContentIntent(openPi)
                .addAction(new Notification.Action.Builder(null, getString(R.string.telephony_end_call), endPi).build())
                .build();

        if (Build.VERSION.SDK_INT >= 31) {
            Person person = new Person.Builder().setName(caller).setImportant(true).build();
            Notification callStyle = new Notification.Builder(this, CHANNEL_ONGOING)
                    .setSmallIcon(R.drawable.ic_launcher_monochrome)
                    .setContentTitle(caller)
                    .setContentText(getString(R.string.telephony_ongoing_call))
                    .setCategory(Notification.CATEGORY_CALL)
                    .setOngoing(true)
                    .setContentIntent(openPi)
                    .setStyle(Notification.CallStyle.forOngoingCall(person, endPi))
                    .build();
            postCallNotification(callStyle, plainFallback);
        } else {
            postCallNotification(plainFallback, plainFallback);
        }
    }

    private void postCallNotification(Notification preferred, Notification plainFallback) {
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(NOTIF_ID, preferred, ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL);
            } else {
                startForeground(NOTIF_ID, preferred);
            }
            return;
        } catch (RuntimeException e) {
            Log.w(TAG, "startForeground(phoneCall) unavailable; falling back to plain notification", e);
        }
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm != null) {
            try {
                nm.notify(NOTIF_ID, plainFallback);
            } catch (RuntimeException e) {
                Log.w(TAG, "Cannot post fallback call notification", e);
            }
        }
    }

    void clearNotifications() {
        try {
            stopForeground(STOP_FOREGROUND_REMOVE);
        } catch (RuntimeException ignored) { }
        NotificationManager nm = getSystemService(NotificationManager.class);
        if (nm != null) nm.cancel(NOTIF_ID);
    }
}
