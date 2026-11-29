// PerfCapture 后台累计代理启动器（无控制台）
//
// 为什么需要它：
//   Task Scheduler 的 Interactive 任务即使带 -WindowStyle Hidden，PowerShell 仍可能
//   先创建一个控制台窗口再隐藏；用户看到黑窗、点 X 关掉就等于强杀代理。
//   这个 helper 是 GUI 子系统程序（/target:winexe，asInvoker，无管理员清单），
//   自身没有控制台；它用 CreateNoWindow 启动 powershell.exe，子进程从一开始就没有
//   控制台窗口，因此不会闪窗，也不依赖脚本启动后再自己 Hide。
//
// 用法（计划任务动作）：
//   PerfCaptureAgent.exe -Script "<安装目录>\src\agent\net-agent.ps1"
// 不带参数时默认取 exe 同目录下的 src\agent\net-agent.ps1。
// 本程序保持等待，子进程退出时才退出，方便计划任务追踪代理存活。

using System;
using System.Diagnostics;
using System.IO;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        string exeDir = AppDomain.CurrentDomain.BaseDirectory;
        string script = Path.Combine(exeDir, "src", "agent", "net-agent.ps1");

        for (int i = 0; i + 1 < args.Length; i++)
        {
            string a = args[i];
            if (a.Equals("-Script", StringComparison.OrdinalIgnoreCase) ||
                a.Equals("--script", StringComparison.OrdinalIgnoreCase))
            {
                script = args[i + 1];
                break;
            }
        }

        if (string.IsNullOrWhiteSpace(script) || !File.Exists(script)) return 2;

        var psi = new ProcessStartInfo
        {
            FileName = "powershell.exe",
            Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" +
                        script.Replace("\"", "\\\"") + "\"",
            UseShellExecute = false,
            CreateNoWindow = true,
            WindowStyle = ProcessWindowStyle.Hidden,
            WorkingDirectory = exeDir
        };

        try
        {
            Process child = Process.Start(psi);
            if (child == null) return 1;
            child.WaitForExit();
            return child.ExitCode;
        }
        catch
        {
            return 1;
        }
    }
}
