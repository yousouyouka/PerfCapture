# 更新选源探针（B1 · 2.2.41）：两级实测 / 200-on-Range / 全慢源兜底 / 取样零落盘 / 取样取消 / meta 续传身份 / 启动清理。
# 直接驱动 70-Updates.ps1 里的 $script:UpdateDownloadScript（唯一实现，不复制粘贴），mock 服务是本地 HTTPS。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probe-update-source-select.ps1

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$root = Split-Path $PSScriptRoot -Parent
$fail = 0
function Ok([string]$m) { Write-Host "  ✅ $m" -ForegroundColor Green }
function Bad([string]$m) { Write-Host "  ❌ $m" -ForegroundColor Red; $script:fail++ }
function Assert([bool]$cond, [string]$ok, [string]$bad) { if ($cond) { Ok $ok } else { Bad $bad } }

Write-Host "== 更新选源探针（B1：两级实测 / 零落盘 / 取消 / 续传身份 / 启动清理）==" -ForegroundColor Cyan

$work = Join-Path $env:TEMP ('PerfCapture-SEL-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null

# ---------- 1. 从宿主源码里取出下载脚本 ----------
$src = [IO.File]::ReadAllText((Join-Path $root 'src\app\70-Updates.ps1'))
$i = $src.IndexOf("`$script:UpdateDownloadScript = @'")
Assert ($i -ge 0) '找到 UpdateDownloadScript 定义' '源码里找不到 UpdateDownloadScript'
$s0 = $src.IndexOf("`n", $i) + 1
$e0 = $src.IndexOf("`n'@", $s0)
$body = $src.Substring($s0, $e0 - $s0)
$runner = [scriptblock]::Create($body)
$proxyHelper = [IO.File]::ReadAllText((Join-Path $root 'src\app\06-NetProxy.ps1'))

# 探针专用：自签证书（mock 走 HTTPS；生产不注入）
try {
    Add-Type -TypeDefinition @'
using System;
using System.Net;
using System.Net.Http;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Threading;
using System.Collections.Generic;

public static class ProbeSelTls {
    public static bool Accept(object s, X509Certificate c, X509Chain ch, SslPolicyErrors e) { return true; }
    public static bool AcceptHttp(HttpRequestMessage req, X509Certificate2 cert, X509Chain chain, SslPolicyErrors errors) { return true; }
}

// 强制型代理：IsBypassed 恒为 false，模拟"系统代理把本机地址也接管"的场景（探针用）
public class SelForcedProxy : IWebProxy {
    public Uri Address { get; set; }
    public ICredentials Credentials { get; set; }
    public Uri GetProxy(Uri destination) { return Address; }
    public bool IsBypassed(Uri host) { return false; }
}

// 本地 HTTPS mock：每个连接独立线程处理，支持首字节延迟 / 限速 / 忽略 Range / 下载阶段 404。
public class ProbeSrc {
    public readonly byte[] Payload;
    readonly X509Certificate2 _cert;
    TcpListener _listener;
    Thread _loop;
    public int Port;
    public volatile bool Stop;
    public volatile int HeaderDelayMs;
    public volatile int RateBps;
    public volatile int DownloadRateBps;   // >0：只在主下载阶段生效的限速（探测/取样仍用 RateBps）
    public volatile bool IgnoreRange;
    public volatile bool FailDownload;
    public volatile bool NotFound;
    public volatile bool WrongContentRange; // 206 的 Content-Range 起点故意写成 0（测续传连续性校验）
    public volatile int CloseAfter;          // >0：下载连接只发这么多字节就断开（测接力续传）
    public int Hits;
    public int ProbeHits;
    public int SampleHits;
    public int DownloadHits;
    public int PartialHits;
    public int SampleBytesSent;
    public string LastRange = "";

    public ProbeSrc(byte[] payload, byte[] pfx, string pass) {
        Payload = payload;
        _cert = LoadCert(pfx, pass);
    }
    // .NET Framework（PS 5.1）与 .NET 现代版（pwsh 7）都能编译：用反射避开已过时的构造函数告警。
    static X509Certificate2 LoadCert(byte[] pfx, string pass) {
        try {
            Type loader = Type.GetType("System.Security.Cryptography.X509Certificates.X509CertificateLoader, System.Security.Cryptography");
            if (loader != null) {
                System.Reflection.MethodInfo m = loader.GetMethod("LoadPkcs12", new Type[] { typeof(byte[]), typeof(string), typeof(X509KeyStorageFlags) });
                if (m != null) return (X509Certificate2)m.Invoke(null, new object[] { pfx, pass, X509KeyStorageFlags.DefaultKeySet });
            }
        } catch { }
        System.Reflection.ConstructorInfo ci = typeof(X509Certificate2).GetConstructor(new Type[] { typeof(byte[]), typeof(string) });
        return (X509Certificate2)ci.Invoke(new object[] { pfx, pass });
    }
    public void Start() {
        _listener = new TcpListener(System.Net.IPAddress.Loopback, 0);
        _listener.Start();
        Port = ((System.Net.IPEndPoint)_listener.LocalEndpoint).Port;
        _loop = new Thread(AcceptLoop);
        _loop.IsBackground = true;
        _loop.Start();
    }
    void AcceptLoop() {
        while (!Stop) {
            try {
                if (!_listener.Pending()) { Thread.Sleep(10); continue; }
                TcpClient c = _listener.AcceptTcpClient();
                ThreadPool.QueueUserWorkItem(delegate(object o) { Handle((TcpClient)o); }, c);
            } catch { if (Stop) break; }
        }
        try { _listener.Stop(); } catch { }
    }
    void Handle(TcpClient client) {
        try {
            using (client) {
                client.ReceiveTimeout = 8000;
                client.SendTimeout = 8000;
                SslStream ssl = new SslStream(client.GetStream(), false);
                ssl.AuthenticateAsServer(_cert, false, SslProtocols.Tls12, false);
                StringBuilder sb = new StringBuilder();
                byte[] one = new byte[1];
                while (sb.Length < 16384) {
                    int n = ssl.Read(one, 0, 1);
                    if (n <= 0) break;
                    sb.Append((char)one[0]);
                    if (sb.Length >= 4 && sb.ToString(sb.Length - 4, 4) == "\r\n\r\n") break;
                }
                string text = sb.ToString();
                string range = "";
                string[] lines = text.Split(new string[] { "\r\n" }, StringSplitOptions.None);
                foreach (string line in lines) {
                    int k = line.IndexOf(':');
                    if (k > 0 && line.Substring(0, k).Trim().ToLowerInvariant() == "range") range = line.Substring(k + 1).Trim();
                }
                Interlocked.Increment(ref Hits);
                LastRange = range;
                int start = 0;
                int end = Payload.Length - 1;
                bool hasRange = range.StartsWith("bytes=");
                if (hasRange) {
                    string[] parts = range.Substring(6).Split('-');
                    int p0;
                    if (parts.Length > 0 && int.TryParse(parts[0], out p0)) start = p0;
                    if (parts.Length > 1 && parts[1].Length > 0) {
                        int p1;
                        if (int.TryParse(parts[1], out p1)) end = Math.Min(p1, Payload.Length - 1);
                    }
                }
                bool isProbe = hasRange && range == "bytes=0-0";
                bool isSample = hasRange && start == 0 && end > 0 && end < Payload.Length - 1;
                if (isProbe) Interlocked.Increment(ref ProbeHits);
                else if (isSample) Interlocked.Increment(ref SampleHits);
                else if (start > 0) Interlocked.Increment(ref PartialHits);
                else Interlocked.Increment(ref DownloadHits);
                if (HeaderDelayMs > 0) Thread.Sleep(HeaderDelayMs);
                if (NotFound || (FailDownload && !isProbe && !isSample)) {
                    WriteAscii(ssl, "HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\nConnection: close\r\n\r\nno");
                    return;
                }
                bool full = IgnoreRange || !hasRange;
                if (full) {
                    start = 0;
                    end = Payload.Length - 1;
                    WriteAscii(ssl, "HTTP/1.1 200 OK\r\nContent-Length: " + Payload.Length + "\r\nConnection: close\r\n\r\n");
                } else {
                    if (start >= Payload.Length) {
                        WriteAscii(ssl, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */" + Payload.Length + "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                        return;
                    }
                    if (end < start) end = Payload.Length - 1;
                    int count = end - start + 1;
                    int crStart = WrongContentRange ? 0 : start;
                    WriteAscii(ssl, "HTTP/1.1 206 Partial Content\r\nContent-Length: " + count + "\r\nContent-Range: bytes " + crStart + "-" + (crStart + count - 1) + "/" + Payload.Length + "\r\nConnection: close\r\n\r\n");
                }
                int off = start;
                int sent = 0;
                int limit = end - start + 1;
                if (CloseAfter > 0 && !isProbe && !isSample && CloseAfter < limit) limit = CloseAfter;
                int useRate = RateBps;
                if (DownloadRateBps > 0 && !isProbe && !isSample) useRate = DownloadRateBps;
                while (sent < limit) {
                    if (Stop) break;
                    int n = Math.Min(16384, limit - sent);
                    ssl.Write(Payload, off, n);
                    ssl.Flush();
                    off += n;
                    sent += n;
                    if (isSample) Interlocked.Add(ref SampleBytesSent, n);
                    if (useRate > 0) {
                        int ms = (int)Math.Max(1, 1000.0 * n / useRate);
                        Thread.Sleep(ms);
                    }
                }
            }
        } catch { }
    }
    static void WriteAscii(SslStream s, string txt) {
        byte[] b = Encoding.ASCII.GetBytes(txt);
        s.Write(b, 0, b.Length);
        s.Flush();
    }
    public void Close() {
        Stop = true;
        try { if (_listener != null) _listener.Stop(); } catch { }
    }
}
'@ -Language CSharp -ErrorAction Stop
} catch {
    Write-Host ("  ❌ 探针 C# 编译失败: " + $_.Exception.Message) -ForegroundColor Red
    $script:fail++
}

[System.Net.ServicePointManager]::ServerCertificateValidationCallback = [System.Net.Security.RemoteCertificateValidationCallback][ProbeSelTls]::Accept
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
# HttpClientHandler（.NET Framework）不认 ServicePointManager 回调；只在测试注入的 helper 副本里覆盖同名函数
$proxyHelper += @'

function New-ProxyHttpClient($ProxyInfo, [int]$TimeoutMs) {
    $handler = New-Object System.Net.Http.HttpClientHandler
    if ($ProxyInfo -and $ProxyInfo.active -and $ProxyInfo.webProxy) {
        $handler.Proxy = $ProxyInfo.webProxy
        $handler.UseProxy = $true
    } else {
        $handler.UseProxy = $false
    }
    try { $handler.ServerCertificateCustomValidationCallback = [System.Func[System.Net.Http.HttpRequestMessage, System.Security.Cryptography.X509Certificates.X509Certificate2, System.Security.Cryptography.X509Certificates.X509Chain, System.Net.Security.SslPolicyErrors, bool]][ProbeSelTls]::AcceptHttp } catch { }
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromMilliseconds($TimeoutMs)
    return $client
}
'@

# ---------- 2. 自签证书 + 1.5MB 负载 ----------
$certPass = 'perfcap-probe'
$rsaKey = [System.Security.Cryptography.RSA]::Create(2048)
$certReq = New-Object System.Security.Cryptography.X509Certificates.CertificateRequest('CN=127.0.0.1', $rsaKey, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
$selfCert = $certReq.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(30))
$certPfx = $selfCert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, $certPass)
$selfCert.Dispose(); $rsaKey.Dispose()

$payload = New-Object byte[] (1536 * 1024)
(New-Object System.Random(20261218)).NextBytes($payload)
$payloadSha = ([BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($payload))).Replace('-', '').ToLowerInvariant()

$mocks = New-Object System.Collections.ArrayList
function New-Src([hashtable]$cfg) {
    $s = [ProbeSrc]::new($payload, $certPfx, $certPass)
    foreach ($k in $cfg.Keys) { $s.$k = $cfg[$k] }
    $s.Start()
    [void]$mocks.Add($s)
    return $s
}
function Get-SrcUrl($s) { return ('https://127.0.0.1:' + [int]$s.Port + '/PerfCapture-Setup.exe') }
$hosts = @('127.0.0.1')

function Invoke-Dl([string[]]$urls, [string]$tag, [long]$expectSize, [int]$sampleBytes = 131072, [int]$sampleMs = 2000, [double]$minBps = 65536, [int]$probeMs = 3000, $token = $null, [int]$switchWindowSec = 6, $proxyOverride = $null) {
    $out = Join-Path $work ($tag + '.exe')
    $part = $out + '.part'
    $a = @{ Urls = $urls; OutPath = $out; PartPath = $part; MaxBytes = 62914560; ExpectedSize = $expectSize
        AllowedHosts = $hosts; ProbeMs = $probeMs; StallSec = 20
        SampleBytes = $sampleBytes; SampleMs = $sampleMs; MinBps = $minBps; SampleTopN = 3
        SwitchWindowSec = $switchWindowSec; NetProxyHelper = $proxyHelper }
    if ($token) { $a.Token = $token }
    if ($proxyOverride) { $a.ProxyOverride = $proxyOverride }
    return (& $runner @a)[0]
}
function Test-HasSample([object]$r, [string]$url, [string]$state) {
    foreach ($ln in @($r.log)) {
        if ($ln -match '^sample ' -and $ln.Contains($url) -and $ln.Contains($state)) { return $true }
    }
    return $false
}

try {
    # ---------- T1：首字节慢但吞吐高 → 选中；首字节快但很慢 → 只取样不下载 ----------
    $fast = New-Src @{ HeaderDelayMs = 150; RateBps = 0 }
    $slow = New-Src @{ HeaderDelayMs = 0; RateBps = 8000 }
    $r1 = Invoke-Dl @((Get-SrcUrl $slow), (Get-SrcUrl $fast)) 'fastslow' $payload.Length
    if (-not $r1.ok -or [int]$slow.SampleHits -lt 1) { foreach ($ln in @($r1.log)) { Write-Host ("    [log] " + $ln) -ForegroundColor DarkGray } }
    Assert ($r1.ok -eq $true -and [string]$r1.sha256 -eq $payloadSha) "T1 下载成功且 SHA 正确（err=$($r1.err)）" "T1 下载失败：$($r1.err)"
    Assert ([int]$slow.SampleHits -ge 1 -and [int]$fast.SampleHits -ge 1) "T1 两个源都被取样（slow=$($slow.SampleHits) fast=$($fast.SampleHits)）" 'T1 阶段二没有对两个源取样'
    Assert ([int]$fast.DownloadHits -ge 1 -and [int]$slow.DownloadHits -eq 0) "T1 选中吞吐更高的快源（fast=$($fast.DownloadHits) slow=$($slow.DownloadHits)）" "T1 选错源：fast=$($fast.DownloadHits) slow=$($slow.DownloadHits)"
    Assert (Test-HasSample $r1 (Get-SrcUrl $fast) 'ok') 'T1 快源取样结论为 ok' 'T1 日志缺快源 sample ok'
    Assert ((Test-HasSample $r1 (Get-SrcUrl $slow) 'timeout') -or (Test-HasSample $r1 (Get-SrcUrl $slow) 'slow')) 'T1 慢源取样判为 timeout/slow' 'T1 日志缺慢源 timeout/slow'

    # ---------- T2：忽略 Range 的源（200）不读正文、不排到健康源前 ----------
    $r200 = New-Src @{ IgnoreRange = $true; HeaderDelayMs = 0 }
    $good = New-Src @{ HeaderDelayMs = 80 }
    $r2 = Invoke-Dl @((Get-SrcUrl $r200), (Get-SrcUrl $good)) 'range200' $payload.Length
    if (-not $r2.ok -or [int]$good.DownloadHits -lt 1) { foreach ($ln in @($r2.log)) { Write-Host ("    [log2] " + $ln) -ForegroundColor DarkGray } }
    Assert ($r2.ok -eq $true -and [string]$r2.sha256 -eq $payloadSha) "T2 200-on-Range 场景仍下载成功（err=$($r2.err)）" "T2 下载失败：$($r2.err)"
    Assert (Test-HasSample $r2 (Get-SrcUrl $r200) 'range-unsupported') 'T2 200-on-Range 标为 range-unsupported' 'T2 未识别 200-on-Range'
    Assert ([int]$good.DownloadHits -ge 1 -and [int]$r200.DownloadHits -eq 0) "T2 健康源被选中（good=$($good.DownloadHits) r200=$($r200.DownloadHits)）" "T2 选中了 range-unsupported 源：good=$($good.DownloadHits) r200=$($r200.DownloadHits)"

    # ---------- T3：全部慢源（阈值抬高）仍能下载，且按实测吞吐排序 ----------
    $slowA = New-Src @{ HeaderDelayMs = 0; RateBps = 0 }
    $slowB = New-Src @{ HeaderDelayMs = 0; RateBps = 200000 }
    $r3 = Invoke-Dl @((Get-SrcUrl $slowB), (Get-SrcUrl $slowA)) 'allslow' $payload.Length 131072 2000 100000000
    if (-not $r3.ok -or [int]$slowA.DownloadHits -lt 1) { foreach ($ln in @($r3.log)) { Write-Host ("    [log3] " + $ln) -ForegroundColor DarkGray } }
    Assert ($r3.ok -eq $true -and [string]$r3.sha256 -eq $payloadSha) "T3 全部低于阈值也不拒绝下载（err=$($r3.err)）" "T3 全慢源时下载失败：$($r3.err)"
    Assert ([int]$slowA.DownloadHits -ge 1 -and [int]$slowB.DownloadHits -eq 0) "T3 慢源组内仍选实测更快的（slowA=$($slowA.DownloadHits) slowB=$($slowB.DownloadHits)）" "T3 慢源组排序不对：slowA=$($slowA.DownloadHits) slowB=$($slowB.DownloadHits)"

    # ---------- T4：探测/取样阶段零落盘（下载阶段全 404 → 不留任何文件） ----------
    $nd1 = New-Src @{ FailDownload = $true; HeaderDelayMs = 0 }
    $nd2 = New-Src @{ FailDownload = $true; HeaderDelayMs = 20 }
    $dir4 = Join-Path $work 'zero'
    New-Item -ItemType Directory -Path $dir4 -Force | Out-Null
    $out4 = Join-Path $dir4 'zero.exe'
    $a4 = @{ Urls = @((Get-SrcUrl $nd1), (Get-SrcUrl $nd2)); OutPath = $out4; PartPath = ($out4 + '.part'); MaxBytes = 62914560
        ExpectedSize = $payload.Length; AllowedHosts = $hosts; ProbeMs = 3000; StallSec = 20; SampleBytes = 131072
        SampleMs = 2000; MinBps = 65536; SampleTopN = 3; NetProxyHelper = $proxyHelper }
    $r4 = (& $runner @a4)[0]
    Assert ($r4.ok -eq $false -and [string]$r4.err -eq 'NO_SOURCE') "T4 下载全 404 时返回 NO_SOURCE（err=$($r4.err)）" "T4 期望 NO_SOURCE，实际 $($r4.err)"
    $left4 = @(Get-ChildItem -LiteralPath $dir4 -Force -ErrorAction SilentlyContinue)
    Assert ($left4.Count -eq 0) "T4 探测/取样阶段零落盘（目录文件数=$($left4.Count)）" "T4 探测/取样阶段留下了文件：$((@($left4 | ForEach-Object { $_.Name }) -join ','))"
    Assert ([int]$nd1.SampleHits -ge 1 -and [int]$nd2.SampleHits -ge 1) 'T4 取样的确执行过（Hits 计数）' 'T4 取样未执行，零落盘断言无意义'

    # ---------- T5：取样阶段取消 → 快速返回 CANCELLED 且零残留 ----------
    $c1 = New-Src @{ RateBps = 20000; HeaderDelayMs = 0 }
    $c2 = New-Src @{ RateBps = 20000; HeaderDelayMs = 10 }
    $dir5 = Join-Path $work 'cancel'
    New-Item -ItemType Directory -Path $dir5 -Force | Out-Null
    $out5 = Join-Path $dir5 'cancel.exe'
    $cts5 = New-Object System.Threading.CancellationTokenSource
    $ps5 = [PowerShell]::Create()
    [void]$ps5.AddScript($body)
    foreach ($kv in @{ Urls = @((Get-SrcUrl $c1), (Get-SrcUrl $c2)); OutPath = $out5; PartPath = ($out5 + '.part')
            MaxBytes = 62914560; ExpectedSize = $payload.Length; AllowedHosts = $hosts; ProbeMs = 2500; StallSec = 20
            SampleBytes = 131072; SampleMs = 6000; MinBps = 65536; SampleTopN = 3; NetProxyHelper = $proxyHelper }.GetEnumerator()) {
        [void]$ps5.AddParameter($kv.Key, $kv.Value)
    }
    [void]$ps5.AddParameter('Token', $cts5.Token)
    $h5 = $ps5.BeginInvoke()
    Start-Sleep -Milliseconds 900
    $sw5 = [System.Diagnostics.Stopwatch]::StartNew()
    $cts5.Cancel()
    while (-not $h5.IsCompleted -and $sw5.ElapsedMilliseconds -lt 5000) { Start-Sleep -Milliseconds 40 }
    $rc5 = $null
    try { $rc5 = @($ps5.EndInvoke($h5))[0] } catch { }
    $ps5.Dispose()
    Assert ($rc5 -and [string]$rc5.err -eq 'CANCELLED') "T5 取样阶段取消返回 CANCELLED（err=$($rc5.err)）" "T5 取消没生效：$($rc5.err)"
    Assert ($sw5.ElapsedMilliseconds -lt 1500) "T5 取样阶段取消响应及时（$($sw5.ElapsedMilliseconds)ms）" "T5 取消失效太慢：$($sw5.ElapsedMilliseconds)ms"
    Assert (-not (Test-Path -LiteralPath ($out5 + '.part'))) 'T5 取样阶段取消后无 .part' 'T5 取样阶段取消后残留 .part'

    # ---------- T6：.part.meta 续传身份（R4） ----------
    $m = [regex]::Match($src, '(?ms)^function Initialize-UpdatePartResume \{.*?^\}')
    Assert ($m.Success) '找到 Initialize-UpdatePartResume 定义' '源码找不到 Initialize-UpdatePartResume'
    if ($m.Success) { . ([scriptblock]::Create($m.Value)) }
    $dir6 = Join-Path $work 'meta'
    New-Item -ItemType Directory -Path $dir6 -Force | Out-Null
    $p6 = Join-Path $dir6 'a.exe.part'; $mt6 = $p6 + '.meta'
    [IO.File]::WriteAllBytes($p6, (New-Object byte[] 100))
    $shaA = ('a' * 64); $shaB = ('b' * 64)
    [IO.File]::WriteAllText($mt6, ('{"sha256":"' + $shaA + '","size":1000}'), (New-Object Text.UTF8Encoding($false)))
    $res6a = Initialize-UpdatePartResume -Part $p6 -Meta $mt6 -Sha256 $shaA -Size 1000
    Assert ($res6a -eq $true -and (Test-Path -LiteralPath $p6)) 'T6 meta 匹配 → 允许续传并保留 .part' 'T6 meta 匹配却被判不可续'
    $res6b = Initialize-UpdatePartResume -Part $p6 -Meta $mt6 -Sha256 $shaB -Size 1000
    Assert ($res6b -eq $false -and -not (Test-Path -LiteralPath $p6)) 'T6 meta 不匹配 → 删 .part 并重写 meta' 'T6 meta 不匹配却保留 .part'
    $metaTxt = ''
    try { $metaTxt = [IO.File]::ReadAllText($mt6) } catch { }
    Assert ($metaTxt.Contains($shaB)) 'T6 新 meta 写入期望 sha' "T6 新 meta 内容不对：$metaTxt"
    [IO.File]::WriteAllBytes($p6, (New-Object byte[] 50))
    Remove-Item -LiteralPath $mt6 -Force -ErrorAction SilentlyContinue
    $res6c = Initialize-UpdatePartResume -Part $p6 -Meta $mt6 -Sha256 $shaA -Size 1000
    Assert ($res6c -eq $false -and -not (Test-Path -LiteralPath $p6)) 'T6 缺 meta 的 .part 不可信 → 删除' 'T6 缺 meta 仍保留 .part'
    [IO.File]::WriteAllBytes($p6, (New-Object byte[] 1200))
    [IO.File]::WriteAllText($mt6, ('{"sha256":"' + $shaA + '","size":1000}'), (New-Object Text.UTF8Encoding($false)))
    $res6d = Initialize-UpdatePartResume -Part $p6 -Meta $mt6 -Sha256 $shaA -Size 1000
    Assert ($res6d -eq $false -and -not (Test-Path -LiteralPath $p6)) 'T6 .part 已达期望体积 → 不续、清掉重下' 'T6 已满 .part 仍被续传'

    # ---------- T7：启动清理（R7）只清 >24h 的 .part* 与 unpack-*，不碰 root 外 ----------
    $fx = Join-Path $work 'tempfix'
    $updRoot = Join-Path $fx 'PerfCapture\updates'
    New-Item -ItemType Directory -Path $updRoot -Force | Out-Null
    $oldPart = Join-Path $updRoot 'old.exe.part'
    $oldMeta = Join-Path $updRoot 'old.exe.part.meta'
    $freshPart = Join-Path $updRoot 'fresh.exe.part'
    $keepTxt = Join-Path $updRoot 'keep.txt'
    $unpackDir = Join-Path $updRoot 'unpack-1.2.3'
    $outside = Join-Path $fx 'outside.txt'
    [IO.File]::WriteAllBytes($oldPart, (New-Object byte[] 10))
    [IO.File]::WriteAllBytes($oldMeta, (New-Object byte[] 10))
    [IO.File]::WriteAllBytes($freshPart, (New-Object byte[] 10))
    [IO.File]::WriteAllBytes($keepTxt, (New-Object byte[] 10))
    [IO.File]::WriteAllBytes($outside, (New-Object byte[] 10))
    New-Item -ItemType Directory -Path $unpackDir -Force | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $unpackDir 'x.exe'), (New-Object byte[] 3))
    $oldStamp = (Get-Date).AddHours(-25)
    foreach ($f in @($oldPart, $oldMeta)) { try { (Get-Item -LiteralPath $f).LastWriteTime = $oldStamp } catch { } }
    $oldTemp = $env:TEMP
    try {
        $env:TEMP = $fx
        . (Join-Path $root 'src\app\68-UpdateWrapper.ps1')
        Clear-StaleUpdateTemp
    } finally { $env:TEMP = $oldTemp }
    Assert (-not (Test-Path -LiteralPath $oldPart) -and -not (Test-Path -LiteralPath $oldMeta)) 'T7 超过 24h 的 .part/.part.meta 被清' 'T7 过期 .part/.meta 未清'
    Assert (Test-Path -LiteralPath $freshPart) 'T7 新鲜的 .part 保留（可供续传）' 'T7 误删了新鲜 .part'
    Assert (Test-Path -LiteralPath $keepTxt) 'T7 非 .part 文件不碰' 'T7 误删了无关文件'
    Assert (-not (Test-Path -LiteralPath $unpackDir)) 'T7 unpack-* 启动时清掉' 'T7 unpack-* 未清'
    Assert (Test-Path -LiteralPath $outside) 'T7 更新根之外的文件不动' 'T7 误删了根外文件'

    # ---------- T8：代理与直连同池并行候选（-ProxyOverride 注入坏代理；直连成功） ----------
    $pxTarget = New-Src @{ HeaderDelayMs = 0 }
    $badProxy = @{ mode = 'proxy'; label = 'probe(bad.invalid:9)'; endpoint = 'bad.invalid:9'; source = 'explicit'; active = $true
        webProxy = (New-Object SelForcedProxy) }
    $badProxy.webProxy.Address = [Uri]'http://bad.invalid:9'
    $r8 = Invoke-Dl -urls @((Get-SrcUrl $pxTarget)) -tag 'proxyroute' -expectSize $payload.Length -probeMs 2500 -proxyOverride $badProxy
    if (-not $r8.ok) { foreach ($ln in @($r8.log)) { Write-Host ("    [log8] " + $ln) -ForegroundColor DarkGray } }
    $log8 = @($r8.log) -join ' | '
    Assert ($r8.ok -eq $true -and [string]$r8.sha256 -eq $payloadSha) "T8 坏代理下直连候选完成下载（err=$($r8.err)）" "T8 下载失败：$($r8.err)"
    Assert ($log8 -match 'via probe\(bad\.invalid:9\)' -and $log8 -match 'via none') 'T8 代理与直连两条路由都进入候选日志' "T8 候选日志缺路由：$log8"
    Assert ([string]$r8.proxy -eq 'none') "T8 结果记录实际使用的路由（proxy=$($r8.proxy)）" "T8 结果路由标签不对：$($r8.proxy)"
    Assert ([int]$pxTarget.DownloadHits -ge 1) 'T8 目标服务收到真实下载请求' 'T8 目标服务没被下载'
    $factRows = @($r8.sources)
    $chosenFacts = @($factRows | Where-Object { $_.chosen })
    Assert ($factRows.Count -ge 1 -and $chosenFacts.Count -eq 1) "T8 返回结构化诊断来源且只有一个 chosen（rows=$($factRows.Count)）" "T8 sources 结构不对：rows=$($factRows.Count) chosen=$($chosenFacts.Count)"
    $factProps = @()
    if ($factRows.Count) { $factProps = @($factRows[0].PSObject.Properties.Name) }
    Assert (($factProps -contains 'host') -and ($factProps -contains 'route') -and ($factProps -contains 'state') -and ($factProps -contains 'ttfbMs') -and ($factProps -contains 'bps')) 'T8 诊断来源含 host/route/state/ttfbMs/bps 字段' "T8 诊断来源字段不全：$($factProps -join ',')"

    # ---------- T9：下载中途源变慢 → 切换并续传（B2） ----------
    $slowMid = New-Src @{ HeaderDelayMs = 0; DownloadRateBps = 20000 }
    $fastAlt = New-Src @{ HeaderDelayMs = 150 }
    $r9 = Invoke-Dl -urls @((Get-SrcUrl $slowMid), (Get-SrcUrl $fastAlt)) -tag 'slowswitch' -expectSize $payload.Length -sampleBytes 0 -switchWindowSec 2
    if (-not $r9.ok) { foreach ($ln in @($r9.log)) { Write-Host ("    [log9] " + $ln) -ForegroundColor DarkGray } }
    $log9 = @($r9.log) -join ' | '
    Assert ($r9.ok -eq $true -and [string]$r9.sha256 -eq $payloadSha) "T9 慢源中途切换后下载成功（err=$($r9.err)）" "T9 切换失败：$($r9.err)"
    Assert ([int]$slowMid.DownloadHits -ge 1 -and [int]$fastAlt.PartialHits -ge 1) "T9 先下慢源再切备用源续传（slowDl=$($slowMid.DownloadHits) altPartial=$($fastAlt.PartialHits)）" "T9 没发生中途切换：slowDl=$($slowMid.DownloadHits) altPartial=$($fastAlt.PartialHits)"
    Assert ($log9 -match 'slow, switch') 'T9 日志记录了慢速切换' "T9 日志缺慢速切换：$log9"

    # ---------- T10：206 的 Content-Range 起点不符 → 不续写、删 .part 从零重下（R3） ----------
    $partSrc = New-Src @{ HeaderDelayMs = 0; CloseAfter = 300000 }
    $wrongCr = New-Src @{ HeaderDelayMs = 20; WrongContentRange = $true }
    $goodTail = New-Src @{ HeaderDelayMs = 80 }
    $r10 = Invoke-Dl -urls @((Get-SrcUrl $partSrc), (Get-SrcUrl $wrongCr), (Get-SrcUrl $goodTail)) -tag 'badcr' -expectSize $payload.Length -sampleBytes 0
    if (-not $r10.ok) { foreach ($ln in @($r10.log)) { Write-Host ("    [log10] " + $ln) -ForegroundColor DarkGray } }
    $log10 = @($r10.log) -join ' | '
    Assert ($r10.ok -eq $true -and [string]$r10.sha256 -eq $payloadSha) "T10 Content-Range 不符后仍能完成（err=$($r10.err)）" "T10 失败：$($r10.err)"
    Assert ($log10 -match 'bad Content-Range') 'T10 日志记录了 Content-Range 不符' "T10 日志缺 Content-Range 校验：$log10"
    Assert ([int]$goodTail.PartialHits -eq 0 -and [int]$goodTail.DownloadHits -ge 1) "T10 失败源被删后从零重下（goodPartial=$($goodTail.PartialHits) goodFull=$($goodTail.DownloadHits)）" "T10 没有从零重下：goodPartial=$($goodTail.PartialHits) goodFull=$($goodTail.DownloadHits)"

    # ---------- T11：资产级同探（B3）setup 阻断 + wrapper 健康 → 直接选 wrapper，且不创建 setup 的 .part ----------
    $deadSetup = New-Src @{ NotFound = $true }
    $healthyWrap = New-Src @{ HeaderDelayMs = 40 }
    $dir11 = Join-Path $work 'multi'
    New-Item -ItemType Directory -Path $dir11 -Force | Out-Null
    $setupName11 = 'PerfCapture-Setup-2.2.43.exe'
    $wrapName11 = 'PerfCapture-Update-2.2.43.zip'
    $assets11 = @(
        @{ Kind = 'setup'; Name = $setupName11; Urls = @((Get-SrcUrl $deadSetup)); Size = [long]$payload.Length; Sha256 = $payloadSha; InnerName = ''; InnerSize = 0; InnerSha256 = '' },
        @{ Kind = 'wrapper'; Name = $wrapName11; Urls = @((Get-SrcUrl $healthyWrap)); Size = [long]$payload.Length; Sha256 = $payloadSha; InnerName = ''; InnerSize = 0; InnerSha256 = '' }
    )
    $a11 = @{ Assets = $assets11; OutDir = $dir11; MaxBytes = 62914560; AllowedHosts = $hosts; ProbeMs = 2500; StallSec = 20
        SampleBytes = 131072; SampleMs = 2000; MinBps = 65536; SampleTopN = 3; SwitchWindowSec = 6; NetProxyHelper = $proxyHelper }
    $r11 = (& $runner @a11)[0]
    if (-not $r11.ok) { foreach ($ln in @($r11.log)) { Write-Host ("    [log11] " + $ln) -ForegroundColor DarkGray } }
    Assert ($r11.ok -eq $true -and [string]$r11.sha256 -eq $payloadSha) "T11 setup 阻断时 wrapper 完成下载（err=$($r11.err)）" "T11 下载失败：$($r11.err)"
    Assert ([string]$r11.assetKind -eq 'wrapper' -and [string]$r11.name -eq $wrapName11) "T11 选中 wrapper 资产（kind=$($r11.assetKind) name=$($r11.name)）" "T11 选错资产：kind=$($r11.assetKind) name=$($r11.name)"
    Assert ([int]$deadSetup.DownloadHits -eq 0 -and [int]$healthyWrap.DownloadHits -ge 1) "T11 不下载已阻断的 setup（setupDl=$($deadSetup.DownloadHits) wrapDl=$($healthyWrap.DownloadHits)）" "T11 仍去下了 setup：setupDl=$($deadSetup.DownloadHits) wrapDl=$($healthyWrap.DownloadHits)"
    $left11 = @(Get-ChildItem -LiteralPath $dir11 -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    Assert (-not ($left11 -match [regex]::Escape($setupName11)) -and -not ($left11 -match '\.part(\.|$)')) "T11 未选资产不产生文件、无 .part 残留（$($left11 -join ',')）" "T11 有残留：$($left11 -join ',')"
    $log11 = @($r11.log) -join ' | '
    Assert ($log11 -match 'assets setup:' -and $log11 -match 'wrapper:') 'T11 日志登记了两个资产' "T11 日志缺资产登记：$log11"

    # ---------- T12：单资产（只传 setup）兼容 ----------
    $onlySetup = New-Src @{ HeaderDelayMs = 0 }
    $dir12 = Join-Path $work 'single'
    New-Item -ItemType Directory -Path $dir12 -Force | Out-Null
    $a12 = @{ Assets = @(@{ Kind = 'setup'; Name = 'PerfCapture-Setup-single.exe'; Urls = @((Get-SrcUrl $onlySetup)); Size = [long]$payload.Length; Sha256 = $payloadSha; InnerName = ''; InnerSize = 0; InnerSha256 = '' })
        OutDir = $dir12; MaxBytes = 62914560; AllowedHosts = $hosts; ProbeMs = 2500; StallSec = 20
        SampleBytes = 0; SampleMs = 2000; MinBps = 65536; SampleTopN = 3; SwitchWindowSec = 6; NetProxyHelper = $proxyHelper }
    $r12 = (& $runner @a12)[0]
    Assert ($r12.ok -eq $true -and [string]$r12.assetKind -eq 'setup' -and [string]$r12.sha256 -eq $payloadSha) "T12 单资产 Assets 模式正常（kind=$($r12.assetKind) err=$($r12.err)）" "T12 单资产失败：$($r12.err)"
} finally {
    foreach ($s in $mocks) { try { $s.Close() } catch { } }
}

Write-Host ''
if ($fail -eq 0) { Write-Host '== 更新选源探针全部通过 ==' -ForegroundColor Green }
else { Write-Host "== 更新选源探针失败 $fail 项 ==" -ForegroundColor Red }

$ErrorActionPreference = 'SilentlyContinue'
try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
if ($fail -eq 0) { exit 0 }
exit 1
