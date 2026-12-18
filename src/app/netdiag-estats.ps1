# 连接级 TCP 深度诊断（2.2.36 · P3 · 需管理员）
#
# 原理：IP Helper 的 TCP 扩展统计（EStats）。对每条已建立的 TCP 连接：
#   SetPerTcpConnectionEStats(enable) → 每秒 GetPerTcpConnectionEStats 读 ROD → 停止时 disable。
# 覆盖四类：Data（自启用起的收发字节）、SndCong（cwnd / ssthresh）、Path（RTT / 重复 ACK / 重排）、
#          Rec（接收窗口 rwnd / 零窗口）。
#
# 纪律：
#   - EStats 计数从"启用该连接"开始，界面上必须标「自启用起」，不能当连接生命周期总量；
#   - 地址/端口只在内存与界面出现：不写日志、不进报告、不落盘、不上传；
#   - 停止/页面离开/卡片折叠/退出都走同一套 disable，避免残留；进程崩溃时 EStats 随连接关闭消失；
#   - 非管理员直接回报 notElevated，不做假开关。
#
# 实测坑（2.2.36 探针抓出，别再踩）：
#   1. GetPerTcpConnectionEStats 对【未启用】的类型也返回 0，ROD 缓冲是未初始化内存
#      （实测 cwnd=7536741 / rwnd=3396297264 / bytesIn=8804683088384 全是垃圾）。
#      所以**不能拿返回码判断有效性**，必须按"该类 Enable 返回 0"的位掩码只读已启用类型。
#   2. disable 之后内核会释放统计结构，继续 Get 返回 0 但内容是垃圾 → 停止后绝不再读该行，
#      Stop 一律清空 Enabled（本模块即按此实现）。

$script:NetDiagEStats = @{
    Active    = $false
    State     = 'off'          # off|starting|active|fail
    ErrorCode = ''
    Since     = ''
    Flows     = @()            # 仅内存
    Enabled   = @{}            # key -> @{ v4; row; meta }
    LastSend  = $null
}

if (-not ('PcNetDiagEStats' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class PcNetDiagEStats
{
    [StructLayout(LayoutKind.Sequential)]
    public struct MIB_TCPROW
    {
        public uint dwState;
        public uint dwLocalAddr;
        public uint dwLocalPort;
        public uint dwRemoteAddr;
        public uint dwRemotePort;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct MIB_TCP6ROW
    {
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 16)] public byte[] ucLocalAddr;
        public uint dwLocalScopeId;
        public uint dwLocalPort;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 16)] public byte[] ucRemoteAddr;
        public uint dwRemoteScopeId;
        public uint dwRemotePort;
        public uint dwState;
    }

    // RW 结构只有一个 BOOLEAN；EnableCollection=1 开、0 关
    [StructLayout(LayoutKind.Sequential)]
    public struct RW_V0 { public byte EnableCollection; }

    // 结构体字段严格按 tcpestats.h（v0）排列；SIZE_T 用 UIntPtr 兼容 x86/x64
    [StructLayout(LayoutKind.Sequential)]
    public struct DATA_ROD
    {
        public ulong DataBytesOut; public ulong DataSegsOut;
        public ulong DataBytesIn; public ulong DataSegsIn;
        public ulong SegsOut; public ulong SegsIn;
        public uint SoftErrors; public uint SoftErrorReason;
        public uint SndUna; public uint SndNxt; public uint SndMax;
        public ulong ThruBytesAcked; public uint RcvNxt; public ulong ThruBytesReceived;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct SND_ROD
    {
        public uint SndLimTransRwin; public uint SndLimTimeRwin; public UIntPtr SndLimBytesRwin;
        public uint SndLimTransCwnd; public uint SndLimTimeCwnd; public UIntPtr SndLimBytesCwnd;
        public uint SndLimTransSnd; public uint SndLimTimeSnd; public UIntPtr SndLimBytesSnd;
        public uint SlowStart; public uint CongAvoid; public uint OtherReductions;
        public uint CurCwnd; public uint MaxSsCwnd; public uint MaxCaCwnd;
        public uint CurSsthresh; public uint MaxSsthresh; public uint MinSsthresh;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct PATH_ROD
    {
        public uint FastRetran; public uint Timeouts; public uint SubsequentTimeouts; public uint CurTimeoutCount;
        public uint AbruptTimeouts; public uint PktsRetrans; public uint BytesRetrans; public uint DupAcksIn;
        public uint SacksRcvd; public uint SackBlocksRcvd; public uint CongSignals; public uint PreCongSumCwnd;
        public uint PreCongSumRtt; public uint PostCongSumRtt; public uint PostCongCountRtt; public uint EcnSignals;
        public uint EceRcvd; public uint SendStall; public uint QuenchRcvd; public uint RetranThresh;
        public uint SndDupAckEpisodes; public uint SumBytesReordered; public uint NonRecovDa; public uint NonRecovDaEpisodes;
        public uint AckAfterFr; public uint DsackDups; public uint SampleRtt; public uint SmoothedRtt;
        public uint RttVar; public uint MaxRtt; public uint MinRtt; public uint SumRtt; public uint CountRtt;
        public uint CurRto; public uint MaxRto; public uint MinRto; public uint CurMss; public uint MaxMss;
        public uint MinMss; public uint SpuriousRtoDetections;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct REC_ROD
    {
        public uint CurRwinSent; public uint MaxRwinSent; public uint MinRwinSent; public uint LimRwin;
        public uint DupAckEpisodes; public uint DupAcksOut; public uint CeRcvd; public uint EcnSent;
        public uint EcnNoncesRcvd; public uint CurReasmQueue; public uint MaxReasmQueue;
        public UIntPtr CurAppRQueue; public UIntPtr MaxAppRQueue; public byte WinScaleSent;
    }

    public const int TcpConnectionEstatsData = 1;
    public const int TcpConnectionEstatsSndCong = 2;
    public const int TcpConnectionEstatsPath = 3;
    public const int TcpConnectionEstatsRec = 5;

    // 位掩码：只读「Enable 成功过」的类型，未启用的类型 ROD 是垃圾内存（见文件头实测坑）
    public const int MaskData = 1;
    public const int MaskSnd = 2;
    public const int MaskPath = 4;
    public const int MaskRec = 8;
    public const uint ErrNotEnabled = 255;

    // 注意：现代 SDK 的签名带 RwVersion / RosVersion / RodVersion（必须传 0）。
    // 漏掉版本参数会导致栈错位，函数返回 ERROR_NOT_SUPPORTED(50) / ERROR_INVALID_USER_BUFFER(1784)。
    [DllImport("iphlpapi.dll")]
    public static extern uint SetPerTcpConnectionEStats(ref MIB_TCPROW Row, int EstatsType, ref RW_V0 Rw, uint RwVersion, uint RwSize, uint Offset);
    [DllImport("iphlpapi.dll")]
    public static extern uint GetPerTcpConnectionEStats(ref MIB_TCPROW Row, int EstatsType,
        IntPtr Rw, uint RwVersion, uint RwSize, IntPtr Ros, uint RosVersion, uint RosSize, ref DATA_ROD Rod, uint RodVersion, uint RodSize);
    [DllImport("iphlpapi.dll")]
    public static extern uint GetPerTcpConnectionEStats(ref MIB_TCPROW Row, int EstatsType,
        IntPtr Rw, uint RwVersion, uint RwSize, IntPtr Ros, uint RosVersion, uint RosSize, ref SND_ROD Rod, uint RodVersion, uint RodSize);
    [DllImport("iphlpapi.dll")]
    public static extern uint GetPerTcpConnectionEStats(ref MIB_TCPROW Row, int EstatsType,
        IntPtr Rw, uint RwVersion, uint RwSize, IntPtr Ros, uint RosVersion, uint RosSize, ref PATH_ROD Rod, uint RodVersion, uint RodSize);
    [DllImport("iphlpapi.dll")]
    public static extern uint GetPerTcpConnectionEStats(ref MIB_TCPROW Row, int EstatsType,
        IntPtr Rw, uint RwVersion, uint RwSize, IntPtr Ros, uint RosVersion, uint RosSize, ref REC_ROD Rod, uint RodVersion, uint RodSize);

    [DllImport("iphlpapi.dll")]
    public static extern uint SetPerTcp6ConnectionEStats(ref MIB_TCP6ROW Row, int EstatsType, ref RW_V0 Rw, uint RwVersion, uint RwSize, uint Offset);
    [DllImport("iphlpapi.dll")]
    public static extern uint GetPerTcp6ConnectionEStats(ref MIB_TCP6ROW Row, int EstatsType,
        IntPtr Rw, uint RwVersion, uint RwSize, IntPtr Ros, uint RosVersion, uint RosSize, ref DATA_ROD Rod, uint RodVersion, uint RodSize);
    [DllImport("iphlpapi.dll")]
    public static extern uint GetPerTcp6ConnectionEStats(ref MIB_TCP6ROW Row, int EstatsType,
        IntPtr Rw, uint RwVersion, uint RwSize, IntPtr Ros, uint RosVersion, uint RosSize, ref SND_ROD Rod, uint RodVersion, uint RodSize);
    [DllImport("iphlpapi.dll")]
    public static extern uint GetPerTcp6ConnectionEStats(ref MIB_TCP6ROW Row, int EstatsType,
        IntPtr Rw, uint RwVersion, uint RwSize, IntPtr Ros, uint RosVersion, uint RosSize, ref PATH_ROD Rod, uint RodVersion, uint RodSize);
    [DllImport("iphlpapi.dll")]
    public static extern uint GetPerTcp6ConnectionEStats(ref MIB_TCP6ROW Row, int EstatsType,
        IntPtr Rw, uint RwVersion, uint RwSize, IntPtr Ros, uint RosVersion, uint RosSize, ref REC_ROD Rod, uint RodVersion, uint RodSize);

    public static uint EnableV4(MIB_TCPROW row, int type, bool enable)
    {
        RW_V0 rw = new RW_V0();
        rw.EnableCollection = (byte)(enable ? 1 : 0);
        return SetPerTcpConnectionEStats(ref row, type, ref rw, 0, 1, 0);
    }
    public static uint EnableV6(MIB_TCP6ROW row, int type, bool enable)
    {
        RW_V0 rw = new RW_V0();
        rw.EnableCollection = (byte)(enable ? 1 : 0);
        return SetPerTcp6ConnectionEStats(ref row, type, ref rw, 0, 1, 0);
    }

    public class Flow
    {
        public int Mask;
        public uint ErrData, ErrSnd, ErrPath, ErrRec;   // 255 = 该类未启用（没读，值不可信）
        public ulong BytesIn, BytesOut;
        public uint Cwnd, Ssthresh, Rwin, DupAck, Reorder;
        public bool ZeroWin;
        public double RttMs;
    }

    public static uint ReadV4(MIB_TCPROW row, int mask, out Flow f)
    {
        f = new Flow();
        f.Mask = mask;
        f.ErrData = ErrNotEnabled; f.ErrSnd = ErrNotEnabled; f.ErrPath = ErrNotEnabled; f.ErrRec = ErrNotEnabled;
        if ((mask & MaskData) != 0)
        {
            DATA_ROD d = new DATA_ROD();
            f.ErrData = GetPerTcpConnectionEStats(ref row, TcpConnectionEstatsData, IntPtr.Zero, 0, 0, IntPtr.Zero, 0, 0, ref d, 0, (uint)Marshal.SizeOf(typeof(DATA_ROD)));
            if (f.ErrData == 0) { f.BytesIn = d.DataBytesIn; f.BytesOut = d.DataBytesOut; }
        }
        if ((mask & MaskSnd) != 0)
        {
            SND_ROD s = new SND_ROD();
            f.ErrSnd = GetPerTcpConnectionEStats(ref row, TcpConnectionEstatsSndCong, IntPtr.Zero, 0, 0, IntPtr.Zero, 0, 0, ref s, 0, (uint)Marshal.SizeOf(typeof(SND_ROD)));
            if (f.ErrSnd == 0) { f.Cwnd = s.CurCwnd; f.Ssthresh = s.CurSsthresh; }
        }
        if ((mask & MaskPath) != 0)
        {
            PATH_ROD p = new PATH_ROD();
            f.ErrPath = GetPerTcpConnectionEStats(ref row, TcpConnectionEstatsPath, IntPtr.Zero, 0, 0, IntPtr.Zero, 0, 0, ref p, 0, (uint)Marshal.SizeOf(typeof(PATH_ROD)));
            if (f.ErrPath == 0) { f.RttMs = p.SmoothedRtt / 1000.0; f.DupAck = p.DupAcksIn; f.Reorder = p.SumBytesReordered; }
        }
        if ((mask & MaskRec) != 0)
        {
            REC_ROD r = new REC_ROD();
            f.ErrRec = GetPerTcpConnectionEStats(ref row, TcpConnectionEstatsRec, IntPtr.Zero, 0, 0, IntPtr.Zero, 0, 0, ref r, 0, (uint)Marshal.SizeOf(typeof(REC_ROD)));
            if (f.ErrRec == 0) { f.Rwin = r.CurRwinSent; f.ZeroWin = (r.CurRwinSent == 0); f.DupAck = f.DupAck + r.DupAcksOut; }
        }
        return f.ErrData;
    }

    public static uint ReadV6(MIB_TCP6ROW row, int mask, out Flow f)
    {
        f = new Flow();
        f.Mask = mask;
        f.ErrData = ErrNotEnabled; f.ErrSnd = ErrNotEnabled; f.ErrPath = ErrNotEnabled; f.ErrRec = ErrNotEnabled;
        if ((mask & MaskData) != 0)
        {
            DATA_ROD d = new DATA_ROD();
            f.ErrData = GetPerTcp6ConnectionEStats(ref row, TcpConnectionEstatsData, IntPtr.Zero, 0, 0, IntPtr.Zero, 0, 0, ref d, 0, (uint)Marshal.SizeOf(typeof(DATA_ROD)));
            if (f.ErrData == 0) { f.BytesIn = d.DataBytesIn; f.BytesOut = d.DataBytesOut; }
        }
        if ((mask & MaskSnd) != 0)
        {
            SND_ROD s = new SND_ROD();
            f.ErrSnd = GetPerTcp6ConnectionEStats(ref row, TcpConnectionEstatsSndCong, IntPtr.Zero, 0, 0, IntPtr.Zero, 0, 0, ref s, 0, (uint)Marshal.SizeOf(typeof(SND_ROD)));
            if (f.ErrSnd == 0) { f.Cwnd = s.CurCwnd; f.Ssthresh = s.CurSsthresh; }
        }
        if ((mask & MaskPath) != 0)
        {
            PATH_ROD p = new PATH_ROD();
            f.ErrPath = GetPerTcp6ConnectionEStats(ref row, TcpConnectionEstatsPath, IntPtr.Zero, 0, 0, IntPtr.Zero, 0, 0, ref p, 0, (uint)Marshal.SizeOf(typeof(PATH_ROD)));
            if (f.ErrPath == 0) { f.RttMs = p.SmoothedRtt / 1000.0; f.DupAck = p.DupAcksIn; f.Reorder = p.SumBytesReordered; }
        }
        if ((mask & MaskRec) != 0)
        {
            REC_ROD r = new REC_ROD();
            f.ErrRec = GetPerTcp6ConnectionEStats(ref row, TcpConnectionEstatsRec, IntPtr.Zero, 0, 0, IntPtr.Zero, 0, 0, ref r, 0, (uint)Marshal.SizeOf(typeof(REC_ROD)));
            if (f.ErrRec == 0) { f.Rwin = r.CurRwinSent; f.ZeroWin = (r.CurRwinSent == 0); f.DupAck = f.DupAck + r.DupAcksOut; }
        }
        return f.ErrData;
    }
}
'@ -ErrorAction Stop
}

function Test-NetDiagEStatsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $p = New-Object Security.Principal.WindowsPrincipal($id)
        return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function ConvertTo-NetDiagNetPort([int]$Port) {
    # MIB 行里的端口是网络字节序（大端），这里做 16 位字节交换
    return [uint32](((($Port -band 0xFF) -shl 8) -bor (($Port -shr 8) -band 0xFF)))
}

function New-NetDiagEStatsRow($Conn) {
    if (-not $Conn) { return $null }
    try {
        $la = [string]$Conn.LocalAddress
        $ra = [string]$Conn.RemoteAddress
        $ipL = $null; $ipR = $null
        if (-not [Net.IPAddress]::TryParse($la, [ref]$ipL)) { return $null }
        if (-not [Net.IPAddress]::TryParse($ra, [ref]$ipR)) { return $null }
        $lp = ConvertTo-NetDiagNetPort ([int]$Conn.LocalPort)
        $rp = ConvertTo-NetDiagNetPort ([int]$Conn.RemotePort)
        if ($ipL.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork) {
            if ($ipR.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { return $null }
            $row = New-Object PcNetDiagEStats+MIB_TCPROW
            $row.dwState = 5   # MIB_TCP_STATE_ESTAB
            $row.dwLocalAddr = [BitConverter]::ToUInt32($ipL.GetAddressBytes(), 0)
            $row.dwLocalPort = $lp
            $row.dwRemoteAddr = [BitConverter]::ToUInt32($ipR.GetAddressBytes(), 0)
            $row.dwRemotePort = $rp
            return @{ v4 = $true; row = $row }
        }
        if ($ipL.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetworkV6) {
            if ($ipR.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetworkV6) { return $null }
            $row = New-Object PcNetDiagEStats+MIB_TCP6ROW
            $row.ucLocalAddr = $ipL.GetAddressBytes()
            $row.dwLocalScopeId = [uint32]$ipL.ScopeId
            $row.dwLocalPort = $lp
            $row.ucRemoteAddr = $ipR.GetAddressBytes()
            $row.dwRemoteScopeId = [uint32]$ipR.ScopeId
            $row.dwRemotePort = $rp
            $row.dwState = 5
            return @{ v4 = $false; row = $row }
        }
    } catch { }
    return $null
}

# Top N：先用「应用用量」今日排行选应用（2.2.26 已有按应用字节），再取其连接；
# 应用用量关闭/为空时退回「连接数最多的进程」，始终不超过 10 个 PID / 20 条连接。
function Get-NetDiagEStatsTopPids {
    $pids = New-Object System.Collections.Generic.List[int]
    try {
        if (Get-Command Get-NetAppUsageRanges -ErrorAction SilentlyContinue) {
            $ranges = Get-NetAppUsageRanges
            $top = @($ranges['today'].top)
            if ($top.Count -gt 0) {
                $paths = @{}; $names = @{}
                foreach ($t in $top) {
                    if ($t.path) { $paths[([string]$t.path).ToLowerInvariant()] = $true }
                    if ($t.name) { $names[([string]$t.name).ToLowerInvariant()] = $true }
                }
                foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
                    $pp = ''
                    try { $pp = [string]$p.Path } catch { }
                    if ($pp -and $paths.ContainsKey($pp.ToLowerInvariant())) { $pids.Add([int]$p.Id) }
                    elseif ($names.ContainsKey(([string]$p.ProcessName).ToLowerInvariant())) { $pids.Add([int]$p.Id) }
                    if ($pids.Count -ge 10) { break }
                }
            }
        }
    } catch { }
    if ($pids.Count -eq 0) {
        try {
            foreach ($g in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue |
                    Group-Object OwningProcess | Sort-Object Count -Descending | Select-Object -First 10)) {
                $v = 0
                if ([int]::TryParse([string]$g.Name, [ref]$v) -and $v -gt 0) { $pids.Add($v) }
            }
        } catch { }
    }
    return @($pids | Select-Object -Unique)
}

function Send-NetDiagEStatsMsg {
    if (-not (Get-Command Send-ToUi -ErrorAction SilentlyContinue)) { return }
    try {
        Send-ToUi @{
            type      = 'netDiagEStats'
            active    = [bool]$script:NetDiagEStats.Active
            state     = [string]$script:NetDiagEStats.State
            errorCode = [string]$script:NetDiagEStats.ErrorCode
            since     = [string]$script:NetDiagEStats.Since
            flows     = @($script:NetDiagEStats.Flows)
        }
    } catch { }
}

function Start-NetDiagEStats {
    $st = $script:NetDiagEStats
    if ($st.Active) { Stop-NetDiagEStats }
    $st.State = 'starting'; $st.ErrorCode = ''; $st.Flows = @()
    Send-NetDiagEStatsMsg
    if (-not (Test-NetDiagEStatsAdmin)) {
        $st.State = 'fail'; $st.ErrorCode = 'notElevated'
        Send-NetDiagEStatsMsg
        return
    }
    $pids = @(Get-NetDiagEStatsTopPids)
    if ($pids.Count -eq 0) {
        $st.State = 'fail'; $st.ErrorCode = 'noConnections'
        Send-NetDiagEStatsMsg
        return
    }
    $conns = @()
    try {
        $conns = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue |
            Where-Object { $pids -contains [int]$_.OwningProcess } | Select-Object -First 20)
    } catch { }
    $enabled = @{}
    # 类型 + 位掩码（只有 Enable 返回 0 的类才置位，读取时按掩码跳过未启用类型）
    $types = @(
        @{ t = [PcNetDiagEStats]::TcpConnectionEstatsData; m = [PcNetDiagEStats]::MaskData },
        @{ t = [PcNetDiagEStats]::TcpConnectionEstatsSndCong; m = [PcNetDiagEStats]::MaskSnd },
        @{ t = [PcNetDiagEStats]::TcpConnectionEstatsPath; m = [PcNetDiagEStats]::MaskPath },
        @{ t = [PcNetDiagEStats]::TcpConnectionEstatsRec; m = [PcNetDiagEStats]::MaskRec }
    )
    foreach ($c in $conns) {
        $key = (([string]$c.OwningProcess) + '|' + [string]$c.LocalAddress + ':' + [string]$c.LocalPort + '|' + [string]$c.RemoteAddress + ':' + [string]$c.RemotePort)
        if ($enabled.ContainsKey($key)) { continue }
        $r = New-NetDiagEStatsRow $c
        if (-not $r) { continue }
        $mask = 0
        foreach ($tt in $types) {
            try {
                $rc = 0
                if ($r.v4) { $rc = [PcNetDiagEStats]::EnableV4($r.row, $tt.t, $true) }
                else { $rc = [PcNetDiagEStats]::EnableV6($r.row, $tt.t, $true) }
                if ($rc -eq 0) { $mask = $mask -bor $tt.m }
            } catch { }
        }
        if ($mask -ne 0) {
            $pname = ''
            try { $pname = [string](Get-Process -Id ([int]$c.OwningProcess) -ErrorAction SilentlyContinue).ProcessName } catch { }
            $enabled[$key] = @{
                v4 = $r.v4; row = $r.row; mask = $mask
                meta = @{ pid = [int]$c.OwningProcess; name = $pname
                    local = ([string]$c.LocalAddress + ':' + [string]$c.LocalPort)
                    remote = ([string]$c.RemoteAddress + ':' + [string]$c.RemotePort) }
            }
        }
        if ($enabled.Count -ge 20) { break }
    }
    if ($enabled.Count -eq 0) {
        $st.State = 'fail'; $st.ErrorCode = 'enableFailed'
        Send-NetDiagEStatsMsg
        return
    }
    $st.Enabled = $enabled
    $st.Active = $true
    $st.State = 'active'
    $st.Since = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $st.Flows = @()
    Send-NetDiagEStatsMsg
    if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) {
        Write-AppLog ('深度诊断已开启：' + $enabled.Count + ' 条连接（仅内存，不落盘）')
    }
}

function Stop-NetDiagEStats {
    param([switch]$Silent)
    $st = $script:NetDiagEStats
    $types = @(
        [PcNetDiagEStats]::TcpConnectionEstatsData,
        [PcNetDiagEStats]::TcpConnectionEstatsSndCong,
        [PcNetDiagEStats]::TcpConnectionEstatsPath,
        [PcNetDiagEStats]::TcpConnectionEstatsRec
    )
    foreach ($k in @($st.Enabled.Keys)) {
        try {
            $e = $st.Enabled[$k]
            foreach ($t in $types) {
                if ($e.v4) { [void][PcNetDiagEStats]::EnableV4($e.row, $t, $false) }
                else { [void][PcNetDiagEStats]::EnableV6($e.row, $t, $false) }
            }
        } catch { }
    }
    $was = $st.Active
    $st.Enabled = @{}
    $st.Active = $false
    $st.State = 'off'
    $st.ErrorCode = ''
    $st.Since = ''
    $st.Flows = @()
    if ($was -and -not $Silent) {
        Send-NetDiagEStatsMsg
        if (Get-Command Write-AppLog -ErrorAction SilentlyContinue) { Write-AppLog '深度诊断已关闭，EStats 已逐连接禁用' }
    }
}

# 1 Hz 由 Invoke-NetTick 调用：读所有仍存活的连接，组装内存 flows 并推 UI
function Update-NetDiagEStats {
    $st = $script:NetDiagEStats
    if (-not $st.Active) { return }
    $flows = New-Object System.Collections.Generic.List[object]
    $dead = @()
    $mData = [PcNetDiagEStats]::MaskData; $mSnd = [PcNetDiagEStats]::MaskSnd
    $mPath = [PcNetDiagEStats]::MaskPath; $mRec = [PcNetDiagEStats]::MaskRec
    foreach ($k in @($st.Enabled.Keys)) {
        $e = $st.Enabled[$k]
        try {
            $f = $null
            $mask = [int]$e.mask
            if ($e.v4) { [void][PcNetDiagEStats]::ReadV4($e.row, $mask, [ref]$f) }
            else { [void][PcNetDiagEStats]::ReadV6($e.row, $mask, [ref]$f) }
            # 只统计「已启用且读取成功」的类；未启用的类 err=255，绝不取值（ROD 是垃圾内存）
            $errLive = 0; $liveCount = 0
            if (($mask -band $mData) -ne 0) { $liveCount++; if ($f.ErrData -ne 0) { $errLive++ } }
            if (($mask -band $mSnd) -ne 0) { $liveCount++; if ($f.ErrSnd -ne 0) { $errLive++ } }
            if (($mask -band $mPath) -ne 0) { $liveCount++; if ($f.ErrPath -ne 0) { $errLive++ } }
            if (($mask -band $mRec) -ne 0) { $liveCount++; if ($f.ErrRec -ne 0) { $errLive++ } }
            if (-not $f -or $liveCount -eq 0 -or $errLive -eq $liveCount) {
                $dead += $k
                continue
            }
            $flows.Add(@{
                pid       = [int]$e.meta.pid
                name      = [string]$e.meta.name
                local     = [string]$e.meta.local
                remote    = [string]$e.meta.remote
                cwnd      = $(if (($mask -band $mSnd) -ne 0 -and $f.ErrSnd -eq 0) { [long]$f.Cwnd } else { $null })
                ssthresh  = $(if (($mask -band $mSnd) -ne 0 -and $f.ErrSnd -eq 0) { [long]$f.Ssthresh } else { $null })
                rwnd      = $(if (($mask -band $mRec) -ne 0 -and $f.ErrRec -eq 0) { [long]$f.Rwin } else { $null })
                zeroWin   = $(if (($mask -band $mRec) -ne 0 -and $f.ErrRec -eq 0) { [bool]$f.ZeroWin } else { $null })
                rtt       = $(if (($mask -band $mPath) -ne 0 -and $f.ErrPath -eq 0) { [math]::Round([double]$f.RttMs, 2) } else { $null })
                dupAck    = $(if (($mask -band $mPath) -ne 0 -and $f.ErrPath -eq 0) { [long]$f.DupAck } else { $null })
                reorder   = $(if (($mask -band $mPath) -ne 0 -and $f.ErrPath -eq 0) { [long]$f.Reorder } else { $null })
                bytesIn   = $(if (($mask -band $mData) -ne 0 -and $f.ErrData -eq 0) { [long]$f.BytesIn } else { $null })
                bytesOut  = $(if (($mask -band $mData) -ne 0 -and $f.ErrData -eq 0) { [long]$f.BytesOut } else { $null })
            })
        } catch { $dead += $k }
    }
    foreach ($k in $dead) {
        try {
            $e = $st.Enabled[$k]
            $types = @([PcNetDiagEStats]::TcpConnectionEstatsData, [PcNetDiagEStats]::TcpConnectionEstatsSndCong,
                [PcNetDiagEStats]::TcpConnectionEstatsPath, [PcNetDiagEStats]::TcpConnectionEstatsRec)
            foreach ($t in $types) {
                if ($e.v4) { [void][PcNetDiagEStats]::EnableV4($e.row, $t, $false) }
                else { [void][PcNetDiagEStats]::EnableV6($e.row, $t, $false) }
            }
        } catch { }
        [void]$st.Enabled.Remove($k)
    }
    $st.Flows = @($flows.ToArray())
    if ($st.Enabled.Count -eq 0) {
        $st.Active = $false; $st.State = 'off'; $st.Flows = @()
    }
    Send-NetDiagEStatsMsg
}

function Invoke-NetDiagEStatsCommand($Msg) {
    if ([string]$Msg.action -eq 'stop') { Stop-NetDiagEStats; return }
    Start-NetDiagEStats
}
