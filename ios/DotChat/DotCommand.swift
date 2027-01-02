import Foundation

enum DotCommand: Sendable {
    case alarm(String, Date)
    case countdown(String, Int)
    case reminder(String, Date, Bool)
    case sms(String, String)
    case shortcut(String)
    case push(Bool)
    case browser
    case invalid(String)

    static func parse(_ text: String, name: String, zone: TimeZone, now: Date = .now) -> DotCommand? {
        var line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, line.count <= 1000, !line.contains(where: \.isNewline),
              !line.contains("?"), !line.contains("？") else { return nil }
        if !name.isEmpty, let prefix = line.range(of: name, options: [.anchored, .caseInsensitive]) {
            line.removeSubrange(prefix)
            line = String(line.drop(while: { " ,，:：、".contains($0) }))
        }
        if let prefix = line.prefixMatch(of: #/(?:麻烦你|请你|请)?\s*(?:帮我|给我|替我)?\s*/#) {
            line.removeSubrange(prefix.range)
        }
        let request = line.replacing(#/[。！!. ]+$/#, with: "")
        guard request.firstMatch(of: #/[吗呢么]$|怎么|如何|能不能|可不可以|是不是|好不好|可否|会不会|什么意思|为什么|别执行|不要执行|取消执行/#) == nil else { return nil }

        if request.wholeMatch(of: #/(?:打开|查看|看看)(?:网站浏览器|浏览器|浏览记录|网页记录|浏览历史|浏览器记录)/#) != nil {
            return .browser
        }
        if let m = request.wholeMatch(of: #/(打开|开启|启用|关闭|停用)(?:消息)?回复(?:推送|通知|推送通知)/#) {
            return .push(m.1 != "关闭" && m.1 != "停用")
        }
        if let m = line.wholeMatch(of: #/给\s*(\+?[0-9][0-9 -]*)\s*发(?:送)?(?:一条)?短信\s*(?:说|内容是|内容为|[：:])\s*(.*)/#) {
            let phone = String(m.1).filter { $0 != " " && $0 != "-" }
            guard (3...15).contains(phone.filter(\.isNumber).count), !m.2.isEmpty else {
                return .invalid("请提供有效的手机号码和短信正文。")
            }
            return .sms(phone, String(m.2))
        }
        if let m = request.wholeMatch(of: #/(?:运行|执行|启动)快捷指令\s*[：:]?\s*(.*)/#) {
            var title = String(m.1)
            for (open, close) in [("「", "」"), ("“", "”"), ("\"", "\""), ("『", "』")] where title.hasPrefix(open) {
                guard title.count >= 2, title.hasSuffix(close) else { return nil }
                title = String(title.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                break
            }
            guard !title.isEmpty, title.count <= 100 else { return .invalid("请提供 1 至 100 个字的快捷指令名称。") }
            guard title.firstMatch(of: #/[「」“”"『』，。]|失败|没反应|不成功|不了|有什么|有风险|^不|^别|^取消/#) == nil else { return nil }
            return .shortcut(title)
        }

        let command = request.replacing(#/^(?:设置|设定|设|定|添加|开始|启动)(?:一个|个)?\s*/#, with: "")
        if let m = command.wholeMatch(of: #/倒计时\s*(.+)/#) ?? command.wholeMatch(of: #/(.+?)\s*的?倒计时/#) {
            guard let seconds = duration(m.1) else { return nil }
            guard (1...86400).contains(seconds) else { return .invalid("倒计时请设在 1 秒至 24 小时之间。") }
            return .countdown("倒计时", seconds)
        }

        guard let m = command.wholeMatch(of: #/(.+?)\s*[,，]?\s*(叫我起床|叫醒我|的?闹钟|提醒我.*)/#) else { return nil }
        let when = String(m.1).filter { !$0.isWhitespace }
        let reminder = m.2.hasPrefix("提醒我")
        let daily = when.hasPrefix("每天") || when.hasPrefix("每日")
        let date: Date
        if when.hasSuffix("后"), let seconds = duration(when.dropLast()) {
            guard (1...604800).contains(seconds) else { return .invalid("请指定 1 秒至 7 天内的时间。") }
            date = now.addingTimeInterval(TimeInterval(seconds))
        } else {
            guard let clock = when.wholeMatch(of: #/(每天|每日|今天|明天|后天|今|明)?(凌晨|早上|上午|中午|下午|晚上|早|晚)?([0-9零〇一二两三四五六七八九十]+)([点时](?:半|[0-9零〇一二两三四五六七八九十]+分?)?|[:：][0-9]{2})/#) else { return nil }
            let day = String(clock.1 ?? "")
            let period = String(clock.2 ?? "")
            let minutes = String(clock.4.dropFirst()).replacing("分", with: "")
            guard var hour = number(clock.3), (0...23).contains(hour),
                  let minute = minutes.isEmpty ? 0 : minutes == "半" ? 30 : number(minutes),
                  (0...59).contains(minute) else {
                return .invalid("请检查时间，例如明天早上七点半或 19:30。")
            }
            switch period {
            case "下午", "晚上", "晚":
                guard (1...11).contains(hour) else { return .invalid("请用 24 小时制指定时间。") }
                hour += 12
            case "中午":
                guard [11, 12, 1, 2].contains(hour) else { return .invalid("请用 24 小时制指定时间。") }
                if hour < 11 { hour += 12 }
            case "凌晨":
                if hour == 12 { hour = 0 }
                guard hour <= 6 else { return .invalid("请用 24 小时制指定时间。") }
            case "早", "早上", "上午":
                guard hour < 12 else { return .invalid("请用 24 小时制指定时间。") }
            default: break
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let offset = day == "后天" ? 2 : day.hasPrefix("明") ? 1 : 0
            guard let target = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now)),
                  let first = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: target, matchingPolicy: .strict),
                  calendar.isDate(first, inSameDayAs: target) else { return .invalid("该时区当天没有这个时间，请换个时间。") }
            if first > now {
                date = first
            } else {
                guard day.isEmpty || daily,
                      let next = calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute, second: 0),
                                                   matchingPolicy: .strict) else { return .invalid("请选择将来的时间。") }
                date = next
            }
        }
        if reminder {
            let body = String(m.2.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            guard (1...200).contains(body.count) else { return .invalid("请提供 1 至 200 个字的提醒内容。") }
            return .reminder(body, date, daily)
        }
        guard !daily else { return .invalid("闹钟只支持单次。每天重复请说“每天早上七点提醒我起床”。") }
        return .alarm(m.2.hasSuffix("闹钟") ? "闹钟" : "起床", date)
    }

    private static func duration(_ value: Substring) -> Int? {
        guard let m = value.wholeMatch(of: #/([0-9零〇一二两三四五六七八九十]+|半)\s*(小时|分钟|分|秒钟|秒)/#) else { return nil }
        let scale = m.2 == "小时" ? 3600 : m.2.hasPrefix("分") ? 60 : 1
        if m.1 == "半" { return scale / 2 }
        return number(m.1).map { $0 * scale }
    }

    private static func number(_ value: some StringProtocol) -> Int? {
        guard (1...6).contains(value.count) else { return nil }
        if let n = Int(value) { return n }
        let digits = value.map { $0 == "两" ? 2 : $0.wholeNumberValue ?? -1 }
        if let i = value.firstIndex(of: "十") {
            let tens = value[..<i]
            let ones = value[value.index(after: i)...]
            let high = tens.isEmpty ? 1 : digits[0]
            let low = ones.isEmpty ? 0 : digits[digits.count - 1]
            guard tens.count <= 1, ones.count <= 1, (1...9).contains(high), (0...9).contains(low) else { return nil }
            return high * 10 + low
        }
        guard digits.allSatisfy({ (0...9).contains($0) }) else { return nil }
        return digits.reduce(0) { $0 * 10 + $1 }
    }
}
