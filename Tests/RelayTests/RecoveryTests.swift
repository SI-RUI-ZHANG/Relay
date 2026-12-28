import Foundation
import Testing
@testable import Relay

@MainActor @Suite(.serialized)
struct RecoveryTests {
    enum Scenario: CaseIterable {
        case ordinary, english, earlyConsumption, cancelledWake, busy, delayedUser, newerTurn, disabled, manual,
            noQuota, alreadyQueued, failedWake,
            failedLaunch, lostReply, observed,
            simultaneous, staggered, selecting, duringClose, superseded, queuedSibling, frontendQueue,
            partial, writerExit, alreadyHandled, cancelGroup, newerFailure, observedBatch, routeBusy, allStale,
            sameText, consumedThenError, lateRoute, lateDestination, lateHuman, missedDispatch,
            reorderWhileBusy, reorderObservedBatch, statusAtWake
    }

    private static let multiple: Set<Scenario> = [
        .earlyConsumption, .cancelledWake, .simultaneous, .staggered, .selecting, .duringClose, .superseded,
        .queuedSibling, .frontendQueue,
        .reorderObservedBatch, .partial, .writerExit, .alreadyHandled, .cancelGroup, .newerFailure, .observedBatch,
        .routeBusy, .allStale,
        .sameText, .consumedThenError, .lateRoute, .lateDestination, .lateHuman, .missedDispatch,
    ]

    @Test(arguments: Scenario.allCases)
    func menuRecoversOnce(_ scenario: Scenario) async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try TurnFiles(root)
        try fixture.seed()
        let multiple = Self.multiple.contains(scenario)
        let reorder = scenario == .reorderWhileBusy || scenario == .reorderObservedBatch
        let observed = scenario == .observed || scenario == .observedBatch || scenario == .reorderObservedBatch
        let first = fixture.turn
        let second = TurnFiles.fast
        let third = FailedTurn(threadID: UUID().uuidString.lowercased(), turnID: "01a2b670-6dba-7001-9e01-01234567890a")
        let failed = multiple ? [first, second, third] : [first]
        let front = UUID().uuidString.lowercased()
        for turn in failed.dropFirst() {
            try fixture.write(
                fixture.state,
                "INSERT INTO threads SELECT '\(turn.threadID)',rollout_path,history_mode,thread_source,archived,attached_thread_parent_id FROM threads LIMIT 1"
            )
            try fixture.write(
                fixture.history,
                """
                INSERT INTO thread_turns VALUES ('\(turn.threadID)','\(turn.turnID)','\(turn.turnID)',1798357151,NULL,'inProgress',NULL,1)
                """)
        }
        if !observed { try fixture.write(fixture.history, fixture.failure) }
        let shared = fixture.reader.home
        let activityFile = shared.appending(path: "sqlite/codex.db")
        if observed {
            try fixture.write(activityFile, "PRAGMA journal_mode=WAL; DELETE FROM active_chat_turns;")
        }
        let cli = root.appending(path: "mock")
        let script = #"""
            #!/usr/bin/python3 -B
            import os, json, sys
            from pathlib import Path
            here = Path.cwd()
            shared = Path(os.environ['CODEX_SQLITE_HOME'])
            root = here.parent
            name = (here/'auth.json').read_text()
            if name=='C' and (shared/'verified').exists():
                with (shared/'writers').open('a') as out:print('start',file=out)
            user = 'test-'+name
            space = 'space-'+name
            for line in sys.stdin:
                q=json.loads(line)
                method=q['method']
                if method=='initialized':continue
                if method=='initialize':result={}
                elif method=='config/read':result={'config':{'cli_auth_credentials_store':'file'}}
                elif method=='account/read':
                    result=dict(account=dict(type='chatgpt',email='demo@example.invalid'),userId=user,workspaceRouting=dict(chatgptAccountId=space))
                elif method=='account/rateLimits/read':
                    empty = name=='B' and not (root/'all-eligible').exists()
                    empty = empty or (name=='A' and (root/'source-empty').exists())
                    used=100 if empty or (root/'exhausted').exists() else 22
                    result={'accountId':space,'ordinaryUsageAllowed':used<100,'rateLimits':{'primary':{'usedPercent':used}}}
                else:
                    assert name=='C' and (shared/'verified').exists()
                    params=q['params']
                    thread=params['threadId']
                    pending=shared/('queue-'+thread)
                    if method=='thread/turns/list':
                        tid=(shared/('turn-'+thread)).read_text()
                        record=shared/('history-'+thread)
                        if params['itemsView']=='summary' and record.exists():
                            item = json.loads(record.read_text())
                            result={'data':[dict(id=item.get('turn','success-'+thread),items=[dict(type='userMessage',clientId=item['clientUserMessageId'],content=item['input'])])]}
                        else:
                            result={'data':[dict(id=tid,rootTurnId=tid,status='failed',completedAt=1798357151,error=dict(codexErrorInfo='usageLimitExceeded'))]}
                    elif method=='thread/queue/list':
                        result=dict(data=[json.loads(pending.read_text())] if pending.exists() else [],nextCursor=None)
                    elif method=='thread/queue/add':
                        assert not pending.exists()
                        item = {'id':'server-id','clientUserMessageId':params['clientUserMessageId'],'input':params['input']}
                        pending.write_text(json.dumps(item))
                        with (shared/'adds').open('a') as log: print(thread,params['input'][0]['text'],file=log)
                        if (root/('lost-'+thread)).exists():sys.exit(0)
                        if (root/('consumed-'+thread)).exists():
                            pending.unlink()
                            (shared/('history-'+thread)).write_text(json.dumps(dict(item,turn=(root/('consumed-'+thread)).read_text())))
                        result={'queuedSubmission':item}
                    elif method=='thread/queue/delete':
                        assert params['queuedSubmissionId']=='server-id'
                        pending.unlink()
                        result={'deleted':True}
                    else: raise AssertionError(method)
                print(json.dumps(dict(id=q['id'],result=result)),flush=True)
            """#
        try LocalFiles.write(Data(script.utf8), at: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let quota = QuotaSession(root: root, cli: cli)
        let db = try Accounts(root: root)
        let a = try usageLink("A"), b = try usageLink("B"), c = try usageLink("C")
        let source = DesktopProcess(pid: 7001, launch: fixture.reader.since)
        let target = DesktopProcess(pid: 7002, launch: Date(timeIntervalSince1970: 1798357151))
        let repeated = FailedTurn(threadID: first.threadID, turnID: "01a2b670-6dc0-7001-9e01-01234567890a")
        let reader = NativeTurns(
            home: shared, profile: fixture.reader.profile, accountID: a.id, since: source.launch)
        var app = DesktopState.running(source)
        let directory = shared
        var events = [String]()
        var busy = [.busy, .manual, .delayedUser, .staggered, .cancelGroup, .allStale, .superseded, .newerFailure]
            .contains(scenario)
        func queue(_ id: String) -> URL { shared.appending(path: "queue-" + id) }
        var wakes = [String]()
        let log = shared.appending(path: "adds")
        let thread = fixture.turn.threadID
        let text = scenario == .english ? "Continue" : "继续"
        func put(_ value: String, _ file: URL) throws { try LocalFiles.write(Data(value.utf8), at: file) }
        func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
        for link in [a, b, c] {
            try db.add(link)
            let home = quota.location(link.folder)
            try LocalFiles.directory(home)
            let name = String(link.user.suffix(1))
            try put(name, home.appending(path: "auth.json"))
        }
        func mark(_ link: QuotaLink) throws {
            let hash = try #require(OwnerSnapshot.digest(link.id))
            try LocalFiles.save(
                ["electron-renderer-content-owner": hash], at: shared.appending(path: ".codex-global-state.json"))
        }
        try mark(a)
        try put("A", shared.appending(path: "auth.json"))
        for turn in failed { try put(turn.turnID, shared.appending(path: "turn-" + turn.threadID)) }
        if multiple {
            let digest = try #require(OwnerSnapshot.digest(a.id))
            let snapshot: [String: Any] = [
                "electron-renderer-content-owner": digest,
                "electron-owner-atoms:" + digest: ["desktop-last-route-v1": ["route": "/local/" + front]],
                "queued-follow-ups": scenario == .frontendQueue ? [thread: ["pending"]] : [:],
            ]
            try LocalFiles.write(
                JSONSerialization.data(withJSONObject: snapshot), at: shared.appending(path: ".codex-global-state.json")
            )
        }
        if [.queuedSibling, .routeBusy].contains(scenario) {
            let pending = scenario == .routeBusy ? front : thread
            try fixture.write(
                shared.appending(path: "queue_1.sqlite"),
                "CREATE TABLE queued_items(thread_id TEXT); INSERT INTO queued_items VALUES('\(pending)');")
        }
        if reorder { try put("", root.appending(path: "all-eligible")) }
        if scenario == .statusAtWake { try put("", root.appending(path: "source-empty")) }
        if scenario == .noQuota { try put("", root.appending(path: "exhausted")) }
        if scenario == .earlyConsumption { try put(repeated.turnID, root.appending(path: "consumed-" + thread)) }
        if scenario == .lostReply || scenario == .writerExit { try put("", root.appending(path: "lost-" + thread)) }
        if [.alreadyQueued, .alreadyHandled, .queuedSibling].contains(scenario) {
            try put(#"{"id":"other","input":[]}"#, queue(thread))
        }
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let menu = MenuModel(english: scenario == .english, defaults: defaults)
        var publishedRemaining: Int?
        if scenario == .statusAtWake {
            menu.onChange = { [weak menu] in publishedRemaining = menu?.remaining }
        }
        let desktop = Desktop(
            state: { app }, check: { _, _ in busy ? .busy : .clear },
            quit: { p, profile in
                #expect(!busy && p == source && profile == shared && menu.displayedID == a.id)
                if scenario == .duringClose { menu.recover(third, reader: reader) }
                if scenario == .lateRoute {
                    let key = try #require(OwnerSnapshot.digest(a.id))
                    let updated: JSON = [
                        "electron-renderer-content-owner": .string(key),
                        "electron-owner-atoms:" + key: ["desktop-last-route-v1": .string("/local/" + front)],
                        "queued-follow-ups": [front: ["message"]],
                    ]
                    try LocalFiles.save(updated, at: shared.appending(path: ".codex-global-state.json"))
                }
                app = .closed
                events.append("quit")
                return true
            },
            launch: { profile, route in
                #expect(app == .closed && read(log) == nil)
                try #require(profile == shared)
                let id = try #require(read(shared.appending(path: "auth.json")))
                if id == "A" {
                    try mark(a)
                    app = .running(source)
                    events.append("rollback")
                    return source.pid
                }
                #expect(route?.thread == (multiple && ![.routeBusy, .lateRoute].contains(scenario) ? front : nil))
                events.append(id)
                if scenario == .failedLaunch { throw Relay.Issue.provider }
                try mark(id == "C" ? c : b)
                app = .running(target)
                try put("", shared.appending(path: "verified"))
                return target.pid
            },
            wake: { connection, route in
                #expect(connection.owner == c && db.current == c && menu.selected == c.id)
                #expect(read(queue(route.thread)) != nil)
                if scenario == .statusAtWake {
                    // The menu bar should reflect the verified owner even before a history receipt.
                    #expect(menu.remaining == 78)
                    #expect(publishedRemaining == menu.remaining)
                    #expect(menu.active == nil && menu.switchLabel == "正在续接任务…")
                }
                wakes.append(route.thread)
                if scenario == .missedDispatch { return }
                if scenario == .earlyConsumption && route.thread == second.threadID {
                    let current = NativeTurns(
                        home: directory, profile: reader.profile, accountID: c.id, since: target.launch)
                    try fixture.write(
                        fixture.history,
                        "UPDATE thread_turns SET turn_id='\(repeated.turnID)',root_turn_id='\(repeated.turnID)',started_at=1798357151 WHERE thread_id='\(thread)'"
                    )
                    try #require(current.latestFailure(for: repeated))
                    menu.recover(repeated, reader: current)
                }
                if scenario == .cancelledWake && route.thread == thread { throw CancellationError() }
                if scenario == .failedWake || (scenario == .partial && route.thread == thread) {
                    throw Relay.Issue.provider
                }
                let history = shared.appending(path: "history-" + route.thread)
                try FileManager.default.moveItem(at: queue(route.thread), to: history)
                if route.thread == thread {
                    switch scenario {
                    case .consumedThenError: throw Relay.Issue.provider
                    case .sameText:
                        try put(
                            #"{"clientUserMessageId":"human","input":[{"type":"text","text":"继续","text_elements":[]}]}"#,
                            history)
                    case .lateDestination:
                        let key = try #require(OwnerSnapshot.digest(c.id))
                        let update: JSON = [
                            "electron-renderer-content-owner": .string(key),
                            "queued-follow-ups": [second.threadID: ["human"]],
                        ]
                        try LocalFiles.save(update, at: directory.appending(path: ".codex-global-state.json"))
                    case .lateHuman:
                        try fixture.write(
                            fixture.history,
                            "UPDATE thread_turns SET status='completed' WHERE thread_id='\(second.threadID)'")
                    default: break
                    }
                }
            },
            pause: {
                if scenario == .selecting && menu.requested == c.id {
                    menu.recover(second, reader: reader)
                    menu.recover(third, reader: reader)
                }
                try await Task.sleep(for: .milliseconds(1))
            },
            attached: { app == .running($0) && directory == $1 }, home: shared, userData: reader.profile)
        menu.configure(db, quota: quota, desktop: desktop)
        #expect(menu.selected == a.id)
        if reorder || scenario == .statusAtWake {
            busy = reorder
            menu.panelOpen = true
            await menu.refreshActivity()
            for _ in 0..<500 where menu.refreshing != nil { try await Task.sleep(for: .milliseconds(10)) }
            try #require(menu.refreshing == nil && menu.enabled && !menu.blocked)
            if scenario == .statusAtWake { try #require(publishedRemaining == 0) }
        }
        menu.autoResume = scenario != .disabled
        if scenario == .newerTurn { try fixture.write(fixture.history, "UPDATE thread_turns SET status='completed'") }
        if observed {
            try fixture.write(
                activityFile,
                "INSERT INTO active_chat_turns VALUES('\(reader.profile.path)','test-A','space-A','\(thread)','desktop',\(fixture.stamp))"
            )
            if multiple {
                for item in failed.dropFirst() {
                    try fixture.write(
                        activityFile,
                        "INSERT INTO active_chat_turns VALUES('\(reader.profile.path)','test-A','space-A','\(item.threadID)','desktop',1798357151500)"
                    )
                }
            }
            try await Task.sleep(for: .milliseconds(150))
            try fixture.write(fixture.history, fixture.failure)
            try fixture.write(activityFile, "DELETE FROM active_chat_turns")
            for _ in 0..<300 where menu.lookup == nil && menu.selection == nil && events.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
        } else {
            for _ in 0..<2 {
                menu.recover(first, reader: reader)
                if multiple && ![.staggered, .selecting].contains(scenario) {
                    menu.recover(second, reader: reader)
                    if scenario != .duringClose { menu.recover(third, reader: reader) }
                }
            }
        }
        if busy {
            try await Task.sleep(for: .milliseconds(20))
            #expect(events.isEmpty && menu.selected == a.id)
            if scenario == .staggered {
                menu.recover(second, reader: reader)
                try await Task.sleep(for: .milliseconds(15))
                menu.recover(third, reader: reader)
            }
            if scenario == .superseded {
                try fixture.write(
                    fixture.history, "UPDATE thread_turns SET status='completed' WHERE thread_id='\(thread)'")
            }
            if scenario == .newerFailure {
                let replacement = FailedTurn(threadID: thread, turnID: "01a2b670-6dc0-7001-9e01-01234567890a")
                try fixture.write(
                    fixture.history,
                    "UPDATE thread_turns SET turn_id='\(replacement.turnID)',root_turn_id='\(replacement.turnID)',started_at=1798357151 WHERE thread_id='\(thread)'"
                )
                try put(replacement.turnID, shared.appending(path: "turn-" + thread))
                menu.recover(replacement, reader: reader)
            }
            if scenario == .allStale {
                try fixture.write(fixture.history, "UPDATE thread_turns SET status='interrupted'")
            }
            if scenario == .manual || scenario == .cancelGroup { menu.choose(menu.rows[1]) }
            if scenario == .delayedUser { menu.autoResume = false }
            if reorder {
                try #require(menu.lookup != nil && menu.active == a.id)
                menu.reorder(b.id, to: 2)
                #expect(menu.rows.map(\.id) == [a.id, c.id, b.id])
                #expect(menu.autoResume && menu.selected == a.id)
            }
            busy = false
        }
        await menu.lookup?.value
        await menu.selection?.value
        if scenario == .earlyConsumption { #expect(menu.lookup == nil && menu.selection == nil) }
        let adds = (read(log) ?? "").split(separator: "\n").map(String.init)
        switch scenario {
        case .disabled, .noQuota, .delayedUser, .newerTurn, .allStale:
            #expect(events.isEmpty && adds.isEmpty && db.current == a)
        case .manual, .cancelGroup:
            #expect(events == ["quit", "B"] && db.current == b && adds.isEmpty)
        case .failedLaunch:
            #expect(events == ["quit", "C", "rollback"] && db.current == a && adds.isEmpty)
        case .alreadyQueued:
            #expect(adds.isEmpty)
        default:
            let skipFirst = [.superseded, .queuedSibling, .frontendQueue, .alreadyHandled].contains(scenario)
            let dropped = [.lostReply, .writerExit].contains(scenario)
            let skipSecond = [.lateHuman, .lateDestination].contains(scenario)
            let expected = failed.map(\.threadID).filter {
                (!skipFirst || $0 != thread) && (!skipSecond || $0 != second.threadID)
            }
            #expect(events == ["quit", "C"] && menu.selected == c.id && db.current == c)
            #expect(adds.sorted() == expected.map { $0 + " " + text }.sorted())
            #expect(
                wakes.sorted()
                    == expected.filter { !(dropped || scenario == .earlyConsumption) || $0 != thread }.sorted())
            for id in expected { #expect(read(queue(id)) == nil) }
            if scenario == .missedDispatch { #expect(read(shared.appending(path: "writers")) == "start\n") }
            #expect(
                (menu.notice != nil)
                    == (dropped || scenario == .failedWake || scenario == .cancelledWake || scenario == .missedDispatch
                        || scenario == .partial))
        }
        if [.alreadyQueued, .alreadyHandled, .queuedSibling].contains(scenario) {
            #expect(read(queue(thread)) == #"{"id":"other","input":[]}"#)
        }
        #expect(await menu.prepareToQuit())
    }
}
