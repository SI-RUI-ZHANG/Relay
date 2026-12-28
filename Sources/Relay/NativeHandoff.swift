import Foundation

@MainActor final class Recovery {
    let source: DesktopSession
    let reader: NativeTurns
    private(set) var turns: [FailedTurn]

    init(source: DesktopSession, reader: NativeTurns, first: FailedTurn) {
        self.source = source
        self.reader = reader
        turns = [first]
    }

    func collect(_ failure: FailedTurn) {
        guard !turns.contains(failure) else { return }
        turns.removeAll { $0.threadID == failure.threadID }
        turns.append(failure)
    }

    func discardResumed(_ resumed: [String: String]) {
        turns.removeAll { resumed[$0.threadID] == $0.turnID }
    }

    func retainEligible() -> Bool {
        turns = turns.filter { eligible($0) }
        return !turns.isEmpty
    }

    var hasWork: Bool { turns.contains { reader.latestFailure(for: $0) } }

    func eligible(_ turn: FailedTurn, checkServer: Bool = true) -> Bool {
        guard reader.latestFailure(for: turn),
            let snapshot = try? OwnerSnapshot.read(reader.home), !snapshot.hasPendingInput(turn.threadID)
        else { return false }
        return !checkServer || Activity.queueClear(home: reader.home, thread: turn.threadID)
    }
}

@MainActor struct NativeHandoff {
    let db: Accounts
    let quota: QuotaSession
    let desktop: Desktop

    func discover(_ process: DesktopProcess, poll: LocalQuery.Poll? = nil) -> DesktopSession? {
        guard desktop.attached(process, desktop.home),
            let snapshot = try? OwnerSnapshot.read(desktop.home, poll: poll), desktop.state() == .running(process)
        else { return nil }
        let owner = db.state.accounts.first { snapshot.matches($0.id) && db.verifiedLink($0.id) == $0 }
        if let owner, !Activity.agrees(home: desktop.home, since: process.launch, with: owner, poll: poll) {
            return nil
        }
        return DesktopSession(process: process, owner: owner)
    }

    func sessions(for link: QuotaLink) throws -> QuotaSession {
        var result = quota
        if db.state.exchange?.folder == link.folder, try mounted() != nil {
            result.active = (link.folder, desktop.home)
        }
        return result
    }

    /// A normal quit may be declined. Do not write a queue item while the source can consume it.
    func perform(
        to target: QuotaLink, from source: DesktopSession?, recovery: Recovery?, verified: QuotaSession.LoginFile?,
        valid: () -> Bool, committing: (Bool) -> Void
    ) async throws -> DesktopSession {
        let initial = source.map { DesktopState.running($0.process) } ?? .closed
        func eligible() -> Bool {
            valid() && !Task.isCancelled && db.verifiedLink(target.id) == target
        }
        var prepared: Switch?
        var lockRetries = 3
        let home = desktop.home
        var routeBeforeQuit: String?
        func maySwitch(_ snapshot: OwnerSnapshot) -> Bool {
            guard !snapshot.queued else { return false }
            if let prior = routeBeforeQuit, prior != snapshot.route, !Activity.queueClear(home: home, thread: prior) {
                return false
            }
            return snapshot.route.map { Activity.queueClear(home: home, thread: $0) } ?? true
        }
        func navigation(_ snapshot: OwnerSnapshot) -> Route? {
            guard let thread = snapshot.route, !snapshot.hasPendingInput(thread),
                Activity.queueClear(home: home, thread: thread)
            else { return nil }
            return Route(thread: thread)
        }
        while true {
            guard eligible(), desktop.state() == initial else { throw CancellationError() }
            if let source {
                guard desktop.attached(source.process, home) else { throw Issue.provider }
                switch await desktop.check(home, source.process.launch) {
                case .busy: try await desktop.pause(); continue
                case .unknown: throw Issue.unavailable
                case .clear: break
                }
            }
            try Task.checkCancellation()
            if prepared == nil { prepared = try await prepareLogin(target, source: source, verified: verified) }
            guard eligible(), desktop.state() == initial else { throw CancellationError() }
            guard let source else { break }
            let poll = LocalQuery.Poll()
            let closed = try await desktop.close(source) {
                guard eligible(), let snapshot = try? OwnerSnapshot.read(home, poll: poll),
                    source.owner.map({ snapshot.matches($0.id) }) ?? true
                else { return false }
                if let recovery {
                    guard recovery.turns.contains(where: { recovery.eligible($0) }) else {
                        return false
                    }
                } else if !maySwitch(snapshot) {
                    return false
                }
                routeBeforeQuit = snapshot.route
                committing(true)
                return true
            }
            if closed == .closed { break }
            committing(false)
            guard eligible() else { throw CancellationError() }
            if poll.locked && lockRetries > 0 {
                lockRetries -= 1
            } else if closed != .busy {
                throw Issue.busy
            }
            try await desktop.pause()
        }
        guard let change = prepared else { throw Issue.provider }
        committing(true)
        var applied = false
        do {
            guard eligible(), desktop.state() == .closed, desktop.released() else { throw Issue.busy }
            if let recovery, !recovery.retainEligible() {
                throw Issue.busy
            }
            // Only the last local route can select the foreground. The queue wake URLs never navigate.
            var route: Route?
            if let source {
                // Desktop may flush queued input during normal quit. Keep the original login in that case.
                guard let snapshot = try? OwnerSnapshot.read(home),
                    source.owner.map({ snapshot.matches($0.id) }) ?? true,
                    recovery != nil || maySwitch(snapshot)
                else { throw Issue.busy }
                route = recovery == nil ? snapshot.route.map { Route(thread: $0) } : navigation(snapshot)
            }
            try install(change)
            applied = true
            let result = try await open(target, route)
            try db.select(target.id)
            return result
        } catch {
            if desktop.state() == .closed, desktop.released() {
                if applied {
                    var reverse = change.reversed
                    let refreshed = try QuotaSession.loginFile(at: home)
                    if refreshed != change.incoming {
                        guard refreshed != nil else { throw Issue.login }
                        try await AppServer(executable: quota.cli, home: home, accountOnly: true).run(
                            timeout: .seconds(15)
                        ) {
                            try target.matches(await $0.call("account/read", ["refreshToken": false]))
                        }
                        reverse.outgoing = refreshed
                    }
                    try install(reverse)
                }
                if let source { _ = try await open(source.owner, nil) }
            }
            throw error
        }
    }

    func resume(_ recovery: Recovery, in session: DesktopSession, chinese: Bool) async -> (
        ids: [String: String], failed: Bool
    ) {
        guard let target = session.owner else { return ([:], true) }
        let writer = AppServer(executable: quota.cli, home: desktop.home)
        var unsent = recovery.turns.map {
            ContinuationQueue(threadID: $0.threadID, turnID: $0.turnID, chinese: chinese)
        }[...]
        var waiting = ArraySlice<ContinuationQueue>()
        var confirmed = [String: String]()
        var failed = false

        let permitted: @MainActor @Sendable (ContinuationQueue, Bool) throws -> Bool = { ticket, queued in
            guard self.db.current == target, self.desktop.state() == .running(session.process),
                self.discover(session.process) == session
            else { throw Issue.identity }
            let turn = FailedTurn(threadID: ticket.threadID, turnID: ticket.turnID)
            return recovery.eligible(turn, checkServer: !queued)
        }
        let wake: @MainActor @Sendable (ContinuationQueue) async throws -> Bool = { ticket in
            guard try permitted(ticket, true) else { return false }
            try await self.desktop.wake(session, Route(thread: ticket.threadID))
            return true
        }
        let advance: @MainActor @Sendable () -> Void = {
            let item = unsent.removeFirst()
            // Desktop may have consumed the item before the explicit wake.
            if item.needsReceipt { waiting.append(item) }
        }
        let record: @MainActor @Sendable (ContinuationQueue, ContinuationQueue.Receipt) -> Void = { item, receipt in
            switch receipt {
            case .confirmed(let id): confirmed[item.threadID] = id
            case .pending: failed = true
            case .superseded: break
            }
        }
        let acknowledge: @MainActor @Sendable (ContinuationQueue.Receipt) -> Void = { receipt in
            record(waiting.removeFirst(), receipt)
        }
        let awaiting: @MainActor @Sendable () -> ContinuationQueue? = { waiting.first }

        // Wake every eligible thread before waiting for any history receipt.
        while !unsent.isEmpty || !waiting.isEmpty {
            let remaining = unsent
            do {
                try await writer.run(timeout: .seconds(20)) { client in
                    for ticket in remaining {
                        if try await permitted(ticket, false),
                            try await client.enqueueContinuation(ticket, for: target)
                        {
                            if try await !wake(ticket) { try await client.removeContinuation(ticket) }
                        }
                        await advance()
                    }
                    let deadline = ContinuousClock.now.advanced(by: .seconds(8))
                    while let ticket = await awaiting() {
                        let receipt = try await client.receipt(for: ticket)
                        switch receipt {
                        case .confirmed: await acknowledge(receipt)
                        case .superseded:
                            try await client.removeContinuation(ticket)
                            await acknowledge(receipt)
                        case .pending:
                            if ContinuousClock.now < deadline {
                                try await Task.sleep(for: .milliseconds(100))
                            } else {
                                await acknowledge(try await client.reconcile(ticket))
                            }
                        }
                    }
                }
            } catch {
                // Reconcile only the ambiguous item on a fresh client. Never submit it again.
                guard let ticket = unsent.popFirst() ?? waiting.popFirst() else { break }
                guard ticket.needsReceipt else { failed = true; continue }
                let receipt = try? await writer.run(timeout: .seconds(10)) { client in
                    try await client.reconcile(ticket)
                }
                record(ticket, receipt ?? .pending)
            }
        }
        return (confirmed, failed)
    }

    private func open(_ owner: QuotaLink?, _ route: Route?) async throws -> DesktopSession {
        guard desktop.state() == .closed, desktop.released() else { throw Issue.busy }
        let pid = try await desktop.launch(desktop.home, route)
        var started: DesktopProcess?
        for _ in 0..<100 {
            switch desktop.state() {
            case .closed: throw Issue.provider
            case .unknown: break
            case .running(let app):
                guard app.pid == pid, started == nil || started == app else { throw Issue.provider }
                started = app
                if let session = discover(app), session.owner == owner {
                    return session
                }
            }
            try await desktop.pause()
        }
        // Only a verified instance opened by this operation is eligible for rollback.
        if let started, let owner, desktop.state() == .running(started),
            let failed = discover(started), failed.owner != owner,
            let snapshot = try? OwnerSnapshot.read(desktop.home), !snapshot.queued
        {
            _ = try await desktop.close(failed) { self.discover(started) == failed }
        }
        throw Issue.provider
    }
}
