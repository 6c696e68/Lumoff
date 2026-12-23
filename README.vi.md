# Lumoff

[English](README.md)

Lumoff là ứng dụng thanh menu trên macOS, tắt và bật lại màn hình vật lý trong khi máy Mac vẫn thức và dùng được qua điều khiển từ xa. Khi tắt màn hình cuối cùng đang hoạt động, Lumoff tạo trước một màn hình ảo để phiên từ xa vẫn có màn hình để dùng.

- Yêu cầu: macOS 14 trở lên, Apple silicon (arm64); cần Xcode 26 trở lên để build.
- Cài đặt: tải file `.dmg` ở [bản phát hành mới nhất](https://github.com/6c696e68/Lumoff/releases/latest), mở ra, kéo Lumoff vào thư mục Applications rồi mở app từ đó. Bản tải về đã được Apple notarize. Ứng dụng chỉ nằm trên thanh menu, không có biểu tượng trên Dock.
- Dùng: bấm biểu tượng trên thanh menu để mở bảng. Mỗi màn hình vật lý có một công tắc; bảng có gợi ý phím tắt, mục "Mở khi đăng nhập" và "Thoát Lumoff".
- Phím tắt: Control Option Command D bật tất cả nếu có màn hình đang tắt, ngược lại tắt tất cả.
- Lệnh URL: `open lumoff://toggle`, `open lumoff://off`, `open lumoff://on`. Chạy được qua SSH, ví dụ `ssh mac 'open lumoff://on'`.
- Khôi phục: trước lần tắt đầu tiên Lumoff khởi động tiến trình `--guard`. Khi ứng dụng thoát hoặc dừng đột ngột (kể cả `kill -9`), tiến trình này bật lại các màn hình đã tắt, thử lại trong tối đa 10 giây. Thoát bình thường thì Lumoff tự bật mọi màn hình trước khi thoát, giới hạn 5 giây.
- Màn hình đang tắt bị rút dây vẫn giữ hàng và công tắc cho đến khi bạn bật lại; nếu macOS từ chối bật, Lumoff thử lại rồi báo lỗi. Hàng chỉ bị xóa khi còn màn hình thật khác dùng được; nếu không, hàng và màn hình ảo được giữ lại để bạn bật lại sau.
- Giới hạn: dùng API riêng của CoreGraphics nên có thể hỏng sau khi cập nhật macOS; không có trên App Store; chưa kiểm chứng với RustDesk và AnyDesk; chỉ hỗ trợ macOS 14 trở lên trên arm64.
- Build, test và release: xem các mục Build, Test, Release trong [README.md](README.md).
- Giấy phép: [MIT](LICENSE).
