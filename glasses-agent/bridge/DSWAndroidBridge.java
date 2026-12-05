import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.lang.reflect.Array;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.util.Base64;
import java.util.List;

/**
 * Persistent zero-dependency Android Binder bridge for ds-workspace (~5 KB DEX).
 * Launched by `dsw-agent` via `app_process64` under `adb shell` (uid=2000, zero Root).
 *
 * Protocol on stdin (line-oriented, flushed immediately):
 *   S <vscroll> <hscroll> [normX normY] -> Injects native MotionEvent.ACTION_SCROLL directly
 *                                          into the active ON 2D UnityVD VirtualDisplay (0% click risk!)
 *   T <base64_utf8>                     -> Commits arbitrary UTF-8 (Chinese/emoji) directly via
 *                                          IInputMethodManager.commitTextToCurrentClient (~0.3ms!)
 *   Q                                   -> Clean exit
 */
public final class DSWAndroidBridge {
    private static final int ACTION_SCROLL = 8;
    private static final int SOURCE_MOUSE = 0x2002;
    private static final int TOOL_TYPE_MOUSE = 3;
    private static final int AXIS_VSCROLL = 9;
    private static final int AXIS_HSCROLL = 10;
    private static final int INJECT_ASYNC = 0;
    private static final int DISPLAY_STATE_ON = 2;

    private static final long DISPLAY_CACHE_MS = 200L;

    // Reflected Android framework handles
    private static Method uptimeMillisMethod;
    private static Class<?> ppClass;
    private static Class<?> pcClass;
    private static Method setAxisValueMethod;
    private static Method motionObtainMethod;
    private static Method setDisplayIdMethod;
    private static Object inputManager;
    private static Method injectInputEventMethod;

    private static Object activityTaskManager;
    private static Method getFocusedRootTaskMethod;
    private static Method getAllRootTasksMethod;

    private static Object displayManagerGlobal;
    private static Method getDisplayInfoMethod;

    private static Object inputMethodManager;
    private static Method commitTextMethod;

    // Cached active 2D VirtualDisplay target (refreshed every 200ms so 125Hz scroll stays <0.15ms)
    private static int cachedDisplayId = -1;
    private static float cachedWidth = 1920f;
    private static float cachedHeight = 1080f;
    private static long lastDisplayResolveMs = 0L;
    private static int lastLoggedDisplayId = -999;

    public static void main(String[] args) {
        try {
            initReflection();
            System.out.println("DSW_BRIDGE_READY");
            System.out.flush();

            BufferedReader reader = new BufferedReader(new InputStreamReader(System.in, StandardCharsets.UTF_8));
            String line;
            while ((line = reader.readLine()) != null) {
                if (line.isEmpty()) continue;
                char cmd = line.charAt(0);
                if (cmd == 'S' && line.length() > 2) {
                    handleScroll(line.substring(2));
                } else if (cmd == 'T' && line.length() > 2) {
                    handleCommitText(line.substring(2));
                } else if (cmd == 'Q') {
                    break;
                }
            }
        } catch (Throwable t) {
            System.err.println("[dsw-bridge] fatal: " + t);
        }
    }

    private static void initReflection() throws Exception {
        Class<?> systemClock = Class.forName("android.os.SystemClock");
        uptimeMillisMethod = systemClock.getMethod("uptimeMillis");

        ppClass = Class.forName("android.view.MotionEvent$PointerProperties");
        pcClass = Class.forName("android.view.MotionEvent$PointerCoords");
        setAxisValueMethod = pcClass.getMethod("setAxisValue", int.class, float.class);

        Object dummyPP = Array.newInstance(ppClass, 1);
        Object dummyPC = Array.newInstance(pcClass, 1);
        Class<?> motionEventClass = Class.forName("android.view.MotionEvent");
        motionObtainMethod = motionEventClass.getMethod(
            "obtain",
            long.class, long.class, int.class, int.class,
            dummyPP.getClass(), dummyPC.getClass(),
            int.class, int.class, float.class, float.class,
            int.class, int.class, int.class, int.class
        );

        Class<?> inputEventClass = Class.forName("android.view.InputEvent");
        setDisplayIdMethod = inputEventClass.getMethod("setDisplayId", int.class);

        try {
            Class<?> img = Class.forName("android.hardware.input.InputManagerGlobal");
            inputManager = img.getMethod("getInstance").invoke(null);
        } catch (Throwable t) {
            Class<?> im = Class.forName("android.hardware.input.InputManager");
            inputManager = im.getMethod("getInstance").invoke(null);
        }
        injectInputEventMethod = inputManager.getClass().getMethod("injectInputEvent", inputEventClass, int.class);

        try {
            Class<?> atmClass = Class.forName("android.app.ActivityTaskManager");
            activityTaskManager = atmClass.getMethod("getService").invoke(null);
            getFocusedRootTaskMethod = activityTaskManager.getClass().getMethod("getFocusedRootTaskInfo");
            getAllRootTasksMethod = activityTaskManager.getClass().getMethod("getAllRootTaskInfos");
        } catch (Throwable t) {
            System.err.println("[dsw-bridge] ATM init failed: " + t);
            activityTaskManager = null;
        }

        try {
            Class<?> dmgClass = Class.forName("android.hardware.display.DisplayManagerGlobal");
            displayManagerGlobal = dmgClass.getMethod("getInstance").invoke(null);
            getDisplayInfoMethod = displayManagerGlobal.getClass().getMethod("getDisplayInfo", int.class);
        } catch (Throwable t) {
            System.err.println("[dsw-bridge] DMG init failed: " + t);
            displayManagerGlobal = null;
        }

        try {
            Class<?> smClass = Class.forName("android.os.ServiceManager");
            Object binder = smClass.getMethod("getService", String.class).invoke(null, "input_method");
            if (binder != null) {
                Class<?> stub = Class.forName("com.android.internal.view.IInputMethodManager$Stub");
                inputMethodManager = stub.getMethod("asInterface", Class.forName("android.os.IBinder")).invoke(null, binder);
                commitTextMethod = inputMethodManager.getClass().getMethod("commitTextToCurrentClient", String.class);
            }
        } catch (Throwable t) {
            System.err.println("[dsw-bridge] IMM init failed: " + t);
            inputMethodManager = null;
            commitTextMethod = null;
        }
    }

    private static boolean isIgnoredLauncherActivity(Object topActivity) {
        if (topActivity == null) return true;
        String s = topActivity.toString();
        return s.contains("KeyBoardEmptyActivity")
            || s.contains("CustomUnityPlayerActivity")
            || s.contains("com.inmo.InmoAir3Launcher");
    }

    private static boolean isDisplayOn(int displayId) {
        if (displayManagerGlobal == null || getDisplayInfoMethod == null) return true;
        try {
            Object info = getDisplayInfoMethod.invoke(displayManagerGlobal, displayId);
            if (info == null) return false;
            int state = info.getClass().getField("state").getInt(info);
            return state == DISPLAY_STATE_ON;
        } catch (Throwable t) {
            return true;
        }
    }

    private static void resolveTargetDisplayIfNeeded(long nowMs) {
        if (cachedDisplayId >= 0 && (nowMs - lastDisplayResolveMs) < DISPLAY_CACHE_MS) {
            return;
        }
        lastDisplayResolveMs = nowMs;

        int bestDisplayId = -1;
        if (activityTaskManager != null) {
            try {
                // 1. Prefer focused task if it is a real ON 2D app on a VirtualDisplay
                Object focused = getFocusedRootTaskMethod.invoke(activityTaskManager);
                if (focused != null) {
                    int did = focused.getClass().getField("displayId").getInt(focused);
                    Object top = focused.getClass().getField("topActivity").get(focused);
                    if (did > 0 && !isIgnoredLauncherActivity(top) && isDisplayOn(did)) {
                        bestDisplayId = did;
                    }
                }
            } catch (Throwable ignored) {
            }

            // 2. Otherwise pick the top-most visible + STATE_ON non-launcher VirtualDisplay task
            if (bestDisplayId <= 0) {
                try {
                    @SuppressWarnings("unchecked")
                    List<Object> tasks = (List<Object>) getAllRootTasksMethod.invoke(activityTaskManager);
                    if (tasks != null) {
                        for (Object task : tasks) {
                            int did = task.getClass().getField("displayId").getInt(task);
                            boolean vis = task.getClass().getField("visible").getBoolean(task);
                            Object top = task.getClass().getField("topActivity").get(task);
                            if (did > 0 && vis && !isIgnoredLauncherActivity(top) && isDisplayOn(did)) {
                                bestDisplayId = did;
                                break;
                            }
                        }
                    }
                } catch (Throwable ignored) {
                }
            }
        }

        if (bestDisplayId <= 0) {
            bestDisplayId = 0;
        }

        cachedDisplayId = bestDisplayId;
        float w = 1920f;
        float h = 1080f;
        if (displayManagerGlobal != null && getDisplayInfoMethod != null) {
            try {
                Object info = getDisplayInfoMethod.invoke(displayManagerGlobal, bestDisplayId);
                if (info != null) {
                    int lw = info.getClass().getField("logicalWidth").getInt(info);
                    int lh = info.getClass().getField("logicalHeight").getInt(info);
                    if (lw > 0 && lh > 0) {
                        w = lw;
                        h = lh;
                    }
                }
            } catch (Throwable ignored) {
            }
        }
        cachedWidth = w;
        cachedHeight = h;

        if (cachedDisplayId != lastLoggedDisplayId) {
            lastLoggedDisplayId = cachedDisplayId;
            System.err.println("[dsw-bridge] scroll target display=" + cachedDisplayId + " size=" + (int)w + "x" + (int)h);
        }
    }

    private static void handleScroll(String args) {
        try {
            String[] parts = args.trim().split(" ");
            if (parts.length < 2) return;
            float vscroll = Float.parseFloat(parts[0]);
            float hscroll = Float.parseFloat(parts[1]);
            if (vscroll == 0f && hscroll == 0f) return;

            float normX = parts.length >= 3 ? Float.parseFloat(parts[2]) : 0.5f;
            float normY = parts.length >= 4 ? Float.parseFloat(parts[3]) : 0.5f;
            if (normX < 0.12f) normX = 0.12f;
            if (normX > 0.88f) normX = 0.88f;
            if (normY < 0.25f) normY = 0.25f;
            if (normY > 0.78f) normY = 0.78f;

            long now = (Long) uptimeMillisMethod.invoke(null);
            resolveTargetDisplayIfNeeded(now);

            float sx = cachedWidth * normX;
            float sy = cachedHeight * normY;

            Object pp = ppClass.getDeclaredConstructor().newInstance();
            ppClass.getField("id").setInt(pp, 0);
            ppClass.getField("toolType").setInt(pp, TOOL_TYPE_MOUSE);
            Object ppArr = Array.newInstance(ppClass, 1);
            Array.set(ppArr, 0, pp);

            Object pc = pcClass.getDeclaredConstructor().newInstance();
            pcClass.getField("x").setFloat(pc, sx);
            pcClass.getField("y").setFloat(pc, sy);
            setAxisValueMethod.invoke(pc, AXIS_VSCROLL, vscroll);
            setAxisValueMethod.invoke(pc, AXIS_HSCROLL, hscroll);
            Object pcArr = Array.newInstance(pcClass, 1);
            Array.set(pcArr, 0, pc);

            Object ev = motionObtainMethod.invoke(
                null,
                now, now, ACTION_SCROLL, 1,
                ppArr, pcArr,
                0, 0, 1.0f, 1.0f,
                0, 0, SOURCE_MOUSE, 0
            );
            setDisplayIdMethod.invoke(ev, cachedDisplayId);
            injectInputEventMethod.invoke(inputManager, ev, INJECT_ASYNC);
        } catch (Throwable t) {
            System.err.println("[dsw-bridge] scroll error: " + t);
        }
    }

    private static void handleCommitText(String b64) {
        if (inputMethodManager == null || commitTextMethod == null) return;
        try {
            byte[] utf8 = Base64.getDecoder().decode(b64.trim());
            String text = new String(utf8, StandardCharsets.UTF_8);
            if (!text.isEmpty()) {
                commitTextMethod.invoke(inputMethodManager, text);
            }
        } catch (Throwable t) {
            System.err.println("[dsw-bridge] commit error: " + t);
        }
    }
}
