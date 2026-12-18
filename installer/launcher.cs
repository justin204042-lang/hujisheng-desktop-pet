using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows.Forms;

[assembly: AssemblyTitle("Desktop Pet Launcher")]
[assembly: AssemblyDescription("Launches the PowerShell desktop pet without a console window")]
[assembly: AssemblyProduct("Desktop Pet")]
[assembly: AssemblyVersion("1.0.0.0")]
[assembly: AssemblyFileVersion("1.0.0.0")]

namespace DesktopPetLauncher
{
    internal static class Program
    {
        [STAThread]
        private static int Main(string[] args)
        {
            try
            {
                string appRoot = AppDomain.CurrentDomain.BaseDirectory;
                string exeName = Path.GetFileNameWithoutExtension(Application.ExecutablePath);
                bool isDieqi = exeName.IndexOf("dieqi", StringComparison.OrdinalIgnoreCase) >= 0;
                string scriptName = isDieqi ? "dieqi-pet.ps1" : "hujisheng-pet.ps1";
                string displayName = isDieqi ? "蝶祈桌宠" : "槲寄生桌宠";
                string scriptPath = Path.Combine(appRoot, scriptName);
                if (!File.Exists(scriptPath))
                {
                    MessageBox.Show(
                        "找不到主程序：" + scriptPath + "\r\n请重新安装桌宠。",
                        displayName,
                        MessageBoxButtons.OK,
                        MessageBoxIcon.Error);
                    return 1;
                }

                string shell = FindPowerShell();
                if (shell == null)
                {
                    MessageBox.Show(
                        "找不到可用的 Windows PowerShell，无法启动桌宠。",
                        displayName,
                        MessageBoxButtons.OK,
                        MessageBoxIcon.Error);
                    return 1;
                }

                ProcessStartInfo info = new ProcessStartInfo();
                info.FileName = shell;
                info.Arguments = "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + scriptPath + "\"";
                info.UseShellExecute = false;
                info.CreateNoWindow = true;
                info.WindowStyle = ProcessWindowStyle.Hidden;
                info.WorkingDirectory = appRoot;
                Process.Start(info);
                return 0;
            }
            catch (Exception ex)
            {
                MessageBox.Show(
                    "启动桌宠失败：" + ex.Message,
                    "桌宠",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Error);
                return 1;
            }
        }

        private static string FindPowerShell()
        {
            // 优先 PowerShell 7（开发/本机环境）；没有时回退到 Windows 11 自带的 PowerShell 5.1。
            string pwsh = FindOnPath("pwsh.exe");
            if (!String.IsNullOrEmpty(pwsh)) return pwsh;
            string windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            string builtIn = Path.Combine(windows, @"System32\WindowsPowerShell\v1.0\powershell.exe");
            if (File.Exists(builtIn)) return builtIn;
            return FindOnPath("powershell.exe");
        }

        private static string FindOnPath(string fileName)
        {
            string path = Environment.GetEnvironmentVariable("PATH") ?? String.Empty;
            foreach (string part in path.Split(';'))
            {
                try
                {
                    string candidate = part.Trim().Trim('"');
                    if (candidate.Length == 0) continue;
                    string full = Path.Combine(candidate, fileName);
                    if (File.Exists(full)) return full;
                }
                catch
                {
                    // 忽略 PATH 中的非法条目。
                }
            }
            return null;
        }
    }
}
