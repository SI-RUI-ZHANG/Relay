import AppKit
import Observation
import ServiceManagement

@MainActor @Observable final class MenuModel {
    struct Row: Identifiable {
        let id: String
        let email: String
        let connected: Bool
        var usage: Usage?
        var plan = ""
        var workspace: String?
        var loading = false
        var usageFailed = false
        var resetLabel: String { if let workspace { return email + " · " + workspace }; return email }
        func mayReset(at date: Date) -> Bool {
            connected && !loading && !usageFailed && workspace != nil && usage?.isFresh(at: date) == true
        }
    }
    let demo: Bool
    private let defaults: UserDefaults
    var english: Bool { didSet { if !demo { defaults.set(english, forKey: "English") } } }
    var autoResume: Bool {
        didSet {
            guard oldValue != autoResume else { return }
            if !demo { defaults.set(autoResume, forKey: "AutoResume") }
            if !autoResume { cancelAutomatic() }
            updateMonitor()
        }
    }
    var rows = [Row]()
    var resetAccountID: String?
    var now = Date()
    var added: String?
    static let refreshInterval: TimeInterval = 90
    enum Refresh { case manual, automatic }
    private(set) var refreshing: Refresh?
    var panelOpen = false {
        didSet {
            if panelOpen {
                if !demo && !changingLoginItem { loginItem = SMAppService.mainApp.status == .enabled }
                refresh(onlyStale: true)
            } else {
                resetAccountID = nil
            }
        }
    }
    var language: Language { english ? .english : .chinese }
    var restartPhase: RestartPhase = .checking
    var blocked: Bool { working || committing || exiting }
    var selected: String?
    private(set) var requested: String?
    var switching: Bool { requested != nil }
    var switchLabel: String {
        if committing, selected == requested, requested != nil { return tr("Resuming tasks…", "正在续接任务…") }
        return active == nil ? tr("Switching…", "正在切换…") : tr("Waiting for tasks…", "任务结束后切换")
    }
    var displayedID: String? {
        guard let id = selected, rows.filter({ $0.id == id && $0.connected }).count == 1 else { return nil }
        return id
    }
    var respondingID: String? { active == displayedID ? active : nil }
    var cancellableSelection: Row? {
        guard switching, !blocked else { return nil }
        return rows.first { $0.id == selected && $0.connected } ?? rows.first { $0.id == requested }
    }
    private var limits = [String: Usage]()
    private var failures = [String: Date]()
    @ObservationIgnored private var reads = [UUID: Task<Void, Never>]()
    private var quota: QuotaSession? { handoff?.quota }
    private(set) var active: String?
    var notice: String?
    private(set) var setupFailure: String?
    var working = false
    var reopen: (() -> Void)?
    var signingIn: Bool { pending != nil || reopen != nil }
    private var exiting = false
    @ObservationIgnored var showPanel: () -> Void = {}
    var enabled: Bool { restartPhase == .connected }
    private(set) var loginItem = false
    private(set) var changingLoginItem = false
    var ready: Bool { demo || quota != nil }
    @ObservationIgnored var onChange: () -> Void = {}
    private var accounts: Accounts? { handoff?.db }
    private var handoff: NativeHandoff?
    private var session: DesktopSession?
    private(set) var pending: Task<Void, Never>?
    private(set) var selection: Task<Void, Never>?
    @ObservationIgnored private var launchTask: Task<Void, Never>?
    @ObservationIgnored private var sessionRetry: Task<Void, Never>?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private(set) var lookup: Task<Void, Never>?
    @ObservationIgnored private var recovery: Recovery?
    @ObservationIgnored private var resumedTurns = [String: String]()
    private(set) var committing = false

    init(demo: Bool = false, english: Bool? = nil, defaults: UserDefaults = .standard) {
        self.demo = demo
        self.defaults = defaults
        autoResume = !demo && defaults.bool(forKey: "AutoResume")
        self.english =
            english
            ?? (defaults.object(forKey: "English") as? Bool
                ?? !(Locale.preferredLanguages.first?.hasPrefix("zh") ?? false))
        if demo {
            restartPhase = .connected
            rows = [
                Row(id: "studio", email: "studio@example.com", connected: true),
                Row(id: "design", email: "design@example.com", connected: true),
                Row(id: "personal", email: "personal@example.com", connected: true),
            ]
            selected = "design"
            for i in rows.indices {
                let coupons = [
                    ResetCredit(id: "soon", expires: now.addingTimeInterval(56000)),
                    ResetCredit(id: "later", expires: now.addingTimeInterval(260000)),
                ]
                let inventory = Inventory(count: 2 - i, credits: Array(coupons.suffix(2 - i)))
                rows[i].usage = Usage(
                    fetched: now,
                    windows: [
                        QuotaWindow(
                            minutes: 300, used: [95, 21, 42][i], reset: now.addingTimeInterval([3500, 12200, 8800][i])),
                        QuotaWindow(
                            minutes: 10080, used: [92, 26, 54][i],
                            reset: now.addingTimeInterval([90200, 391000, 256000][i])),
                    ], resets: inventory)
                rows[i].plan = ["Pro 500", "Pro 200", "Pro 100"][i]; rows[i].workspace = "Personal"
            }
        }
    }
    func previewSwitch() {
        guard demo, enabled else { return }
        requested = rows.first?.id
        active = selected
    }

    func tr(_ en: String, _ zh: String) -> String { english ? en : zh }
    var remaining: Int? {
        guard let id = displayedID, let row = rows.first(where: { $0.id == id }), enabled || !row.usageFailed,
            let u = row.usage, u.isFresh(at: now)
        else { return nil }
        return u.remaining
    }
    func start() async {
        guard !ready, !exiting else { return }
        setupFailure = nil
        do {
            let db = try Accounts(root: LocalFiles.support)
            let installation = try await Installation.verified(at: Desktop.appURL)
            guard !exiting else { return }
            loginItem = SMAppService.mainApp.status == .enabled
            configure(
                db, quota: QuotaSession(root: db.root, cli: installation.engine),
                desktop: .live(installation: installation))
            await updateActivity()
            refreshUsage(onlyStale: true)
        } catch {
            setupFailure = tr("Couldn’t start Relay.", "无法启动 Relay。")
        }
    }

    func configure(_ db: Accounts, quota: QuotaSession, desktop: Desktop) {
        handoff = NativeHandoff(db: db, quota: quota, desktop: desktop)
        db.changed = { [weak self] in self?.sync() }
        sync()
        refreshSession()
    }

    @discardableResult private func refreshSession(retries: Int = 3) -> Bool {
        guard let handoff, !committing, !exiting else { return false }
        sessionRetry?.cancel()
        sessionRetry = nil
        let state = handoff.desktop.state()
        let previous = session
        switch state {
        case .closed:
            session = nil
            restartPhase = .open
        case .unknown:
            session = nil
            restartPhase = .checking
        case .running(let app):
            let poll = LocalQuery.Poll()
            let found = handoff.discover(app, poll: poll)
            if poll.locked, previous?.process == app {
                // Keep the last verified display briefly. A poll never authorizes a handoff.
                if retries > 0 {
                    sessionRetry = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(80))
                        guard !Task.isCancelled, let self else { return }
                        self.sessionRetry = nil
                        if self.refreshSession(retries: retries - 1) { await self.updateActivity() }
                    }
                    return false
                }
                if switching || recovery != nil { show(Issue.busy) }
            }
            session = found
            if let session {
                if session.owner != nil {
                    restartPhase = .connected
                } else if restartPhase != .blocked {
                    restartPhase = .ready
                }
            } else {
                restartPhase = .checking
            }
        }
        if previous != session {
            selected = session?.owner?.id
            if let selected, handoff.db.current?.id != selected { try? handoff.db.select(selected) }
            active = nil
            updateMonitor()
            onChange()
        }
        return true
    }

    func desktopChanged() {
        guard !committing else { return }
        launchTask?.cancel()
        launchTask = Task {
            for _ in 0..<100 {
                guard !Task.isCancelled, !exiting, !committing else { return }
                await refreshActivity()
                guard restartPhase == .checking else {
                    if selected != nil { refreshUsage(onlyStale: true) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    func refreshActivity() async {
        guard !demo, refreshSession() else { return }
        await updateActivity()
    }

    private func updateActivity() async {
        guard let handoff, let session else { return }
        let activity = await handoff.desktop.check(handoff.desktop.home, session.process.launch)
        guard self.session == session, !committing else { return }
        active = activity == .busy ? selected : nil
        if session.owner == nil {
            switch activity {
            case .clear: restartPhase = .ready
            case .busy: restartPhase = .blocked
            case .unknown: restartPhase = .checking
            }
        }
    }

    private func updateMonitor() {
        monitor?.cancel()
        monitor = nil
        guard autoResume, !exiting, let handoff, let session, let owner = session.owner else { return }
        let reader = NativeTurns(
            home: handoff.desktop.home,
            profile: handoff.desktop.userData, accountID: owner.id, since: session.process.launch)
        monitor = reader.monitor { [weak self] failure in
            guard let self, self.session == session else { return }
            self.recover(failure, reader: reader)
        }
    }

    func recover(_ failed: FailedTurn, reader: NativeTurns) {
        guard autoResume, !exiting, let handoff, let db = accounts,
            let source = session, let owner = source.owner, db.current == owner,
            source.process.launch == reader.since, reader.accountID == owner.id,
            reader.home == handoff.desktop.home,
            reader.profile == handoff.desktop.userData,
            resumedTurns[failed.threadID] != failed.turnID, reader.latestFailure(for: failed)
        else { return }
        if let batch = recovery, batch.source == source {
            batch.collect(failed)
            return
        }
        // A newly verified login can report an independent failure while its predecessor is draining.
        guard recovery != nil || (!blocked && selection == nil) else { return }
        recovery = Recovery(source: source, reader: reader, first: failed)
        startRecovery()
    }

    private func startRecovery() {
        guard !blocked, selection == nil, lookup == nil, let batch = recovery,
            let db = accounts, let handoff
        else { return }
        let source = batch.source
        guard autoResume, session == source, let owner = source.owner, db.current == owner else {
            recovery = nil
            return
        }
        batch.discardResumed(resumedTurns)
        guard batch.hasWork else { recovery = nil; return }
        lookup = Task {
            defer {
                if !Task.isCancelled {
                    lookup = nil
                    if selection == nil { self.recovery = nil }
                }
            }
            do {
                while await handoff.desktop.check(handoff.desktop.home, source.process.launch) == .busy {
                    try Task.checkCancellation()
                    guard session == source, handoff.desktop.state() == .running(source.process) else { return }
                    try await handoff.desktop.pause()
                }
                guard !Task.isCancelled, session == source, batch.hasWork else { return }
                let next = try await db.candidate(after: owner) { link in
                    let pending = reads[link.folder]
                    guard let job = pending ?? read(link) else { return nil }
                    await job.value
                    return !job.isCancelled && failures[link.id] == nil ? limits[link.id] : nil
                }
                guard let next, !Task.isCancelled, autoResume, !blocked, session == source, selection == nil,
                    batch.hasWork
                else { return }
                request(next, recovery: batch)
            } catch is CancellationError {} catch { show(error) }
        }
    }

    private func cancelAutomatic() {
        lookup?.cancel()
        lookup = nil
        if recovery != nil && !committing { cancelSelection() }
    }

    private func cancelSelection() {
        guard !committing else { return }
        selection?.cancel()
        selection = nil
        recovery = nil
        requested = nil
    }

    var hasLogin: Bool { rows.contains(where: \.connected) }

    func openDesktop() {
        guard !blocked, !switching, restartPhase == .open || restartPhase == .ready, let db = accounts else { return }
        guard let link = db.current ?? db.state.accounts.lazy.compactMap({ db.verifiedLink($0.id) }).first else {
            show(Issue.login)
            return
        }
        request(link)
    }

    func choose(_ row: Row) {
        guard ready, enabled, row.connected, !blocked else { return }
        if demo {
            if active == nil { selected = row.id } else { requested = selected == row.id ? nil : row.id }
            onChange()
            return
        }
        guard let link = accounts?.verifiedLink(row.id) else { return }
        if selected == row.id || requested == row.id {
            cancelAutomatic()
            cancelSelection()
            return
        }
        cancelAutomatic()
        request(link)
    }

    private func request(_ link: QuotaLink, recovery: Recovery? = nil) {
        guard !blocked, let handoff, handoff.db.verifiedLink(link.id) == link else { return }
        let original = session
        let previous = selection
        previous?.cancel()
        self.recovery = recovery
        requested = link.id
        notice = nil
        selection = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled {
                    committing = false
                    selection = nil
                    if self.recovery === recovery { self.recovery = nil }
                    requested = nil
                    refreshSession()
                    refreshUsage(onlyStale: true)
                    onChange()
                    startRecovery()
                }
            }
            if let id = handoff.db.state.exchange?.folder, let previousRead = reads[id] {
                await previousRead.value
            }
            if let job = reads[link.folder] {
                await withTaskCancellationHandler {
                    await job.value
                } onCancel: {
                    job.cancel()
                }
            }
            guard !Task.isCancelled, session == original else { return }
            do {
                let connected = try await handoff.perform(
                    to: link, from: original, recovery: recovery, verified: self.limits[link.id]?.verifiedLogin,
                    valid: {
                        guard self.session == original, !self.exiting, self.requested == link.id else { return false }
                        guard recovery != nil && !self.committing else { return true }
                        return self.autoResume && self.failures[link.id] == nil
                            && self.limits[link.id]?.permitsUsage(for: link, at: Date()) == true
                    },
                    committing: { value in
                        self.committing = value
                        if value && original == nil { self.restartPhase = .opening }
                    })
                session = connected
                selected = link.id
                active = nil
                restartPhase = .connected
                // The status item is outside SwiftUI. Publish the verified login before waiting for receipts.
                onChange()
                updateMonitor()
                if let recovery, autoResume {
                    let result = await handoff.resume(recovery, in: connected, chinese: !english)
                    resumedTurns.merge(result.ids) { _, new in new }
                    if result.failed {
                        notice = tr("Couldn’t confirm task resumption.", "未能确认任务已续接。")
                    }
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { show(error) }
            }
        }
    }

    private func sync() {
        guard let db = accounts else { return }
        now = Date()
        rows = db.state.accounts.map { link in
            let connected = db.verifiedLink(link.id) != nil
            let loading = reads[link.folder] != nil
            return Row(
                id: link.id, email: link.email, connected: connected,
                usage: connected ? limits[link.id] : nil, plan: link.planName, workspace: link.label,
                loading: loading, usageFailed: connected && failures[link.id] != nil)
        }
        onChange()
    }

    func show(_ error: Error) {
        switch error as? Issue {
        case .identity, .login:
            notice = tr("Sign in again to use this account.", "请重新登录此账号。")
        case .duplicate: notice = tr("Account already added.", "此账号已添加。")
        case .creditChanged: notice = tr("Resets changed. Check again.", "重置券已变更，请刷新。")
        case .unknownReset: notice = tr("Reset unconfirmed. Refresh first.", "重置结果未确认，请先刷新。")
        case .provider: notice = tr("Couldn’t connect to ChatGPT. Try again.", "无法连接 ChatGPT，请重试。")
        case .busy: notice = tr("Relay is busy. Try again.", "Relay 正忙，请稍后重试。")
        default: notice = tr("Could not connect. Check ChatGPT and try again.", "连接失败。请检查 ChatGPT 或网络后重试。")
        }
    }

    func login(
        _ row: Row? = nil, open: @escaping @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) {
        guard let db = accounts, let quota, !blocked, !switching else { return }
        cancelAutomatic()
        notice = nil; added = nil; working = true
        pending = Task {
            do {
                if let row, let link = db.state.account(row.id), let job = reads[link.folder] {
                    job.cancel()
                    await job.value
                }
                try Task.checkCancellation()
                if let row { try await handoff?.restoreIfClosed(row.id) }
                let result = try await db.login(
                    replacing: row?.id, quota: quota, isInactive: { self.isInactive($0) },
                    open: { url in
                        guard !Task.isCancelled else { return false }
                        self.reopen = { _ = open(url) }
                        return open(url)
                    }
                ) { link in
                    self.reads[link.folder] = self.pending
                    self.limits[link.id] = nil
                    self.failures[link.id] = nil
                    self.added = link.id
                    self.sync()
                    self.refreshSession()
                    self.finishLogin()
                }
                received(result.usage, for: result.link)
            } catch {
                if !Task.isCancelled { show(error) }
                finishLogin()
            }
        }
    }

    private func finishLogin() {
        reopen = nil; working = false; pending = nil
        if !exiting { showPanel() }
    }

    func cancel() { pending?.cancel() }

    func canSignOut(_ id: String) -> Bool { !blocked && signOutAvailable(id) }

    private func signOutAvailable(_ id: String) -> Bool {
        !switching && active != id && (demo || restartPhase == .open || selected != nil)
    }

    private func isInactive(_ id: String) -> Bool {
        guard !switching, let handoff else { return false }
        switch handoff.desktop.state() {
        case .closed: return handoff.desktop.released()
        case .unknown: return false
        case .running(let process):
            guard let current = handoff.discover(process), let owner = current.owner else { return false }
            return owner.id != id
        }
    }

    func sharedEmail(_ row: Row) -> Bool {
        rows.contains { $0.id != row.id && $0.email.caseInsensitiveCompare(row.email) == .orderedSame }
    }

    func accountLabel(_ row: Row) -> String { sharedEmail(row) ? row.resetLabel : row.email }

    func signOut(_ row: Row) {
        guard canSignOut(row.id) else { return }
        if !demo && selected == row.id {
            notice = tr("Quit ChatGPT before signing out.", "请先退出 ChatGPT 再退出此账号。")
            return
        }
        guard
            ask(
                tr("Sign out of this account?", "退出该账号？"), accountLabel(row), tr("Sign out", "退出")),
            canSignOut(row.id)
        else { return }
        if demo {
            rows.removeAll { $0.id == row.id }
            if selected == row.id { selected = nil }
            onChange()
            return
        }
        guard let quota, selected != row.id else { return }
        perform { db in
            if let link = db.state.account(row.id), let read = self.reads[link.folder] {
                read.cancel()
                await read.value
            }
            guard self.signOutAvailable(row.id) else { throw Issue.busy }
            try await self.handoff?.restoreIfClosed(row.id)
            try await db.signOut(row.id, quota: quota, isInactive: { self.isInactive($0) })
            self.limits[row.id] = nil
            self.failures[row.id] = nil
        }
    }

    private func perform(_ task: @escaping @MainActor (Accounts) async throws -> Void) {
        guard let accounts, !working else { return }
        cancelAutomatic()
        working = true; notice = nil
        Task {
            defer { working = false; onChange() }
            do { try await task(accounts) } catch { show(error) }
        }
    }
    func prepareToQuit() async -> Bool {
        guard !committing, !changingLoginItem, !working || pending != nil else {
            notice = tr("Please wait for the current operation.", "请等当前操作完成。")
            return false
        }
        exiting = true
        monitor?.cancel()
        launchTask?.cancel()
        sessionRetry?.cancel()
        lookup?.cancel()
        pending?.cancel()
        selection?.cancel()
        let jobs = reads.values
        for job in jobs { job.cancel() }
        await lookup?.value
        await pending?.value
        await selection?.value
        for job in jobs { await job.value }
        return true
    }

    func setLoginItem(_ enabled: Bool) {
        guard !changingLoginItem, !committing, enabled != loginItem else { return }
        loginItem = enabled
        guard !demo else { return }
        changingLoginItem = true
        Task {
            let service = SMAppService.mainApp
            defer {
                loginItem = service.status == .enabled
                changingLoginItem = false
            }
            do {
                if enabled {
                    try service.register()
                    if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
                } else {
                    try await service.unregister()
                }
            } catch { show(error) }
        }
    }
    private func ask(_ title: String, _ detail: String, _ button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title; alert.informativeText = detail
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: tr("Cancel", "取消"))
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
    func quit() { NSApp.terminate(nil) }

}

extension MenuModel {
    func index(_ id: String) -> Int? { rows.firstIndex { $0.id == id } }
    func move(_ id: String, by step: Int) { if let i = index(id) { reorder(id, to: i + step) } }
    func reorder(_ id: String, to destination: Int) {
        guard !blocked, let i = index(id), i != destination, rows.indices.contains(destination) else { return }
        if demo { let r = rows.remove(at: i); rows.insert(r, at: destination); onChange(); return }
        do {
            try accounts?.edit { db in
                let row = db.accounts.remove(at: i); db.accounts.insert(row, at: destination)
            }
            // Only the candidate order changed. The monitor won't report these failures a second time.
            if let batch = recovery {
                cancelAutomatic()
                recovery = batch
                startRecovery()
            }
        } catch { show(error) }
    }

    func needsUsage(_ id: String, onlyStale: Bool) -> Bool {
        guard panelOpen || (enabled && id == selected) else { return false }
        guard onlyStale else { return true }
        if let failed = failures[id] { return now.timeIntervalSince(failed) >= Self.refreshInterval }
        guard let usage = limits[id], usage.isFresh(at: now) else { return true }
        return now.timeIntervalSince(usage.fetched) >= Self.refreshInterval
    }

    private func received(_ usage: Usage?, for link: QuotaLink) {
        reads[link.folder] = nil
        guard let db = accounts, db.state.account(link.id) == link else { return }
        if let usage {
            db.recordIdentity(link.id, matches: true)
            limits[link.id] = usage
            failures[link.id] = nil
        } else {
            failures[link.id] = Date()
        }
        sync()
    }

    @discardableResult private func read(_ link: QuotaLink) -> Task<Void, Never>? {
        guard !committing, reads[link.folder] == nil, let db = accounts, db.state.account(link.id) == link,
            let row = index(link.id), let handoff
        else { return nil }
        let task = Task {
            var usage: Usage?
            do {
                usage = try await handoff.sessions(for: link).read(link)
            } catch Issue.identity {
                if !Task.isCancelled, db.state.account(link.id) == link {
                    db.recordIdentity(link.id, matches: false)
                    limits[link.id] = nil
                }
            } catch {}
            if Task.isCancelled {
                reads[link.folder] = nil
                sync()
                if !blocked, selected == link.id, needsUsage(link.id, onlyStale: true) { read(link) }
                return
            }
            received(usage, for: link)
        }
        reads[link.folder] = task
        rows[row].loading = true
        return task
    }

    func canRefresh(_ id: String) -> Bool {
        !blocked && id != requested && !(switching && id == selected)
    }

    func refresh(_ row: Row) {
        guard canRefresh(row.id), let link = accounts?.state.account(row.id)
        else { return }
        read(link)
    }

    func refresh(onlyStale: Bool = false) {
        if !panelOpen && !switching && !blocked && refreshing == nil { refreshSession() }
        refreshUsage(onlyStale: onlyStale)
    }

    private func refreshUsage(onlyStale: Bool) {
        now = Date()
        guard !demo, !blocked, refreshing == nil, let db = accounts else { return }
        if !panelOpen && selected == nil {
            onChange()
            return
        }
        refreshing = onlyStale ? .automatic : .manual
        Task {
            defer { refreshing = nil; onChange() }
            let ids = db.state.accounts.map(\.id)
            let order = [selected].compactMap { $0 } + ids.filter { $0 != selected }
            for id in order {
                guard !blocked else { break }
                guard canRefresh(id), needsUsage(id, onlyStale: onlyStale),
                    let link = db.state.account(id)
                else { continue }
                await read(link)?.value
            }
        }
    }

    func redeem(_ row: Row, _ credit: ResetCredit) {
        let date = Date()
        guard !blocked, !switching, let current = rows.first(where: { $0.id == row.id }), current.mayReset(at: date),
            current.usage?.resets?.next(at: date) == credit
        else {
            show(Issue.creditChanged); return
        }
        if demo {
            guard let i = index(row.id), let u = rows[i].usage else { return }
            let next = u.resets?.credits?.filter { $0.id != credit.id } ?? []
            now = Date()
            rows[i].usage = Usage(
                fetched: now, windows: u.windows.map { QuotaWindow(minutes: $0.minutes, used: 0, reset: $0.reset) },
                resets: Inventory(count: next.count, credits: next))
            notice = language("outcome.reset"); onChange(); return
        }
        guard let db = accounts, let handoff, let owner = db.verifiedLink(row.id) else { return }
        perform { db in
            let key = try db.redemptionKey(credit, owner: owner)
            var refreshed: Usage?
            defer {
                self.limits[row.id] = nil
                self.received(refreshed, for: owner)
            }
            let result = try await handoff.sessions(for: owner).apply(credit, owner: owner, key: key)
            self.notice = self.language("outcome." + result.outcome)
            refreshed = result.usage
        }
    }
}
