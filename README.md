# 🖥️ Windows RDP Test Node (Fast Auto-Login & Telegram Control)

Repository máy ảo Windows RDP nhẹ (không còn tải gói Golden Pack 8.5 GB), tự động kích hoạt **Auto-Login nhanh**, **Tailscale Watchdog** chống rớt, sửa lỗi **Bore TCP**, và gửi toàn bộ thông tin kết nối **riêng tư qua Telegram Bot** (không ghi ra file `.txt` công khai).

---

### 🔐 GitHub Secrets cần cấu hình

Vào **Settings → Secrets and variables → Actions** và đảm bảo có các secret sau:
- `TAILSCALE_KEY` — Tailscale Auth Key (khuyên dùng *Reusable* nếu muốn dùng `/reset_ts_hard`).
- `RDP_PASS` — Mật khẩu đăng nhập RDP.
- `TELEGRAM_BOT_TOKEN` — Token bot Telegram nhận thông tin phiên & điều khiển lệnh.
- `TELEGRAM_CHAT_ID` — Chat ID Telegram duy nhất được phép nhận thông tin và gửi lệnh.

---

### 🚀 Cách khởi chạy

1. Vào tab **Actions** → chọn **Windows RDP Test**.
2. Bấm **Run workflow**:
   - `tailscale_key`: Để trống để dùng Secret `TAILSCALE_KEY`.
   - `rdp_pass`: Để trống để dùng Secret `RDP_PASS`.
   - `hostname`: Tên máy Tailscale (mặc định: `windows-test`).
3. Thông tin phiên (số phiên, giờ bắt đầu, giờ hết hạn 6 tiếng theo UTC+7, tài khoản, mật khẩu, IP/Hostname Tailscale, địa chỉ `bore.pub:<port>`) sẽ gửi thẳng vào Telegram của bạn.

---

### 🤖 Lệnh Telegram điều khiển từ xa

- `/reset_ts` — Cưỡng ép restart dịch vụ & kết nối lại Tailscale (giữ state hiện tại).
- `/reset_ts_hard` — Deep reset Tailscale (sao lưu & xóa state cũ, tự xác thực lại bằng `TAILSCALE_KEY`).
- `/reset_bore` — Khởi động lại Bore tunnel & cấp lại cổng mới.
- `/reset_rdp` — Restart dịch vụ RDP (`TermService`), Firewall & Auto-Login.
- `/cmd <lệnh PowerShell>` — Chạy lệnh PowerShell cứu hộ từ xa (timeout 30s, tự che secret trong output; chỉ nhận đúng `TELEGRAM_CHAT_ID`).
- `/status` — Xem trạng thái trực tiếp (thời gian còn lại, Tailscale, Bore, RDP, RAM).
- `/help` — Hiển thị danh sách lệnh.

> **Bảo mật:** Không chia sẻ `TELEGRAM_BOT_TOKEN` và luôn bật đúng `TELEGRAM_CHAT_ID` riêng của bạn khi sử dụng `/cmd`.
