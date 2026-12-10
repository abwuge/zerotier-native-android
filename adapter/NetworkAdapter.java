package org.zerotier.nativeandroid;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.EthernetNetworkSpecifier;
import android.net.IpPrefix;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.NetworkAgent;
import android.net.NetworkAgentConfig;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.RouteInfo;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.net.InetAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** Publishes daemon-owned interfaces without configuring their addresses. */
public final class NetworkAdapter {
    private final Context context;
    private final ConnectivityManager connectivity;
    private final Handler handler;
    private static final long RETRY_MS = 5000;
    private final Map<String, PublishedNetwork> networks = new HashMap<>();
    private final Map<String, Long> retryAfter = new HashMap<>();
    private final Process monitor;
    private volatile boolean closing;
    private final Runnable update = () -> {
        try {
            reconcile();
        } catch (Exception error) {
            System.err.println("[framework] Network reconciliation failed.");
            error.printStackTrace(System.err);
            System.exit(1);
        }
    };

    private final Runnable retryUpdate = () -> update.run();

    private NetworkAdapter(Context context) throws IOException {
        this.context = context;
        connectivity = context.getSystemService(ConnectivityManager.class);
        if (connectivity == null) {
            // A newer NetworkAgent constructor queries this service itself.
            // Do not enter framework code with an unavailable manager.
            throw new IllegalStateException("ConnectivityManager is not ready");
        }
        handler = new Handler(Looper.getMainLooper());
        // Subscribe before the first snapshot; the reader coalesces queued events.
        monitor = new ProcessBuilder("/system/bin/ip", "-o", "monitor", "link", "address", "route")
                .redirectError(ProcessBuilder.Redirect.INHERIT).start();
    }

    public static void main(String[] args) {
        try {
            Looper.prepareMainLooper();
            Class<?> activityThread = Class.forName("android.app.ActivityThread");
            Object thread = activityThread.getMethod("systemMain").invoke(null);
            Context context = (Context) activityThread.getMethod("getSystemContext").invoke(thread);
            NetworkAdapter adapter = new NetworkAdapter(context);
            Runtime.getRuntime().addShutdownHook(new Thread(adapter::close, "network-cleanup"));
            adapter.start();
            Looper.loop();
        } catch (Throwable error) {
            error.printStackTrace(System.err);
            System.exit(1);
        }
    }

    private void start() {
        handler.post(update);
        new Thread(() -> {
            try (BufferedReader reader = new BufferedReader(new InputStreamReader(monitor.getInputStream()))) {
                while (reader.readLine() != null) {
                    handler.removeCallbacks(update);
                    handler.postDelayed(update, 100);
                }
                if (!closing) {
                    throw new IOException("The network event monitor stopped");
                }
            } catch (IOException error) {
                if (!closing) {
                    error.printStackTrace(System.err);
                    System.exit(1);
                }
            }
        }, "network-events").start();
    }

    private synchronized void reconcile() throws Exception {
        if (closing) {
            return;
        }
        handler.removeCallbacks(retryUpdate);
        Set<String> present = new HashSet<>();
        long nextRetry = Long.MAX_VALUE;
        for (NetworkInterface iface : Collections.list(NetworkInterface.getNetworkInterfaces())) {
            String name = iface.getName();
            if (!name.matches("(zt|ethzt)[0-9a-z]+")) {
                continue;
            }
            try {
                if (!iface.isUp()) {
                    continue;
                }
                present.add(name);
                PublishedNetwork published = networks.get(name);
                if (published != null && published.interfaceIndex != iface.getIndex()) {
                    networks.remove(name).close();
                    published = null;
                    retryAfter.remove(name);
                }
                long now = SystemClock.elapsedRealtime();
                long retry = retryAfter.getOrDefault(name, 0L);
                if (now < retry) {
                    nextRetry = Math.min(nextRetry, retry);
                    continue;
                }
                LinkProperties properties = properties(iface);
                if (properties == null) {
                    present.remove(name);
                    continue;
                }
                if (published == null) {
                    networks.put(name, new PublishedNetwork(iface, properties));
                } else if (!published.properties.equals(properties)) {
                    published.agent.sendLinkProperties(properties);
                    published.properties = properties;
                    logProperties("Updated", name, properties);
                }
                retryAfter.remove(name);
            } catch (Exception error) {
                // A link can disappear between enumeration and snapshot.
                // A failed registration must not tear down unrelated agents.
                present.add(name);
                long retry = SystemClock.elapsedRealtime() + RETRY_MS;
                boolean first = !retryAfter.containsKey(name);
                retryAfter.put(name, retry);
                nextRetry = Math.min(nextRetry, retry);
                System.err.println("[framework] " + name + " publication failed; retrying in "
                        + RETRY_MS + " ms: " + error);
                if (first) {
                    error.printStackTrace(System.err);
                }
            }
        }
        for (String name : new ArrayList<>(networks.keySet())) {
            if (!present.contains(name)) {
                networks.remove(name).close();
            }
        }
        retryAfter.keySet().retainAll(present);
        if (nextRetry != Long.MAX_VALUE) {
            // Retry even if no further kernel event arrives; event-triggered
            // reconciliation also observes each interface's retry deadline.
            handler.postDelayed(retryUpdate, Math.max(1, nextRetry - SystemClock.elapsedRealtime()));
        }
    }

    private static void logProperties(String action, String name, LinkProperties properties) {
        System.out.println("[framework] " + action + " Android network for " + name
                + " addresses=" + properties.getLinkAddresses()
                + " routes=" + properties.getRoutes() + " mtu=" + properties.getMtu());
    }

    private static LinkProperties properties(NetworkInterface iface) throws Exception {
        LinkProperties properties = new LinkProperties();
        properties.setInterfaceName(iface.getName());
        properties.setMtu(iface.getMTU());
        boolean addressed = false;
        for (InterfaceAddress address : iface.getInterfaceAddresses()) {
            InetAddress ip = address.getAddress();
            properties.addLinkAddress(new LinkAddress(ip, address.getNetworkPrefixLength()));
            addressed |= !ip.isLinkLocalAddress();
        }
        if (!addressed) {
            return null;
        }
        for (String family : new String[]{"-4", "-6"}) {
            for (String line : readRoutes(family, iface.getName())) {
                String[] words = line.trim().split("\\s+");
                if (line.contains("linkdown") || words[0].isEmpty()) {
                    continue;
                }
                String destination = words[0];
                if (destination.equals("default")) {
                    destination = family.equals("-4") ? "0.0.0.0/0" : "::/0";
                } else if (!destination.contains("/")) {
                    destination += family.equals("-4") ? "/32" : "/128";
                }
                InetAddress gateway = null;
                for (int i = 1; i + 1 < words.length; i++) {
                    if (words[i].equals("via")) {
                        gateway = InetAddress.getByName(words[++i]);
                    }
                }
                properties.addRoute(new RouteInfo(new IpPrefix(destination), gateway,
                        iface.getName(), RouteInfo.RTN_UNICAST));
            }
        }
        return properties;
    }

    private static List<String> readRoutes(String family, String name) throws Exception {
        Process process = new ProcessBuilder("/system/bin/ip", family, "-o", "route", "show",
                "table", "main", "dev", name).redirectError(ProcessBuilder.Redirect.INHERIT).start();
        List<String> lines = new ArrayList<>();
        try (BufferedReader reader = new BufferedReader(new InputStreamReader(process.getInputStream()))) {
            String line;
            while ((line = reader.readLine()) != null) {
                lines.add(line);
            }
        }
        if (process.waitFor() != 0) {
            throw new IOException("Could not read routes for " + name);
        }
        return lines;
    }

    private synchronized void close() {
        closing = true;
        handler.removeCallbacks(update);
        handler.removeCallbacks(retryUpdate);
        monitor.destroy();
        for (PublishedNetwork network : networks.values()) {
            network.close();
        }
        networks.clear();
        retryAfter.clear();
    }

    private final class PublishedNetwork {
        private final NetworkAgent agent;
        private final ConnectivityManager.NetworkCallback request;
        private final int interfaceIndex;
        private final String name;
        private boolean requested;
        private boolean registered;
        private LinkProperties properties;

        PublishedNetwork(NetworkInterface iface, LinkProperties properties) {
            name = iface.getName();
            interfaceIndex = iface.getIndex();
            this.properties = properties;
            EthernetNetworkSpecifier specifier = new EthernetNetworkSpecifier(name);
            NetworkCapabilities.Builder capabilities = new NetworkCapabilities.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
                    .setNetworkSpecifier(specifier);
            if (Build.VERSION.SDK_INT >= 31) {
                capabilities.addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VCN_MANAGED);
            }
            NetworkAgentConfig config = new NetworkAgentConfig.Builder()
                    .setLegacyType(ConnectivityManager.TYPE_ETHERNET)
                    .setLegacyTypeName("ETHERNET")
                    .setLegacyExtraInfo(name).build();
            agent = new NetworkAgent(context, Looper.getMainLooper(), "ZeroTierNative",
                    capabilities.build(), properties, 0, config, null) {};
            request = new ConnectivityManager.NetworkCallback();
            // A local-only request retains the network without making it an Internet default.
            try {
                connectivity.requestNetwork(new NetworkRequest.Builder()
                        .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
                        .setNetworkSpecifier(specifier).build(), request);
                requested = true;
                agent.register();
                registered = true;
                agent.markConnected();
            } catch (RuntimeException error) {
                close();
                throw error;
            }
            logProperties("Registered", name, properties);
        }

        void close() {
            if (registered) {
                registered = false;
                try {
                    agent.unregister();
                    System.out.println("[framework] Unregistered Android network for " + name);
                } catch (RuntimeException error) {
                    System.err.println("[framework] " + name + " unregister failed: " + error);
                }
            }
            if (requested) {
                requested = false;
                try {
                    connectivity.unregisterNetworkCallback(request);
                } catch (RuntimeException error) {
                    System.err.println("[framework] " + name + " callback cleanup failed: " + error);
                }
            }
        }
    }
}
