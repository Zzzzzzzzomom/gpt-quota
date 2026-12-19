// Quota installer. Embeds payload.zip (GPT quota.exe + version.txt),
// installs to %LOCALAPPDATA%\GPT quota without admin rights, cleans up
// script-version leftovers, writes the Start menu shortcut and the
// uninstall entry, and relaunches the widget. Internal identifiers
// (install directory, exe name, registry key, asset names) are kept
// from the script versions so upgrades and online update keep working.
// C# 5 compatible: build.ps1 compiles with the .NET Framework csc.exe.
using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

[assembly: AssemblyTitle("Quota Setup")]
[assembly: AssemblyProduct("Quota")]
[assembly: AssemblyVersion("1.2.1.0")]
[assembly: AssemblyFileVersion("1.2.1.0")]

internal static class Setup
{
    private const string Version = "1.2.1";
    private const string InstallDirectoryName = "GPT quota";
    private const string ExeName = "GPT quota.exe";

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr FindWindow(string className, string title);

    [DllImport("user32.dll")]
    private static extern bool PostMessage(IntPtr handle, uint message,
        IntPtr wParam, IntPtr lParam);

    [STAThread]
    private static int Main(string[] args)
    {
        bool silent = Array.IndexOf(args, "--silent") >= 0;
        if (args.Length == 1 && args[0] == "--check") return 0;
        try
        {
            string target = Path.Combine(
                Environment.GetFolderPath(
                    Environment.SpecialFolder.LocalApplicationData),
                InstallDirectoryName);
            Directory.CreateDirectory(target);

            CloseRunningWidget();
            ExtractPayload(target);
            CleanLegacyFiles(target);
            WriteShortcut(target);
            WriteUninstallEntry(target);

            if (!silent)
                MessageBox.Show("安装完成，可从开始菜单打开 Quota。", "Quota");
            Process.Start(new ProcessStartInfo(Path.Combine(target, ExeName))
            {
                WorkingDirectory = target,
                UseShellExecute = true
            });
            return 0;
        }
        catch (Exception error)
        {
            MessageBox.Show(error.Message, "Quota 安装失败",
                MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    // Ask a running widget to close (current and pre-rename titles),
    // then wait for its single-instance mutex so the exe file can be
    // overwritten. During an online update the widget exits on its own
    // right after launching this installer.
    private static void CloseRunningWidget()
    {
        foreach (string title in new[] { "Quota", "Codex Quota" })
        {
            IntPtr handle = FindWindow(null, title);
            if (handle != IntPtr.Zero)
                PostMessage(handle, 0x0010, IntPtr.Zero, IntPtr.Zero); // WM_CLOSE
        }
        DateTime deadline = DateTime.Now.AddSeconds(30);
        while (DateTime.Now < deadline)
        {
            bool createdNew;
            using (Mutex mutex = new Mutex(true, @"Local\GPTQuota", out createdNew))
            {
                if (createdNew)
                {
                    mutex.ReleaseMutex();
                    return;
                }
            }
            Thread.Sleep(250);
        }
        // Timed out: extraction retries below will surface a clear error
        // if the exe is still locked.
    }

    private static void ExtractPayload(string target)
    {
        string tempZip = Path.Combine(Path.GetTempPath(),
            "GPT-quota-payload-" + Guid.NewGuid().ToString("N") + ".zip");
        try
        {
            using (Stream input = Assembly.GetExecutingAssembly()
                .GetManifestResourceStream("payload.zip"))
            {
                if (input == null)
                    throw new InvalidDataException("安装包内容缺失。");
                using (FileStream output = File.Create(tempZip))
                    input.CopyTo(output);
            }
            using (ZipArchive archive = ZipFile.OpenRead(tempZip))
            {
                foreach (ZipArchiveEntry entry in archive.Entries)
                {
                    if (entry.Name.Length == 0) continue;
                    string destination = Path.Combine(target, entry.Name);
                    ExtractEntryWithRetry(entry, destination);
                }
            }
        }
        finally
        {
            try { File.Delete(tempZip); }
            catch { }
        }
    }

    private static void ExtractEntryWithRetry(ZipArchiveEntry entry,
        string destination)
    {
        for (int attempt = 0; ; attempt++)
        {
            try
            {
                entry.ExtractToFile(destination, true);
                return;
            }
            catch (IOException)
            {
                if (attempt >= 40) throw;
                Thread.Sleep(500);
            }
            catch (UnauthorizedAccessException)
            {
                if (attempt >= 40) throw;
                Thread.Sleep(500);
            }
        }
    }

    // Remove script-version files so the install directory holds only
    // the program and its data files. User data (settings.json,
    // usage-cache.json, muse-quota.json) is never touched.
    private static void CleanLegacyFiles(string target)
    {
        foreach (string name in new[]
        {
            "Widget.ps1", "QuotaCore.ps1", "Update.ps1", "Install.ps1",
            "Uninstall.ps1", "payload.zip"
        })
        {
            try { File.Delete(Path.Combine(target, name)); }
            catch { }
        }
    }

    private static void WriteShortcut(string target)
    {
        string programs = Environment.GetFolderPath(
            Environment.SpecialFolder.Programs);
        string exePath = Path.Combine(target, ExeName);
        Type shellType = Type.GetTypeFromProgID("WScript.Shell");
        dynamic shell = Activator.CreateInstance(shellType);
        dynamic shortcut = shell.CreateShortcut(
            Path.Combine(programs, "Quota.lnk"));
        shortcut.TargetPath = exePath;
        shortcut.WorkingDirectory = target;
        shortcut.Save();
        // Clean up pre-rename shortcuts that point at this same install.
        foreach (string oldName in new[] { "Codex Quota.lnk", "GPT quota.lnk" })
        {
            string oldPath = Path.Combine(programs, oldName);
            if (!File.Exists(oldPath)) continue;
            try
            {
                dynamic legacy = shell.CreateShortcut(oldPath);
                if ((string)legacy.TargetPath == exePath)
                    File.Delete(oldPath);
            }
            catch { }
        }
    }

    private static void WriteUninstallEntry(string target)
    {
        using (RegistryKey key = Registry.CurrentUser.CreateSubKey(
            @"Software\Microsoft\Windows\CurrentVersion\Uninstall\GPTQuota"))
        {
            key.SetValue("DisplayName", "Quota");
            key.SetValue("DisplayVersion", Version);
            key.SetValue("Publisher", "Zzzzzzzzomom");
            key.SetValue("InstallLocation", target);
            key.SetValue("UninstallString",
                "\"" + Path.Combine(target, ExeName) + "\" --uninstall");
            key.SetValue("URLInfoAbout",
                "https://github.com/Zzzzzzzzomom/gpt-quota");
        }
    }
}
