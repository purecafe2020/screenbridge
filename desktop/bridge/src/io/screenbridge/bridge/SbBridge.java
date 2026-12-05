package io.screenbridge.bridge;

import com.flyfishxu.kadb.Kadb;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;

import java.io.File;
import java.net.InetSocketAddress;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Base64;
import java.util.concurrent.Executors;

/**
 * ScreenBridge Windows bridge.
 *
 * Exposes a tiny localhost HTTP API so the Flutter desktop app can drive Kadb
 * without a C++ plugin. All responses are "OK|payload" or "ERR|message".
 * Binary payloads (screenshots) are base64 encoded.
 *
 * Scope of this first desktop slice:
 *   connect / shell / capture / info / disconnect
 * Pairing, discovery and recording are intentionally deferred (see docs/multi-platform-assessment.md).
 */
public final class SbBridge {

    private static final Object LOCK = new Object();
    private static Kadb kadb;
    private static String connectedHost = "";
    private static int connectedPort = 0;

    public static void main(String[] args) throws java.io.IOException {
        if (args.length < 1) {
            System.err.println("usage: SbBridge <listen-port>");
            System.exit(2);
        }
        int listenPort = Integer.parseInt(args[0]);

        loadPersistedKey();

        HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", listenPort), 0);
        server.createContext("/ping", SbBridge::handlePing);
        server.createContext("/pair", SbBridge::handlePair);
        server.createContext("/connect", SbBridge::handleConnect);
        server.createContext("/disconnect", SbBridge::handleDisconnect);
        server.createContext("/shell", SbBridge::handleShell);
        server.createContext("/capture", SbBridge::handleCapture);
        server.createContext("/info", SbBridge::handleInfo);
        server.setExecutor(Executors.newCachedThreadPool());
        server.start();

        System.out.println("READY " + listenPort);
        System.out.flush();
    }

    // ---------------------------------------------------------------------
    // ADB host key persistence
    // ---------------------------------------------------------------------

    private static java.io.File keyFile() {
        java.io.File dir = new java.io.File(System.getProperty("user.home"), ".screenbridge");
        if (!dir.exists()) dir.mkdirs();
        return new java.io.File(dir, "adbkey.pem");
    }

    private static void loadPersistedKey() {
        try {
            java.io.File kf = keyFile();
            java.io.File cf = new java.io.File(kf.getParentFile(), "adbcert.pem");
            if (kf.exists() && cf.exists()) {
                com.flyfishxu.kadb.cert.KadbCert.INSTANCE.setKey$kadb(
                        java.nio.file.Files.readAllBytes(kf.toPath()));
                com.flyfishxu.kadb.cert.KadbCert.INSTANCE.setCert$kadb(
                        java.nio.file.Files.readAllBytes(cf.toPath()));
            }
        } catch (Throwable t) {
            System.err.println("[screenbridge] key load failed: " + t);
        }
    }

    private static void persistKey() {
        try {
            java.io.File kf = keyFile();
            java.io.File cf = new java.io.File(kf.getParentFile(), "adbcert.pem");
            byte[] key = com.flyfishxu.kadb.cert.KadbCert.INSTANCE.getKey$kadb();
            byte[] cert = com.flyfishxu.kadb.cert.KadbCert.INSTANCE.getCert$kadb();
            if (key != null && key.length > 0) java.nio.file.Files.write(kf.toPath(), key);
            if (cert != null && cert.length > 0) java.nio.file.Files.write(cf.toPath(), cert);
        } catch (Throwable t) {
            System.err.println("[screenbridge] key save failed: " + t);
        }
    }

    // ---------------------------------------------------------------------
    // Handlers
    // ---------------------------------------------------------------------

    private static void handlePing(HttpExchange ex) throws java.io.IOException {
        respond(ex, "OK", "pong");
    }

    /**
     * Pair with a device over ADB wireless debugging.
     * Kadb.pair is a Kotlin suspend function, so we bridge it with a plain
     * Continuation + CountDownLatch for Java.
     */
    private static void handlePair(HttpExchange ex) throws java.io.IOException {
        try {
            String host = param(ex, "host");
            int port = Integer.parseInt(param(ex, "port"));
            String code = param(ex, "code");

            final java.util.concurrent.CountDownLatch latch =
                    new java.util.concurrent.CountDownLatch(1);
            final java.util.concurrent.atomic.AtomicReference<String> errorRef =
                    new java.util.concurrent.atomic.AtomicReference<>();

            kotlin.coroutines.Continuation<kotlin.Unit> continuation =
                    new kotlin.coroutines.Continuation<kotlin.Unit>() {
                        @Override
                        public kotlin.coroutines.CoroutineContext getContext() {
                            return kotlin.coroutines.EmptyCoroutineContext.INSTANCE;
                        }

                        @Override
                        public void resumeWith(Object result) {
                            if (result instanceof kotlin.Result.Failure) {
                                Throwable t = ((kotlin.Result.Failure) result).exception;
                                errorRef.set(
                                        t.getClass().getSimpleName()
                                                + (t.getMessage() == null ? "" : ": " + t.getMessage()));
                            }
                            latch.countDown();
                        }
                    };

            Kadb.Companion.pair(host, port, code, "screenbridge", continuation);
            // Kotlin suspend may complete synchronously (resumeWith called inline)
            // or asynchronously; the latch covers both cases.
            if (!latch.await(60, java.util.concurrent.TimeUnit.SECONDS)) {
                throw new IllegalStateException("pairing timed out after 60s");
            }
            String err = errorRef.get();
            if (err != null) throw new IllegalStateException(err);

            persistKey();
            respond(ex, "OK", "1");
        } catch (Throwable t) {
            respond(ex, "ERR", describe(t));
        }
    }

    private static void handleConnect(HttpExchange ex) throws java.io.IOException {
        try {
            String host = param(ex, "host");
            int port = Integer.parseInt(param(ex, "port"));
            synchronized (LOCK) {
                if (kadb != null) {
                    kadb.close();
                    kadb = null;
                }
                Kadb client = Kadb.Companion.create(host, port, 5000, 7000);
                String ping = client.shell("echo __sb_ok__").getOutput();
                if (ping == null || !ping.contains("__sb_ok__")) {
                    client.close();
                    throw new IllegalStateException("device did not answer ADB shell");
                }
                kadb = client;
                connectedHost = host;
                connectedPort = port;
            }
            respond(ex, "OK", model());
        } catch (Throwable t) {
            respond(ex, "ERR", describe(t));
        }
    }

    private static void handleDisconnect(HttpExchange ex) throws java.io.IOException {
        synchronized (LOCK) {
            if (kadb != null) {
                try { kadb.close(); } catch (Throwable ignored) {}
                kadb = null;
            }
            connectedHost = "";
            connectedPort = 0;
        }
        respond(ex, "OK", "1");
    }

    private static void handleShell(HttpExchange ex) throws java.io.IOException {
        try {
            String cmd = param(ex, "cmd");
            String out;
            synchronized (LOCK) {
                requireConnected();
                out = kadb.shell(cmd).getAllOutput();
            }
            respond(ex, "OK", b64(out.getBytes(StandardCharsets.UTF_8)));
        } catch (Throwable t) {
            respond(ex, "ERR", describe(t));
        }
    }

    private static void handleCapture(HttpExchange ex) throws java.io.IOException {
        try {
            String remote = "/data/local/tmp/sb_capture_" + System.currentTimeMillis() + ".png";
            File local = File.createTempFile("screenbridge_", ".png");
            synchronized (LOCK) {
                requireConnected();
                String out = kadb.shell("screencap -p " + remote).getAllOutput();
                if (out != null && out.toLowerCase().contains("error")) {
                    throw new IllegalStateException("screencap failed: " + out.trim());
                }
                try {
                    kadb.pull(local, remote);
                } finally {
                    try { kadb.shell("rm -f " + remote); } catch (Throwable ignored) {}
                }
            }
            byte[] bytes = Files.readAllBytes(local.toPath());
            if (!local.delete()) local.deleteOnExit();
            if (bytes.length == 0) {
                throw new IllegalStateException("captured file is empty (DRM protected?)");
            }
            respond(ex, "OK", Base64.getEncoder().encodeToString(bytes));
        } catch (Throwable t) {
            respond(ex, "ERR", describe(t));
        }
    }

    private static void handleInfo(HttpExchange ex) throws java.io.IOException {
        try {
            synchronized (LOCK) {
                requireConnected();
                respond(ex, "OK", connectedHost + ":" + connectedPort + "|" + model());
            }
        } catch (Throwable t) {
            respond(ex, "ERR", describe(t));
        }
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    private static void requireConnected() {
        if (kadb == null) throw new IllegalStateException("not connected");
    }

    private static String model() {
        String m = kadb.shell("getprop ro.product.model").getOutput();
        return m == null ? "" : m.trim();
    }

    private static String param(HttpExchange ex, String name) throws java.io.IOException {
        String query = ex.getRequestURI().getRawQuery();
        if (query == null) throw new IllegalArgumentException("missing parameters");
        for (String pair : query.split("&")) {
            int i = pair.indexOf('=');
            if (i < 0) continue;
            if (name.equals(pair.substring(0, i))) {
                return URLDecoder.decode(pair.substring(i + 1), StandardCharsets.UTF_8.name());
            }
        }
        throw new IllegalArgumentException("missing parameter: " + name);
    }

    private static String b64(byte[] bytes) {
        return Base64.getEncoder().encodeToString(bytes);
    }

    private static String describe(Throwable t) {
        String m = t.getMessage();
        return t.getClass().getSimpleName() + (m == null ? "" : ": " + m);
    }

    private static void respond(HttpExchange ex, String status, String payload) throws java.io.IOException {
        byte[] body = (status + "|" + payload).getBytes(StandardCharsets.UTF_8);
        ex.getResponseHeaders().set("Content-Type", "text/plain; charset=utf-8");
        ex.sendResponseHeaders(200, body.length);
        ex.getResponseBody().write(body);
        ex.close();
    }
}
