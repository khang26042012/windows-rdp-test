# ==============================================================================
# KHANG CLOUD - INDEPENDENT TELEGRAM BOT & RESCUE DAEMON
# Chay rieng tien trinh voi CPU Priority AboveNormal de khong bao gio treo theo watchdog
# ==============================================================================

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

try {
    [System.Diagnostics.Process]::GetCurrentProcess().PriorityClass = [System.Diagnostics.ProcessPriorityClass]::AboveNormal
} catch {}

$stateDir = if ($env:STATE_DIR -and $env:STATE_DIR.Trim() -ne '') { $env:STATE_DIR.Trim() } else { Join-Path $env:TEMP 'rdp_node_state' }
$statusFile = Join-Path $stateDir 'status.json'
$resetTunnelsFlag = Join-Path $stateDir 'reset_tunnels.flag'
$chatgptStatusFile = Join-Path $stateDir 'chatgpt_status.txt'
$firefoxUriFile = Join-Path $stateDir 'firefox_uri.txt'
$stopFlag = Join-Path $stateDir 'stop_bot.flag'
$hbMsgIdFile = Join-Path $stateDir 'heartbeat_msgid.txt'

$tgToken = if ($env:TELEGRAM_BOT_TOKEN) { $env:TELEGRAM_BOT_TOKEN.Trim() } else { '' }
$tgChatId = if ($env:TELEGRAM_CHAT_ID) { $env:TELEGRAM_CHAT_ID.Trim() } else { '' }
$user = if ($env:RDP_USER) { $env:RDP_USER.Trim() } else { 'khangmc' }
$pass = if ($env:RESOLVED_RDP_PASS) { $env:RESOLVED_RDP_PASS } else { '' }
$tsKey = if ($env:RESOLVED_TS_KEY) { $env:RESOLVED_TS_KEY } else { '' }
$tsRequestedHostname = if ($env:TS_HOSTNAME_CLEAN) { $env:TS_HOSTNAME_CLEAN } else { 'windows-test' }
$repoName = if ($env:REPO_NAME) { $env:REPO_NAME } else { 'unknown' }
$runNumber = if ($env:RUN_NUMBER) { $env:RUN_NUMBER } else { 'N/A' }
$runId = if ($env:RUN_ID) { $env:RUN_ID } else { 'N/A' }
$rcloneB64 = if ($env:RCLONE_CONFIG_BASE64) { $env:RCLONE_CONFIG_BASE64.Trim() } else { '' }
$rcloneRemote = if ($env:RCLONE_REMOTE -and $env:RCLONE_REMOTE.Trim() -ne '') { $env:RCLONE_REMOTE.Trim() } else { 'gdrive:RDP_Backups' }
$backupPass = if ($env:BACKUP_PASS) { $env:BACKUP_PASS } else { '' }

$sessionStartUnix = if ($env:SESSION_START_UNIX) { [int64]$env:SESSION_START_UNIX } else { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
$sessionEndUnix = if ($env:SESSION_END_UNIX) { [int64]$env:SESSION_END_UNIX } else { $sessionStartUnix + 21600 }
$vnOffset = [TimeSpan]::FromHours(7)
$endVnStr = [DateTimeOffset]::FromUnixTimeSeconds($sessionEndUnix).UtcDateTime.Add($vnOffset).ToString('HH:mm:ss dd/MM/yyyy')

if (-not $tgToken -or -not $tgChatId) {
    exit 0
}

$script:lastTgOffset = 0
$script:heartbeatMsgId = $null
if (Test-Path $hbMsgIdFile) {
    $rawId = (Get-Content $hbMsgIdFile -Raw -ErrorAction SilentlyContinue).Trim()
    if ($rawId -match '^\d+$') { $script:heartbeatMsgId = [int64]$rawId }
}

# ------------------------------------------------------------------------------
# HELPERS
# ------------------------------------------------------------------------------
function Escape-Html([string]$text) {
    if ($null -eq $text) { return '' }
    return [System.Net.WebUtility]::HtmlEncode($text)
}

function Protect-SecretOutput([string]$text) {
    if (-not $text) { return '' }
    $out = $text
    foreach ($secretVal in @($pass, $tsKey, $tgToken, $backupPass, $rcloneB64)) {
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

function Invoke-TgApi([string]$method, [hashtable]$bodyObj, [int]$timeoutSec = 15) {
    $uri = "https://api.telegram.org/bot$tgToken/$method"
    $payload = $bodyObj | ConvertTo-Json -Depth 5
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
            $resp = Invoke-RestMethod -Uri $uri -Method Post -Body $bodyBytes -ContentType 'application/json; charset=utf-8' -TimeoutSec $timeoutSec -ErrorAction Stop
            if ($resp.ok) { return $resp }
        } catch {
            if ($attempt -lt 2) { Start-Sleep -Seconds 2 }
        }
    }
    return $null
}

function Send-Telegram([string]$htmlMessage) {
    $resp = Invoke-TgApi 'sendMessage' @{
        chat_id                  = $tgChatId
        text                     = $htmlMessage
        parse_mode               = 'HTML'
        disable_web_page_preview = $true
    }
    return [bool]($resp -and $resp.ok)
}

function Send-TelegramDocument([string]$filePath, [string]$caption) {
    if (-not (Test-Path $filePath)) { return $false }
    $curl = (Get-Command curl.exe -ErrorAction SilentlyContinue).Source
    if (-not $curl) { return $false }
    $res = Invoke-ProcessWithTimeout $curl @(
        '-sS', '-X', 'POST',
        "https://api.telegram.org/bot$tgToken/sendDocument",
        '-F', "chat_id=$tgChatId",
        '-F', "caption=$caption",
        '-F', "document=@$filePath"
    ) 120
    return (-not $res.TimedOut -and $res.ExitCode -eq 0 -and $res.StdOut -match '"ok"\s*:\s*true')
}

function Read-SharedStatus {
    if (-not (Test-Path $statusFile)) { return $null }
    try {
        $raw = Get-Content $statusFile -Raw -ErrorAction Stop
        return ($raw | ConvertFrom-Json -ErrorAction Stop)
    } catch { return $null }
}

function Format-RemainingTime {
    $remSec = $sessionEndUnix - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ($remSec -le 0) { return '00:00:00' }
    $ts = [TimeSpan]::FromSeconds($remSec)
    return ('{0:D2}:{1:D2}:{2:D2}' -f [int][Math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds)
}

function Test-LocalPort([int]$port) {
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect('127.0.0.1', $port, $null, $null)
        $ok = $ar.AsyncWaitHandle.WaitOne(1200, $false)
        if ($ok) { $client.EndConnect($ar); $client.Close(); return $true }
        $client.Close()
    } catch {}
    return $false
}

function Find-TailscaleExe {
    foreach ($c in @("${Env:ProgramFiles}\Tailscale\tailscale.exe", "${Env:ProgramFiles(x86)}\Tailscale\tailscale.exe")) {
        if (Test-Path $c) { return $c }
    }
    return $null
}

function Build-StatusText {
    $st = Read-SharedStatus
    $nowVn = [DateTime]::UtcNow.Add($vnOffset).ToString('HH:mm:ss dd/MM/yyyy')
    $memStr = 'N/A'
    $cpuStr = 'N/A'
    $diskStr = 'N/A'
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $freeGb = [Math]::Round($os.FreePhysicalMemory / 1MB, 2)
        $totGb = [Math]::Round($os.TotalVisibleMemorySize / 1MB, 2)
        $memStr = "$freeGb / $totGb GB trong"
    } catch {}
    try {
        $cpuLoad = (Get-CimInstance Win32_Processor -ErrorAction Stop | Measure-Object -Property LoadPercentage -Average).Average
        $cpuStr = "$([Math]::Round($cpuLoad, 0))%"
    } catch {}
    try {
        $drv = Get-PSDrive -Name C -ErrorAction Stop
        $diskStr = "$([Math]::Round($drv.Free / 1GB, 1)) GB trong"
    } catch {}

    $tsInfo = if ($st) { "IP=<code>$(Escape-Html $st.tsIp)</code> | Host=<code>$(Escape-Html $st.tsHostname)</code> | State=<code>$(Escape-Html $st.tsState)</code>" } else { 'Dang khoi tao...' }
    $boreInfo = if ($st -and $st.borePort) { "<code>bore.pub:$(Escape-Html $st.borePort)</code>" } else { 'Offline' }
    $ngrokInfo = if ($st -and $st.ngrokAddr) { "<code>$(Escape-Html $st.ngrokAddr)</code>" } else { 'Tat' }
    $cfInfo = if ($st -and $st.cfUrl) { "<code>$(Escape-Html $st.cfUrl)</code>" } else { 'Tat' }
    $sshInfo = if ($st -and $st.sshReady) { 'Port 22 dang nghe' } else { 'Chua bat' }
    $cgStatus = if (Test-Path $chatgptStatusFile) { (Get-Content $chatgptStatusFile -Raw -ErrorAction SilentlyContinue).Trim() } else { 'Dang cho' }
    $rdp3389 = Test-LocalPort 3389
    $lastBak = if ($st -and $st.lastBackup) { Escape-Html $st.lastBackup } else { 'Chua co' }

    $qRes = Invoke-ProcessWithTimeout 'quser.exe' @() 5
    $sessCount = 0
    if ($qRes.StdOut) {
        $sessCount = ($qRes.StdOut -split "`r?`n" | Where-Object { $_ -match '\s+(Active|Disc)\s+' }).Count
    }

    return @"
<b>STATUS PHIEN #$runNumber</b> (Cap nhat: <code>$nowVn</code>)
• <b>Con lai:</b> <code>$(Format-RemainingTime)</code> (het luc <code>$endVnStr</code>)
• <b>CPU / RAM / Disk C:</b> <code>$cpuStr</code> | $memStr | $diskStr
• <b>RDP 3389:</b> <code>$rdp3389</code> | Phien dang mo: <code>$sessCount</code>
• <b>Tailscale:</b> $tsInfo
• <b>OpenSSH:</b> $sshInfo
• <b>Bore:</b> $boreInfo | <b>ngrok:</b> $ngrokInfo
• <b>Cloudflare SSH:</b> $cfInfo
• <b>ChatGPT app:</b> $(Escape-Html $cgStatus)
• <b>Backup gan nhat:</b> $lastBak
"@
}

function Update-Heartbeat {
    $html = Build-StatusText
    if ($script:heartbeatMsgId) {
        $resp = Invoke-TgApi 'editMessageText' @{
            chat_id                  = $tgChatId
            message_id               = $script:heartbeatMsgId
            text                     = $html
            parse_mode               = 'HTML'
            disable_web_page_preview = $true
        }
        if ($resp -and $resp.ok) { return }
    }
    $sendResp = Invoke-TgApi 'sendMessage' @{
        chat_id                  = $tgChatId
        text                     = $html
        parse_mode               = 'HTML'
        disable_web_page_preview = $true
    }
    if ($sendResp -and $sendResp.ok -and $sendResp.result.message_id) {
        $script:heartbeatMsgId = [int64]$sendResp.result.message_id
        Set-Content -Path $hbMsgIdFile -Value ([string]$script:heartbeatMsgId) -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-KickRdpSessions {
    $qRes = Invoke-ProcessWithTimeout 'quser.exe' @() 8
    $out = $qRes.StdOut
    if (-not $out) { return "Khong doc duoc danh sach phien RDP: $($qRes.StdErr)" }

    $killed = @()
    foreach ($line in ($out -split "`r?`n")) {
        $clean = ($line -replace '^>', '').Trim()
        if ($clean -match '^(\S+)\s+(?:\S+\s+)?(\d+)\s+(Active|Disc)\s+') {
            $sUser = $Matches[1]
            $sId = $Matches[2]
            if ($sId -eq '0' -or $clean -match '\bconsole\b') { continue }
            if ($sUser -ieq $user -or $sUser -ieq 'runneradmin') {
                [void](Invoke-ProcessWithTimeout 'rwinsta.exe' @($sId) 8)
                $killed += "$sUser (#$sId)"
            }
        }
    }
    if ($killed.Count -gt 0) {
        return "Da go phien RDP bi ket: $($killed -join ', ')"
    }
    return "Khong tim thay phien RDP user nao bi ket.`n$out"
}

function Invoke-KillHeavy([string]$target = '') {
    $protected = @('Runner.Listener', 'Runner.Worker', 'Runner.Provisioner', 'tailscaled', 'tailscale-ipn', 'pwsh', 'sshd', 'svchost', 'explorer', 'winlogon', 'csrss', 'lsass', 'services', 'smss', 'System', 'Idle', 'dwm')
    $killed = @()
    $targets = if ($target) { @($target -replace '\.exe$', '') } else { @('mpv', 'ffmpeg') }
    if ($target -eq 'all') { $targets = @('mpv', 'ffmpeg', 'chrome', 'firefox', 'msedge', 'Lively') }

    foreach ($t in $targets) {
        if ($protected -contains $t) { continue }
        $procs = Get-Process -Name $t -ErrorAction SilentlyContinue
        foreach ($proc in $procs) {
            try {
                Stop-Process -Id $proc.Id -Force -ErrorAction Stop
                $killed += "$($proc.ProcessName)($($proc.Id))"
            } catch {}
        }
    }

    $top = Get-Process | Sort-Object -Property WS -Descending | Select-Object -First 5 | ForEach-Object {
        "$($_.ProcessName) ($([Math]::Round($_.WS/1MB,0)) MB)"
    }
    $kLine = if ($killed.Count -gt 0) { "Da tat: $($killed -join ', ')" } else { 'Khong co tien trinh nao khop de tat.' }
    return "$kLine`nTop RAM: $($top -join ' | ')"
}

function Invoke-ResetTailscaleFromBot([bool]$wipeState = $false) {
    $tsExe = Find-TailscaleExe
    if (-not $tsExe) { return 'Khong tim thay tailscale.exe.' }

    [void](Invoke-ProcessWithTimeout $tsExe @('down') 10)
    [void](Invoke-ProcessWithTimeout 'sc.exe' @('stop', 'Tailscale') 10)
    Start-Sleep -Seconds 2
    Get-Process -Name 'tailscaled', 'tailscale-ipn' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2

    $statePath = Join-Path $env:ProgramData 'Tailscale\server-state.conf'
    $bakPath = Join-Path $stateDir 'server-state.bot.bak'
    $backedUp = $false
    if ($wipeState -and (Test-Path $statePath)) {
        Copy-Item $statePath $bakPath -Force -ErrorAction SilentlyContinue
        $backedUp = Test-Path $bakPath
        Remove-Item $statePath -Force -ErrorAction SilentlyContinue
    }

    [void](Invoke-ProcessWithTimeout 'sc.exe' @('start', 'Tailscale') 10)
    Start-Sleep -Seconds 3

    $upArgs = @('up')
    if ($tsKey) { $upArgs += "--authkey=$tsKey" }
    $upArgs += "--hostname=$tsRequestedHostname"
    $upArgs += '--unattended'
    $upArgs += '--accept-routes'
    $upArgs += '--reset'
    $upRes = Invoke-ProcessWithTimeout $tsExe $upArgs 45

    if ($wipeState -and ($upRes.TimedOut -or $upRes.ExitCode -ne 0) -and $backedUp -and (Test-Path $bakPath)) {
        [void](Invoke-ProcessWithTimeout 'sc.exe' @('stop', 'Tailscale') 10)
        Start-Sleep -Seconds 1
        Copy-Item $bakPath $statePath -Force -ErrorAction SilentlyContinue
        [void](Invoke-ProcessWithTimeout 'sc.exe' @('start', 'Tailscale') 10)
        Start-Sleep -Seconds 2
        [void](Invoke-ProcessWithTimeout $tsExe @('up', '--unattended', '--accept-routes') 25)
    }

    Start-Sleep -Seconds 3
    $ipRes = Invoke-ProcessWithTimeout $tsExe @('ip', '-4') 8
    $ip = if ($ipRes.StdOut.Trim() -match '^\d+\.\d+\.\d+\.\d+$') { $ipRes.StdOut.Trim() } else { 'Chua co IP' }
    return "IP=$ip | Exit=$($upRes.ExitCode)"
}

function Invoke-BackupNow([string]$customPath = '') {
    $7z = 'C:\Program Files\7-Zip\7z.exe'
    if (-not (Test-Path $7z)) { return 'Khong tim thay 7z.exe.' }

    $sources = @()
    if ($customPath -and (Test-Path $customPath)) {
        $sources += $customPath
    } else {
        foreach ($p in @("C:\Users\$user\Desktop", "C:\Users\$user\Documents", "C:\Users\$user\Downloads")) {
            if (Test-Path $p) { $sources += $p }
        }
    }
    if ($sources.Count -eq 0) { return 'Khong co thu muc nao de backup.' }

    $stamp = [DateTime]::UtcNow.Add($vnOffset).ToString('yyyyMMdd_HHmmss')
    $archiveName = "rdp_backup_run${runNumber}_$stamp.7z"
    $archivePath = Join-Path $stateDir $archiveName
    if (Test-Path $archivePath) { Remove-Item $archivePath -Force -ErrorAction SilentlyContinue }

    $zipArgs = @('a', '-t7z', '-mx=3', '-xr!*.iso', '-xr!*.vhdx', '-xr!*.vmdk')
    if ($backupPass) {
        $zipArgs += "-p$backupPass"
        $zipArgs += '-mhe=on'
    }
    $zipArgs += $archivePath
    $zipArgs += $sources

    $zRes = Invoke-ProcessWithTimeout $7z $zipArgs 120
    if (-not (Test-Path $archivePath)) {
        return "Nen backup that bai (exit=$($zRes.ExitCode)). $($zRes.StdErr)"
    }
    $sizeMb = [Math]::Round((Get-Item $archivePath).Length / 1MB, 2)
    $results = @("Da nen: $archiveName ($sizeMb MB)")

    # 1. Upload qua rclone neu co RCLONE_CONFIG_BASE64
    if ($rcloneB64) {
        $rcloneExe = Join-Path $stateDir 'rclone.exe'
        if (-not (Test-Path $rcloneExe)) {
            $rcCmd = Get-Command rclone -ErrorAction SilentlyContinue
            if ($rcCmd) { $rcloneExe = $rcCmd.Source }
        }
        if (-not (Test-Path $rcloneExe)) {
            try {
                $rcZip = Join-Path $stateDir 'rclone.zip'
                Invoke-WebRequest -Uri 'https://downloads.rclone.org/rclone-current-windows-amd64.zip' -OutFile $rcZip -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
                $rcOut = Join-Path $stateDir 'rclone_ext'
                Expand-Archive -Path $rcZip -DestinationPath $rcOut -Force
                $foundExe = Get-ChildItem $rcOut -Recurse -Filter 'rclone.exe' | Select-Object -First 1
                if ($foundExe) { Copy-Item $foundExe.FullName $rcloneExe -Force }
                Remove-Item $rcZip, $rcOut -Recurse -Force -ErrorAction SilentlyContinue
            } catch {}
        }
        if (Test-Path $rcloneExe) {
            $rcConf = Join-Path $stateDir 'rclone.conf'
            [IO.File]::WriteAllBytes($rcConf, [Convert]::FromBase64String($rcloneB64))
            $rcRes = Invoke-ProcessWithTimeout $rcloneExe @('copy', $archivePath, $rcloneRemote, '--config', $rcConf) 180
            Remove-Item $rcConf -Force -ErrorAction SilentlyContinue
            if ($rcRes.ExitCode -eq 0) {
                $results += "rclone upload OK -> $rcloneRemote"
            } else {
                $results += "rclone loi (exit=$($rcRes.ExitCode)): $($rcRes.StdErr)"
            }
        } else {
            $results += 'Khong tai duoc rclone.exe'
        }
    }

    # 2. Gui thang qua Telegram neu <= 45 MB
    if ($sizeMb -le 45) {
        $encNote = if ($backupPass) { 'AES-256' } else { 'khong mat khau' }
        $sentDoc = Send-TelegramDocument $archivePath "[Phien #$runNumber] $archiveName ($sizeMb MB, $encNote)"
        $results += "Telegram file: $sentDoc"
    } elseif (-not $rcloneB64) {
        $results += 'File > 45 MB (vuot gioi han Telegram). Hay cau hinh RCLONE_CONFIG_BASE64 hoac truyen thu muc nho hon: /backup_now <path>'
    }

    Remove-Item $archivePath -Force -ErrorAction SilentlyContinue
    return ($results -join "`n")
}

function Invoke-RemotePowerShell([string]$commandText, [int]$timeoutSec = 30) {
    $pwshExe = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
    if (-not $pwshExe) { $pwshExe = (Get-Command powershell -ErrorAction SilentlyContinue).Source }
    if (-not $pwshExe) {
        return [PSCustomObject]@{ ExitCode = -1; StdOut = ''; StdErr = 'Khong tim thay pwsh'; TimedOut = $false }
    }
    $wrapped = '$ProgressPreference=''SilentlyContinue''; [Console]::OutputEncoding=[System.Text.Encoding]::UTF8; ' + $commandText
    $encodedCmd = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($wrapped))
    return Invoke-ProcessWithTimeout $pwshExe @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encodedCmd) $timeoutSec
}

# Drain old updates
try {
    $resp0 = Invoke-RestMethod -Uri "https://api.telegram.org/bot$tgToken/getUpdates?offset=-1&timeout=0" -Method Get -TimeoutSec 10 -ErrorAction Stop
    if ($resp0.ok -and $resp0.result -and $resp0.result.Count -gt 0) {
        $script:lastTgOffset = ([int64]$resp0.result[-1].update_id) + 1
    }
} catch {}

$lastHeartbeatAt = [DateTime]::UtcNow

while (-not (Test-Path $stopFlag)) {
    if ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge $sessionEndUnix) { break }

    try {
        $uri = "https://api.telegram.org/bot$tgToken/getUpdates?offset=$script:lastTgOffset&timeout=5"
        $resp = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec 15 -ErrorAction Stop
        if ($resp.ok -and $resp.result) {
            foreach ($upd in $resp.result) {
                $script:lastTgOffset = ([int64]$upd.update_id) + 1
                $msg = $upd.message
                if (-not $msg -or -not $msg.chat -or -not $msg.text) { continue }
                if ([string]$msg.chat.id -ne $tgChatId) { continue }
                if ($msg.from -and ([string]$msg.from.id -ne $tgChatId)) { continue }
                if ($msg.date -and ([int64]$msg.date -lt ($sessionStartUnix - 5))) { continue }

                $rawText = ([string]$msg.text).Trim()
                $firstToken = ($rawText -split '\s+')[0].ToLowerInvariant()
                $cmd = ($firstToken -split '@')[0]

                switch ($cmd) {
                    '/status' {
                        [void](Send-Telegram (Build-StatusText))
                    }
                    '/kick_rdp' {
                        [void](Send-Telegram "<b>[Phien #$runNumber]</b> Dang go phien RDP bi ket...`n$(Format-TelegramPre (Invoke-KickRdpSessions))")
                    }
                    '/reset_rdp' {
                        [void](Send-Telegram "<b>[Phien #$runNumber]</b> Dang restart TermService (co timeout)...")
                        reg add 'HKLM\System\CurrentControlSet\Control\Terminal Server' /v 'fDenyTSConnections' /t REG_DWORD /d 0 /f *>$null
                        reg add 'HKLM\System\CurrentControlSet\Control\Terminal Server' /v 'fSingleSessionPerUser' /t REG_DWORD /d 1 /f *>$null
                        [void](Invoke-ProcessWithTimeout 'sc.exe' @('stop', 'TermService') 10)
                        Start-Sleep -Seconds 2
                        [void](Invoke-ProcessWithTimeout 'sc.exe' @('start', 'TermService') 10)
                        Start-Sleep -Seconds 2
                        [void](Send-Telegram "<b>[Phien #$runNumber] Da restart TermService.</b> Cong 3389: <code>$(Test-LocalPort 3389)</code>")
                    }
                    { $_ -in '/reset_ts', '/reset', '/resettailscale' } {
                        [void](Send-Telegram "<b>[Phien #$runNumber]</b> Dang cuong ep reset Tailscale...")
                        $r = Invoke-ResetTailscaleFromBot -wipeState $false
                        [void](Send-Telegram "<b>[Phien #$runNumber] Ket qua reset Tailscale:</b> <code>$(Escape-Html $r)</code>")
                    }
                    '/reset_ts_hard' {
                        [void](Send-Telegram "<b>[Phien #$runNumber]</b> Dang deep-reset Tailscale (backup &amp; xoa state cu)...")
                        $r = Invoke-ResetTailscaleFromBot -wipeState $true
                        [void](Send-Telegram "<b>[Phien #$runNumber] Ket qua deep-reset Tailscale:</b> <code>$(Escape-Html $r)</code>")
                    }
                    '/reset_tunnels' {
                        Set-Content -Path $resetTunnelsFlag -Value ([DateTime]::UtcNow.ToString('o')) -Force -ErrorAction SilentlyContinue
                        [void](Send-Telegram "<b>[Phien #$runNumber]</b> Da gui yeu cau khoi dong lai Bore / ngrok / cloudflared.")
                    }
                    '/kill_heavy' {
                        $arg = ''
                        if ($rawText -match '^/kill_heavy(?:@\S+)?\s+(\S+)') { $arg = $Matches[1].Trim() }
                        [void](Send-Telegram "<b>[Phien #$runNumber] /kill_heavy</b>`n$(Format-TelegramPre (Invoke-KillHeavy $arg))")
                    }
                    '/backup_now' {
                        $bPath = ''
                        if ($rawText -match '^/backup_now(?:@\S+)?\s+([\s\S]+)$') { $bPath = $Matches[1].Trim().Trim('"') }
                        [void](Send-Telegram "<b>[Phien #$runNumber]</b> Dang nen &amp; backup...")
                        [void](Send-Telegram "<b>[Phien #$runNumber] Ket qua backup:</b>`n$(Format-TelegramPre (Invoke-BackupNow $bPath))")
                    }
                    '/chatgpt' {
                        $cg = if (Test-Path $chatgptStatusFile) { (Get-Content $chatgptStatusFile -Raw -ErrorAction SilentlyContinue).Trim() } else { 'Chua co trang thai.' }
                        [void](Send-Telegram "<b>[Phien #$runNumber] ChatGPT (9PLM9XGG6VKS):</b>`n<code>$(Escape-Html $cg)</code>")
                    }
                    '/firefox' {
                        $fu = if (Test-Path $firefoxUriFile) { (Get-Content $firefoxUriFile -Raw -ErrorAction SilentlyContinue).Trim() } else { 'ms-settings:defaultapps' }
                        [void](Send-Telegram "<b>[Phien #$runNumber] Firefox Default Apps URI:</b>`n<code>$(Escape-Html $fu)</code>")
                    }
                    '/cmd' {
                        $cmdBody = ''
                        if ($rawText -match '^/cmd(?:@\S+)?(?:\s+([\s\S]*))?$') { $cmdBody = ([string]$Matches[1]).Trim() }
                        if (-not $cmdBody) {
                            [void](Send-Telegram "Cu phap: <code>/cmd &lt;lenh PowerShell&gt;</code>")
                            break
                        }
                        $execRes = Invoke-RemotePowerShell $cmdBody 30
                        if ($execRes.TimedOut) {
                            [void](Send-Telegram "<b>[Phien #$runNumber] /cmd TIMEOUT (30s)</b> — da dung tien trinh con.")
                        } else {
                            $combined = ''
                            if ($execRes.StdOut) { $combined += $execRes.StdOut }
                            if ($execRes.StdErr) {
                                if ($combined) { $combined += "`n--- STDERR ---`n" }
                                $combined += $execRes.StdErr
                            }
                            [void](Send-Telegram "<b>[Phien #$runNumber] /cmd</b> (<code>Exit: $($execRes.ExitCode)</code>)`n$(Format-TelegramPre $combined)")
                        }
                    }
                    '/help' {
                        [void](Send-Telegram @"
<b>LENH CUU HO (Phien #$runNumber)</b>
• /status — Trang thai live (CPU, RAM, Disk, RDP, Tailscale, SSH, Tunnels)
• /kick_rdp — Tu go cac phien RDP bi ket (quser + rwinsta)
• /reset_rdp — Restart TermService (timeout an toan)
• /reset_ts — Cuong ep reset Tailscale
• /reset_ts_hard — Xoa state cu (co backup) &amp; auth lai Tailscale
• /reset_tunnels — Khoi dong lai Bore / ngrok / cloudflared
• /kill_heavy [ten|all] — Tat mpv/ffmpeg (hoac app/all) de cuu CPU/RAM
• /backup_now [path] — Nen 7z (AES-256 neu co BACKUP_PASS) gui Tele/rclone
• /cmd &lt;lenh&gt; — Chay PowerShell tu xa (timeout 30s, che secret)
• /chatgpt — Xem trang thai cai ChatGPT (msstore)
• /firefox — Xem URI mo Default Apps cho Firefox
"@)
                    }
                }
            }
        }
    } catch {
        Start-Sleep -Seconds 3
    }

    # Heartbeat cap nhat 1 tin nhan moi 20 phut (khong spam)
    if (([DateTime]::UtcNow - $lastHeartbeatAt).TotalMinutes -ge 20) {
        $lastHeartbeatAt = [DateTime]::UtcNow
        Update-Heartbeat
    }
}
