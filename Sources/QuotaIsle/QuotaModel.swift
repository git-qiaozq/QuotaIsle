import Foundation

// 单条指标：要么是百分比型(used_pct)，要么是文本型(text)
struct QuotaMetric: Decodable {
    let label: String
    let usedPct: Double?
    let resetAt: Double?
    let reset: String?
    let text: String?

    enum CodingKeys: String, CodingKey {
        case label
        case usedPct = "used_pct"
        case resetAt = "reset_at"
        case reset
        case text
    }
}

// DeepSeek 余额(按量付费):账户余额 + 本机自然月消费统计
struct BalanceInfo: Decodable {
    let currency: String
    let total: String
    let granted: String
    let toppedUp: String
    let isAvailable: Bool
    let month: String?
    let monthSpent: Double?
    let trackedDays: Int?
    let monthComplete: Bool?

    enum CodingKeys: String, CodingKey {
        case currency
        case total
        case granted
        case toppedUp = "topped_up"
        case isAvailable = "is_available"
        case month
        case monthSpent = "month_spent"
        case trackedDays = "tracked_days"
        case monthComplete = "month_complete"
    }
}

struct QuotaService: Decodable, Identifiable {
    let id: String
    let name: String
    let plan: String
    let status: String      // "ok" | "error"
    let detail: String
    let metrics: [QuotaMetric]
    let url: String
    let sampledAt: Double?
    let balance: BalanceInfo?   // 仅余额型服务(DeepSeek)有值,其余为 nil

    var isOK: Bool { status == "ok" }
}

// 调 Python probe 脚本，拿统一 JSON
enum QuotaFetcher {
    static var probePath: String {
        if let url = Bundle.main.url(forResource: "quota_probe", withExtension: "py") {
            return url.path
        }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("probe/quota_probe.py").path
    }

    static func fetch(force: Bool, completion: @escaping @MainActor ([QuotaService]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = runProbe(force: force)
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func runProbe(force: Bool) -> [QuotaService] {
        let proc = makeProcess(args: [probePath])
        // force 刷新时注入环境变量,probe 据此跳过 Claude 缓存(层1降频的"按需"部分)
        if force {
            var env = proc.environment ?? [:]
            env["NOTCHQUOTA_FORCE"] = "1"
            proc.environment = env
        }
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return [] }
            let decoded = try JSONDecoder().decode([QuotaService].self, from: data)
            return decoded
        } catch {
            return []
        }
    }

    // 复用:带补全 PATH 的 Python 进程
    private static func makeProcess(args: [String]) -> Process {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3"] + args
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var env = ProcessInfo.processInfo.environment
        let extraPaths = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        let existing = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = (extraPaths.joined(separator: ":") + ":" + existing)
        if env["SSL_CERT_FILE"] == nil && FileManager.default.fileExists(atPath: "/etc/ssl/cert.pem") {
            env["SSL_CERT_FILE"] = "/etc/ssl/cert.pem"
        }
        proc.environment = env
        return proc
    }
}
