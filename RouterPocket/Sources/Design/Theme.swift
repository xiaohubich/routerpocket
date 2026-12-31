import SwiftUI

enum Theme {
    static let bg = Color(red: 0.047, green: 0.067, blue: 0.098)            // 深空底 #0C1119
    static let card = Color(red: 0.106, green: 0.137, blue: 0.188)         // 卡片 #1B2330
    static let cardStroke = Color.white.opacity(0.06)
    static let accent = Color(red: 0.298, green: 0.851, blue: 0.651)       // 青绿 #4CD9A6
    static let blue = Color(red: 0.361, green: 0.659, blue: 1.0)           // #5CA8FF
    static let amber = Color(red: 1.0, green: 0.722, blue: 0.302)          // #FFB84D
    static let red = Color(red: 1.0, green: 0.42, blue: 0.42)              // #FF6B6B
    static let textPrimary = Color.white
    static let textSecondary = Color.white.opacity(0.62)
    static let textTertiary = Color.white.opacity(0.38)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255.0,
                  green: Double((hex >> 8) & 0xFF) / 255.0,
                  blue: Double(hex & 0xFF) / 255.0,
                  opacity: 1.0)
    }
}

enum Fmt {
    static func uptime(_ t: TimeInterval) -> String {
        let s = Int(max(0, t))
        let d = s / 86400
        let h = (s % 86400) / 3600
        let m = (s % 3600) / 60
        if d > 0 { return "\(d)天 \(h)小时" }
        if h > 0 { return "\(h)小时 \(m)分" }
        return "\(m)分 \(s % 60)秒"
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        let v = max(0, bytesPerSecond)
        if v < 1024 { return String(format: "%.0f B/s", v) }
        if v < 1024 * 1024 { return String(format: "%.1f KB/s", v / 1024) }
        if v < 1024 * 1024 * 1024 { return String(format: "%.2f MB/s", v / 1024 / 1024) }
        return String(format: "%.2f GB/s", v / 1024 / 1024 / 1024)
    }

    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
    }

    static func percent(_ v: Double) -> String {
        String(format: "%.0f%%", v * 100)
    }

    static func clock(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }
}
