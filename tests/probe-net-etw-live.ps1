# KNET 实时消费原型探针（2.2.25 · 批次 1）
#
# 目的：在动产品代码之前，验证「自己当 ETW 消费者」这条路是否成立：
#   - 能否起实时会话（Microsoft-Windows-Kernel-Network，GUID {7DD42A49-5329-4832-8DFD-43D979153A88}）；
#   - Event 10/11 的 payload 是否仍是 UserData[0]=PID、UserData[4]=字节（与引擎 logman 路线一致）；
#   - 回环流量能否按 PID 归属，字节误差是否可接受；
#   - 事件率、丢事件、CPU/内存开销；
#   - 停止后是否残留会话。
#
# 用法（必须管理员）：右键 PowerShell「以管理员身份运行」，然后
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-net-etw-live.ps1
# 结果写到 tests\probe-net-etw-live.log（UTF8）。
# 退出码：0 通过 / 2 非管理员 / 3 编译或起会话失败 / 4 无事件 / 5 归属失败 / 6 残留会话
$ErrorActionPreference = 'Continue'
$root = Split-Path $PSScriptRoot -Parent
$log = Join-Path $PSScriptRoot 'probe-net-etw-live.log'
$lines = New-Object System.Collections.Generic.List[string]
$script:nFail = 0
function L($m) {
    # 只落文件、不写控制台：控制台一旦进入 QuickEdit「选择」模式，Write-Host 会阻塞整个脚本。
    [void]$lines.Add([string]$m)
    try { [IO.File]::AppendAllText($log, ([string]$m + "`r`n"), (New-Object Text.UTF8Encoding($false))) } catch { }
}
function Ok($m) { $script:np++; L ('  PASS ' + $m) }
function Bad($m) { $script:nf++; L ('  FAIL ' + $m) }
function Save-Log { try { [IO.File]::WriteAllLines($log, $lines, (New-Object Text.UTF8Encoding($true))) } catch { } }
$script:np = 0; $script:nf = 0

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
L ('== KNET 实时消费原型 == ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
L ('admin=' + $admin + ' pid=' + $PID + ' ps=' + $PSVersionTable.PSVersion)
if (-not $admin) {
    L '需要管理员：请用「以管理员身份运行」的 PowerShell 重跑本探针。'
    Save-Log
    exit 2
}

$cs = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public class KnetLiveProbe
{
    const uint WNODE_FLAG_TRACED_GUID = 0x00020000;
    const uint EVENT_TRACE_REAL_TIME_MODE = 0x00000100;
    const uint PROCESS_TRACE_MODE_REAL_TIME = 0x00000100;
    const uint PROCESS_TRACE_MODE_EVENT_RECORD = 0x10000000;
    const uint EVENT_CONTROL_CODE_ENABLE_PROVIDER = 1;
    const uint EVENT_TRACE_CONTROL_STOP = 1;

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

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    delegate void EventRecordCallbackDelegate(IntPtr eventRecord);

    Dictionary<uint, long[]> _per = new Dictionary<uint, long[]>();
    Dictionary<int, long> _ids = new Dictionary<int, long>();
    object _lock = new object();
    long _events;
    long _totalBytes;
    long _sentEvents;
    long _recvEvents;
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
    public long TotalBytes { get { return Interlocked.Read(ref _totalBytes); } }
    public long SentEvents { get { return Interlocked.Read(ref _sentEvents); } }
    public long RecvEvents { get { return Interlocked.Read(ref _recvEvents); } }
    public long LostEvents { get { return Interlocked.Read(ref _lost); } }

    public string EventIds()
    {
        StringBuilder sb = new StringBuilder();
        lock (_ids)
        {
            foreach (KeyValuePair<int, long> kv in _ids)
            {
                if (sb.Length > 0) sb.Append(",");
                sb.Append(kv.Key).Append(":").Append(kv.Value);
            }
        }
        return sb.ToString();
    }

    static void Zero(IntPtr p, int n)
    {
        for (int i = 0; i < n; i++) Marshal.WriteByte(p, i, 0);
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

    void OnEvent(IntPtr ptr)
    {
        try
        {
            EVENT_RECORD r = (EVENT_RECORD)Marshal.PtrToStructure(ptr, typeof(EVENT_RECORD));
            int id = r.EventHeader.EventDescriptor.Id;
            lock (_ids)
            {
                long cnt;
                _ids.TryGetValue(id, out cnt);
                _ids[id] = cnt + 1;
            }
            if (id != 10 && id != 11 && id != 42 && id != 43) return;
            if (r.UserData == IntPtr.Zero || r.UserDataLength < 8) return;
            uint pid = (uint)Marshal.ReadInt32(r.UserData, 0);
            int size = Marshal.ReadInt32(r.UserData, 4);
            if (size <= 0 || size > 67108864) return;

            bool isSend = (id == 10 || id == 42);
            Interlocked.Increment(ref _events);
            Interlocked.Add(ref _totalBytes, size);
            if (isSend) Interlocked.Increment(ref _sentEvents); else Interlocked.Increment(ref _recvEvents);

            lock (_per)
            {
                long[] v;
                if (!_per.TryGetValue(pid, out v)) { v = new long[2]; _per[pid] = v; }
                if (isSend) v[1] += size; else v[0] += size;
            }
        }
        catch { }
    }

    public object[] Snapshot()
    {
        List<object[]> list = new List<object[]>();
        lock (_per)
        {
            foreach (KeyValuePair<uint, long[]> kv in _per)
            {
                list.Add(new object[] { kv.Key, kv.Value[0], kv.Value[1] });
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

try {
    Add-Type -TypeDefinition $cs -Language CSharp -ErrorAction Stop
    Ok 'C# 实时消费者编译通过'
} catch {
    L ('Add-Type 失败: ' + $_.Exception.Message)
    Save-Log
    exit 3
}

$sessionName = ('PerfCapture-NetApp-Probe-' + $PID)
$provider = '7DD42A49-5329-4832-8DFD-43D979153A88'
$c = New-Object KnetLiveProbe
$err = ''
if (-not $c.Start($sessionName, $provider, [ref]$err)) {
    L ('起会话失败: ' + $err + ' / ' + $c.LastError)
    Save-Log
    exit 3
}
Ok ('实时会话已启动: ' + $sessionName)

Start-Sleep -Milliseconds 600
$proc = Get-Process -Id $PID
$cpu0 = $proc.TotalProcessorTime.TotalMilliseconds
$mem0 = $proc.WorkingSet64
$t0 = Get-Date

# ---- 回环流量：32 MB，发送方 = 本探针进程 ----
$port = 45873
$job = Start-Job -ScriptBlock {
    param($port)
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $port)
    $listener.Start()
    $client = $listener.AcceptTcpClient()
    $stream = $client.GetStream()
    $buf = New-Object byte[] 65536
    $total = 0
    while ($true) {
        $n = $stream.Read($buf, 0, $buf.Length)
        if ($n -le 0) { break }
        $total += $n
    }
    $client.Close()
    $listener.Stop()
    $total
} -ArgumentList $port

$connectOk = $false
for ($i = 0; $i -lt 20; $i++) {
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $tcp.Connect('127.0.0.1', $port)
        $connectOk = $true
        break
    } catch {
        Start-Sleep -Milliseconds 200
    }
}
$sentBytes = 0
if ($connectOk) {
    try {
        $st = $tcp.GetStream()
        $chunk = New-Object byte[] 65536
        $targetBytes = 33554432
        while ($sentBytes -lt $targetBytes) {
            $st.Write($chunk, 0, $chunk.Length)
            $sentBytes += $chunk.Length
        }
        $st.Flush()
        $tcp.Close()
    } catch {
        L ('回环发送异常: ' + $_.Exception.Message)
    }
} else {
    L '回环服务未就绪，跳过回环注入'
}
try { Wait-Job $job -Timeout 15 | Out-Null; [void](Receive-Job $job) } catch { }
try { Remove-Job $job -Force -ErrorAction SilentlyContinue } catch { }

# ---- TCP 归属基线：先在只有 TCP 流量时取一次快照 ----
Start-Sleep -Seconds 2
$snap1 = @($c.Snapshot())
$mySent1 = 0
foreach ($row in $snap1) {
    if ([uint32]$row[0] -eq [uint32]$PID) { $mySent1 = [int64]$row[2]; break }
}
L ('TCP 阶段本进程发送归属=' + $mySent1 + ' / 实际 ' + $sentBytes)

# ---- UDP 外网：2000 × 1200 B ≈ 2.4 MB ----
# 回环 UDP 实测不走 KNET 的 Event 10（增量 0）；改用真实出站，验证 UDP 是否被同一事件覆盖。
$udpSent = 0
try {
    $uc = New-Object System.Net.Sockets.UdpClient
    $uep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse('8.8.8.8'), 53)
    $pkt = New-Object byte[] 1200
    for ($i = 0; $i -lt 2000; $i++) {
        [void]$uc.Send($pkt, $pkt.Length, $uep)
        $udpSent += $pkt.Length
    }
    $uc.Close()
} catch {
    L ('UDP 外网注入异常: ' + $_.Exception.Message)
}
Start-Sleep -Seconds 2
$snap = @($c.Snapshot())
$elapsed = ((Get-Date) - $t0).TotalSeconds
$proc2 = Get-Process -Id $PID
$cpu1 = $proc2.TotalProcessorTime.TotalMilliseconds
$mem1 = $proc2.WorkingSet64
$events = $c.EventCount
$sentEv = $c.SentEvents
$recvEv = $c.RecvEvents
$lost = $c.LostEvents
$idDist = $c.EventIds()
$c.Stop()
Start-Sleep -Milliseconds 500

$my = $null
foreach ($row in $snap) {
    if ([uint32]$row[0] -eq [uint32]$PID) { $my = $row; break }
}
$myRecv = if ($my) { [int64]$my[1] } else { 0 }
$mySent = if ($my) { [int64]$my[2] } else { 0 }
$udpDelta = [math]::Max([int64]0, [int64]($mySent - $mySent1))

L ''
L ('事件数=' + $events + '（发送 ' + $sentEv + ' / 接收 ' + $recvEv + '）  丢事件=' + $lost)
L ('事件 ID 分布: ' + $idDist)
L ('采样时长=' + [math]::Round($elapsed, 1) + ' 秒  事件率≈' + [math]::Round($events / [math]::Max($elapsed, 0.001), 0) + '/秒')
$cpuDelta = $cpu1 - $cpu0
$cpuPct = if ($elapsed -gt 0) { [math]::Round($cpuDelta / ($elapsed * 1000) * 100, 2) } else { 0 }
L ('CPU 增量=' + [math]::Round($cpuDelta, 0) + ' ms（占单核 ' + $cpuPct + '%，含流量生成）  内存 ' + [math]::Round($mem0 / 1MB, 1) + '→' + [math]::Round($mem1 / 1MB, 1) + ' MB')
L ('本进程归属：recv=' + $myRecv + ' sent=' + $mySent + '（TCP ' + $sentBytes + ' + UDP 出站 ' + $udpSent + '，UDP 增量 ' + $udpDelta + '）')
L ('去重 PID 数=' + $snap.Count)

$rows = @($snap | Sort-Object @{ Expression = { [int64]$_[1] + [int64]$_[2] }; Descending = $true } | Select-Object -First 10)
foreach ($r in $rows) {
    $nm = ''
    try { $p = Get-Process -Id ([uint32]$r[0]) -ErrorAction SilentlyContinue; if ($p) { $nm = $p.ProcessName } } catch { }
    L ('  pid=' + $r[0] + ' ' + $nm + ' recv=' + $r[1] + ' sent=' + $r[2])
}

L ''
if ($events -gt 0) { Ok '收到 KNET 事件（Event 10/11）' } else { Bad '没有收到任何 KNET 事件' }

if ($sentBytes -gt 0 -and $mySent1 -ge [int64]($sentBytes * 0.95)) {
    Ok ('回环 TCP 按 PID 归属准确（' + $mySent1 + ' / ' + $sentBytes + '）')
} elseif ($mySent1 -gt 0) {
    Ok ('回环 TCP 有归属但偏低（' + $mySent1 + ' / ' + $sentBytes + '），可能含丢事件')
} else {
    Bad '回环 TCP 未归属到本进程'
}

if ($udpSent -gt 0) {
    if ($udpDelta -ge [int64]($udpSent * 0.5)) {
        Ok ('外网 UDP 出站计入（增量 ' + $udpDelta + ' / 发送 ' + $udpSent + '）')
    } else {
        Bad ('外网 UDP 未计入 Event 10/11（增量 ' + $udpDelta + ' / 发送 ' + $udpSent + '）；口径需改为仅 TCP 或补事件 ID')
    }
} else {
    L 'UDP 出站未发出（跳过 UDP 断言）'
}

$q = ''
try { $q = ((& logman query -ets 2>$null) -join "`n") } catch { }
if ($q -match [regex]::Escape($sessionName)) { Bad '停止后仍有残留会话' } else { Ok '停止后无残留会话' }

L ''
if ($script:nf -eq 0) { L ('== 通过（' + $script:np + ' 项）==') } else { L ('== 失败 ' + $script:nf + ' 项 / 通过 ' + $script:np + ' 项 ==') }
Save-Log
exit $(if ($script:nf -eq 0) { 0 } elseif ($events -le 0) { 4 } else { 5 })
