# agent-hooks-doctor: find and fix console-flashing agent hooks on Windows.
#
#   hooks-doctor.ps1 doctor [-Root <dir>]...   scan hook configs, report flash sources
#   hooks-doctor.ps1 fix    [-Root <dir>]...   wrap offenders in the no-flash launcher
#   hooks-doctor.ps1 sample [-Seconds N]       prove WHICH process flashes (window sampler)
#   hooks-doctor.ps1 watch                     install a self-healing scheduled task
#
# Why this exists: plugin auto-updates keep (re)introducing hook commands that
# spawn a visible console on Windows - `"shell": "bash"` keys, direct
# bash.exe -lc commands, login-shell -l flags. The commonly recommended fix
# (`powershell -WindowStyle Hidden`) does NOT work on Win11 + Windows Terminal:
# the window is created visible before it can hide. The only construction that
# cannot flash is a GUI-subsystem (winexe) launcher - which this tool builds
# locally from src/Launcher.cs using the csc.exe already present on Windows.
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [ValidateSet('doctor', 'fix', 'sample', 'watch')]
  [string]$Command = 'doctor',
  [string[]]$Root = @(),
  [int]$Seconds = 30
)

$ErrorActionPreference = 'Stop'
$HERE = Split-Path -Parent $PSScriptRoot
$LauncherDir = Join-Path $env:USERPROFILE '.agent-hooks-doctor'
$Launcher = Join-Path $LauncherDir 'hook-launcher.exe'
$LogFile = Join-Path $LauncherDir 'doctor.log'

function Log([string]$msg) {
  try {
    New-Item -ItemType Directory -Force -Path $LauncherDir | Out-Null
    Add-Content $LogFile ("{0} {1}" -f (Get-Date -Format s), $msg)
  } catch {}
}

# Default scan roots: every known plugin/hook location of the agent runtimes.
function Get-ScanRoots {
  if ($Root.Count) { return $Root }
  @(
    (Join-Path $env:USERPROFILE '.claude\plugins\cache'),
    (Join-Path $env:USERPROFILE '.claude\plugins\marketplaces'),
    (Join-Path $env:USERPROFILE '.codex\plugins\cache'),
    (Join-Path $env:USERPROFILE '.cursor\plugins\cache'),
    (Join-Path $env:USERPROFILE '.claude')  # settings.json-level hooks
  ) | Where-Object { Test-Path $_ }
}

# Find every hooks config under the roots. settings.json carries user-level
# hooks in the same schema, so it is scanned too (review finding: the scan
# roots comment promised it, the Include filter silently skipped it).
# Deduped by full path: overlapping roots (~/.claude contains
# ~/.claude/plugins/...) used to report every file twice (dogfooding finding).
function Get-HookFiles {
  $seen = @{}
  foreach ($r in Get-ScanRoots) {
    $files = @(Get-ChildItem $r -Recurse -Include 'hooks.json', 'codex-hooks.json' -File -ErrorAction SilentlyContinue |
      Where-Object { $_.FullName -notmatch 'node_modules' })
    foreach ($s in 'settings.json', 'settings.local.json') {
      $p = Join-Path $r $s
      if (Test-Path $p) { $files += Get-Item $p }
    }
    foreach ($f in $files) {
      $k = $f.FullName.ToLowerInvariant()
      if (-not $seen.ContainsKey($k)) { $seen[$k] = $true; $f }
    }
  }
}

# Marketplace CLONES are dormant git checkouts - their hooks only run if the
# plugin is actually installed into cache/enabled. Findings there are worth
# knowing (they activate on install) but must not read as active flashing.
function Test-DormantClone([string]$path) {
  return $path -match '[\\/]plugins[\\/]marketplaces[\\/]'
}

# Resolve a .cmd/.bat wrapper referenced by a hook command to a real path,
# expanding ${CLAUDE_PLUGIN_ROOT} relative to the hooks.json location.
function Resolve-WrapperPath([string]$cmd, [string]$hookFileDir) {
  if ($cmd -notmatch '"?([^"\s]+\.(cmd|bat))"?') { return $null }
  $raw = $Matches[1]
  $pluginRoot = Split-Path -Parent $hookFileDir  # hooks.json lives in <root>/hooks/
  $raw = $raw -replace '\$\{CLAUDE_PLUGIN_ROOT\}', $pluginRoot -replace '/', '\'
  if (Test-Path $raw) { return $raw }
  # fallback: same dir as the hooks file
  $local = Join-Path $hookFileDir (Split-Path -Leaf $raw)
  if (Test-Path $local) { return $local }
  return $null
}

# Classify one hook entry. Returns $null (healthy) or a finding string.
function Get-FlashRisk($hook) {
  $cmd = [string]$hook.command
  if (-not $cmd) { return $null }
  if ($cmd -match 'hook-launcher\.exe') { return $null }  # already wrapped
  if ($hook.PSObject.Properties['shell'] -and $hook.shell -eq 'bash') {
    return 'shell-bash-key'      # runtime spawns visible bash for the inline script
  }
  if ($cmd -match 'bash(\.exe)?"?\s+-l') {
    return 'bash-login-shell'    # -l/-lc: login shell in a fresh visible console
  }
  if ($cmd -match '(^|[\\/"])bash(\.exe)?"?\s') {
    return 'bash-direct'         # direct bash spawn, no window suppression
  }
  if ($cmd -match 'cmd(\.exe)?\s+/\S*\s+.*bash' -and $cmd -match '\s-l\b') {
    return 'cmd-bash-login'      # cmd wrapper into login bash, flag inline
  }
  return $null
}

# The superpowers class hides the -l INSIDE a referenced .cmd file, invisible
# to hooks.json-only scanning (this was a shipped false negative, caught by
# re-testing against a faithful fixture). Inspect the wrapper's content.
function Get-WrapperFlashRisk($hook, [string]$hookFileDir) {
  $cmd = [string]$hook.command
  if (-not $cmd -or $cmd -match 'hook-launcher\.exe') { return $null }
  $wrapper = Resolve-WrapperPath $cmd $hookFileDir
  if (-not $wrapper) { return $null }
  $body = ''
  try { $body = Get-Content -Raw $wrapper -ErrorAction Stop } catch { return $null }
  if ($body -match 'bash(\.exe)?"?\s+-l\b') {
    return @{ Risk = 'wrapper-bash-login'; Wrapper = $wrapper }
  }
  return $null
}

# git-bash.exe is the mintty GUI launcher - a WINDOWED app by design, so no
# windowsHide/CREATE_NO_WINDOW the runtime passes can ever suppress it. If
# CLAUDE_CODE_GIT_BASH_PATH (env or settings.json) points there instead of
# the console binary bin\bash.exe, every spawn draws a window. Credit:
# ayer-ribeiro in anthropics/claude-code#14828.
function Get-MinttyMisconfigs {
  $out = @()
  $suggest = {
    param($p)
    $alt = $p -replace 'git-bash\.exe$', 'bin\bash.exe'
    if (Test-Path $alt) { $alt } else { ($p -replace 'git-bash\.exe$', 'usr\bin\bash.exe') }
  }
  $envVal = $env:CLAUDE_CODE_GIT_BASH_PATH
  if ($envVal -and $envVal -match 'git-bash\.exe$') {
    $out += [pscustomobject]@{ File = '(environment variable)'; Event = 'CLAUDE_CODE_GIT_BASH_PATH'
      Risk = 'mintty-gui-launcher'; Command = "points at git-bash.exe -> use: $(& $suggest $envVal)" }
  }
  foreach ($s in @((Join-Path $env:USERPROFILE '.claude\settings.json'),
                   (Join-Path $env:USERPROFILE '.claude\settings.local.json'))) {
    if (-not (Test-Path $s)) { continue }
    try {
      $j = Get-Content -Raw $s | ConvertFrom-Json
      $v = $j.env.CLAUDE_CODE_GIT_BASH_PATH
      if ($v -and $v -match 'git-bash\.exe$') {
        $out += [pscustomobject]@{ File = $s; Event = 'env.CLAUDE_CODE_GIT_BASH_PATH'
          Risk = 'mintty-gui-launcher'; Command = "points at git-bash.exe -> use: $(& $suggest $v)" }
      }
    } catch {}
  }
  return $out
}

function Invoke-Scan {
  $findings = @()
  $findings += Get-MinttyMisconfigs
  foreach ($f in Get-HookFiles) {
    try { $j = Get-Content -Raw $f.FullName | ConvertFrom-Json } catch { continue }
    if (-not $j.hooks) { continue }
    foreach ($evProp in $j.hooks.PSObject.Properties) {
      foreach ($entry in @($evProp.Value)) {
        foreach ($hook in @($entry.hooks)) {
          $risk = Get-FlashRisk $hook
          if (-not $risk) {
            $w = Get-WrapperFlashRisk $hook (Split-Path -Parent $f.FullName)
            if ($w) { $risk = $w.Risk + ' (' + $w.Wrapper + ')' }
          }
          if ($risk) {
            $findings += [pscustomobject]@{
              File = $f.FullName; Event = $evProp.Name; Risk = $risk
              Command = ([string]$hook.command).Substring(0, [Math]::Min(70, ([string]$hook.command).Length))
            }
          }
        }
      }
    }
  }
  return $findings
}

function Build-Launcher {
  if (Test-Path $Launcher) { return $true }
  New-Item -ItemType Directory -Force -Path $LauncherDir | Out-Null
  $csc = Get-ChildItem "$env:WINDIR\Microsoft.NET\Framework64\v4*\csc.exe" -ErrorAction SilentlyContinue |
    Select-Object -First 1
  if (-not $csc) { $csc = Get-ChildItem "$env:WINDIR\Microsoft.NET\Framework\v4*\csc.exe" | Select-Object -First 1 }
  if (-not $csc) { throw 'csc.exe not found - .NET Framework 4.x is required (present on every stock Windows).' }
  & $csc.FullName /nologo /target:winexe /out:$Launcher (Join-Path $HERE 'src\Launcher.cs')
  if (-not (Test-Path $Launcher)) { throw 'launcher build failed' }
  Log "launcher built at $Launcher"
  return $true
}

function Invoke-Fix {
  Build-Launcher | Out-Null
  $fixed = 0
  $dormantSkipped = 0
  foreach ($f in Get-HookFiles) {
    # Marketplace clones are dormant git checkouts that the runtime restores
    # to origin/main on session start - patching them is churn that re-dirties
    # the clone every watch cycle. Their hooks only run once installed into
    # cache, where the next fix pass wraps them.
    if (Test-DormantClone $f.FullName) { $dormantSkipped++; continue }
    try {
      $j = Get-Content -Raw $f.FullName | ConvertFrom-Json
      if (-not $j.hooks) { continue }
      $changed = 0
      foreach ($evProp in $j.hooks.PSObject.Properties) {
        foreach ($entry in @($evProp.Value)) {
          foreach ($hook in @($entry.hooks)) {
            $risk = Get-FlashRisk $hook
            if (-not $risk) {
              # Wrapper class (-l inside a referenced .cmd): the safe fix is
              # removing the login flag in the wrapper itself - same remedy
              # the superpowers maintainer shipped. Backup + targeted edit.
              $w = Get-WrapperFlashRisk $hook (Split-Path -Parent $f.FullName)
              if ($w) {
                $body = Get-Content -Raw $w.Wrapper
                $newBody = $body -replace '(bash(\.exe)?"?)\s+-l\b', '$1'
                if ($newBody -ne $body) {
                  if (-not (Test-Path "$($w.Wrapper).prebak")) { Copy-Item $w.Wrapper "$($w.Wrapper).prebak" }
                  [IO.File]::WriteAllText($w.Wrapper, $newBody)
                  Write-Host "fixed wrapper: $($w.Wrapper) (removed bash -l login flag)"
                  Log "removed -l from wrapper $($w.Wrapper)"
                  $fixed++  # wrapper edit only - hooks.json itself stays untouched
                }
              }
              continue
            }
            $script = $null
            if ($risk -eq 'shell-bash-key') { $script = [string]$hook.command }
            elseif ($hook.command -match 'bash(\.exe)?"?\s+-l?c\s+"(.+)"\s*$') { $script = $Matches[2] }
            elseif ($hook.command -match "bash(\.exe)?`"?\s+-l?c\s+'(.+)'\s*$") { $script = $Matches[2] }
            elseif ($risk -eq 'bash-direct' -or $risk -eq 'bash-login-shell') {
              # bash [-l] <script-file> [args] - no inline -c payload to lift
              # out (the official-marketplace plugin shape). Re-run the SAME
              # command line through the hidden launcher: bash-inside-bash is
              # semantically identical, and the child inherits the launcher's
              # windowless console so it cannot flash. Strip the login flag -
              # it only adds profile-load latency for a hook.
              $script = ([string]$hook.command) -replace '(bash(\.exe)?"?)\s+-l\b', '$1'
            }
            if ($null -eq $script) {
              # Unknown shape: report loudly, never guess-patch someone's config.
              Log "UNHANDLED $risk in $($f.FullName) - fix manually or file an issue"
              continue
            }
            $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script))
            $hook.command = $Launcher
            # Add-Member -Force, NOT plain assignment: hook entries without an
            # `args` property throw on assignment and a silent catch would
            # no-op the whole fix (learned the hard way).
            $hook | Add-Member -NotePropertyName args -NotePropertyValue @('-CommandBase64', $b64) -Force
            if ($hook.PSObject.Properties['shell']) { $hook.PSObject.Properties.Remove('shell') }
            $changed++
          }
        }
      }
      if ($changed -gt 0) {
        if (-not (Test-Path "$($f.FullName).prebak")) { Copy-Item $f.FullName "$($f.FullName).prebak" }
        [IO.File]::WriteAllText($f.FullName, ($j | ConvertTo-Json -Depth 30),
          (New-Object System.Text.UTF8Encoding($false)))
        Write-Host "fixed: $($f.FullName) ($changed hook(s))"
        Log "fixed $changed hook(s) in $($f.FullName)"
        $fixed += $changed
      }
    } catch {
      # NEVER a silent catch: a swallowed exception here once hid a broken
      # patch cycle for a week.
      Log "FIX FAILED on $($f.FullName): $($_.Exception.Message)"
      Write-Warning "fix failed on $($f.FullName): $($_.Exception.Message)"
    }
  }
  if ($dormantSkipped) {
    Write-Host "skipped $dormantSkipped dormant marketplace clone(s) - they are restored to origin on session start; their hooks get wrapped in cache once installed."
  }
  if ($fixed -eq 0) { Write-Host 'nothing to fix - all hook configs are flash-free.' }
  else { Write-Host "`n$fixed hook(s) wrapped. Takes effect on NEW agent sessions (hooks load at session start)." }
}

function Invoke-Sample {
  Write-Host "sampling new visible windows for $Seconds s - reproduce your flash now..."
  Add-Type @"
using System; using System.Runtime.InteropServices; using System.Text;
public class WinEnumHD {
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr l);
  public delegate bool EnumWindowsProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
}
"@
  $seen = @{}; $first = $true
  $deadline = (Get-Date).AddSeconds($Seconds)
  while ((Get-Date) -lt $deadline) {
    $now = @{}
    $cb = { param($h, $l)
      if ([WinEnumHD]::IsWindowVisible($h)) {
        $c = New-Object System.Text.StringBuilder 128; [void][WinEnumHD]::GetClassName($h, $c, 128)
        [uint32]$procId = 0; [void][WinEnumHD]::GetWindowThreadProcessId($h, [ref]$procId)
        $now[$h.ToInt64()] = "$($c.ToString())|$procId"
      }
      return $true
    }
    [void][WinEnumHD]::EnumWindows($cb, [IntPtr]::Zero)
    if (-not $first) {
      foreach ($k in $now.Keys) {
        if (-not $seen.ContainsKey($k)) {
          $cls, $procId = $now[$k] -split '\|'
          $pname = try { (Get-Process -Id $procId -ErrorAction Stop).ProcessName } catch { '?' }
          $cmdl = try { (Get-CimInstance Win32_Process -Filter "ProcessId=$procId" -ErrorAction Stop).CommandLine } catch { '' }
          Write-Host ("NEW WINDOW  class={0}  proc={1}(pid {2})  cmd={3}" -f $cls, $pname, $procId,
            ($cmdl | ForEach-Object { $_.Substring(0, [Math]::Min(90, $_.Length)) }))
        }
      }
    }
    $first = $false; $seen = $now
    Start-Sleep -Milliseconds 120
  }
  Write-Host 'sampling done.'
}

function Invoke-Watch {
  Build-Launcher | Out-Null
  # A scheduled task that runs powershell directly would itself flash - so the
  # task runs wscript with a VBS shim (GUI subsystem, cannot flash) which runs
  # the fix hidden. Self-healing: plugin auto-updates that reintroduce flashing
  # hook formats get re-wrapped within 10 minutes.
  $vbs = Join-Path $LauncherDir 'watch.vbs'
  $ps1 = $PSCommandPath
  Set-Content $vbs ("CreateObject(""Wscript.Shell"").Run ""powershell -NoProfile -ExecutionPolicy Bypass -File """"{0}"""" fix"", 0, False" -f $ps1) -Encoding ascii
  $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "`"$vbs`""
  $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Minutes 10)
  $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
  Register-ScheduledTask -TaskName 'agent-hooks-doctor' -Action $action -Trigger $trigger `
    -Settings $settings -Force | Out-Null
  Write-Host "watch installed: scheduled task 'agent-hooks-doctor' re-runs fix every 10 min (hidden, cannot flash)."
  Log 'watch task installed'
}

switch ($Command) {
  'doctor' {
    # @(): a single PSCustomObject has NO intrinsic .Count in PS 5.1 (fixed
    # only in PS Core 6.1) - without the array wrapper one finding reads as clean
    $findings = @(Invoke-Scan)
    if (-not $findings.Count) {
      Write-Host 'clean: no console-flashing hook configs found.'
    } else {
      $active = @($findings | Where-Object { -not (Test-DormantClone $_.File) })
      $dormant = @($findings | Where-Object { Test-DormantClone $_.File })
      foreach ($x in $active) {
        Write-Host ("FLASH [{0}] {1} :: {2}" -f $x.Risk, $x.Event, $x.File)
        Write-Host ("      cmd: {0}" -f $x.Command)
      }
      foreach ($x in $dormant) {
        Write-Host ("DORMANT [{0}] {1} :: {2}" -f $x.Risk, $x.Event, $x.File)
        Write-Host ("      (marketplace clone - only flashes if this plugin gets installed)")
      }
      if ($active.Count) {
        $tail = if ($dormant.Count) { ' + ' + $dormant.Count + ' dormant in marketplace clones' } else { '' }
        Write-Host ("`n" + $active.Count + ' active flash source(s)' + $tail + '. Run: hooks-doctor.ps1 fix')
        exit 1
      }
      Write-Host ("`nno ACTIVE flash sources; " + $dormant.Count + ' dormant finding(s) in marketplace clones (informational).')
    }
  }
  'fix'    { Invoke-Fix }
  'sample' { Invoke-Sample }
  'watch'  { Invoke-Watch }
}
