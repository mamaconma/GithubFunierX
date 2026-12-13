import Foundation

struct ScreenTextPacket: Codable {
    let text: String
    let timestamp: TimeInterval
}
enum ScreenTextBridge {
    static let group = "group.vn.vietsublive.player"
    static var url: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?.appendingPathComponent("screen-text.json")
    }
    static func write(_ text: String) {
        guard let url, let data = try? JSONEncoder().encode(ScreenTextPacket(text:text,timestamp:Date().timeIntervalSince1970)) else { return }
        try? data.write(to:url,options:.atomic)
    }
    static func read() -> ScreenTextPacket? {
        guard let url, let data = try? Data(contentsOf:url) else { return nil }
        return try? JSONDecoder().decode(ScreenTextPacket.self,from:data)
    }
}
