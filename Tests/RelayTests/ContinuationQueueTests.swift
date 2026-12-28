import Foundation
import Testing
@testable import Relay

private final class QueueFixture: QuotaRPC {
    let ticket: ContinuationQueue
    let target: QuotaLink
    var account: JSON = [
        "account": ["email": "test@example.invalid", "type": "chatgpt"],
        "userId": "user-b", "workspaceRouting": ["chatgptAccountId": "space-b"],
    ]
    var turn: JSON = [
        "id": "failed-turn", "rootTurnId": "failed-turn", "status": "failed", "completedAt": 123,
        "error": ["codexErrorInfo": "usageLimitExceeded"],
    ]
    var items: [JSON] = []
    var calls: [String] = []
    var afterAdd: (QueueFixture) throws -> Void = { _ in }
    var pageOverride: JSON?
    var refuseDelete = false
    let user: JSON = [
        "id": "user", "clientUserMessageId": "user-message",
        "input": [["type": "text", "text": "继续", "text_elements": []]],
    ]

    init(chinese: Bool = true, threadID: String = "thread", turnID: String = "failed-turn") throws {
        ticket = ContinuationQueue(threadID: threadID, turnID: turnID, chinese: chinese)
        target = try QuotaLink(profile: account, folder: UUID())
    }

    func call(_ method: String, _ params: JSON) async throws -> JSON {
        calls.append(method)
        let thread = JSON.string(ticket.threadID)
        if method != "account/read" { #expect(params["threadId"] == thread) }
        switch method {
        case "account/read":
            #expect(params == ["refreshToken": false])
            return account
        case "thread/turns/list":
            #expect(params == ["threadId": thread, "limit": 1, "sortDirection": "desc", "itemsView": "notLoaded"])
            return ["data": [turn]]
        case "thread/queue/list":
            #expect(params["limit"] == 1)
            if let pageOverride { return pageOverride }
            let start = Int(params["cursor"].text ?? "0") ?? 0
            let next: JSON = start + 1 < items.count ? .string(String(start + 1)) : .null
            return ["data": .array(Array(items.dropFirst(start).prefix(1))), "nextCursor": next]
        case "thread/queue/add":
            let client = params["clientUserMessageId"]
            #expect(UUID(uuidString: client.text ?? "") != nil)
            let input: JSON = [["type": "text", "text": ticket.chinese ? "继续" : "Continue", "text_elements": []]]
            #expect(params == ["threadId": thread, "clientUserMessageId": client, "input": input])
            let added: JSON = [
                "id": "relay", "clientUserMessageId": client, "input": input, "responsesapiClientMetadata": .null,
            ]
            items.append(added)
            try afterAdd(self)
            return ["queuedSubmission": added]
        case "thread/queue/delete":
            #expect(params == ["threadId": thread, "queuedSubmissionId": "relay"])
            guard !refuseDelete, let i = items.firstIndex(where: { $0["id"] == params["queuedSubmissionId"] })
            else { return ["deleted": false] }
            items.remove(at: i)
            return ["deleted": true]
        default:
            Testing.Issue.record("Unexpected method \(method)")
            throw Relay.Issue.provider
        }
    }

    func submit() async throws -> Bool { try await enqueueContinuation(ticket, for: target) }
}

@Test(arguments: [true, false]) func continuationQueueWritesOneTextAndNeverStartsTheThread(chinese: Bool) async throws {
    let rpc = try QueueFixture(chinese: chinese)
    #expect(try await rpc.submit())
    #expect(
        rpc.calls == [
            "account/read", "thread/turns/list", "thread/queue/list", "thread/queue/add",
            "account/read", "thread/turns/list", "thread/queue/list",
        ])
    rpc.items = []  // Even after the owner consumes it, the same ticket cannot submit again.
    let copy = rpc.ticket
    #expect(try await !rpc.enqueueContinuation(copy, for: rpc.target))
    try await rpc.removeContinuation(copy)
    #expect(rpc.calls.filter { $0 == "thread/queue/add" }.count == 1)
    #expect(!rpc.calls.contains("thread/queue/delete"))
}

@Test func continuationQueueRequiresLatestTypedRootFailure() async throws {
    let changes: [JSON] = [
        ["status": "interrupted"], ["status": "inProgress"], ["status": "completed"],
        ["rootTurnId": "parent"], ["rootTurnId": .null], ["id": "later", "rootTurnId": "later"],
        ["completedAt": .null], ["error": ["message": "usageLimitExceeded", "codexErrorInfo": "other"]],
    ]
    for change in changes {
        let rpc = try QueueFixture()
        rpc.turn = .object(rpc.turn.dictionary!.merging(change.dictionary!) { _, value in value })
        #expect(try await !rpc.submit())
        #expect(!rpc.calls.contains("thread/queue/add"))
    }
}

@Test func continuationQueueKeepsExistingUserInputAndRejectsIncompletePages() async throws {
    let rpc = try QueueFixture()
    #expect(try await rpc.queueIsEmpty(threadID: "thread"))
    rpc.items = [rpc.user]
    #expect(try await !rpc.queueIsEmpty(threadID: "thread"))
    #expect(try await !rpc.submit())
    #expect(rpc.items == [rpc.user])
    #expect(!rpc.calls.contains("thread/queue/add"))
    rpc.pageOverride = ["data": [], "nextCursor": "next"]
    #expect(try await !rpc.queueIsEmpty(threadID: "thread"))
    for invalid: JSON in [["data": []], ["data": [], "nextCursor": 1], ["nextCursor": .null]] {
        rpc.pageOverride = invalid
        await #expect(throws: Relay.Issue.provider) { try await rpc.queueIsEmpty(threadID: "thread") }
    }
    rpc.pageOverride = ["data": [rpc.user], "nextCursor": "stuck"]
    await #expect(throws: Relay.Issue.provider) { try await rpc.removeContinuation(rpc.ticket) }
}

@Test(arguments: [0, 1]) func continuationQueueYieldsToUserRacingAdd(index: Int) async throws {
    let rpc = try QueueFixture()
    rpc.afterAdd = { $0.items.insert($0.user, at: index) }
    #expect(try await !rpc.submit())
    #expect(rpc.items == [rpc.user])
    #expect(rpc.calls.filter { $0 == "thread/queue/delete" }.count == 1)
}

@Test func continuationQueueRechecksTurnAndIdentity() async throws {
    let changed = try QueueFixture()
    changed.afterAdd = { $0.turn = ["id": "later", "status": "completed"] }
    #expect(try await !changed.submit())
    #expect(changed.items.isEmpty)
    let before = try QueueFixture()
    before.account = .null
    await #expect(throws: Relay.Issue.identity) { try await before.submit() }
    #expect(before.calls == ["account/read"])
    let after = try QueueFixture()
    after.afterAdd = { $0.account = .null }
    await #expect(throws: Relay.Issue.identity) { try await after.submit() }
    try await after.removeContinuation(after.ticket)
    #expect(after.items.isEmpty)
}

@Test func continuationQueueReconcilesLostReplyOnFreshReaderWithoutRetry() async throws {
    let writer = try QueueFixture()
    writer.afterAdd = { _ in throw Relay.Issue.unavailable }
    await #expect(throws: Relay.Issue.unavailable) { try await writer.submit() }
    let reader = try QueueFixture()
    reader.items = [reader.user] + writer.items
    #expect(try await !reader.enqueueContinuation(writer.ticket, for: writer.target))
    try await reader.removeContinuation(writer.ticket)
    try await reader.removeContinuation(writer.ticket)
    #expect(reader.items == [reader.user])
    #expect(!reader.calls.contains("thread/queue/add"))
    #expect(reader.calls.filter { $0 == "thread/queue/delete" }.count == 1)
}

@Test func continuationQueueRollbackRequiresExactReceiptAndUneditedContent() async throws {
    let rpc = try QueueFixture()
    #expect(try await rpc.submit())
    let original = rpc.items[0]
    var edited = original.dictionary!
    edited["input"] = [["type": "text", "text": "Edited", "text_elements": []]]
    var other = original.dictionary!
    other["id"] = "different-server-id"
    rpc.items = [.object(other), .object(edited), rpc.user]
    try await rpc.removeContinuation(rpc.ticket)
    #expect(!rpc.calls.contains("thread/queue/delete"))
    rpc.items = [rpc.user, original]
    rpc.refuseDelete = true
    await #expect(throws: Relay.Issue.provider) { try await rpc.removeContinuation(rpc.ticket) }
    #expect(rpc.items == [rpc.user, original])
    rpc.refuseDelete = false
    try await rpc.removeContinuation(rpc.ticket)
    #expect(rpc.items == [rpc.user])
}
