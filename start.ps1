# ==============================================================================
# KHANG CLOUD - WINDOWS RDP ULTRA-RESILIENT NODE (5-LAYER RESCUE ARCHITECTURE)
# Fast Auto-Login | fSingleSessionPerUser=1 | CPU Priority Guard | Tailscale
# OpenSSH (Tailscale + optional ngrok/cloudflared) | Independent Telegram Bot
# Auto-Open Firefox Default Apps | Auto-Install ChatGPT (msstore) | Auto-Backup
# ==============================================================================

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ------------------------------------------------------------------------------
# 0. CAU HINH BIEN MOI TRUONG & AN SECRET TRONG LOG GITHUB ACTIONS
# ------------------------------------------------------------------------------
$scriptDir = $PSScriptRoot
$user = if ($env:RDP_USER -and $env:RDP_USER.Trim() -ne '') { $env:RDP_USER.Trim() } else { 'khangmc' }
$repoName = if ($env:REPO_NAME -and $env:REPO_NAME.Trim() -ne '') { $env:REPO_NAME.Trim() } else { 'unknown' }
$runNumber = if ($env:RUN_NUMBER -and $env:RUN_NUMBER.Trim() -ne '') { $env:RUN_NUMBER.Trim() } else { 'N/A' }
$runId = if ($env:RUN_ID -and $env:RUN_ID.Trim() -ne '') { $env:RUN_ID.Trim() } else { 'N/A' }

$tsKey = if ($env:INPUT_TS_KEY -and $env:INPUT_TS_KEY.Trim() -ne '') {
    $env:INPUT_TS_KEY.Trim()
} elseif ($env:SECRET_TS_KEY -and $env:SECRET_TS_KEY.Trim() -ne '') {
    $env:SECRET_TS_KEY.Trim()
} elseif ($env:TAILSCALE_KEY -and $env:TAILSCALE_KEY.Trim() -ne '') {
    $env:TAILSCALE_KEY.Trim()
} else { '' }

$tsRequestedHostname = if ($env:TS_HOSTNAME -and $env:TS_HOSTNAME.Trim() -ne '') {
    ($env:TS_HOSTNAME.Trim() -replace '[^a-zA-Z0-9\-]', '-').Trim('-')
} else { 'windows-test' }
if (-not $tsRequestedHostname) { $tsRequestedHostname = 'windows-test' }

$pass = if ($env:INPUT_RDP_PASS -and $env:INPUT_RDP_PASS.Trim() -ne '') {
    $env:INPUT_RDP_PASS.Trim()
} elseif ($env:SECRET_RDP_PASS -and $env:SECRET_RDP_PASS.Trim() -ne '') {
    $env:SECRET_RDP_PASS.Trim()
} elseif ($env:RDP_PASS -and $env:RDP_PASS.Trim() -ne '') {
    $env:RDP_PASS.Trim()
} else {
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789@#!'
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $bytes = New-Object byte[] 14
    $rng.GetBytes($bytes)
    $rng.Dispose()
    -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
}

$tgToken = if ($env:TELEGRAM_BOT_TOKEN) { $env:TELEGRAM_BOT_TOKEN.Trim() } else { '' }
$tgChatId = if ($env:TELEGRAM_CHAT_ID) { $env:TELEGRAM_CHAT_ID.Trim() } else { '' }
$sshPubKey = if ($env:SSH_PUBLIC_KEY) { $env:SSH_PUBLIC_KEY.Trim() } else { '' }
$ngrokToken = if ($env:NGROK_AUTHTOKEN) { $env:NGROK_AUTHTOKEN.Trim() } else { '' }
$rcloneB64 = if ($env:RCLONE_CONFIG_BASE64) { $env:RCLONE_CONFIG_BASE64.Trim() } else { '' }
$rcloneRemote = if ($env:RCLONE_REMOTE -and $env:RCLONE_REMOTE.Trim() -ne '') { $env:RCLONE_REMOTE.Trim() } else { 'gdrive:RDP_Backups' }
$backupPass = if ($env:BACKUP_PASS) { $env:BACKUP_PASS } else { '' }
$autoBackupMin = 0
if ($env:AUTO_BACKUP_MINUTES -match '^\d+$') { $autoBackupMin = [int]$env:AUTO_BACKUP_MINUTES }

# Che tat ca secret trong GitHub Actions log
foreach ($secretVal in @($pass, $tsKey, $tgToken, $tgChatId, $ngrokToken, $rcloneB64, $backupPass)) {
    if ($secretVal -and $secretVal.Length -ge 4) {
        Write-Host "::add-mask::$secretVal"
    }
}

$sessionStartUtc = [DateTime]::UtcNow
$sessionDurationSec = 21600
$sessionEndUtc = $sessionStartUtc.AddSeconds($sessionDurationSec)
$sessionStartUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$sessionEndUnix = [DateTimeOffset]::new($sessionEndUtc, [TimeSpan]::Zero).ToUnixTimeSeconds()
$vnOffset = [TimeSpan]::FromHours(7)
$startVnStr = $sessionStartUtc.Add($vnOffset).ToString('HH:mm:ss dd/MM/yyyy')
$endVnStr = $sessionEndUtc.Add($vnOffset).ToString('HH:mm:ss dd/MM/yyyy')

# Thu muc tam dung chung (KHONG ghi bat ky file txt nao vao repo)
$stateDir = Join-Path $env:TEMP ("rdp_node_" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
$statusFile = Join-Path $stateDir 'status.json'
$resetTunnelsFlag = Join-Path $stateDir 'reset_tunnels.flag'
$stopBotFlag = Join-Path $stateDir 'stop_bot.flag'
$chatgptStatusFile = Join-Path $stateDir 'chatgpt_status.txt'
$firefoxUriFile = Join-Path $stateDir 'firefox_uri.txt'
$boreDir = Join-Path $stateDir 'bore'
$boreExe = Join-Path $boreDir 'bore.exe'
$boreOutLog = Join-Path $stateDir 'bore_out.tmp'
$boreErrLog = Join-Path $stateDir 'bore_err.tmp'
$cfDir = Join-Path $stateDir 'cloudflared'
$cfExe = Join-Path $cfDir 'cloudflared.exe'
$cfLog = Join-Path $stateDir 'cloudflared.tmp'
$ngrokDir = Join-Path $stateDir 'ngrok'
$ngrokExe = Join-Path $ngrokDir 'ngrok.exe'

# Trang thai dung chung
$script:tsExe = $null
$script:tsIp = 'Chua ket noi'
$script:tsHostname = $tsRequestedHostname
$script:tsDnsName = ''
$script:tsState = 'Unknown'
$script:tsOnline = $false
$script:tsResetCount = 0
$script:boreProc = $null
$script:borePort = $null
$script:boreStartedAt = [DateTime]::MinValue
$script:ngrokProc = $null
$script:ngrokAddr = $null
$script:cfProc = $null
$script:cfUrl = $null
$script:sshReady = $false
$script:botProc = $null
$script:autoLoginStatus = 'Chua kich hoat'
$script:firefoxUri = 'ms-settings:defaultapps'
$script:lastBackup = 'Chua co'

# ------------------------------------------------------------------------------
# HELPER FUNCTIONS (TIMEOUT-SAFE, ANTI-DEADLOCK)
# ------------------------------------------------------------------------------
function Escape-Html([string]$text) {
    if ($null -eq $text) { return '' }
    return [System.Net.WebUtility]::HtmlEncode($text)
}

function Send-Telegram([string]$htmlMessage) {
    if (-not $tgToken -or -not $tgChatId) { return $false }
    $uri = "https://api.telegram.org/bot$tgToken/sendMessage"
    $payload = @{
        chat_id                  = $tgChatId
        text                     = $htmlMessage
        parse_mode               = 'HTML'
        disable_web_page_preview = $true
    } | ConvertTo-Json -Depth 4

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
            $resp = Invoke-RestMethod -Uri $uri -Method Post -Body $bodyBytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 15 -ErrorAction Stop
            if ($resp.ok) { return $true }
        } catch {
            if ($attempt -lt 3) { Start-Sleep -Seconds (2 * $attempt) }
        }
    }
    return $false
}

function Invoke-ProcessWithTimeout([string]$filePath, [string[]]$arguments, [int]$timeoutSec = 25) {
    $result = [PSCustomObject]@{ ExitCode = -1; StdOut = ''; StdErr = ''; TimedOut = $false }
    $p = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $filePath
        $psi.Arguments = ($arguments | ForEach-Object {
            if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
        }) -join ' '
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true

        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()

        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()

        if (-not $p.WaitForExit($timeoutSec * 1000)) {
            $result.TimedOut = $true
            try { $p.Kill($true) } catch { try { $p.Kill() } catch {} }
            return $result
        }
        $p.WaitForExit()
        if ($outTask.Wait(3000)) { $result.StdOut = $outTask.Result }
        if ($errTask.Wait(3000)) { $result.StdErr = $errTask.Result }
        $result.ExitCode = $p.ExitCode
    } catch {
        $result.StdErr = $_.Exception.Message
    } finally {
        if ($p) { try { $p.Dispose() } catch {} }
    }
    return $result
}

function Read-SharedFile([string]$path) {
    if (-not (Test-Path $path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
            return $sr.ReadToEnd()
        } finally { $fs.Dispose() }
    } catch { return '' }
}

function Strip-Ansi([string]$text) {
    if (-not $text) { return '' }
    return ($text -replace '\x1B\[[0-9;?]*[ -/]*[@-~]', '')
}

function Test-LocalPort([int]$port) {
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect('127.0.0.1', $port, $null, $null)
        $connected = $ar.AsyncWaitHandle.WaitOne(1200, $false)
        if ($connected) { $client.EndConnect($ar); $client.Close(); return $true }
        $client.Close()
    } catch {}
    return $false
}

function Save-SharedStatus {
    $obj = @{
        tsIp       = $script:tsIp
        tsHostname = $script:tsHostname
        tsDnsName  = $script:tsDnsName
        tsState    = $script:tsState
        tsOnline   = $script:tsOnline
        borePort   = $script:borePort
        ngrokAddr  = $script:ngrokAddr
        cfUrl      = $script:cfUrl
        sshReady   = $script:sshReady
        lastBackup = $script:lastBackup
        updatedUtc = [DateTime]::UtcNow.ToString('o')
    }
    try {
        $tmpFile = "$statusFile.tmp"
        ($obj | ConvertTo-Json -Compress) | Set-Content -Path $tmpFile -Encoding UTF8 -Force
        Move-Item -Path $tmpFile -Destination $statusFile -Force -ErrorAction SilentlyContinue
    } catch {}
}

function Tune-ProcessPriorities {
    # Uu tien CPU cho dich vu song con de du CPU 100% van phan hoi
    foreach ($name in @('tailscaled', 'sshd', 'Runner.Listener', 'Runner.Worker')) {
        Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
            try { $_.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::AboveNormal } catch {}
        }
    }
    if ($script:botProc -and -not $script:botProc.HasExited) {
        try { $script:botProc.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::AboveNormal } catch {}
    }
    # Ha uu tien cho app nen dong / nen video de khong bao gio bop nghet VM
    foreach ($name in @('mpv', 'ffmpeg')) {
        Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
            try { $_.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal } catch {}
        }
    }
}

# ------------------------------------------------------------------------------
# 1. TOI UU HE THONG, DICH VU NEN, RDP, FIREWALL & SMB/WINRM TREN TAILSCALE
# ------------------------------------------------------------------------------
function Configure-PowerAndRdp {
    # Tat che do sleep / hibernate
    powercfg /change standby-timeout-ac 0 *>$null
    powercfg /change standby-timeout-dc 0 *>$null
    powercfg /change hibernate-timeout-ac 0 *>$null
    powercfg /change monitor-timeout-ac 0 *>$null
    powercfg /hibernate off *>$null

    # Tat dich vu ngam ngon CPU/IO khong can thiet tren server RDP
    foreach ($svcName in @('SysMain', 'WSearch', 'DiagTrack', 'wuauserv')) {
        [void](Invoke-ProcessWithTimeout 'sc.exe' @('stop', $svcName) 8)
        [void](Invoke-ProcessWithTimeout 'sc.exe' @('config', $svcName, 'start=', 'disabled') 8)
    }

    # Bat RDP, tat NLA, KHOA fSingleSessionPerUser=1 de tranh mo 2 phien khangmc chiem kin 2 slot
    reg add 'HKLM\System\CurrentControlSet\Control\Terminal Server' /v 'fDenyTSConnections' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\System\CurrentControlSet\Control\Terminal Server' /v 'fSingleSessionPerUser' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' /v 'UserAuthentication' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' /v 'SecurityLayer' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' /v 'fPromptForPassword' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'fPromptForPassword' /t REG_DWORD /d 0 /f *>$null

    # Keepalive & giu phien khi rot mang tam thoi
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'KeepAliveEnable' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'KeepAliveInterval' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'MaxDisconnectionTime' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'MaxIdleTime' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'MaxConnectionTime' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' /v 'fResetBroken' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'fResetBroken' /t REG_DWORD /d 0 /f *>$null

    # Toi uu mau & FPS (khong dung hieu ung nang tren may khong GPU)
    reg add 'HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' /v 'ColorDepth' /t REG_DWORD /d 3 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'ColorDepth' /t REG_DWORD /d 3 /f *>$null
    reg add 'HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations' /v 'DWMFRAMEINTERVAL' /t REG_DWORD /d 15 /f *>$null

    # Cho phep local admin (khangmc/runneradmin) keo file qua SMB C$/D$ CHI tren mang noi bo Tailscale
    reg add 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' /v 'LocalAccountTokenFilterPolicy' /t REG_DWORD /d 1 /f *>$null
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('config', 'LanmanServer', 'start=', 'auto') 8)
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('start', 'LanmanServer') 8)
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('config', 'WinRM', 'start=', 'auto') 8)
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('start', 'WinRM') 8)

    # Firewall: RDP 3389
    Enable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue
    netsh advfirewall firewall set rule group="remote desktop" new enable=Yes *>$null
    if (-not (Get-NetFirewallRule -Name 'Allow-RDP-3389-TCP' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'Allow-RDP-3389-TCP' -DisplayName 'Allow RDP 3389 TCP' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 3389 -Profile Any -ErrorAction SilentlyContinue | Out-Null
    }
    if (-not (Get-NetFirewallRule -Name 'Allow-RDP-3389-UDP' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'Allow-RDP-3389-UDP' -DisplayName 'Allow RDP 3389 UDP' -Direction Inbound -Action Allow -Protocol UDP -LocalPort 3389 -Profile Any -ErrorAction SilentlyContinue | Out-Null
    }

    # Cau hinh tu khoi dong lai TermService neu crash
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('config', 'TermService', 'start=', 'auto') 8)
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('failure', 'TermService', 'reset=', '0', 'actions=', 'restart/3000/restart/3000/restart/3000') 8)
}

# ------------------------------------------------------------------------------
# 2. TAO USER, AUTO-LOGIN NHANH & AUTO MO DEFAULT APPS CHO FIREFOX
# ------------------------------------------------------------------------------
function Ensure-FastUserProfile([string]$userName) {
    try {
        $localUser = Get-LocalUser -Name $userName -ErrorAction Stop
        $sid = $localUser.SID.Value
        $profilePath = "C:\Users\$userName"

        if (-not (Test-Path $profilePath)) {
            if (-not ('Win32.UserEnvProfile' -as [type])) {
                Add-Type -Namespace 'Win32' -Name 'UserEnvProfile' -MemberDefinition @'
[DllImport("userenv.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern int CreateProfile(string pszUserSid, string pszUserName, System.Text.StringBuilder pszProfilePath, uint cchProfilePath);
'@ -ErrorAction Stop
            }
            $sb = New-Object System.Text.StringBuilder 260
            $hr = [Win32.UserEnvProfile]::CreateProfile($sid, $userName, $sb, 260)
            if ($hr -eq 0 -or (Test-Path $profilePath)) {
                Write-Host "[PROFILE] Da tao san profile cho $userName (login nhanh)." -ForegroundColor Green
                return $true
            }
        } else { return $true }
    } catch {
        Write-Host "[PROFILE] Bo qua pre-create profile: $($_.Exception.Message)" -ForegroundColor Gray
    }
    return $false
}

function Resolve-FirefoxDefaultAppsUri {
    # Uu tien HKCU (registeredAppUser) roi toi HKLM (registeredAppMachine) theo tai lieu Microsoft Learn
    foreach ($entry in @(
        @{ Path = 'HKCU:\Software\RegisteredApplications'; Param = 'registeredAppUser' },
        @{ Path = 'HKLM:\Software\RegisteredApplications'; Param = 'registeredAppMachine' }
    )) {
        if (Test-Path $entry.Path) {
            $props = Get-ItemProperty -Path $entry.Path -ErrorAction SilentlyContinue
            if ($props) {
                $matchName = $props.PSObject.Properties |
                    Where-Object { $_.Name -notlike 'PS*' -and $_.Name -match 'Firefox' } |
                    Select-Object -ExpandProperty Name -First 1
                if ($matchName) {
                    $encoded = [Uri]::EscapeDataString($matchName)
                    return "ms-settings:defaultapps?$($entry.Param)=$encoded"
                }
            }
        }
    }
    return 'ms-settings:defaultapps'
}

function Install-FirefoxDefaultAppsStartupHook {
    $script:firefoxUri = Resolve-FirefoxDefaultAppsUri
    Set-Content -Path $firefoxUriFile -Value $script:firefoxUri -Encoding UTF8 -Force -ErrorAction SilentlyContinue

    $startupDir = 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp'
    $helperPs1 = Join-Path $env:ProgramData 'open_firefox_default.ps1'
    $launcherCmd = Join-Path $startupDir 'open_firefox_default.cmd'

    $psBody = @'
$ErrorActionPreference = 'SilentlyContinue'
$marker = Join-Path $env:LOCALAPPDATA '.firefox_default_opened'
if (Test-Path $marker) { exit 0 }

$uri = 'ms-settings:defaultapps'
foreach ($entry in @(
    @{ Path = 'HKCU:\Software\RegisteredApplications'; Param = 'registeredAppUser' },
    @{ Path = 'HKLM:\Software\RegisteredApplications'; Param = 'registeredAppMachine' }
)) {
    if (Test-Path $entry.Path) {
        $props = Get-ItemProperty -Path $entry.Path -ErrorAction SilentlyContinue
        if ($props) {
            $matchName = $props.PSObject.Properties |
                Where-Object { $_.Name -notlike 'PS*' -and $_.Name -match 'Firefox' } |
                Select-Object -ExpandProperty Name -First 1
            if ($matchName) {
                $uri = "ms-settings:defaultapps?$($entry.Param)=" + [Uri]::EscapeDataString($matchName)
                break
            }
        }
    }
}

Start-Sleep -Seconds 3
Start-Process $uri
Set-Content -Path $marker -Value (Get-Date -Format 'o') -Force
'@
    Set-Content -Path $helperPs1 -Value $psBody -Encoding UTF8 -Force -ErrorAction SilentlyContinue
    $cmdBody = "@echo off`r`nstart `"`" /min powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$helperPs1`"`r`n"
    Set-Content -Path $launcherCmd -Value $cmdBody -Encoding ASCII -Force -ErrorAction SilentlyContinue
    Write-Host "[FIREFOX] Default Apps URI: $script:firefoxUri (se tu mo khi dang nhap RDP)" -ForegroundColor Cyan
}

function Enable-FastAutoLogin([string]$userName, [string]$userPass) {
    $winlogonPs = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    Set-ItemProperty -Path $winlogonPs -Name 'AutoAdminLogon' -Value '1' -Type String -Force -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $winlogonPs -Name 'DefaultUserName' -Value $userName -Type String -Force -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $winlogonPs -Name 'DefaultPassword' -Value $userPass -Type String -Force -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $winlogonPs -Name 'DefaultDomainName' -Value '.' -Type String -Force -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $winlogonPs -Name 'ForceAutoLogon' -Value '1' -Type String -Force -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $winlogonPs -Name 'AutoLogonCount' -ErrorAction SilentlyContinue

    $sysPolicy = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
    Set-ItemProperty -Path $sysPolicy -Name 'EnableFirstLogonAnimation' -Value 0 -Type DWord -Force -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $sysPolicy -Name 'DisableCAD' -Value 1 -Type DWord -Force -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $sysPolicy -Name 'DontDisplayLastUserName' -Value 0 -Type DWord -Force -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $sysPolicy -Name 'LegalNoticeCaption' -Value '' -Type String -Force -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $sysPolicy -Name 'LegalNoticeText' -Value '' -Type String -Force -ErrorAction SilentlyContinue
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Personalization' /v 'NoLockScreen' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE' /v 'DisableVoice' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows\CloudContent' /v 'DisableWindowsConsumerFeatures' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows\CloudContent' /v 'DisableSoftLanding' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows\OOBE' /v 'DisablePrivacyExperience' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Edge' /v 'HideFirstRunExperience' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\SOFTWARE\Microsoft\ServerManager' /v 'DoNotOpenServerManagerAtLogon' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows\ServerManager' /v 'DoNotOpenAtLogon' /t REG_DWORD /d 1 /f *>$null

    # Xoa startup cu neu con
    $oldStartup = 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp\khang_first_login.cmd'
    if (Test-Path $oldStartup) { Remove-Item $oldStartup -Force -ErrorAction SilentlyContinue }

    $profileReady = Ensure-FastUserProfile $userName

    $hivesToTune = @(@{ Path = 'C:\Users\Default\NTUSER.DAT'; Key = 'HKU\KhangDefaultTemp' })
    $userHive = "C:\Users\$userName\NTUSER.DAT"
    if (Test-Path $userHive) { $hivesToTune += @{ Path = $userHive; Key = 'HKU\KhangUserTemp' } }
    foreach ($h in $hivesToTune) {
        if (Test-Path $h.Path) {
            try {
                reg load $h.Key $h.Path *>$null
                if ($LASTEXITCODE -eq 0) {
                    reg add "$($h.Key)\Control Panel\Desktop" /v 'MenuShowDelay' /t REG_SZ /d '0' /f *>$null
                    reg add "$($h.Key)\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects" /v 'VisualFXSetting' /t REG_DWORD /d 2 /f *>$null
                    reg add "$($h.Key)\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize" /v 'EnableTransparency' /t REG_DWORD /d 0 /f *>$null
                    reg add "$($h.Key)\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager" /v 'SubscribedContent-338388Enabled' /t REG_DWORD /d 0 /f *>$null
                    reg add "$($h.Key)\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager" /v 'SubscribedContent-310093Enabled' /t REG_DWORD /d 0 /f *>$null
                    reg add "$($h.Key)\Software\Microsoft\ServerManager" /v 'CheckedUnattendLaunchSetting' /t REG_DWORD /d 0 /f *>$null
                    [GC]::Collect()
                    [GC]::WaitForPendingFinalizers()
                    Start-Sleep -Milliseconds 300
                    reg unload $h.Key *>$null
                }
            } catch {}
        }
    }

    $script:autoLoginStatus = if ($profileReady) {
        'Bat (Profile tao san + 1 phien duy nhat + tat Transparency)'
    } else {
        'Bat (AutoAdminLogon + 1 phien duy nhat + tat Transparency)'
    }
}

Write-Host '[1/7] Cau hinh Power, Dich vu nen, RDP (1 phien) va Auto-Login nhanh...' -ForegroundColor Cyan
Configure-PowerAndRdp

$secPass = ConvertTo-SecureString $pass -AsPlainText -Force
foreach ($u in @($user, 'runneradmin')) {
    $existingUser = Get-LocalUser -Name $u -ErrorAction SilentlyContinue
    if ($existingUser) {
        Set-LocalUser -Name $u -Password $secPass -PasswordNeverExpires $true -AccountNeverExpires -ErrorAction SilentlyContinue
    } else {
        New-LocalUser -Name $u -Password $secPass -PasswordNeverExpires -AccountNeverExpires -ErrorAction SilentlyContinue | Out-Null
        if (-not (Get-LocalUser -Name $u -ErrorAction SilentlyContinue)) {
            net user $u "$pass" /add /expires:never /active:yes *>$null
        }
    }
    Set-LocalUser -Name $u -PasswordNeverExpires $true -AccountNeverExpires -ErrorAction SilentlyContinue
    Enable-LocalUser -Name $u -ErrorAction SilentlyContinue
    net user $u "$pass" /expires:never /active:yes *>$null
    net localgroup administrators $u /add *>$null
    net localgroup "Remote Desktop Users" $u /add *>$null
    $verifiedUser = Get-LocalUser -Name $u -ErrorAction SilentlyContinue
    Write-Host ("[USER] {0} ready: {1}" -f $u, ([bool]$verifiedUser)) -ForegroundColor ($(if ($verifiedUser) { 'Green' } else { 'Red' }))
}

Enable-FastAutoLogin $user $pass
Install-FirefoxDefaultAppsStartupHook
[void](Invoke-ProcessWithTimeout 'sc.exe' @('stop', 'TermService') 10)
Start-Sleep -Seconds 1
[void](Invoke-ProcessWithTimeout 'sc.exe' @('start', 'TermService') 10)
Start-Sleep -Seconds 2
Write-Host ("[1/7] RDP port 3389 listening: {0}" -f (Test-LocalPort 3389)) -ForegroundColor Green

# ------------------------------------------------------------------------------
# 3. TAILSCALE (RESCUE PATH 1 + SMB/WINRM/SSH CHI TREN INTERFACE TAILSCALE)
# ------------------------------------------------------------------------------
function Find-TailscaleExe {
    foreach ($candidate in @("${Env:ProgramFiles}\Tailscale\tailscale.exe", "${Env:ProgramFiles(x86)}\Tailscale\tailscale.exe")) {
        if (Test-Path $candidate) { return $candidate }
    }
    return $null
}

function Apply-TailscaleHardening {
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('config', 'Tailscale', 'start=', 'auto') 8)
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('failure', 'Tailscale', 'reset=', '0', 'actions=', 'restart/5000/restart/5000/restart/5000') 8)

    if (-not (Get-NetFirewallRule -Name 'Allow-Tailscale-UDP-41641' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'Allow-Tailscale-UDP-41641' -DisplayName 'Allow Tailscale UDP 41641' -Direction Inbound -Action Allow -Protocol UDP -LocalPort 41641 -Profile Any -ErrorAction SilentlyContinue | Out-Null
    }
    # Chi mo RDP/SMB/WinRM/SSH inbound qua interface Tailscale (an toan, khong lo ra internet cong khai)
    foreach ($rule in @(
        @{ Name = 'Allow-TS-RDP-3389'; Port = 3389; Proto = 'TCP'; Desc = 'Allow RDP on Tailscale' },
        @{ Name = 'Allow-TS-SMB-445'; Port = 445; Proto = 'TCP'; Desc = 'Allow SMB on Tailscale only' },
        @{ Name = 'Allow-TS-WinRM-5985'; Port = 5985; Proto = 'TCP'; Desc = 'Allow WinRM on Tailscale only' },
        @{ Name = 'Allow-TS-SSH-22'; Port = 22; Proto = 'TCP'; Desc = 'Allow SSH on Tailscale only' }
    )) {
        if (-not (Get-NetFirewallRule -Name $rule.Name -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -Name $rule.Name -DisplayName $rule.Desc -Direction Inbound -Action Allow -Protocol $rule.Proto -LocalPort $rule.Port -InterfaceAlias 'Tailscale' -Profile Any -ErrorAction SilentlyContinue | Out-Null
        }
    }

    try {
        Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceAlias -like '*Tailscale*' } | ForEach-Object {
            if ($_.NetworkCategory -ne 'Private') {
                Set-NetConnectionProfile -InterfaceIndex $_.InterfaceIndex -NetworkCategory Private -ErrorAction SilentlyContinue
            }
        }
    } catch {}
}

function Wait-TailscaleServiceRunning([int]$timeoutSec = 25) {
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
        $svc = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') { return $true }
        [void](Invoke-ProcessWithTimeout 'sc.exe' @('start', 'Tailscale') 8)
        Start-Sleep -Seconds 2
    }
    return $false
}

function Stop-TailscaleServiceSafe {
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('stop', 'Tailscale') 10)
    Start-Sleep -Seconds 2
    Get-Process -Name 'tailscaled', 'tailscale-ipn' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
}

function Update-TailscaleStatus {
    if (-not $script:tsExe -or -not (Test-Path $script:tsExe)) { $script:tsExe = Find-TailscaleExe }
    $svc = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
    if (-not $svc -or $svc.Status -ne 'Running') {
        $script:tsState = if ($svc) { "Service:$($svc.Status)" } else { 'ServiceMissing' }
        $script:tsOnline = $false
        return $false
    }
    if (-not $script:tsExe) {
        $script:tsState = 'ExeMissing'
        $script:tsOnline = $false
        return $false
    }
    $res = Invoke-ProcessWithTimeout $script:tsExe @('status', '--json') 12
    if ($res.TimedOut -or $res.ExitCode -ne 0 -or -not $res.StdOut) {
        $script:tsState = if ($res.TimedOut) { 'StatusTimeout' } else { 'StatusError' }
        $script:tsOnline = $false
        return $false
    }
    try {
        $st = $res.StdOut | ConvertFrom-Json -ErrorAction Stop
        $script:tsState = if ($st.BackendState) { [string]$st.BackendState } else { 'Unknown' }
        $script:tsOnline = [bool]($st.Self -and $st.Self.Online)
        if ($st.Self -and $st.Self.HostName) { $script:tsHostname = [string]$st.Self.HostName }
        if ($st.Self -and $st.Self.DNSName) { $script:tsDnsName = ([string]$st.Self.DNSName).TrimEnd('.') }
        if ($st.TailscaleIPs) {
            $v4 = $st.TailscaleIPs | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1
            if ($v4) { $script:tsIp = [string]$v4 }
        }
        return ($script:tsState -eq 'Running' -and $script:tsOnline -and ($script:tsIp -match '^\d+\.\d+\.\d+\.\d+$'))
    } catch {
        $script:tsState = 'ParseError'
        $script:tsOnline = $false
        return $false
    }
}

function Reset-Tailscale([string]$mode = 'soft', [string]$reason = 'manual') {
    $script:tsExe = Find-TailscaleExe
    if (-not $script:tsExe) { return [PSCustomObject]@{ Ok = $false; Detail = 'Khong tim thay tailscale.exe.' } }
    $script:tsResetCount++
    Write-Host "[TAILSCALE] Reset ($mode) - ly do: $reason (lan #$script:tsResetCount)..." -ForegroundColor Yellow

    try {
        if ($mode -eq 'soft') {
            [void](Wait-TailscaleServiceRunning 15)
            [void](Invoke-ProcessWithTimeout $script:tsExe @('up', '--unattended', '--accept-routes') 25)
        } else {
            [void](Invoke-ProcessWithTimeout $script:tsExe @('down') 10)
            Stop-TailscaleServiceSafe
            if (-not (Wait-TailscaleServiceRunning 30)) {
                return [PSCustomObject]@{ Ok = $false; Detail = 'Khong khoi dong lai duoc service Tailscale.' }
            }
            Start-Sleep -Seconds 2
            $upArgs = @('up')
            if ($tsKey) { $upArgs += "--authkey=$tsKey" }
            $upArgs += @("--hostname=$tsRequestedHostname", '--unattended', '--accept-routes', '--reset')
            [void](Invoke-ProcessWithTimeout $script:tsExe $upArgs 45)
        }
        Apply-TailscaleHardening
        Tune-ProcessPriorities
        for ($i = 0; $i -lt 15; $i++) {
            Start-Sleep -Seconds 2
            if (Update-TailscaleStatus) {
                return [PSCustomObject]@{ Ok = $true; Detail = "IP=$script:tsIp | Host=$script:tsHostname" }
            }
        }
        return [PSCustomObject]@{ Ok = $false; Detail = "State=$script:tsState | Online=$script:tsOnline" }
    } catch {
        return [PSCustomObject]@{ Ok = $false; Detail = $_.Exception.Message }
    }
}

function Install-And-Start-Tailscale {
    if (-not $tsKey) {
        Write-Host '[2/7] Khong co TAILSCALE_KEY, bo qua Tailscale.' -ForegroundColor Yellow
        $script:tsState = 'NoKey'
        return
    }
    Write-Host '[2/7] Dang tai va cai dat Tailscale...' -ForegroundColor Cyan
    $msiPath = Join-Path $stateDir 'tailscale-setup.msi'
    $downloaded = $false
    for ($try = 1; $try -le 3; $try++) {
        try {
            Invoke-WebRequest -Uri 'https://pkgs.tailscale.com/stable/tailscale-setup-latest-amd64.msi' -OutFile $msiPath -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
            if ((Test-Path $msiPath) -and ((Get-Item $msiPath).Length -gt 10MB)) { $downloaded = $true; break }
        } catch { Start-Sleep -Seconds (3 * $try) }
    }
    if (-not $downloaded) { $script:tsState = 'DownloadFailed'; return }

    Start-Process msiexec.exe -ArgumentList "/i `"$msiPath`" /qn /norestart" -Wait
    Remove-Item $msiPath -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    $script:tsExe = Find-TailscaleExe
    if (-not $script:tsExe) { $script:tsState = 'ExeMissing'; return }

    Apply-TailscaleHardening
    [void](Wait-TailscaleServiceRunning 30)
    $upArgs = @('up', "--authkey=$tsKey", "--hostname=$tsRequestedHostname", '--unattended', '--accept-routes', '--reset')
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        [void](Invoke-ProcessWithTimeout $script:tsExe $upArgs 45)
        Apply-TailscaleHardening
        for ($i = 0; $i -lt 15; $i++) {
            Start-Sleep -Seconds 2
            if (Update-TailscaleStatus) {
                Write-Host '[2/7] Tailscale da ket noi thanh cong!' -ForegroundColor Green
                return
            }
        }
        if ($attempt -eq 1) { Stop-TailscaleServiceSafe; [void](Wait-TailscaleServiceRunning 20) }
    }
    Write-Host "[2/7] Tailscale trang thai hien tai: $script:tsState" -ForegroundColor Yellow
}

Install-And-Start-Tailscale

# ------------------------------------------------------------------------------
# 4. WINDOWS OPENSSH SERVER (RESCUE PATH 3 BASE - MAC DINH CHI MO TREN TAILSCALE)
# ------------------------------------------------------------------------------
function Install-And-Start-OpenSSH {
    Write-Host '[3/7] Dang cau hinh Windows OpenSSH Server (port 22)...' -ForegroundColor Cyan
    $sshdSvc = Get-Service -Name 'sshd' -ErrorAction SilentlyContinue
    if (-not $sshdSvc) {
        try {
            $cap = Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' -ErrorAction Stop
        } catch {
            Write-Host '[SSH] Fallback tai OpenSSH-Win64.zip...' -ForegroundColor Gray
            try {
                $sshZip = Join-Path $stateDir 'openssh.zip'
                Invoke-WebRequest -Uri 'https://github.com/PowerShell/Win32-OpenSSH/releases/latest/download/OpenSSH-Win64.zip' -OutFile $sshZip -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
                $sshDest = "${Env:ProgramFiles}\OpenSSH"
                if (Test-Path $sshDest) { Remove-Item $sshDest -Recurse -Force -ErrorAction SilentlyContinue }
                Expand-Archive -Path $sshZip -DestinationPath "${Env:ProgramFiles}" -Force
                if (Test-Path "${Env:ProgramFiles}\OpenSSH-Win64") {
                    Rename-Item -Path "${Env:ProgramFiles}\OpenSSH-Win64" -NewName 'OpenSSH' -Force -ErrorAction SilentlyContinue
                }
                Remove-Item $sshZip -Force -ErrorAction SilentlyContinue
                if (Test-Path "$sshDest\install-sshd.ps1") {
                    [void](Invoke-ProcessWithTimeout 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$sshDest\install-sshd.ps1") 30)
                }
                if (Test-Path "$sshDest\FixHostFilePermissions.ps1") {
                    [void](Invoke-ProcessWithTimeout 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$sshDest\FixHostFilePermissions.ps1", '-Confirm:$false') 30)
                }
            } catch {
                Write-Host "[SSH] Loi cai OpenSSH: $($_.Exception.Message)" -ForegroundColor Yellow
                return
            }
        }
    }

    # Cau hinh sshd_config + default shell PowerShell
    $sshDataDir = Join-Path $env:ProgramData 'ssh'
    New-Item -ItemType Directory -Path $sshDataDir -Force | Out-Null
    $sshdCfg = Join-Path $sshDataDir 'sshd_config'
    $pwAuth = if ($sshPubKey) { 'no' } else { 'yes' }
    $cfgLines = @(
        'Port 22',
        'AllowTcpForwarding yes',
        'PubkeyAuthentication yes',
        "PasswordAuthentication $pwAuth",
        'Subsystem sftp sftp-server.exe',
        'Match Group administrators',
        '       AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys'
    )
    Set-Content -Path $sshdCfg -Value ($cfgLines -join "`r`n") -Encoding ASCII -Force -ErrorAction SilentlyContinue

    if ($sshPubKey) {
        $authFile = Join-Path $sshDataDir 'administrators_authorized_keys'
        Set-Content -Path $authFile -Value $sshPubKey -Encoding ASCII -Force
        icacls.exe $authFile /inheritance:r /grant "Administrators:F" /grant "SYSTEM:F" *>$null
    }

    $pwshPath = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
    if ($pwshPath) {
        New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force -ErrorAction SilentlyContinue | Out-Null
        Set-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name 'DefaultShell' -Value $pwshPath -Force -ErrorAction SilentlyContinue
    }

    [void](Invoke-ProcessWithTimeout 'sc.exe' @('config', 'sshd', 'start=', 'auto') 8)
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('failure', 'sshd', 'reset=', '0', 'actions=', 'restart/5000/restart/5000/restart/5000') 8)
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('stop', 'sshd') 8)
    Start-Sleep -Seconds 1
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('start', 'sshd') 10)
    Start-Sleep -Seconds 2
    $script:sshReady = Test-LocalPort 22
    Write-Host ("[3/7] OpenSSH port 22 listening: {0} (Key-only public: {1})" -f $script:sshReady, ([bool]$sshPubKey)) -ForegroundColor Green
}

Install-And-Start-OpenSSH

# ------------------------------------------------------------------------------
# 5. MULTI-LAYER TUNNELS: BORE + NGROK (OPTIONAL) + CLOUDFLARE QUICK TUNNEL
# ------------------------------------------------------------------------------
function Ensure-BoreBinary {
    New-Item -ItemType Directory -Path $boreDir -Force | Out-Null
    try { Add-MpPreference -ExclusionPath $boreDir -ErrorAction SilentlyContinue } catch {}
    if (Test-Path $boreExe) { return $true }
    $zipPath = Join-Path $stateDir 'bore.zip'
    for ($try = 1; $try -le 3; $try++) {
        try {
            Invoke-WebRequest -Uri 'https://github.com/ekzhang/bore/releases/download/v0.6.0/bore-v0.6.0-x86_64-pc-windows-msvc.zip' -OutFile $zipPath -UseBasicParsing -TimeoutSec 45 -ErrorAction Stop
            Expand-Archive -Path $zipPath -DestinationPath $boreDir -Force
            Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
            if (Test-Path $boreExe) { return $true }
        } catch { Start-Sleep -Seconds (2 * $try) }
    }
    return $false
}

function Parse-BorePortFromLogs {
    $combined = (Strip-Ansi (Read-SharedFile $boreOutLog)) + "`n" + (Strip-Ansi (Read-SharedFile $boreErrLog))
    if (-not $combined) { return $null }
    if ($combined -match 'listening\s+at\s+[^\s:]+:(\d{2,5})') {
        if ($Matches[1] -ne '7835') { return $Matches[1] }
    }
    if ($combined -match 'remote_port["\s:=]+(\d{2,5})') {
        if ($Matches[1] -ne '7835') { return $Matches[1] }
    }
    return $null
}

function Stop-BoreTunnel {
    if ($script:boreProc) {
        try { if (-not $script:boreProc.HasExited) { $script:boreProc.Kill() } } catch {}
        $script:boreProc = $null
    }
    Get-Process -Name 'bore' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

function Start-BoreTunnel([string]$preferredPort = '', [int]$MaxRandomAttempts = 2, [int]$WaitSeconds = 12) {
    if (-not (Ensure-BoreBinary)) { return [PSCustomObject]@{ Ok = $false; Detail = 'Khong tai duoc bore.exe' } }
    $attempts = @()
    if ($preferredPort -match '^\d{2,5}$' -and $preferredPort -ne '7835') { $attempts += $preferredPort }
    for ($k = 0; $k -lt $MaxRandomAttempts; $k++) { $attempts += '' }

    $oldNoColor = $env:NO_COLOR; $oldRustLog = $env:RUST_LOG
    $env:NO_COLOR = '1'; $env:RUST_LOG = 'info'
    $lastErr = ''
    try {
        foreach ($tryPort in $attempts) {
            Stop-BoreTunnel
            Remove-Item $boreOutLog, $boreErrLog -Force -ErrorAction SilentlyContinue
            $argList = @('local', '3389', '--local-host', '127.0.0.1', '--to', 'bore.pub')
            if ($tryPort) { $argList += @('--port', $tryPort) }
            try {
                $script:boreProc = Start-Process -FilePath $boreExe -ArgumentList $argList -RedirectStandardOutput $boreOutLog -RedirectStandardError $boreErrLog -PassThru -NoNewWindow -ErrorAction Stop
            } catch { $lastErr = $_.Exception.Message; continue }

            for ($i = 0; $i -lt $WaitSeconds; $i++) {
                Start-Sleep -Seconds 1
                if ($script:boreProc -and $script:boreProc.HasExited) {
                    $raw = ((Strip-Ansi (Read-SharedFile $boreOutLog)) + ' ' + (Strip-Ansi (Read-SharedFile $boreErrLog)) -replace '\s+', ' ').Trim()
                    if ($raw.Length -gt 160) { $raw = $raw.Substring(0, 160) }
                    $lastErr = if ($raw) { $raw } else { "exit=$($script:boreProc.ExitCode)" }
                    break
                }
                $foundPort = Parse-BorePortFromLogs
                if ($foundPort) {
                    $script:borePort = $foundPort
                    $script:boreStartedAt = [DateTime]::UtcNow
                    return [PSCustomObject]@{ Ok = $true; Port = $foundPort; Detail = "bore.pub:$foundPort" }
                }
            }
        }
    } finally {
        $env:NO_COLOR = $oldNoColor; $env:RUST_LOG = $oldRustLog
    }
    $script:borePort = $null
    return [PSCustomObject]@{ Ok = $false; Detail = if ($lastErr) { $lastErr } else { 'Timeout bore.pub' } }
}

function Stop-NgrokTunnel {
    if ($script:ngrokProc) {
        try { if (-not $script:ngrokProc.HasExited) { $script:ngrokProc.Kill() } } catch {}
        $script:ngrokProc = $null
    }
    Get-Process -Name 'ngrok' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

function Start-NgrokTunnel {
    if (-not $ngrokToken) { return }
    Stop-NgrokTunnel
    New-Item -ItemType Directory -Path $ngrokDir -Force | Out-Null
    if (-not (Test-Path $ngrokExe)) {
        try {
            $ngZip = Join-Path $stateDir 'ngrok.zip'
            Invoke-WebRequest -Uri 'https://bin.equinox.io/c/bNyj1mQVY4c/ngrok-v3-stable-windows-amd64.zip' -OutFile $ngZip -UseBasicParsing -TimeoutSec 45 -ErrorAction Stop
            Expand-Archive -Path $ngZip -DestinationPath $ngrokDir -Force
            Remove-Item $ngZip -Force -ErrorAction SilentlyContinue
        } catch {
            Write-Host "[NGROK] Loi tai ngrok: $($_.Exception.Message)" -ForegroundColor Yellow
            return
        }
    }
    $targetPort = if ($sshPubKey -and $script:sshReady) { '22' } else { '3389' }
    [void](Invoke-ProcessWithTimeout $ngrokExe @('config', 'add-authtoken', $ngrokToken) 15)
    try {
        $script:ngrokProc = Start-Process -FilePath $ngrokExe -ArgumentList @('tcp', $targetPort, '--log=stdout') -PassThru -WindowStyle Hidden -ErrorAction Stop
        for ($i = 0; $i -lt 12; $i++) {
            Start-Sleep -Seconds 1
            try {
                $tResp = Invoke-RestMethod -Uri 'http://127.0.0.1:4040/api/tunnels' -TimeoutSec 3 -ErrorAction Stop
                $pubUrl = ($tResp.tunnels | Select-Object -First 1).public_url
                if ($pubUrl) {
                    $script:ngrokAddr = "$pubUrl (port $targetPort)"
                    Write-Host "[NGROK] San sang (target port $targetPort)!" -ForegroundColor Green
                    return
                }
            } catch {}
        }
    } catch {}
}

function Stop-CloudflaredTunnel {
    if ($script:cfProc) {
        try { if (-not $script:cfProc.HasExited) { $script:cfProc.Kill() } } catch {}
        $script:cfProc = $null
    }
    Get-Process -Name 'cloudflared' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

function Start-CloudflaredSshTunnel {
    # Chi tu dong mo tunnel SSH cong khai khi da cau hinh SSH_PUBLIC_KEY (chong brute-force)
    if (-not $sshPubKey -or -not $script:sshReady) { return }
    Stop-CloudflaredTunnel
    New-Item -ItemType Directory -Path $cfDir -Force | Out-Null
    if (-not (Test-Path $cfExe)) {
        try {
            Invoke-WebRequest -Uri 'https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe' -OutFile $cfExe -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
        } catch {
            Write-Host "[CLOUDFLARED] Loi tai cloudflared: $($_.Exception.Message)" -ForegroundColor Yellow
            return
        }
    }
    Remove-Item $cfLog -Force -ErrorAction SilentlyContinue
    try {
        $script:cfProc = Start-Process -FilePath $cfExe -ArgumentList @('tunnel', '--no-autoupdate', '--url', 'tcp://127.0.0.1:22') -RedirectStandardError $cfLog -RedirectStandardOutput (Join-Path $stateDir 'cf_out.tmp') -PassThru -NoNewWindow -ErrorAction Stop
        for ($i = 0; $i -lt 20; $i++) {
            Start-Sleep -Seconds 1
            $txt = Read-SharedFile $cfLog
            if ($txt -match '(https://[a-z0-9\-]+\.trycloudflare\.com)') {
                $script:cfUrl = $Matches[1]
                Write-Host '[CLOUDFLARED] Quick SSH tunnel da san sang!' -ForegroundColor Green
                return
            }
            if ($script:cfProc.HasExited) { break }
        }
    } catch {}
}

Write-Host '[4/7] Dang khoi dong cac kenh Tunnel du phong (Bore / ngrok / cloudflared)...' -ForegroundColor Cyan
$boreStartRes = Start-BoreTunnel '' 1 10
if ($boreStartRes.Ok) {
    Write-Host '[4/7] Bore san sang!' -ForegroundColor Green
} else {
    Write-Host "[4/7] Bore tam chua ket noi: $($boreStartRes.Detail)" -ForegroundColor Yellow
}
Start-NgrokTunnel
Start-CloudflaredSshTunnel

# ------------------------------------------------------------------------------
# 6. KHOI DONG TELEGRAM BOT DOC LAP (ABOVENORMAL PRIORITY) + GUI TIN STARTUP
# ------------------------------------------------------------------------------
function Start-TelegramBotDaemon {
    if (-not $tgToken -or -not $tgChatId) { return }
    $botScript = Join-Path $scriptDir 'tg_bot.ps1'
    if (-not (Test-Path $botScript)) {
        Write-Host '[BOT] Khong tim thay tg_bot.ps1!' -ForegroundColor Yellow
        return
    }
    Remove-Item $stopBotFlag -Force -ErrorAction SilentlyContinue

    $env:STATE_DIR = $stateDir
    $env:RESOLVED_RDP_PASS = $pass
    $env:RESOLVED_TS_KEY = $tsKey
    $env:TS_HOSTNAME_CLEAN = $tsRequestedHostname
    $env:SESSION_START_UNIX = [string]$sessionStartUnix
    $env:SESSION_END_UNIX = [string]$sessionEndUnix

    $pwshPath = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
    if (-not $pwshPath) { $pwshPath = 'pwsh' }
    $script:botProc = Start-Process -FilePath $pwshPath -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $botScript) -PassThru -WindowStyle Hidden
    try { $script:botProc.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::AboveNormal } catch {}
    Write-Host ("[5/7] Telegram Bot daemon da chay rieng (PID={0}, AboveNormal)." -f $script:botProc.Id) -ForegroundColor Green
}

Save-SharedStatus
Tune-ProcessPriorities
Start-TelegramBotDaemon

if ($tgToken -and $tgChatId) {
    $tsLine = if ($script:tsIp -match '^\d+\.\d+\.\d+\.\d+$') { "<code>$(Escape-Html $script:tsIp)</code>" } else { Escape-Html "$script:tsIp ($script:tsState)" }
    $dnsLine = if ($script:tsDnsName) { "`n• <b>Tailscale DNS:</b> <code>$(Escape-Html $script:tsDnsName)</code>" } else { '' }
    $boreLine = if ($script:borePort) { "<code>bore.pub:$(Escape-Html $script:borePort)</code>" } else { "Offline ($(Escape-Html $boreStartRes.Detail))" }
    $ngrokLine = if ($script:ngrokAddr) { "`n• <b>ngrok:</b> <code>$(Escape-Html $script:ngrokAddr)</code>" } else { '' }
    $cfLine = if ($script:cfUrl) { "`n• <b>Cloudflare SSH:</b> <code>$(Escape-Html $script:cfUrl)</code>" } else { '' }
    $sshNote = if ($script:sshReady) {
        if ($sshPubKey) { 'Port 22 (SSH Key only)' } else { 'Port 22 (chi mo noi bo Tailscale)' }
    } else { 'Chua bat' }
    $bakNote = if ($autoBackupMin -gt 0) { "Tu dong moi $autoBackupMin phut" } else { 'Thu cong (/backup_now)' }

    $startupMsg = @"
<b>MAY AO WINDOWS RDP DA SAN SANG (5-LAYER RESCUE)</b>

• <b>Phien thu:</b> #$runNumber (Run ID: <code>$runId</code>)
• <b>Repo:</b> <code>$(Escape-Html $repoName)</code>
• <b>Bat dau:</b> <code>$startVnStr</code> (UTC+7)
• <b>Het 6 tieng:</b> <code>$endVnStr</code> (UTC+7)

<b>THONG TIN KET NOI</b>
• <b>User:</b> <code>$(Escape-Html $user)</code> (du phong: <code>runneradmin</code>)
• <b>Mat khau:</b> <code>$(Escape-Html $pass)</code>
• <b>Tailscale IP:</b> $tsLine
• <b>Tailscale Host:</b> <code>$(Escape-Html $script:tsHostname)</code>$dnsLine
• <b>SMB/WinRM (chi Tailscale):</b> <code>\\$(Escape-Html $script:tsIp)\c$</code> | port <code>5985</code>
• <b>OpenSSH:</b> $sshNote
• <b>Bore TCP:</b> $boreLine$ngrokLine$cfLine
• <b>Auto-Login:</b> $(Escape-Html $script:autoLoginStatus)
• <b>Firefox Default Apps:</b> <code>$(Escape-Html $script:firefoxUri)</code> (tu mo khi login)
• <b>ChatGPT (9PLM9XGG6VKS):</b> Dang cai ngam qua winget...
• <b>Backup:</b> $bakNote

<b>LENH CUU HO (BOT CHAY RIENG, KHONG TREO)</b>
• /status | /kick_rdp | /reset_rdp | /kill_heavy
• /reset_ts | /reset_ts_hard | /reset_tunnels
• /backup_now [path] | /chatgpt | /firefox | /cmd &lt;lenh&gt;
"@
    $sent = Send-Telegram $startupMsg
    Write-Host ("[5/7] Gui Telegram startup: {0}" -f $sent) -ForegroundColor Green
}

# ------------------------------------------------------------------------------
# 7. CAI CHATGPT (MSSTORE 9PLM9XGG6VKS) CHAY NGAM KHONG CHAN RDP
# ------------------------------------------------------------------------------
Write-Host '[6/7] Khoi dong cai dat ngam ChatGPT (winget 9PLM9XGG6VKS)...' -ForegroundColor Cyan
Set-Content -Path $chatgptStatusFile -Value 'Dang cai dat...' -Encoding UTF8 -Force
$cgInstallerPath = Join-Path $stateDir 'install_chatgpt.ps1'
$cgBody = @'
$ErrorActionPreference = 'Continue'
$statusFile = $env:CG_STATUS_FILE
$tgToken = $env:TELEGRAM_BOT_TOKEN
$tgChatId = $env:TELEGRAM_CHAT_ID
$runNumber = $env:RUN_NUMBER

function Notify-Tg([string]$msg) {
    if (-not $tgToken -or -not $tgChatId) { return }
    try {
        $payload = @{ chat_id = $tgChatId; text = $msg; parse_mode = 'HTML' } | ConvertTo-Json
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
        Invoke-RestMethod -Uri "https://api.telegram.org/bot$tgToken/sendMessage" -Method Post -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 15 | Out-Null
    } catch {}
}

$winget = (Get-Command winget -ErrorAction SilentlyContinue).Source
if (-not $winget) {
    $winget = "$env:LOCALAPPDATA\Microsoft\WindowsApps\winget.exe"
}
if (-not (Test-Path $winget)) {
    Set-Content -Path $statusFile -Value 'Khong tim thay winget.exe tren Windows Server nay' -Encoding UTF8 -Force
    Notify-Tg "<b>[Phien #$runNumber] ChatGPT:</b> Khong tim thay <code>winget.exe</code> tren runner."
    exit 1
}

try {
    $out = (& $winget install --id 9PLM9XGG6VKS --exact --source msstore --accept-source-agreements --accept-package-agreements --silent --disable-interactivity 2>&1 | Out-String)
    $code = $LASTEXITCODE
    $tail = ($out -replace '\s+', ' ').Trim()
    if ($tail.Length -gt 240) { $tail = $tail.Substring($tail.Length - 240) }
    if ($code -eq 0) {
        Set-Content -Path $statusFile -Value 'Da cai thanh cong (exit=0)' -Encoding UTF8 -Force
        Notify-Tg "<b>[Phien #$runNumber] ChatGPT (9PLM9XGG6VKS):</b> Da cai dat thanh cong!"
    } else {
        Set-Content -Path $statusFile -Value "Loi (exit=$code): $tail" -Encoding UTF8 -Force
        $encTail = [System.Net.WebUtility]::HtmlEncode($tail)
        Notify-Tg "<b>[Phien #$runNumber] ChatGPT (9PLM9XGG6VKS) chua cai duoc</b> (<code>exit=$code</code>):`n<code>$encTail</code>"
    }
} catch {
    $errMsg = $_.Exception.Message
    Set-Content -Path $statusFile -Value "Loi: $errMsg" -Encoding UTF8 -Force
    Notify-Tg "<b>[Phien #$runNumber] ChatGPT loi:</b> <code>$([System.Net.WebUtility]::HtmlEncode($errMsg))</code>"
}
'@
Set-Content -Path $cgInstallerPath -Value $cgBody -Encoding UTF8 -Force
$env:CG_STATUS_FILE = $chatgptStatusFile
$pwshPath = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
if (-not $pwshPath) { $pwshPath = 'pwsh' }
Start-Process -FilePath $pwshPath -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $cgInstallerPath) -WindowStyle Hidden | Out-Null

# ------------------------------------------------------------------------------
# 8. WATCHDOG LOOP 6 TIENG (RESOURCE GUARD + BOT SUPERVISOR + TS + TUNNELS)
# ------------------------------------------------------------------------------
Write-Host '[7/7] Vao che do Watchdog 6 tieng...' -ForegroundColor Cyan

$tsFailStreak = 0
$lastTsResetAt = [DateTime]::UtcNow.AddMinutes(-5)
$lastTsAlertAt = [DateTime]::UtcNow.AddHours(-1)
$lastTsCheckAt = [DateTime]::UtcNow
$lastBoreCheckAt = [DateTime]::UtcNow
$boreBackoffSec = 60
$lastStatusSaveAt = [DateTime]::UtcNow.AddSeconds(-20)
$lastResourceCheckAt = [DateTime]::UtcNow
$highCpuStreak = 0
$lastResourceAlertAt = [DateTime]::UtcNow.AddHours(-1)
$lastAutoBackupAt = [DateTime]::UtcNow
$lastKnownTsIp = $script:tsIp
$lastKnownTsHost = $script:tsHostname

try {
    while ([DateTime]::UtcNow -lt $sessionEndUtc) {
        $now = [DateTime]::UtcNow

        # A. Giu Telegram Bot daemon luon song
        if ($tgToken -and $tgChatId -and (-not $script:botProc -or $script:botProc.HasExited)) {
            Write-Host '[SUPERVISOR] Telegram Bot daemon da dung, dang khoi dong lai...' -ForegroundColor Yellow
            Start-TelegramBotDaemon
        }

        # B. Xu ly yeu cau /reset_tunnels tu Telegram Bot
        if (Test-Path $resetTunnelsFlag) {
            Remove-Item $resetTunnelsFlag -Force -ErrorAction SilentlyContinue
            Write-Host '[WATCHDOG] Nhan tin hieu reset_tunnels...' -ForegroundColor Yellow
            $bRes = Start-BoreTunnel '' 1 10
            Start-NgrokTunnel
            Start-CloudflaredSshTunnel
            Save-SharedStatus
            $msgLines = @("<b>[Phien #$runNumber] Da reset tunnels:</b>")
            $msgLines += "• <b>Bore:</b> $(if ($script:borePort) { "<code>bore.pub:$script:borePort</code>" } else { 'Offline' })"
            if ($script:ngrokAddr) { $msgLines += "• <b>ngrok:</b> <code>$(Escape-Html $script:ngrokAddr)</code>" }
            if ($script:cfUrl) { $msgLines += "• <b>Cloudflare SSH:</b> <code>$(Escape-Html $script:cfUrl)</code>" }
            [void](Send-Telegram ($msgLines -join "`n"))
        }

        # C. Tailscale Watchdog moi 20s (timeout-safe)
        if ($tsKey -and (($now - $lastTsCheckAt).TotalSeconds -ge 20)) {
            $lastTsCheckAt = $now
            $tsHealthy = Update-TailscaleStatus
            if ($tsHealthy) {
                $tsFailStreak = 0
                if (($script:tsIp -ne $lastKnownTsIp) -or ($script:tsHostname -ne $lastKnownTsHost)) {
                    $lastKnownTsIp = $script:tsIp
                    $lastKnownTsHost = $script:tsHostname
                    [void](Send-Telegram "<b>[Phien #$runNumber] Cap nhat Tailscale:</b>`n• <b>IP:</b> <code>$(Escape-Html $script:tsIp)</code>`n• <b>Host:</b> <code>$(Escape-Html $script:tsHostname)</code>")
                }
            } else {
                $tsFailStreak++
                Write-Host "[WATCHDOG] Tailscale khong on dinh (streak=$tsFailStreak, state=$script:tsState)" -ForegroundColor Yellow
                if ($tsFailStreak -ge 2 -and (($now - $lastTsResetAt).TotalSeconds -ge 35)) {
                    $lastTsResetAt = [DateTime]::UtcNow
                    $mode = if ($tsFailStreak -eq 2) { 'soft' } else { 'hard' }
                    $prevState = $script:tsState
                    $res = Reset-Tailscale -mode $mode -reason "watchdog_$prevState"
                    if ($res.Ok) {
                        $tsFailStreak = 0
                        $lastTsAlertAt = [DateTime]::UtcNow.AddHours(-1)
                        $lastKnownTsIp = $script:tsIp
                        $lastKnownTsHost = $script:tsHostname
                        [void](Send-Telegram "<b>[Phien #$runNumber] Watchdog tu phuc hoi Tailscale ($mode)!</b>`n• <b>Truoc:</b> <code>$(Escape-Html $prevState)</code>`n• <b>IP:</b> <code>$(Escape-Html $script:tsIp)</code>")
                    } elseif ($tsFailStreak -ge 4 -and (([DateTime]::UtcNow - $lastTsAlertAt).TotalMinutes -ge 10)) {
                        $lastTsAlertAt = [DateTime]::UtcNow
                        [void](Send-Telegram "<b>[Phien #$runNumber] Canh bao:</b> Tailscale mat ket noi (<code>$(Escape-Html $script:tsState)</code>). Dung /reset_ts_hard, /cmd hoac kenh SSH du phong.")
                    }
                }
            }
        }

        # D. Bore Watchdog (backoff thong minh + khong spam)
        if (($now - $lastBoreCheckAt).TotalSeconds -ge $boreBackoffSec) {
            $lastBoreCheckAt = $now
            $boreDead = (-not $script:boreProc) -or $script:boreProc.HasExited -or (-not $script:borePort)
            if ($boreDead) {
                $livedSec = if ($script:boreStartedAt -ne [DateTime]::MinValue) { [int]([DateTime]::UtcNow - $script:boreStartedAt).TotalSeconds } else { 0 }
                $oldPort = if ($script:borePort) { $script:borePort } else { '' }
                $bRes = Start-BoreTunnel $oldPort 1 10
                if ($bRes.Ok) {
                    Write-Host "[WATCHDOG] Bore online: bore.pub:$($bRes.Port)" -ForegroundColor Green
                    $boreBackoffSec = if ($livedSec -ge 90) { 30 } else { [Math]::Min(300, $boreBackoffSec * 2) }
                    if ($bRes.Port -ne $oldPort) {
                        [void](Send-Telegram "<b>[Phien #$runNumber] Bore da ket noi:</b> <code>bore.pub:$(Escape-Html $bRes.Port)</code>")
                    }
                } else {
                    Write-Host "[WATCHDOG] Bore chua len ($($bRes.Detail)) — thu lai sau ${boreBackoffSec}s" -ForegroundColor Gray
                    $boreBackoffSec = [Math]::Min(300, $boreBackoffSec * 2)
                }
            } else {
                $boreBackoffSec = 60
            }
        }

        # E. Resource Guard & Priority Enforcement moi 60s
        if (($now - $lastResourceCheckAt).TotalSeconds -ge 60) {
            $lastResourceCheckAt = $now
            Tune-ProcessPriorities
            try {
                $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
                $freeGb = [Math]::Round($os.FreePhysicalMemory / 1MB, 2)
                $cpuLoad = [Math]::Round(((Get-CimInstance Win32_Processor -ErrorAction Stop | Measure-Object -Property LoadPercentage -Average).Average), 0)
                if ($cpuLoad -ge 95) { $highCpuStreak++ } else { $highCpuStreak = 0 }

                if ((($freeGb -lt 1.5) -or ($highCpuStreak -ge 2)) -and (($now - $lastResourceAlertAt).TotalMinutes -ge 10)) {
                    $lastResourceAlertAt = $now
                    [void](Send-Telegram "<b>[Phien #$runNumber] CANH BAO TAI CAO:</b>`n• CPU: <code>${cpuLoad}%</code> | RAM trong: <code>${freeGb} GB</code>`nGui /kill_heavy de tat mpv/ffmpeg (hoac /kill_heavy all) tranh treo may!")
                }
            } catch {}
        }

        # F. Auto-Backup dinh ky neu user dat AUTO_BACKUP_MINUTES > 0
        if ($autoBackupMin -gt 0 -and (($now - $lastAutoBackupAt).TotalMinutes -ge $autoBackupMin)) {
            $lastAutoBackupAt = $now
            $script:lastBackup = "Auto-run luc " + [DateTime]::UtcNow.Add($vnOffset).ToString('HH:mm:ss')
            $autoBkCmd = @"
`$7z='C:\Program Files\7-Zip\7z.exe'
if (Test-Path `$7z) {
  `$srcs=@("C:\Users\$user\Desktop","C:\Users\$user\Documents","C:\Users\$user\Downloads") | Where-Object { Test-Path `$_ }
  if (`$srcs.Count -gt 0) {
    `$out=Join-Path '$stateDir' ("auto_bak_" + (Get-Date -Format 'HHmmss') + ".7z")
    `$za=@('a','-t7z','-mx=3','-xr!*.iso','-xr!*.vhdx')
    if (`$env:BACKUP_PASS) { `$za += "-p`$(`$env:BACKUP_PASS)"; `$za += '-mhe=on' }
    `$za += `$out; `$za += `$srcs
    & `$7z @za | Out-Null
    if (Test-Path `$out) {
      `$mb=[Math]::Round((Get-Item `$out).Length/1MB,2)
      if (`$env:RCLONE_CONFIG_BASE64) {
        `$rc='$stateDir\rclone.exe'
        if (-not (Test-Path `$rc)) {
          `$rz='$stateDir\rc.zip'; Invoke-WebRequest -Uri 'https://downloads.rclone.org/rclone-current-windows-amd64.zip' -OutFile `$rz -UseBasicParsing -TimeoutSec 60
          Expand-Archive `$rz -DestinationPath '$stateDir\rce' -Force
          `$fx=Get-ChildItem '$stateDir\rce' -Recurse -Filter 'rclone.exe' | Select-Object -First 1
          if (`$fx) { Copy-Item `$fx.FullName `$rc -Force }
          Remove-Item `$rz,'$stateDir\rce' -Recurse -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path `$rc) {
          `$cf='$stateDir\rc.conf'; [IO.File]::WriteAllBytes(`$cf,[Convert]::FromBase64String(`$env:RCLONE_CONFIG_BASE64))
          & `$rc copy `$out '$rcloneRemote' --config `$cf | Out-Null
          Remove-Item `$cf -Force -ErrorAction SilentlyContinue
        }
      } elseif (`$mb -le 45 -and `$env:TELEGRAM_BOT_TOKEN -and `$env:TELEGRAM_CHAT_ID) {
        & curl.exe -sS -X POST "https://api.telegram.org/bot`$(`$env:TELEGRAM_BOT_TOKEN)/sendDocument" -F "chat_id=`$(`$env:TELEGRAM_CHAT_ID)" -F "caption=[Auto-Backup #$runNumber] `$mb MB" -F "document=@`$out" | Out-Null
      }
      Remove-Item `$out -Force -ErrorAction SilentlyContinue
    }
  }
}
"@
            $encBk = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($autoBkCmd))
            Start-Process -FilePath $pwshPath -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encBk) -WindowStyle Hidden | Out-Null
        }

        # G. Ghi status.json cho Telegram Bot moi 15s
        if (($now - $lastStatusSaveAt).TotalSeconds -ge 15) {
            $lastStatusSaveAt = $now
            Save-SharedStatus
        }

        Start-Sleep -Seconds 2
    }
} finally {
    Set-Content -Path $stopBotFlag -Value '1' -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
    if ($script:botProc -and -not $script:botProc.HasExited) { try { $script:botProc.Kill() } catch {} }
    Stop-BoreTunnel
    Stop-NgrokTunnel
    Stop-CloudflaredTunnel
    Remove-Item $stateDir -Recurse -Force -ErrorAction SilentlyContinue
}
