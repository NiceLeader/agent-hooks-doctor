# agent-hooks-doctor test suite. Run: powershell -File test\test.ps1
# Builds fixture plugin trees, runs the real CLI against them, asserts on the
# JSON it produces and on the launcher's actual stdio contract.
$ErrorActionPreference = 'Stop'
$HERE = Split-Path -Parent $PSScriptRoot
$CLI = Join-Path $HERE 'bin\hooks-doctor.ps1'

$script:pass = 0; $script:fail = 0; $script:failures = @()
function Ok([string]$name, [bool]$cond, [string]$msg = '') {
  if ($cond) { $script:pass++ }
  else { $script:fail++; $script:failures += ($name + $(if ($msg) { " - $msg" } else { '' })) }
}

$fixture = Join-Path $env:TEMP ("ahd-test-" + [guid]::NewGuid().ToString('N'))
$plugRoot = Join-Path $fixture 'cache\vendor\plugin\1.0.0\hooks'
New-Item -ItemType Directory -Force -Path $plugRoot | Out-Null

# Fixture 1: the "shell": "bash" format (claude-mem 13.11.0 class)
$hooksJson = @'
{
  "hooks": {
    "PostToolUse": [
      { "matcher": "*", "hooks": [
        { "type": "command", "command": "echo hook-ran-ok", "shell": "bash", "timeout": 10, "async": true }
      ] }
    ],
    "SessionStart": [
      { "hooks": [
        { "type": "command", "command": "node \"${CLAUDE_PLUGIN_ROOT}/x.js\"", "timeout": 10 }
      ] }
    ]
  }
}
'@
Set-Content (Join-Path $plugRoot 'hooks.json') $hooksJson -Encoding utf8

# --- doctor detects ----------------------------------------------------------
$out = & powershell -NoProfile -File $CLI doctor -Root $fixture 2>&1 | Out-String
Ok 'doctor detects shell-bash-key' ($out -match 'shell-bash-key')
Ok 'doctor exits nonzero on findings' ($LASTEXITCODE -eq 1)
Ok 'doctor does not flag the healthy node hook' (-not ($out -match 'x\.js'))

# --- fix wraps ---------------------------------------------------------------
$out = & powershell -NoProfile -File $CLI fix -Root $fixture 2>&1 | Out-String
Ok 'fix reports the wrap' ($out -match 'fixed:')
$j = Get-Content -Raw (Join-Path $plugRoot 'hooks.json') | ConvertFrom-Json
$h = @($j.hooks.PostToolUse)[0].hooks[0]
Ok 'wrapped command points at the launcher' ($h.command -match 'hook-launcher\.exe')
Ok 'args carry -CommandBase64' (@($h.args)[0] -eq '-CommandBase64')
Ok 'shell key removed' (-not $h.PSObject.Properties['shell'])
Ok 'async and timeout preserved' ($h.async -eq $true -and $h.timeout -eq 10)
$decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(@($h.args)[1]))
Ok 'base64 decodes to the original script' ($decoded -eq 'echo hook-ran-ok')
$healthy = @($j.hooks.SessionStart)[0].hooks[0]
Ok 'healthy hook untouched' ($healthy.command -match 'x\.js')
Ok 'prebak backup created' (Test-Path (Join-Path $plugRoot 'hooks.json.prebak'))

# --- idempotence -------------------------------------------------------------
$before = (Get-FileHash (Join-Path $plugRoot 'hooks.json')).Hash
& powershell -NoProfile -File $CLI fix -Root $fixture 2>&1 | Out-Null
$after = (Get-FileHash (Join-Path $plugRoot 'hooks.json')).Hash
Ok 'fix is idempotent' ($before -eq $after)

# --- doctor now clean --------------------------------------------------------
$out = & powershell -NoProfile -File $CLI doctor -Root $fixture 2>&1 | Out-String
Ok 'doctor reports clean after fix' ($out -match 'clean')

# --- superpowers class: -l hidden inside a referenced .cmd wrapper -----------
$spRoot = Join-Path $fixture 'sp\plugin\hooks'
New-Item -ItemType Directory -Force -Path $spRoot | Out-Null
Set-Content (Join-Path $spRoot 'run-hook.cmd') "@echo off`r`n`"C:\Program Files\Git\bin\bash.exe`" -l `"%~dp0run-hook.sh`" %*" -Encoding ascii
Set-Content (Join-Path $spRoot 'hooks.json') '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"cmd.exe /d /c call \"${CLAUDE_PLUGIN_ROOT}/hooks/run-hook.cmd\" x","timeout":10}]}]}}' -Encoding utf8
$out = & powershell -NoProfile -File $CLI doctor -Root $fixture 2>&1 | Out-String
Ok 'doctor detects -l inside referenced wrapper (superpowers class)' ($out -match 'wrapper-bash-login')
$out = & powershell -NoProfile -File $CLI fix -Root $fixture 2>&1 | Out-String
Ok 'fix removes the -l flag from the wrapper' `
  ((Get-Content -Raw (Join-Path $spRoot 'run-hook.cmd')) -notmatch '\s-l\s')
Ok 'wrapper backed up as prebak' (Test-Path (Join-Path $spRoot 'run-hook.cmd.prebak'))
Ok 'wrapper hooks.json untouched (no needless rewrite)' `
  (-not (Test-Path (Join-Path $spRoot 'hooks.json.prebak')))
$out = & powershell -NoProfile -File $CLI doctor -Root $fixture 2>&1 | Out-String
Ok 'doctor clean after wrapper fix' ($out -match 'clean')

# --- dedup + dormant-clone classification ------------------------------------
$dupRoot = Join-Path $fixture 'dedup'
$mpDir = Join-Path $dupRoot 'plugins\marketplaces\vendor\plugin\hooks'
New-Item -ItemType Directory -Force -Path $mpDir | Out-Null
Set-Content (Join-Path $mpDir 'hooks.json') '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"x","shell":"bash","timeout":5}]}]}}' -Encoding utf8
# two OVERLAPPING roots covering the same file (the ~/.claude vs ~/.claude/plugins case)
$sub = Join-Path $dupRoot 'plugins'
$out = & powershell -NoProfile -Command "& '$CLI' doctor -Root '$dupRoot','$sub'" 2>&1 | Out-String
Ok 'overlapping roots report the file ONCE (dedup)' (([regex]::Matches($out, 'DORMANT|FLASH')).Count -eq 1)
Ok 'marketplace clone classified as DORMANT' ($out -match 'DORMANT')
Ok 'dormant-only findings exit 0 (informational)' ($LASTEXITCODE -eq 0)

# --- bash-direct auto-fix (issue #1: official-marketplace plugin shape) ------
$bdRoot = Join-Path $fixture 'bd\cache\vendor\plugin\1.0.0\hooks'
New-Item -ItemType Directory -Force -Path $bdRoot | Out-Null
Set-Content (Join-Path $bdRoot 'hooks.json') '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"bash \"${CLAUDE_PLUGIN_ROOT}/hooks/session_start.sh\"","timeout":10},{"type":"command","command":"bash -l \"${CLAUDE_PLUGIN_ROOT}/hooks/login.sh\"","timeout":10}]}]}}' -Encoding utf8
$out = & powershell -NoProfile -File $CLI doctor -Root (Join-Path $fixture 'bd') 2>&1 | Out-String
Ok 'doctor detects bash-direct' ($out -match 'bash-direct')
& powershell -NoProfile -File $CLI fix -Root (Join-Path $fixture 'bd') 2>&1 | Out-Null
$j = Get-Content -Raw (Join-Path $bdRoot 'hooks.json') | ConvertFrom-Json
$hooks = @(@($j.hooks.SessionStart)[0].hooks)
Ok 'bash-direct wrapped in launcher' ($hooks[0].command -match 'hook-launcher\.exe')
$dec0 = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(@($hooks[0].args)[1]))
Ok 'bash-direct payload re-runs the same command line' ($dec0 -eq 'bash "${CLAUDE_PLUGIN_ROOT}/hooks/session_start.sh"')
$dec1 = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(@($hooks[1].args)[1]))
Ok 'login flag stripped from direct-file payload' ($dec1 -eq 'bash "${CLAUDE_PLUGIN_ROOT}/hooks/login.sh"')
$out = & powershell -NoProfile -File $CLI doctor -Root (Join-Path $fixture 'bd') 2>&1 | Out-String
Ok 'doctor clean after bash-direct fix' ($out -match 'clean')

# --- fix skips dormant marketplace clones ------------------------------------
$out = & powershell -NoProfile -File $CLI fix -Root $dupRoot 2>&1 | Out-String
Ok 'fix reports dormant clones skipped' ($out -match 'dormant marketplace clone')
Ok 'dormant clone left untouched (no prebak)' (-not (Test-Path (Join-Path $mpDir 'hooks.json.prebak')))
$j = Get-Content -Raw (Join-Path $mpDir 'hooks.json') | ConvertFrom-Json
Ok 'dormant clone still carries shell key (unpatched by design)' ($null -ne @($j.hooks.Stop)[0].hooks[0].PSObject.Properties['shell'])

# --- mintty misconfig (git-bash.exe in CLAUDE_CODE_GIT_BASH_PATH) ------------
$env:CLAUDE_CODE_GIT_BASH_PATH = 'C:\FakeGit\git-bash.exe'
$out = & powershell -NoProfile -File $CLI doctor -Root (Join-Path $fixture 'empty-root') 2>&1 | Out-String
Ok 'doctor flags git-bash.exe (mintty GUI) in env var' ($out -match 'mintty-gui-launcher')
Ok 'doctor suggests the console binary path' ($out -match 'bin\\bash\.exe')
$env:CLAUDE_CODE_GIT_BASH_PATH = $null
Remove-Item Env:\CLAUDE_CODE_GIT_BASH_PATH -ErrorAction SilentlyContinue

# --- settings.json-level hooks are scanned too -------------------------------
$setRoot = Join-Path $fixture 'homeclaude'
New-Item -ItemType Directory -Force -Path $setRoot | Out-Null
Set-Content (Join-Path $setRoot 'settings.json') '{"model":"x","hooks":{"Stop":[{"hooks":[{"type":"command","command":"run it","shell":"bash","timeout":5}]}]}}' -Encoding utf8
$out = & powershell -NoProfile -File $CLI doctor -Root $setRoot 2>&1 | Out-String
Ok 'settings.json hooks are scanned' ($out -match 'shell-bash-key')

# --- launcher contract (needs git-bash; skipped when absent) -----------------
$bash = @("$env:ProgramFiles\Git\bin\bash.exe", "${env:ProgramFiles(x86)}\Git\bin\bash.exe") |
  Where-Object { Test-Path $_ } | Select-Object -First 1
$launcher = Join-Path $env:USERPROFILE '.agent-hooks-doctor\hook-launcher.exe'
if ($bash -and (Test-Path $launcher)) {
  $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('cat; echo TAIL'))
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $launcher
  $psi.Arguments = "-CommandBase64 $b64"
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $p = [System.Diagnostics.Process]::Start($psi)
  $p.StandardInput.Write('{"ping":1}')
  $p.StandardInput.Close()
  $stdout = $p.StandardOutput.ReadToEnd()
  $p.WaitForExit()
  Ok 'launcher pipes stdin through and appends script output' `
    (($stdout -match '"ping":1') -and ($stdout -match 'TAIL') -and $p.ExitCode -eq 0) $stdout
} else {
  Write-Host 'skip: launcher stdio test (git-bash or built launcher missing)'
}

# --- verdict -----------------------------------------------------------------
try { Remove-Item $fixture -Recurse -Force } catch {}
Write-Host "`n$($script:pass) passed, $($script:fail) failed"
if ($script:fail) { $script:failures | ForEach-Object { Write-Host "  X $_" }; exit 1 }
exit 0
