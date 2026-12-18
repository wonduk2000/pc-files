# Publish changes to GitHub: stamp a new app version, commit, push.
# GitHub Pages then serves the new screen, and the phone app reloads itself
# when it sees the new version.json. Does nothing when there is nothing to send.
# Only files allowed in .gitignore are ever published (the repository is public).
param([string]$Message = '')

$ErrorActionPreference = 'Continue'   # git writes normal messages to stderr
Set-Location -LiteralPath $PSScriptRoot
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$log = Join-Path $PSScriptRoot 'publish.log'
function Write-PubLog([string]$m) { [IO.File]::AppendAllText($log, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + "  $m`r`n", $Utf8) }

$env:GIT_TERMINAL_PROMPT = '0'
$git = 'C:\Program Files\Git\cmd\git.exe'
if (-not (Test-Path $git)) { $git = (Get-Command git -ErrorAction SilentlyContinue).Source }
if (-not $git) { Write-PubLog 'git not found'; exit 1 }

if (& $git status --porcelain) {
    $v = Get-Date -Format 'yyyyMMdd-HHmmss'
    $idx = Join-Path $PSScriptRoot 'docs\index.html'
    $html = [IO.File]::ReadAllText($idx, $Utf8)
    $html = [regex]::Replace($html, "const APP_VERSION = '[^']*';", "const APP_VERSION = '$v';")
    [IO.File]::WriteAllText($idx, $html, $Utf8)
    [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'docs\version.json'), "{`"v`":`"$v`"}`n", $Utf8)
    if (-not $Message) { $Message = "Auto update $v" }
    & $git add -A
    & $git commit -q -m $Message -m 'Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>'
    if ($LASTEXITCODE -ne 0) { Write-PubLog "commit failed ($LASTEXITCODE)"; exit 1 }
}

# Also sends commits left over from an earlier failed push.
$ahead = & $git rev-list --count 'origin/main..HEAD'
if ($LASTEXITCODE -eq 0 -and [int]$ahead -eq 0) { exit 0 }
$out = & $git push -u origin HEAD:main 2>&1
$code = $LASTEXITCODE
$out | ForEach-Object { Write-PubLog "$_" }
if ($code -ne 0) { Write-PubLog "push failed ($code)"; exit 1 }
Write-PubLog 'pushed'
exit 0
