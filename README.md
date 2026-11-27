# VAR Cam — biến iPhone thành camera chính cho VAR Pickleball

App iPhone quay bằng camera sau, mã hoá **H.264 bằng chip phần cứng** kèm **tiếng mic AAC**, rồi tự làm
**máy chủ RTSP** tại `rtsp://<IP iPhone>:8554/live`. App **VAR Pickleball** trên Tab S6 nhận hình này như một
camera Imou: ghi bộ đệm 7 phút, đồng bộ với các camera khác khi check VAR, và phát live Facebook/YouTube.

## Tính năng

| | |
|---|---|
| Hình | 1080p hoặc 720p, **60** hoặc 30 khung/giây, 6–14 Mbps, khung khoá mỗi 1 giây, không có B-frame |
| Ống kính | 0.5× (góc rộng) / 1× / Tele, nếu iPhone có các ống kính đó |
| Chống nhoè bóng | Giới hạn màn trập 1/500 s, ISO tự bù sáng |
| Nét / sáng | Chạm vào vạch sân để lấy nét, rồi **Khoá nét & sáng** cho cả trận |
| Giờ trên hình | `HH:mm:ss` 24 giờ, góc trên bên phải, chèn thẳng vào hình như camera Imou (có trong VAR và live); tắt trong ⚙ |
| Zoom | Chụm 2 ngón trên màn hình iPhone |
| Điều khiển từ tablet | Cổng 8555 (HTTP JSON, mã PIN 4 số hiện trên iPhone): zoom, ống kính, chạm lấy nét, khoá nét & sáng, ánh sáng sân, xoay, độ phân giải, fps, bitrate, tiếng, dòng giờ, tắt màn hình |
| Chống nháy đèn | ⚙ → Ánh sáng sân: Đèn sân (màn trập 1/100 s, mặc định) / Ngoài trời (1/500 s) / Tự động |
| Tiếng | Mic iPhone, AAC 48 kHz (tablet dùng cho phát live) |
| Tự tìm | Quảng bá Bonjour `_varcam._tcp`, tablet bấm **Tìm iPhone** là thấy |
| Mạng | Wi-Fi chung, hoặc **Điểm truy cập cá nhân** của iPhone khi sân không có Wi-Fi |
| Ổn định | Wi-Fi nghẽn thì bỏ khung tới khung khoá kế tiếp, nên hình luôn theo thời gian thực, không trễ dần |
| Pin / nhiệt | Nút **Tắt màn hình** (vẫn phát), báo khi máy nóng, hiện % pin |
| Bố cục | Nằm ngang trái hoặc phải đều được, hình tự xoay đúng chiều |

## Cài lên iPhone (không cần máy Mac)

Apple chỉ cho dựng app iOS trên macOS, nên dùng máy Mac miễn phí của GitHub để dựng file `.ipa`, rồi cài từ
Windows bằng **Sideloadly**.

1. Tạo tài khoản GitHub, tạo một repository **riêng tư** (private), rồi tải toàn bộ thư mục `VarCam-iOS` lên
   (kéo thả file trên web cũng được, nhớ giữ thư mục `.github/workflows`).
2. Vào tab **Actions**. Bản dựng *Build VAR Cam IPA* sẽ tự chạy (khoảng 5 phút). Xong thì mở bản dựng đó →
   **Artifacts** → tải **VarCam-ipa** (file zip có `VarCam-unsigned.ipa` bên trong).
3. Trên Windows, cài **iTunes** (bản tải từ apple.com) và **Sideloadly** (sideloadly.io).
4. Cắm iPhone vào máy tính bằng cáp, bấm *Tin cậy* trên iPhone.
5. Mở Sideloadly, kéo file `.ipa` vào, nhập Apple ID, bấm **Start**.
6. Trên iPhone: **Cài đặt → Cài đặt chung → Quản lý VPN & thiết bị** → tin cậy Apple ID của bạn.
   iOS 16 trở lên còn cần bật **Cài đặt → Quyền riêng tư & Bảo mật → Chế độ nhà phát triển**.
7. Mở VAR Cam, cho phép **Camera**, **Micro** và **Mạng cục bộ**. Phải cho phép mạng cục bộ thì tablet mới
   thấy iPhone.

> Với Apple ID miễn phí, app hết hạn sau **7 ngày**: cắm máy, bấm Start lại trong Sideloadly để gia hạn, không
> mất cài đặt. Tài khoản Apple Developer (99 USD/năm) cho app dùng 1 năm, và có thể phát hành qua TestFlight.
>
> Nếu có máy Mac: `brew install xcodegen && xcodegen generate`, mở `VarCam.xcodeproj` bằng Xcode, chọn Team là
> Apple ID của bạn, rồi bấm Run.

## Dùng ở sân

1. Gắn iPhone lên chân máy, nằm ngang, cắm sạc. Mở **VAR Cam**.
2. iPhone và tablet vào **cùng một Wi-Fi**, hoặc tablet vào Điểm truy cập của iPhone.
3. Trên tablet: **+ Thêm camera → iPhone (app VAR Cam) → Tìm iPhone trong mạng**. Đánh dấu **Camera chính**,
   rồi bấm **Lưu**. Nếu không tìm thấy, nhập IP hiện ở góc dưới màn hình iPhone.
4. Trên iPhone: chạm vào vạch cần soi, bấm **Khoá nét & sáng**, rồi **Tắt màn hình** cho đỡ nóng.

Tablet hiện tối đa **3 camera**. Camera chính nằm ô lớn bên trái, 2 camera còn lại xếp bên phải, cả khi xem
trực tiếp lẫn khi check VAR. Camera chính quyết định bước tua từng khung, nên iPhone 60 khung/giây cho bước tua
1/60 giây.

## Mã nguồn

| File | Việc |
|---|---|
| `VarCam/CameraEngine.swift` | Camera sau + mic, chọn định dạng/fps, nét, sáng, màn trập, zoom |
| `VarCam/H264Encoder.swift` | VideoToolbox H.264, không B-frame, khung khoá 1 s, SPS/PPS gửi kèm |
| `VarCam/AACEncoder.swift` | Mic → AAC-LC mono, dấu thời gian theo đồng hồ máy |
| `VarCam/RTSPServer.swift` | Máy chủ RTSP (Network.framework) + Bonjour, RTP/TCP xen kẽ, chống trễ dồn |
| `VarCam/RTP.swift` | Đóng gói RTP H.264 (FU-A) và AAC (RFC 3640) |
| `VarCam/AppModel.swift`, `ContentView.swift`, `CameraPreview.swift` | Giao diện SwiftUI |
| `project.yml` | Cấu hình XcodeGen |
| `.github/workflows/build-ipa.yml` | Dựng IPA trên GitHub |

## Đã kiểm tra / chưa kiểm tra

- **Đã kiểm tra:** chương trình iPhone giả (`VarCheck/localtest/fake_iphone.py`) chạy đúng giao thức RTSP và
  định dạng gói của `RTSPServer.swift`. App tablet trên emulator nhận được hình 1280×720 ở 60 khung/giây (120/120
  khung mỗi đoạn 2 s) và tiếng AAC 48 kHz. Bố cục 3 camera đúng, iPhone làm camera chính; check VAR với cả 3
  camera đồng bộ chạy được. ffmpeg cũng đọc luồng không lỗi.
- **Đã chạy trên iPhone thật (27/11/2026):** dựng IPA trên GitHub Actions, cài bằng Sideloadly. Tablet tìm thấy iPhone
  bằng Bonjour, nhận hình, và giờ chèn trong hình hiện đúng.
- **Chưa đo:** nhiệt độ máy khi chạy lâu, độ trễ thực tế.
