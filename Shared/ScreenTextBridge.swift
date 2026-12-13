import Foundation
import Darwin
import CoreFoundation
import CoreGraphics

struct ScreenOCRLine: Codable {
    let text: String
    // Vision coordinates converted to top-left normalized screen coordinates.
    let rect: CGRect
    let confidence: Float
}

struct ScreenTextPacket: Codable {
    let text: String
    let timestamp: TimeInterval
    var frameCount: Int? = nil
    var diagnostic: String? = nil
    var lines: [ScreenOCRLine]? = nil
}

// In-memory UDP messages confined to IPv4 loopback. No App Group or remote server.
enum ScreenTextBridge {
    private static let port: UInt16 = 49271
    private static let lock = NSLock()
    private static var latest: ScreenTextPacket?
    private static var listener: DispatchSourceRead?
    private static let queue = DispatchQueue(label:"vn.vietsublive.loopback")
    private static func address() -> sockaddr_in {
        var value = sockaddr_in()
        value.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        value.sin_family = sa_family_t(AF_INET)
        value.sin_port = port.bigEndian
        value.sin_addr = in_addr(s_addr:inet_addr("127.0.0.1"))
        return value
    }
    static func startReceiver() -> Bool {
        if listener != nil { return true }
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }
        var local = address()
        let result = withUnsafePointer(to:&local) { p in
            p.withMemoryRebound(to:sockaddr.self,capacity:1) {
                Darwin.bind(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { Darwin.close(fd); return false }
        let source = DispatchSource.makeReadSource(fileDescriptor:fd,queue:queue)
        source.setEventHandler {
            var bytes = [UInt8](repeating:0,count:32768)
            while true {
                let count = bytes.withUnsafeMutableBytes { buffer in
                    Darwin.recv(fd,buffer.baseAddress,buffer.count,MSG_DONTWAIT)
                }
                if count <= 0 { break }
                if let packet = try? JSONDecoder().decode(ScreenTextPacket.self,from:Data(bytes.prefix(count))),
                   abs(Date().timeIntervalSince1970-packet.timestamp) < 5 {
                    lock.lock(); latest = packet; lock.unlock()
                }
            }
        }
        source.setCancelHandler { _ = Darwin.close(fd) }
        listener = source
        source.resume()
        return true
    }
    static func stopReceiver() {
        listener?.cancel()
        listener = nil
        lock.lock(); latest = nil; lock.unlock()
    }
    static func write(_ text: String, frames: Int = 0, diagnostic: String = "", lines: [ScreenOCRLine] = []) {
        let packet = ScreenTextPacket(text:String(text.prefix(3500)),timestamp:Date().timeIntervalSince1970,frameCount:frames,diagnostic:diagnostic,lines:Array(lines.prefix(100)))
        guard let data = try? JSONEncoder().encode(packet), data.count < 32768 else { return }
        let fd = Darwin.socket(AF_INET,SOCK_DGRAM,IPPROTO_UDP)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var target = address()
        _ = data.withUnsafeBytes { bytes in
            withUnsafePointer(to:&target) { p in
                p.withMemoryRebound(to:sockaddr.self,capacity:1) {
                    Darwin.sendto(fd,bytes.baseAddress,bytes.count,0,$0,socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
    static func read() -> ScreenTextPacket? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }
}

enum BroadcastSignal {
    static let started = "vn.vietsublive.broadcast.started.v34"
    static let frame = "vn.vietsublive.broadcast.frame.v34"
    static let stopped = "vn.vietsublive.broadcast.stopped.v34"
    final class Observation {
        let handler: () -> Void
        init(_ handler: @escaping () -> Void) { self.handler = handler }
    }
    static func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),CFNotificationName(rawValue:name as CFString),nil,nil,true)
    }
    static func observe(_ name: String, handler: @escaping () -> Void) -> Observation? {
        let observation = Observation(handler)
        let pointer = Unmanaged.passUnretained(observation).toOpaque()
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),pointer,{ _, observer, _, _, _ in
            guard let observer else { return }
            Unmanaged<Observation>.fromOpaque(observer).takeUnretainedValue().handler()
        },name as CFString,nil,.deliverImmediately)
        return observation
    }
    static func cancel(_ token: Observation) {
        CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),Unmanaged.passUnretained(token).toOpaque())
    }
}
