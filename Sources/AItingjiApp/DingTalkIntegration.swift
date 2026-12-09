import AItingjiCore
import AppKit
import CryptoKit
import Foundation
import Observation

enum DingTalkSourceAvailability: Equatable {
    case unverified, available, failed, unsupported
}

/// The app owns scheduling and persistence; dws alone owns authentication credentials.
@MainActor
@Observable
final class DingTalkIntegration {
    var configuration = DingTalkConfiguration()
    private(set) var profiles: [DingTalkProfileSummary] = []
    private(set) var messages: [DingTalkTaskSource: String] = [:]
    private(set) var verifiedSources: Set<DingTalkTaskSource> = []
    private(set) var sourceStates: [DingTalkTaskSource: DingTalkSourceAvailability] = [:]
    private(set) var diagnostics: [DingTalkTaskSource: String] = [:]
    private(set) var verificationRevision = 0
    private(set) var isRunning = false
    private(set) var message = "尚未检查钉钉连接。"
    private(set) var lastSuccess: [DingTalkTaskSource: Date] = [:]
    @ObservationIgnored private var store: AppPersistenceStore?
    @ObservationIgnored private var onRefresh: (() -> Void)?
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var verifiedProfile: String?
    @ObservationIgnored private var verifiedPath = ""
    @ObservationIgnored private var lastAttempt: [DingTalkTaskSource: Date] = [:]
    @ObservationIgnored private let clientFactory: (String) -> DingTalkCLIClient
    private static let configurationKey = "dingtalk.configuration"
    private static let syncKey = "dingtalk.lastSuccess"

    init(clientFactory: @escaping (String) -> DingTalkCLIClient = { DingTalkCLIClient(executablePath: $0) }) {
        self.clientFactory = clientFactory
    }

    deinit { timerTask?.cancel(); operation?.cancel() }

    func configure(store: AppPersistenceStore?, onRefresh: @escaping () -> Void) {
        self.store = store
        self.onRefresh = onRefresh
        do {
            if let raw = try store?.getAppSetting(Self.configurationKey) {
                configuration = try JSONDecoder().decode(DingTalkConfiguration.self, from: Data(raw.utf8))
            }
            if let raw = try store?.getAppSetting(Self.syncKey) {
                lastSuccess = try JSONDecoder().decode([DingTalkTaskSource: Date].self, from: Data(raw.utf8))
            }
        } catch { message = "钉钉配置读取失败：\(error.localizedDescription)" }
        restartTimer()
        refreshIfNeeded()
    }

    @discardableResult
    func save(_ draft: DingTalkConfiguration, synchronizeNow: Bool = false) -> Bool {
        guard let store else { message = "本地数据库不可用。"; return false }
        guard !isRunning else { message = "请等待当前检查或同步完成。"; return false }
        var draft = draft
        var excluded: Set<DingTalkTaskSource> = []
        if draft.enabled {
            guard let profile = draft.profile, profile.contains(":"), !draft.allowedSources.isEmpty else {
                message = "请选择明确的组织账号和至少一种来源。"; return false
            }
            let sameConnection = draft.profile == verifiedProfile && draft.executablePath == verifiedPath
            guard sameConnection else {
                message = "请先检查所选账号，并验证每一种要启用的来源。"; return false
            }
            excluded = draft.allowedSources.subtracting(verifiedSources)
            draft.allowedSources.formIntersection(verifiedSources)
            guard !draft.allowedSources.isEmpty else {
                message = "没有已验证可用的来源，请先检查读取权限。"; return false
            }
        }
        do {
            let changedConnection = configuration.profile != draft.profile || configuration.executablePath != draft.executablePath
            let nextSuccess = changedConnection ? [:] : lastSuccess
            try store.setAppSettings([
                Self.configurationKey: String(decoding: try JSONEncoder().encode(draft), as: UTF8.self),
                Self.syncKey: String(decoding: try JSONEncoder().encode(nextSuccess), as: UTF8.self)
            ])
            if changedConnection {
                lastSuccess = [:]
                lastAttempt = [:]
            }
            configuration = draft
            generation = UUID()
            message = "钉钉配置已保存。" + exclusionMessage(excluded)
            restartTimer()
            if synchronizeNow { synchronize() } else { refreshIfNeeded() }
            return true
        } catch { message = "钉钉配置保存失败：\(error.localizedDescription)"; return false }
    }

    func isVerifiedConnection(_ draft: DingTalkConfiguration) -> Bool {
        draft.profile == verifiedProfile && draft.executablePath == verifiedPath
    }

    func availableDraft(_ draft: DingTalkConfiguration) -> DingTalkConfiguration {
        guard isVerifiedConnection(draft) else { return draft }
        var result = draft
        result.allowedSources.formIntersection(verifiedSources)
        return result
    }

    private func exclusionMessage(_ sources: Set<DingTalkTaskSource>) -> String {
        let names = DingTalkTaskSource.allCases.filter { sources.contains($0) }.map(\.displayName)
        return names.isEmpty ? "" : "已移除不可用来源：\(names.joined(separator: "、"))。"
    }

    /// Connection testing reads real source data but does not import it.
    func check(executablePath: String, profile: String?) {
        guard !isRunning else { return }
        isRunning = true
        let ticket = UUID()
        generation = ticket
        verifiedSources = []
        sourceStates = [:]
        diagnostics = [:]
        verifiedProfile = nil
        verifiedPath = ""
        messages = [:]
        operation = Task { [weak self] in
            guard let self else { return }
            defer { self.isRunning = false }
            let client = self.clientFactory(executablePath)
            do {
                self.profiles = try await client.profiles()
                guard !self.profiles.isEmpty else {
                    self.message = "尚无钉钉账号，请先点击“登录 / 重新授权”。"; return
                }
                guard let profile, profile.contains(":"), self.profiles.contains(where: { $0.id == profile }) else {
                    self.message = "请选择组织账号后再次检查连接。"; return
                }
                let auth = try await client.check(profile: profile)
                guard auth.authenticated else { self.message = auth.message; return }
                for source in DingTalkTaskSource.allCases {
                    let result = await client.fetch(source: source, profile: profile)
                    guard self.generation == ticket, !Task.isCancelled else { return }
                    if let error = result.error {
                        self.messages[source] = error
                        self.sourceStates[source] = result.unsupported ? .unsupported : .failed
                        self.diagnostics[source] = result.diagnostic
                    } else {
                        self.verifiedSources.insert(source)
                        self.sourceStates[source] = .available
                        self.messages[source] = "已验证，可读取 \(result.items.count) 项。"
                    }
                }
                self.verifiedPath = executablePath
                self.verifiedProfile = profile
                self.message = "读取验证完成，\(self.verifiedSources.count) 类来源可用。"
                self.verificationRevision += 1
            } catch { self.message = "连接检查失败：\(error.localizedDescription)" }
        }
    }

    func login(executablePath: String) {
        guard !isRunning else { return }
        verifiedSources = []
        sourceStates = [:]
        diagnostics = [:]
        verifiedProfile = nil
        guard executablePath.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: executablePath) else {
            message = "请先填写有效的 dws 绝对路径。"; return
        }
        do {
            // dws prompts for business domains after browser sign-in. An
            // interactive terminal lets the user review that authorization.
            let directory = ApplicationDataDirectory.child("DingTalk")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let script = directory.appendingPathComponent("登录钉钉.command")
            try Self.loginScript(executablePath: executablePath).write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            message = NSWorkspace.shared.open(script)
                ? "请在终端与浏览器完成授权，再返回检查连接。"
                : "未能打开登录终端，请检查系统对 .command 文件的默认应用。"
        } catch { message = "登录入口打开失败：\(error.localizedDescription)" }
    }

    static func loginScript(executablePath: String) -> String {
        let quoted = "'" + executablePath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "#!/bin/zsh\nexec \(quoted) auth login\n"
    }

    func refreshIfNeeded(now: Date = Date()) {
        guard configuration.enabled, !configuration.allowedSources.isEmpty else { return }
        let stale = configuration.allowedSources.filter { source in
            let latest = max(lastSuccess[source] ?? .distantPast, lastAttempt[source] ?? .distantPast)
            return now.timeIntervalSince(latest) >= 15 * 60
        }
        guard !stale.isEmpty else { return }
        synchronize(sources: Set(stale))
    }

    func synchronize(sources: Set<DingTalkTaskSource>? = nil) {
        guard !isRunning, configuration.enabled, let profile = configuration.profile,
              profile.contains(":"), let store else { return }
        let config = configuration
        let selected = (sources ?? config.allowedSources).intersection(config.allowedSources)
        guard !selected.isEmpty else { return }
        isRunning = true
        let ticket = generation
        operation = Task { [weak self] in
            guard let self else { return }
            defer { self.isRunning = false }
            let client = self.clientFactory(config.executablePath)
            for source in DingTalkTaskSource.allCases where selected.contains(source) {
                self.lastAttempt[source] = Date()
                let result = await client.fetch(source: source, profile: profile)
                guard self.generation == ticket, !Task.isCancelled else { return }
                if let error = result.error {
                    self.messages[source] = error
                    self.sourceStates[source] = result.unsupported ? .unsupported : .failed
                    self.diagnostics[source] = result.diagnostic
                    continue
                }
                self.sourceStates[source] = .available
                self.diagnostics[source] = nil
                do {
                    let candidates = result.items.map { self.candidate($0, profile: profile, syncedAt: result.syncedAt) }
                    try store.mergeGeneratedWorkItems(candidates)
                    self.lastSuccess[source] = result.syncedAt
                    self.messages[source] = "已同步 \(result.items.count) 项。"
                    self.onRefresh?()
                    do {
                        try store.setAppSetting(Self.syncKey, value: String(decoding: try JSONEncoder().encode(self.lastSuccess), as: UTF8.self))
                    } catch { self.messages[source] = "任务已同步，但同步时间保存失败：\(error.localizedDescription)" }
                } catch { self.messages[source] = "保存失败：\(error.localizedDescription)" }
            }
            self.message = "本轮同步结束，详情见各来源状态。"
        }
    }

    private func restartTimer() {
        timerTask?.cancel()
        guard configuration.enabled else { return }
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                self?.refreshIfNeeded()
            }
        }
    }

    private func candidate(_ snapshot: DingTalkTaskSnapshot, profile: String, syncedAt: Date) -> WorkItemImportCandidate {
        let source: WorkItemSource
        switch snapshot.source {
        case .todo: source = .dingtalkTodo
        case .approval: source = .dingtalkApproval
        case .yida: source = .dingtalkYida
        }
        let identity = (try? JSONEncoder().encode([profile, snapshot.source.rawValue, snapshot.id])) ?? Data()
        let sourceKey = "dingtalk:" + SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        let item = WorkItem(
            title: snapshot.title,
            detail: snapshot.detail ?? "",
            ownerPersonIDs: [],
            sourceDeadlineText: snapshot.deadline.map { $0.formatted() },
            plannedEndDate: snapshot.deadline,
            status: .pendingConfirmation,
            source: source,
            inboxState: .pending
        )
        let origin = WorkItemOrigin(
            workItemID: item.id, source: source, sourceKey: sourceKey,
            rawTitle: snapshot.title,
            rawDeadline: snapshot.deadline.map { $0.formatted() },
            external: WorkItemExternalOrigin(
                profile: profile, resourceType: snapshot.source.rawValue, resourceID: snapshot.id,
                url: snapshot.url?.absoluteString, sourceStatus: snapshot.status ?? "unknown",
                syncedAt: syncedAt, businessIdentity: snapshot.businessIdentity
            )
        )
        return WorkItemImportCandidate(item: item, origin: origin)
    }
}
