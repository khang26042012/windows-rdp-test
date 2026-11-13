# 🖥️ Windows RDP Free Test Node (Tailscale & Bore)

Repository clone dùng để kiểm thử kết nối Tailscale độc lập, **hoàn toàn không ảnh hưởng đến máy ảo đang chạy ở repository chính**.

---

### 🚀 CÁCH CHẠY VÀ TEST TAILSCALE MỚI

1. Truy cập vào mục Actions: **https://github.com/khang26042012/windows-rdp-test/actions**
2. Ở cột bên trái, bấm vào **'Windows RDP Test'**.
3. Bấm vào nút **'Run workflow'** bên phải:
   - **`tailscale_key`**: Dán mã Tailscale Auth Key mới cần test vào ô này (hoặc để trống nếu đã cấu hình trong GitHub Secrets).
   - **`rdp_pass`**: Mật khẩu máy ảo (mặc định: `KhangSMP@2026`).
   - **`hostname`**: Tên máy Tailscale (mặc định: `windows-test`).
4. Bấm nút màu xanh **'Run workflow'**.

---

### 📱 KẾT NỐI

- Sau khi khởi động xong (khoảng 30-45 giây), thông tin kết nối sẽ tự động cập nhật vào file [`RDP_ACTIVE.txt`](./RDP_ACTIVE.txt).
- Kết nối qua Tailscale: `windows-test` hoặc IP hiển thị trong `RDP_ACTIVE.txt`.
- Kết nối dự phòng qua Bore: `bore.pub:<port>`.
- **Username:** `khangmc`
- **Password:** Mật khẩu đã đặt ở trên.
