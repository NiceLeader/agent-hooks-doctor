// agent-hooks-doctor launcher - GUI-subsystem (winexe) so it NEVER allocates
// a console, even when the agent runtime spawns it without windowsHide.
//
// Why not `powershell -WindowStyle Hidden`? Because on Windows 11 with
// Windows Terminal as the default host, a console-subsystem process gets its
// window created VISIBLE before it can hide it - the flash you are trying to
// kill. A winexe binary has no console to flash, by construction. (Proven by
// isolation test: detached `powershell -WindowStyle Hidden` still flashed a
// Terminal window; this launcher, spawned identically, did not.)
//
// Contract: decodes a base64 shell script, runs it via Git Bash with
// CreateNoWindow, pipes stdin/stdout/stderr - so the hook contract
// (stdin JSON -> hook, stdout -> runtime) is fully preserved.
using System;
using System.Diagnostics;
using System.IO;
using System.Text;

class HookLauncher {
    static string FindBash() {
        string env = Environment.GetEnvironmentVariable("HOOKS_DOCTOR_BASH");
        if (!string.IsNullOrEmpty(env) && File.Exists(env)) return env;
        env = Environment.GetEnvironmentVariable("CLAUDE_CODE_GIT_BASH_PATH");
        if (!string.IsNullOrEmpty(env) && File.Exists(env)) return env;
        string[] candidates = {
            @"C:\Program Files\Git\bin\bash.exe",
            @"C:\Program Files (x86)\Git\bin\bash.exe",
        };
        foreach (var c in candidates) if (File.Exists(c)) return c;
        return "bash.exe"; // PATH fallback
    }

    static int Main(string[] args) {
        try {
            string b64 = null;
            for (int i = 0; i < args.Length; i++) {
                if (args[i] == "-CommandBase64" && i + 1 < args.Length) { b64 = args[i + 1]; break; }
            }
            if (b64 == null && args.Length > 0) b64 = args[args.Length - 1];
            if (string.IsNullOrEmpty(b64)) return 2;

            string script = Encoding.UTF8.GetString(Convert.FromBase64String(b64));
            string tmp = Path.Combine(Path.GetTempPath(), "hooks-doctor-" + Guid.NewGuid().ToString("N") + ".sh");
            File.WriteAllText(tmp, script, new UTF8Encoding(false));

            try {
                var psi = new ProcessStartInfo {
                    FileName = FindBash(),
                    Arguments = "\"" + tmp.Replace("\"", "\\\"") + "\"",
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardInput = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                };
                psi.EnvironmentVariables["SHELL"] = "/bin/bash";

                var p = Process.Start(psi);

                using (var stdin = Console.OpenStandardInput()) {
                    try { stdin.CopyTo(p.StandardInput.BaseStream); } catch { }
                }
                try { p.StandardInput.Close(); } catch { }

                var outTask = p.StandardOutput.ReadToEndAsync();
                var errTask = p.StandardError.ReadToEndAsync();
                p.WaitForExit();

                string o = outTask.Result;
                string e = errTask.Result;
                if (o.Length > 0) Console.Out.Write(o);
                if (e.Length > 0) Console.Error.Write(e);
                return p.ExitCode;
            } finally {
                try { File.Delete(tmp); } catch { }
            }
        } catch (Exception ex) {
            try { Console.Error.Write(ex.ToString()); } catch { }
            return 1;
        }
    }
}
