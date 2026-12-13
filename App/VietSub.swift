import SwiftUI
import WebKit
import ReplayKit
import Speech
import Translation
import AVFoundation
import Vision
import CoreMedia
import UIKit
import CoreImage

struct OCRLine: Identifiable {
    let id: UUID
    let text: String
    let rect: CGRect
    let maskRect: CGRect
    let patch: CGImage?
    var vietnamese: String
    var seen: Date = Date()
    var angle: Double = 0
}
private struct OCRHit {
    var angle: Double = 0
    let text: String
    let rect: CGRect
    let maskRect: CGRect
    let patch: CGImage?
}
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
    @Published var hideControls = true
    @Published var engine = "web"
    private var engineSince = Date()
    private var captureReady = false
    private var captureFailed = false
    private var engineEpoch = 0
    @Published var packets = 0
    @Published var frames = 0
    @Published var mode = "ocr"
    @Published var autoRegion = true
    @Published var editing = false
    @Published var manualRegion = CGRect(x: 0.08, y: 0.30, width: 0.84, height: 0.48)
    @Published var trackedRegion: CGRect?
    @Published var textRegion: CGRect?
    @Published var scanning = false
    @Published var resumeWanted = false
    private var stoppingCapture = false
    private var resumeTask: Task<Void,Never>?
    func suspendForBackground() {
        resumeWanted = active || starting
        resumeTask?.cancel()
        stop()
    }
    func resumeFromBackground() {
        guard resumeWanted else { return }
        resumeWanted = false
        resumeTask?.cancel()
        resumeTask = Task { @MainActor in
            for _ in 0..<30 {
                if Task.isCancelled { return }
                if !stoppingCapture && !recorder.isRecording { start(); return }
                try? await Task.sleep(nanoseconds:200_000_000)
            }
            status = "Hãy bấm Bật Vietsub để cấp lại quyền quay màn hình"
        }
    }
    @Published var overlayText = true
    @Published var audioPermission = ""
    private var pendingRegion: CGRect?
    private var lastWebCue = Date.distantPast
    private var webPollBusy = false
    @Published var webCueCount = 0
    @Published var maskChinese = true
    @Published var smallText = true
    @Published var holdTime = 0.85
    @Published var rotatedText = true
    private var scanPass = 0
    @Published var blurStrength: Double = 1.0
    @Published var lines: [OCRLine] = []
    @Published var previousLines: [OCRLine] = []
    private var previousUntil = Date.distantPast
    private var lastVisualFrame = Date.distantPast
    private var regionEpoch = 0
    private let renderContext = CIContext(options: [.cacheIntermediates: false])
    private var lastScanSignature = CGRect.zero
    private var lastScanSize = CGSize.zero
    private func clearVisuals() {
        lines = []; previousLines = []; lastVisualFrame = .distantPast; regionEpoch += 1
    }
    @Published var audioLevel = 0
    private var lastAudioMeter = Date.distantPast
    private var lastGoodSpeech = Date.distantPast
    private var speechFailures = 0
    private var webPoll: Task<Void, Never>?
    private var textCache: [String:String] = [:]
    private var previousGrid: [UInt8] = []
    private var motionCandidate: CGRect?
    private var motionTime = Date.distantPast
    private var nextScan = Date.distantPast
    private var scanStarted = Date.distantPast
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    var region: CGRect { autoRegion ? (trackedRegion ?? manualRegion) : manualRegion }
    func adjustRegion(_ rect: CGRect) {
        let w = min(1, max(0.10, rect.width)), h = min(1, max(0.045, rect.height))
        manualRegion = CGRect(x: min(1-w,max(0,rect.minX)), y: min(1-h,max(0,rect.minY)), width: w, height: h)
        autoRegion = false
        clearVisuals()
        textRegion = nil; pendingRegion = nil; subtitle = ""; lastTranslated = ""; pending = ""
    }
    func editRegion() {
        if !editing { manualRegion = region; autoRegion = false; clearVisuals() }
        editing.toggle()
    }
    func enableAuto() { editing = false; autoRegion = true; geometryTime = .distantPast; clearVisuals() }
    func requestPermissions() {
        SFSpeechRecognizer.requestAuthorization { auth in
            Task { @MainActor in
                self.audioPermission = auth == .authorized ? "Speech: đã cấp" : "Speech: chưa cấp"
            }
        }
        if mic {
            AVAudioApplication.requestRecordPermission { granted in
                Task { @MainActor in self.audioPermission += granted ? " · Micro: đã cấp" : " · Micro: bị từ chối" }
            }
        }
    }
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
        videoRect = nil; detectedVideo = false; geometryTime = .distantPast; trackedRegion = nil; previousGrid = []; motionCandidate = nil
        lastOCR = .distantPast; lastWebCue = .distantPast
        if active && speechAllowed && engine == "audio" { beginRecognition() }
        web.load(URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 60))
    }
    private func clearText() { clearVisuals(); original = ""; subtitle = ""; pending = ""; lastPublished = ""; lastTranslated = ""; source = ""; textRegion = nil; pendingRegion = nil }
    func switchEngine(_ next: String) {
        guard engine != next else { return }
        engine = next; engineSince = Date(); engineEpoch += 1
        generation += 1; rotation?.cancel(); rotation = nil
        request?.endAudio(); request = nil; speechTask?.cancel(); speechTask = nil
        scanning = false; clearText()
        if (next == "audio" || next == "hybrid") && speechAllowed && captureReady { beginRecognition() }
        status = "Nguồn: " + (next == "web" ? "phụ đề web" : next == "ocr" ? "màn hình" : "âm thanh")
    }
    func changeMode(_ next: String) {
        mode = next
        guard active else { return }
        switchEngine("ocr")
    }
    private func tickEngine() {
        if engine == "hybrid" { return }
        guard mode == "auto" else { return }
        let elapsed = Date().timeIntervalSince(engineSince)
        if engine == "web" && elapsed > 3 && Date().timeIntervalSince(lastWebCue)>3 && captureReady {
            switchEngine("ocr")
        } else if engine == "ocr" && elapsed > 6 && Date().timeIntervalSince(lastOCR)>5 && speechAllowed {
            switchEngine("audio")
        } else if engine == "audio" && elapsed > 8 && Date().timeIntervalSince(lastGoodSpeech)>7 {
            switchEngine("web")
        }
    }
    func start() {
        guard !active && !starting && !stoppingCapture else { return }
        if !translationReady { retryTranslation(); status = "Đang chuẩn bị bộ dịch; vẫn khởi động nhận diện" }
        if mic && mode != "ocr" && AVAudioApplication.shared.recordPermission != .granted {
            AVAudioApplication.requestRecordPermission { granted in
                Task { @MainActor in
                    if granted { self.start() }
                    else { self.status = "Chưa có quyền micro. Mở Cài đặt hoặc tắt Micro." }
                }
            }
            return
        }
        starting = true
        editing = false
        run += 1
        let token = run
        let launch: (SFSpeechRecognizerAuthorizationStatus) -> Void = { auth in
            Task { @MainActor in
                guard self.run == token else { return }
                self.speechAllowed = auth == .authorized && self.recognizer?.isAvailable == true
                self.captureReady = false; self.captureFailed = false
                if !self.speechAllowed && self.mode == "audio" { self.starting = false; self.status = "Hãy cấp quyền Speech hoặc chọn Chữ trên phim"; return }
                self.recorder.isMicrophoneEnabled = false
                self.packets = 0; self.frames = 0; self.speechIssue = ""; self.lastOCR = .distantPast; self.ocrTime = .distantPast; self.ocrBusy = false; self.scanning = false; self.nextScan = .distantPast
                self.clearText()
                self.lastHeard = Date()
                self.active = true
                self.engine = "ocr"; self.engineSince = Date(); self.engineEpoch += 1
                self.lastWebCue = .distantPast; self.webCueCount = 0
                self.speechFailures = 0; self.audioLevel = 0
                self.webPoll?.cancel()
                self.webPoll = Task { @MainActor in
                    while !Task.isCancelled && self.active && self.run == token {
                        self.tickEngine()
                        if (self.engine == "web" || self.engine == "hybrid") && !self.editing && !self.webPollBusy { self.refreshVideoRect() }
                        try? await Task.sleep(nanoseconds: 180_000_000)
                    }
                }
                guard self.recorder.isAvailable else {
                    self.starting = false; self.captureFailed = true
                    if self.mode == "auto" { self.status = "Chỉ dùng phụ đề web: ReplayKit không khả dụng" }
                    else { self.stop(keepStatus:true); self.status = "ReplayKit không khả dụng" }
                    return
                }
                self.recorder.startCapture(handler: { sample, type, error in
                    Task { @MainActor in
                        guard self.run == token, self.active else { return }
                        if let error { self.captureReady = false; self.captureFailed = true; if self.mode == "auto" { self.switchEngine("web"); self.status = "Capture lỗi; dùng web" } else { self.stop(keepStatus:true); self.status = error.localizedDescription }; return }
                        if type == .video {
                            if self.engine == "ocr" || self.engine == "hybrid" { self.scanFrame(sample, token: token) }
                            return
                        }
                        guard type == (self.mic ? .audioMic : .audioApp) else { return }
                        if self.engine == "audio" || self.engine == "hybrid" {
                            self.packets += 1
                            self.request?.appendAudioSampleBuffer(sample)
                        }
                    }
                }, completionHandler: { error in
                    Task { @MainActor in
                        guard self.run == token else { return }
                        self.starting = false
                        if let error { self.captureFailed = true; self.captureReady = false; if self.mode == "auto" { self.switchEngine("web"); self.status = "Capture lỗi; tiếp tục web" } else { self.stop(keepStatus:true); self.status = error.localizedDescription } }
                        else { self.captureReady = true; if (self.engine == "audio" || self.engine == "hybrid") && self.speechAllowed { self.beginRecognition() }; self.status = "Đang chạy: " + self.engine }
                    }
                })
            }
        }
        launch(.denied)
    }
    func stop(keepStatus: Bool = false) {
        run += 1; generation += 1; active = false; starting = false
        rotation?.cancel(); rotation = nil
        webPoll?.cancel(); webPoll = nil; webPollBusy = false
        request?.endAudio(); request = nil; speechTask?.cancel(); speechTask = nil
        if recorder.isRecording || captureReady {
            stoppingCapture = true
            recorder.stopCapture { _ in Task { @MainActor in self.stoppingCapture = false } }
        }
        captureReady = false
        pending = ""; ocrBusy = false; scanning = false; subtitle = ""; textRegion = nil; clearVisuals()
        if !keepStatus { status = "Đã tắt Vietsub" }
    }
    private func beginRecognition() {
        generation += 1
        let g = generation
        rotation?.cancel()
        request?.endAudio(); speechTask?.cancel()
        guard active, (engine == "audio" || engine == "hybrid"), let recognizer, recognizer.isAvailable else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition && speechFailures < 2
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
                        self.speechIssue = ""; self.speechFailures = 0; self.lastGoodSpeech = Date()
                        if self.engine == "audio" || (self.engine == "hybrid" && Date().timeIntervalSince(self.lastOCR)>1.5 && Date().timeIntervalSince(self.lastWebCue)>1.0) {
                            self.pendingRegion = nil
                            self.acceptLine(line, from: "âm thanh")
                        }
                    }
                }
                if let error { self.speechIssue = error.localizedDescription; self.speechFailures += 1 }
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
        guard !webPollBusy else { return }
        webPollBusy = true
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
          let cue = "";
          const tracks = Array.from(v.textTracks || []);
          const eligible = tracks.filter(t => t.kind === 'subtitles' || t.kind === 'captions');
          const chinese = eligible.filter(t => /^(zh|cmn|yue)/i.test(t.language || '') || /中文|汉语|漢語|简体|繁體/.test(t.label || ''));
          const chosen = chinese.length ? chinese : eligible.filter(t=>t.mode==='showing');
          for(const t of chosen){
            if(t.mode==='disabled') t.mode='hidden';
            const text=Array.from(t.activeCues||[]).map(c=>c.text || '').join(' ').replace(/<[^>]*>/g,'').trim();
            if(/[\\u3400-\\u9fff]/.test(text)){cue=text;break;}
          }
          let cueRect = null;
          if(!cue){
            const selectors=['.vjs-text-track-display .vjs-text-track-cue','.plyr__caption','.jw-captions-text','.art-subtitle','.dplayer-subtitle'];
            for(const el of document.querySelectorAll(selectors.join(','))){
              const b=el.getBoundingClientRect(), t=(el.innerText||'').trim();
              if(b.width>0 && b.height>0 && b.left>=x-4 && b.right<=x+w+4 && b.top>=y-4 && b.bottom<=y+h+4 && /[\\u3400-\\u9fff]/.test(t)){
                cue=t;cueRect={x:b.x,y:b.y,w:b.width,h:b.height};break;
              }
            }
          }
          return {x,y,w,h,vw:innerWidth,vh:innerHeight,cue, cueRect, paused:v.paused, time:v.currentTime};
        })()
        """
        web.evaluateJavaScript(js) { [weak self] result, _ in
            Task { @MainActor in
                guard let self, self.run == token, self.active else { return }
                self.webPollBusy = false
                guard self.engine != "audio" else { return }
                guard let d = result as? [String: Any],
                      let x=d["x"] as? NSNumber, let y=d["y"] as? NSNumber, let w=d["w"] as? NSNumber, let h=d["h"] as? NSNumber, let vw=d["vw"] as? NSNumber, vw.doubleValue > 0 else {
                    self.videoRect = nil; self.detectedVideo = false; return
                }
                let scale = self.web.bounds.width / CGFloat(vw.doubleValue)
                let rect = CGRect(x: CGFloat(x.doubleValue)*scale, y: CGFloat(y.doubleValue)*scale, width: CGFloat(w.doubleValue)*scale, height: CGFloat(h.doubleValue)*scale)
                self.videoRect = rect.intersection(self.web.bounds)
                self.detectedVideo = !(self.videoRect?.isEmpty ?? true)
                if let v = self.videoRect, !v.isNull, !v.isEmpty, self.web.bounds.width > 0, self.web.bounds.height > 0 {
                    self.trackedRegion = CGRect(x: v.minX/self.web.bounds.width, y: v.minY/self.web.bounds.height, width: v.width/self.web.bounds.width, height: v.height/self.web.bounds.height)
                    if (self.engine == "web" || self.engine == "hybrid"), !self.editing, let cue = d["cue"] as? String, !cue.isEmpty {
                        let base = self.trackedRegion ?? self.region
                        var box = CGRect(x:base.minX+base.width*0.1,y:base.minY+base.height*0.85,width:base.width*0.8,height:base.height*0.12)
                        if let c = d["cueRect"] as? [String:NSNumber], let cx=c["x"],let cy=c["y"],let cw=c["w"],let ch=c["h"] {
                            let bw=self.web.bounds.width, bh=self.web.bounds.height
                            box = CGRect(x:CGFloat(cx.doubleValue)*scale/bw,y:CGFloat(cy.doubleValue)*scale/bh,width:CGFloat(cw.doubleValue)*scale/bw,height:CGFloat(ch.doubleValue)*scale/bh)
                        }
                        if self.autoRegion || self.region.intersects(box) {
                            self.lastWebCue = Date()
                            if cue != self.original { self.webCueCount += 1 }
                            self.pendingRegion = box
                            if cue == self.original { self.textRegion = box }
                            self.acceptLine(cue, from:"phụ đề web")
                        }
                    } else if self.source == "phụ đề web", Date().timeIntervalSince(self.lastWebCue)>0.25 {
                        self.subtitle = ""; self.pending = ""; self.lastTranslated = ""; self.original = ""; self.textRegion = nil
                    }
                }
            }
        }
    }
    // Motion fallback samples only the web viewport. No network or frame storage.
    private func trackMotion(_ pixel: CVPixelBuffer, webBox: CGRect, screen: CGRect) {
        let now = Date()
        guard !detectedVideo, autoRegion, now.timeIntervalSince(motionTime) > 0.55 else { return }
        motionTime = now
        let img = CIImage(cvPixelBuffer: pixel)
        let sx = img.extent.width/screen.width, sy = img.extent.height/screen.height
        let area = CGRect(x: (webBox.minX-screen.minX)*sx, y: (screen.maxY-webBox.maxY)*sy, width: webBox.width*sx, height: webBox.height*sy).intersection(img.extent)
        guard !area.isEmpty, area.width > 10, area.height > 10 else { return }
        let w = 24, h = 36
        let small = img.cropped(to: area).transformed(by: CGAffineTransform(translationX: -area.minX, y: -area.minY)).transformed(by: CGAffineTransform(scaleX: CGFloat(w)/area.width, y: CGFloat(h)/area.height))
        var bytes = [UInt8](repeating: 0, count: w*h*4)
        bytes.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress { ciContext.render(small, toBitmap: base, rowBytes: w*4, bounds: CGRect(x: 0,y: 0,width: w,height: h), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()) }
        }
        var grid = [UInt8](repeating: 0, count: w*h)
        for i in grid.indices {
            let offset = i * 4
            let red = Int(bytes[offset]) * 3
            let green = Int(bytes[offset+1]) * 6
            let blue = Int(bytes[offset+2])
            grid[i] = UInt8((red + green + blue) / 10)
        }
        defer { previousGrid = grid }
        guard previousGrid.count == grid.count else { return }
        var rows = [Int](repeating: 0,count: h), cols = [Int](repeating: 0,count: w)
        for y in 0..<h {
            for x in 0..<w {
                let index = y*w+x
                let delta = Int(grid[index]) - Int(previousGrid[index])
                if abs(delta) > 20 { rows[y] += 1; cols[x] += 1 }
            }
        }
        let yr = rows.indices.filter { rows[$0] >= 5 }, xr = cols.indices.filter { cols[$0] >= 3 }
        guard let y0=yr.first, let y1=yr.last, let x0=xr.first, let x1=xr.last, y1-y0 >= 4, x1-x0 >= 8 else { return }
        let candidate = CGRect(x: CGFloat(max(0,x0-1))/CGFloat(w), y: CGFloat(max(0,h-y1-2))/CGFloat(h), width: CGFloat(min(w,x1+2)-max(0,x0-1))/CGFloat(w), height: CGFloat(min(h,y1+2)-max(0,y0-1))/CGFloat(h))
        guard candidate.height < 0.92 else { return }
        if let old = motionCandidate, abs(old.midY-candidate.midY)<0.10, abs(old.midX-candidate.midX)<0.12 {
            trackedRegion = old.union(candidate).intersection(CGRect(x:0,y:0,width:1,height:1))
        }
        motionCandidate = candidate
    }
    private var snapshotBusy = false
    private func scanFrame(_ sample: CMSampleBuffer, token: Int, clean: Bool = false) {
        let now = Date()
        // Screen-only OCR.
        guard let pixel = CMSampleBufferGetImageBuffer(sample), let window = web.window else { return }
        let screen = window.bounds
        guard screen.width > 0, screen.height > 0 else { return }
        let fw = CGFloat(CVPixelBufferGetWidth(pixel)), fh = CGFloat(CVPixelBufferGetHeight(pixel))
        guard fh > 0, abs(fw/fh - screen.width/screen.height) < 0.15 else { return }
        let webBox = web.convert(web.bounds, to: window)
        guard webBox.width > 0, webBox.height > 0 else { return }
        if lastScanSize != web.bounds.size {
            lastScanSize = web.bounds.size
            clearVisuals()
        }
        guard !editing, !ocrBusy, !snapshotBusy, now >= nextScan else { return }
        // Capture original pixels, never our own translated text or blur patches.
        let hasOverlay = !lines.isEmpty || !subtitle.isEmpty
        if hasOverlay && !clean {
            guard !snapshotBusy else { return }
            snapshotBusy = true
            let cfg = WKSnapshotConfiguration()
            cfg.rect = web.bounds
            cfg.afterScreenUpdates = false
            cfg.snapshotWidth = NSNumber(value: Double(min(web.bounds.width * 2, 1600)))
            web.takeSnapshot(with:cfg) { [weak self] image, _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.snapshotBusy = false
                    guard self.active, self.run == token else { return }
                    guard let image, let cg = image.cgImage else {
                        self.nextScan = Date().addingTimeInterval(0.5)
                        return
                    }
                    let w = Int(fw), h = Int(fh)
                    var buffer: CVPixelBuffer?
                    let attrs = [kCVPixelBufferCGImageCompatibilityKey:true,kCVPixelBufferCGBitmapContextCompatibilityKey:true] as CFDictionary
                    guard CVPixelBufferCreate(kCFAllocatorDefault,w,h,kCVPixelFormatType_32BGRA,attrs,&buffer)==kCVReturnSuccess, let buffer else { return }
                    CVPixelBufferLockBaseAddress(buffer,[])
                    if let ctx = CGContext(data:CVPixelBufferGetBaseAddress(buffer),width:w,height:h,bitsPerComponent:8,bytesPerRow:CVPixelBufferGetBytesPerRow(buffer),space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                        let sx = fw / screen.width
                        let sy = fh / screen.height
                        ctx.draw(cg,in:CGRect(x:(webBox.minX-screen.minX)*sx,y:(screen.maxY-webBox.maxY)*sy,width:webBox.width*sx,height:webBox.height*sy))
                    }
                    CVPixelBufferUnlockBaseAddress(buffer,[])
                    var format: CMVideoFormatDescription?
                    guard CMVideoFormatDescriptionCreateForImageBuffer(allocator:kCFAllocatorDefault,imageBuffer:buffer,formatDescriptionOut:&format)==noErr,let format else { return }
                    var timing=CMSampleTimingInfo(duration:.invalid,presentationTimeStamp:.zero,decodeTimeStamp:.invalid)
                    var cleanSample: CMSampleBuffer?
                    if CMSampleBufferCreateReadyWithImageBuffer(allocator:kCFAllocatorDefault,imageBuffer:buffer,formatDescription:format,sampleTiming:&timing,sampleBufferOut:&cleanSample)==noErr,let cleanSample {
                        self.scanFrame(cleanSample,token:token,clean:true)
                    }
                }
            }
            return
        }
        let selectedRegion = autoRegion ? CGRect(x:0,y:0,width:1,height:1) : region
        let local = CGRect(x: selectedRegion.minX*web.bounds.width, y: selectedRegion.minY*web.bounds.height, width: selectedRegion.width*web.bounds.width, height: selectedRegion.height*web.bounds.height)
        let crop = web.convert(local, to: window).intersection(screen)
        guard !crop.isNull, crop.width > 15, crop.height > 12 else { scanning = false; nextScan = now.addingTimeInterval(0.4); return }
        let roi = CGRect(x:(crop.minX-screen.minX)/screen.width, y:1-(crop.maxY-screen.minY)/screen.height, width:crop.width/screen.width,height:crop.height/screen.height)
        let epoch = regionEpoch
        let detailed = smallText
        scanPass += 1
        let angles: [Double] = rotatedText ? [0, [90.0, -90.0, 180.0, 30.0, -30.0, 45.0, -45.0][scanPass % 7]] : [0]
        let strength = CGFloat(blurStrength)
        let renderer = renderContext
        ocrBusy = true; ocrTime = now; frames += 1
        scanning = false
        nextScan = now.addingTimeInterval(detailed ? 0.20 : 0.10)
        ocrQueue.async { [weak self] in
            let img = CIImage(cvPixelBuffer: pixel)
            let ew = img.extent.width, eh = img.extent.height
            let requested = CGRect(x:roi.minX*ew,y:roi.minY*eh,width:roi.width*ew,height:roi.height*eh)
            let area = requested.integral.intersection(img.extent)
            var hits: [OCRHit] = []
            if !area.isEmpty && area.width > 1 && area.height > 1 {
                let cropped = img.cropped(to:area)
                let moved = cropped.transformed(by:CGAffineTransform(translationX:-area.minX,y:-area.minY))
                // Upscale the chosen region (not the entire screen) for tiny glyphs.
                let longest = max(area.width,area.height)
                let factor: CGFloat = detailed ? max(1,min(2,2400/longest)) : 1
                let enlarged = moved.transformed(by:CGAffineTransform(scaleX:factor,y:factor))
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = detailed ? .accurate : .fast
                req.recognitionLanguages = ["zh-Hans","zh-Hant","en-US"]
                req.usesLanguageCorrection = false
                req.minimumTextHeight = detailed ? 0.001 : 0.004
                do {
                    for angle in angles {
                    let transform = CGAffineTransform(rotationAngle: CGFloat(angle * .pi / 180))
                    let rotated = enlarged.transformed(by: transform)
                    let extent = rotated.extent.integral
                    if let cg = renderer.createCGImage(rotated,from:extent) {
                        try VNImageRequestHandler(cgImage:cg,orientation:.up,options:[:]).perform([req])
                        for obs in req.results ?? [] {
                            guard let c=obs.topCandidates(1).first, c.confidence >= 0.12 else { continue }
                            let t=c.string.trimmingCharacters(in:.whitespacesAndNewlines)
                            let han=t.unicodeScalars.contains { scalar in
                                let n=Int(scalar.value)
                                return (0x3400...0x9FFF).contains(n) || (0x20000...0x2FA1F).contains(n)
                            }
                            guard han, !t.isEmpty else { continue }
                            let b=obs.boundingBox
                            let rotatedBox = CGRect(x:extent.minX+b.minX*extent.width,y:extent.minY+b.minY*extent.height,width:b.width*extent.width,height:b.height*extent.height)
                            let back = rotatedBox.applying(transform.inverted())
                            let raw = CGRect(x:area.minX+back.minX/factor,y:area.minY+back.minY/factor,width:back.width/factor,height:back.height/factor).intersection(area)
                            guard !raw.isEmpty else { continue }
                            let pad = max(1,min(4,min(raw.width,raw.height)*0.07))
                            let mask=raw.insetBy(dx:-pad,dy:-pad).integral.intersection(area)
                            guard !mask.isNull,mask.width>0,mask.height>0 else { continue }
                            func localBox(_ p:CGRect)->CGRect {
                                let x=screen.minX+p.minX/ew*screen.width
                                let y=screen.minY+(1-p.maxY/eh)*screen.height
                                let w=p.width/ew*screen.width
                                let h=p.height/eh*screen.height
                                return CGRect(x:(x-webBox.minX)/webBox.width,y:(y-webBox.minY)/webBox.height,width:w/webBox.width,height:h/webBox.height)
                            }
                            let radius = max(2,min(12,min(raw.width,raw.height)*0.22*strength))
                            let blurred=img.clampedToExtent().applyingFilter("CIGaussianBlur",parameters:["inputRadius":radius]).cropped(to:mask)
                            let patch=renderer.createCGImage(blurred,from:mask)
                            let box = localBox(raw)
                            let duplicate = hits.contains { hit in
                                guard hit.rect.intersects(box) else { return false }
                                let overlap = hit.rect.intersection(box)
                                return hit.text == t || overlap.width * overlap.height > box.width * box.height * 0.65
                            }
                            if !duplicate {
                                hits.append(OCRHit(angle:-angle,text:t,rect:box,maskRect:localBox(mask),patch:patch))
                            }
                        }
                    }
                    }
                } catch {}
            }
            Task { @MainActor in
                guard let self,self.run == token,self.active else { return }
                self.ocrBusy = false
                guard (self.engine == "ocr" || self.engine == "hybrid"), !self.editing,self.regionEpoch == epoch,self.lastScanSize == self.web.bounds.size else { return }
                let old = self.lines
                var updated: [OCRLine] = []
                var used = Set<UUID>()
                for hit in hits {
                    // Match by string and nearest position; never reuse a vanished line.
                    let candidates=old.filter { $0.text == hit.text && !used.contains($0.id) }
                    let previous=candidates.min { a,b in
                        let da=abs(a.rect.midX-hit.rect.midX)+abs(a.rect.midY-hit.rect.midY)
                        let db=abs(b.rect.midX-hit.rect.midX)+abs(b.rect.midY-hit.rect.midY)
                        return da<db
                    }
                    let id=previous?.id ?? UUID()
                    used.insert(id)
                    let translated=self.textCache[hit.text] ?? previous?.vietnamese ?? ""
                    updated.append(OCRLine(id:id,text:hit.text,rect:hit.rect,maskRect:hit.maskRect,patch:hit.patch,vietnamese:translated,seen:Date(),angle:hit.angle))
                }
                for prior in old where !used.contains(prior.id) && Date().timeIntervalSince(prior.seen) < self.holdTime {
                    if !prior.vietnamese.isEmpty { updated.append(prior) }
                }
                let replaced = old.filter { prior in
                    !prior.vietnamese.isEmpty && updated.contains { $0.text != prior.text && $0.rect.intersects(prior.rect) }
                }
                if !replaced.isEmpty {
                    self.previousLines = replaced
                    self.previousUntil = Date().addingTimeInterval(1.0)
                }
                self.lines = updated
                self.lastVisualFrame = Date()
                if !hits.isEmpty {
                    self.lastOCR = Date()
                    self.lastHeard = Date()
                    self.status = "OCR: \(updated.count) dòng đang hiện"
                    if self.source == "âm thanh" {
                        self.subtitle = ""; self.pending = ""; self.lastTranslated = ""; self.textRegion = nil
                    }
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
            try? await Task.sleep(nanoseconds: 10_000_000)
            guard !Task.isCancelled else { break }
            guard active else { continue }
            if !previousLines.isEmpty && Date() >= previousUntil { previousLines = [] }
            // Only completed OCR observations expire visible lines.
            if !lines.isEmpty && !(engine == "hybrid" && Date().timeIntervalSince(lastWebCue)<0.6 && source == "phụ đề web") {
                let ordered = lines.filter { $0.vietnamese.isEmpty }.sorted { a,b in
                    if abs(a.rect.midY-b.rect.midY) > 0.035 { return a.rect.midY < b.rect.midY }
                    return a.rect.minX < b.rect.minX
                }
                var unique = Set<String>()
                let needed = ordered.map(\.text).filter { unique.insert($0).inserted }
                if !needed.isEmpty {
                    let token = run
                    let epoch = regionEpoch
                    do {
                        let requests = needed.map { TranslationSession.Request(sourceText:$0,clientIdentifier:$0) }
                        for request in requests {
                        let response = try await session.translate(request.sourceText)
                        guard active, run == token, regionEpoch == epoch else { break }
                        textCache[response.sourceText] = response.targetText
                        var partial = lines
                        for index in partial.indices where partial[index].text == response.sourceText { partial[index].vietnamese = response.targetText }
                        lines = partial
                        }

                        guard active, run == token, regionEpoch == epoch else { continue }
                        if textCache.count > 5000 { textCache = textCache.filter { entry in lines.contains { $0.text == entry.key } } }

                        var translatedLines = lines
                        for index in translatedLines.indices {
                            if let translated = textCache[translatedLines[index].text] { translatedLines[index].vietnamese = translated }
                        }
                        lines = translatedLines
                                    } catch { status = "Lỗi dịch OCR: \(error.localizedDescription)" }
                }
                continue
            }
            if source == "âm thanh" && Date().timeIntervalSince(lastHeard)>1.4 {
                subtitle = ""; pending = ""; lastTranslated = ""; original = ""
            }
            if Date().timeIntervalSince(lastHeard) > 10 {
                status = mode == "audio" ? (speechIssue.isEmpty ? "Chưa nhận ra lời thoại" : speechIssue) : (frames == 0 ? "Chưa có khung hình OCR" : "Chưa thấy chữ: chỉnh vùng quét nếu cần")
                subtitle = ""
            }
            let text = pending
            guard !text.isEmpty, text != lastTranslated else { continue }
            let token = run
            let from = source
            let targetRegion = pendingRegion
            do {
                let translated: String
                if let saved = textCache[text] { translated = saved }
                else {
                    let result = try await session.translate(text)
                    translated = result.targetText
                    if textCache.count > 250 { textCache.removeAll(keepingCapacity:true) }
                    textCache[text] = translated
                }
                guard active, token == run else { continue }
                guard text == pending, (lines.isEmpty || (engine == "hybrid" && from == "phụ đề web")) else { continue }
                subtitle = translated
                textRegion = targetRegion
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

struct RegionFrame: View {
    let region: CGRect
    let size: CGSize
    let editing: Bool
    let change: (CGRect) -> Void
    @State private var startRect: CGRect?
    @State private var pinchRect: CGRect?
    private let blue = Color(red: 0.10,green: 0.68,blue: 1)
    private var rect: CGRect { CGRect(x:region.minX*size.width,y:region.minY*size.height,width:region.width*size.width,height:region.height*size.height) }
    func drag(_ x: Int, _ y: Int) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global).onChanged { v in
            guard size.width>0,size.height>0 else { return }
            if startRect == nil { startRect = region }
            guard let r=startRect else { return }
            let dx=v.translation.width/size.width, dy=v.translation.height/size.height
            if x==0 && y==0 { change(r.offsetBy(dx:dx,dy:dy)); return }
            var l=r.minX,t=r.minY,rr=r.maxX,bb=r.maxY
            if x<0 { l=min(rr-0.10,max(0,l+dx)) }
            if x>0 { rr=max(l+0.10,min(1,rr+dx)) }
            if y<0 { t=min(bb-0.045,max(0,t+dy)) }
            if y>0 { bb=max(t+0.045,min(1,bb+dy)) }
            change(CGRect(x:l,y:t,width:rr-l,height:bb-t))
        }.onEnded { _ in startRect=nil }
    }
    var pinch: some Gesture {
        MagnifyGesture().onChanged { v in
            if pinchRect == nil { pinchRect=region }
            guard let r=pinchRect else { return }
            let w=r.width*v.magnification,h=r.height*v.magnification
            change(CGRect(x:r.midX-w/2,y:r.midY-h/2,width:w,height:h))
        }.onEnded { _ in pinchRect=nil }
    }
    var body: some View {
        ZStack(alignment:.topLeading) {
            if editing {
                Rectangle().fill(blue.opacity(0.10)).overlay(Rectangle().strokeBorder(blue,lineWidth:3))
                    .frame(width:rect.width,height:rect.height).contentShape(Rectangle())
                    .gesture(drag(0,0)).simultaneousGesture(pinch)
                    .position(x:rect.midX,y:rect.midY)
                ForEach(0..<8,id:\.self) { i in
                    let xs=[-1,0,1,-1,1,-1,0,1], ys=[-1,-1,-1,0,0,1,1,1]
                    let x=xs[i],y=ys[i]
                    ZStack { Color.clear; RoundedRectangle(cornerRadius:3).fill(blue).overlay(RoundedRectangle(cornerRadius:3).stroke(.white,lineWidth:1.5)).frame(width:14,height:14) }
                    .frame(width:36,height:36).contentShape(Rectangle())
                    .gesture(drag(x,y))
                    .position(x:x<0 ? rect.minX : x>0 ? rect.maxX : rect.midX,y:y<0 ? rect.minY : y>0 ? rect.maxY : rect.midY)
                }
            } else {
                Rectangle().strokeBorder(blue.opacity(0.8),lineWidth:2).frame(width:rect.width,height:rect.height).position(x:rect.midX,y:rect.midY).allowsHitTesting(false)
            }
        }.frame(width:size.width,height:size.height).allowsHitTesting(editing)
    }
}

struct TranslatedGlyphLine: View {
    let line: OCRLine
    let size: CGSize
    var offsetY: CGFloat = 0
    var body: some View {
        let vertical = abs(line.angle) == 90
        let height = max(8, vertical ? line.rect.width*size.width : line.rect.height*size.height)
        let fontSize = min(100,max(6,height*0.90))
        let available = max(20,(vertical ? size.height : size.width)-16)
        let measured = (line.vietnamese as NSString).size(withAttributes:[.font:UIFont.systemFont(ofSize:fontSize,weight:.semibold)]).width
        let width = min(available,max(20,measured+8))
        let x = vertical ? line.rect.midX*size.width : min(size.width-width/2,max(width/2,line.rect.midX*size.width))
        Text(line.vietnamese)
            .font(.system(size:fontSize,weight:.semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .lineLimit(nil)
            .fixedSize(horizontal:false,vertical:true)
            .shadow(color:.black,radius:0.8,x:1,y:1)
            .shadow(color:.black,radius:0.8,x:-1,y:-1)
            .frame(width:width)
            .rotationEffect(.degrees(line.angle))
            .position(x:x,y:line.rect.midY*size.height-offsetY)
            .allowsHitTesting(false)
    }
}
struct ContentView: View {
    @StateObject private var player = Player()
    @Environment(\.scenePhase) private var phase
    @FocusState private var addressFocus: Bool
    @State private var screenTranslation = false
    private func stackOffset(_ line: OCRLine, size: CGSize) -> CGFloat {
        let newer = player.lines.filter { $0.id != line.id && !$0.vietnamese.isEmpty && $0.seen > line.seen && $0.rect.intersects(line.rect) }
        return newer.reduce(CGFloat.zero) { total, next in
            let h = max(8,next.rect.height*size.height)
            let font = UIFont.systemFont(ofSize:min(100,max(6,h*0.90)),weight:.semibold)
            let bounds = (next.vietnamese as NSString).boundingRect(with:CGSize(width:max(8,size.width-16),height:10000),options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:[.font:font],context:nil)
            return total + max(h,bounds.height)+4
        }
    }
    var body: some View {
        ZStack(alignment: .top) {
            GeometryReader { geo in
                ZStack(alignment: .bottom) {
                    Browser(web: player.web)
                    if !player.editing {
                        if !player.lines.isEmpty {
                            ForEach(player.previousLines) { line in
                                if player.overlayText {
                                    TranslatedGlyphLine(line:line,size:geo.size)
                                        .offset(y:-max(32,line.rect.height*geo.size.height*2.5))
                                }
                            }
                            ForEach(player.lines) { line in
                                if player.overlayText {
                                    if !player.scanning, player.maskChinese, !line.vietnamese.isEmpty, let patch = line.patch {
                                        Image(decorative: patch, scale: 1, orientation: .up)
                                            .resizable()
                                            .frame(width:max(1,line.maskRect.width*geo.size.width),height:max(1,line.maskRect.height*geo.size.height))
                                            .position(x:line.maskRect.midX*geo.size.width,y:line.maskRect.midY*geo.size.height)
                                            .allowsHitTesting(false)
                                    }
                                    if !player.scanning && !line.vietnamese.isEmpty {
                                        TranslatedGlyphLine(line:line,size:geo.size,offsetY:stackOffset(line, size:geo.size))
                                    }
                                }
                            }
                            if !player.scanning && !player.overlayText {
                                Text(player.lines.map(\.vietnamese).filter{ !$0.isEmpty }.joined(separator:"\n"))
                                    .font(.system(size:19,weight:.semibold)).foregroundStyle(.white)
                                    .shadow(color:.black,radius:2,x:1,y:1).padding(12).allowsHitTesting(false)
                            }
                        } else if !player.scanning && !player.subtitle.isEmpty {
                            if player.overlayText, let r = player.textRegion {
                                let width = min(geo.size.width*0.96,max(r.width*geo.size.width,geo.size.width*0.28))
                                Text(player.subtitle).font(.system(size:min(23,max(11,r.height*geo.size.height*0.78)),weight:.semibold))
                                    .foregroundStyle(.white).multilineTextAlignment(.center).lineLimit(3).minimumScaleFactor(0.6)
                                    .shadow(color:.black,radius:1,x:1,y:1)
                                    .frame(width:width)
                                    .position(x:min(geo.size.width-width/2,max(width/2,r.midX*geo.size.width)),y:r.midY*geo.size.height)
                                    .allowsHitTesting(false)
                            } else {
                                Text(player.subtitle).font(.system(size:21,weight:.semibold)).foregroundStyle(.white)
                                    .multilineTextAlignment(.center).shadow(color:.black,radius:2,x:1,y:1)
                                    .padding(12).allowsHitTesting(false)
                            }
                        }
                    }
                    if player.editing {
                        RegionFrame(region: player.region, size: geo.size, editing: player.editing, change: player.adjustRegion)
                    }
                    if player.hideControls {
                        VStack { HStack { Spacer(); Button { player.hideControls = false } label: { Image(systemName: "slider.horizontal.3").padding(14).background(.black.opacity(0.8), in: Circle()) } }; Spacer() }.padding(8)
                    }
                }.clipped()
            }
            if !player.hideControls {
                ScrollView {
                    VStack(spacing: 0) {
                VStack(spacing: 8) {
                    HStack {
                        Label("VietSub Live 3.2", systemImage: "captions.bubble.fill").font(.headline)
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
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Circle().fill(player.active ? .green : .gray).frame(width: 9, height: 9)
                        Text(player.status).font(.caption).lineLimit(2)
                        Spacer()
                        if player.active { Text("\(player.frames) ảnh · \(player.packets) âm").font(.caption2).foregroundStyle(.secondary) }
                    }
                    Button { player.stop(); screenTranslation = true } label: { Label("Dịch ứng dụng khác (PiP)", systemImage: "pip.enter").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
                    Text("OCR toàn màn hình · Không thu âm").font(.caption)
                    if player.mode != "audio" {
                        HStack {
                            Button { player.enableAuto() } label: { Label("Auto bám", systemImage: "viewfinder") }.tint(player.autoRegion ? .cyan : .gray)
                            Button { player.editRegion() } label: { Label(player.editing ? "Xong" : "Chỉnh khung", systemImage: "crop") }.tint(player.editing ? .green : .blue)
                            Spacer()
                            Toggle("Đè chữ", isOn: $player.overlayText).font(.caption).fixedSize()
                        }.buttonStyle(.bordered)
                    }
                    if player.mode != "audio" {
                        Toggle("Làm nhòe chữ gốc", isOn: $player.maskChinese).font(.caption)
                        Toggle("Bắt chữ siêu nhỏ", isOn: $player.smallText).font(.caption)
                        Toggle("Chữ xoay / dọc", isOn: $player.rotatedText).font(.caption)
                        HStack { Text("Giữ chữ").font(.caption); Slider(value:$player.holdTime,in:0.4...1.8); Text(String(format:"%.1fs",player.holdTime)).font(.caption) }
                        if player.maskChinese {
                            HStack { Text("Độ nhòe").font(.caption); Slider(value:$player.blurStrength,in:0.6...2.0) }
                        }
                        if player.active { Text("Web: \(player.webCueCount) câu · OCR: \(player.frames) khung · Âm: \(player.packets) gói").font(.caption2).foregroundStyle(.secondary) }
                    }
                    if !player.audioPermission.isEmpty { Text(player.audioPermission).font(.caption2).foregroundStyle(.secondary) }
                    HStack {
                        Button { if player.active || player.starting { player.stop() } else { player.start() } } label: { Label(player.active || player.starting ? "Tắt Vietsub" : "Bật Vietsub", systemImage: player.active ? "stop.fill" : "play.fill").frame(maxWidth: .infinity).padding(5) }.buttonStyle(.borderedProminent).tint(player.active ? .red : .blue)
                        if !player.translationReady { Button("Tải bộ dịch") { player.retryTranslation() }.buttonStyle(.bordered) }
                    }
                }.padding(10)
                    }
                }.frame(maxHeight: 420).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18)).padding(8)
            }
        }.background(Color.black).preferredColorScheme(.dark)
        .sheet(isPresented: $screenTranslation) { ScreenSubtitleView() }
        .translationTask(player.config) { session in await player.translateLoop(session) }
        .onChange(of: phase) { _, new in
            if new == .background { player.suspendForBackground() }
            else if new == .active { player.resumeFromBackground() }
        }
    }
}
@main struct VietSubApp: App { var body: some Scene { WindowGroup { ContentView() } } }
