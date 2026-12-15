// SPDX-License-Identifier: GPL-3.0-or-later

package dev.idroid.panel;

import android.content.Context;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Process;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.util.Log;

import org.json.JSONObject;

import java.io.EOFException;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Shared Android <-> iOS telephony transport over <home>/telephony.sock (/dev/idroid-telephony).
 * Multiplexes length-prefixed 'IDTL' frames (guest/telephony/protocol.h) across:
 *   - 0x01xx: Cellular status (CellStatusMonitor -> SpringBoard Status Bar & Control Center)
 *   - 0x03xx: Voice calls (CallLink / TelephonyInCallService <-> CallKit)
 */
final class TelephonyLink {
    private static final String TAG = "iDroidTelephony";

    static final int MAGIC = 0x4C544449; // 'IDTL'
    static final int PROTOCOL_VERSION = 1;
    static final int HEADER_SIZE = 12;
    static final int MAX_PAYLOAD = 256 * 1024;

    static final int DOMAIN_MASK = 0xFF00;
    static final int DOMAIN_SESSION = 0x0000;
    static final int DOMAIN_STATUS = 0x0100;
    static final int DOMAIN_CALL = 0x0300;

    // 0x00xx: Session
    static final int MSG_HELLO = 0x0001;
    static final int MSG_REQUEST_SNAPSHOT = 0x0002;

    // 0x01xx: Cellular status (Host -> Guest)
    static final int MSG_SIM_STATE = 0x0101;
    static final int MSG_SIGNAL_STATE = 0x0102;
    static final int MSG_DATA_STATUS = 0x0103;

    // 0x03xx: Voice calls (Bidirectional)
    static final int MSG_CALL_SNAPSHOT = 0x0300;
    static final int MSG_CALL_INCOMING = 0x0301;
    static final int MSG_CALL_STATE = 0x0302;
    static final int MSG_AUDIO_ENDPOINTS = 0x0303;
    static final int MSG_CALL_DIAL = 0x0310;
    static final int MSG_CALL_ANSWER = 0x0311;
    static final int MSG_CALL_REJECT = 0x0312;
    static final int MSG_CALL_END = 0x0313;
    static final int MSG_CALL_HOLD = 0x0314;
    static final int MSG_CALL_MUTE = 0x0315;
    static final int MSG_CALL_DTMF = 0x0316;
    static final int MSG_CALL_SET_AUDIO_ENDPOINT = 0x0317;
    static final int MSG_CALL_SILENCE_RINGER = 0x0318;

    interface FrameHandler {
        /** Invoked on the socket reader thread when a frame for this domain arrives. */
        void onFrame(int type, int flags, byte[] payload);

        /** Invoked whenever idroid-telephonyd connects or asks for a full snapshot. */
        void onGuestConnected();

        /** Invoked when idroid-telephonyd disconnects. */
        default void onGuestDisconnected() { }
    }

    private static final Object stateLock = new Object();
    private static final Object writeLock = new Object();
    private static final ConcurrentHashMap<Integer, FrameHandler> handlers = new ConcurrentHashMap<>();
    private static final ExecutorService notifyExec = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "telephony-notify");
        t.setDaemon(true);
        return t;
    });

    private static boolean started;
    private static int sessionGen;
    private static LocalSocket boundSocket;
    private static LocalSocket activeClient;
    private static OutputStream activeOut;

    private TelephonyLink() { }

    static File socketPath(Context c) {
        return new File(Device.PHONE.home(c), "telephony.sock");
    }

    static void registerHandler(int domainMask, FrameHandler handler) {
        if (handler == null) {
            handlers.remove(domainMask & DOMAIN_MASK);
            return;
        }
        handlers.put(domainMask & DOMAIN_MASK, handler);
        if (isGuestConnected()) {
            notifyExec.execute(handler::onGuestConnected);
        }
    }

    static boolean isGuestConnected() {
        synchronized (stateLock) {
            return activeClient != null;
        }
    }

    static void start(Context c) {
        Context app = c.getApplicationContext();
        final int gen;
        final LocalSocket socket;
        final LocalServerSocket server;
        final File path = socketPath(app);
        synchronized (stateLock) {
            if (started) return;
            File parent = path.getParentFile();
            if (parent != null) parent.mkdirs();
            path.delete();
            socket = new LocalSocket(LocalSocket.SOCKET_STREAM);
            try {
                socket.bind(new LocalSocketAddress(path.getPath(), LocalSocketAddress.Namespace.FILESYSTEM));
                server = new LocalServerSocket(socket.getFileDescriptor());
            } catch (IOException e) {
                try { socket.close(); } catch (IOException ignored) { }
                Log.e(TAG, "Cannot bind " + path, e);
                return;
            }
            started = true;
            gen = ++sessionGen;
            boundSocket = socket;
        }

        CellStatusMonitor.start(app);

        Thread acceptThread = new Thread(() -> acceptLoop(server, socket, path, gen), "telephony-accept");
        acceptThread.setDaemon(true);
        acceptThread.start();
        Log.i(TAG, "Listening on " + path);
    }

    static void stop() {
        LocalSocket listener;
        LocalSocket client;
        synchronized (stateLock) {
            if (!started) return;
            started = false;
            sessionGen++;
            listener = boundSocket;
            boundSocket = null;
            client = activeClient;
            activeClient = null;
            activeOut = null;
        }
        CellStatusMonitor.stop();
        if (listener != null) {
            try {
                Os.shutdown(listener.getFileDescriptor(), OsConstants.SHUT_RDWR);
            } catch (ErrnoException ignored) { }
        }
        closeQuietly(client);
    }

    static boolean sendJson(int type, JSONObject json) {
        byte[] bytes = (json == null ? "{}" : json.toString()).getBytes(StandardCharsets.UTF_8);
        return sendFrame(type, 0, bytes);
    }

    static boolean sendFrame(int type, int flags, byte[] payload) {
        byte[] body = payload != null ? payload : new byte[0];
        if (body.length > MAX_PAYLOAD) {
            Log.w(TAG, "Dropping oversized frame type=0x" + Integer.toHexString(type) + " len=" + body.length);
            return false;
        }
        ByteBuffer buf = ByteBuffer.allocate(HEADER_SIZE + body.length).order(ByteOrder.LITTLE_ENDIAN);
        buf.putInt(MAGIC);
        buf.putShort((short) (type & 0xFFFF));
        buf.putShort((short) (flags & 0xFFFF));
        buf.putInt(body.length);
        buf.put(body);
        byte[] packet = buf.array();

        synchronized (writeLock) {
            LocalSocket client;
            OutputStream out;
            synchronized (stateLock) {
                client = activeClient;
                out = activeOut;
            }
            if (client == null || out == null) return false;
            try {
                out.write(packet);
                out.flush();
                return true;
            } catch (IOException e) {
                Log.w(TAG, "Write failed on telephony.sock: " + e.getMessage());
                dropClient(client);
                return false;
            }
        }
    }

    private static void acceptLoop(LocalServerSocket server, LocalSocket listener, File path, int gen) {
        try {
            while (true) {
                synchronized (stateLock) {
                    if (!started || sessionGen != gen) break;
                }
                LocalSocket client = server.accept();
                try {
                    if (client.getPeerCredentials().getUid() != Process.myUid()) {
                        Log.w(TAG, "Rejected unauthorized telephony.sock peer uid="
                                + client.getPeerCredentials().getUid());
                        closeQuietly(client);
                        continue;
                    }
                } catch (IOException e) {
                    closeQuietly(client);
                    continue;
                }
                Thread reader = new Thread(() -> serveClient(client, gen), "telephony-client");
                reader.setDaemon(true);
                reader.start();
            }
        } catch (IOException e) {
            synchronized (stateLock) {
                if (started && sessionGen == gen) {
                    Log.e(TAG, "Accept loop ended unexpectedly", e);
                }
            }
        } finally {
            closeQuietly(listener);
            synchronized (stateLock) {
                if (boundSocket == listener) {
                    boundSocket = null;
                    started = false;
                }
                if (sessionGen == gen) {
                    path.delete();
                }
            }
        }
    }

    private static void serveClient(LocalSocket client, int gen) {
        LocalSocket previous;
        OutputStream out;
        InputStream in;
        try {
            out = client.getOutputStream();
            in = client.getInputStream();
        } catch (IOException e) {
            closeQuietly(client);
            return;
        }
        synchronized (stateLock) {
            if (!started || sessionGen != gen) {
                closeQuietly(client);
                return;
            }
            previous = activeClient;
            activeClient = client;
            activeOut = out;
        }
        if (previous != null) closeQuietly(previous);

        Log.i(TAG, "Guest idroid-telephonyd connected");
        notifyAllConnected();

        byte[] hdr = new byte[HEADER_SIZE];
        try {
            while (true) {
                readFully(in, hdr, HEADER_SIZE);
                ByteBuffer bb = ByteBuffer.wrap(hdr).order(ByteOrder.LITTLE_ENDIAN);
                int magic = bb.getInt();
                int type = bb.getShort() & 0xFFFF;
                int flags = bb.getShort() & 0xFFFF;
                int len = bb.getInt();
                if (magic != MAGIC || len < 0 || len > MAX_PAYLOAD) {
                    throw new IOException("Malformed telephony frame magic=0x"
                            + Integer.toHexString(magic) + " len=" + len);
                }
                byte[] payload = new byte[len];
                if (len > 0) readFully(in, payload, len);
                dispatchFrame(type, flags, payload);
            }
        } catch (EOFException eof) {
            Log.i(TAG, "Guest idroid-telephonyd disconnected");
        } catch (IOException e) {
            Log.w(TAG, "Telephony client stream closed: " + e.getMessage());
        } finally {
            dropClient(client);
        }
    }

    private static void dispatchFrame(int type, int flags, byte[] payload) {
        int domain = type & DOMAIN_MASK;
        if (domain == DOMAIN_SESSION) {
            if (type == MSG_HELLO || type == MSG_REQUEST_SNAPSHOT) {
                notifyAllConnected();
            }
            return;
        }
        FrameHandler handler = handlers.get(domain);
        if (handler == null) {
            Log.w(TAG, "No handler for frame type=0x" + Integer.toHexString(type));
            return;
        }
        try {
            handler.onFrame(type, flags, payload);
        } catch (RuntimeException e) {
            Log.e(TAG, "Handler threw on type=0x" + Integer.toHexString(type), e);
        }
    }

    private static void notifyAllConnected() {
        notifyExec.execute(() -> {
            if (!isGuestConnected()) return;
            for (Map.Entry<Integer, FrameHandler> e : handlers.entrySet()) {
                try {
                    e.getValue().onGuestConnected();
                } catch (RuntimeException ex) {
                    Log.e(TAG, "onGuestConnected failed for domain 0x"
                            + Integer.toHexString(e.getKey()), ex);
                }
            }
        });
    }

    private static void dropClient(LocalSocket client) {
        boolean wasActive;
        synchronized (stateLock) {
            wasActive = (activeClient == client);
            if (wasActive) {
                activeClient = null;
                activeOut = null;
            }
        }
        closeQuietly(client);
        if (wasActive) {
            notifyExec.execute(() -> {
                for (FrameHandler h : handlers.values()) {
                    try {
                        h.onGuestDisconnected();
                    } catch (RuntimeException ignored) { }
                }
            });
        }
    }

    private static void readFully(InputStream in, byte[] dst, int len) throws IOException {
        int off = 0;
        while (off < len) {
            int n = in.read(dst, off, len - off);
            if (n < 0) throw new EOFException();
            off += n;
        }
    }

    private static void closeQuietly(LocalSocket s) {
        if (s == null) return;
        try { s.shutdownInput(); } catch (IOException ignored) { }
        try { s.shutdownOutput(); } catch (IOException ignored) { }
        try { s.close(); } catch (IOException ignored) { }
    }
}
