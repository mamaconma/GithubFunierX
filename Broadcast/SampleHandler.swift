import ReplayKit
import Vision
import ImageIO
import CoreMedia
import Foundation

final class SampleHandler: RPBroadcastSampleHandler {
    private var lastScan = Date.distantPast
    private var rotationPass = 0
    override func broadcastStarted(withSetupInfo setupInfo: [String : NSObject]?) {
        guard ScreenTextBridge.url != nil else {
            finishBroadcastWithError(NSError(domain:"VietSubLive",code:1,userInfo:[NSLocalizedDescriptionKey:"App Group chưa được cấp khi ký IPA."]))
            return
        }
        ScreenTextBridge.write("")
    }
    override func broadcastPaused() { ScreenTextBridge.write("") }
    override func broadcastResumed() { lastScan = .distantPast }
    override func broadcastFinished() { ScreenTextBridge.write("") }
    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video, Date().timeIntervalSince(lastScan) >= 0.45,
              let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastScan = Date()
        autoreleasepool {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
            request.recognitionLanguages = ["zh-Hans","zh-Hant"]
            request.usesLanguageCorrection = false
            request.minimumTextHeight = 0.006
            let raw = CMGetAttachment(sampleBuffer,key:RPVideoSampleOrientationKey as CFString,attachmentModeOut:nil) as? NSNumber
            let orientation = CGImagePropertyOrientation(rawValue:raw?.uint32Value ?? 1) ?? .up
            let alternatives: [CGImagePropertyOrientation] = [.left,.right,.down]
            func scan(_ direction: CGImagePropertyOrientation) -> [String] {
                do { try VNImageRequestHandler(cvPixelBuffer:pixel,orientation:direction,options:[:]).perform([request]) }
                catch { return [] }
                return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                    .filter { value in value.unicodeScalars.contains { (0x3400...0x9FFF).contains(Int($0.value)) } }
            }
            var lines = scan(orientation)
            if lines.isEmpty {
                lines = scan(alternatives[rotationPass % alternatives.count])
                rotationPass += 1
            }
            ScreenTextBridge.write(lines.joined(separator:"\n"))
        }
    }
}
