#requires -Version 5.1
# Phone file server: browse / search / download files on this PC from a phone.
# Reached through "tailscale serve" (HTTPS). The app screen itself is hosted on
# GitHub Pages (docs/ folder) and talks to this server with a bearer token (CORS).
# The same screen is also served here at "/" for direct use.
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [string]$Bind = ''
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Web
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.Windows.Forms

$AppDir   = (Resolve-Path $PSScriptRoot).Path.TrimEnd('\') + '\'
$WebDir   = Join-Path $AppDir 'docs'
$Utf8     = New-Object System.Text.UTF8Encoding($false)
$LogPath  = Join-Path $AppDir 'server.log'
$SessPath = Join-Path $AppDir 'sessions.json'

function Write-Log([string]$msg) {
    $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $msg
    try {
        if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 2MB) { Move-Item $LogPath "$LogPath.old" -Force }
        [IO.File]::AppendAllText($LogPath, $line + "`r`n", $Utf8)
    } catch {}
}

# ---------- fast recursive name search (C#) ----------
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Diagnostics;
using System.Collections.Generic;

public class PhoneSearchResult {
    public List<FileSystemInfo> Items = new List<FileSystemInfo>();
    public bool Truncated;
}

public static class PhoneSearch {
    public static PhoneSearchResult Find(string start, string[] terms, string exclude, int max, int seconds) {
        var res = new PhoneSearchResult();
        var sw = Stopwatch.StartNew();
        var stack = new Stack<string>();
        stack.Push(start);
        for (int i = 0; i < terms.Length; i++) terms[i] = terms[i].Normalize(NormalizationForm.FormC);
        while (stack.Count > 0) {
            if (res.Items.Count >= max || sw.Elapsed.TotalSeconds > seconds) { res.Truncated = true; break; }
            FileSystemInfo[] entries;
            try { entries = new DirectoryInfo(stack.Pop()).GetFileSystemInfos(); } catch { continue; }
            foreach (var e in entries) {
                FileAttributes a;
                try { a = e.Attributes; } catch { continue; }
                if ((a & FileAttributes.Hidden) != 0) continue;
                bool isDir = (a & FileAttributes.Directory) != 0;
                if (isDir) {
                    if ((a & FileAttributes.ReparsePoint) != 0) continue;
                    string full = e.FullName.TrimEnd('\\') + "\\";
                    if (string.Equals(full, exclude, StringComparison.OrdinalIgnoreCase)) continue;
                    stack.Push(e.FullName);
                }
                string n = e.Name.Normalize(NormalizationForm.FormC);
                bool ok = true;
                foreach (var t in terms) {
                    if (n.IndexOf(t, StringComparison.OrdinalIgnoreCase) < 0) { ok = false; break; }
                }
                if (ok) {
                    res.Items.Add(e);
                    if (res.Items.Count >= max) { res.Truncated = true; break; }
                }
            }
        }
        return res;
    }
}
'@

# ---------- config ----------
$Config = [IO.File]::ReadAllText($ConfigPath, $Utf8) | ConvertFrom-Json
$Port = [int]$Config.port
if (-not $Bind) { if ($Config.bind) { $Bind = [string]$Config.bind } else { $Bind = '+' } }
$AllowTailnet = [bool]$Config.allowTailnetDirect
$SessionHours = 720
if ($Config.sessionHours) { $SessionHours = [double]$Config.sessionHours }
$AllowedOrigins = @()
if ($Config.allowedOrigins) { $AllowedOrigins = @($Config.allowedOrigins | ForEach-Object { ([string]$_).TrimEnd('/') }) }

$Roots = @()
foreach ($r in $Config.roots) {
    $full = [IO.Path]::GetFullPath([string]$r.path).TrimEnd('\') + '\'
    $Roots += [pscustomobject]@{ name = [string]$r.name; path = $full }
}

$script:FailCount = 0
$script:LockUntil = [datetime]::MinValue
$script:PendingPower = $null

# ---------- sessions (token hash -> expiry), kept across restarts ----------
$Sessions = @{}
function Get-TokenHash([string]$tok) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [Convert]::ToBase64String($sha.ComputeHash($Utf8.GetBytes($tok))) } finally { $sha.Dispose() }
}
function Save-Sessions {
    $o = @{}
    foreach ($k in @($Sessions.Keys)) { $o[$k] = $Sessions[$k].ToString('o') }
    try { [IO.File]::WriteAllText($SessPath, (ConvertTo-Json -InputObject $o -Compress), $Utf8) } catch {}
}
if (Test-Path $SessPath) {
    try {
        $s = [IO.File]::ReadAllText($SessPath, $Utf8) | ConvertFrom-Json
        foreach ($p in $s.PSObject.Properties) {
            $exp = [datetime]::Parse($p.Value, $null, [Globalization.DateTimeStyles]::RoundtripKind)
            if ($exp -gt (Get-Date)) { $Sessions[$p.Name] = $exp }
        }
    } catch {}
}

# ---------- helpers ----------
function New-Token {
    $b = New-Object byte[] 32
    $rng = New-Object Security.Cryptography.RNGCryptoServiceProvider
    $rng.GetBytes($b); $rng.Dispose()
    return ([BitConverter]::ToString($b) -replace '-', '').ToLower()
}

function Test-Password([string]$pw) {
    if (-not $Config.passwordHash) { return $false }
    $parts = ([string]$Config.passwordHash).Split(':')
    $salt = [Convert]::FromBase64String($parts[0])
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes($pw, $salt, 100000)
    $h = [Convert]::ToBase64String($kdf.GetBytes(32))
    $kdf.Dispose()
    return ($h -ceq $parts[1])
}

function Test-ClientAllowed($ctx) {
    $ip = $ctx.Request.RemoteEndPoint.Address
    if ([Net.IPAddress]::IsLoopback($ip)) { return $true }
    if ($AllowTailnet) {
        if ($ip.IsIPv4MappedToIPv6) { $ip = $ip.MapToIPv4() }
        $b = $ip.GetAddressBytes()
        # Tailscale range 100.64.0.0/10
        if ($b.Length -eq 4 -and $b[0] -eq 100 -and ($b[1] -band 0xC0) -eq 64) { return $true }
    }
    return $false
}

function Get-Query($ctx) {
    return , [System.Web.HttpUtility]::ParseQueryString($ctx.Request.Url.Query.TrimStart('?'), $Utf8)
}

# Token comes from "Authorization: Bearer x" or, for plain links (download / open), from ?t=x
function Get-RequestToken($ctx) {
    $h = $ctx.Request.Headers['Authorization']
    if ($h -and $h.StartsWith('Bearer ')) { return $h.Substring(7).Trim() }
    $q = Get-Query $ctx
    return [string]$q['t']
}

function Test-Session($ctx) {
    $tok = Get-RequestToken $ctx
    if (-not $tok) { return $false }
    $k = Get-TokenHash $tok
    $exp = $Sessions[$k]
    if (-not $exp) { return $false }
    if ($exp -lt (Get-Date)) { $Sessions.Remove($k); Save-Sessions; return $false }
    return $true
}

function Read-Body($ctx) {
    $sr = New-Object IO.StreamReader($ctx.Request.InputStream, $Utf8)
    try { $t = $sr.ReadToEnd() } finally { $sr.Dispose() }
    if (-not $t) { return $null }
    return ($t | ConvertFrom-Json)
}

function Add-CommonHeaders($ctx) {
    $res = $ctx.Response
    $res.AddHeader('Cache-Control', 'no-store')
    $res.AddHeader('X-Content-Type-Options', 'nosniff')
    $res.AddHeader('Referrer-Policy', 'no-referrer')
    $origin = $ctx.Request.Headers['Origin']
    if ($origin -and ($AllowedOrigins -contains $origin.TrimEnd('/'))) {
        $res.AddHeader('Access-Control-Allow-Origin', $origin)
        $res.AddHeader('Vary', 'Origin')
        $res.AddHeader('Access-Control-Expose-Headers', 'Content-Disposition')
    }
}

function Send-Bytes($ctx, [byte[]]$bytes, [string]$type, [int]$status = 200) {
    $res = $ctx.Response
    $res.StatusCode = $status
    $res.ContentType = $type
    Add-CommonHeaders $ctx
    $res.ContentLength64 = $bytes.Length
    $res.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Send-Json($ctx, $obj, [int]$status = 200) {
    $json = ConvertTo-Json -InputObject $obj -Depth 6 -Compress
    Send-Bytes $ctx ($Utf8.GetBytes($json)) 'application/json; charset=utf-8' $status
}

function Send-Error($ctx, [string]$code, [int]$status = 400) {
    Send-Json $ctx @{ error = $code } $status
}

function Get-Root([string]$idx) {
    $i = 0
    if (-not [int]::TryParse($idx, [ref]$i) -or $i -lt 0 -or $i -ge $Roots.Count) { throw 'badroot' }
    return $Roots[$i]
}

# Resolve a root-relative path and make sure it stays inside the root.
function Resolve-SafePath($root, [string]$rel) {
    if (-not $rel) { $rel = '' }
    $rel = $rel.Replace('/', '\').Trim('\')
    if (-not $rel) { return $root.path }
    $full = [IO.Path]::GetFullPath([IO.Path]::Combine($root.path, $rel))
    if (-not $full.StartsWith($root.path, [StringComparison]::OrdinalIgnoreCase)) { throw 'denied' }
    $chk = $full.TrimEnd('\') + '\'
    if ($chk.StartsWith($AppDir, [StringComparison]::OrdinalIgnoreCase)) { throw 'denied' }
    return $full
}

function Get-RelPath($root, [string]$full) {
    return $full.Substring($root.path.Length).Replace('\', '/')
}

function ConvertTo-Item($root, $fsi, [bool]$isDir) {
    $o = [ordered]@{
        name = $fsi.Name
        rel  = (Get-RelPath $root $fsi.FullName)
        dir  = $isDir
        time = $fsi.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
    }
    if (-not $isDir) { $o.size = $fsi.Length }
    return $o
}

function Test-Hidden($fsi) {
    return [bool]($fsi.Attributes -band [IO.FileAttributes]::Hidden)
}

# ---------- handlers ----------
$StaticTypes = @{
    '.html' = 'text/html; charset=utf-8'; '.js' = 'text/javascript; charset=utf-8'
    '.webmanifest' = 'application/manifest+json'; '.json' = 'application/json'
    '.png' = 'image/png'; '.svg' = 'image/svg+xml'; '.ico' = 'image/x-icon'
}
function Send-Static($ctx, [string]$path) {
    if ($path -eq '/') { $path = '/index.html' }
    $rel = $path.TrimStart('/').Replace('/', '\')
    if ($rel -match '\.\.') { return $false }
    $full = Join-Path $WebDir $rel
    $ext = [IO.Path]::GetExtension($full).ToLower()
    if (-not $StaticTypes.ContainsKey($ext) -or -not (Test-Path -LiteralPath $full -PathType Leaf)) { return $false }
    if ($ext -eq '.html') { $ctx.Response.AddHeader('X-Frame-Options', 'DENY') }
    Send-Bytes $ctx ([IO.File]::ReadAllBytes($full)) $StaticTypes[$ext]
    return $true
}

function Invoke-List($ctx) {
    $q = Get-Query $ctx
    $root = Get-Root $q['root']
    $full = Resolve-SafePath $root $q['path']
    $di = New-Object IO.DirectoryInfo($full)
    if (-not $di.Exists) { throw 'notfound' }
    $dirs = New-Object System.Collections.ArrayList
    $files = New-Object System.Collections.ArrayList
    try { $entries = $di.GetFileSystemInfos() } catch { throw 'denied' }
    foreach ($e in $entries) {
        if (Test-Hidden $e) { continue }
        if ($e.Attributes -band [IO.FileAttributes]::Directory) {
            if (($e.FullName.TrimEnd('\') + '\').Equals($AppDir, [StringComparison]::OrdinalIgnoreCase)) { continue }
            [void]$dirs.Add((ConvertTo-Item $root $e $true))
        } else {
            [void]$files.Add((ConvertTo-Item $root $e $false))
        }
    }
    $dirs = @($dirs | Sort-Object { $_.name })
    $files = @($files | Sort-Object { $_.name })
    Send-Json $ctx @{ root = $q['root']; path = (Get-RelPath $root ($full.TrimEnd('\') + '\')).TrimEnd('/'); items = @($dirs + $files) }
}

function Invoke-Search($ctx) {
    $q = Get-Query $ctx
    $root = Get-Root $q['root']
    $full = Resolve-SafePath $root $q['path']
    $terms = @(([string]$q['q']).Split(@(' ', "`t"), [StringSplitOptions]::RemoveEmptyEntries))
    if ($terms.Count -eq 0) { throw 'noquery' }
    $r = [PhoneSearch]::Find($full, [string[]]$terms, $AppDir, 300, 25)
    $items = New-Object System.Collections.ArrayList
    foreach ($e in $r.Items) {
        $isDir = [bool]($e.Attributes -band [IO.FileAttributes]::Directory)
        [void]$items.Add((ConvertTo-Item $root $e $isDir))
    }
    Send-Json $ctx @{ items = @($items); truncated = $r.Truncated }
}

function Invoke-File($ctx) {
    $q = Get-Query $ctx
    $root = Get-Root $q['root']
    $full = Resolve-SafePath $root $q['path']
    $fi = New-Object IO.FileInfo($full)
    if (-not $fi.Exists) { throw 'notfound' }
    $res = $ctx.Response
    Add-CommonHeaders $ctx
    $res.ContentType = [System.Web.MimeMapping]::GetMimeMapping($fi.Name)
    $disp = 'inline'
    if ($q['dl'] -eq '1') { $disp = 'attachment' }
    $res.AddHeader('Content-Disposition', "$disp; filename*=UTF-8''" + [Uri]::EscapeDataString($fi.Name))
    $res.AddHeader('Content-Security-Policy', 'sandbox')
    $fs = New-Object IO.FileStream($full, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $res.ContentLength64 = $fs.Length
        $fs.CopyTo($res.OutputStream, 262144)
    } finally { $fs.Dispose() }
    Write-Log "download  $full"
}

function Add-ZipFile($zip, [string]$path, [string]$entryName) {
    $entry = $zip.CreateEntry($entryName.Replace('\', '/'), [IO.Compression.CompressionLevel]::Fastest)
    try { $entry.LastWriteTime = (Get-Item -LiteralPath $path).LastWriteTime } catch {}
    $src = New-Object IO.FileStream($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    $dst = $entry.Open()
    try { $src.CopyTo($dst, 262144) } finally { $dst.Dispose(); $src.Dispose() }
}

function Invoke-Zip($ctx) {
    $q = Get-Query $ctx
    $root = Get-Root $q['root']
    $paths = $q.GetValues('p')
    if (-not $paths -or $paths.Count -eq 0) { throw 'noitems' }
    $targets = @()
    foreach ($p in $paths) {
        $full = Resolve-SafePath $root $p
        if (-not (Test-Path -LiteralPath $full)) { throw 'notfound' }
        $targets += $full
    }
    $res = $ctx.Response
    Add-CommonHeaders $ctx
    $res.ContentType = 'application/zip'
    $name = 'files_' + (Get-Date -Format 'yyyyMMdd_HHmm') + '.zip'
    $res.AddHeader('Content-Disposition', "attachment; filename*=UTF-8''" + [Uri]::EscapeDataString($name))
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('phonezip_' + [guid]::NewGuid().ToString('N') + '.zip')
    $zfs = New-Object IO.FileStream($tmp, [IO.FileMode]::CreateNew)
    $zip = New-Object IO.Compression.ZipArchive($zfs, [IO.Compression.ZipArchiveMode]::Create, $false)
    try {
        foreach ($t in $targets) {
            if (Test-Path -LiteralPath $t -PathType Container) {
                $parent = (Split-Path $t.TrimEnd('\') -Parent).TrimEnd('\') + '\'
                foreach ($f in [IO.Directory]::EnumerateFiles($t, '*', [IO.SearchOption]::AllDirectories)) {
                    try {
                        $chk = (Split-Path $f -Parent).TrimEnd('\') + '\'
                        if ($chk.StartsWith($AppDir, [StringComparison]::OrdinalIgnoreCase)) { continue }
                        Add-ZipFile $zip $f $f.Substring($parent.Length)
                    } catch { Write-Log "zip skip  $f  $($_.Exception.Message)" }
                }
            } else {
                Add-ZipFile $zip $t (Split-Path $t -Leaf)
            }
        }
        $zip.Dispose()
        $zfs = New-Object IO.FileStream($tmp, [IO.FileMode]::Open, [IO.FileAccess]::Read)
        $res.ContentLength64 = $zfs.Length
        $zfs.CopyTo($res.OutputStream, 262144)
    } finally {
        $zip.Dispose(); $zfs.Dispose()
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
    Write-Log ("zip  " + ($targets -join ' | '))
}

function Invoke-Request($ctx) {
    $req = $ctx.Request
    $path = $req.Url.AbsolutePath
    $method = $req.HttpMethod

    if (-not (Test-ClientAllowed $ctx)) {
        Write-Log "blocked  $($req.RemoteEndPoint)"
        Send-Error $ctx 'forbidden' 403; return
    }

    # CORS preflight from the GitHub Pages app
    if ($method -eq 'OPTIONS') {
        $res = $ctx.Response
        $origin = $req.Headers['Origin']
        if ($origin -and ($AllowedOrigins -contains $origin.TrimEnd('/'))) {
            $res.AddHeader('Access-Control-Allow-Origin', $origin)
            $res.AddHeader('Vary', 'Origin')
            $res.AddHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
            $res.AddHeader('Access-Control-Allow-Headers', 'Authorization, Content-Type')
            $res.AddHeader('Access-Control-Allow-Private-Network', 'true')
            $res.AddHeader('Access-Control-Max-Age', '600')
            $res.StatusCode = 204
        } else {
            $res.StatusCode = 403
        }
        return
    }

    if (-not $path.StartsWith('/api/')) {
        if ($method -eq 'GET' -and (Send-Static $ctx $path)) { return }
        Send-Error $ctx 'notfound' 404; return
    }

    if ($path -eq '/api/ping') { Send-Json $ctx @{ ok = $true; host = $env:COMPUTERNAME }; return }

    if ($path -eq '/api/login' -and $method -eq 'POST') {
        if ((Get-Date) -lt $script:LockUntil) { Send-Error $ctx 'locked' 429; return }
        $body = Read-Body $ctx
        if ($body -and (Test-Password ([string]$body.password))) {
            $script:FailCount = 0
            $tok = New-Token
            $Sessions[(Get-TokenHash $tok)] = (Get-Date).AddHours($SessionHours)
            Save-Sessions
            Write-Log "login ok  $($req.RemoteEndPoint)"
            Send-Json $ctx @{ ok = $true; token = $tok }
        } else {
            $script:FailCount++
            Write-Log "login FAIL ($script:FailCount)  $($req.RemoteEndPoint)"
            if ($script:FailCount -ge 5) { $script:LockUntil = (Get-Date).AddMinutes(10); $script:FailCount = 0 }
            Start-Sleep -Milliseconds 800
            Send-Error $ctx 'badpassword' 401
        }
        return
    }

    if (-not (Test-Session $ctx)) { Send-Error $ctx 'auth' 401; return }

    switch ($path) {
        '/api/logout' {
            $tok = Get-RequestToken $ctx
            if ($tok) { $Sessions.Remove((Get-TokenHash $tok)); Save-Sessions }
            Send-Json $ctx @{ ok = $true }
        }
        '/api/roots' {
            $list = @()
            for ($i = 0; $i -lt $Roots.Count; $i++) { $list += @{ id = $i; name = $Roots[$i].name } }
            $up = (Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
            Send-Json $ctx @{ roots = $list; host = $env:COMPUTERNAME; uptimeMin = [int]$up.TotalMinutes }
        }
        '/api/list'   { Invoke-List $ctx }
        '/api/search' { Invoke-Search $ctx }
        '/api/file'   { Invoke-File $ctx }
        '/api/zip'    { Invoke-Zip $ctx }
        '/api/power' {
            if ($method -ne 'POST') { Send-Error $ctx 'method' 405; break }
            $body = Read-Body $ctx
            $a = [string]$body.action
            if ($a -ne 'sleep' -and $a -ne 'shutdown') { Send-Error $ctx 'badaction'; break }
            $script:PendingPower = $a
            Write-Log "power  $a"
            Send-Json $ctx @{ ok = $true }
        }
        default { Send-Error $ctx 'notfound' 404 }
    }
}

function Invoke-PendingPower {
    $a = $script:PendingPower
    $script:PendingPower = $null
    if ($a -eq 'sleep') {
        Start-Sleep -Seconds 2
        [void][System.Windows.Forms.Application]::SetSuspendState([System.Windows.Forms.PowerState]::Suspend, $false, $false)
    } elseif ($a -eq 'shutdown') {
        & shutdown.exe /s /t 10 /c "Remote shutdown from phone"
    }
}

# When this script or the config changes, exit so run.ps1 restarts the new version.
$WatchFiles = @((Join-Path $AppDir 'server.ps1'), $ConfigPath)
$WatchStamp = ($WatchFiles | ForEach-Object { (Get-Item -LiteralPath $_).LastWriteTimeUtc.Ticks }) -join ','
function Test-Changed {
    try { $now = ($WatchFiles | ForEach-Object { (Get-Item -LiteralPath $_).LastWriteTimeUtc.Ticks }) -join ',' } catch { return $false }
    return ($now -ne $WatchStamp)
}

# ---------- main loop ----------
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://${Bind}:$Port/")
$listener.Start()
Write-Log "started  http://${Bind}:$Port/  roots=$($Roots.Count)  origins=$($AllowedOrigins -join ',')"

$pending = $listener.GetContextAsync()
while ($listener.IsListening) {
    if (-not $pending.Wait(3000)) {
        if (Test-Changed) { Write-Log 'files changed - restarting'; $listener.Stop(); exit 0 }
        continue
    }
    try { $ctx = $pending.Result } catch { Write-Log "GetContext failed: $($_.Exception.Message)"; Start-Sleep -Seconds 1; $pending = $listener.GetContextAsync(); continue }
    $pending = $listener.GetContextAsync()
    try {
        Invoke-Request $ctx
    } catch {
        $msg = [string]$_.Exception.Message
        $known = @('badroot', 'denied', 'notfound', 'noquery', 'noitems')
        try {
            if ($known -contains $msg) { Send-Error $ctx $msg 400 }
            else { Write-Log "error  $($ctx.Request.Url.AbsolutePath)  $msg"; Send-Error $ctx 'server' 500 }
        } catch {}
    } finally {
        try { $ctx.Response.Close() } catch {}
    }
    if ($script:PendingPower) { Invoke-PendingPower }
}
