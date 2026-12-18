# 应用用量：KNET 实时消费器 + 聚合 + 独立存储（2.2.25 · 批次 2/3）
#
# 口径（规划书 §9）：
#   - 数据由本程序自己测：订阅 Microsoft-Windows-Kernel-Network（GUID {7DD42A49-5329-4832-8DFD-43D979153A88}），
#     Event 10/11 = TCP 发送/接收，42/43 = UDP 发送/接收，UserData[0] = PID、UserData[4] = 字节
#     （与引擎 logman 路线一致；UDP 用独立事件是批次 1 实测确认的）。
#   - 只读事件，不注入、不装驱动；需要管理员（主程序清单本就是 requireAdministrator）。
#   - 事件只在 C# 内聚合，PowerShell 每秒取一次增量快照，绝不逐事件跨语言。
#   - 存储独立于 days.json：traffic\app-usage.json，按「日期 → exe 全路径 → 收发字节」。
#   - 与 L1（按网卡）不同源，不相加；界面必须标注「本程序实时统计 · 自启用起」。
#
# 生命周期：配置开 + 网络页打开 + 已提权 + 不在采集 → 运行；采集开始暂停；退出落盘。
# 失败状态细分：notElevated / conflict / failed，不假装运行。

$script:NetAppEnabled = $false
$script:NetAppState = 'off'        # off|starting|running|idle|paused|notElevated|conflict|failed
$script:NetAppError = ''
$script:NetAppConsumer = $null
$script:NetAppDay = @{}
$script:NetAppPath = $null
$script:NetAppLoaded = $false
$script:NetAppDirty = $false
$script:NetAppLastSave = $null
$script:NetAppLastTick = $null
$script:NetAppPausedByCapture = $false
$script:NetAppLost = 0
$script:NetAppKeepDays = 90
# 2.2.26：后台代理模式——不看页面是否打开，随代理常驻；应用用量默认开启。
# 2.2.29：代理在 dot-source 本模块【之前】设为 $true，顶层不得覆盖！
# 只在未初始化时填空；宿主入口（PerfCapture.ps1）另有显式 $false 声明。
# 历史 bug：这里无条件 $false 覆盖了代理的 $true，导致代理 tick 命中「无 page 消费者」
# 分支提前返回，ETW 消费器从未启动，app-usage.json 停更。
if ($null -eq $script:NetAppAgentMode) { $script:NetAppAgentMode = $false }

$script:NetAppEtwSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public class NetAppRow
{
    public uint Pid;
    public string Path;
    public string Name;
    public long Recv;
    public long Sent;
}

public class NetAppEtw
{
    const uint WNODE_FLAG_TRACED_GUID = 0x00020000;
    const uint EVENT_TRACE_REAL_TIME_MODE = 0x00000100;
    const uint PROCESS_TRACE_MODE_REAL_TIME = 0x00000100;
    const uint PROCESS_TRACE_MODE_EVENT_RECORD = 0x10000000;
    const uint EVENT_CONTROL_CODE_ENABLE_PROVIDER = 1;
    const uint EVENT_TRACE_CONTROL_STOP = 1;
    const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;

    [StructLayout(LayoutKind.Sequential)]
    public struct WNODE_HEADER
    {
        public uint BufferSize;
        public uint ProviderId;
        public ulong HistoricalContext;
        public long TimeStamp;
        public Guid Guid;
        public uint ClientContext;
        public uint Flags;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct EVENT_TRACE_PROPERTIES
    {
        public WNODE_HEADER Wnode;
        public uint BufferSize;
        public uint MinimumBuffers;
        public uint MaximumBuffers;
        public uint MaximumFileSize;
        public uint LogFileMode;
        public uint FlushTimer;
        public uint EnableFlags;
        public int AgeLimit;
        public uint NumberOfBuffers;
        public uint FreeBuffers;
        public uint EventsLost;
        public uint BuffersWritten;
        public uint LogBuffersLost;
        public uint RealTimeBuffersLost;
        public IntPtr LoggerThreadId;
        public uint LogFileNameOffset;
        public uint LoggerNameOffset;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct SYSTEMTIME
    {
        public ushort Year;
        public ushort Month;
        public ushort DayOfWeek;
        public ushort Day;
        public ushort Hour;
        public ushort Minute;
        public ushort Second;
        public ushort Milliseconds;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct TIME_ZONE_INFORMATION
    {
        public int Bias;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string StandardName;
        public SYSTEMTIME StandardDate;
        public int StandardBias;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DaylightName;
        public SYSTEMTIME DaylightDate;
        public int DaylightBias;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct EVENT_TRACE_HEADER
    {
        public ushort Size;
        public ushort FieldTypeFlags;
        public uint Version;
        public uint ThreadId;
        public uint ProcessId;
        public long TimeStamp;
        public Guid Guid;
        public ulong ProcessorTime;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct EVENT_TRACE
    {
        public EVENT_TRACE_HEADER Header;
        public uint InstanceId;
        public uint ParentInstanceId;
        public Guid ParentGuid;
        public IntPtr MofData;
        public uint MofLength;
        public uint ClientContext;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct TRACE_LOGFILE_HEADER
    {
        public uint BufferSize;
        public uint Version;
        public uint ProviderVersion;
        public uint NumberOfProcessors;
        public long EndTime;
        public uint TimerResolution;
        public uint MaximumFileSize;
        public uint LogFileMode;
        public uint BuffersWritten;
        public Guid LogInstanceGuid;
        [MarshalAs(UnmanagedType.LPWStr)] public string LoggerName;
        [MarshalAs(UnmanagedType.LPWStr)] public string LogFileName;
        public TIME_ZONE_INFORMATION TimeZone;
        public long BootTime;
        public long PerfFreq;
        public long StartTime;
        public uint ReservedFlags;
        public uint BuffersLost;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct EVENT_TRACE_LOGFILE
    {
        [MarshalAs(UnmanagedType.LPWStr)] public string LogFileName;
        [MarshalAs(UnmanagedType.LPWStr)] public string LoggerName;
        public long CurrentTime;
        public uint BuffersRead;
        public uint ProcessTraceMode;
        public EVENT_TRACE CurrentEvent;
        public TRACE_LOGFILE_HEADER LogfileHeader;
        public IntPtr BufferCallback;
        public uint BufferSize;
        public uint Filled;
        public uint EventsLost;
        public IntPtr EventRecordCallback;
        public uint IsKernelTrace;
        public IntPtr Context;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct EVENT_DESCRIPTOR
    {
        public ushort Id;
        public byte Version;
        public byte Channel;
        public byte Level;
        public byte Opcode;
        public ushort Task;
        public ulong Keyword;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct ETW_BUFFER_CONTEXT
    {
        public ushort ProcessorIndex;
        public ushort LoggerId;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct EVENT_HEADER
    {
        public ushort Size;
        public ushort HeaderType;
        public ushort Flags;
        public ushort EventProperty;
        public uint ThreadId;
        public uint ProcessId;
        public long TimeStamp;
        public Guid ProviderId;
        public EVENT_DESCRIPTOR EventDescriptor;
        public ulong ProcessorTime;
        public Guid ActivityId;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct EVENT_RECORD
    {
        public EVENT_HEADER EventHeader;
        public ETW_BUFFER_CONTEXT BufferContext;
        public ushort ExtendedDataCount;
        public ushort UserDataLength;
        public IntPtr ExtendedData;
        public IntPtr UserData;
        public IntPtr UserContext;
    }

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint StartTraceW(out ulong SessionHandle, string SessionName, IntPtr Properties);

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern uint EnableTraceEx2(ulong TraceHandle, ref Guid ProviderId, uint ControlCode, byte Level, ulong MatchAnyKeyword, ulong MatchAllKeyword, uint Timeout, IntPtr EnableParameters);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint ControlTraceW(ulong TraceHandle, string SessionName, IntPtr Properties, uint ControlCode);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern ulong OpenTraceW(ref EVENT_TRACE_LOGFILE LogFile);

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern uint ProcessTrace([In] ulong[] HandleArray, uint HandleCount, IntPtr StartTime, IntPtr EndTime);

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern uint CloseTrace(ulong TraceHandle);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool QueryFullProcessImageName(IntPtr h, uint flags, StringBuilder buf, ref uint size);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    delegate void EventRecordCallbackDelegate(IntPtr eventRecord);

    class Ent
    {
        public uint Pid;
        public string Path;
        public string Name;
        public long StartTicks;
        public long Recv;
        public long Sent;
        public DateTime LastSeen;
    }

    Dictionary<uint, Ent> _map = new Dictionary<uint, Ent>();
    object _lock = new object();
    long _events;
    long _lost;
    ulong _session;
    ulong _trace;
    IntPtr _props;
    string _name;
    Thread _thread;
    EVENT_TRACE_LOGFILE _lf;
    EventRecordCallbackDelegate _cb;
    int _stopped;
    int _closed;
    public string LastError = "";

    public long EventCount { get { return Interlocked.Read(ref _events); } }
    public long LostEvents { get { return Interlocked.Read(ref _lost); } }

    static void Zero(IntPtr p, int n)
    {
        for (int i = 0; i < n; i++) Marshal.WriteByte(p, i, 0);
    }

    static string NameOf(string path)
    {
        if (string.IsNullOrEmpty(path)) return "";
        try { return System.IO.Path.GetFileName(path); }
        catch { return path; }
    }

    static string ResolvePath(uint pid, out long startTicks)
    {
        startTicks = 0;
        try
        {
            using (Process p = Process.GetProcessById((int)pid))
            {
                try { startTicks = p.StartTime.ToUniversalTime().Ticks; } catch { }
            }
        }
        catch { }
        IntPtr h = IntPtr.Zero;
        try
        {
            h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
            if (h != IntPtr.Zero)
            {
                StringBuilder sb = new StringBuilder(1024);
                uint size = 1024;
                if (QueryFullProcessImageName(h, 0, sb, ref size)) return sb.ToString();
            }
        }
        catch { }
        finally
        {
            if (h != IntPtr.Zero) CloseHandle(h);
        }
        return "pid:" + pid;
    }

    EVENT_TRACE_PROPERTIES NewProps(int structSize, int total)
    {
        EVENT_TRACE_PROPERTIES p = new EVENT_TRACE_PROPERTIES();
        p.Wnode.BufferSize = (uint)total;
        p.Wnode.Flags = WNODE_FLAG_TRACED_GUID;
        p.Wnode.ClientContext = 1;
        p.BufferSize = 256;
        p.MinimumBuffers = 16;
        p.MaximumBuffers = 64;
        p.FlushTimer = 1;
        p.LogFileMode = EVENT_TRACE_REAL_TIME_MODE;
        p.LoggerNameOffset = (uint)structSize;
        return p;
    }

    public bool Start(string name, string provider, out string err)
    {
        err = "";
        _name = name;
        int size = Marshal.SizeOf(typeof(EVENT_TRACE_PROPERTIES));
        int total = size + (name.Length + 1) * 2;
        _props = Marshal.AllocHGlobal(total);

        Zero(_props, total);
        Marshal.StructureToPtr(NewProps(size, total), _props, false);
        ControlTraceW(0, name, _props, EVENT_TRACE_CONTROL_STOP);

        Zero(_props, total);
        Marshal.StructureToPtr(NewProps(size, total), _props, false);
        for (int i = 0; i < name.Length; i++) Marshal.WriteInt16(_props, size + i * 2, (short)name[i]);

        ulong s;
        uint rc = StartTraceW(out s, name, _props);
        if (rc != 0)
        {
            err = "StartTrace rc=" + rc + " lastError=" + Marshal.GetLastWin32Error();
            Marshal.FreeHGlobal(_props); _props = IntPtr.Zero;
            return false;
        }
        _session = s;

        Guid g = new Guid(provider);
        uint rc2 = EnableTraceEx2(s, ref g, EVENT_CONTROL_CODE_ENABLE_PROVIDER, 5, 0, 0, 0, IntPtr.Zero);
        if (rc2 != 0)
        {
            err = "EnableTraceEx2 rc=" + rc2;
            ControlTraceW(0, name, _props, EVENT_TRACE_CONTROL_STOP);
            Marshal.FreeHGlobal(_props); _props = IntPtr.Zero;
            return false;
        }

        _cb = new EventRecordCallbackDelegate(OnEvent);
        _thread = new Thread(Run);
        _thread.IsBackground = true;
        _thread.Start();
        return true;
    }

    void Run()
    {
        try
        {
            _lf = new EVENT_TRACE_LOGFILE();
            _lf.LoggerName = _name;
            _lf.ProcessTraceMode = PROCESS_TRACE_MODE_REAL_TIME | PROCESS_TRACE_MODE_EVENT_RECORD;
            _lf.EventRecordCallback = Marshal.GetFunctionPointerForDelegate(_cb);
            ulong h = OpenTraceW(ref _lf);
            if (h == 0 || h == ulong.MaxValue)
            {
                LastError = "OpenTrace failed lastError=" + Marshal.GetLastWin32Error();
                return;
            }
            _trace = h;
            ulong[] arr = new ulong[] { h };
            ProcessTrace(arr, 1, IntPtr.Zero, IntPtr.Zero);
            CloseTraceOnce(h);
        }
        catch (Exception ex)
        {
            LastError = ex.Message;
        }
        _trace = 0;
    }

    void CloseTraceOnce(ulong h)
    {
        if (Interlocked.Exchange(ref _closed, 1) == 0)
        {
            try { CloseTrace(h); } catch { }
        }
    }

    void Verify(Ent e)
    {
        long ticks;
        string path = ResolvePath(e.Pid, out ticks);
        bool changed = (ticks != 0 && e.StartTicks != 0 && ticks != e.StartTicks);
        if (changed)
        {
            // PID 复用：换账本，旧进程未上报的增量放弃（最多 5 秒），避免串到新进程
            e.StartTicks = ticks;
            e.Path = path;
            e.Name = NameOf(path);
            e.Recv = 0;
            e.Sent = 0;
        }
        else if (string.IsNullOrEmpty(e.Path) || e.Path.StartsWith("pid:"))
        {
            if (!string.IsNullOrEmpty(path) && !path.StartsWith("pid:"))
            {
                e.Path = path;
                e.Name = NameOf(path);
            }
        }
    }

    void OnEvent(IntPtr ptr)
    {
        try
        {
            EVENT_RECORD r = (EVENT_RECORD)Marshal.PtrToStructure(ptr, typeof(EVENT_RECORD));
            int id = r.EventHeader.EventDescriptor.Id;
            // 10/11 = TCP 发送/接收；42/43 = UDP 发送/接收（独立事件，批次 1 实测确认）。其余（连接/重传/TCPCOPY）不计，避免重复。
            if (id != 10 && id != 11 && id != 42 && id != 43) return;
            if (r.UserData == IntPtr.Zero || r.UserDataLength < 8) return;
            uint pid = (uint)Marshal.ReadInt32(r.UserData, 0);
            int size = Marshal.ReadInt32(r.UserData, 4);
            if (size <= 0 || size > 67108864) return;

            bool isSend = (id == 10 || id == 42);
            Interlocked.Increment(ref _events);
            DateTime now = DateTime.UtcNow;
            lock (_lock)
            {
                Ent e;
                if (!_map.TryGetValue(pid, out e))
                {
                    long ticks;
                    string path = ResolvePath(pid, out ticks);
                    e = new Ent();
                    e.Pid = pid;
                    e.Path = path;
                    e.Name = NameOf(path);
                    e.StartTicks = ticks;
                    _map[pid] = e;
                }
                else if ((now - e.LastSeen).TotalSeconds > 5)
                {
                    Verify(e);
                }
                e.LastSeen = now;
                if (isSend) e.Sent += size; else e.Recv += size;
            }
        }
        catch { }
    }

    static bool IsAlive(uint pid)
    {
        try
        {
            using (Process p = Process.GetProcessById((int)pid)) { return !p.HasExited; }
        }
        catch { return false; }
    }

    public NetAppRow[] GetDelta()
    {
        List<NetAppRow> list = new List<NetAppRow>();
        List<uint> drop = null;
        DateTime now = DateTime.UtcNow;
        lock (_lock)
        {
            foreach (KeyValuePair<uint, Ent> kv in _map)
            {
                Ent e = kv.Value;
                if (e.Recv > 0 || e.Sent > 0)
                {
                    NetAppRow row = new NetAppRow();
                    row.Pid = e.Pid;
                    row.Path = e.Path;
                    row.Name = e.Name;
                    row.Recv = e.Recv;
                    row.Sent = e.Sent;
                    list.Add(row);
                    e.Recv = 0;
                    e.Sent = 0;
                }
                if ((now - e.LastSeen).TotalSeconds > 300 && !IsAlive(e.Pid))
                {
                    if (drop == null) drop = new List<uint>();
                    drop.Add(kv.Key);
                }
            }
            if (drop != null)
            {
                foreach (uint k in drop) _map.Remove(k);
            }
        }
        return list.ToArray();
    }

    public void Stop()
    {
        if (Interlocked.Exchange(ref _stopped, 1) == 1) return;
        if (_props != IntPtr.Zero)
        {
            ControlTraceW(0, _name, _props, EVENT_TRACE_CONTROL_STOP);
            try
            {
                EVENT_TRACE_PROPERTIES p = (EVENT_TRACE_PROPERTIES)Marshal.PtrToStructure(_props, typeof(EVENT_TRACE_PROPERTIES));
                _lost = (long)p.EventsLost + (long)p.RealTimeBuffersLost;
            }
            catch { }
        }
        if (_thread != null && !_thread.Join(5000))
        {
            if (_trace != 0) CloseTraceOnce(_trace);
        }
        if (_props != IntPtr.Zero)
        {
            Marshal.FreeHGlobal(_props);
            _props = IntPtr.Zero;
        }
    }
}
'@

function Initialize-NetAppUsage {
    if ($script:NetAppLoaded) { return }
    $script:NetAppLoaded = $true
    $dir = Join-Path $script:DataDir 'traffic'
    $script:NetAppPath = Join-Path $dir 'app-usage.json'
    try {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    } catch { }
    # 2.2.26：默认开启；老配置缺键或代理模式都按开启处理（应用用量受 netBackground 统一控制）
    $script:NetAppEnabled = $true
    try {
        if (-not $script:NetAppAgentMode -and $null -ne $script:Cfg.netAppUsage) {
            $script:NetAppEnabled = [bool]$script:Cfg.netAppUsage
        }
    } catch { }
    [void](Import-NetAppUsageFile)
}

# 坏文件按 2.2.17 的纪律：先解析到临时表、成功才交换；失败改名留档，绝不把历史覆盖成空。
function Import-NetAppUsageFile {
    $p = $script:NetAppPath
    $tmp = @{}
    if (-not $p -or -not (Test-Path -LiteralPath $p)) {
        $script:NetAppDay = @{}
        return $false
    }
    $ok = $false
    try {
        $doc = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($prop in $doc.PSObject.Properties) {
            if ($prop.Name -notmatch '^\d{4}-\d{2}-\d{2}$') { continue }
            $day = @{}
            foreach ($ap in $prop.Value.PSObject.Properties) {
                $r = 0.0; $s = 0.0; $nm = ''
                try { $r = [double]$ap.Value.r } catch { }
                try { $s = [double]$ap.Value.s } catch { }
                try { $nm = [string]$ap.Value.n } catch { }
                $day[[string]$ap.Name] = @{ n = $nm; r = $r; s = $s }
            }
            $tmp[[string]$prop.Name] = $day
        }
        $ok = $true
    } catch {
        if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
            Write-AppLog ('应用用量读取失败: ' + $_.Exception.Message) 'WARN'
        }
    }
    if (-not $ok) {
        try {
            $bad = $p + '.bad-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json'
            Move-Item -LiteralPath $p -Destination $bad -Force
            if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
                Write-AppLog ('应用用量坏文件已留档: ' + $bad) 'WARN'
            }
        } catch { }
        $script:NetAppDay = @{}
        return $false
    }
    $script:NetAppDay = $tmp
    # 2.2.29：代理写盘、宿主只读——用文件最后写入时间反映真实数据新鲜度，
    # 否则宿主侧 NetAppLastSave 永远为空，界面无法识别「代理停更」。
    try {
        $script:NetAppLastSave = (Get-Item -LiteralPath $p).LastWriteTime
    } catch { }
    return $true
}

function Save-NetAppUsageFile {
    if (-not $script:NetAppPath) { return $false }
    $cut = (Get-Date).AddDays(-$script:NetAppKeepDays).ToString('yyyy-MM-dd')
    foreach ($k in @($script:NetAppDay.Keys)) {
        if ([string]$k -lt $cut) { [void]$script:NetAppDay.Remove($k) }
    }
    try {
        $doc = [ordered]@{}
        $doc['__meta'] = [ordered]@{ v = 1; src = 'knet' }
        foreach ($k in ($script:NetAppDay.Keys | Sort-Object)) {
            $node = [ordered]@{}
            foreach ($path in $script:NetAppDay[$k].Keys) {
                $e = $script:NetAppDay[$k][$path]
                $node[[string]$path] = [ordered]@{
                    n = [string]$e.n
                    r = [math]::Round([double]$e.r, 0)
                    s = [math]::Round([double]$e.s, 0)
                }
            }
            $doc[[string]$k] = $node
        }
        $json = $doc | ConvertTo-Json -Depth 6 -Compress
        $tmp = $script:NetAppPath + '.tmp'
        for ($i = 0; $i -lt 5; $i++) {
            try {
                [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
                Move-Item -LiteralPath $tmp -Destination $script:NetAppPath -Force
                $script:NetAppDirty = $false
                $script:NetAppLastSave = Get-Date
                return $true
            } catch {
                Start-Sleep -Milliseconds 200
            }
        }
    } catch {
        if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
            Write-AppLog ('应用用量落盘失败: ' + $_.Exception.Message) 'WARN'
        }
    }
    return $false
}

function Add-NetAppUsageDelta($Path, $Name, [double]$Recv, [double]$Sent) {
    if (-not $Path) { return }
    if ($Recv -le 0 -and $Sent -le 0) { return }
    $dayKey = (Get-Date).ToString('yyyy-MM-dd')
    if (-not $script:NetAppDay.ContainsKey($dayKey)) { $script:NetAppDay[$dayKey] = @{} }
    $node = $script:NetAppDay[$dayKey]
    if (-not $node.ContainsKey($Path)) { $node[$Path] = @{ n = [string]$Name; r = 0.0; s = 0.0 } }
    $node[$Path].r += $Recv
    $node[$Path].s += $Sent
    if ($Name -and -not $node[$Path].n) { $node[$Path].n = [string]$Name }
    $script:NetAppDirty = $true
}

# 三个固定区间（今日 / 近 7 / 近 30）各算 Top 10；界面本地切换，不额外往返。
function Get-NetAppUsageRanges {
    $today = (Get-Date).Date
    $defs = @(
        @{ key = 'today'; days = 1 },
        @{ key = 'd7'; days = 7 },
        @{ key = 'd30'; days = 30 }
    )
    $out = [ordered]@{}
    foreach ($d in $defs) {
        $from = $today.AddDays(-($d.days - 1)).ToString('yyyy-MM-dd')
        $to = $today.ToString('yyyy-MM-dd')
        $agg = @{}
        $total = 0.0
        foreach ($k in $script:NetAppDay.Keys) {
            if ([string]$k -lt $from -or [string]$k -gt $to) { continue }
            foreach ($path in $script:NetAppDay[$k].Keys) {
                $e = $script:NetAppDay[$k][$path]
                if (-not $agg.ContainsKey($path)) { $agg[$path] = @{ n = [string]$e.n; r = 0.0; s = 0.0 } }
                $agg[$path].r += [double]$e.r
                $agg[$path].s += [double]$e.s
                $total += [double]$e.r + [double]$e.s
            }
        }
        $all = New-Object System.Collections.ArrayList
        foreach ($path in $agg.Keys) {
            $sum = [double]$agg[$path].r + [double]$agg[$path].s
            [void]$all.Add(@{
                name  = [string]$agg[$path].n
                path  = [string]$path
                r     = [math]::Round([double]$agg[$path].r, 0)
                s     = [math]::Round([double]$agg[$path].s, 0)
                total = [math]::Round($sum, 0)
            })
        }
        $top = @($all | Sort-Object @{ Expression = { [double]$_.total }; Descending = $true } | Select-Object -First 10)
        $topSum = 0.0
        foreach ($it in $top) { $topSum += [double]$it.total }
        $out[$d.key] = @{
            total = [math]::Round($total, 0)
            other = [math]::Round([math]::Max(0.0, $total - $topSum), 0)
            top   = $top
        }
    }
    return $out
}

function Send-NetAppUsage {
    if (-not (Get-Command Send-ToUi -ErrorAction SilentlyContinue)) { return }
    try {
        Send-ToUi @{
            type    = 'netAppUsage'
            enabled = [bool]$script:NetAppEnabled
            state   = [string]$script:NetAppState
            error   = [string]$script:NetAppError
            lost    = [long]$script:NetAppLost
            # 2.2.29：数据新鲜度——界面据此提示「数据未更新」，避免停更时仍显示正常
            lastSave = if ($script:NetAppLastSave) { ([datetime]$script:NetAppLastSave).ToString('o') } else { '' }
            ranges  = (Get-NetAppUsageRanges)
        }
    } catch { }
}

function Test-NetAppIsElevated {
    try {
        return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Start-NetAppUsage {
    if ($script:NetAppConsumer) { return }
    if (-not $script:NetAppLoaded) { Initialize-NetAppUsage }
    if (-not (Test-NetAppIsElevated)) {
        $script:NetAppState = 'notElevated'
        $script:NetAppError = '需要管理员权限'
        return
    }
    $script:NetAppState = 'starting'
    try {
        if (-not ('NetAppEtw' -as [type])) {
            Add-Type -TypeDefinition $script:NetAppEtwSource -Language CSharp -ErrorAction Stop
        }
        $c = New-Object NetAppEtw
        $err = ''
        $name = 'PerfCapture-NetApp-' + $PID
        if (-not $c.Start($name, '7DD42A49-5329-4832-8DFD-43D979153A88', [ref]$err)) {
            if ($err -match 'rc=5\b|lastError=5\b') { $script:NetAppState = 'notElevated' }
            elseif ($err -match 'rc=183\b|rc=4201\b') { $script:NetAppState = 'conflict' }
            else { $script:NetAppState = 'failed' }
            $script:NetAppError = $err
            if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
                Write-AppLog ('应用用量消费器启动失败: ' + $err) 'WARN'
            }
            return
        }
        $script:NetAppConsumer = $c
        $script:NetAppState = 'running'
        $script:NetAppError = ''
        if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
            Write-AppLog '应用用量消费器已启动（KNET 实时会话）'
        }
    } catch {
        $script:NetAppState = 'failed'
        $script:NetAppError = $_.Exception.Message
        if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
            Write-AppLog ('应用用量启动异常: ' + $_.Exception.Message) 'WARN'
        }
    }
}

function Stop-NetAppUsage {
    param([switch]$Flush)
    if ($script:NetAppConsumer) {
        # 停之前最后取一次增量，避免丢掉最后一秒
        try {
            foreach ($r in @($script:NetAppConsumer.GetDelta())) {
                Add-NetAppUsageDelta ([string]$r.Path) ([string]$r.Name) ([double]$r.Recv) ([double]$r.Sent)
            }
            $script:NetAppLost = [long]$script:NetAppConsumer.LostEvents
        } catch { }
        try { $script:NetAppConsumer.Stop() } catch { }
        $script:NetAppConsumer = $null
        if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
            Write-AppLog '应用用量消费器已停止'
        }
    }
    if ($Flush) { [void](Save-NetAppUsageFile) }
    if (-not $script:NetAppEnabled) { $script:NetAppState = 'off' }
    elseif ($script:NetAppPausedByCapture) { $script:NetAppState = 'paused' }
    else { $script:NetAppState = 'idle' }
}

# 采集期间暂停（硬规则）：停会话、落盘，采集结束再恢复。
function Suspend-NetAppUsageForCapture {
    $script:NetAppPausedByCapture = $true
    if ($script:NetAppConsumer) { Stop-NetAppUsage -Flush }
    if ($script:NetAppEnabled) { $script:NetAppState = 'paused' }
    $pageOpen = $false
    try { $pageOpen = $script:NetConsumers.ContainsKey('page') } catch { }
    if ($pageOpen) { Send-NetAppUsage }
}

function Resume-NetAppUsageAfterCapture {
    $script:NetAppPausedByCapture = $false
    if ($script:NetAppEnabled) { $script:NetAppState = 'idle' } else { $script:NetAppState = 'off' }
    $pageOpen = $false
    try { $pageOpen = $script:NetConsumers.ContainsKey('page') } catch { }
    if ($pageOpen) { Send-NetAppUsage }
}

function Set-NetAppUsageEnabled([bool]$On) {
    $script:NetAppEnabled = $On
    if (-not $script:NetAppLoaded) { Initialize-NetAppUsage }
    if (-not $On) {
        Stop-NetAppUsage -Flush
        $script:NetAppState = 'off'
        $script:NetAppError = ''
    } else {
        # 真正启动交给 tick：要同时满足页面打开、非采集、已提权
        $pageOpen = $false
        try { $pageOpen = $script:NetConsumers.ContainsKey('page') } catch { }
        if ($pageOpen -and -not $script:NetAppPausedByCapture) { Start-NetAppUsage }
    }
    $pageOpen2 = $false
    try { $pageOpen2 = $script:NetConsumers.ContainsKey('page') } catch { }
    if ($pageOpen2) { Send-NetAppUsage }
}

# 1 秒一次（由 Invoke-NetTick 节流调用）
function Update-NetAppUsageTick {
    # 2.2.26：应用用量默认开启 + 关软件后继续累计——宿主与后台代理共用本函数。
    # 代理模式（$script:NetAppAgentMode=true）不看页面是否打开，恒以「后台常驻」口径运行。
    if (-not $script:NetAppLoaded) { Initialize-NetAppUsage }
    $now = Get-Date
    if ($script:NetAppLastTick -and ($now - $script:NetAppLastTick).TotalMilliseconds -lt 900) { return }
    $script:NetAppLastTick = $now

    $agentMode = [bool]$script:NetAppAgentMode
    $pageOpen = $false
    try { $pageOpen = $script:NetConsumers.ContainsKey('page') } catch { }

    if (-not $script:NetAppEnabled -and -not $agentMode) {
        if ($script:NetAppConsumer) { Stop-NetAppUsage -Flush }
        $script:NetAppState = 'off'
        if ($pageOpen) { Send-NetAppUsage }
        return
    }
    if ($script:NetAppPausedByCapture -and -not $agentMode) {
        if ($script:NetAppConsumer) { Stop-NetAppUsage -Flush }
        $script:NetAppState = 'paused'
        if ($pageOpen) { Send-NetAppUsage }
        return
    }
    if (-not $pageOpen -and -not $agentMode) {
        if ($script:NetAppConsumer) { Stop-NetAppUsage -Flush }
        if ($script:NetAppState -eq 'running' -or $script:NetAppState -eq 'starting') { $script:NetAppState = 'idle' }
        return
    }
    # 2.2.26：后台代理在跑时，ETW 会话归代理独占（会话名含 PID，两边同时开虽不撞名但会双计）。
    # 此时宿主只读代理落盘的 app-usage.json 并推送给页面，不再自行启动消费器。
    $agentActive = $false
    if (-not $agentMode) {
        try {
            $st = Get-NetAgentStatus
            $agentActive = ([bool]$st.running -and [int]$st.ageSec -ge 0 -and [int]$st.ageSec -le 180)
        } catch { }
    }
    if ($agentActive) {
        if ($script:NetAppConsumer) { Stop-NetAppUsage -Flush }
        $script:NetAppState = 'running'   # 数据由代理采，界面显示正常
        [void](Import-NetAppUsageFile)
        if ($pageOpen) { Send-NetAppUsage }
        return
    }
    if (-not $script:NetAppConsumer) { Start-NetAppUsage }
    if ($script:NetAppConsumer) {
        try {
            foreach ($r in @($script:NetAppConsumer.GetDelta())) {
                Add-NetAppUsageDelta ([string]$r.Path) ([string]$r.Name) ([double]$r.Recv) ([double]$r.Sent)
            }
            $script:NetAppLost = [long]$script:NetAppConsumer.LostEvents
        } catch { }
        # 2.2.30：有增量即落盘——宿主只读代理写的文件，30 秒节流会让界面 30 秒不变。
        # 文件仅几 KB，每次非零增量重写一次，界面即可 1–2 秒更新。
        if ($script:NetAppDirty) { [void](Save-NetAppUsageFile) }
        if ($pageOpen -and -not $agentMode) { Send-NetAppUsage }
    }
}

function Flush-NetAppUsageOnExit {
    Suspend-NetAppUsageForCapture
    Stop-NetAppUsage -Flush
}
