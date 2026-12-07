# Behaviour tests for scripts/setup-hooks.ps1 --print-bash: the bash path the
# script runs, for a tool that runs setup-hooks.sh itself. On Windows the
# lookup order (CLAUDE_CODE_GIT_BASH_PATH first) and an empty lookup are
# checked too.
#
# Usage: pwsh -NoProfile -File ps/tests/setup_hooks_print_bash_test.ps1
#        powershell -NoProfile -File ps/tests/setup_hooks_print_bash_test.ps1
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$setup = Join-Path $root 'scripts/setup-hooks.ps1'
$hostExe = (Get-Process -Id $PID).Path
$onWindows = ($env:OS -eq 'Windows_NT')

$script:failures = 0
function note([string]$m) { Write-Host "[setup_hooks_print_bash_test.ps1] $m" }
function fail([string]$m) { Write-Host "[setup_hooks_print_bash_test.ps1][ERROR] $m"; $script:failures++ }

# run_setup <args...>: run setup-hooks.ps1 in a child host; sets $script:out (lines) and $script:rc.
function run_setup {
    $ErrorActionPreference = 'Continue'
    $script:out = @(& $hostExe -NoProfile -ExecutionPolicy Bypass -File $setup @args 2>&1 | ForEach-Object { "$_" })
    $script:rc = $LASTEXITCODE
}

run_setup --print-bash
$path = if ($script:out.Count -ge 1) { $script:out[0] } else { '' }
$firstOk = ($script:rc -eq 0 -and $script:out.Count -eq 1 -and $path -and (Test-Path -LiteralPath $path -PathType Leaf))
if ($firstOk) {
    note "PASS: --print-bash prints one existing path and exits 0 ($path)"
} else {
    fail "--print-bash: rc=$($script:rc) out=[$($script:out -join ' | ')]"
}
if ($firstOk) {
    $ErrorActionPreference = 'Continue'
    $echo = (& $path -c 'echo print-bash-ok' 2>&1 | Out-String).Trim()
    $ErrorActionPreference = 'Stop'
    if ($echo -eq 'print-bash-ok') { note 'PASS: the printed bash runs' } else { fail "the printed bash did not run: '$echo'" }
}
if ($onWindows) {
    if ($path -like '*\bash.exe') { note 'PASS: on Windows it is a bash.exe' } else { fail "on Windows expected a bash.exe, got '$path'" }
}

run_setup --print-bash --doctor
if ($script:rc -eq 2) { note 'PASS: --print-bash with another argument exits 2' } else { fail "--print-bash --doctor: rc=$($script:rc)" }

if ($onWindows) {
    $saved = @{}
    foreach ($v in 'CLAUDE_CODE_GIT_BASH_PATH', 'PATH', 'ProgramFiles', 'ProgramFiles(x86)', 'LOCALAPPDATA') {
        $saved[$v] = [Environment]::GetEnvironmentVariable($v, 'Process')
    }
    $empty = Join-Path ([System.IO.Path]::GetTempPath()) ("print-bash-" + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $empty | Out-Null
    try {
        # CLAUDE_CODE_GIT_BASH_PATH comes first: Git for Windows has a second
        # bash.exe in usr\bin, which the other lookups never pick.
        # Only with a real path from the first case: Split-Path throws on error text.
        $usrBash = ''
        if ($firstOk) {
            $usrBash = Join-Path (Split-Path -Parent (Split-Path -Parent $path)) 'usr\bin\bash.exe'
        }
        if ($usrBash -and (Test-Path -LiteralPath $usrBash -PathType Leaf)) {
            $env:CLAUDE_CODE_GIT_BASH_PATH = $usrBash
            run_setup --print-bash
            if ($script:rc -eq 0 -and $script:out.Count -eq 1 -and $script:out[0] -eq (Resolve-Path -LiteralPath $usrBash).Path) {
                note 'PASS: CLAUDE_CODE_GIT_BASH_PATH is used first'
            } else {
                fail "CLAUDE_CODE_GIT_BASH_PATH=${usrBash}: rc=$($script:rc) out=[$($script:out -join ' | ')]"
            }
        } else {
            note "SKIP: no $usrBash, CLAUDE_CODE_GIT_BASH_PATH order not checked"
        }

        # Nothing to find: no override, no git on PATH, empty install folders.
        # Windows resets ProgramFiles in every new process, so this runs the
        # script's own Find-GitBash here rather than in a child.
        Remove-Item Env:CLAUDE_CODE_GIT_BASH_PATH -ErrorAction SilentlyContinue
        $env:PATH = Join-Path $env:SystemRoot 'System32'
        $env:ProgramFiles = $empty; ${env:ProgramFiles(x86)} = $empty; $env:LOCALAPPDATA = $empty
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($setup, [ref]$null, [ref]$null)
        $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Find-GitBash' }, $true)
        . ([scriptblock]::Create($fn.Extent.Text))
        $found = Find-GitBash
        if ($null -eq $found) { note 'PASS: no Git Bash anywhere: Find-GitBash returns nothing' } else { fail "no Git Bash: Find-GitBash returned '$found'" }
    } finally {
        foreach ($v in $saved.Keys) { [Environment]::SetEnvironmentVariable($v, $saved[$v], 'Process') }
        Remove-Item -Recurse -Force -LiteralPath $empty -ErrorAction SilentlyContinue
    }
}

if ($script:failures -gt 0) { note "$($script:failures) failure(s)"; exit 1 }
note 'all passed'
