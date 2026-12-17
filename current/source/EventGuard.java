package local.appopsprobe;

import java.io.*;
import java.lang.reflect.*;
import java.nio.channels.*;
import java.nio.file.*;
import java.text.SimpleDateFormat;
import java.util.*;
import java.util.concurrent.*;
import java.util.regex.*;

/**
 * EventGuard 0.4.0 (Android 14-17 candidate, root/app_process64, KernelSU/APatch/Magisk).
 * Only UID location AppOps may be modified, and only when mode=restore.
 * No runtime permission grants/revokes, SELinux modifications, wake locks, or APK install.
 * The direct Binder path is preflight-compared to `cmd appops get --uid` before use.
 */
public final class EventGuard {
    private static final String VERSION = "0.4.0-a17.1";
    private static final String FINE = "android:fine_location";
    private static final String COARSE = "android:coarse_location";
    private static final String[] OP_NAME = {"COARSE_LOCATION", "FINE_LOCATION"};
    private static final String[] OP_STR = {COARSE, FINE};
    private static final Pattern PKG_RE = Pattern.compile("[a-zA-Z][a-zA-Z0-9_]*(\\.[a-zA-Z0-9_]+)+");
    private static final Pattern SHELL_UID_RE = Pattern.compile("(?:^|\\s)uid:(\\d+)(?:\\s|$)");
    private static final Pattern[] SHELL_MODE_RE = {
        Pattern.compile("(?i)^\\s*Uid\\s+mode:\\s*COARSE_LOCATION:\\s*([a-zA-Z_]+)"),
        Pattern.compile("(?i)^\\s*Uid\\s+mode:\\s*FINE_LOCATION:\\s*([a-zA-Z_]+)")
    };
    private static final Object LOG_LOCK = new Object();
    private static final int DIRECT_ERROR_THRESHOLD = 3;
    private static final long PACKAGE_RECHECK_MS = 1500;

    private static int modeAllow = 0, modeIgnore = 1, modeDeny = 2, modeDefault = 3, modeForeground = 4;
    private static PrintWriter fileLog;
    private static String logPath;
    private static long logFileBytes = 0;
    private static int logMaxBytes = 64 * 1024;
    private static String logLevel = "critical";

    private static FileLock singletonLock;
    private static FileChannel singletonChannel;
    private static Object binderObj;
    private static Class<?> binderType;
    private static Object deathRecipient;
    private static volatile boolean binderDead = false;

    private static Object listener;
    private static Object appopsManager;
    private static Object service;
    private static Method getUidOpsMethod, setUidModeMethod;
    private static Method startWatchingMethod, stopWatchingMethod;
    private static boolean watchUsesIntOp = false;
    private static int watchArgCount = 3;
    private static Class<?> cbType;
    private static final int[] codes = {0, 1}; // Resolved by strOpToOp at startup.

    private static volatile boolean directEnabled = false;
    private static int directErrors = 0;
    private static boolean restore = false;
    private static String backend = "auto";
    private static int fallbackMinutes = 10, maxRetries = 3, androidUser = 0;

    private static final List<String> packages = new ArrayList<>();
    private static final Map<String, Integer> uidCache = new HashMap<>();
    private static final LinkedBlockingQueue<Signal> signals = new LinkedBlockingQueue<>();
    private static final Set<String> queued = new HashSet<>();
    private static volatile int initialChecked = 0, initialFailed = 0;

    // A package registry event can resync unrelated packages too. Only our configured
    // targets are enqueued, and bursts collapse into one bounded delayed pass.
    private static final class PackageSignal {
        final ScheduledExecutorService scheduler;
        boolean pending;
        PackageSignal(ScheduledExecutorService scheduler) { this.scheduler = scheduler; }
        synchronized void schedule() {
            if (pending) return;
            pending = true;
            scheduler.schedule(() -> {
                synchronized (this) { pending = false; }
                log("PACKAGE_RECHECK targets=" + packages.size());
                for (String pkg : packages) enqueue(pkg, "package_registry");
            }, PACKAGE_RECHECK_MS, TimeUnit.MILLISECONDS);
        }
    }

    private static boolean packageSignal(WatchEvent<?> event, Set<String> names) {
        return event.kind() == StandardWatchEventKinds.OVERFLOW
                || (event.context() != null && names.contains(event.context().toString()));
    }

    private static WatchKey watchDirectory(WatchService watcher, Path path) throws IOException {
        return path.register(watcher, StandardWatchEventKinds.ENTRY_CREATE,
                StandardWatchEventKinds.ENTRY_MODIFY, StandardWatchEventKinds.ENTRY_DELETE);
    }

    private static void startPackageWatch() {
        final Map<WatchKey, Set<String>> keys = new HashMap<>();
        WatchService candidate = null;
        try {
            candidate = FileSystems.getDefault().newWatchService();
            Path[] dirs = {Paths.get("/data/system"), Paths.get("/data/system/users", String.valueOf(androidUser))};
            List<Set<String>> names = Arrays.asList(
                    new HashSet<>(Arrays.asList("packages.list", "packages.xml")),
                    Collections.singleton("package-restrictions.xml"));
            for (int i = 0; i < dirs.length; i++) {
                try { keys.put(watchDirectory(candidate, dirs[i]), names.get(i)); }
                catch (Exception ex) { log("WARN PACKAGE_WATCH_DIRECTORY " + dirs[i] + " " + oneLine(ex)); }
            }
            if (keys.isEmpty()) throw new IOException("no watchable package registry directories");
        } catch (Exception | LinkageError ex) {
            if (candidate != null) try { candidate.close(); } catch (IOException ignored) { }
            log("WARN PACKAGE_WATCH_UNAVAILABLE " + oneLine(ex) + "; AppOps callbacks and fallback remain active");
            return;
        }
        final WatchService watcher = candidate;
        ScheduledExecutorService scheduler = Executors.newSingleThreadScheduledExecutor(r -> {
            Thread t = new Thread(r, "EventGuard-package-debounce");
            t.setDaemon(true);
            return t;
        });
        PackageSignal signal = new PackageSignal(scheduler);
        Thread listenerThread = new Thread(() -> {
            try (WatchService ignored = watcher) {
                while (!keys.isEmpty()) {
                    WatchKey key = watcher.take();
                    Set<String> names = keys.get(key);
                    if (names != null) {
                        for (WatchEvent<?> event : key.pollEvents()) {
                            if (packageSignal(event, names)) signal.schedule();
                        }
                    }
                    if (!key.reset()) {
                        keys.remove(key);
                        log("WARN PACKAGE_WATCH_LOST " + key.watchable() + "; remaining=" + keys.size());
                        signal.schedule();
                    }
                }
            } catch (InterruptedException ex) {
                Thread.currentThread().interrupt();
            } catch (Exception | LinkageError ex) {
                log("WARN PACKAGE_WATCH_STOPPED " + oneLine(ex));
            } finally {
                scheduler.shutdown();
            }
        }, "EventGuard-package-watch");
        listenerThread.setDaemon(true);
        log("PACKAGE_WATCH_ACTIVE directories=" + keys.size());
        listenerThread.start();
    }

    private static final class Signal {
        final String pkg, trigger;
        final long atNs;
        Signal(String pkg, String trigger) {
            this.pkg = pkg;
            this.trigger = trigger;
            this.atNs = System.nanoTime();
        }
    }

    private static final class ShellResult {
        final int rc;
        final String out;
        ShellResult(int rc, String out) {
            this.rc = rc;
            this.out = out;
        }
    }

    private static String timestamp() {
        return new SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.US).format(new Date());
    }

    private static String oneLine(Throwable t) {
        if (t instanceof InvocationTargetException && ((InvocationTargetException) t).getCause() != null) {
            t = ((InvocationTargetException) t).getCause();
        }
        return t.getClass().getSimpleName() + ": " + String.valueOf(t.getMessage()).replace('\n', ' ').replace('\r', ' ');
    }

    private static boolean shouldFileLog(String event) {
        if ("off".equals(logLevel)) return false;
        if ("verbose".equals(logLevel)) return true;
        boolean problem = event.startsWith("ERROR ") || event.startsWith("WARNING ")
                || event.startsWith("WARN ") || event.startsWith("FATAL ")
                || event.startsWith("UNRESOLVED ");
        if ("errors".equals(logLevel)) return problem;
        return problem || event.startsWith("ALERT ") || event.startsWith("RESTORED ")
                || event.startsWith("UID_CHANGED ");
    }

    private static void openLogFile(boolean append) throws IOException {
        if (logPath == null) return;
        File f = new File(logPath);
        fileLog = new PrintWriter(new BufferedWriter(new FileWriter(f, append)), true);
        logFileBytes = f.length();
    }

    private static void rotateLogFile() throws IOException {
        if (fileLog != null) { fileLog.flush(); fileLog.close(); fileLog = null; }
        File current = new File(logPath), backup = new File(logPath + ".1");
        if (backup.exists() && !backup.delete()) throw new IOException("cannot remove old rotated log");
        if (current.isFile() && !current.renameTo(backup)) throw new IOException("cannot rotate log");
        openLogFile(false);
    }

    private static void log(String event) {
        String line = timestamp() + " " + event;
        synchronized (LOG_LOCK) {
            System.out.println(line);
            System.out.flush();
            if (fileLog != null && shouldFileLog(event)) {
                try {
                    byte[] bytes = line.getBytes("UTF-8");
                    if (bytes.length + 1 > logMaxBytes) {
                        line = new String(bytes, 0, Math.min(bytes.length, Math.max(0, logMaxBytes - 100)), "UTF-8");
                        bytes = line.getBytes("UTF-8");
                    }
                    if (logFileBytes + bytes.length + 1 > logMaxBytes) rotateLogFile();
                    fileLog.println(line);
                    fileLog.flush();
                    if (fileLog.checkError()) throw new IOException("writer reported an error");
                    logFileBytes += bytes.length + 1;
                } catch (Exception e) {
                    if (fileLog != null) fileLog.close();
                    fileLog = null;
                    System.err.println("WARNING LOG_DISABLED " + oneLine(e));
                }
            }
        }
    }

    private static void configureLog(String path) {
        if (path == null || path.length() == 0 || "none".equalsIgnoreCase(path)) return;
        if ("off".equals(logLevel)) return;
        try {
            File f = new File(path);
            File parent = f.getParentFile();
            if (parent != null && !parent.isDirectory() && !parent.mkdirs()) {
                throw new IOException("cannot create " + parent);
            }
            logPath = path;
            if (f.exists() && f.length() > logMaxBytes && !f.delete()) {
                throw new IOException("cannot truncate oversized old log");
            }
            File old = new File(path + ".1");
            if (old.exists() && old.length() > logMaxBytes && !old.delete()) {
                throw new IOException("cannot remove oversized backup");
            }
            openLogFile(true);
        } catch (Exception e) {
            fileLog = null;
            logPath = null;
            System.err.println("WARNING LOG_DISABLED " + oneLine(e));
        }
    }

    private static void loadSettings(String file, boolean openFileLog) throws Exception {
        Properties p = new Properties();
        try (InputStream in = new FileInputStream(file)) { p.load(in); }
        fallbackMinutes = Integer.parseInt(p.getProperty("fallback_minutes", "10").trim());
        if (fallbackMinutes < 1 || fallbackMinutes > 1440) {
            throw new IllegalArgumentException("fallback_minutes: 1..1440");
        }
        maxRetries = Integer.parseInt(p.getProperty("max_retries", "3").trim());
        if (maxRetries < 1 || maxRetries > 5) {
            throw new IllegalArgumentException("max_retries: 1..5");
        }
        androidUser = Integer.parseInt(p.getProperty("android_user", "0").trim());
        if (androidUser < 0 || androidUser > 99) {
            throw new IllegalArgumentException("android_user: 0..99");
        }
        backend = p.getProperty("backend", "auto").trim().toLowerCase(Locale.ROOT);
        if (!Arrays.asList("auto", "shell", "direct").contains(backend)) {
            throw new IllegalArgumentException("invalid backend");
        }
        logLevel = p.getProperty("log_level", "critical").trim().toLowerCase(Locale.ROOT);
        if (!Arrays.asList("critical", "errors", "verbose", "off").contains(logLevel)) {
            throw new IllegalArgumentException("invalid log_level (critical|errors|verbose|off)");
        }
        int kb = Integer.parseInt(p.getProperty("log_max_kb", "64").trim());
        if (kb < 16 || kb > 1024) {
            throw new IllegalArgumentException("log_max_kb must be 16..1024");
        }
        logMaxBytes = kb * 1024;
        if (openFileLog) configureLog(p.getProperty("log_path", "none").trim());
    }

    private static void loadPackages(String file) throws Exception {
        Set<String> unique = new LinkedHashSet<>();
        try (BufferedReader br = new BufferedReader(new FileReader(file))) {
            String line;
            int lineNum = 0;
            while ((line = br.readLine()) != null) {
                lineNum++;
                line = line.replaceAll("#.*$", "").trim();
                if (line.isEmpty()) continue;
                if (!PKG_RE.matcher(line).matches()) {
                    throw new IllegalArgumentException("bad package at line " + lineNum + ": " + line);
                }
                unique.add(line);
                if (unique.size() > 100) throw new IllegalArgumentException("max 100 packages");
            }
        }
        if (unique.isEmpty()) throw new IllegalArgumentException("packages list is empty");
        packages.addAll(unique);
    }

    private static final class CapturedOutput implements Runnable {
        final InputStream in;
        final ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        CapturedOutput(InputStream in) { this.in = in; }
        public void run() {
            try {
                byte[] buf = new byte[1024];
                int n;
                while ((n = in.read(buf)) != -1) {
                    synchronized (bytes) {
                        if (bytes.size() < 8192) bytes.write(buf, 0, Math.min(n, 8192 - bytes.size()));
                    }
                }
            } catch (IOException ignored) { }
        }
        String value() throws UnsupportedEncodingException {
            synchronized (bytes) { return new String(bytes.toByteArray(), "UTF-8").trim(); }
        }
    }

    private static ShellResult shell(String... cmd) throws Exception {
        ProcessBuilder pb = new ProcessBuilder(cmd);
        Map<String, String> env = pb.environment();
        env.remove("LD_PRELOAD");
        env.remove("LD_LIBRARY_PATH");
        pb.redirectErrorStream(true);
        pb.redirectInput(new File("/dev/null"));
        Process proc = pb.start();
        CapturedOutput reader = new CapturedOutput(proc.getInputStream());
        Thread drainer = new Thread(reader, "EventGuard-cmd-drain");
        drainer.setDaemon(true);
        drainer.start();
        boolean finished;
        try { finished = proc.waitFor(5, TimeUnit.SECONDS); }
        catch (InterruptedException ex) { proc.destroyForcibly(); throw ex; }
        if (!finished) { proc.destroyForcibly(); proc.waitFor(1, TimeUnit.SECONDS); }
        try { drainer.join(300); } catch (InterruptedException ex) { Thread.currentThread().interrupt(); }
        if (!finished) return new ShellResult(-2, "timeout " + reader.value());
        return new ShellResult(proc.exitValue(), reader.value());
    }

    private static String[] appOpsCommand(String action, int user, String pkg, String op, String mode) {
        String[] cmd = {"/system/bin/cmd", "appops", action, "--user", String.valueOf(user), "--uid", pkg, op};
        if (mode == null) return cmd;
        cmd = Arrays.copyOf(cmd, cmd.length + 1);
        cmd[cmd.length - 1] = mode;
        return cmd;
    }

    private static int[] shellGet(String pkg) throws Exception {
        int[] modes = new int[2];
        for (int i = 0; i < 2; i++) {
            ShellResult r = shell(appOpsCommand("get", androidUser, pkg, OP_NAME[i], null));
            if (r.rc != 0) throw new IOException("cmd get " + pkg + " " + OP_NAME[i] + " rc=" + r.rc + " " + r.out);
            if (r.out.isEmpty() || Pattern.compile("(?im)^\\s*(?:error:|exception|unknown |invalid |usage:)").matcher(r.out).find()) {
                throw new IOException("unexpected cmd appops get " + pkg + " " + OP_NAME[i] + ": " + r.out);
            }
            modes[i] = parseShellMode(r.out, OP_NAME[i]);
        }
        return modes;
    }

    private static int parseShellMode(String out, String op) {
        int idx = OP_NAME[0].equals(op) ? 0 : (OP_NAME[1].equals(op) ? 1 : -1);
        Pattern re = idx >= 0 ? SHELL_MODE_RE[idx]
                : Pattern.compile("(?i)^\\s*Uid\\s+mode:\\s*" + Pattern.quote(op) + ":\\s*([a-zA-Z_]+)");
        for (String line : out.split("\\r?\\n")) {
            Matcher m = re.matcher(line.trim());
            if (!m.find()) continue;
            String v = m.group(1).toLowerCase(Locale.ROOT);
            if ("ignore".equals(v)) return modeIgnore;
            if ("allow".equals(v)) return modeAllow;
            if ("deny".equals(v)) return modeDeny;
            if ("default".equals(v)) return modeDefault;
            if ("foreground".equals(v)) return modeForeground;
            throw new IllegalStateException("unknown uid appops mode: " + v);
        }
        return modeDefault;
    }

    private static int resolveUid(String pkg) throws Exception {
        int minUid = androidUser * 100000 + 10000;
        int maxUid = (androidUser + 1) * 100000;
        // packages.list is global; it can retain apps installed only for another user.
        ShellResult r = shell("/system/bin/cmd", "package", "list", "packages", "-U", "--user", String.valueOf(androidUser), pkg);
        if (r.rc != 0) throw new IOException("uid lookup error: " + r.out);
        return parsePackageUid(r.out, pkg, androidUser, minUid, maxUid);
    }

    private static int parsePackageUid(String output, String pkg, int user, int minUid, int maxUid) throws IOException {
        for (String line : output.split("\\r?\\n")) {
            if (line.trim().isEmpty()) continue;
            if (!line.startsWith("package:")) throw new IOException("unexpected package list: " + line);
            if (!line.equals("package:" + pkg) && !line.startsWith("package:" + pkg + " ")) continue;
            Matcher m = SHELL_UID_RE.matcher(line);
            if (!m.find()) throw new IOException("missing uid for " + pkg);
            int uid = Integer.parseInt(m.group(1));
            if (uid < minUid || uid >= maxUid) throw new IOException("unexpected uid for " + pkg + " in user " + user + ": " + uid);
            return uid;
        }
        return -1;
    }

    private static int resolveModeConst(Class<?> mgr, String name, int fallback) {
        try { return mgr.getField(name).getInt(null); }
        catch (Throwable ignored) { return fallback; }
    }

    private static String formatMethod(Method m) {
        StringBuilder sb = new StringBuilder();
        sb.append(m.getReturnType().getSimpleName()).append(' ').append(m.getName()).append('(');
        Class<?>[] pts = m.getParameterTypes();
        for (int i = 0; i < pts.length; i++) {
            if (i > 0) sb.append(", ");
            sb.append(pts[i].getSimpleName());
        }
        return sb.append(')').toString();
    }

    private static void logCandidateMethods(Class<?> cls, String tag, String... keywords) {
        List<String> found = new ArrayList<>();
        for (Method m : cls.getMethods()) {
            String n = m.getName();
            for (String kw : keywords) {
                if (n.contains(kw)) { found.add(formatMethod(m)); break; }
            }
        }
        Collections.sort(found);
        for (String s : found) log(tag + " " + s);
    }

    private static void dumpApi() {
        try {
            Class<?> ver = Class.forName("android.os.Build$VERSION");
            log("API_INFO version=" + VERSION
                + " sdk=" + ver.getField("SDK_INT").getInt(null)
                + " release=" + ver.getField("RELEASE").get(null));
        } catch (Throwable ex) {
            log("WARN BUILD_VERSION " + oneLine(ex));
        }
        try {
            Class<?> aidl = Class.forName("com.android.internal.app.IAppOpsService");
            logCandidateMethods(aidl, "AIDL_METHOD", "getUidOps", "setUidMode", "startWatchingMode", "stopWatchingMode");
        } catch (Throwable ex) {
            log("ERROR AIDL_CLASS " + oneLine(ex));
        }
        try {
            Class<?> mgr = Class.forName("android.app.AppOpsManager");
            for (Constructor<?> c : mgr.getDeclaredConstructors()) {
                Class<?>[] pts = c.getParameterTypes();
                StringBuilder sb = new StringBuilder();
                for (int i = 0; i < pts.length; i++) {
                    if (i > 0) sb.append(", ");
                    sb.append(pts[i].getSimpleName());
                }
                log("MGR_CTOR AppOpsManager(" + sb + ")");
            }
            logCandidateMethods(mgr, "MGR_METHOD", "startWatchingMode", "stopWatchingMode", "strOpToOp");
            Method strToCode = mgr.getMethod("strOpToOp", String.class);
            log("OP_CODES coarse=" + strToCode.invoke(null, COARSE) + " fine=" + strToCode.invoke(null, FINE));
            log("MODE_CONST allow=" + resolveModeConst(mgr, "MODE_ALLOWED", 0)
                + " ignore=" + resolveModeConst(mgr, "MODE_IGNORED", 1)
                + " deny=" + resolveModeConst(mgr, "MODE_ERRORED", 2)
                + " default=" + resolveModeConst(mgr, "MODE_DEFAULT", 3)
                + " foreground=" + resolveModeConst(mgr, "MODE_FOREGROUND", 4));
        } catch (Throwable ex) {
            log("ERROR MGR_CLASS " + oneLine(ex));
        }
        try {
            Class<?> pkgOps = Class.forName("android.app.AppOpsManager$PackageOps");
            logCandidateMethods(pkgOps, "PKGOPS_METHOD", "getOps", "getPackageName", "getUid");
        } catch (Throwable ex) {
            log("WARN PKGOPS_CLASS " + oneLine(ex));
        }
        try {
            Class<?> opEntry = Class.forName("android.app.AppOpsManager$OpEntry");
            logCandidateMethods(opEntry, "OPENTRY_METHOD", "getOpStr", "getOp", "getMode");
        } catch (Throwable ex) {
            log("WARN OPENTRY_CLASS " + oneLine(ex));
        }
        try {
            Object b = Class.forName("android.os.ServiceManager").getDeclaredMethod("getService", String.class).invoke(null, "appops");
            log("BINDER_SERVICE appops=" + (b != null ? "present" : "null"));
        } catch (Throwable ex) {
            log("ERROR BINDER_LOOKUP " + oneLine(ex));
        }
    }

    private static void connect() throws Exception {
        binderType = Class.forName("android.os.IBinder");
        binderObj = Class.forName("android.os.ServiceManager")
                .getDeclaredMethod("getService", String.class).invoke(null, "appops");
        if (binderObj == null) throw new IllegalStateException("appops binder unavailable");
        Class<?> aidl = Class.forName("com.android.internal.app.IAppOpsService");
        service = Class.forName("com.android.internal.app.IAppOpsService$Stub")
                .getMethod("asInterface", binderType).invoke(null, binderObj);
        Class<?> mgr = Class.forName("android.app.AppOpsManager");
        Class<?> ctxType = Class.forName("android.content.Context");
        Constructor<?> ctor = null;
        try {
            ctor = mgr.getDeclaredConstructor(ctxType, aidl);
        } catch (NoSuchMethodException ignored) {
            for (Constructor<?> c : mgr.getDeclaredConstructors()) {
                Class<?>[] pts = c.getParameterTypes();
                if (pts.length == 2 && pts[0].isAssignableFrom(ctxType) && pts[1].isAssignableFrom(aidl)) {
                    ctor = c;
                    break;
                }
            }
        }
        if (ctor == null) throw new NoSuchMethodException("compatible AppOpsManager(Context, IAppOpsService) constructor not found");
        ctor.setAccessible(true);
        appopsManager = ctor.newInstance(null, service);

        modeAllow = resolveModeConst(mgr, "MODE_ALLOWED", 0);
        modeIgnore = resolveModeConst(mgr, "MODE_IGNORED", 1);
        modeDeny = resolveModeConst(mgr, "MODE_ERRORED", 2);
        modeDefault = resolveModeConst(mgr, "MODE_DEFAULT", 3);
        modeForeground = resolveModeConst(mgr, "MODE_FOREGROUND", 4);

        cbType = Class.forName("android.app.AppOpsManager$OnOpChangedListener");
        try {
            startWatchingMethod = mgr.getMethod("startWatchingMode", String.class, String.class, cbType);
            watchUsesIntOp = false;
            watchArgCount = 3;
        } catch (NoSuchMethodException e1) {
            try {
                startWatchingMethod = mgr.getMethod("startWatchingMode", int.class, String.class, cbType);
                watchUsesIntOp = true;
                watchArgCount = 3;
            } catch (NoSuchMethodException e2) {
                try {
                    startWatchingMethod = mgr.getMethod("startWatchingMode", int.class, String.class, int.class, cbType);
                    watchUsesIntOp = true;
                    watchArgCount = 4;
                } catch (NoSuchMethodException e3) {
                    startWatchingMethod = mgr.getMethod("startWatchingMode", String.class, String.class, int.class, cbType);
                    watchUsesIntOp = false;
                    watchArgCount = 4;
                }
            }
        }
        try {
            stopWatchingMethod = mgr.getMethod("stopWatchingMode", cbType);
        } catch (NoSuchMethodException err) {
            log("WARN STOP_WATCH_UNAVAILABLE " + oneLine(err));
        }
        try {
            Method strToCode = mgr.getMethod("strOpToOp", String.class);
            codes[0] = ((Number) strToCode.invoke(null, COARSE)).intValue();
            codes[1] = ((Number) strToCode.invoke(null, FINE)).intValue();
        } catch (Throwable ex) {
            codes[0] = 0;
            codes[1] = 1;
            log("WARN OP_CODE_REFLECTION " + oneLine(ex) + "; using coarse=0 fine=1");
        }
        if (codes[0] == codes[1]) throw new IllegalStateException("same code for both location ops");
        try {
            getUidOpsMethod = aidl.getMethod("getUidOps", int.class, int[].class);
            setUidModeMethod = aidl.getMethod("setUidMode", int.class, int.class, int.class);
        } catch (NoSuchMethodException err) {
            getUidOpsMethod = null;
            setUidModeMethod = null;
            log("WARN DIRECT_UNAVAILABLE " + oneLine(err) + "; run --dump-api to inspect signatures");
        }
    }

    private static void linkToDeath() {
        try {
            final Class<?> deathType = Class.forName("android.os.IBinder$DeathRecipient");
            InvocationHandler h = (proxy, method, args) -> {
                String name = method.getName();
                if ("binderDied".equals(name)) {
                    binderDead = true;
                    log("FATAL BINDER_DIED appops_service_lost");
                    System.exit(10);
                    return null;
                }
                if ("hashCode".equals(name)) return System.identityHashCode(proxy);
                if ("equals".equals(name)) return args != null && args.length > 0 && proxy == args[0];
                if ("toString".equals(name)) return "EventGuard-DeathRecipient";
                return null;
            };
            deathRecipient = Proxy.newProxyInstance(deathType.getClassLoader(), new Class<?>[]{deathType}, h);
            binderType.getMethod("linkToDeath", deathType, int.class).invoke(binderObj, deathRecipient, 0);
            log("BINDER_DEATH_LINKED ok");
        } catch (Throwable ex) {
            log("WARN LINK_TO_DEATH_FAILED " + oneLine(ex));
        }
    }

    private static void registerWatch(String opStr, int opCode, String pkg) throws Exception {
        Object opArg = watchUsesIntOp ? Integer.valueOf(opCode) : opStr;
        if (watchArgCount == 4) {
            startWatchingMethod.invoke(appopsManager, opArg, pkg, Integer.valueOf(0), listener);
        } else {
            startWatchingMethod.invoke(appopsManager, opArg, pkg, listener);
        }
    }

    private static int[] directGet(int uid) throws Exception {
        if (getUidOpsMethod == null) throw new UnsupportedOperationException("getUidOps missing");
        Object got = getUidOpsMethod.invoke(service, uid, new int[]{codes[0], codes[1]});
        int[] modes = {modeDefault, modeDefault};
        if (got == null) return modes;
        for (Object packageOps : (List<?>) got) {
            Object entries = packageOps.getClass().getMethod("getOps").invoke(packageOps);
            if (entries == null) continue;
            for (Object entry : (List<?>) entries) {
                String opStr = null;
                try {
                    Object o = entry.getClass().getMethod("getOpStr").invoke(entry);
                    if (o instanceof String) opStr = (String) o;
                } catch (NoSuchMethodException ignored) { }
                int opCode = -1;
                if (opStr == null) {
                    try { opCode = ((Number) entry.getClass().getMethod("getOp").invoke(entry)).intValue(); }
                    catch (NoSuchMethodException ignored) { }
                }
                int mode = ((Number) entry.getClass().getMethod("getMode").invoke(entry)).intValue();
                for (int i = 0; i < 2; i++) {
                    if ((opStr != null && OP_STR[i].equals(opStr)) || (opStr == null && opCode == codes[i])) {
                        modes[i] = mode;
                    }
                }
            }
        }
        return modes;
    }

    private static void directSet(int uid, int index) throws Exception {
        if (setUidModeMethod == null) throw new UnsupportedOperationException("setUidMode missing");
        setUidModeMethod.invoke(service, codes[index], uid, modeIgnore);
    }

    private static void shellSet(String pkg, int index) throws Exception {
        ShellResult r = shell(appOpsCommand("set", androidUser, pkg, OP_NAME[index], "ignore"));
        if (r.rc != 0) throw new IOException("cmd set " + pkg + " " + OP_NAME[index] + " rc=" + r.rc + " " + r.out);
    }

    private static void recordDirectFailure(String kind, String detail, Throwable ex) {
        directErrors++;
        if (directErrors >= DIRECT_ERROR_THRESHOLD) {
            directEnabled = false;
            log("ERROR " + kind + " " + detail + " " + oneLine(ex) + "; threshold reached, switching to shell");
        } else {
            log("WARN " + kind + " " + detail + " " + oneLine(ex) + "; fallback once (" + directErrors + "/" + DIRECT_ERROR_THRESHOLD + ")");
        }
    }

    private static int[] getModes(String pkg, int uid) throws Exception {
        if (directEnabled) {
            try {
                int[] res = directGet(uid);
                directErrors = 0;
                return res;
            } catch (Throwable ex) {
                recordDirectFailure("DIRECT_READ", pkg, ex);
            }
        }
        return shellGet(pkg);
    }

    private static void setIgnore(String pkg, int uid, int i) throws Exception {
        if (directEnabled) {
            try {
                directSet(uid, i);
                directErrors = 0;
                return;
            } catch (Throwable ex) {
                recordDirectFailure("DIRECT_WRITE", pkg + " " + OP_NAME[i], ex);
            }
        }
        shellSet(pkg, i);
    }

    private static boolean preflight() throws Exception {
        if ("shell".equals(backend) || getUidOpsMethod == null || setUidModeMethod == null) return false;
        boolean compared = false;
        for (String pkg : packages) {
            int uid = resolveUid(pkg);
            if (uid < 0) continue;
            compared = true;
            int[] fromDirect = directGet(uid);
            int[] fromShell = shellGet(pkg);
            log("PREFLIGHT " + pkg + " uid=" + uid + " direct=" + Arrays.toString(fromDirect) + " shell=" + Arrays.toString(fromShell));
            if (!Arrays.equals(fromDirect, fromShell)) {
                log("WARNING DIRECT_MISMATCH package=" + pkg + "; selecting shell backend");
                return false;
            }
        }
        return compared;
    }

    private static void enqueue(String pkg, String trigger) {
        synchronized (queued) {
            if (queued.add(pkg)) signals.offer(new Signal(pkg, trigger));
        }
    }

    private static boolean refresh(String pkg, String trigger, long atNs) {
        try {
            int uid = resolveUid(pkg);
            if (uid < 0) {
                uidCache.remove(pkg);
                log("SKIP_NOT_INSTALLED " + pkg + " trigger=" + trigger);
                return true;
            }
            Integer old = uidCache.put(pkg, uid);
            if (old != null && old.intValue() != uid) log("UID_CHANGED " + pkg + " " + old + "->" + uid);
            int[] modes = null;
            for (int readAttempt = 1; readAttempt <= maxRetries; readAttempt++) {
                try { modes = getModes(pkg, uid); break; }
                catch (Exception readError) {
                    log("ERROR READ " + pkg + " attempt=" + readAttempt + " " + oneLine(readError));
                    if (readAttempt < maxRetries) sleepQuietly(100L * readAttempt);
                }
            }
            if (modes == null) { log("ERROR READ_EXHAUSTED " + pkg); return false; }
            boolean normal = (modes[0] == modeIgnore && modes[1] == modeIgnore);
            if (normal) {
                if ("startup".equals(trigger)) log("OK " + pkg + " uid=" + uid + " both=ignore");
                return true;
            }
            for (int i = 0; i < 2; i++) {
                if (modes[i] != modeIgnore) {
                    log("ALERT " + pkg + " uid=" + uid + " op=" + OP_NAME[i] + " mode=" + modes[i] + " trigger=" + trigger);
                }
            }
            if (!restore) {
                log("OBSERVE_ONLY " + pkg + "; not changing AppOps");
                return true;
            }
            for (int attempt = 1; attempt <= maxRetries; attempt++) {
                for (int i = 0; i < 2; i++) {
                    if (modes[i] != modeIgnore) {
                        try {
                            // Refresh ownership before writing a numerical UID:
                            // a removal/reinstall can happen during verification.
                            if (directEnabled && resolveUid(pkg) != uid) {
                                log("WARN UID_CHANGED_DURING_CHECK " + pkg);
                                enqueue(pkg, "uid_changed");
                                return false;
                            }
                            setIgnore(pkg, uid, i);
                        }
                        catch (Exception e) { log("ERROR SET " + pkg + " " + OP_NAME[i] + " attempt=" + attempt + " " + oneLine(e)); }
                    }
                }
                try { modes = getModes(pkg, uid); }
                catch (Exception e) {
                    log("ERROR VERIFY " + pkg + " attempt=" + attempt + " " + oneLine(e));
                    if (attempt == maxRetries) return false;
                    sleepQuietly(100L * attempt);
                    continue;
                }
                if (modes[0] == modeIgnore && modes[1] == modeIgnore) {
                    double elapsed = (System.nanoTime() - atNs) / 1000000.0;
                    log(String.format(Locale.US, "RESTORED %s both=ignore attempt=%d event_to_verification_ms=%.1f backend=%s trigger=%s",
                            pkg, attempt, elapsed, directEnabled ? "direct" : "shell", trigger));
                    return true;
                }
                if (directEnabled) {
                    log("WARNING DIRECT_NO_EFFECT " + pkg + "; selecting shell backend for retry");
                    directEnabled = false;
                }
                if (attempt < maxRetries) sleepQuietly(100L * attempt);
            }
            log("ERROR UNRESOLVED " + pkg + " final_modes=" + Arrays.toString(modes));
            return false;
        } catch (Throwable e) {
            log("ERROR CHECK " + pkg + " trigger=" + trigger + " " + oneLine(e));
            return false;
        }
    }

    private static void sleepQuietly(long ms) {
        try { Thread.sleep(ms); } catch (InterruptedException e) { Thread.currentThread().interrupt(); }
    }

    private static void worker(CountDownLatch initialDone) {
        if (initialDone != null) {
            int checked = 0, failed = 0;
            try {
                long startNs = System.nanoTime();
                for (String p : packages) {
                    if (refresh(p, "startup", startNs)) checked++;
                    else failed++;
                }
                initialChecked = checked;
                initialFailed = failed;
                log((failed == 0 ? "STARTUP_COMPLETE" : "WARNING STARTUP_COMPLETE")
                        + " checked=" + checked + " failed=" + failed + " packages=" + packages.size());
            } finally {
                initialDone.countDown();
            }
        }
        long fallbackNs = TimeUnit.MINUTES.toNanos(fallbackMinutes);
        long due = System.nanoTime() + fallbackNs;
        while (!Thread.currentThread().isInterrupted()) {
            try {
                long remaining = Math.max(0, due - System.nanoTime());
                Signal s = signals.poll(remaining, TimeUnit.NANOSECONDS);
                if (s != null) {
                    synchronized (queued) { queued.remove(s.pkg); }
                    if (!refresh(s.pkg, s.trigger, s.atNs)) log("WARNING TARGET_CHECK_FAILED " + s.pkg);
                }
                if (System.nanoTime() >= due) {
                    log("FALLBACK_SWEEP packages=" + packages.size());
                    int checked = 0, failed = 0;
                    for (String p : packages) {
                        if (refresh(p, "fallback", System.nanoTime())) checked++;
                        else failed++;
                    }
                    log("FALLBACK_COMPLETE checked=" + checked + " failed=" + failed + " packages=" + packages.size());
                    if (failed == 0) log("HEALTH_CHECK_OK packages=" + checked);
                    else log("WARNING HEALTH_CHECK_FAILED packages=" + failed);
                    due = System.nanoTime() + fallbackNs;
                }
            } catch (InterruptedException ex) {
                Thread.currentThread().interrupt();
            } catch (Throwable ex) {
                log("ERROR WORKER " + oneLine(ex));
            }
        }
    }

    private static void lockInstance() throws Exception {
        String lockDir = System.getProperty("eventguard.lock_dir", "/data/adb/eventguard_v03");
        String runtimeDir = System.getenv("EVENTGUARD_LOCK_DIR");
        File dir = new File(runtimeDir == null ? lockDir : runtimeDir);
        if (!dir.exists() && !dir.mkdirs()) throw new IOException("cannot create " + dir);
        singletonChannel = new RandomAccessFile(new File(dir, "instance.lock"), "rw").getChannel();
        singletonLock = singletonChannel.tryLock();
        if (singletonLock == null) throw new IllegalStateException("EventGuard already running");
    }

    private static void installShutdownHook() {
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            if (!binderDead && listener != null && stopWatchingMethod != null && appopsManager != null) {
                Thread t = new Thread(() -> {
                    try { stopWatchingMethod.invoke(appopsManager, listener); } catch (Throwable ignored) { }
                }, "EventGuard-unwatch");
                t.setDaemon(true);
                t.start();
                try { t.join(1000); } catch (InterruptedException ignored) { }
            }
            try { if (singletonLock != null && singletonLock.isValid()) singletonLock.release(); } catch (Throwable ignored) { }
            try { if (singletonChannel != null) singletonChannel.close(); } catch (Throwable ignored) { }
        }, "EventGuard-shutdown"));
    }

    private static void testPackageEvents() throws Exception {
        Path dir = Files.createTempDirectory("eventguard-watcher");
        Path noise = dir.resolve("unrelated.xml");
        Path next = dir.resolve("temporary.xml");
        Path registry = dir.resolve("package-restrictions.xml");
        try (WatchService watcher = FileSystems.getDefault().newWatchService()) {
            watchDirectory(watcher, dir);
            Files.write(noise, new byte[]{1});
            Files.write(next, new byte[]{1});
            Files.move(next, registry, StandardCopyOption.ATOMIC_MOVE);
            boolean matched = false;
            long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3);
            while (!matched && System.nanoTime() < deadline) {
                WatchKey key = watcher.poll(Math.max(0, deadline - System.nanoTime()), TimeUnit.NANOSECONDS);
                if (key == null) break;
                for (WatchEvent<?> event : key.pollEvents()) {
                    boolean relevant = packageSignal(event, Collections.singleton(registry.getFileName().toString()));
                    if (event.kind() == StandardWatchEventKinds.OVERFLOW) throw new Error("test watch overflow");
                    if (relevant && !registry.getFileName().equals(event.context())) throw new Error("unrelated file accepted");
                    matched |= relevant;
                }
                key.reset();
            }
            if (!matched) throw new Error("atomic package registry replacement did not signal");
        } finally {
            Files.deleteIfExists(noise);
            Files.deleteIfExists(next);
            Files.deleteIfExists(registry);
            Files.deleteIfExists(dir);
        }
    }

    private static void selfTest() throws Exception {
        if (!Arrays.equals(appOpsCommand("get", 0, "a.b", "FINE_LOCATION", null),
                new String[]{"/system/bin/cmd", "appops", "get", "--user", "0", "--uid", "a.b", "FINE_LOCATION"})) throw new Error("explicit owner");
        if (!Arrays.equals(appOpsCommand("set", 10, "a.b", "COARSE_LOCATION", "ignore"),
                new String[]{"/system/bin/cmd", "appops", "set", "--user", "10", "--uid", "a.b", "COARSE_LOCATION", "ignore"})) throw new Error("explicit secondary user");
        if (parseShellMode("Uid mode: FINE_LOCATION: ignore\nFINE_LOCATION: default", "FINE_LOCATION") != 1) throw new Error("ignore parser");
        if (parseShellMode("FINE_LOCATION: default", "FINE_LOCATION") != 3) throw new Error("default parser");
        if (parseShellMode("Uid mode: COARSE_LOCATION: foreground", "COARSE_LOCATION") != 4) throw new Error("foreground parser");
        if (parseShellMode("Uid mode: FINE_LOCATION: ignore; rejectTime=+2m10s ago", "FINE_LOCATION") != 1) throw new Error("suffix parser");
        if (parseShellMode("  Uid mode:  COARSE_LOCATION:  allow  (deviceId=default:0)", "COARSE_LOCATION") != 0) throw new Error("spaced/deviceId parser");
        if (parseShellMode("FINE_LOCATION: ignore", "FINE_LOCATION") != 3) throw new Error("pkg mode must not match uid mode");
        if (parsePackageUid("package:a.b.extra uid:1010001", "a.b", 10, 1010000, 1100000) != -1) throw new Error("exact package lookup");
        if (parsePackageUid("package:a.b uid:1010001", "a.b", 10, 1010000, 1100000) != 1010001) throw new Error("per-user UID lookup");
        try {
            parsePackageUid("package:a.b uid:10001", "a.b", 10, 1010000, 1100000);
            throw new Error("accepted UID for different user");
        } catch (IOException expected) { }
        try {
            parsePackageUid("Error: service unavailable", "a.b", 0, 10000, 100000);
            throw new Error("accepted package manager error as not installed");
        } catch (IOException expected) { }
        enqueue("a.b", "one"); enqueue("a.b", "two"); enqueue("b.c", "one");
        if (signals.size() != 2) throw new Error("event coalescing");
        Signal s = signals.remove();
        synchronized (queued) { queued.remove(s.pkg); }
        enqueue("a.b", "three");
        if (signals.size() != 2) throw new Error("event while checking");
        signals.clear();
        synchronized (queued) { queued.clear(); }
        if (!shouldFileLog("ALERT x") || !shouldFileLog("RESTORED x") || shouldFileLog("FALLBACK_SWEEP packages=6")) {
            throw new Error("critical log filters");
        }
        System.out.println("SELFTEST_OK shell_mode_parser, coalescing, log_filters");
    }

    private static void usage() {
        System.out.println("EventGuard " + VERSION + ": EventGuard <probe|observe|restore|validate> <packages.txt> <settings.properties>\nOr: EventGuard --selftest | --test-package-watch | --dump-api");
    }

    public static void main(String[] args) {
        try {
            if (args.length == 1 && "--selftest".equals(args[0])) { selfTest(); return; }
            if (args.length == 1 && "--test-package-watch".equals(args[0])) {
                testPackageEvents();
                System.out.println("PACKAGE_WATCH_TEST_OK");
                return;
            }
            if (args.length == 1 && "--dump-api".equals(args[0])) { dumpApi(); return; }
            if (args.length != 3 || !Arrays.asList("probe", "observe", "restore", "validate").contains(args[0])) {
                usage();
                System.exit(2);
                return;
            }
            String mode = args[0];
            restore = "restore".equals(mode);
            boolean validateOnly = "validate".equals(mode);
            loadSettings(args[2], "observe".equals(mode) && System.getenv("EVENTGUARD_LOCK_DIR") == null);
            loadPackages(args[1]);
            if (validateOnly) {
                System.out.println("CONFIG_OK packages=" + packages.size() + " user=" + androidUser);
                return;
            }
            log("START version=" + VERSION + " mode=" + mode + " user=" + androidUser
                    + " packages=" + packages.size() + " backend_config=" + backend
                    + " fallback=" + fallbackMinutes + "min runtime_permissions_untouched=true SELinux_untouched=true");
            connect();
            log("BINDER_CONNECTED coarse=" + codes[0] + " fine=" + codes[1]
                    + " watch_int_op=" + watchUsesIntOp + " watch_args=" + watchArgCount);
            try { directEnabled = preflight(); }
            catch (Throwable ex) {
                log("WARNING DIRECT_PREFLIGHT_FAILED " + oneLine(ex) + "; using shell");
                directEnabled = false;
            }
            log("BACKEND_SELECTED " + (directEnabled ? "direct" : "shell"));
            if ("probe".equals(mode)) {
                int tested = 0, failed = 0;
                for (String pkg : packages) {
                    int uid = resolveUid(pkg);
                    if (uid < 0) { log("PROBE SKIP_NOT_INSTALLED " + pkg); continue; }
                    int[] direct = null;
                    try { direct = directGet(uid); }
                    catch (Throwable ex) { log("PROBE DIRECT_ERROR " + pkg + " " + oneLine(ex)); }
                    try {
                        log("PROBE " + pkg + " uid=" + uid + " direct=" + Arrays.toString(direct) + " shell=" + Arrays.toString(shellGet(pkg)));
                        tested++;
                    } catch (Throwable ex) {
                        failed++;
                        log("PROBE SHELL_ERROR " + pkg + " " + oneLine(ex));
                    }
                }
                log("PROBE_COMPLETE read_only=true checked=" + tested + " failed=" + failed);
                if (failed > 0 || tested == 0) System.exit(3);
                return;
            }
            lockInstance();
            installShutdownHook();
            linkToDeath();
            Class<?> looper = Class.forName("android.os.Looper");
            looper.getMethod("prepare").invoke(null);
            InvocationHandler handler = (proxy, method, a) -> {
                String name = method.getName();
                if ("onOpChanged".equals(name)) {
                    if (a != null && a.length >= 3 && a[2] instanceof Integer && ((Integer) a[2]).intValue() != androidUser) {
                        return null;
                    }
                    String op = a != null && a.length > 0 ? String.valueOf(a[0]) : "?";
                    String pkg = a != null && a.length > 1 ? String.valueOf(a[1]) : "?";
                    if (packages.contains(pkg)) enqueue(pkg, "callback_" + op);
                    return null;
                }
                if ("hashCode".equals(name)) return System.identityHashCode(proxy);
                if ("equals".equals(name)) return a != null && a.length > 0 && proxy == a[0];
                if ("toString".equals(name)) return "EventGuard-" + VERSION + "-listener";
                return null;
            };
            listener = Proxy.newProxyInstance(cbType.getClassLoader(), new Class<?>[]{cbType}, handler);
            int registered = 0;
            for (String pkg : packages) {
                for (int i = 0; i < 2; i++) {
                    try {
                        registerWatch(OP_STR[i], codes[i], pkg);
                        registered++;
                    } catch (Exception ex) {
                        log("WARN WATCH_REGISTRATION " + pkg + " " + OP_NAME[i] + " " + oneLine(ex));
                    }
                }
            }
            if (registered != 2 * packages.size()) log("WARN APPOPS_WATCH_PARTIAL registered=" + registered
                    + " requested=" + (2 * packages.size()));
            log("REGISTERED " + registered + " op/package subscriptions");
            startPackageWatch();
            CountDownLatch initialDone = new CountDownLatch(1);
            Thread checker = new Thread(() -> worker(initialDone), "EventGuard-v04-worker");
            checker.setDaemon(true);
            checker.start();
            if (!initialDone.await(90, TimeUnit.SECONDS)) {
                log("FATAL INITIAL_PASS_TIMEOUT packages=" + packages.size());
                System.exit(11);
                return;
            }
            if (initialFailed == 0) {
                log("READY mode=" + mode + " backend=" + (directEnabled ? "direct" : "shell")
                        + " fallback=" + fallbackMinutes + "min initial_checked=" + initialChecked);
            } else {
                log("WARNING INITIAL_PASS_FAILED checked=" + initialChecked + " failed=" + initialFailed);
            }
            looper.getMethod("loop").invoke(null);
        } catch (Throwable ex) {
            log("FATAL " + oneLine(ex));
            ex.printStackTrace(System.err);
            System.exit(1);
        }
    }
}
