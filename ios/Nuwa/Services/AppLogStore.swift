import Foundation
import UIKit

enum AppLogLevel: String, Codable {
    case error
    case warn
    case info
}

struct AppLogEntry: Identifiable, Codable, Equatable {
    let uid: UUID
    var id: UUID { uid }
    let ts: String
    let level: AppLogLevel
    let source: String
    let message: String
    let detail: String?

    enum CodingKeys: String, CodingKey {
        case uid, ts, level, source, message, detail
    }

    init(uid: UUID = UUID(), ts: String, level: AppLogLevel, source: String, message: String, detail: String?) {
        self.uid = uid
        self.ts = ts
        self.level = level
        self.source = source
        self.message = message
        self.detail = detail
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.uid = (try? container.decodeIfPresent(UUID.self, forKey: .uid)) ?? UUID()
        self.ts = try container.decode(String.self, forKey: .ts)
        self.level = try container.decode(AppLogLevel.self, forKey: .level)
        self.source = try container.decode(String.self, forKey: .source)
        self.message = try container.decode(String.self, forKey: .message)
        self.detail = try container.decodeIfPresent(String.self, forKey: .detail)
    }
}

struct AppDeviceInfo: Codable {
    let appVersion: String
    let platform: String
    let userAgent: String
    let language: String
    let screen: String
    let viewport: String
    let online: Bool
    let timezone: String
    let apiProtocol: String
    let authMode: String
}

struct IssueReportResult: Decodable {
    let code: String
    let createdAt: String?
}

@MainActor
final class AppLogStore: ObservableObject {
    static let shared = AppLogStore()

    static let issueTypeOptions: [String] = [
        "页面白屏或闪退",
        "对话报错 / 无法回复",
        "语音或朗读异常",
        "一键导入记录失败",
        "文件 / 图片上传失败",
        "界面显示或排版异常",
        "其他问题",
    ]

    private let storageKey = "nuwa:error-logs-v1"
    private let maxLogs = 150
    private let reportAPIURL = URL(string: "https://dl.rankchord.com/api/reports")!
    private static let isoFormatter = ISO8601DateFormatter()
    private static let sanitizeRules: [(NSRegularExpression, String)] = [
        ("sk-[a-zA-Z0-9_-]{8,}", "sk-***"),
        ("chd_[a-zA-Z0-9_-]{8,}", "chd_***"),
        ("(?i)Bearer\\s+[a-zA-Z0-9._-]{8,}", "Bearer ***"),
        ("(?i)(x-api-key|x-dsh-auth-token|apiKey|dshToken)\\s*[:=]\\s*[\"']?[^\\s\"',}]+", "$1: ***"),
    ].compactMap { pattern, replacement in
        (try? NSRegularExpression(pattern: pattern)).map { ($0, replacement) }
    }

    @Published private(set) var logs: [AppLogEntry] = []
    private var pendingSaveTask: Task<Void, Never>?

    private init() {
        load()
    }

    func record(_ level: AppLogLevel, source: String, message: String, detail: String? = nil) {
        let entry = AppLogEntry(
            ts: Self.isoFormatter.string(from: Date()),
            level: level,
            source: Self.sanitize(source, maxLen: 80),
            message: Self.sanitize(message, maxLen: 800),
            detail: detail.map { Self.sanitize($0, maxLen: 2500) }
        )
        logs.append(entry)
        if logs.count > maxLogs {
            logs = Array(logs.suffix(maxLogs))
        }
        save()
    }

    func clear() {
        logs = []
        UserDefaults.standard.removeObject(forKey: storageKey)
    }

    func collectDeviceInfo(settings: SettingsStore) -> AppDeviceInfo {
        let activeScreen: UIScreen? = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?.screen
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.screen
        let bounds = activeScreen?.bounds ?? CGRect(x: 0, y: 0, width: 390, height: 844)
        let scale = activeScreen?.scale ?? 3.0
        let screenStr = "\(Int(bounds.width))x\(Int(bounds.height))@\(String(format: "%.2f", scale))"
        let device = UIDevice.current
        let ua = "Nuwa-iOS/\(AppUpdateService.currentVersion) (\(device.model); iOS \(device.systemVersion))"
        return AppDeviceInfo(
            appVersion: AppUpdateService.currentVersion,
            platform: "ios",
            userAgent: ua,
            language: settings.locale.rawValue,
            screen: screenStr,
            viewport: "\(Int(bounds.width))x\(Int(bounds.height))",
            online: true,
            timezone: TimeZone.current.identifier,
            apiProtocol: settings.effectiveProtocol.rawValue,
            authMode: settings.authMode.rawValue
        )
    }

    func submitReport(
        issueType: String,
        description: String,
        contact: String,
        includeLogs: Bool,
        settings: SettingsStore
    ) async throws -> IssueReportResult {
        struct Payload: Encodable {
            let issueType: String
            let description: String
            let contact: String?
            let deviceInfo: AppDeviceInfo?
            let logs: [AppLogEntry]
        }

        let trimmedContact = contact.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = Payload(
            issueType: issueType.trimmingCharacters(in: .whitespacesAndNewlines),
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            contact: trimmedContact.isEmpty ? nil : trimmedContact,
            deviceInfo: includeLogs ? collectDeviceInfo(settings: settings) : nil,
            logs: includeLogs ? logs : []
        )

        var request = URLRequest(url: reportAPIURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "AppLogStore", code: -1, userInfo: [NSLocalizedDescriptionKey: "上报失败：无效响应"])
        }
        if !(200...299).contains(http.statusCode) {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw NSError(
                domain: "AppLogStore",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: msg ?? "上报失败（HTTP \(http.statusCode)）"]
            )
        }
        let decoded = try JSONDecoder().decode(IssueReportResult.self, from: data)
        return decoded
    }

    static func sanitize(_ input: String, maxLen: Int) -> String {
        // Pre-cap input before running regexes so giant stack traces / HTML bodies never freeze `@MainActor`.
        let preCap = max(maxLen + 256, maxLen * 2)
        var result = input.count > preCap ? String(input.prefix(preCap)) : input
        for (regex, replacement) in sanitizeRules {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: replacement)
        }
        if result.count > maxLen {
            return String(result.prefix(maxLen)) + "…"
        }
        return result
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([AppLogEntry].self, from: data)
        else { return }
        logs = Array(decoded.suffix(maxLogs))
    }

    private func save() {
        pendingSaveTask?.cancel()
        let snapshot = Array(logs.suffix(maxLogs))
        let key = storageKey
        pendingSaveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }
}
