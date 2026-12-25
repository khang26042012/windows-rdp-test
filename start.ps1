# ==============================================================================
# KHANG CLOUD - WINDOWS RDP NODE (LIGHTWEIGHT, TELEGRAM CONTROL, SELF-HEALING)
# Fast Auto-Login | Tailscale Watchdog + Remote Reset | Bore Fixed | No TXT Leak
# ==============================================================================

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ------------------------------------------------------------------------------
# 0. CAU HINH BIEN MOI TRUONG & AN SECRET TRONG LOG GITHUB ACTIONS
# ------------------------------------------------------------------------------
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
} else {
    ''
}

$tsRequestedHostname = if ($env:TS_HOSTNAME -and $env:TS_HOSTNAME.Trim() -ne '') {
    ($env:TS_HOSTNAME.Trim() -replace '[^a-zA-Z0-9\-]', '-').Trim('-')
} else {
    'windows-test'
}
if (-not $tsRequestedHostname) { $tsRequestedHostname = 'windows-test' }

$pass = if ($env:INPUT_RDP_PASS -and $env:INPUT_RDP_PASS.Trim() -ne '') {
    $env:INPUT_RDP_PASS.Trim()
} elseif ($env:SECRET_RDP_PASS -and $env:SECRET_RDP_PASS.Trim() -ne '') {
    $env:SECRET_RDP_PASS.Trim()
} elseif ($env:RDP_PASS -and $env:RDP_PASS.Trim() -ne '') {
    $env:RDP_PASS.Trim()
} else {
    # Tao mat khau ngau nhien neu khong co input/secret (tranh hardcode tren repo public)
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789@#!'
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $bytes = New-Object byte[] 14
    $rng.GetBytes($bytes)
    $rng.Dispose()
    -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
}

$tgToken = if ($env:TELEGRAM_BOT_TOKEN -and $env:TELEGRAM_BOT_TOKEN.Trim() -ne '') { $env:TELEGRAM_BOT_TOKEN.Trim() } else { '' }
$tgChatId = if ($env:TELEGRAM_CHAT_ID -and $env:TELEGRAM_CHAT_ID.Trim() -ne '') { $env:TELEGRAM_CHAT_ID.Trim() } else { '' }

# Che tat ca secret trong GitHub Actions log
foreach ($secretVal in @($pass, $tsKey, $tgToken, $tgChatId)) {
    if ($secretVal -and $secretVal.Length -ge 4) {
        Write-Host "::add-mask::$secretVal"
    }
}

# Tinh thoi gian phien (gio Viet Nam UTC+7)
$sessionStartUtc = [DateTime]::UtcNow
$sessionDurationSec = 21600
$sessionEndUtc = $sessionStartUtc.AddSeconds($sessionDurationSec)
$sessionStartUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$vnOffset = [TimeSpan]::FromHours(7)
$startVnStr = $sessionStartUtc.Add($vnOffset).ToString('HH:mm:ss dd/MM/yyyy')
$endVnStr = $sessionEndUtc.Add($vnOffset).ToString('HH:mm:ss dd/MM/yyyy')

# Thu muc tam cho log bore (khong ghi bat ky file txt nao vao repo)
$tempWork = Join-Path $env:TEMP ("rdp_node_" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tempWork -Force | Out-Null
$boreOutLog = Join-Path $tempWork 'bore_out.tmp'
$boreErrLog = Join-Path $tempWork 'bore_err.tmp'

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
$script:boreResetCount = 0
$script:boreStartedAt = [DateTime]::MinValue
$script:lastTgOffset = 0
$script:boreDir = Join-Path $tempWork 'bore'
$script:boreExe = Join-Path $script:boreDir 'bore.exe'
$script:autoLoginStatus = 'Chua kich hoat'

# ------------------------------------------------------------------------------
# HELPER FUNCTIONS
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
    Write-Host "[TG] Khong gui duoc tin nhan Telegram sau 3 lan thu." -ForegroundColor Yellow
    return $false
}

function Initialize-TelegramOffset {
    if (-not $tgToken) { return }
    try {
        # Bo qua toan bo lenh cu truoc khi phien nay khoi dong
        $uri = "https://api.telegram.org/bot$tgToken/getUpdates?offset=-1&timeout=0"
        $resp = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec 10 -ErrorAction Stop
        if ($resp.ok -and $resp.result -and $resp.result.Count -gt 0) {
            $script:lastTgOffset = ([int64]$resp.result[-1].update_id) + 1
        }
    } catch {}
}

function Invoke-ProcessWithTimeout([string]$filePath, [string[]]$arguments, [int]$timeoutSec = 25) {
    $result = [PSCustomObject]@{
        ExitCode = -1
        StdOut   = ''
        StdErr   = ''
        TimedOut = $false
    }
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
        # Chong deadlock khi tien trinh con mo handle stdout/stderr ke thua
        if ($outTask.Wait(3000)) {
            $result.StdOut = $outTask.Result
        }
        if ($errTask.Wait(3000)) {
            $result.StdErr = $errTask.Result
        }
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
        } finally {
            $fs.Dispose()
        }
    } catch {
        return ''
    }
}

function Strip-Ansi([string]$text) {
    if (-not $text) { return '' }
    return ($text -replace '\x1B\[[0-9;?]*[ -/]*[@-~]', '')
}

function Test-LocalPort([int]$port) {
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect('127.0.0.1', $port, $null, $null)
        $connected = $ar.AsyncWaitHandle.WaitOne(1500, $false)
        if ($connected) {
            $client.EndConnect($ar)
            $client.Close()
            return $true
        }
        $client.Close()
    } catch {}
    return $false
}

function Format-RemainingTime {
    $rem = $sessionEndUtc - [DateTime]::UtcNow
    if ($rem.TotalSeconds -le 0) { return '00:00:00' }
    return ('{0:D2}:{1:D2}:{2:D2}' -f [int][Math]::Floor($rem.TotalHours), $rem.Minutes, $rem.Seconds)
}

# ------------------------------------------------------------------------------
# 1. TOI UU NGUON DIEN, WINDOWS RDP & FIREWALL
# ------------------------------------------------------------------------------
function Configure-PowerAndRdp {
    # Tat che do sleep / hibernate de tranh rot mang va rot Tailscale
    powercfg /change standby-timeout-ac 0 *>$null
    powercfg /change standby-timeout-dc 0 *>$null
    powercfg /change hibernate-timeout-ac 0 *>$null
    powercfg /change monitor-timeout-ac 0 *>$null
    powercfg /hibernate off *>$null

    # Bat RDP, tat NLA de ket noi tu dien thoai/may tinh muot hon
    # fSingleSessionPerUser=1: vao lai se gan dung phien cu, tranh mo 2 phien khangmc chiem kin 2 slot RDP cua Windows Server
    reg add 'HKLM\System\CurrentControlSet\Control\Terminal Server' /v 'fDenyTSConnections' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\System\CurrentControlSet\Control\Terminal Server' /v 'fSingleSessionPerUser' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' /v 'UserAuthentication' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' /v 'SecurityLayer' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' /v 'fPromptForPassword' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'fPromptForPassword' /t REG_DWORD /d 0 /f *>$null

    # Keepalive & chong ngat phien RDP khi rot mang tam thoi
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'KeepAliveEnable' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'KeepAliveInterval' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'MaxDisconnectionTime' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'MaxIdleTime' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'MaxConnectionTime' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' /v 'fResetBroken' /t REG_DWORD /d 0 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'fResetBroken' /t REG_DWORD /d 0 /f *>$null

    # Toi uu mau & FPS
    reg add 'HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' /v 'ColorDepth' /t REG_DWORD /d 3 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' /v 'ColorDepth' /t REG_DWORD /d 3 /f *>$null
    reg add 'HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations' /v 'DWMFRAMEINTERVAL' /t REG_DWORD /d 15 /f *>$null

    # Firewall: mo TCP/UDP 3389 tren moi profile (bao gom Tailscale)
    Enable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue
    netsh advfirewall firewall set rule group="remote desktop" new enable=Yes *>$null
    if (-not (Get-NetFirewallRule -Name 'Allow-RDP-3389-TCP' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'Allow-RDP-3389-TCP' -DisplayName 'Allow RDP 3389 TCP' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 3389 -Profile Any -ErrorAction SilentlyContinue | Out-Null
    }
    if (-not (Get-NetFirewallRule -Name 'Allow-RDP-3389-UDP' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'Allow-RDP-3389-UDP' -DisplayName 'Allow RDP 3389 UDP' -Direction Inbound -Action Allow -Protocol UDP -LocalPort 3389 -Profile Any -ErrorAction SilentlyContinue | Out-Null
    }

    # Cau hinh tu khoi dong lai service RDP neu crash
    Set-Service -Name TermService -StartupType Automatic -ErrorAction SilentlyContinue
    sc.exe failure TermService reset= 0 actions= restart/3000/restart/3000/restart/3000 *>$null
}

# ------------------------------------------------------------------------------
# 2. TAO USER & AUTO-LOGIN NHANH (PRE-CREATE PROFILE, KHONG CAN GOI 8GB)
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
        } else {
            return $true
        }
    } catch {
        Write-Host "[PROFILE] Bo qua pre-create profile: $($_.Exception.Message)" -ForegroundColor Gray
    }
    return $false
}

function Enable-FastAutoLogin([string]$userName, [string]$userPass) {
    # 1. Cau hinh AutoAdminLogon day du (dung Set-ItemProperty de xu ly an toan moi ky tu dac biet trong mat khau)
    $winlogonPs = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    Set-ItemProperty -Path $winlogonPs -Name 'AutoAdminLogon' -Value '1' -Type String -Force -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $winlogonPs -Name 'DefaultUserName' -Value $userName -Type String -Force -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $winlogonPs -Name 'DefaultPassword' -Value $userPass -Type String -Force -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $winlogonPs -Name 'DefaultDomainName' -Value '.' -Type String -Force -ErrorAction SilentlyContinue
    Set-ItemProperty -Path $winlogonPs -Name 'ForceAutoLogon' -Value '1' -Type String -Force -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $winlogonPs -Name 'AutoLogonCount' -ErrorAction SilentlyContinue

    # 2. Bo qua man hinh khoa, animation, legal notice & OOBE de vao thang Desktop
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

    # 3. Tat tu mo Server Manager khi dang nhap (tang toc ro ret tren Windows Server)
    reg add 'HKLM\SOFTWARE\Microsoft\ServerManager' /v 'DoNotOpenServerManagerAtLogon' /t REG_DWORD /d 1 /f *>$null
    reg add 'HKLM\SOFTWARE\Policies\Microsoft\Windows\ServerManager' /v 'DoNotOpenAtLogon' /t REG_DWORD /d 1 /f *>$null

    # 4. Xoa startup script cu neu ton tai
    $oldStartup = 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp\khang_first_login.cmd'
    if (Test-Path $oldStartup) { Remove-Item $oldStartup -Force -ErrorAction SilentlyContinue }

    # 5. Pre-create user profile de lan dang nhap RDP dau tien khong phai doi "Preparing Windows"
    $profileReady = Ensure-FastUserProfile $userName

    # 6. Pre-tune Default & User registry hive cho giao dien nhe & khong delay
    $hivesToTune = @(
        @{ Path = 'C:\Users\Default\NTUSER.DAT'; Key = 'HKU\KhangDefaultTemp' }
    )
    $userHive = "C:\Users\$userName\NTUSER.DAT"
    if (Test-Path $userHive) {
        $hivesToTune += @{ Path = $userHive; Key = 'HKU\KhangUserTemp' }
    }
    foreach ($h in $hivesToTune) {
        if (Test-Path $h.Path) {
            try {
                reg load $h.Key $h.Path *>$null
                if ($LASTEXITCODE -eq 0) {
                    reg add "$($h.Key)\Control Panel\Desktop" /v 'MenuShowDelay' /t REG_SZ /d '0' /f *>$null
                    reg add "$($h.Key)\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects" /v 'VisualFXSetting' /t REG_DWORD /d 2 /f *>$null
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

    if ($profileReady) {
        $script:autoLoginStatus = 'Bat (Profile tao san + bo OOBE/LockScreen/ServerManager)'
    } else {
        $script:autoLoginStatus = 'Bat (AutoAdminLogon + bo OOBE/LockScreen/ServerManager)'
    }
}

Write-Host '[1/5] Cau hinh Power, RDP va Auto-Login nhanh...' -ForegroundColor Cyan
Configure-PowerAndRdp

$secPass = ConvertTo-SecureString $pass -AsPlainText -Force
foreach ($u in @($user, 'runneradmin')) {
    $existingUser = Get-LocalUser -Name $u -ErrorAction SilentlyContinue
    if ($existingUser) {
        Set-LocalUser -Name $u -Password $secPass -PasswordNeverExpires $true -AccountNeverExpires -ErrorAction SilentlyContinue
    } else {
        New-LocalUser -Name $u -Password $secPass -PasswordNeverExpires -AccountNeverExpires -ErrorAction SilentlyContinue | Out-Null
        # Fallback bang net user /add neu New-LocalUser that bai (vd policy mat khau)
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
Restart-Service TermService -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2
$rdpReady = Test-LocalPort 3389
Write-Host ("[1/5] RDP port 3389 listening: {0}" -f $rdpReady) -ForegroundColor Green

# ------------------------------------------------------------------------------
# 3. TAILSCALE (CAI DAT, TOI UU CHONG ROT, WATCHDOG & RESET CUONG EP)
# ------------------------------------------------------------------------------
function Find-TailscaleExe {
    foreach ($candidate in @(
        "${Env:ProgramFiles}\Tailscale\tailscale.exe",
        "${Env:ProgramFiles(x86)}\Tailscale\tailscale.exe"
    )) {
        if (Test-Path $candidate) { return $candidate }
    }
    return $null
}

function Apply-TailscaleHardening {
    # Tu dong khoi dong lai Tailscale service khi bi crash
    Set-Service -Name 'Tailscale' -StartupType Automatic -ErrorAction SilentlyContinue
    sc.exe failure Tailscale reset= 0 actions= restart/5000/restart/5000/restart/5000 *>$null

    # Mo cong UDP 41641 de ket noi truc tiep (giam phu thuoc DERP)
    if (-not (Get-NetFirewallRule -Name 'Allow-Tailscale-UDP-41641' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'Allow-Tailscale-UDP-41641' -DisplayName 'Allow Tailscale UDP 41641' -Direction Inbound -Action Allow -Protocol UDP -LocalPort 41641 -Profile Any -ErrorAction SilentlyContinue | Out-Null
    }
    if (-not (Get-NetFirewallRule -Name 'Allow-Tailscale-Interface-RDP' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'Allow-Tailscale-Interface-RDP' -DisplayName 'Allow RDP on Tailscale' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 3389 -InterfaceAlias 'Tailscale' -Profile Any -ErrorAction SilentlyContinue | Out-Null
    }

    # Chuyen card Tailscale sang Private de Firewall khong chan RDP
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
    if (-not $script:tsExe -or -not (Test-Path $script:tsExe)) {
        $script:tsExe = Find-TailscaleExe
    }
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
        if ($st.Self -and $st.Self.HostName) {
            $script:tsHostname = [string]$st.Self.HostName
        }
        if ($st.Self -and $st.Self.DNSName) {
            $script:tsDnsName = ([string]$st.Self.DNSName).TrimEnd('.')
        }
        if ($st.TailscaleIPs) {
            $v4 = $st.TailscaleIPs | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1
            if ($v4) { $script:tsIp = [string]$v4 }
        }
        if ($script:tsIp -notmatch '^\d+\.\d+\.\d+\.\d+$') {
            $ipRes = Invoke-ProcessWithTimeout $script:tsExe @('ip', '-4') 8
            if (-not $ipRes.TimedOut -and $ipRes.StdOut.Trim() -match '^\d+\.\d+\.\d+\.\d+$') {
                $script:tsIp = $ipRes.StdOut.Trim()
            }
        }
        return ($script:tsState -eq 'Running' -and $script:tsOnline -and ($script:tsIp -match '^\d+\.\d+\.\d+\.\d+$'))
    } catch {
        $script:tsState = 'ParseError'
        $script:tsOnline = $false
        return $false
    }
}

function Reset-Tailscale([string]$mode = 'soft', [string]$reason = 'manual') {
    # mode: 'soft' (up lai khong xoa state), 'hard' (restart service + up --reset), 'wipe' (backup & xoa state roi auth lai)
    if (-not $tsKey -and $mode -eq 'wipe') {
        return [PSCustomObject]@{ Ok = $false; Detail = 'Khong co TAILSCALE_KEY de auth lai o che do wipe.' }
    }
    $script:tsExe = Find-TailscaleExe
    if (-not $script:tsExe) {
        return [PSCustomObject]@{ Ok = $false; Detail = 'Khong tim thay tailscale.exe.' }
    }

    $script:tsResetCount++
    Write-Host "[TAILSCALE] Reset ($mode) - ly do: $reason (lan #$script:tsResetCount)..." -ForegroundColor Yellow

    $statePath = Join-Path $env:ProgramData 'Tailscale\server-state.conf'
    $stateBackup = Join-Path $tempWork 'server-state.conf.bak'
    $backedUp = $false

    try {
        if ($mode -eq 'soft') {
            [void](Wait-TailscaleServiceRunning 15)
            [void](Invoke-ProcessWithTimeout $script:tsExe @('up', '--unattended', '--accept-routes') 25)
        } else {
            # Dung tailscale co timeout va kill tien trinh bi treo
            [void](Invoke-ProcessWithTimeout $script:tsExe @('down') 10)
            Stop-TailscaleServiceSafe

            if ($mode -eq 'wipe' -and (Test-Path $statePath)) {
                Copy-Item $statePath $stateBackup -Force -ErrorAction SilentlyContinue
                $backedUp = Test-Path $stateBackup
                Remove-Item $statePath -Force -ErrorAction SilentlyContinue
            }

            if (-not (Wait-TailscaleServiceRunning 30)) {
                return [PSCustomObject]@{ Ok = $false; Detail = 'Khong khoi dong lai duoc service Tailscale.' }
            }
            Start-Sleep -Seconds 2

            $upArgs = @('up')
            if ($tsKey) { $upArgs += "--authkey=$tsKey" }
            $upArgs += "--hostname=$tsRequestedHostname"
            $upArgs += '--unattended'
            $upArgs += '--accept-routes'
            $upArgs += '--reset'

            $upRes = Invoke-ProcessWithTimeout $script:tsExe $upArgs 45
            if ($upRes.TimedOut -or $upRes.ExitCode -ne 0) {
                # Neu wipe that bai (vd authkey dung 1 lan), khoi phuc state cu ngay
                if ($backedUp -and (Test-Path $stateBackup)) {
                    Stop-TailscaleServiceSafe
                    Copy-Item $stateBackup $statePath -Force -ErrorAction SilentlyContinue
                    [void](Wait-TailscaleServiceRunning 20)
                    [void](Invoke-ProcessWithTimeout $script:tsExe @('up', '--unattended', '--accept-routes') 25)
                }
            }
        }

        Apply-TailscaleHardening
        $ok = $false
        for ($i = 0; $i -lt 15; $i++) {
            Start-Sleep -Seconds 2
            if (Update-TailscaleStatus) {
                $ok = $true
                break
            }
        }

        if ($ok) {
            return [PSCustomObject]@{ Ok = $true; Detail = "IP=$script:tsIp | Host=$script:tsHostname | Online=True" }
        }
        return [PSCustomObject]@{ Ok = $false; Detail = "State=$script:tsState | Online=$script:tsOnline | IP=$script:tsIp" }
    } catch {
        return [PSCustomObject]@{ Ok = $false; Detail = $_.Exception.Message }
    }
}

function Install-And-Start-Tailscale {
    if (-not $tsKey) {
        Write-Host '[2/5] Khong co TAILSCALE_KEY, bo qua Tailscale.' -ForegroundColor Yellow
        $script:tsState = 'NoKey'
        return
    }

    Write-Host '[2/5] Dang tai va cai dat Tailscale...' -ForegroundColor Cyan
    $msiPath = Join-Path $tempWork 'tailscale-setup.msi'
    $downloaded = $false
    for ($try = 1; $try -le 3; $try++) {
        try {
            Invoke-WebRequest -Uri 'https://pkgs.tailscale.com/stable/tailscale-setup-latest-amd64.msi' -OutFile $msiPath -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
            if ((Test-Path $msiPath) -and ((Get-Item $msiPath).Length -gt 10MB)) {
                $downloaded = $true
                break
            }
        } catch {
            Start-Sleep -Seconds (3 * $try)
        }
    }
    if (-not $downloaded) {
        Write-Host '[2/5] Loi tai Tailscale MSI.' -ForegroundColor Yellow
        $script:tsState = 'DownloadFailed'
        return
    }

    Start-Process msiexec.exe -ArgumentList "/i `"$msiPath`" /qn /norestart" -Wait
    Remove-Item $msiPath -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3

    $script:tsExe = Find-TailscaleExe
    if (-not $script:tsExe) {
        Write-Host '[2/5] Khong tim thay tailscale.exe sau khi cai.' -ForegroundColor Yellow
        $script:tsState = 'ExeMissing'
        return
    }

    Apply-TailscaleHardening
    [void](Wait-TailscaleServiceRunning 30)

    $upArgs = @(
        'up',
        "--authkey=$tsKey",
        "--hostname=$tsRequestedHostname",
        '--unattended',
        '--accept-routes',
        '--reset'
    )
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        [void](Invoke-ProcessWithTimeout $script:tsExe $upArgs 45)
        Apply-TailscaleHardening
        for ($i = 0; $i -lt 15; $i++) {
            Start-Sleep -Seconds 2
            if (Update-TailscaleStatus) {
                Write-Host "[2/5] Tailscale da ket noi thanh cong!" -ForegroundColor Green
                return
            }
        }
        if ($attempt -eq 1) {
            Write-Host '[2/5] Tailscale chua online, thu restart service va ket noi lai...' -ForegroundColor Yellow
            try { Restart-Service -Name 'Tailscale' -Force -ErrorAction SilentlyContinue } catch {}
            Start-Sleep -Seconds 3
        }
    }
    Write-Host "[2/5] Tailscale trang thai hien tai: $script:tsState (se tiep tuc tu phuc hoi trong watchdog)." -ForegroundColor Yellow
}

Install-And-Start-Tailscale

# ------------------------------------------------------------------------------
# 4. BORE TCP TUNNEL (SUA LOI KHONG LAY DUOC PORT + AUTO RECONNECT)
# ------------------------------------------------------------------------------
function Ensure-BoreBinary {
    New-Item -ItemType Directory -Path $script:boreDir -Force | Out-Null
    # Tranh Windows Defender xoa nham bore.exe (issue ekzhang/bore#176)
    try { Add-MpPreference -ExclusionPath $script:boreDir -ErrorAction SilentlyContinue } catch {}
    if (Test-Path $script:boreExe) { return $true }
    $zipPath = Join-Path $tempWork 'bore.zip'
    for ($try = 1; $try -le 3; $try++) {
        try {
            Invoke-WebRequest -Uri 'https://github.com/ekzhang/bore/releases/download/v0.6.0/bore-v0.6.0-x86_64-pc-windows-msvc.zip' -OutFile $zipPath -UseBasicParsing -TimeoutSec 45 -ErrorAction Stop
            Expand-Archive -Path $zipPath -DestinationPath $script:boreDir -Force
            Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
            if (Test-Path $script:boreExe) { return $true }
        } catch {
            Write-Host "[BORE] Loi tai/giai nen bore.zip (lan $try): $($_.Exception.Message)" -ForegroundColor Yellow
            Start-Sleep -Seconds (2 * $try)
        }
    }
    return $false
}

function Parse-BorePortFromLogs {
    $combined = (Strip-Ansi (Read-SharedFile $boreOutLog)) + "`n" + (Strip-Ansi (Read-SharedFile $boreErrLog))
    if (-not $combined) { return $null }
    # Chi bat dung dong bao thanh cong (tranh bat nham 'could not connect to bore.pub:7835')
    if ($combined -match 'listening\s+at\s+[^\s:]+:(\d{2,5})') {
        $p = $Matches[1]
        if ($p -ne '7835') { return $p }
    }
    if ($combined -match 'remote_port["\s:=]+(\d{2,5})') {
        $p = $Matches[1]
        if ($p -ne '7835') { return $p }
    }
    return $null
}

function Stop-BoreTunnel {
    if ($script:boreProc) {
        try {
            if (-not $script:boreProc.HasExited) {
                $script:boreProc.Kill()
                $script:boreProc.WaitForExit(3000) | Out-Null
            }
        } catch {}
        $script:boreProc = $null
    }
    Get-Process -Name 'bore' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

function Start-BoreTunnel {
    param(
        [string]$preferredPort = '',
        [int]$MaxRandomAttempts = 3,
        [int]$WaitSeconds = 18
    )
    if (-not (Ensure-BoreBinary)) {
        return [PSCustomObject]@{ Ok = $false; Port = $null; Detail = 'Khong tai duoc bore.exe (hoac bi Defender chan)' }
    }

    # Danh sach lan thu: thu port cu truoc (neu co), sau do chuyen sang port ngau nhien (--port 0)
    $attempts = @()
    if ($preferredPort -match '^\d{2,5}$' -and $preferredPort -ne '7835') { $attempts += $preferredPort }
    for ($k = 0; $k -lt $MaxRandomAttempts; $k++) { $attempts += '' }

    $oldNoColor = $env:NO_COLOR
    $oldRustLog = $env:RUST_LOG
    $env:NO_COLOR = '1'
    $env:RUST_LOG = 'info'

    $lastErr = ''
    try {
        foreach ($tryPort in $attempts) {
            Stop-BoreTunnel
            Remove-Item $boreOutLog, $boreErrLog -Force -ErrorAction SilentlyContinue

            $argList = @('local', '3389', '--local-host', '127.0.0.1', '--to', 'bore.pub')
            if ($tryPort) {
                $argList += @('--port', $tryPort)
            }

            try {
                $script:boreProc = Start-Process -FilePath $script:boreExe `
                    -ArgumentList $argList `
                    -RedirectStandardOutput $boreOutLog `
                    -RedirectStandardError $boreErrLog `
                    -PassThru `
                    -NoNewWindow `
                    -ErrorAction Stop
            } catch {
                $lastErr = $_.Exception.Message
                Start-Sleep -Seconds 2
                continue
            }

            for ($i = 0; $i -lt $WaitSeconds; $i++) {
                Start-Sleep -Seconds 1
                if ($script:boreProc -and $script:boreProc.HasExited) {
                    $raw = (Strip-Ansi (Read-SharedFile $boreOutLog)) + ' ' + (Strip-Ansi (Read-SharedFile $boreErrLog))
                    $raw = ($raw -replace '\s+', ' ').Trim()
                    if ($raw.Length -gt 180) { $raw = $raw.Substring(0, 180) }
                    $lastErr = if ($raw) { $raw } else { "bore exited (code $($script:boreProc.ExitCode))" }
                    break
                }
                $foundPort = Parse-BorePortFromLogs
                if ($foundPort) {
                    $script:borePort = $foundPort
                    $script:boreStartedAt = [DateTime]::UtcNow
                    return [PSCustomObject]@{ Ok = $true; Port = $foundPort; Detail = "bore.pub:$foundPort" }
                }
            }
            Start-Sleep -Seconds 2
        }
    } finally {
        $env:NO_COLOR = $oldNoColor
        $env:RUST_LOG = $oldRustLog
    }

    $script:borePort = $null
    return [PSCustomObject]@{ Ok = $false; Port = $null; Detail = if ($lastErr) { $lastErr } else { 'Timeout khi cho cong bore.pub' } }
}

Write-Host '[3/5] Dang khoi dong Bore TCP Tunnel...' -ForegroundColor Cyan
$boreStartRes = Start-BoreTunnel ''
if ($boreStartRes.Ok) {
    Write-Host '[3/5] Bore da san sang!' -ForegroundColor Green
} else {
    Write-Host "[3/5] Bore chua lay duoc cong: $($boreStartRes.Detail)" -ForegroundColor Yellow
}

# ------------------------------------------------------------------------------
# 5. GUI THONG TIN PHIEN QUA TELEGRAM (KHONG GHI RA FILE TXT / KHONG IN SECRET)
# ------------------------------------------------------------------------------
function Build-StartupTelegramMessage {
    $tsLine = if ($script:tsIp -match '^\d+\.\d+\.\d+\.\d+$') {
        "<code>$(Escape-Html $script:tsIp)</code>"
    } else {
        Escape-Html "$script:tsIp ($script:tsState)"
    }
    $dnsLine = if ($script:tsDnsName) { "`n• <b>Tailscale DNS:</b> <code>$(Escape-Html $script:tsDnsName)</code>" } else { '' }
    $boreLine = if ($script:borePort) {
        "<code>bore.pub:$(Escape-Html $script:borePort)</code>"
    } else {
        "Chua ket noi ($(Escape-Html $boreStartRes.Detail))"
    }

    return @"
<b>MAY AO WINDOWS RDP DA SAN SANG</b>

• <b>Phien thu:</b> #$runNumber (Run ID: <code>$runId</code>)
• <b>Repo:</b> <code>$(Escape-Html $repoName)</code>
• <b>Bat dau:</b> <code>$startVnStr</code> (UTC+7)
• <b>Het 6 tieng:</b> <code>$endVnStr</code> (UTC+7)

<b>THONG TIN DANG NHAP</b>
• <b>User:</b> <code>$(Escape-Html $user)</code> (du phong: <code>runneradmin</code>)
• <b>Mat khau:</b> <code>$(Escape-Html $pass)</code>
• <b>Tailscale IP:</b> $tsLine
• <b>Tailscale Hostname:</b> <code>$(Escape-Html $script:tsHostname)</code>$dnsLine
• <b>Bore TCP:</b> $boreLine
• <b>Auto-Login:</b> $(Escape-Html $script:autoLoginStatus)
• <b>Cong RDP 3389:</b> $(if (Test-LocalPort 3389) { 'Dang nghe' } else { 'Can kiem tra' })

<b>LENH DIEU KHIEN QUA TELE</b>
• /reset_ts — Cuong ep reset Tailscale &amp; gui lai IP
• /reset_ts_hard — Xoa state cu (co backup) &amp; auth lai Tailscale
• /reset_bore — Khoi dong lai Bore &amp; lay cong moi
• /reset_rdp — Restart dich vu RDP &amp; ap lai Auto-Login
• /cmd &lt;lenh&gt; — Chay lenh PowerShell cuu ho (timeout 30s)
• /status — Xem trang thai truc tiep
• /help — Xem huong dan lenh
"@
}

function Protect-SecretOutput([string]$text) {
    if (-not $text) { return '' }
    $out = $text
    foreach ($secretVal in @($pass, $tsKey, $tgToken)) {
        if ($secretVal -and $secretVal.Length -ge 4) {
            $out = $out.Replace($secretVal, '***REDACTED***')
        }
    }
    return $out
}

function Format-TelegramPre([string]$text, [int]$maxEncodedLen = 3500) {
    if (-not $text) { return '(khong co output)' }
    $clean = (Protect-SecretOutput $text).TrimEnd()
    if (-not $clean) { return '(khong co output)' }
    $truncated = $false
    if ($clean.Length -gt 3200) {
        $clean = $clean.Substring(0, 3200)
        $truncated = $true
    }
    $encoded = Escape-Html $clean
    while ($encoded.Length -gt $maxEncodedLen -and $clean.Length -gt 100) {
        $clean = $clean.Substring(0, [int]($clean.Length * 0.8))
        $encoded = Escape-Html $clean
        $truncated = $true
    }
    if ($truncated) {
        return "<pre>$encoded</pre>`n<i>...(output da duoc cat bot)</i>"
    }
    return "<pre>$encoded</pre>"
}

function Invoke-RemotePowerShell([string]$commandText, [int]$timeoutSec = 30) {
    $pwshExe = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
    if (-not $pwshExe) { $pwshExe = (Get-Command powershell -ErrorAction SilentlyContinue).Source }
    if (-not $pwshExe) {
        return [PSCustomObject]@{ ExitCode = -1; StdOut = ''; StdErr = 'Khong tim thay pwsh/powershell'; TimedOut = $false }
    }
    # Ep UTF-8 output va tat progress bar de tra ket qua sach se
    $wrapped = '$ProgressPreference=''SilentlyContinue''; [Console]::OutputEncoding=[System.Text.Encoding]::UTF8; ' + $commandText
    $encodedCmd = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($wrapped))
    return Invoke-ProcessWithTimeout $pwshExe @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encodedCmd) $timeoutSec
}

function Build-StatusTelegramMessage {
    $memStr = 'N/A'
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $freeGb = [Math]::Round($os.FreePhysicalMemory / 1MB, 2)
        $totGb = [Math]::Round($os.TotalVisibleMemorySize / 1MB, 2)
        $memStr = "$freeGb / $totGb GB trong"
    } catch {}
    $boreAlive = ($script:boreProc -and -not $script:boreProc.HasExited)
    $boreStr = if ($boreAlive -and $script:borePort) { "<code>bore.pub:$(Escape-Html $script:borePort)</code> (PID $($script:boreProc.Id))" } else { 'Offline' }
    $rdpSvc = Get-Service -Name TermService -ErrorAction SilentlyContinue
    $rdpState = if ($rdpSvc) { "$($rdpSvc.Status) | Port 3389: $(Test-LocalPort 3389)" } else { 'Unknown' }

    return @"
<b>TRANG THAI PHIEN #$runNumber</b>
• <b>Con lai:</b> <code>$(Format-RemainingTime)</code> (het luc <code>$endVnStr</code>)
• <b>Tailscale:</b> State=<code>$(Escape-Html $script:tsState)</code> | Online=<code>$script:tsOnline</code>
• <b>Tailscale IP:</b> <code>$(Escape-Html $script:tsIp)</code> | Host=<code>$(Escape-Html $script:tsHostname)</code>
• <b>So lan reset TS:</b> $script:tsResetCount
• <b>Bore:</b> $boreStr | Reset: $script:boreResetCount
• <b>RDP:</b> $(Escape-Html $rdpState)
• <b>RAM:</b> $memStr
"@
}

function Handle-TelegramCommands {
    if (-not $tgToken -or -not $tgChatId) { return }
    try {
        $uri = "https://api.telegram.org/bot$tgToken/getUpdates?offset=$script:lastTgOffset&timeout=0"
        $resp = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec 10 -ErrorAction Stop
        if (-not $resp.ok -or -not $resp.result) { return }

        foreach ($upd in $resp.result) {
            $script:lastTgOffset = ([int64]$upd.update_id) + 1
            $msg = $upd.message
            if (-not $msg -or -not $msg.chat -or -not $msg.text) { continue }

            # Chi chap nhan lenh tu dung Chat ID va dung nguoi gui da cau hinh
            if ([string]$msg.chat.id -ne $tgChatId) { continue }
            if ($msg.from -and ([string]$msg.from.id -ne $tgChatId)) { continue }
            # Bo qua tin nhan cu truoc khi phien khoi dong
            if ($msg.date -and ([int64]$msg.date -lt ($sessionStartUnix - 5))) { continue }

            $rawText = ([string]$msg.text).Trim()
            $firstToken = ($rawText -split '\s+')[0].ToLowerInvariant()
            # Ho tro ca /cmd@ten_bot
            $cmd = ($firstToken -split '@')[0]

            switch ($cmd) {
                { $_ -in '/reset_ts', '/reset', '/resettailscale' } {
                    [void](Send-Telegram "<b>[Phien #$runNumber]</b> Dang cuong ep reset Tailscale...")
                    $res = Reset-Tailscale -mode 'hard' -reason 'telegram_command'
                    if ($res.Ok) {
                        $dnsExtra = if ($script:tsDnsName) { "`n• <b>DNS:</b> <code>$(Escape-Html $script:tsDnsName)</code>" } else { '' }
                        [void](Send-Telegram "<b>[Phien #$runNumber] Reset Tailscale thanh cong!</b>`n• <b>IP:</b> <code>$(Escape-Html $script:tsIp)</code>`n• <b>Hostname:</b> <code>$(Escape-Html $script:tsHostname)</code>$dnsExtra`n• <b>User:</b> <code>$(Escape-Html $user)</code>")
                    } else {
                        [void](Send-Telegram "<b>[Phien #$runNumber] Reset Tailscale chua thanh cong:</b>`n<code>$(Escape-Html $res.Detail)</code>`nThu dung /reset_ts_hard neu authkey dung duoc nhieu lan.")
                    }
                }
                '/reset_ts_hard' {
                    [void](Send-Telegram "<b>[Phien #$runNumber]</b> Dang deep-reset Tailscale (backup &amp; xoa state cu, auth lai)...")
                    $res = Reset-Tailscale -mode 'wipe' -reason 'telegram_hard_reset'
                    if ($res.Ok) {
                        $dnsExtra = if ($script:tsDnsName) { "`n• <b>DNS:</b> <code>$(Escape-Html $script:tsDnsName)</code>" } else { '' }
                        [void](Send-Telegram "<b>[Phien #$runNumber] Deep-reset Tailscale thanh cong!</b>`n• <b>IP:</b> <code>$(Escape-Html $script:tsIp)</code>`n• <b>Hostname:</b> <code>$(Escape-Html $script:tsHostname)</code>$dnsExtra")
                    } else {
                        [void](Send-Telegram "<b>[Phien #$runNumber] Deep-reset Tailscale that bai:</b>`n<code>$(Escape-Html $res.Detail)</code>")
                    }
                }
                '/reset_bore' {
                    [void](Send-Telegram "<b>[Phien #$runNumber]</b> Dang khoi dong lai Bore...")
                    $script:boreResetCount++
                    $bRes = Start-BoreTunnel -preferredPort '' -MaxRandomAttempts 2 -WaitSeconds 15
                    if ($bRes.Ok) {
                        [void](Send-Telegram "<b>[Phien #$runNumber] Bore da ket noi lai!</b>`n• <b>Dia chi:</b> <code>bore.pub:$(Escape-Html $bRes.Port)</code>")
                    } else {
                        [void](Send-Telegram "<b>[Phien #$runNumber] Loi khoi dong lai Bore:</b>`n<code>$(Escape-Html $bRes.Detail)</code>")
                    }
                }
                '/reset_rdp' {
                    [void](Send-Telegram "<b>[Phien #$runNumber]</b> Dang restart dich vu RDP &amp; ap lai Auto-Login...")
                    Configure-PowerAndRdp
                    Enable-FastAutoLogin $user $pass
                    [void](Invoke-ProcessWithTimeout 'sc.exe' @('stop', 'TermService') 10)
                    Start-Sleep -Seconds 2
                    [void](Invoke-ProcessWithTimeout 'sc.exe' @('start', 'TermService') 10)
                    Start-Sleep -Seconds 2
                    [void](Send-Telegram "<b>[Phien #$runNumber] Da restart RDP.</b> Cong 3389: <code>$(Test-LocalPort 3389)</code>")
                }
                '/cmd' {
                    $cmdBody = ''
                    if ($rawText -match '^/cmd(?:@\S+)?(?:\s+([\s\S]*))?$') {
                        $cmdBody = ([string]$Matches[1]).Trim()
                    }
                    if (-not $cmdBody) {
                        [void](Send-Telegram "<b>[Phien #$runNumber]</b> Cu phap: <code>/cmd &lt;lenh PowerShell&gt;</code>`nVi du: <code>/cmd Get-Service Tailscale,TermService</code>")
                        break
                    }
                    $execRes = Invoke-RemotePowerShell $cmdBody 30
                    if ($execRes.TimedOut) {
                        [void](Send-Telegram "<b>[Phien #$runNumber] /cmd TIMEOUT (30s)</b> — da dung tien trinh con.")
                    } else {
                        $combinedOut = ''
                        if ($execRes.StdOut) { $combinedOut += $execRes.StdOut }
                        if ($execRes.StdErr) {
                            if ($combinedOut) { $combinedOut += "`n--- STDERR ---`n" }
                            $combinedOut += $execRes.StdErr
                        }
                        $statusLabel = "Exit: $($execRes.ExitCode)"
                        [void](Send-Telegram "<b>[Phien #$runNumber] /cmd</b> (<code>$statusLabel</code>)`n$(Format-TelegramPre $combinedOut)")
                    }
                }
                '/status' {
                    [void](Update-TailscaleStatus)
                    [void](Send-Telegram (Build-StatusTelegramMessage))
                }
                '/help' {
                    [void](Send-Telegram @"
<b>LENH DIEU KHIEN (Phien #$runNumber)</b>
• /reset_ts — Cuong ep restart service &amp; ket noi lai Tailscale
• /reset_ts_hard — Xoa state cu (co backup tu dong) &amp; dang nhap lai Tailscale
• /reset_bore — Khoi dong lai Bore tunnel &amp; lay cong moi
• /reset_rdp — Restart TermService, Firewall &amp; Auto-Login
• /cmd &lt;lenh&gt; — Chay PowerShell cuu ho tu xa (timeout 30s, che secret)
• /status — Xem tinh trang live (IP, cong Bore, RAM, thoi gian con lai)
"@)
                }
            }
        }
    } catch {
        Write-Host "[TG] Loi polling: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

Initialize-TelegramOffset
Write-Host '[4/5] Dang gui thong tin phien qua Telegram...' -ForegroundColor Cyan
if ($tgToken -and $tgChatId) {
    $sent = Send-Telegram (Build-StartupTelegramMessage)
    Write-Host ("[4/5] Gui Telegram startup: {0}" -f $sent) -ForegroundColor Green
} else {
    Write-Host '[4/5] Chua cau hinh TELEGRAM_BOT_TOKEN / TELEGRAM_CHAT_ID trong Secrets!' -ForegroundColor Yellow
}

# ------------------------------------------------------------------------------
# 6. WATCHDOG LOOP 6 TIENG (TU PHUC HOI TAILSCALE + BORE + NHAN LENH TELEGRAM)
# ------------------------------------------------------------------------------
Write-Host '[5/5] Vao che do duy tri & Watchdog 6 tieng (Telegram + Tailscale + Bore)...' -ForegroundColor Cyan

$tsFailStreak = 0
$lastTsResetAt = [DateTime]::UtcNow.AddMinutes(-5)
$lastTsAlertAt = [DateTime]::UtcNow.AddHours(-1)
$lastTsCheckAt = [DateTime]::UtcNow
$lastBoreCheckAt = [DateTime]::UtcNow
$boreBackoffSec = 30
$lastKnownTsIp = $script:tsIp
$lastKnownTsHost = $script:tsHostname
$lastTgPollAt = [DateTime]::UtcNow.AddSeconds(-10)

try {
    while ([DateTime]::UtcNow -lt $sessionEndUtc) {
        $now = [DateTime]::UtcNow

        # A. Poll lenh tu Telegram moi 6 giay
        if (($now - $lastTgPollAt).TotalSeconds -ge 6) {
            $lastTgPollAt = $now
            Handle-TelegramCommands
        }

        # B. Watchdog Tailscale moi 20 giay
        if ($tsKey -and (($now - $lastTsCheckAt).TotalSeconds -ge 20)) {
            $lastTsCheckAt = $now
            $tsHealthy = Update-TailscaleStatus
            if ($tsHealthy) {
                $tsFailStreak = 0
                if (($script:tsIp -ne $lastKnownTsIp) -or ($script:tsHostname -ne $lastKnownTsHost)) {
                    $lastKnownTsIp = $script:tsIp
                    $lastKnownTsHost = $script:tsHostname
                    [void](Send-Telegram "<b>[Phien #$runNumber] Cap nhat Tailscale:</b>`n• <b>IP:</b> <code>$(Escape-Html $script:tsIp)</code>`n• <b>Hostname:</b> <code>$(Escape-Html $script:tsHostname)</code>")
                }
            } else {
                $tsFailStreak++
                Write-Host "[WATCHDOG] Tailscale khong on dinh (streak=$tsFailStreak, state=$script:tsState, online=$script:tsOnline)" -ForegroundColor Yellow

                # Cho 2 lan lien tiep (~40s) va cach lan reset truoc >= 35s de tranh kick phien oan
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
                        [void](Send-Telegram "<b>[Phien #$runNumber] Watchdog da tu phuc hoi Tailscale ($mode)!</b>`n• <b>Truoc do:</b> <code>$(Escape-Html $prevState)</code>`n• <b>IP:</b> <code>$(Escape-Html $script:tsIp)</code>`n• <b>Hostname:</b> <code>$(Escape-Html $script:tsHostname)</code>")
                    } elseif ($tsFailStreak -ge 4 -and (([DateTime]::UtcNow - $lastTsAlertAt).TotalMinutes -ge 10)) {
                        $lastTsAlertAt = [DateTime]::UtcNow
                        $boreHint = if ($script:borePort) { "<code>bore.pub:$(Escape-Html $script:borePort)</code>" } else { 'offline' }
                        [void](Send-Telegram "<b>[Phien #$runNumber] Canh bao:</b> Tailscale mat ket noi (<code>$(Escape-Html $script:tsState)</code>). Da thu tu phuc hoi nhung chua thanh cong. Ban co the thu /reset_ts_hard hoac dung Bore ($boreHint).")
                    }
                }
            }
        }

        # C. Watchdog Bore (co backoff thong minh + log ly do neu rot)
        if (($now - $lastBoreCheckAt).TotalSeconds -ge $boreBackoffSec) {
            $lastBoreCheckAt = $now
            $boreDead = (-not $script:boreProc) -or $script:boreProc.HasExited -or (-not $script:borePort)
            if ($boreDead) {
                $livedSec = 0
                if ($script:boreStartedAt -ne [DateTime]::MinValue) {
                    $livedSec = [int]([DateTime]::UtcNow - $script:boreStartedAt).TotalSeconds
                }
                $exitTail = ''
                if ($script:boreProc -and $script:boreProc.HasExited) {
                    $raw = (Strip-Ansi (Read-SharedFile $boreOutLog)) + ' ' + (Strip-Ansi (Read-SharedFile $boreErrLog))
                    $raw = ($raw -replace '\s+', ' ').Trim()
                    if ($raw.Length -gt 160) { $raw = $raw.Substring(0, 160) }
                    $exitTail = "code=$($script:boreProc.ExitCode) lived=${livedSec}s $raw"
                }
                $oldPort = if ($script:borePort) { $script:borePort } else { '' }
                Write-Host "[WATCHDOG] Bore mat ket noi ($exitTail), dang khoi dong lai..." -ForegroundColor Yellow
                $script:boreResetCount++
                $bRes = Start-BoreTunnel -preferredPort $oldPort -MaxRandomAttempts 1 -WaitSeconds 12
                if ($bRes.Ok) {
                    Write-Host "[WATCHDOG] Bore da khoi dong lai: bore.pub:$($bRes.Port)" -ForegroundColor Green
                    if ($livedSec -ge 90) {
                        $boreBackoffSec = 30
                    } else {
                        # Neu Bore vua song duoc <90s lai chet, tang backoff tranh spam loop
                        $boreBackoffSec = [Math]::Min(300, $boreBackoffSec * 2)
                    }
                    if ($bRes.Port -ne $oldPort) {
                        [void](Send-Telegram "<b>[Phien #$runNumber] Bore da tu ket noi lai!</b>`n• <b>Dia chi moi:</b> <code>bore.pub:$(Escape-Html $bRes.Port)</code>")
                    }
                } else {
                    Write-Host "[WATCHDOG] Bore loi: $($bRes.Detail)" -ForegroundColor Yellow
                    $boreBackoffSec = [Math]::Min(300, $boreBackoffSec * 2)
                }
            } else {
                $boreBackoffSec = 30
            }
        }

        Start-Sleep -Seconds 2
    }
} finally {
    Stop-BoreTunnel
    Remove-Item $tempWork -Recurse -Force -ErrorAction SilentlyContinue
}
