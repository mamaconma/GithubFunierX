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
    @Published var autoRegion = true
    @Published var editing = false
    @Published var manualRegion = CGRect(x: 0.08, y: 0.30, width: 0.84, height: 0.48)
    @Published var trackedRegion: CGRect?
    @Published var textRegion: CGRect?
    @Published var scanning = false
    @Published var overlayText = true
    @Published var audioPermission = ""
    private var pendingRegion: CGRect?
    private var lastWebCue = Date.distantPast
    private var webPollBusy = false
    @Published var webCueCount = 0
    @Published var maskChinese = true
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
        textRegion = nil; pendingRegion = nil; subtitle = ""; lastTranslated = ""; pending = ""
    }
    func editRegion() {
        if !editing { manualRegion = region; autoRegion = false }
        editing.toggle()
    }
    func enableAuto() { editing = false; autoRegion = true; geometryTime = .distantPast }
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
        if active && speechAllowed && mode != "ocr" { beginRecognition() }
        web.load(URLRequest(url: url))
    }
    private func clearText() { original = ""; subtitle = ""; pending = ""; lastPublished = ""; lastTranslated = ""; source = ""; textRegion = nil; pendingRegion = nil }
    func start() {
        guard !active && !starting else { return }
        guard translationReady else { status = "Cần tải ngôn ngữ dịch trước"; return }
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
        SFSpeechRecognizer.requestAuthorization { auth in
            Task { @MainActor in
                guard self.run == token else { return }
                self.speechAllowed = auth == .authorized && self.recognizer?.isAvailable == true
                guard self.recorder.isAvailable else { self.starting = false; self.status = "Thiết bị chưa sẵn sàng thu hình"; return }
                if !self.speechAllowed && self.mode == "audio" { self.starting = false; self.status = "Hãy cấp quyền Speech hoặc chọn Chữ trên phim"; return }
                self.recorder.isMicrophoneEnabled = self.mic
                self.packets = 0; self.frames = 0; self.speechIssue = ""; self.lastOCR = .distantPast; self.ocrTime = .distantPast; self.ocrBusy = false; self.scanning = false; self.nextScan = .distantPast
                self.clearText()
                self.lastHeard = Date()
                self.active = true
                if self.speechAllowed && self.mode != "ocr" { self.beginRecognition() }
                self.lastWebCue = .distantPast; self.webCueCount = 0
                self.speechFailures = 0; self.audioLevel = 0
                self.webPoll?.cancel()
                self.webPoll = Task { @MainActor in
                    while !Task.isCancelled && self.active && self.run == token {
                        if self.mode != "audio" && !self.editing && !self.webPollBusy { self.refreshVideoRect() }
                        try? await Task.sleep(nanoseconds: 400_000_000)
                    }
                }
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
        webPoll?.cancel(); webPoll = nil; webPollBusy = false
        request?.endAudio(); request = nil; speechTask?.cancel(); speechTask = nil
        if recorder.isRecording { recorder.stopCapture { _ in } }
        pending = ""; ocrBusy = false; scanning = false; subtitle = ""; textRegion = nil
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
                        if self.mode == "audio" || (Date().timeIntervalSince(self.lastOCR) > 3 && Date().timeIntervalSince(self.lastWebCue) > 2) {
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
                    if self.mode != "audio", !self.editing, let cue = d["cue"] as? String, !cue.isEmpty {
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
                    } else if self.source == "phụ đề web", Date().timeIntervalSince(self.lastWebCue)>0.8 {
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
    private func scanFrame(_ sample: CMSampleBuffer, token: Int) {
        let now = Date()
        if now.timeIntervalSince(geometryTime) > 0.8 { refreshVideoRect() }
        guard let pixel = CMSampleBufferGetImageBuffer(sample),
              let window = web.window, window.bounds.width > 0, window.bounds.height > 0 else { return }
        let screen = window.bounds
        let fw = CGFloat(CVPixelBufferGetWidth(pixel)), fh = CGFloat(CVPixelBufferGetHeight(pixel))
        guard fh > 0, abs(fw/fh - screen.width/screen.height) < 0.15 else { return }
        let webBox = web.convert(web.bounds, to: window)
        guard webBox.width > 0, webBox.height > 0 else { return }
        if now.timeIntervalSince(lastWebCue) < 0.8 { scanning = false; return }
        guard !editing, !ocrBusy, now >= nextScan else { return }
        // ReplayKit sees our own overlay. Briefly hide it before sampling so OCR
        // reads original pixels, not the Vietnamese translation.
        if !scanning {
            scanning = true; scanStarted = now; return
        }
        guard now.timeIntervalSince(scanStarted) >= 0.10 else { return }
        trackMotion(pixel, webBox: webBox, screen: screen)
        let v = region
        let local = CGRect(x: v.minX*web.bounds.width, y: v.minY*web.bounds.height, width: v.width*web.bounds.width, height: v.height*web.bounds.height)
        let crop = web.convert(local, to: window).intersection(screen)
        guard !crop.isNull, crop.width > 15, crop.height > 12 else { scanning = false; nextScan = now.addingTimeInterval(0.7); return }
        let roi = CGRect(x: (crop.minX-screen.minX)/screen.width,
                         y: 1-(crop.maxY-screen.minY)/screen.height,
                         width: crop.width/screen.width, height: crop.height/screen.height)
        ocrBusy = true; ocrTime = now; frames += 1
        scanning = false; nextScan = now.addingTimeInterval(0.75)
        let selectedRegion = v
        ocrQueue.async { [weak self] in
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.recognitionLanguages = ["zh-Hans", "zh-Hant"]
            req.usesLanguageCorrection = true
            req.regionOfInterest = roi
            req.minimumTextHeight = 0.008
            var line = ""
            var found: CGRect?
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
                let chosen = Array(matches.sorted { $0.1.midY < $1.1.midY }.prefix(2)).sorted { $0.1.midY > $1.1.midY }
                line = chosen.map { $0.0 }.joined(separator: " ")
                if let first = chosen.first { found = chosen.dropFirst().reduce(first.1) { $0.union($1.1) } }
            } catch {}
            Task { @MainActor in
                guard let self, self.run == token, self.active else { return }
                self.ocrBusy = false
                guard !self.editing, self.region.intersects(selectedRegion) && (self.autoRegion || self.region == selectedRegion) else { return }
                if !line.isEmpty, let b = found {
                    let absolute = CGRect(x: b.minX*screen.width+screen.minX, y: (1-b.maxY)*screen.height+screen.minY, width: b.width*screen.width, height: b.height*screen.height)
                    let normalized = CGRect(x: (absolute.minX-webBox.minX)/webBox.width, y: (absolute.minY-webBox.minY)/webBox.height, width: absolute.width/webBox.width, height: absolute.height/webBox.height).intersection(selectedRegion)
                    guard !normalized.isNull, !normalized.isEmpty else { return }
                    guard Date().timeIntervalSince(self.lastWebCue) > 0.8 else { return }
                    self.lastOCR = Date()
                    self.pendingRegion = normalized
                    if line == self.original { self.textRegion = normalized }
                    self.acceptLine(line, from: "chữ trên phim")
                } else if Date().timeIntervalSince(self.lastOCR) > 1.5 && self.source == "chữ trên phim" {
                    self.subtitle = ""; self.textRegion = nil; self.pending = ""; self.lastTranslated = ""; self.original = ""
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
                guard text == pending else { continue }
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

struct ContentView: View {
    @StateObject private var player = Player()
    @Environment(\.scenePhase) private var phase
    @FocusState private var addressFocus: Bool
    var body: some View {
        VStack(spacing: 0) {
            if !player.hideControls {
                VStack(spacing: 8) {
                    HStack {
                        Label("VietSub Live 1.3", systemImage: "captions.bubble.fill").font(.headline)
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
            GeometryReader { geo in
                ZStack(alignment: .bottom) {
                    Browser(web: player.web)
                    if !player.scanning && !player.editing && !player.subtitle.isEmpty {
                        if player.overlayText, let r = player.textRegion {
                            let width = min(geo.size.width*0.96, max(r.width*geo.size.width+14, geo.size.width*0.32))
                            Text(player.subtitle)
                                .font(.system(size: min(23,max(13,r.height*geo.size.height*0.78)),weight: .semibold))
                                .multilineTextAlignment(.center).foregroundStyle(.white)
                                .lineLimit(3).minimumScaleFactor(0.65)
                                .padding(.horizontal,5).padding(.vertical,3)
                                .frame(width: width).frame(minHeight: max(20,r.height*geo.size.height+5))
                                .background(player.maskChinese ? Color.black.opacity(0.98) : Color.black.opacity(0.45),in: RoundedRectangle(cornerRadius: 4))
                                .position(x: min(geo.size.width-width/2,max(width/2,r.midX*geo.size.width)), y: r.midY*geo.size.height)
                                .allowsHitTesting(false)
                        } else {
                            VStack(spacing: 4) {
                                if player.showChinese { Text(player.original).font(.caption).foregroundStyle(.white.opacity(0.85)) }
                                Text(player.subtitle).font(.system(size: 21, weight: .semibold)).foregroundStyle(.white).multilineTextAlignment(.center)
                            }.padding(10).background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 12)).padding(.horizontal, 12).padding(.bottom, 18).allowsHitTesting(false)
                        }
                    }
                    if player.editing || (player.autoRegion && player.active && player.mode != "audio") {
                        RegionFrame(region: player.region, size: geo.size, editing: player.editing, change: player.adjustRegion)
                    }
                    if player.hideControls {
                        VStack { HStack { Spacer(); Button { player.hideControls = false } label: { Image(systemName: "arrow.down.right.and.arrow.up.left").padding(14).background(.black.opacity(0.8), in: Circle()) } }; Spacer() }.padding(8)
                    }
                }.clipped()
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
                    if player.mode != "audio" {
                        HStack {
                            Button { player.enableAuto() } label: { Label("Auto bám", systemImage: "viewfinder") }.tint(player.autoRegion ? .cyan : .gray)
                            Button { player.editRegion() } label: { Label(player.editing ? "Xong" : "Chỉnh khung", systemImage: "crop") }.tint(player.editing ? .green : .blue)
                            Spacer()
                            Toggle("Đè chữ", isOn: $player.overlayText).font(.caption).fixedSize()
                        }.buttonStyle(.bordered)
                    }
                    HStack {
                        Toggle("Micro", isOn: $player.mic).disabled(player.active || player.starting || player.mode == "ocr")
                        Button("Quyền âm thanh") { player.requestPermissions() }.buttonStyle(.bordered)
                        Button { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } } label: { Image(systemName: "gearshape") }
                    }.font(.caption)
                    if player.mode != "audio" {
                        Toggle("Che / làm tối chữ Trung", isOn: $player.maskChinese).font(.caption)
                        if player.active { Text("Web: \(player.webCueCount) câu · OCR: \(player.frames) khung · Âm: \(player.packets) gói").font(.caption2).foregroundStyle(.secondary) }
                    }
                    if !player.audioPermission.isEmpty { Text(player.audioPermission).font(.caption2).foregroundStyle(.secondary) }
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
