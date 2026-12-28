import Foundation
import os

/// Keep one ticket per observed failure through launch or rollback. The server
/// accepts duplicate clientUserMessageId values, even with identical input.
struct ContinuationQueue: Sendable {
    let threadID: String
    let turnID: String
    let chinese: Bool
    fileprivate let clientID = JSON.string(UUID().uuidString.lowercased())
    fileprivate enum State: Sendable { case fresh, submitting, accepted(String), withdrawn }
    fileprivate let state = OSAllocatedUnfairLock(initialState: State.fresh)

    init(threadID: String, turnID: String, chinese: Bool) {
        self.threadID = threadID
        self.turnID = turnID
        self.chinese = chinese
    }

    fileprivate var input: JSON {
        [["type": "text", "text": chinese ? "继续" : "Continue", "text_elements": []]]
    }

    var needsReceipt: Bool {
        switch state.withLock({ $0 }) {
        case .fresh, .withdrawn: return false
        case .submitting, .accepted: return true
        }
    }

    enum Receipt: Sendable { case pending, superseded, confirmed(String) }

    fileprivate func claim() -> Bool {
        state.withLock { value in
            guard case .fresh = value else { return false }
            value = .submitting
            return true
        }
    }

    fileprivate func owns(_ item: JSON) -> Bool {
        guard item["clientUserMessageId"] == clientID, item["input"] == input else { return false }
        switch state.withLock({ $0 }) {
        case .fresh, .withdrawn: return false
        case .submitting: return true  // The add reply may have been lost.
        case .accepted(let id): return item["id"].text == id
        }
    }
}

extension QuotaRPC {
    private func queuePage(_ threadID: String, cursor: String? = nil) async throws -> (items: [JSON], next: String?) {
        guard !threadID.isEmpty else { throw Issue.provider }
        var params: [String: JSON] = ["threadId": .string(threadID), "limit": 1]
        if let cursor { params["cursor"] = .string(cursor) }
        let page = try await call("thread/queue/list", .object(params))
        guard let items = page["data"].items, let next = page.dictionary?["nextCursor"],
            next == .null || next.nonempty != nil
        else { throw Issue.provider }
        return (items, next.text)
    }

    func queueIsEmpty(threadID: String) async throws -> Bool {
        let page = try await queuePage(threadID)
        return page.items.isEmpty && page.next == nil
    }

    private func latestFailure(_ q: ContinuationQueue) async throws -> Bool {
        let page = try await call(
            "thread/turns/list",
            ["threadId": .string(q.threadID), "limit": 1, "sortDirection": "desc", "itemsView": "notLoaded"])
        guard let turns = page["data"].items, turns.count == 1, let turn = turns.first else { return false }
        return turn["id"].text == q.turnID && turn["rootTurnId"].text == q.turnID
            && turn["completedAt"].date != nil && turn["status"] == "failed"
            && turn["error"]["codexErrorInfo"] == "usageLimitExceeded"
    }

    /// Use a fresh, unloaded client after the old owner exits. Only true admits
    /// a wake. After an error, reconcile the same ticket on a fresh client.
    func enqueueContinuation(_ q: ContinuationQueue, for target: QuotaLink) async throws -> Bool {
        guard !q.threadID.isEmpty, !q.turnID.isEmpty, !q.needsReceipt else { return false }
        try target.matches(await call("account/read", ["refreshToken": false]))
        guard try await latestFailure(q), try await queueIsEmpty(threadID: q.threadID) else { return false }
        try Task.checkCancellation()
        guard q.claim() else { return false }
        let result = try await call(
            "thread/queue/add", ["threadId": .string(q.threadID), "clientUserMessageId": q.clientID, "input": q.input])
        let added = result["queuedSubmission"]
        guard let id = added["id"].nonempty, q.owns(added) else { throw Issue.provider }
        q.state.withLock { $0 = .accepted(id) }

        try target.matches(await call("account/read", ["refreshToken": false]))
        let current = try await latestFailure(q)
        let page = try await queuePage(q.threadID)
        guard current, page.next == nil, page.items.count == 1, let item = page.items.first, q.owns(item) else {
            try await removeContinuation(q)
            return false
        }
        return true
    }

    // A queue can empty before history is committed, or because the user deleted an item.
    func receipt(for ticket: ContinuationQueue) async throws -> ContinuationQueue.Receipt {
        let page = try await call(
            "thread/turns/list",
            ["threadId": .string(ticket.threadID), "limit": 1, "sortDirection": "desc", "itemsView": "summary"])
        guard let turn = page["data"].items?.first, let id = turn["id"].nonempty, id != ticket.turnID,
            let input = turn["items"].items?.first(where: { $0["type"] == "userMessage" })
        else { return .pending }
        guard input["clientId"] == ticket.clientID, input["content"] == ticket.input else { return .superseded }
        return .confirmed(id)
    }

    func reconcile(_ ticket: ContinuationQueue) async throws -> ContinuationQueue.Receipt {
        try await removeContinuation(ticket)
        guard ticket.needsReceipt else { return .pending }
        for delay in [0, 50, 150] {
            if delay != 0 { try await Task.sleep(for: .milliseconds(delay)) }
            let result = try await receipt(for: ticket)
            if case .pending = result { continue }
            return result
        }
        return .pending
    }

    /// Respect edits and remove by server ID, even if a user submission arrived first.
    func removeContinuation(_ q: ContinuationQueue) async throws {
        var cursor: String?
        var seen = Set<String>()
        repeat {
            let page = try await queuePage(q.threadID, cursor: cursor)
            if let item = page.items.first(where: q.owns) {
                guard let id = item["id"].nonempty else { throw Issue.provider }
                let result = try await call(
                    "thread/queue/delete", ["threadId": .string(q.threadID), "queuedSubmissionId": .string(id)])
                guard result["deleted"] == true else { throw Issue.provider }
                q.state.withLock { $0 = .withdrawn }
                return
            }
            cursor = page.next
            if let cursor, !seen.insert(cursor).inserted { throw Issue.provider }
        } while cursor != nil
    }
}
