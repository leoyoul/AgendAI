import Foundation
import Darwin

public enum DingTalkTaskSource: String, Codable, CaseIterable, Sendable, Identifiable {
    case todo
    case approval
    case yida

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .todo: "钉钉待办"
        case .approval: "审批待办"
        case .yida: "宜搭"
        }
    }
}

public struct DingTalkConfiguration: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var executablePath: String
    public var profile: String?
    public var allowedSources: Set<DingTalkTaskSource>

    public init(enabled: Bool = false, executablePath: String = DingTalkCLIClient.defaultExecutablePath(), profile: String? = nil, allowedSources: Set<DingTalkTaskSource> = []) {
        self.enabled = enabled
        self.executablePath = executablePath
        self.profile = profile
        self.allowedSources = allowedSources
    }
}

public struct DingTalkProfileSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

public struct DingTalkAuthSummary: Codable, Sendable, Equatable {
    public let authenticated: Bool
    public let message: String

    public init(authenticated: Bool, message: String) {
        self.authenticated = authenticated
        self.message = message
    }
}

public struct DingTalkCapabilities: Codable, Sendable, Equatable {
    public let supportedSources: Set<DingTalkTaskSource>
    public let messages: [DingTalkTaskSource: String]

    public init(supportedSources: Set<DingTalkTaskSource>, messages: [DingTalkTaskSource: String] = [:]) {
        self.supportedSources = supportedSources
        self.messages = messages
    }
}

public struct DingTalkTaskSnapshot: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let source: DingTalkTaskSource
    public let title: String
    public let detail: String?
    public let deadline: Date?
    public let status: String?
    public let url: URL?
    public let profile: String?
    public let businessIdentity: String?

    public init(id: String, source: DingTalkTaskSource, title: String, detail: String? = nil, deadline: Date? = nil, status: String? = nil, url: URL? = nil, profile: String? = nil, businessIdentity: String? = nil) {
        self.id = id
        self.source = source
        self.title = title
        self.detail = detail
        self.deadline = deadline
        self.status = status
        self.url = url
        self.profile = profile
        self.businessIdentity = businessIdentity
    }

    public var isCompleted: Bool {
        guard let status else { return false }
        let normalized = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["true", "1", "done", "completed", "complete", "finished", "approved", "已完成", "完成", "已结束", "结束", "通过"].contains(normalized)
    }
}

public struct DingTalkSourceSyncResult: Codable, Sendable, Equatable {
    public let source: DingTalkTaskSource
    public let items: [DingTalkTaskSnapshot]
    public let error: String?
    public let diagnostic: String?
    public let unsupported: Bool
    public let syncedAt: Date

    public init(source: DingTalkTaskSource, items: [DingTalkTaskSnapshot], error: String? = nil, diagnostic: String? = nil, unsupported: Bool = false, syncedAt: Date = Date()) {
        self.source = source
        self.items = items
        self.error = error
        self.diagnostic = diagnostic
        self.unsupported = unsupported
        self.syncedAt = syncedAt
    }
}

public enum DingTalkCLIError: Error, LocalizedError, Sendable, Equatable {
    case executableNotFound
    case timedOut
    case cancelled
    case outputLimitExceeded
    case processFailed(Int32, String)
    case invalidJSON
    case invalidResponse(String)
    case paginationLimitExceeded
    case unsupportedSource(DingTalkTaskSource, String)
    case invalidProfile

    public var isUnsupportedSource: Bool {
        if case .unsupportedSource = self { return true }
        return false
    }

    /// Sanitized details suitable for an expandable diagnostic view.
    public var diagnostic: String? {
        switch self {
        case .processFailed(_, let message), .invalidResponse(let message):
            let value = DingTalkCLIClient.sanitizedDiagnostic(message)
            return value.isEmpty ? nil : value
        default:
            return errorDescription
        }
    }

    public var errorDescription: String? {
        switch self {
        case .executableNotFound: "找不到 dws 命令，请检查可执行文件路径。"
        case .timedOut: "钉钉 CLI 执行超时。"
        case .cancelled: "钉钉 CLI 操作已取消。"
        case .outputLimitExceeded: "钉钉 CLI 输出超过限制。"
        case .processFailed(let code, let message):
            Self.serviceErrorSummary(in: message) ?? "钉钉 CLI 执行失败（退出码 \(code)）。"
        case .invalidJSON: "钉钉 CLI 返回的数据不是有效 JSON。"
        case .invalidResponse(let message):
            if message.hasPrefix("钉钉服务返回错误（"), let end = message.firstIndex(of: "。") {
                String(message[...end])
            } else {
                message
            }
        case .paginationLimitExceeded: "钉钉 CLI 分页达到安全上限，结果可能不完整。"
        case .unsupportedSource(_, let message): message
        case .invalidProfile: "Profile 必须是明确的 corpId:userId。"
        }
    }

    private static func serviceErrorSummary(in text: String) -> String? {
        // MCP errors may embed a second JSON document in error.message.
        let unescaped = text.replacingOccurrences(of: "\\\"", with: "\"")
        if let range = unescaped.range(of: #""errorCode"\s*:\s*([0-9]+)"#, options: .regularExpression) {
            let fragment = unescaped[range]
            let digits = fragment.split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
            if let digits, let code = Int(digits), code != 0 {
                return "钉钉服务返回错误（\(code)）。"
            }
        }
        guard let data = text.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        func find(_ value: Any) -> (Int, String?)? {
            if let array = value as? [Any] {
                for item in array { if let found = find(item) { return found } }
                return nil
            }
            guard let object = value as? [String: Any] else { return nil }
            let code = (object["errcode"] as? NSNumber)?.intValue ?? (object["code"] as? NSNumber)?.intValue
            let message = (object["errmsg"] as? String) ?? (object["message"] as? String) ?? (object["error"] as? String)
            if let code, code != 0 { return (code, message) }
            for key in ["error", "data", "result"] {
                if let nested = object[key], let found = find(nested) { return found }
            }
            return nil
        }
        guard let (code, _) = find(value) else { return nil }
        return "钉钉服务返回错误（\(code)）。"
    }
}

/// Runs the official `dws` CLI without a shell. Commands and pagination flags are
/// discovered from the CLI's own help output before source reads are enabled.
public struct DingTalkCLIClient: Sendable {
    private struct ListCommand {
        let base: [String]
        let pageFlag: String
        let sizeFlag: String
    }
    public typealias ProcessRunner = @Sendable (_ arguments: [String], _ timeout: Duration, _ outputLimit: Int) async throws -> String

    public let executablePath: String
    private let timeout: Duration
    private let outputLimit: Int
    private let processRunner: ProcessRunner

    public static func defaultExecutablePath() -> String {
        let local = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/dws").path
        return [local, "/opt/homebrew/bin/dws", "/usr/local/bin/dws"]
            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "dws"
    }

    public init(executablePath: String, timeout: Duration = .seconds(30), outputLimit: Int = 1_000_000, processRunner: ProcessRunner? = nil) {
        self.executablePath = executablePath
        self.timeout = timeout
        self.outputLimit = max(4096, outputLimit)
        self.processRunner = processRunner ?? { args, timeout, limit in
            try await Self.runProcess(executablePath: executablePath, arguments: args, timeout: timeout, outputLimit: limit)
        }
    }

    public func profiles() async throws -> [DingTalkProfileSummary] {
        let value = try await json(["profile", "list", "--format", "json"])
        let profiles = Self.firstArray(in: value, keys: ["profiles", "items", "data", "list", "values"]) ?? []
        return profiles.compactMap { item in
            let selected = Self.string(item, keys: ["profile", "selector", "id", "profileId", "corpUserId"])
            let composed = [Self.string(item, keys: ["corpId", "corp_id"]), Self.string(item, keys: ["userId", "user_id"])].compactMap { $0 }.joined(separator: ":")
            guard let id = (selected.flatMap { Self.isStableProfile($0) ? $0 : nil } ?? (Self.isStableProfile(composed) ? composed : nil)) else { return nil }
            let corp = Self.string(item, keys: ["corpName", "organizationName", "orgName", "corp_name"])
            let user = Self.string(item, keys: ["userName", "name", "displayName", "user_name"])
            return DingTalkProfileSummary(id: id, displayName: [corp, user].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ").ifEmpty(id))
        }
    }

    /// Starts the official local-browser authorization flow; credentials remain
    /// in the CLI's own credential store and are never returned to the app.
    public func login() async throws {
        _ = try await run(["auth", "login"])
    }

    public func check(profile: String? = nil) async throws -> DingTalkAuthSummary {
        try Self.validate(profile: profile)
        let value = try await json(Self.prefix(profile: profile) + ["auth", "status", "--format", "json"])
        guard let authenticated = Self.bool(value, keys: ["authenticated"]) else {
            return DingTalkAuthSummary(authenticated: false, message: "CLI 未返回 authenticated 状态字段。")
        }
        let message = Self.string(value, keys: ["message", "error", "status"]) ?? (authenticated ? "已连接" : "未登录")
        return DingTalkAuthSummary(authenticated: authenticated, message: Self.sanitize(message))
    }

    public func capabilities(profile: String? = nil) async -> DingTalkCapabilities {
        var supported = Set<DingTalkTaskSource>()
        var messages: [DingTalkTaskSource: String] = [:]
        for source in DingTalkTaskSource.allCases {
            do {
                _ = try await helpArguments(for: source, profile: profile)
                supported.insert(source)
                messages[source] = "CLI 帮助中发现只读查询命令。"
            } catch let error as DingTalkCLIError {
                messages[source] = Self.sanitize(error.localizedDescription)
            } catch {
                messages[source] = "读取 CLI 帮助失败。"
            }
        }
        return DingTalkCapabilities(supportedSources: supported, messages: messages)
    }

    /// Fetches pages independently. A failed source is represented in its result,
    /// so callers can retain successes from other DingTalk products.
    public func fetch(source: DingTalkTaskSource, profile: String? = nil) async -> DingTalkSourceSyncResult {
        let now = Date()
        do {
            try Self.validate(profile: profile)
            let definition = try await helpArguments(for: source, profile: profile)
            var page = 1
            var snapshots: [DingTalkTaskSnapshot] = []
            // dws auto-aggregates todo requests larger than 20. Read its native
            // pages to avoid overlapping ranges when advancing --page ourselves.
            let pageSize = source == .todo || source == .approval ? 20 : 100
            let pageLimit = 100
            let statuses: [String?] = source == .todo ? ["false", "true"] : [nil]
            for status in statuses {
                page = 1
                while page <= pageLimit {
                    let args = command(definition: definition, source: source, page: page, pageSize: pageSize, status: status, profile: profile)
                    let value = try await json(args)
                    let rowKeys = source == .todo
                        ? ["tasks", "todos", "todoCards", "items", "data", "list", "result"]
                        : ["instances", "approvals", "tasks", "items", "data", "list", "values", "result"]
                    guard let rows = Self.firstArray(in: value, keys: rowKeys) else {
                        throw DingTalkCLIError.invalidResponse("\(source.displayName) 返回数据缺少任务列表字段。")
                    }
                    let pageItems = rows.compactMap {
                        Self.snapshot($0, source: source, profile: profile, fallbackStatus: status == "true" ? "completed" : nil)
                    }
                    guard pageItems.count == rows.count else {
                        throw DingTalkCLIError.invalidResponse("\(source.displayName) 的部分记录缺少标识或标题，本轮未导入。")
                    }
                    snapshots.append(contentsOf: pageItems)
                    let hasMore = Self.hasMore(in: value)
                    if hasMore == false || (hasMore == nil && rows.count < pageSize) { break }
                    if page == pageLimit { throw DingTalkCLIError.paginationLimitExceeded }
                    page += 1
                }
            }
            var order: [String] = []
            var unique: [String: DingTalkTaskSnapshot] = [:]
            for snapshot in snapshots {
                if unique[snapshot.id] == nil { order.append(snapshot.id) }
                unique[snapshot.id] = snapshot
            }
            return DingTalkSourceSyncResult(source: source, items: order.compactMap { unique[$0] }, syncedAt: now)
        } catch {
            let cliError = error as? DingTalkCLIError
            return DingTalkSourceSyncResult(
                source: source,
                items: [],
                error: Self.sanitize(cliError?.errorDescription ?? "钉钉同步失败。"),
                diagnostic: Self.sanitize(cliError?.diagnostic ?? error.localizedDescription),
                unsupported: cliError?.isUnsupportedSource ?? false,
                syncedAt: now
            )
        }
    }

    private func helpArguments(for source: DingTalkTaskSource, profile: String?) async throws -> ListCommand {
        let base: [String]
        switch source {
        case .todo: base = ["todo", "task", "list"]
        case .approval: base = ["oa", "approval", "list-pending"]
        case .yida: base = ["yida", "task", "list"]
        }
        let output: String
        do { output = try await run(Self.prefix(profile: profile) + base + ["--help"]) }
        catch DingTalkCLIError.processFailed(let code, _) where source == .yida && code == 3 {
            throw DingTalkCLIError.unsupportedSource(source, "当前 dws 版本未提供宜搭待办命令（yida task list）；请升级 CLI 后重新检查。")
        }
        guard output.localizedCaseInsensitiveContains("Usage") || output.localizedCaseInsensitiveContains("Flags") || output.localizedCaseInsensitiveContains("Options") else {
            throw DingTalkCLIError.unsupportedSource(source, "当前 dws CLI 没有发现 \(source.displayName) 查询命令。")
        }
        let pageFlag = source == .yida && output.contains("--page-number") ? "--page-number" : "--page"
        let sizeFlag = source == .todo ? "--size"
            : (source == .approval ? "--limit" : (["--page-size", "--size", "--limit"].first { output.contains($0) } ?? "--page-size"))
        let required = [pageFlag, sizeFlag]
        guard required.allSatisfy({ output.contains($0) }), output.contains("--format") else {
            throw DingTalkCLIError.unsupportedSource(source, "当前 CLI 的 \(source.displayName) 命令缺少受支持的 JSON 分页参数。")
        }
        if source == .yida {
            for line in output.split(separator: "\n") where line.contains("必填") || line.localizedCaseInsensitiveContains("required") {
                if let flag = line.split(whereSeparator: { $0.isWhitespace }).first(where: { $0.hasPrefix("--") }),
                   ![pageFlag, sizeFlag, "--format", "--profile"].contains(String(flag)) {
                    throw DingTalkCLIError.unsupportedSource(source, "宜搭读取还需要配置参数 \(flag)，当前尚未启用该来源。")
                }
            }
        }
        return ListCommand(base: base, pageFlag: pageFlag, sizeFlag: sizeFlag)
    }

    private func command(definition: ListCommand, source: DingTalkTaskSource, page: Int, pageSize: Int, status: String?, profile: String?) -> [String] {
        var base = definition.base + [definition.pageFlag, String(page), definition.sizeFlag, String(pageSize)]
        if source == .todo {
            base += ["--role-types", "executor"]
            if let status { base += ["--status", status] }
        }
        return Self.prefix(profile: profile) + base + ["--format", "json"]
    }

    private func json(_ arguments: [String]) async throws -> Any {
        let output = try await run(arguments)
        guard let data = output.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            throw DingTalkCLIError.invalidJSON
        }
        try Self.validateEnvelope(value)
        return value
    }

    private static func validateEnvelope(_ value: Any) throws {
        guard let object = value as? [String: Any] else { return }
        if bool(object, keys: ["success"]) == false
            || (object["error"] != nil && !(object["error"] is NSNull))
            || ((object["errcode"] as? NSNumber)?.intValue ?? 0) != 0 {
            let message = string(object, keys: ["message", "errmsg", "errorMessage"]) ?? "钉钉服务返回错误。"
            let code = (object["errcode"] as? NSNumber)?.intValue ?? (object["code"] as? NSNumber)?.intValue
            let display = code.map { "钉钉服务返回错误（\($0)）。" } ?? "钉钉服务返回错误。"
            throw DingTalkCLIError.invalidResponse("\(display) \(sanitize(message))")
        }
        for key in ["data", "result"] {
            if let nested = object[key] as? [String: Any] { try validateEnvelope(nested) }
        }
    }

    private func run(_ arguments: [String]) async throws -> String {
        try await processRunner(arguments, timeout, outputLimit)
    }

    func runProcessForTesting(_ arguments: [String]) async throws -> String {
        try await Self.runProcess(executablePath: executablePath, arguments: arguments, timeout: timeout, outputLimit: outputLimit)
    }

    private static func prefix(profile: String?) -> [String] {
        guard let profile else { return [] }
        return ["--profile", profile]
    }

    private static func validate(profile: String?) throws {
        if let profile, !isStableProfile(profile) { throw DingTalkCLIError.invalidProfile }
    }

    private static func isStableProfile(_ profile: String) -> Bool {
        let parts = profile.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && !$0.contains(where: { $0.isWhitespace }) }
    }

    private static func snapshot(_ object: Any, source: DingTalkTaskSource, profile: String?, fallbackStatus: String? = nil) -> DingTalkTaskSnapshot? {
        guard let id = string(object, keys: ["taskId", "processInstanceId", "instanceId", "id"]),
              let title = string(object, keys: ["title", "taskTitle", "subject", "name", "processName", "businessTitle"]) else { return nil }
        let done = bool(object, keys: source == .todo
            ? ["isDone", "done", "completed", "isCompleted", "status"]
            : ["isDone", "done", "completed", "isCompleted"])
        let status = done.map { $0 ? "completed" : "pending" }
            ?? string(object, keys: ["status", "taskStatus", "instanceStatus", "result"]) ?? fallbackStatus
        var urlString = string(object, keys: ["url", "link", "webUrl", "detailUrl"])
        if urlString == nil, let object = object as? [String: Any], let detailURL = object["detailUrl"] {
            urlString = string(detailURL, keys: ["pcUrl", "appUrl"])
        }
        return DingTalkTaskSnapshot(
            id: id,
            source: source,
            title: title,
            detail: string(object, keys: ["description", "detail", "summary", "remark"]),
            deadline: date(object, keys: ["due", "dueTime", "deadline", "planFinishTime", "planFinishDate"]),
            status: status,
            url: urlString.flatMap(URL.init(string:)),
            profile: profile,
            businessIdentity: string(object, keys: ["processInstanceId", "instanceId", "businessId", "bizId"])
        )
    }

    private static func firstArray(in value: Any, keys: [String]) -> [[String: Any]]? {
        if let array = value as? [[String: Any]] { return array }
        guard let object = value as? [String: Any] else { return nil }
        for key in keys {
            if let array = object[key] as? [[String: Any]] { return array }
            if let nested = object[key] {
                let found = firstArray(in: nested, keys: keys)
                if let found { return found }
            }
        }
        return nil
    }

    private static func hasMore(in value: Any) -> Bool? {
        guard let object = value as? [String: Any] else { return nil }
        for key in ["hasMore", "has_more", "more"] {
            if let value = object[key] as? Bool { return value }
            if let value = object[key] as? String {
                switch value.lowercased() { case "true", "1": return true; case "false", "0": return false; default: break }
            }
        }
        for key in ["data", "result", "pageInfo", "pagination"] {
            if let nested = object[key], let value = hasMore(in: nested) { return value }
        }
        return nil
    }

    private static func string(_ value: Any, keys: [String]) -> String? {
        guard let object = value as? [String: Any] else { return nil }
        for key in keys {
            if let string = object[key] as? String, !string.isEmpty { return string }
            if let number = object[key] as? NSNumber { return number.stringValue }
        }
        return nil
    }

    private static func bool(_ value: Any, keys: [String]) -> Bool? {
        guard let object = value as? [String: Any] else { return nil }
        for key in keys {
            if let value = object[key] as? Bool { return value }
            if let value = object[key] as? String {
                switch value.lowercased() { case "true", "1": return true; case "false", "0": return false; default: break }
            }
        }
        return nil
    }

    private static func date(_ value: Any, keys: [String]) -> Date? {
        if let object = value as? [String: Any] {
            for key in keys {
                if let number = object[key] as? NSNumber {
                    let raw = number.doubleValue
                    guard raw > 0 else { continue }
                    return Date(timeIntervalSince1970: raw > 100_000_000_000 ? raw / 1000 : raw)
                }
            }
        }
        guard let string = string(value, keys: keys) else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: string) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: string) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        if let date = formatter.date(from: string) { return date }
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: string)
    }

    private static func sanitize(_ value: String) -> String {
        var text = value
        for pattern in [#"(?i)\b(access[_ -]?token|refresh[_ -]?token|client[_ -]?secret|app[_ -]?secret|api[_ -]?key|token|authorization|cookie|pat)["']?\s*[:=]\s*["']?[^\s,;}"']+"#, #"(?i)Bearer\s+[^\s,;]+"#] {
            text = text.replacingOccurrences(of: pattern, with: "[已隐藏]", options: .regularExpression)
        }
        return String(text.prefix(500))
    }

    fileprivate static func sanitizedDiagnostic(_ value: String) -> String { sanitize(value) }

    private static func runProcess(executablePath: String, arguments: [String], timeout: Duration, outputLimit: Int) async throws -> String {
        let resolved: String
        if executablePath.contains("/") {
            resolved = executablePath
            guard FileManager.default.isExecutableFile(atPath: resolved) else { throw DingTalkCLIError.executableNotFound }
        } else {
            let paths = ProcessInfo.processInfo.environment["PATH", default: "/usr/bin:/bin:/usr/sbin:/sbin"].split(separator: ":")
            guard let match = paths.map({ URL(fileURLWithPath: String($0)).appendingPathComponent(executablePath).path }).first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                throw DingTalkCLIError.executableNotFound
            }
            resolved = match
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolved)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let stdoutCollector = BoundedOutput(limit: outputLimit)
        let stderrCollector = BoundedOutput(limit: outputLimit)
        do { try process.run() } catch { throw DingTalkCLIError.executableNotFound }
        let streams = [(stdout.fileHandleForReading, stdoutCollector), (stderr.fileHandleForReading, stderrCollector)]
        for (handle, _) in streams {
            let flags = fcntl(handle.fileDescriptor, F_GETFL)
            _ = fcntl(handle.fileDescriptor, F_SETFL, flags | O_NONBLOCK)
        }
        defer {
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
        }
        let started = ContinuousClock.now
        var stopError: DingTalkCLIError?
        do {
            while process.isRunning {
                Self.drain(streams)
                try Task.checkCancellation()
                if stdoutCollector.exceeded || stderrCollector.exceeded {
                    stopError = .outputLimitExceeded
                    break
                }
                if started.duration(to: .now) > timeout {
                    stopError = .timedOut
                    break
                }
                try await Task.sleep(for: .milliseconds(30))
            }
        } catch is CancellationError {
            stopError = .cancelled
        }
        if stopError != nil, process.isRunning {
            process.terminate()
            let graceEnd = ContinuousClock.now + .milliseconds(300)
            while process.isRunning && ContinuousClock.now < graceEnd { try? await Task.sleep(for: .milliseconds(20)) }
            if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
        }
        // Nonblocking reads also collect the tail after exit, without waiting on
        // inherited pipes held open by descendants of a failed CLI process.
        Self.drain(streams)
        if let stopError { throw stopError }
        if stdoutCollector.exceeded || stderrCollector.exceeded { throw DingTalkCLIError.outputLimitExceeded }
        let output = String(decoding: stdoutCollector.data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw DingTalkCLIError.processFailed(process.terminationStatus, sanitize(String(decoding: stderrCollector.data, as: UTF8.self)))
        }
        return output
    }

    private static func drain(_ streams: [(FileHandle, BoundedOutput)]) {
        var buffer = [UInt8](repeating: 0, count: 8192)
        for (handle, collector) in streams {
            // Bound each drain pass so cancellation and the overall deadline are
            // still checked when a child continuously emits output.
            for _ in 0..<128 {
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count)
                }
                guard count > 0 else { break }
                collector.append(Data(buffer.prefix(count)))
                if collector.exceeded { break }
            }
        }
    }
}

private final class BoundedOutput: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var storage = Data()
    private var didExceed = false

    init(limit: Int) { self.limit = limit }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        let remaining = max(0, limit - storage.count)
        if data.count > remaining { didExceed = true }
        if remaining > 0 { storage.append(data.prefix(remaining)) }
    }

    var data: Data { lock.lock(); defer { lock.unlock() }; return storage }
    var exceeded: Bool { lock.lock(); defer { lock.unlock() }; return didExceed }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
