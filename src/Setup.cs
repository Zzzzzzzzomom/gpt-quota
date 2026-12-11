using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows.Forms;

internal static class Setup
{
    [STAThread]
    private static int Main(string[] args)
    {
        string temp = Path.Combine(Path.GetTempPath(), "GPT-quota-setup-" + Guid.NewGuid());
        try
        {
            Directory.CreateDirectory(temp);
            foreach (string file in new[] { "payload.zip", "Install.ps1" })
                using (Stream input = Assembly.GetExecutingAssembly().GetManifestResourceStream(file))
                using (Stream output = File.Create(Path.Combine(temp, file)))
                    input.CopyTo(output);
            if (args.Length == 1 && args[0] == "--check") return 0;
            string shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            using (Process process = Process.Start(new ProcessStartInfo(shell)
            {
                Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + Path.Combine(temp, "Install.ps1") + "\"" +
                    (Array.IndexOf(args, "--silent") >= 0 ? " -Silent" : ""),
                UseShellExecute = false,
                CreateNoWindow = true
            }))
            {
                process.WaitForExit();
                return process.ExitCode;
            }
        }
        catch (Exception error)
        {
            MessageBox.Show(error.Message, "Codex Quota", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
        finally { try { Directory.Delete(temp, true); } catch (IOException) { } }
    }
}
