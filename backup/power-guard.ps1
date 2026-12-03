# Keeps a backup run and Windows standby apart. Dot-source, then:
#   Start-BackupPowerGuard        # at the start of the run
#   Test-BackupSuspended          # true once standby stopped restic
#   Stop-BackupPowerGuard         # in the finally block
#
# Why: on 2026-12-03 17:20 the lid was closed while restic held a shadow copy
# of C: and was retrying the storage box. The machine hung on its way into
# standby, stayed on for six hours, drained 23 Wh and came back only with a
# hard restart (Kernel-Power 41, SleepInProgress=4). 2026-11-05: the same
# event, also during a backup.
#
# Two parts:
#  - a power request "system required" for the whole run: no automatic
#    standby on battery while a backup is running (powercfg /requests lists
#    it). A closed lid or the start menu still put the machine to sleep - no
#    program can refuse that since Windows Vista.
#  - a suspend notification: Windows announces standby and waits about two
#    seconds. The callback stops restic at once, which releases its shadow
#    copy and its connection before the machine sleeps. Nothing is lost but
#    the snapshot in progress; the next run starts from the last complete one.
# The callback runs on a thread pool thread while PowerShell waits for
# restic, so it is plain C#: a PowerShell event action would only run after
# restic had returned (see watch-drive.ps1, Register-ObjectEvent).

if (-not ('BackupPowerGuard' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;

public static class BackupPowerGuard {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct ReasonContext { public uint Version; public uint Flags; public string SimpleReasonString; }
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr PowerCreateRequest(ref ReasonContext context);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool PowerSetRequest(IntPtr request, int type);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool PowerClearRequest(IntPtr request, int type);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr handle);

    delegate uint SuspendCallback(IntPtr context, uint type, IntPtr setting);
    [StructLayout(LayoutKind.Sequential)]
    struct SubscribeParameters { public SuspendCallback Callback; public IntPtr Context; }
    [DllImport("powrprof.dll")] static extern uint PowerRegisterSuspendResumeNotification(uint flags, ref SubscribeParameters recipient, out IntPtr handle);
    [DllImport("powrprof.dll")] static extern uint PowerUnregisterSuspendResumeNotification(IntPtr handle);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct ProcessEntry {
        public uint dwSize, cntUsage, th32ProcessID; public IntPtr th32DefaultHeapID;
        public uint th32ModuleID, cntThreads, th32ParentProcessID; public int pcPriClassBase; public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szExeFile;
    }
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
    [DllImport("kernel32.dll", EntryPoint = "Process32FirstW")] static extern bool Process32First(IntPtr snap, ref ProcessEntry entry);
    [DllImport("kernel32.dll", EntryPoint = "Process32NextW")] static extern bool Process32Next(IntPtr snap, ref ProcessEntry entry);

    const int PowerRequestSystemRequired = 1;
    const uint DeviceNotifyCallback = 2;
    const uint PbtApmSuspend = 4;

    static IntPtr request = IntPtr.Zero;
    static IntPtr registration = IntPtr.Zero;
    static SuspendCallback callback;          // kept alive for the native side
    static int rootPid;
    static DateTime rootStart;
    static volatile bool suspended;
    static volatile int stopped;

    public static bool Suspended { get { return suspended; } }
    public static int Stopped { get { return stopped; } }
    public static bool Holding { get { return request != IntPtr.Zero; } }
    public static bool Listening { get { return registration != IntPtr.Zero; } }

    public static void Start(string reason) {
        Process self = Process.GetCurrentProcess();
        rootPid = self.Id; rootStart = self.StartTime;
        suspended = false; stopped = 0;
        if (request == IntPtr.Zero) {
            ReasonContext ctx = new ReasonContext { Version = 0, Flags = 1, SimpleReasonString = reason };
            IntPtr h = PowerCreateRequest(ref ctx);
            if (h != IntPtr.Zero && h != new IntPtr(-1) && PowerSetRequest(h, PowerRequestSystemRequired)) request = h;
            else if (h != IntPtr.Zero && h != new IntPtr(-1)) CloseHandle(h);
        }
        if (registration == IntPtr.Zero) {
            callback = OnPower;
            SubscribeParameters p = new SubscribeParameters { Callback = callback, Context = IntPtr.Zero };
            IntPtr reg;
            if (PowerRegisterSuspendResumeNotification(DeviceNotifyCallback, ref p, out reg) == 0) registration = reg;
        }
    }

    public static void Stop() {
        if (registration != IntPtr.Zero) { PowerUnregisterSuspendResumeNotification(registration); registration = IntPtr.Zero; }
        if (request != IntPtr.Zero) { PowerClearRequest(request, PowerRequestSystemRequired); CloseHandle(request); request = IntPtr.Zero; }
    }

    static uint OnPower(IntPtr context, uint type, IntPtr setting) {
        if (type == PbtApmSuspend) {
            suspended = true;
            try { stopped = StopDescendants("restic.exe"); } catch { }
        }
        return 0;
    }

    // Every process below this one with the given image name, and what it
    // started (a scoop shim and the real binary under it). A child is created
    // after its parent; anything older only inherited a reused PID.
    public static int StopDescendants(string image) {
        var parentOf = new Dictionary<int, int>();
        var name = new Dictionary<int, string>();
        IntPtr snap = CreateToolhelp32Snapshot(2, 0);
        if (snap == IntPtr.Zero || snap == new IntPtr(-1)) return 0;
        try {
            ProcessEntry e = new ProcessEntry { dwSize = (uint)Marshal.SizeOf(typeof(ProcessEntry)) };
            if (Process32First(snap, ref e)) {
                do { parentOf[(int)e.th32ProcessID] = (int)e.th32ParentProcessID; name[(int)e.th32ProcessID] = e.szExeFile; }
                while (Process32Next(snap, ref e));
            }
        }
        finally { CloseHandle(snap); }

        var below = new List<int>();
        var queue = new Queue<int>();
        queue.Enqueue(rootPid);
        while (queue.Count > 0) {
            int p = queue.Dequeue();
            foreach (var kv in parentOf) {
                if (kv.Value != p || kv.Key == p || below.Contains(kv.Key)) continue;
                try { if (Process.GetProcessById(kv.Key).StartTime < rootStart) continue; } catch { continue; }
                below.Add(kv.Key); queue.Enqueue(kv.Key);
            }
        }
        int n = 0;
        foreach (int pid in below) {
            if (!string.Equals(name[pid], image, StringComparison.OrdinalIgnoreCase)) continue;
            try { Process.GetProcessById(pid).Kill(true); n++; } catch { }
        }
        return n;
    }
}
"@
}

function Start-BackupPowerGuard {
    [BackupPowerGuard]::Start("drive-sync restic backup")
    [pscustomobject]@{ Holding = [BackupPowerGuard]::Holding; Listening = [BackupPowerGuard]::Listening }
}
function Test-BackupSuspended { [BackupPowerGuard]::Suspended }
function Stop-BackupPowerGuard { [BackupPowerGuard]::Stop() }
