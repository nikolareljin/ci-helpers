# SCRIPT: setup-hooks.ps1
# DESCRIPTION: Run the Bash hook setup command through Git Bash from PowerShell.
# USAGE: pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\setup-hooks.ps1 [setup-hooks options | --print-bash]
# PARAMETERS: Arguments are passed unchanged to scripts/setup-hooks.sh.
#   --print-bash  Print the bash this script would run (Git Bash on Windows) and exit; nothing else runs.
# EXIT_CODES:
#   0  The Bash setup command completed successfully, or --print-bash printed the path.
#   *  Any other code is scripts/setup-hooks.sh's own, passed through unchanged.
#   2  Also returned when Git Bash was not found on Windows, or --print-bash came with other arguments.
# EXAMPLE: pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\setup-hooks.ps1 --doctor
# ----------------------------------------------------
<#
.SYNOPSIS
  Native PowerShell entry for scripts/setup-hooks.sh: finds Git Bash and runs it with the same arguments.

.DESCRIPTION
  The hooks are bash scripts, and Claude Code runs them through Git Bash on
  Windows, so the setup lives in setup-hooks.sh only. This finds Git Bash
  (CLAUDE_CODE_GIT_BASH_PATH, then next to git.exe, then the standard install
  folders) and hands over. Without Git Bash it stops with exit 2 and says what
  to install.

  --print-bash prints that bash path and exits 0, so a tool that runs
  setup-hooks.sh itself uses the same lookup instead of a copy of it.

.EXAMPLE
  git config --global script-helpers.owners <user-or-org>
  pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\setup-hooks.ps1 --all
  pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\setup-hooks.ps1 --doctor
  pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\setup-hooks.ps1 --print-bash
#>
$ErrorActionPreference = 'Stop'

function Find-GitBash {
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($env:CLAUDE_CODE_GIT_BASH_PATH) { $candidates.Add($env:CLAUDE_CODE_GIT_BASH_PATH) }
    $git = Get-Command git -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($git) {
        # git.exe is in <root>\cmd, <root>\bin or <root>\mingw64\bin.
        $dir = Split-Path -Parent $git.Source
        foreach ($up in @($dir, (Split-Path -Parent $dir), (Split-Path -Parent (Split-Path -Parent $dir)))) {
            if ($up) { $candidates.Add((Join-Path $up 'bin\bash.exe')) }
        }
        # <root>/mingw64/libexec/git-core
        $exec = & $git.Source --exec-path 2>$null
        if ($LASTEXITCODE -eq 0 -and $exec) {
            $root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent ($exec -replace '/', '\')))
            if ($root) { $candidates.Add((Join-Path $root 'bin\bash.exe')) }
        }
    }
    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
        if ($base) {
            $candidates.Add((Join-Path $base 'Git\bin\bash.exe'))
            $candidates.Add((Join-Path $base 'Programs\Git\bin\bash.exe'))
        }
    }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return (Resolve-Path -LiteralPath $c).Path }
    }
    return $null
}

$printBash = ($args -contains '--print-bash')
if ($printBash -and $args.Count -ne 1) {
    Write-Host '[setup-hooks] ERROR: --print-bash takes no other arguments.' -ForegroundColor Red
    exit 2
}
$onWindows = ($env:OS -eq 'Windows_NT')
$script = Join-Path $PSScriptRoot 'setup-hooks.sh'
if ($onWindows) {
    $bash = Find-GitBash
    if (-not $bash) {
        Write-Host '[setup-hooks] ERROR: Git Bash was not found. The hooks run under it.' -ForegroundColor Red
        Write-Host '[setup-hooks] Install Git for Windows (https://git-scm.com/download/win), open a new PowerShell, and run this again.'
        Write-Host '[setup-hooks] Installed somewhere else? Set CLAUDE_CODE_GIT_BASH_PATH to its bin\bash.exe.'
        exit 2
    }
    $script = $script -replace '\\', '/'
} else {
    $bash = 'bash'
    if ($printBash) {
        $cmd = Get-Command bash -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmd) { Write-Host '[setup-hooks] ERROR: bash was not found on PATH.' -ForegroundColor Red; exit 2 }
        $bash = $cmd.Source
    }
}
if ($printBash) {
    Write-Output $bash
    exit 0
}
& $bash $script @args
exit $LASTEXITCODE
