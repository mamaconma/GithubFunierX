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
    @Published var subtitle = "Chưa có dữ liệu ghi màn hình"
    @Published var languageReady = false
    @Published var readable = false
    @Published var captureStatus = "Chưa nhận dữ liệu ghi màn hình"
    @Published var receiverReady = false
    @Published var captureFresh = false
    @Published var lastOCR = ""
    @Published var receivedFrames = 0
    @Published var autoRegion = true
    @Published var manualRegion = CGRect(x:0.06,y:0.30,width:0.88,height:0.48)
    @Published var detectedRegion: CGRect?
    func updateRegion(_ value: CGRect) {
        let w = min(1,max(0.10,value.width))
        let h = min(1,max(0.045,value.height))
        manualRegion = CGRect(x:min(1-w,max(0,value.minX)),y:min(1-h,max(0,value.minY)),width:w,height:h)
    }
    // Screen text is ranked by size, centrality and neighboring lines.
    private func selectText(_ packet: ScreenTextPacket) -> String {
        guard let lines = packet.lines else { return autoRegion ? packet.text : "" }
        let valid = lines.filter { !$0.text.isEmpty && $0.rect.width > 0 && $0.rect.height > 0 }
        var chosen: [ScreenOCRLine] = []
        if !autoRegion {
            chosen = valid.filter { line in
                let intersection = line.rect.intersection(manualRegion)
                return !intersection.isNull && intersection.width*intersection.height >= line.rect.width*line.rect.height*0.50
            }
        } else {
            let candidates = valid.filter { line in
                let r = line.rect
                return r.midX >= 0.16 && r.midX <= 0.84 && r.midY >= 0.15 && r.midY <= 0.88 && r.height >= 0.010 && r.width >= 0.08
            }
            func score(_ l: ScreenOCRLine) -> CGFloat {
                let r = l.rect
                let x = max(0.12,1-abs(r.midX-0.5)*2.4)
                let y = max(0.18,1-abs(r.midY-0.59)*1.7)
                return r.height * (0.55 + min(r.width,0.75)) * x * y * CGFloat(max(0.25,l.confidence))
            }
            if let anchor = candidates.max(by:{ score($0) < score($1) }) {
                chosen = [anchor]
                // Join nearby lines with similar font height and aligned centers.
                var changed = true
                while changed && chosen.count < 8 {
                    changed = false
                    for line in candidates {
                        if chosen.contains(where:{ $0.rect == line.rect && $0.text == line.text }) { continue }
                        let r = line.rect
                        let h = anchor.rect.height
                        guard r.height >= h*0.55 && r.height <= h*1.8 else { continue }
                        let adjacent = chosen.contains { item in
                            let b = item.rect
                            let verticalGap = max(0,max(r.minY-b.maxY,b.minY-r.maxY))
                            let horizontalOverlap = min(r.maxX,b.maxX)-max(r.minX,b.minX)
                            return verticalGap <= max(0.017,h*0.9) && (horizontalOverlap > min(r.width,b.width)*0.22 || abs(r.midX-b.midX) <= 0.15)
                        }
                        if adjacent { chosen.append(line); changed = true }
                        if chosen.count >= 8 { break }
                    }
                }
            }
        }
        if let first = chosen.first {
            detectedRegion = chosen.dropFirst().reduce(first.rect) { $0.union($1.rect) }
        } else { detectedRegion = nil }
        let ordered = chosen.sorted {
            if abs($0.rect.midY-$1.rect.midY) < min($0.rect.height,$1.rect.height)*0.35 { return $0.rect.minX < $1.rect.minX }
            return $0.rect.midY < $1.rect.midY
        }
        var seen = Set<String>()
        return ordered.map(\.text).filter { seen.insert($0).inserted }.joined(separator:"\n")
    }
    @Published var signalStatus = "Chưa thấy extension khởi động"
    @Published var selfTest = "Chưa kiểm tra kênh truyền"
    private var signalTokens: [BroadcastSignal.Observation] = []
    private var lastSignalTime = Date.distantPast
    private func observeSignals() {
        guard signalTokens.isEmpty else { return }
        for name in [BroadcastSignal.started,BroadcastSignal.frame,BroadcastSignal.stopped] {
            if let token = BroadcastSignal.observe(name,handler:{ [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    if name == BroadcastSignal.stopped { self.signalStatus = "Extension đã dừng"; self.lastSignalTime = .distantPast }
                    else { self.lastSignalTime = Date(); self.signalStatus = name == BroadcastSignal.frame ? "Extension đang nhận khung hình" : "Extension đã khởi động" }
                }
            }) { signalTokens.append(token) }
        }
    }
    func testConnection() {
        guard receiverReady else { selfTest = "Không mở được cổng nội bộ"; return }
        ScreenTextBridge.write("",frames:-1,diagnostic:"self-test")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds:350_000_000)
            selfTest = ScreenTextBridge.read()?.diagnostic == "self-test" ? "Kênh nội bộ trong app: OK" : "Không nhận được gói thử hoặc đang có broadcast"
        }
    }
    private var lastPacketTime: TimeInterval = 0
    private var lastRendered = ""
    private func checkCapture() {
        guard let packet = ScreenTextBridge.read(), abs(Date().timeIntervalSince1970-packet.timestamp) < 5, packet.frameCount != -1, packet.diagnostic != "Đã dừng ghi màn hình" else {
            captureFresh = false
            captureStatus = Date().timeIntervalSince(lastSignalTime) < 5 ? "Extension đang chạy nhưng chưa nhận gói OCR" : "Chưa nhận dữ liệu VietSub Screen"
            return
        }
        captureFresh = true
        if packet.timestamp != lastPacketTime {
            lastPacketTime = packet.timestamp
            receivedFrames = packet.frameCount ?? (receivedFrames + 1)
            lastOCR = selectText(packet)
        }
        captureFresh = receivedFrames > 0
        captureStatus = "\(receivedFrames) khung · \(packet.diagnostic ?? "Đã nhận dữ liệu")"
    }
    func setup() {
        guard controller == nil else { return }
        observeSignals()
        receiverReady = ScreenTextBridge.startReceiver()
        guard receiverReady else { status = "Không mở được kênh truyền nội bộ. Hãy đóng và mở lại chế độ PiP."; return }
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
        timer = Timer(timeInterval:0.25,repeats:true) { [weak self] _ in
            Task { @MainActor in
                self?.checkCapture()
                self?.render()
            }
        }
        if let timer { RunLoop.main.add(timer,forMode:.common) }
    }
    func start() {
        guard languageReady else { status = "Hãy tải bộ dịch trước."; return }
        guard receiverReady else { status = "Kênh truyền nội bộ chưa sẵn sàng."; return }
        checkCapture()
        guard captureFresh else { status = "Bật truyền màn hình VietSub Screen trước. Chờ nhận dữ liệu OCR."; return }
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
        ScreenTextBridge.stopReceiver()
        signalTokens.forEach { BroadcastSignal.cancel($0) }; signalTokens.removeAll()
        receiverReady = false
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
            var fontSize: CGFloat = 48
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
        let attrs = [kCVPixelBufferCGImageCompatibilityKey as String:true,kCVPixelBufferCGBitmapContextCompatibilityKey as String:true,kCVPixelBufferIOSurfacePropertiesKey as String:[:] as [String:Any]] as [String:Any]
        guard CVPixelBufferCreate(kCFAllocatorDefault,w,h,kCVPixelFormatType_32BGRA,attrs as CFDictionary,&pixel) == kCVReturnSuccess, let pixel else { return }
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
            if let packet = ScreenTextBridge.read(), Date().timeIntervalSince1970-packet.timestamp < 5, packet.frameCount != -1 {
                let source = selectText(packet)
                lastOCR = source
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
            } else {
                if !previous.isEmpty { previous = ""; subtitle = "Mất tín hiệu ghi màn hình" }
            }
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
    static var extensionID: String? {
        guard let url = Bundle.main.builtInPlugInsURL,
              let entries = try? FileManager.default.contentsOfDirectory(at:url,includingPropertiesForKeys:nil) else { return nil }
        for entry in entries where entry.pathExtension == "appex" {
            guard let bundle = Bundle(url:entry),
                  let info = bundle.infoDictionary?["NSExtension"] as? [String:Any],
                  info["NSExtensionPointIdentifier"] as? String == "com.apple.broadcast-services-upload" else { continue }
            return bundle.bundleIdentifier
        }
        return nil
    }
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame:CGRect(x:0,y:0,width:60,height:60))
        picker.preferredExtension = Self.extensionID
        picker.backgroundColor = .white
        picker.layer.cornerRadius = 12
        picker.tintColor = .black
        for case let button as UIButton in picker.subviews { button.tintColor = .black }
        picker.showsMicrophoneButton = false
        return picker
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
struct ScreenSubtitleView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var pip = SubtitlePiP()
    @State private var config: TranslationSession.Configuration?
    @State private var editRegion = false
    var body: some View {
        ScrollView {
            VStack(spacing:16) {
                Text("Dịch màn hình · PiP").font(.title2.bold())
                SubtitlePreview(surface:pip.surface).frame(height:130).background(Color.black).clipShape(RoundedRectangle(cornerRadius:12))
                Text(pip.status).font(.subheadline)
                Label(pip.captureStatus,systemImage:pip.captureFresh ? "checkmark.circle.fill" : "exclamationmark.circle").font(.caption).foregroundStyle(pip.captureFresh ? Color.green : Color.orange)
                Text(pip.signalStatus).font(.caption)
                HStack { Text(pip.selfTest).font(.caption); Spacer(); Button("Kiểm tra kết nối") { pip.testConnection() }.buttonStyle(.bordered) }
                Picker("Vùng dịch",selection:$pip.autoRegion) {
                    Text("Auto chữ lớn").tag(true)
                    Text("Chọn vùng").tag(false)
                }.pickerStyle(.segmented)
                if pip.autoRegion {
                    Text("Ưu tiên chữ lớn gần giữa màn hình, tự ghép các dòng gần nhau.").font(.caption).foregroundStyle(.secondary)
                } else {
                    Button { editRegion = true } label: { Label("Chỉnh khung toàn màn hình",systemImage:"crop").frame(maxWidth:.infinity) }.buttonStyle(.borderedProminent)
                }
                Text("Kiểm tra OCR: 你好，欢迎回来").font(.headline)
                if !pip.lastOCR.isEmpty { Text(pip.lastOCR).font(.caption).lineLimit(4).foregroundStyle(.secondary) }
                Text("Chỉ mở PiP sau khi nhận được khung hình. Nếu extension không khởi động, kiểm tra chữ ký của extension và chọn VietSub Screen thay vì Ảnh.").font(.caption)
                if BroadcastPicker.extensionID == nil { Text("Không tìm thấy extension VietSub Screen trong IPA. Không xóa plugin khi ký.").foregroundStyle(.orange) }
                Button("1. Tải bộ dịch Trung → Việt") {
                    if config == nil { config = .init(source:Locale.Language(identifier:"zh-Hans"),target:Locale.Language(identifier:"vi")) }
                    else { config?.invalidate() }
                }.buttonStyle(.borderedProminent)
                HStack { VStack(alignment:.leading) { Text("2. Bật ghi màn hình"); Text("Bấm nút tròn → VietSub Screen → Bắt đầu truyền").font(.caption).foregroundStyle(.secondary) }; Spacer(); BroadcastPicker().frame(width:60,height:60) }
                Text("Nếu không thấy VietSub Screen: mở Trung tâm điều khiển, nhấn giữ nút Ghi màn hình.").font(.caption).foregroundStyle(.secondary)
                Button(pip.active ? "Tắt cửa sổ PiP" : "3. Mở cửa sổ dịch nổi") {
                    if pip.active { pip.stop() } else { pip.start() }
                }.buttonStyle(.borderedProminent).disabled(!pip.active && (!pip.languageReady || !pip.captureFresh))
                Toggle("Nền tối dễ đọc",isOn:$pip.readable)
                Text("Mở app phim sau khi PiP xuất hiện. Không thu âm, không điều khiển phim. PiP hệ thống có thể vẫn có nền đen; không thể bảo đảm trong suốt. Kéo cửa sổ về vị trí ít che phim.").font(.caption).foregroundStyle(.secondary)
                Text("Khi xem xong, tắt ghi màn hình trong Trung tâm điều khiển.").font(.caption)
                Button("Quay lại dịch website") { dismiss() }.disabled(pip.active)
            }.padding(20)
        }
        .onAppear { pip.setup() }
        .onDisappear { pip.shutdown() }
        .interactiveDismissDisabled(pip.active)
        .fullScreenCover(isPresented:$editRegion) { ScreenRegionEditor(pip:pip) }
        .translationTask(config) { session in await pip.translate(session) }
    }
}

struct ScreenRegionEditor: View {
    @ObservedObject var pip: SubtitlePiP
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                RegionFrame(region:pip.manualRegion,size:geo.size,editing:true,change:pip.updateRegion)
                VStack {
                    Text("Chọn vùng dịch").font(.title3.bold())
                    Text("Kéo khung xanh hoặc 8 điểm để đổi vùng").font(.caption)
                    Spacer()
                    HStack {
                        Button("Toàn màn hình") { pip.updateRegion(CGRect(x:0,y:0,width:1,height:1)) }.buttonStyle(.bordered)
                        Button("Xong") { pip.autoRegion = false; dismiss() }.buttonStyle(.borderedProminent)
                    }
                }.padding(.top,60).padding(.bottom,45).padding(.horizontal,12)
            }.frame(width:geo.size.width,height:geo.size.height)
        }.ignoresSafeArea().preferredColorScheme(.dark)
    }
}
