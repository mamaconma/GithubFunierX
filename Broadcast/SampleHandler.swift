import ReplayKit
import Vision
import ImageIO
import CoreMedia
import Foundation

final class SampleHandler: RPBroadcastSampleHandler {
    private var lastScan = Date.distantPast
    private var lastSignal = Date.distantPast
    private var frameCount = 0
    private var lastText = ""
    private var lastLines: [ScreenOCRLine] = []
    private var rotationPass = 0
    override func broadcastStarted(withSetupInfo setupInfo: [String : NSObject]?) {
        frameCount = 0
        lastText = ""
        lastLines = []
        lastScan = .distantPast
        BroadcastSignal.post(BroadcastSignal.started)
        ScreenTextBridge.write("",frames:0,diagnostic:"Extension đã khởi động")
    }
    override func broadcastPaused() { ScreenTextBridge.write("",frames:frameCount,diagnostic:"Đang tạm dừng ghi màn hình") }
    override func broadcastResumed() { lastScan = .distantPast }
    override func broadcastFinished() {
        BroadcastSignal.post(BroadcastSignal.stopped)
        ScreenTextBridge.write("",frames:frameCount,diagnostic:"Đã dừng ghi màn hình")
    }
    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        frameCount += 1
        let now = Date()
        if now.timeIntervalSince(lastSignal) >= 0.65 {
            lastSignal = now
            BroadcastSignal.post(BroadcastSignal.frame)
            ScreenTextBridge.write(lastText,frames:frameCount,diagnostic:"ReplayKit đang nhận ảnh",lines:lastLines)
        }
        guard now.timeIntervalSince(lastScan) >= 0.75,
              let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastScan = now
        autoreleasepool {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.minimumTextHeight = 0.006
            do {
                let supported = try request.supportedRecognitionLanguages()
                let chinese = ["zh-Hans","zh-Hant"].filter { supported.contains($0) }
                guard !chinese.isEmpty else {
                    ScreenTextBridge.write(lastText,frames:frameCount,diagnostic:"Vision không hỗ trợ chữ Trung ở cấu hình hiện tại",lines:lastLines)
                    return
                }
                let selected = chinese[rotationPass % chinese.count]
                request.recognitionLanguages = [selected]
                let raw = CMGetAttachment(sampleBuffer,key:RPVideoSampleOrientationKey as CFString,attachmentModeOut:nil) as? NSNumber
                let orientation = CGImagePropertyOrientation(rawValue:raw?.uint32Value ?? 1) ?? .up
                try VNImageRequestHandler(cvPixelBuffer:pixel,orientation:orientation,options:[:]).perform([request])
                lastLines = (request.results ?? []).compactMap { observation -> ScreenOCRLine? in
                    guard let candidate = observation.topCandidates(1).first,
                          candidate.string.unicodeScalars.contains(where:{ (0x3400...0x9FFF).contains(Int($0.value)) }) else { return nil }
                    let b = observation.boundingBox
                    let rect = CGRect(x:b.minX,y:1-b.maxY,width:b.width,height:b.height)
                    return ScreenOCRLine(text:candidate.string,rect:rect,confidence:candidate.confidence)
                }
                lastText = lastLines.map(\.text).joined(separator:"\n")
                if lastText.isEmpty { rotationPass += 1 }
                ScreenTextBridge.write(lastText,frames:frameCount,diagnostic:lastText.isEmpty ? "Có ảnh, chưa tìm thấy chữ Trung" : "OCR tiếng Trung thành công",lines:lastLines)
            } catch {
                ScreenTextBridge.write(lastText,frames:frameCount,diagnostic:"Lỗi Vision: \(error.localizedDescription)",lines:lastLines)
            }
        }
    }
}
