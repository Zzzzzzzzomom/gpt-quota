import AppKit
import Foundation

struct Tokens: Decodable {
    var input_tokens: Int64 = 0
    var output_tokens: Int64 = 0
    var total_tokens: Int64 = 0

    mutating func add(_ usage: Tokens) {
        input_tokens += usage.input_tokens
        output_tokens += usage.output_tokens
    }
}

struct Quota: Decodable {
    struct Window: Decodable {
        let used_percent: Double?
        let window_minutes: Int?
        let resets_at: Double?
    }
    let limit_id: String?
    let primary: Window?
    let secondary: Window?
}

struct Event: Decodable {
    struct Payload: Decodable {
        struct Usage: Decodable {
            let last_token_usage: Tokens?
            let total_token_usage: Tokens?
        }
        let type: String
        let info: Usage?
        let rate_limits: Quota?
    }
    let type: String
    let timestamp: String
    let payload: Payload
}

struct Snapshot {
    var today = Tokens()
    var month = Tokens()
    var quota: Quota?
    var recordedAt = Date.distantPast

    static func read(now: Date = Date()) -> Snapshot {
        let configured = ProcessInfo.processInfo.environment["CODEX_HOME"]
        let home = configured.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        let root = home.appendingPathComponent("sessions")
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let month = calendar.dateInterval(of: .month, for: now)!.start
        let files = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.contentModificationDate, .isRegularFileKey]
        )
        let logs = (files?.allObjects as? [URL] ?? []).compactMap { url -> (URL, Date)? in
            guard url.pathExtension == "jsonl",
                  let values = try? url.resourceValues(forKeys: [.contentModificationDate, .isRegularFileKey]),
                  values.isRegularFile == true, let modified = values.contentModificationDate else { return nil }
            return (url, modified)
        }.sorted { $0.1 > $1.1 }

        let decoder = JSONDecoder()
        let timestamps = ISO8601DateFormatter()
        timestamps.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeSeconds = ISO8601DateFormatter()
        var snapshot = Snapshot()
        for (url, modified) in logs {
            if modified < month && snapshot.quota != nil { break }
            guard let log = try? String(contentsOf: url, encoding: .utf8) else { continue }
            var previous: Int64?
            for line in log.split(separator: "\n") where line.contains("\"token_count\"") {
                guard let event = try? decoder.decode(Event.self, from: Data(line.utf8)),
                      event.type == "event_msg", event.payload.type == "token_count",
                      let date = timestamps.date(from: event.timestamp) ?? wholeSeconds.date(from: event.timestamp),
                      date <= now else { continue }
                if let limit = event.payload.rate_limits, limit.limit_id == "codex", date > snapshot.recordedAt {
                    snapshot.quota = limit
                    snapshot.recordedAt = date
                }
                guard let last = event.payload.info?.last_token_usage,
                      let total = event.payload.info?.total_token_usage?.total_tokens,
                      total != previous else { continue }
                previous = total
                if date >= month { snapshot.month.add(last) }
                if date >= today { snapshot.today.add(last) }
            }
        }
        return snapshot
    }
}

final class MenuBar: NSObject, NSApplicationDelegate {
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var timer: Timer?
    private var refreshing = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        status.button?.title = "Codex Quota"
        status.button?.toolTip = "Codex Quota · Codex 用量"
        status.menu = menu
        show(nil)
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
    }

    private func show(_ data: Snapshot?) {
        menu.removeAllItems()
        func line(_ text: String) {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        func number(_ value: Int64) -> String {
            NumberFormatter.localizedString(from: NSNumber(value: value), number: .decimal)
        }
        if let data = data {
            for (title, usage) in [("今日", data.today), ("本月累计", data.month)] {
                line("\(title)  \(number(usage.input_tokens + usage.output_tokens)) token")
                line("输入 \(number(usage.input_tokens))  ·  输出 \(number(usage.output_tokens))")
            }
            menu.addItem(.separator())
            line("Codex 剩余额度")
            let windows = [data.quota?.primary, data.quota?.secondary].compactMap { $0 }
            if windows.isEmpty { line("暂无本机额度记录") }
            for window in windows {
                guard let minutes = window.window_minutes, let used = window.used_percent,
                      let reset = window.resets_at else { continue }
                let time = Date(timeIntervalSince1970: reset)
                let period = minutes % 60 == 0 ? "\(minutes / 60) 小时" : "\(minutes) 分钟"
                if time <= Date() {
                    line("\(period)  ·  待更新")
                } else {
                    let percent = Int(max(0, min(100, (100 - used).rounded())))
                    line("\(period)  ·  剩 \(percent)%  ·  \(DateFormatter.localizedString(from: time, dateStyle: .short, timeStyle: .short)) 重置")
                }
            }
        } else {
            line("正在读取本机 Codex 记录…")
        }
        menu.addItem(.separator())
        let refreshItem = menu.addItem(withTitle: "立即刷新", action: #selector(refresh), keyEquivalent: "r")
        refreshItem.target = self
        let releases = menu.addItem(withTitle: "查看 GitHub 版本", action: #selector(openReleases), keyEquivalent: "")
        releases.target = self
        let quit = menu.addItem(withTitle: "退出 Codex Quota", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApplication.shared
    }

    @objc private func refresh() {
        guard !refreshing else { return }
        refreshing = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let data = Snapshot.read()
            DispatchQueue.main.async { [weak self] in
                self?.show(data)
                self?.refreshing = false
            }
        }
    }

    @objc private func openReleases() {
        NSWorkspace.shared.open(URL(string: "https://github.com/Zzzzzzzzomom/gpt-quota/releases")!)
    }
}

if CommandLine.arguments.contains("--check") {
    let data = Snapshot.read()
    print("Today: \(data.today.input_tokens) input, \(data.today.output_tokens) output")
    print("Month: \(data.month.input_tokens) input, \(data.month.output_tokens) output")
} else {
    let app = NSApplication.shared
    let delegate = MenuBar()
    app.setActivationPolicy(.accessory)
    app.delegate = delegate
    app.run()
}
