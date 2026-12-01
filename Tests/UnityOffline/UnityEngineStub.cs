// 離線測試用的 UnityEngine、時鐘與原生橋接替身。實際視窗與畫面尺寸需在 Unity 中驗證。
using System;
using System.Collections.Generic;

namespace UnityEngine
{
    public sealed class DefaultExecutionOrderAttribute : Attribute
    {
        public DefaultExecutionOrderAttribute(int order) { }
    }

    public sealed class AddComponentMenuAttribute : Attribute
    {
        public AddComponentMenuAttribute(string name) { }
    }

    public sealed class TooltipAttribute : Attribute
    {
        public TooltipAttribute(string text) { }
    }

    public class MonoBehaviour
    {
        protected Transform transform { get; } = new Transform();
        protected object gameObject { get; } = new object();
        protected static void Destroy(object instance) { }
        protected static void DontDestroyOnLoad(object instance) { }
    }

    public sealed class Transform { public Transform parent => null; }
    public static class Application { public static bool runInBackground { get; set; } }
    public static class Time { public static int frameCount => 0; }
    public static class Screen
    {
        public static int width { get; set; }
        public static int height { get; set; }
    }

    public struct Vector2
    {
        public float x, y;
        public Vector2(float x, float y) { this.x = x; this.y = y; }
    }

    public static class Debug
    {
        public static readonly List<string> Lines = new List<string>();
        public static void Log(object message) => Lines.Add("I " + message);
        public static void LogWarning(object message) => Lines.Add("W " + message);
        public static void LogError(object message) => Lines.Add("E " + message);
        public static void LogException(Exception exception) => LogError(exception);
    }
}

namespace MultiTouchKit
{
    // MultiTouchTouch 的換算屬性用到；離線測試不需要真正的時鐘
    public static class MultiTouchClock
    {
        public static void Sample() { }
        public static double ToDspTime(ulong ns) => 0;
        public static double ToRealtime(ulong ns) => 0;
    }

    public static class MultiTouchKitNative
    {
        public const int Ok = 0;
        public const int ErrorNoWindow = -5;
        public static bool IsAvailable { get; set; }
        public static int MapResult { get; set; }
        public static int MapCalls { get; private set; }
        public static (float X, float Y, uint DisplayId) LastMap { get; private set; }

        public static int mtk_set_display(string selector) => throw new NotSupportedException();
        public static uint mtk_touch_display_id() => throw new NotSupportedException();

        public static int mtk_map_to_window(float x, float y, uint displayId, out float outX, out float outY)
        {
            MapCalls++;
            LastMap = (x, y, displayId);
            // Include an off-window position to check that the managed layer preserves it.
            outX = -24;
            outY = 720;
            return MapResult;
        }
    }

    // Coordinate tests instantiate the manager without starting a transport.
    internal sealed class NativeTransport : IMultiTouchTransport
    {
        public NativeTransport(bool exclusive, int vendor, int product, bool emitStationary,
                               bool logMessages, float staleTimeout, bool applyCalibration)
            => throw new NotSupportedException();
        public string Name => throw new NotSupportedException();
        public ulong DroppedEventCount => throw new NotSupportedException();
        public void RequestResync() => throw new NotSupportedException();
        public bool Start() => throw new NotSupportedException();
        public void Poll(List<MultiTouchTouch> output) => throw new NotSupportedException();
        public void Dispose() => throw new NotSupportedException();
    }
}
