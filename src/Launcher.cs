using System;
using System.Diagnostics;
using System.IO;
using System.Windows.Forms;

internal static class Launcher
{
    [STAThread]
    private static int Main(string[] args)
    {
        string widget = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "Widget.ps1");
        string powershell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        try
        {
            if (!File.Exists(widget))
                throw new FileNotFoundException("Keep Widget.ps1 next to the launcher.");
            if (!File.Exists(powershell))
                throw new FileNotFoundException("Windows PowerShell could not be found.");

            if (args.Length == 1 && args[0] == "--check")
                return 0;

            Process.Start("explorer.exe", @"shell:AppsFolder\OpenAI.Codex_2p2nqsd0c76g0!App");
            using (Process.Start(new ProcessStartInfo(powershell)
            {
                Arguments = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File \"" + widget + "\"",
                UseShellExecute = false,
                CreateNoWindow = true
            })) { }
            return 0;
        }
        catch (Exception error)
        {
            MessageBox.Show(error.Message, "Codex Quota", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }
}

