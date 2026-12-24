using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using MultiTouchKit;
using UnityEngine;
using Manager = MultiTouchKit.MultiTouchKitManager;
using Native = MultiTouchKit.MultiTouchKitNative;

public sealed class KeyWindowProbe : MonoBehaviour
{
    [StructLayout(LayoutKind.Sequential)]
    struct Geometry
    {
        public double left, bottom, width, height, x, y, w, h, scale;
        public uint display, window, windowDisplay;

        // NSScreen and content rectangles share AppKit's lower-left origin, in points.
        public Vector2 PanelInput(Vector2 fraction) => new Vector2(
            (float)((x + fraction.x * w - left) / width),
            (float)(1 - (y + fraction.y * h - bottom) / height));

        public bool MatchesScreen => Math.Abs(w * scale - Screen.width) <= 1 &&
                                     Math.Abs(h * scale - Screen.height) <= 1;
        public override string ToString() =>
            $"panel=({left},{bottom},{width},{height}) content=({x},{y},{w},{h}) scale={scale} " +
            $"screen={Screen.width}x{Screen.height} id={display} window={window} windowDisplay={windowDisplay}";
    }

    [DllImport("WindowProbe")] static extern void focusPlayer();
    [DllImport("WindowProbe")] static extern int placeWindow(uint vendor, uint model, int layout);
    [DllImport("WindowProbe")] static extern int readWindow(uint vendor, uint model, out Geometry geometry);

    static readonly Vector2[] Targets = {
        new Vector2(.1f, .1f), new Vector2(.9f, .1f), new Vector2(.5f, .5f),
        new Vector2(.1f, .9f), new Vector2(.9f, .9f)
    };
    static Vector2 Target(int i) => Vector2.Scale(Targets[i], new Vector2(Screen.width, Screen.height));
    static float Limit => Mathf.Min(Screen.width, Screen.height) * .02f;
    static string XY(Vector2 p) => $"({p.x:F6},{p.y:F6})";
    static void Log(string text) => Debug.Log("MTK " + text);

    Manager manager;
    uint vendor, model;
    Geometry geometry;
    string mode, output;
    bool ready, finished, passed = true;
    int count;
    readonly HashSet<ulong> ids = new HashSet<ulong>();
    readonly Vector2[] hits = new Vector2[Targets.Length];
    readonly bool[] ok = new bool[Targets.Length];
    float maxError;
    Texture2D disk;

    static string Argument(string name)
    {
        var args = Environment.GetCommandLineArgs();
        int index = Array.IndexOf(args, name);
        return index >= 0 && index + 1 < args.Length ? args[index + 1] : "";
    }

    void Fail(string reason)
    {
        ready = false;
        Log($"{mode} FAIL {reason}");
        Application.Quit(1);
    }

    IEnumerator Start()
    {
        CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
        Application.targetFrameRate = 60;
        mode = Argument("-mtk-mode");
        output = Argument("-mtk-output");
        var edid = Argument("-mtk-edid").Split(':');
        if ((mode != "audit" && mode != "touch") || !Directory.Exists(output) || edid.Length != 2 ||
            !uint.TryParse(edid[0], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out vendor) ||
            !uint.TryParse(edid[1], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out model))
        {
            Fail("Use run.command [audit|touch] [vendor:model]");
            yield break;
        }

        // AddComponent on an active object would start the default Native transport immediately.
        var source = new GameObject("UDP only");
        source.SetActive(false);
        manager = source.AddComponent<Manager>();
        manager.transport = Manager.TransportMode.Udp;
        manager.feedInputSystem = false;
        manager.screenMapping = Manager.ScreenMappingMode.KeyWindow;
        manager.displaySelector = $"edid:{vendor:x4}:{model:x4}";
        source.SetActive(true);
        Log($"{mode} Unity={Application.unityVersion} os={SystemInfo.operatingSystem} cpu={SystemInfo.processorType} " +
            $"IsAvailable={Native.IsAvailable} UDP={manager.IsRunning} selector={manager.displaySelector} " +
            $"TouchDisplayId={manager.TouchDisplayId} displayId={manager.displayId}");
        if (!Native.IsAvailable || !manager.IsRunning || manager.TouchDisplayId == 0 || manager.displayId != 0)
        {
            Fail("Missing bundle, UDP listener or display");
            yield break;
        }

        disk = MakeDisk();
        focusPlayer();
        for (int layout = mode == "audit" ? 0 : 1; layout <= 1; layout++)
        {
            var previous = geometry;
            double deadline = Time.realtimeSinceStartupAsDouble + 10;
            int placed;
            while ((placed = placeWindow(vendor, model, layout)) > 1 && Time.realtimeSinceStartupAsDouble < deadline)
                yield return null;
            if (placed != 1)
            {
                Fail(placed switch {
                    -1 => "EDID missing or ambiguous",
                    2 => "Player is not the active application",
                    3 => "No key window",
                    _ => "Key window is not the visible main window"
                });
                yield break;
            }
            int stable = 0, status = 0;
            while (stable < 5 && Time.realtimeSinceStartupAsDouble < deadline)
            {
                yield return null;
                status = readWindow(vendor, model, out var current);
                bool valid = status == 1 && current.MatchesScreen;
                stable = valid && current.Equals(geometry) ? stable + 1 : 0;
                geometry = current;
            }
            Log($"layout={layout} {geometry} status={status} stable={stable} limit={Limit:F3}px");
            if (stable < 5 || geometry.display != manager.TouchDisplayId ||
                (previous.window != 0 && (geometry.window != previous.window ||
                 (geometry.x == previous.x && geometry.y == previous.y) ||
                 (geometry.w == previous.w && geometry.h == previous.h))))
            {
                Fail("Window/display mismatch, unstable geometry or missing move/resize");
                yield break;
            }
            if (mode == "audit")
            {
                for (int i = 0; i < Targets.Length; i++)
                {
                    var uv = geometry.PanelInput(Targets[i]);
                    passed &= Measure(i, uv, manager.ToScreen(uv));
                }
            }
        }

        ready = true;
        if (mode == "audit")
        {
            // Render the same target UI, without accepting or synthesizing touches.
            yield return Capture("preview.png");
            Finish();
            yield break;
        }

        Log("touch READY UDP 127.0.0.1:7777, one finger, targets 1-5, mouse ignored");
        Manager.TouchReceived += OnTouch;
        while (count < Targets.Length && ready) yield return null;
        Manager.TouchReceived -= OnTouch;
        if (!ready) yield break;
        finished = true;
        yield return Capture("result.png");
        yield return new WaitForSecondsRealtime(4);
        Finish();
    }

    void OnDestroy() => Manager.TouchReceived -= OnTouch;

    void OnTouch(MultiTouchTouch touch)
    {
        if (!ready || count >= Targets.Length || touch.Phase != MultiTouchPhase.Began) return;
        if (touch.DeviceId <= 0 || manager.ActiveTouches.Count != 1 || !ids.Add(touch.Id))
        {
            Log($"ignored UDP device={touch.DeviceId} id={touch.Id} active={manager.ActiveTouches.Count}");
            return;
        }
        if (readWindow(vendor, model, out var current) != 1 || !geometry.Equals(current) ||
            !current.MatchesScreen || manager.TouchDisplayId != current.display)
        {
            Fail($"Focus or geometry changed at target {count + 1}: {current}");
            return;
        }
        Log($"UDP Began device={touch.DeviceId} id={touch.Id} frame={touch.FrameSequence} timestamp={touch.TimestampNs}");
        ok[count] = Measure(count, touch.Normalized, touch.ScreenPosition);
        passed &= ok[count];
        hits[count++] = touch.ScreenPosition;
    }

    bool Measure(int i, Vector2 uv, Vector2 actual)
    {
        int rc = Native.mtk_map_to_window(uv.x, uv.y, manager.displayId, out float x, out float y);
        var native = new Vector2(x, y);
        var expected = Target(i);
        float error = Vector2.Distance(expected, actual);
        maxError = Mathf.Max(maxError, error);
        bool match = rc == Native.Ok && native.Equals(actual) && error <= Limit;
        Log($"point={i + 1} uv={XY(uv)} target={XY(expected)} rc={rc} native={XY(native)} " +
            $"manager={XY(actual)} error={error:F6}px pass={match}");
        return match;
    }

    IEnumerator Capture(string name)
    {
        yield return new WaitForEndOfFrame();
        var frame = ScreenCapture.CaptureScreenshotAsTexture();
        File.WriteAllBytes(Path.Combine(output, name), frame.EncodeToPNG());
        Destroy(frame);
    }

    void Finish()
    {
        Log($"maxError={maxError:F6}px");
        Log(mode + (passed ? " PASS" : " FAIL"));
        Application.Quit(passed ? 0 : 1);
    }

    static Texture2D MakeDisk()
    {
        var texture = new Texture2D(128, 128, TextureFormat.RGBA32, false);
        for (int y = 0; y < 128; y++)
            for (int x = 0; x < 128; x++)
                texture.SetPixel(x, y, new Vector2(x - 63.5f, y - 63.5f).magnitude < 63 ? Color.white : Color.clear);
        texture.Apply();
        return texture;
    }

    void Dot(Vector2 p, float radius, Color color)
    {
        GUI.color = color;
        GUI.DrawTexture(new Rect(p.x - radius, Screen.height - p.y - radius, radius * 2, radius * 2), disk);
        GUI.color = Color.white;
    }

    void OnGUI()
    {
        if (!ready || Event.current.type != EventType.Repaint) return;
        var label = new GUIStyle(GUI.skin.label) { alignment = TextAnchor.MiddleCenter,
            fontSize = Mathf.RoundToInt(Limit * 1.35f), fontStyle = FontStyle.Bold };
        string title = finished ? $"{(passed ? "PASS" : "FAIL")}    Max error {maxError:F1} / {Limit:F1} px" :
            $"Tap the yellow center    {count + 1} / 5";
        GUI.Label(new Rect(0, Screen.height * .14f, Screen.width, Limit * 3), title, label);
        for (int i = 0; i < Targets.Length; i++)
        {
            Vector2 p = Target(i);
            Color color = i < count ? (ok[i] ? Color.green : Color.red) :
                i == count ? new Color32(255, 210, 65, 255) : new Color32(110, 150, 181, 255);
            Dot(p, Limit + 3, color);
            Dot(p, Limit, new Color32(12, 25, 41, 255));
            Dot(p, Limit * .28f, color);
            GUI.Label(new Rect(p.x - Limit, Screen.height - p.y - Limit * 3.6f, Limit * 2, Limit * 2),
                      (i + 1).ToString(), label);
            if (i < count) Dot(hits[i], Limit * .23f, Color.white);
        }
    }
}
