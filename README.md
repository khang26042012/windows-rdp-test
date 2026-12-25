# 🖥️ Windows RDP Test Node (5-Layer Rescue, Fast Auto-Login & Independent Telegram Bot)

Máy ảo Windows RDP nhẹ & bền bỉ trên GitHub Actions, gồm **5 nâng cấp chống treo/sập** và **5 đường cứu hộ độc lập**, không ghi file `.txt` công khai.

---

### 🔐 GitHub Secrets

**Bắt buộc:**
- `TAILSCALE_KEY` — Khuyên dùng *Reusable + Ephemeral* để tự dọn node cũ.
- `RDP_PASS` — Mật khẩu đăng nhập RDP (`khangmc` / `runneradmin`).
- `TELEGRAM_BOT_TOKEN` — Token bot Telegram điều khiển độc lập.
- `TELEGRAM_CHAT_ID` — Chat ID duy nhất được phép nhận thông tin và chạy lệnh.

**Tùy chọn (kích hoạt thêm tầng cứu hộ & auto-backup):**
- `SSH_PUBLIC_KEY` — Bật đăng nhập SSH bằng key (tắt password SSH & tự mở thêm Cloudflare Quick Tunnel SSH).
- `NGROK_AUTHTOKEN` — Tự mở tunnel `ngrok tcp` dự phòng (trỏ `:22` nếu có `SSH_PUBLIC_KEY`, ngược lại `:3389`).
- `RCLONE_CONFIG_BASE64` — Nội dung `rclone.conf` mã hóa Base64 để `/backup_now` & auto-backup đẩy thẳng lên Google Drive/cloud.
- `RCLONE_REMOTE` — Đích rclone (mặc định: `gdrive:RDP_Backups`).
- `BACKUP_PASS` — Mật khẩu mã hóa `7-Zip AES-256 (-mhe=on)` cho các file backup.

---

### 🛡️ 5 nâng cấp chống lỗi & 5 đường cứu hộ

**Chống lỗi từ gốc:**
1. Khóa `fSingleSessionPerUser = 1` — chấm dứt lỗi đẻ 2 phiên `khangmc` chiếm kín 2 slot RDP.
2. Ưu tiên CPU `AboveNormal` cho `tailscaled`, `sshd`, `Runner.*`, `tg_bot.ps1`; hạ `BelowNormal` cho `mpv`/`ffmpeg`; tắt `SysMain`, `WSearch`, `DiagTrack`, `wuauserv`.
3. Tách riêng tiến trình **`tg_bot.ps1`** khỏi watchdog + heartbeat `editMessageText` mỗi 20 phút + cảnh báo tài nguyên khi RAM trống `< 1.5 GB` hoặc CPU `>= 95%`.
4. Tất cả lệnh hệ thống & restart service đều có timeout chặt (`sc.exe` + `Wait(3000)` + `Kill($true)`).
5. Tự động mở trang **Default Apps cho Firefox** (`ms-settings:defaultapps?registeredAppUser=...` / `registeredAppMachine=...`) khi đăng nhập RDP và **cài ngầm ChatGPT** (`winget install --id 9PLM9XGG6VKS --exact --source msstore --accept-source-agreements --accept-package-agreements --silent --disable-interactivity`).

**5 đường cứu hộ độc lập:**
1. **RDP qua Tailscale** (`100.x.x.x`, Watchdog 2 mức + *Admin mode*).
2. **Telegram Bot độc lập** (`tg_bot.ps1`, chạy `AboveNormal` kể cả khi Tailscale/RDP/Tunnel chết).
3. **OpenSSH Server (`:22`)** qua Tailscale (và qua `ngrok TCP` nếu cấu hình `NGROK_AUTHTOKEN`).
4. **Cloudflare Tunnel (`cloudflared`)** cho SSH (tự bật khi có `SSH_PUBLIC_KEY`) + **Bore TCP** (đã fix regex không bắt nhầm `7835`).
5. **SMB (`445`) / WinRM (`5985`) chỉ trên interface `Tailscale`** (`\\<TS_IP>\c$`) + **Auto-Backup / `/backup_now`** (7z AES-256 → rclone / Telegram ≤ 45 MB).

---

### 🤖 Lệnh Telegram (`tg_bot.ps1`)

- `/status` — Xem trạng thái live (CPU, RAM, Disk, số phiên RDP, Tailscale, SSH, Tunnels, ChatGPT, Backup).
- `/kick_rdp` — Tự động `quser` + `rwinsta` gỡ các phiên RDP bị kẹt.
- `/reset_rdp` — Restart `TermService` an toàn (có timeout).
- `/reset_ts` / `/reset_ts_hard` — Cưỡng ép reset / deep-reset Tailscale.
- `/reset_tunnels` — Khởi động lại Bore / ngrok / cloudflared.
- `/kill_heavy [tên|all]` — Tắt `mpv`/`ffmpeg` (hoặc app chỉ định/`all`) khi tải CPU/RAM cao.
- `/backup_now [path]` — Nén `7z` (AES-256 nếu có `BACKUP_PASS`) và đẩy lên `rclone` / gửi Telegram (≤ 45 MB).
- `/chatgpt` — Xem trạng thái cài đặt ChatGPT (`9PLM9XGG6VKS`).
- `/firefox` — Xem URI Default Apps chính xác của Firefox.
- `/cmd <lệnh>` — Chạy PowerShell cứu hộ từ xa (timeout 30s, tự che secret).
- `/help` — Hiển thị danh sách lệnh.
