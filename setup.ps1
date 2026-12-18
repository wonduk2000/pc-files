#requires -RunAsAdministrator
# 폰자료앱 설치: 설정 파일 생성, 비밀번호 지정, PC 시작 시 자동 실행 등록
$ErrorActionPreference = 'Stop'
$AppDir   = $PSScriptRoot
$CfgPath  = Join-Path $AppDir 'config.json'
$TaskName = 'PhoneFileServer'
$Utf8     = New-Object System.Text.UTF8Encoding($false)

Write-Host ''
Write-Host '=== 폰자료앱 설치 ===' -ForegroundColor Cyan

# 1) 설정 파일
if (Test-Path $CfgPath) {
    $cfg = [IO.File]::ReadAllText($CfgPath, $Utf8) | ConvertFrom-Json
    Write-Host "기존 설정 파일을 사용합니다: $CfgPath"
} else {
    $roots = @(@{ name = '바탕화면'; path = [Environment]::GetFolderPath('Desktop') })
    foreach ($d in 'D', 'E') { if (Test-Path "${d}:\") { $roots += @{ name = "$d 드라이브"; path = "${d}:\" } } }
    $roots += @{ name = 'C 드라이브'; path = 'C:\' }
    $cfg = [pscustomobject]@{
        port               = 8765
        bind               = '+'
        allowTailnetDirect = $false
        sessionHours       = 720
        allowedOrigins     = @()
        roots              = $roots
        passwordHash       = ''
    }
    Write-Host '새 설정 파일을 만듭니다. (보여줄 폴더는 나중에 config.json의 roots에서 바꿀 수 있습니다)'
}
# GitHub Pages 앱 주소에서 오는 요청 허용
$pagesFile = Join-Path $AppDir 'pages-origin.txt'
if (Test-Path $pagesFile) {
    $origin = ([IO.File]::ReadAllText($pagesFile, $Utf8)).Trim()
    $list = @($cfg.allowedOrigins | Where-Object { $_ })
    if ($list -notcontains $origin) { $list += $origin }
    $cfg | Add-Member -NotePropertyName allowedOrigins -NotePropertyValue $list -Force
}

# 2) 비밀번호
$setPw = $true
if ($cfg.passwordHash) {
    $ans = Read-Host '비밀번호가 이미 있습니다. 바꿀까요? (y/N)'
    $setPw = ($ans -eq 'y' -or $ans -eq 'Y')
}
if ($setPw) {
    while ($true) {
        $p1 = Read-Host '앱 로그인 비밀번호 (8자 이상)' -AsSecureString
        $p2 = Read-Host '한 번 더 입력' -AsSecureString
        $s1 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($p1))
        $s2 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($p2))
        if ($s1 -ne $s2) { Write-Host '두 비밀번호가 다릅니다.' -ForegroundColor Yellow; continue }
        if ($s1.Length -lt 8) { Write-Host '8자 이상으로 해 주세요.' -ForegroundColor Yellow; continue }
        break
    }
    $salt = New-Object byte[] 16
    (New-Object Security.Cryptography.RNGCryptoServiceProvider).GetBytes($salt)
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes($s1, $salt, 100000)
    $hash = [Convert]::ToBase64String($salt) + ':' + [Convert]::ToBase64String($kdf.GetBytes(32))
    $s1 = $null; $s2 = $null
    $cfg | Add-Member -NotePropertyName passwordHash -NotePropertyValue $hash -Force
}
[IO.File]::WriteAllText($CfgPath, ($cfg | ConvertTo-Json -Depth 5), $Utf8)
Write-Host '설정 저장 완료' -ForegroundColor Green

# 3) 자동 실행 작업 등록 (PC가 켜지면 로그인 전에도 실행)
$server = Join-Path $AppDir 'run.ps1'
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match '(run|server)\.ps1' -and $_.CommandLine -match [regex]::Escape($AppDir) } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$server`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description '휴대폰 자료 전송 앱 (폰자료앱)' | Out-Null
Start-ScheduledTask -TaskName $TaskName
Write-Host "자동 실행 등록 및 시작 완료 (작업 이름: $TaskName)" -ForegroundColor Green

# 4) 빠른 시작 끄기 (완전 종료 상태에서 WOL이 안 되는 원인)
$fs = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name HiberbootEnabled -ErrorAction SilentlyContinue).HiberbootEnabled
if ($fs -eq 1) {
    $ans = Read-Host '"빠른 시작"이 켜져 있습니다. 원격 켜기(WOL)가 잘 되도록 끌까요? 부팅이 몇 초 느려질 수 있습니다. (Y/n)'
    if ($ans -ne 'n' -and $ans -ne 'N') {
        Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name HiberbootEnabled -Value 0
        Write-Host '빠른 시작을 껐습니다.' -ForegroundColor Green
    }
}

# 5) 동작 확인
Start-Sleep -Seconds 4
try {
    $r = Invoke-WebRequest -Uri "http://localhost:$($cfg.port)/" -UseBasicParsing -TimeoutSec 5
    Write-Host "앱 서버 동작 확인 OK (http://localhost:$($cfg.port)/)" -ForegroundColor Green
} catch {
    Write-Host "앱 서버 응답이 없습니다. $AppDir\server.log 를 확인하세요." -ForegroundColor Yellow
}

Write-Host ''
Write-Host '다음 단계: Tailscale 설치 후, 관리자 PowerShell 에서 아래 명령 한 번 실행' -ForegroundColor Cyan
Write-Host "    tailscale serve --bg $($cfg.port)"
Write-Host '그 다음 휴대폰에서 https://<PC이름>.<tailnet이름>.ts.net 으로 접속하면 됩니다.'
Write-Host '(자세한 내용은 사용설명서.md 참고)'
Write-Host ''
