import SwiftUI
import WebKit
import ReplayKit
import Speech
import Translation
import AVFoundation
import Vision
import CoreMedia
import UIKit

@MainActor final class Player: ObservableObject {
    static let first = "https://hongguoduanju.com/player/7709249689140350014"
    static let second = "https://hongguoduanju.com/player/7714464175350631486"
    @Published var address = first
    @Published var status = "Mở phim rồi bấm Bật Vietsub"
    @Published var original = ""
    @Published var subtitle = ""
    @Published var active = false
    @Published var starting = false
    @Published var mic = false
    @Published var showChinese = false
    @Published var hideControls = false
    @Published var packets = 0
    @Published var frames = 0
    @Published var mode = "auto"
    @Published var scanY = 0.69
    @Published var detectedVideo = false
    @Published var speechIssue = ""
    private var ocrTime = Date.distantPast
    private var ocrBusy = false
    private var lastOCR = Date.distantPast
    private var videoRect: CGRect?
    private var geometryTime = Date.distantPast
    private var speechAllowed = false
    private let ocrQueue = DispatchQueue(label: "vn.vietsublive.ocr", qos: .userInitiated)
    private var source = ""
    @Published var translationReady = false
    @Published var config: TranslationSession.Configuration? = .init(source: Locale.Language(identifier: "zh-Hans"), target: Locale.Language(identifier: "vi"))
    let web: WKWebView
    private let recorder = RPScreenRecorder.shared()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var speechTask: SFSpeechRecognitionTask?
    private var rotation: Task<Void, Never>?
    private var generation = 0
    private var run = 0
    private var requestStarted = Date()
    private var lastHeard = Date.distantPast
    private var lastPublished = ""
    private var lastTranslated = ""
    private var pending: String = ""
    init() {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        web = WKWebView(frame: .zero, configuration: cfg)
        web.allowsBackForwardNavigationGestures = true
        web.scrollView.contentInsetAdjustmentBehavior = .never
        open(Self.first)
    }
    func open(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: value), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { status = "Link không hợp lệ"; return }
        address = url.absoluteString
        clearText()
        videoRect = nil; detectedVideo = false; geometryTime = .distantPast
        lastOCR = .distantPast
        if active && speechAllowed && mode != "ocr" { beginRecognition() }
        web.load(URLRequest(url: url))
    }
    private func clearText() { original = ""; subtitle = ""; pending = ""; lastPublished = ""; lastTranslated = ""; source = "" }
    func start() {
        guard !active && !starting else { return }
        guard translationReady else { status = "Cần tải ngôn ngữ dịch trước"; return }
        starting = true
        run += 1
        let token = run
        SFSpeechRecognizer.requestAuthorization { auth in
            Task { @MainActor in
                guard self.run == token else { return }
                self.speechAllowed = auth == .authorized && self.recognizer?.isAvailable == true
                guard self.recorder.isAvailable else { self.starting = false; self.status = "Thiết bị chưa sẵn sàng thu hình"; return }
                if !self.speechAllowed && self.mode == "audio" { self.starting = false; self.status = "Hãy cấp quyền Speech hoặc chọn Chữ trên phim"; return }
                self.recorder.isMicrophoneEnabled = self.mic
                self.packets = 0; self.frames = 0; self.speechIssue = ""; self.lastOCR = .distantPast; self.ocrTime = .distantPast; self.ocrBusy = false
                self.clearText()
                self.lastHeard = Date()
                self.active = true
                if self.speechAllowed && self.mode != "ocr" { self.beginRecognition() }
                self.refreshVideoRect()
                self.recorder.startCapture(handler: { sample, type, error in
                    Task { @MainActor in
                        guard self.run == token, self.active else { return }
                        if let error { self.status = "Lỗi thu âm: \(error.localizedDescription)"; self.stop(keepStatus: true); return }
                        if type == .video {
                            if self.mode != "audio" { self.scanFrame(sample, token: token) }
                            return
                        }
                        guard type == (self.mic ? .audioMic : .audioApp) else { return }
                        if self.mode != "ocr" {
                            self.packets += 1
                            self.request?.appendAudioSampleBuffer(sample)
                        }
                    }
                }, completionHandler: { error in
                    Task { @MainActor in
                        guard self.run == token else { return }
                        self.starting = false
                        if let error { self.status = "Không thu được âm thanh: \(error.localizedDescription)"; self.stop(keepStatus: true) }
                        else { self.status = self.mode == "ocr" ? "Đang đọc chữ trên phim" : "Đang tìm lời thoại / phụ đề" }
                    }
                })
            }
        }
    }
    func stop(keepStatus: Bool = false) {
        run += 1; generation += 1; active = false; starting = false
        rotation?.cancel(); rotation = nil
        request?.endAudio(); request = nil; speechTask?.cancel(); speechTask = nil
        if recorder.isRecording { recorder.stopCapture { _ in } }
        pending = ""; ocrBusy = false
        if !keepStatus { status = "Đã tắt Vietsub" }
    }
    private func beginRecognition() {
        generation += 1
        let g = generation
        rotation?.cancel()
        request?.endAudio(); speechTask?.cancel()
        guard active, let recognizer, recognizer.isAvailable else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request = req
        requestStarted = Date()
        lastPublished = ""
        speechTask = recognizer.recognitionTask(with: req) { result, error in
            Task { @MainActor in
                guard self.active, self.generation == g else { return }
                if let result {
                    let segments = result.bestTranscription.segments
                    let end = segments.last.map { $0.timestamp + $0.duration } ?? 0
                    let tail = segments.filter { $0.timestamp >= max(0, end - 5) }.map(\.substring).joined()
                    let line = tail.isEmpty ? result.bestTranscription.formattedString : tail
                    if !line.isEmpty, line != self.lastPublished {
                        self.lastPublished = line
                        self.speechIssue = ""
                        if self.mode == "audio" || Date().timeIntervalSince(self.lastOCR) > 3 {
                            self.acceptLine(line, from: "âm thanh")
                        }
                    }
                }
                if let error { self.speechIssue = error.localizedDescription }
                if error != nil || result?.isFinal == true {
                    self.rotation?.cancel()
                    self.rotation = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        guard !Task.isCancelled, self.active, self.generation == g else { return }
                        self.beginRecognition()
                    }
                }
            }
        }
        rotation = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 35_000_000_000)
            guard !Task.isCancelled, self.active, self.generation == g else { return }
            self.beginRecognition()
        }
    }
    private func acceptLine(_ line: String, from: String) {
        lastHeard = Date()
        source = from
        guard line != original || pending.isEmpty else { return }
        original = line; pending = line
    }
    private func refreshVideoRect() {
        geometryTime = Date()
        let token = run
        let js = """
        (() => {
          const v = [...document.querySelectorAll('video')].filter(v => {
            const r=v.getBoundingClientRect();return r.width>80 && r.height>60 && r.bottom>0 && r.top<innerHeight;
          }).sort((a,b)=>{const x=a.getBoundingClientRect(), y=b.getBoundingClientRect();return y.width*y.height-x.width*x.height;})[0];
          if(!v)return null;
          const r=v.getBoundingClientRect();
          let x=r.x,y=r.y,w=r.width,h=r.height;
          if(v.videoWidth && v.videoHeight && getComputedStyle(v).objectFit !== 'fill' && getComputedStyle(v).objectFit !== 'cover'){
            const scale=Math.min(w/v.videoWidth,h/v.videoHeight), nw=v.videoWidth*scale, nh=v.videoHeight*scale;
            x+=(w-nw)/2;y+=(h-nh)/2;w=nw;h=nh;
          }
          return {x,y,w,h,vw:innerWidth,vh:innerHeight};
        })()
        """
        web.evaluateJavaScript(js) { [weak self] result, _ in
            Task { @MainActor in
                guard let self, self.run == token, self.active else { return }
                guard let d = result as? [String: NSNumber],
                      let x=d["x"], let y=d["y"], let w=d["w"], let h=d["h"], let vw=d["vw"], vw.doubleValue > 0 else {
                    self.videoRect = nil; self.detectedVideo = false; return
                }
                let scale = self.web.bounds.width / CGFloat(vw.doubleValue)
                let rect = CGRect(x: CGFloat(x.doubleValue)*scale, y: CGFloat(y.doubleValue)*scale, width: CGFloat(w.doubleValue)*scale, height: CGFloat(h.doubleValue)*scale)
                self.videoRect = rect.intersection(self.web.bounds)
                self.detectedVideo = !(self.videoRect?.isEmpty ?? true)
            }
        }
    }
    private func scanFrame(_ sample: CMSampleBuffer, token: Int) {
        let now = Date()
        if now.timeIntervalSince(geometryTime) > 1.5 { refreshVideoRect() }
        guard !ocrBusy, now.timeIntervalSince(ocrTime) > 0.8,
              let pixel = CMSampleBufferGetImageBuffer(sample),
              let window = web.window, window.bounds.width > 0, window.bounds.height > 0 else { return }
        let screen = window.bounds
        let fw = CGFloat(CVPixelBufferGetWidth(pixel)), fh = CGFloat(CVPixelBufferGetHeight(pixel))
        guard fh > 0, abs(fw/fh - screen.width/screen.height) < 0.15 else { return }
        let local: CGRect
        if let v = videoRect, !v.isEmpty {
            local = CGRect(x: v.minX + v.width*0.08, y: v.minY + v.height*0.72, width: v.width*0.84, height: v.height*0.28)
        } else {
            let b = web.bounds
            local = CGRect(x: b.width*0.1, y: b.height*CGFloat(scanY-0.065), width: b.width*0.8, height: b.height*0.13)
        }
        let crop = web.convert(local, to: window).intersection(screen)
        guard !crop.isNull, crop.width > 15, crop.height > 12 else { return }
        let roi = CGRect(x: (crop.minX-screen.minX)/screen.width,
                         y: 1-(crop.maxY-screen.minY)/screen.height,
                         width: crop.width/screen.width, height: crop.height/screen.height)
        ocrBusy = true; ocrTime = now; frames += 1
        ocrQueue.async { [weak self] in
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.recognitionLanguages = ["zh-Hans", "zh-Hant"]
            req.usesLanguageCorrection = true
            req.regionOfInterest = roi
            req.minimumTextHeight = 0.008
            var line = ""
            do {
                try VNImageRequestHandler(cvPixelBuffer: pixel, orientation: .up, options: [:]).perform([req])
                let matches = (req.results ?? []).compactMap { obs -> (String, CGRect)? in
                    guard let c = obs.topCandidates(1).first, c.confidence > 0.25 else { return nil }
                    let t = c.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    let han = t.unicodeScalars.filter { (0x3400...0x9FFF).contains(Int($0.value)) }.count
                    guard han >= 2, han >= t.count / 2,
                          !["红果短剧","免费全集","打开App","前往","隐私政策","权限列表","版权所有"].contains(where: { t.contains($0) }) else { return nil }
                    return (t,obs.boundingBox)
                }
                line = matches.sorted { $0.1.midY > $1.1.midY }.prefix(2).map { $0.0 }.joined(separator: " ")
            } catch {}
            Task { @MainActor in
                guard let self, self.run == token, self.active else { return }
                self.ocrBusy = false
                if !line.isEmpty {
                    self.lastOCR = Date()
                    self.acceptLine(line, from: "chữ trên phim")
                }
            }
        }
    }
    func translateLoop(_ session: TranslationSession) async {
        translationReady = false
        let availability = await LanguageAvailability().status(from: Locale.Language(identifier: "zh-Hans"), to: Locale.Language(identifier: "vi"))
        guard availability != .unsupported else { status = "iOS chưa hỗ trợ dịch Trung → Việt trên thiết bị này"; return }
        do {
            status = "Đang chuẩn bị bộ dịch Trung – Việt…"
            try await session.prepareTranslation()
            translationReady = true
            status = "Mở phim rồi bấm Bật Vietsub"
        } catch { status = "Không tải được bộ dịch: \(error.localizedDescription)"; return }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { break }
            guard active else { continue }
            if Date().timeIntervalSince(lastHeard) > 10 {
                status = mode == "audio" ? (speechIssue.isEmpty ? "Chưa nhận ra lời thoại" : speechIssue) : (frames == 0 ? "Chưa có khung hình OCR" : "Chưa thấy chữ: chỉnh vùng quét nếu cần")
                subtitle = ""
            }
            let text = pending
            guard !text.isEmpty, text != lastTranslated else { continue }
            let token = run
            let from = source
            do {
                let result = try await session.translate(text)
                guard active, token == run else { continue }
                guard text == pending || Date().timeIntervalSince(lastHeard) < 3 else { continue }
                subtitle = result.targetText
                lastTranslated = text
                status = "Đang dịch từ " + from
            } catch {
                guard active, token == run else { continue }
                status = "Dịch lỗi: \(error.localizedDescription)"
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        translationReady = false
    }
    func retryTranslation() { config?.invalidate() }
}

struct Browser: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct ContentView: View {
    @StateObject private var player = Player()
    @Environment(\.scenePhase) private var phase
    @FocusState private var addressFocus: Bool
    var body: some View {
        VStack(spacing: 0) {
            if !player.hideControls {
                VStack(spacing: 8) {
                    HStack {
                        Label("VietSub Live 1.1", systemImage: "captions.bubble.fill").font(.headline)
                        Spacer()
                        Button { player.hideControls = true } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44) }
                    }
                    HStack {
                        TextField("Dán link phim", text: $player.address).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).textFieldStyle(.roundedBorder).focused($addressFocus).onSubmit { player.open(player.address); addressFocus = false }
                        Button("Mở") { player.open(player.address); addressFocus = false }.buttonStyle(.borderedProminent)
                    }
                    HStack(spacing: 8) {
                        Button("Phần 1") { player.open(Player.first) }
                        Button("Phần 2") { player.open(Player.second) }
                        Spacer()
                        Button { player.web.goBack() } label: { Image(systemName: "chevron.left").frame(width: 36, height: 34) }
                        Button { player.web.reload() } label: { Image(systemName: "arrow.clockwise").frame(width: 36, height: 34) }
                    }.buttonStyle(.bordered)
                }.padding(10)
            }
            ZStack(alignment: .bottom) {
                Browser(web: player.web)
                if !player.subtitle.isEmpty || (player.showChinese && !player.original.isEmpty) {
                    VStack(spacing: 4) {
                        if player.showChinese && player.mode == "audio" { Text(player.original).font(.caption).foregroundStyle(.white.opacity(0.85)) }
                        Text(player.subtitle).font(.system(size: 21, weight: .semibold)).foregroundStyle(.white).multilineTextAlignment(.center)
                    }.padding(10).background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 12)).padding(.horizontal, 12).padding(.bottom, 18).allowsHitTesting(false)
                }
                if player.hideControls {
                    VStack { HStack { Spacer(); Button { player.hideControls = false } label: { Image(systemName: "arrow.down.right.and.arrow.up.left").padding(14).background(.black.opacity(0.8), in: Circle()) } }; Spacer() }.padding(8)
                }
            }
            if !player.hideControls {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Circle().fill(player.active ? .green : .gray).frame(width: 9, height: 9)
                        Text(player.status).font(.caption).lineLimit(2)
                        Spacer()
                        if player.active { Text("\(player.frames) ảnh · \(player.packets) âm").font(.caption2).foregroundStyle(.secondary) }
                    }
                    Picker("Nguồn", selection: $player.mode) {
                        Text("Tự động").tag("auto")
                        Text("Chữ trên phim").tag("ocr")
                        Text("Âm thanh").tag("audio")
                    }.pickerStyle(.segmented).disabled(player.active || player.starting)
                    if player.mode != "audio" && !player.detectedVideo {
                        HStack {
                            Text("Vùng chữ").font(.caption)
                            Slider(value: $player.scanY, in: 0.15...0.90)
                            Text("\(Int(player.scanY * 100))%").font(.caption.monospacedDigit())
                        }
                    }
                    HStack {
                        Toggle("Micro", isOn: $player.mic).disabled(player.active || player.starting || player.mode == "ocr")
                        Toggle("Trung", isOn: $player.showChinese).disabled(player.mode != "audio")
                    }.font(.caption).toggleStyle(.switch)
                    HStack {
                        Button { if player.active || player.starting { player.stop() } else { player.start() } } label: { Label(player.active || player.starting ? "Tắt Vietsub" : "Bật Vietsub", systemImage: player.active ? "stop.fill" : "play.fill").frame(maxWidth: .infinity).padding(5) }.buttonStyle(.borderedProminent).tint(player.active ? .red : .blue).disabled(!player.translationReady && !player.active)
                        if !player.translationReady { Button("Tải bộ dịch") { player.retryTranslation() }.buttonStyle(.bordered) }
                    }
                }.padding(10)
            }
        }.background(Color.black).preferredColorScheme(.dark)
        .translationTask(player.config) { session in await player.translateLoop(session) }
        .onChange(of: phase) { _, new in if new == .background { player.stop() } }
    }
}
@main struct VietSubApp: App { var body: some Scene { WindowGroup { ContentView() } } }
