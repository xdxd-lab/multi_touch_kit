using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;
using MultiTouchKit;

internal static class UdpPerf
{
    [DllImport("libSystem.dylib")]
    static extern ulong clock_gettime_nsec_np(int clock);

    static long s_Timeouts;

    static int Main(string[] args)
    {
        CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
        int seconds = int.Parse(args[1]);
        using var transport = new UdpTransport(0, true, null, 0);
        if (!transport.Start()) return 1;
        // Read the ephemeral endpoint without adding a benchmark API to the Unity package.
        var client = (UdpClient)typeof(UdpTransport).GetField("m_Client",
            BindingFlags.Instance | BindingFlags.NonPublic).GetValue(transport);
        var port = ((IPEndPoint)client.Client.LocalEndPoint).Port;
        Console.WriteLine($"READY {port}");
        return args[0] == "active" ? Active(transport, seconds) : Idle(seconds, args[0] == "idle-exceptions");
    }

    static int Idle(int seconds, bool observeExceptions)
    {
        if (observeExceptions)
        {
            AppDomain.CurrentDomain.FirstChanceException += (_, e) =>
            {
                if (Thread.CurrentThread.Name == "MultiTouchKit UDP" && e.Exception is SocketException socket &&
                    (socket.SocketErrorCode == SocketError.TimedOut || socket.SocketErrorCode == SocketError.WouldBlock))
                    Interlocked.Increment(ref s_Timeouts);
            };
        }
        var method = typeof(GC).GetMethod("GetTotalAllocatedBytes", new[] { typeof(bool) });
        var allocated = method == null ? null : (Func<bool, long>)Delegate.CreateDelegate(typeof(Func<bool, long>), method);
        using var process = Process.GetCurrentProcess();
        Thread.Sleep(500);
        process.Refresh();
        var startCpu = process.TotalProcessorTime;
        var startAlloc = allocated?.Invoke(true);
        var initialTimeouts = Interlocked.Read(ref s_Timeouts);
        var clock = Stopwatch.StartNew();
        Thread.Sleep(seconds * 1000);
        double elapsed = clock.Elapsed.TotalSeconds;
        var bytes = allocated?.Invoke(true) - startAlloc;
        long? timeouts = observeExceptions ? Interlocked.Read(ref s_Timeouts) - initialTimeouts : (long?)null;
        process.Refresh();
        var cpuMs = (process.TotalProcessorTime - startCpu).TotalMilliseconds;
        Console.WriteLine($"IDLE {elapsed:F4} {cpuMs:F3} {bytes?.ToString() ?? "-"} {timeouts?.ToString() ?? "-"}");
        return 0;
    }

    static int Active(UdpTransport transport, int seconds)
    {
        const int uptimeRaw = 8; // Darwin CLOCK_UPTIME_RAW, same clock as mtk-server's mach_absolute_time.
        var latencies = new List<double>(seconds * 130);
        var output = new List<MultiTouchTouch>(32);
        var shortStarts = new Dictionary<ulong, ulong>();
        var warmDeadline = Stopwatch.StartNew();
        uint? previousSeq = null;
        ulong? firstTimestamp = null;
        int gaps = 0;
        int shortEnds = 0;
        while (firstTimestamp.HasValue || warmDeadline.Elapsed.TotalSeconds < 8)
        {
            output.Clear();
            transport.Poll(output);
            ulong seenAt = clock_gettime_nsec_np(uptimeRaw);
            foreach (var touch in output)
            {
                if (!firstTimestamp.HasValue) firstTimestamp = touch.TimestampNs;
                // Drop the first second to warm JIT and collections.
                if (touch.TimestampNs < firstTimestamp.Value + 1_000_000_000) continue;
                if (touch.TimestampNs >= firstTimestamp.Value + (ulong)(seconds + 1) * 1_000_000_000)
                    return Report(latencies, gaps, shortEnds);
                if (touch.TimestampNs > seenAt) return 2;
                if (touch.FrameSequence != previousSeq)
                {
                    if (previousSeq.HasValue) gaps += checked((int)(touch.FrameSequence - previousSeq.Value - 1));
                    previousSeq = touch.FrameSequence;
                    latencies.Add((seenAt - touch.TimestampNs) / 1000.0);
                }
                if (touch.ContactId < 2) continue;
                if (touch.Phase == MultiTouchPhase.Began) shortStarts[touch.Id] = touch.TimestampNs;
                if (touch.Phase == MultiTouchPhase.Ended && shortStarts.TryGetValue(touch.Id, out ulong start))
                {
                    var duration = touch.TimestampNs - start;
                    if (duration >= 15_000_000 && duration <= 75_000_000) shortEnds++;
                    shortStarts.Remove(touch.Id);
                }
            }
            if (warmDeadline.Elapsed.TotalSeconds > seconds + 9) return 3;
            Thread.Sleep(1);
        }
        return 4;
    }

    static int Report(List<double> us, int gaps, int shortEnds)
    {
        us.Sort();
        if (us.Count == 0 || shortEnds == 0) return 5;
        double At(double percentile) => us[(int)Math.Ceiling(percentile * us.Count) - 1];
        Console.WriteLine($"ACTIVE {us.Count} {gaps} {shortEnds} {At(.50):F1} {At(.95):F1} {At(.99):F1}");
        return 0;
    }
}
