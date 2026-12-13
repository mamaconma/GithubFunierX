import SwiftUI
import AVKit
import AVFoundation
import CoreMedia
import CoreVideo
import ReplayKit
import Translation
import UIKit

final class SubtitleSurface: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}
@MainActor final class SubtitlePiP: NSObject, ObservableObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    let surface = SubtitleSurface()
    private var controller: AVPictureInPictureController?
    private var timer: Timer?
    private var timebase: CMTimebase?
    @Published var status = "Tải bộ dịch rồi bật ghi màn hình."
    @Published var active = false
    @Published var subtitle = "VietSub Live"
    @Published var languageReady = false
    @Published var readable = false
    private var lastRendered = ""
    func setup() {
        guard controller == nil else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else { status = "Thiết bị không hỗ trợ PiP."; return }
        surface.backgroundColor = .clear
        surface.display.videoGravity = .resizeAspect
        var clock: CMTimebase?
        if CMTimebaseCreateWithSourceClock(allocator:kCFAllocatorDefault,sourceClock:CMClockGetHostTimeClock(),timebaseOut:&clock) == noErr, let clock {
            timebase = clock
            CMTimebaseSetTime(clock,time:CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(clock,rate:1)
            surface.display.controlTimebase = clock
        }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer:surface.display,playbackDelegate:self)
        let c = AVPictureInPictureController(contentSource:source)
        c.delegate = self
        c.requiresLinearPlayback = true
        controller = c
        render()
        timer = Timer.scheduledTimer(withTimeInterval:0.25,repeats:true) { [weak self] _ in
            Task { @MainActor in self?.render() }
        }
    }
    func start() {
        guard languageReady else { status = "Hãy tải bộ dịch trước."; return }
        guard ScreenTextBridge.url != nil else { status = "Thiếu quyền App Group. Kiểm tra chữ ký IPA."; return }
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback,mode:.default,options:[.mixWithOthers])
            try audio.setActive(true)
        } catch { status = "Không thể kích hoạt PiP: \(error.localizedDescription)"; return }
        setup()
        guard let c = controller, c.isPictureInPicturePossible else { status = "PiP chưa sẵn sàng. Hãy thử bấm lại."; return }
        c.startPictureInPicture()
    }
    func stop() { controller?.stopPictureInPicture() }
    func shutdown() {
        guard !active else { return }
        timer?.invalidate(); timer = nil; controller = nil
        try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) { active = true; status = "PiP đang chạy. Mở app phim." }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) { active = false; status = "PiP đã tắt." }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) { active = false; status = error.localizedDescription }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}
    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange { CMTimeRange(start:.zero,duration:.positiveInfinity) }
    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool { false }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) { completionHandler() }

    private func render() {
        let w = 640, h = 240
        let width = CGFloat(w), height = CGFloat(h)
        let size = CGSize(width:width,height:height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = false
        let image = UIGraphicsImageRenderer(size:size,format:format).image { ctx in
            UIColor.black.withAlphaComponent(readable ? 0.55 : 0.05).setFill()
            ctx.fill(CGRect(origin:.zero,size:size))
            let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .center; paragraph.lineBreakMode = .byWordWrapping
            let text = subtitle as NSString
            var fontSize: CGFloat = 46
            var attributes: [NSAttributedString.Key:Any] = [:]
            var bounds = CGRect.zero
            repeat {
                attributes = [.font:UIFont.systemFont(ofSize:fontSize,weight:.semibold),.foregroundColor:UIColor.white,.strokeColor:UIColor.black,.strokeWidth:-3,.paragraphStyle:paragraph]
                bounds = text.boundingRect(with:CGSize(width:width-32,height:10000),options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:attributes,context:nil)
                if bounds.height <= height-20 || fontSize <= 15 { break }
                fontSize -= 2
            } while true
            text.draw(with:CGRect(x:16,y:max(10,(height-bounds.height)/2),width:width-32,height:max(bounds.height+4,height-20)),options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:attributes,context:nil)
        }
        guard let cg = image.cgImage else { return }
        var pixel: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey:true,kCVPixelBufferCGBitmapContextCompatibilityKey:true] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault,w,h,kCVPixelFormatType_32BGRA,attrs,&pixel) == kCVReturnSuccess, let pixel else { return }
        CVPixelBufferLockBaseAddress(pixel,[])
        if let context = CGContext(data:CVPixelBufferGetBaseAddress(pixel),width:w,height:h,bitsPerComponent:8,bytesPerRow:CVPixelBufferGetBytesPerRow(pixel),space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            context.clear(CGRect(origin:.zero,size:size))
            context.draw(cg,in:CGRect(origin:.zero,size:size))
        }
        CVPixelBufferUnlockBaseAddress(pixel,[])
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator:kCFAllocatorDefault,imageBuffer:pixel,formatDescriptionOut:&description) == noErr, let description else { return }
        var timing = CMSampleTimingInfo(duration:CMTime(value:1,timescale:4),presentationTimeStamp:CMClockGetTime(CMClockGetHostTimeClock()),decodeTimeStamp:.invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator:kCFAllocatorDefault,imageBuffer:pixel,formatDescription:description,sampleTiming:&timing,sampleBufferOut:&sample) == noErr, let sample else { return }
        if surface.display.status == .failed { surface.display.flush() }
        if surface.display.isReadyForMoreMediaData { surface.display.enqueue(sample) }
    }

    func translate(_ session: TranslationSession) async {
        do {
            try await session.prepareTranslation()
            languageReady = true
            status = "Bộ dịch sẵn sàng. Bật ghi màn hình rồi mở PiP."
        } catch { status = "Bộ dịch chưa sẵn sàng: \(error.localizedDescription)"; return }
        var cache: [String:String] = [:]
        var previous = ""
        while !Task.isCancelled {
            if let packet = ScreenTextBridge.read(), Date().timeIntervalSince1970-packet.timestamp < 3 {
                let source = packet.text
                if source != previous {
                    if source.isEmpty { subtitle = ""; previous = "" }
                    else if let cached = cache[source] { subtitle = cached; previous = source }
                    else {
                        do {
                            let response = try await session.translate(source)
                            if Task.isCancelled { break }
                            cache[source] = response.targetText
                            if cache.count > 150 { cache.removeAll() }
                            subtitle = response.targetText
                            previous = source
                        } catch { status = "Lỗi dịch: \(error.localizedDescription)" }
                    }
                }
            } else if !previous.isEmpty { previous = ""; subtitle = "" }
            try? await Task.sleep(nanoseconds:180_000_000)
        }
    }
}

struct SubtitlePreview: UIViewRepresentable {
    let surface: SubtitleSurface
    func makeUIView(context: Context) -> SubtitleSurface { surface }
    func updateUIView(_ uiView: SubtitleSurface, context: Context) {}
}
struct BroadcastPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame:.zero)
        picker.preferredExtension = Bundle.main.bundleIdentifier.map { $0 + ".broadcast" }
        picker.showsMicrophoneButton = false
        return picker
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
struct ScreenSubtitleView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var pip = SubtitlePiP()
    @State private var config: TranslationSession.Configuration?
    var body: some View {
        ScrollView {
            VStack(spacing:16) {
                Text("Dịch màn hình · PiP").font(.title2.bold())
                SubtitlePreview(surface:pip.surface).frame(height:130).background(Color.black).clipShape(RoundedRectangle(cornerRadius:12))
                Text(pip.status).font(.subheadline)
                if ScreenTextBridge.url == nil { Text("App Group chưa được cấp. Bản ký phải giữ quyền của cả app và extension.").foregroundStyle(.orange) }
                Button("1. Tải bộ dịch Trung → Việt") {
                    if config == nil { config = .init(source:Locale.Language(identifier:"zh-Hans"),target:Locale.Language(identifier:"vi")) }
                    else { config?.invalidate() }
                }.buttonStyle(.borderedProminent)
                HStack { Text("2. Bật ghi màn hình"); Spacer(); BroadcastPicker().frame(width:52,height:52) }
                Button(pip.active ? "Tắt cửa sổ PiP" : "3. Mở cửa sổ dịch nổi") {
                    if pip.active { pip.stop() } else { pip.start() }
                }.buttonStyle(.borderedProminent).disabled(!pip.languageReady)
                Toggle("Nền tối dễ đọc",isOn:$pip.readable)
                Text("Mở app phim sau khi PiP xuất hiện. Không thu âm, không điều khiển phim. iOS có thể hiển thị nền đen hoặc nút hệ thống khi chạm vào PiP.").font(.caption).foregroundStyle(.secondary)
                Text("Khi xem xong, tắt ghi màn hình trong Trung tâm điều khiển.").font(.caption)
                Button("Quay lại dịch website") { dismiss() }.disabled(pip.active)
            }.padding(20)
        }
        .onAppear { pip.setup() }
        .onDisappear { pip.shutdown() }
        .interactiveDismissDisabled(pip.active)
        .translationTask(config) { session in await pip.translate(session) }
    }
}
