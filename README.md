# VietSub Live (iOS)

Ứng dụng SwiftUI độc lập, WKWebView + ReplayKit + Speech + Apple Translation. Không dùng server riêng, không API key. iOS 18 trở lên; cần bộ ngôn ngữ zh-Hans/vi được iOS hỗ trợ và tải về. Bản dịch từng đoạn gần thời gian thực.

## Build IPA chưa ký
Actions → Build VietSub Live IPA → Run workflow. Tải artifact VietSubLive-unsigned-IPA, giải nén lấy VietSubLive-unsigned.ipa và ký bằng ESign.

## Dùng app
Mở Phần 1/2 hoặc dán link HTTPS, phát video inline. Tải bộ dịch Apple, bấm Bật Vietsub và cấp quyền Speech/ReplayKit. Tắt Micro để lấy audioApp. Nếu không có tiếng, thử Micro (loa ngoài). Không lưu âm thanh, không vượt khóa tập phim hoặc DRM. Apple Speech có thể gửi âm thanh đến Apple nếu không hỗ trợ offline. Chưa kiểm thử trên thiết bị thật; không bảo đảm tương thích tất cả video web.
