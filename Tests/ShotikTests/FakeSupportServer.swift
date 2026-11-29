// A minimal in-memory Shotik support server: the routes of server/src/support.ts that the client uses, with the same
// answer shapes (conversations, messages with meta.localId echoed, founderUnread, attachments rewritten to signed paths,
// v1.1 config with offers as the device sees them (a label only), events kept as founder-only author "event" rows,
// ratings, and the erase of Delete my data).

import Foundation
@testable import ShotikCore

final class FakeSupportServer: @unchecked Sendable {
    var offline = false
    var forced: [String: Int] = [:]
    var conversations: [String: JSONObject] = [:]
    var messages: [String: [JSONObject]] = [:]
    var attachments: [String: JSONObject] = [:]
    var uploads = 0
    var identifies: [JSON] = []
    var pushTokens: [JSON] = []
    var reads: [String] = []
    var events: [JSON] = []
    var ratings: [String: JSON] = [:]
    // The user token of each POST /support/v1/erase that went through.
    var erased: [String] = []
    var widget: JSON = ["offers": ["too_expensive": ["kind": "chat", "label": "30% off"]], "offerEligible": true,
                        "review": ["moments": ["goal_reached": 2], "minDaysSinceInstall": 0, "maxPerYear": 3, "quietDaysAfterFriction": 7,
                                   "quietDaysAfterRefundOrCancel": 30],
                        "quietScreens": ["paywall"], "customActions": [["id": "restore_streak", "label": "Restore streak"]]]
    var clock: () -> Int
    private var n = 0

    init(clock: @escaping () -> Int) { self.clock = clock }

    func id(_ p: String) -> String {
        n += 1
        return p + String(n)
    }

    func conv(_ id: String) -> JSON { .object(conversations[id]!) }

    func handle(_ r: HTTPRequest) -> Result<HTTPResponse, Error> {
        if offline { return networkDown }
        let path = r.url.path
        for (k, code) in forced where path.hasSuffix(k) || path == k { return status(code) }
        let parts = path.split(separator: "/").map(String.init)
        let body = r.json
        switch (r.method, parts.count >= 3 ? parts[2] : "") {
        case ("POST", "identify"):
            identifies.append(body ?? .null)
            let uid = "su_" + (body?["userId"]?.string ?? body?["anonymousId"]?.string ?? "x")
            return ok(["user": ["id": .string(uid)], "userToken": .string(uid + ".sig"), "conversations": .array(conversations.values.map(JSON.object))])
        case ("GET", "config"):
            return ok(widget)
        case ("POST", "events"):
            events.append(body ?? .null)
            if let cid = body?["conversationId"]?.string {
                guard conversations[cid] != nil else { return status(404, "not found") }
                var meta = body?["data"]?.object ?? JSONObject()
                meta["kind"] = body?["kind"] ?? .null
                messages[cid, default: []].append(["id": .string(id("sm_")), "conversationId": .string(cid), "author": "event",
                                                   "body": body?["kind"] ?? "", "createdAt": .int(clock()), "meta": .object(meta), "deliveredAt": .null])
            }
            return ok(["ok": true])
        case ("POST", "erase"):
            erased.append(r.headers["x-shotik-user"] ?? "")
            conversations = [:]
            messages = [:]
            return ok(["ok": true, "conversations": 1, "messages": 2, "attachments": 0])
        case ("POST", "push-token"):
            pushTokens.append(body ?? .null)
            return ok(["ok": true])
        case ("POST", "attachments"):
            uploads += 1
            let aid = id("sa_")
            let a: JSONObject = ["id": .string(aid), "type": "image/jpeg", "size": 10, "width": 4, "height": 3, "path": .string("/support/v1/attachments/" + aid + "?s=sig")]
            attachments[aid] = a
            return ok(["attachment": .object(a)])
        case ("GET", "conversations") where parts.count == 3:
            return ok(["conversations": .array(conversations.values.map(JSON.object))])
        case ("POST", "conversations") where parts.count == 3:
            let cid = id("sc_")
            let m = addMessage(cid, body)
            conversations[cid]!["createdAt"] = .int(clock())
            conversations[cid]!["subject"] = .string(String((body?["body"]?.string ?? "").prefix(80)))
            return ok(["conversation": conv(cid), "message": .object(m)])
        case ("POST", "conversations") where parts.count == 5 && parts[4] == "messages":
            return ok(["message": .object(addMessage(parts[3], body))])
        case ("GET", "conversations") where parts.count == 5:
            let after = Int(r.url.query?.replacingOccurrences(of: "after=", with: "") ?? "0") ?? 0
            return ok(["messages": .array((messages[parts[3]] ?? []).filter { ($0["createdAt"]?.int ?? 0) > after && $0["author"] != "event" }.map(JSON.object))])
        case ("POST", "conversations") where parts.count == 5 && parts[4] == "read":
            reads.append(parts[3])
            return ok(["ok": true])
        case ("POST", "conversations") where parts.count == 5 && parts[4] == "rating":
            ratings[parts[3]] = body ?? .null
            conversations[parts[3]]?["csat"] = body?["score"] ?? .null
            return ok(["ok": true])
        case ("POST", "conversations") where parts.count == 5 && parts[4] == "handoff":
            let cid = parts[3]
            conversations[cid]?["status"] = "needs_human"
            reply(cid, "Asked for a person", author: "system")
            return ok(["conversation": conv(cid)])
        default:
            return status(404, "not found")
        }
    }

    @discardableResult
    func addMessage(_ cid: String, _ body: JSON?) -> JSONObject {
        var meta = body?["meta"]?.object
        if let ids = meta?["attachments"]?.array {
            meta?["attachments"] = .array(ids.compactMap { $0["id"]?.string }.compactMap { attachments[$0].map(JSON.object) })
        }
        let now = clock()
        let m: JSONObject = ["id": .string(id("sm_")), "conversationId": .string(cid), "author": "user", "body": body?["body"] ?? "", "createdAt": .int(now),
                             "meta": meta.map(JSON.object) ?? .null, "deliveredAt": .null]
        messages[cid, default: []].append(m)
        var c = conversations[cid] ?? ["id": .string(cid), "status": "open", "createdAt": .int(now), "subject": .null]
        c["lastMessageAt"] = .int(now)
        c["lastPreview"] = body?["body"] ?? ""
        c["lastAuthor"] = "user"
        c["founderUnread"] = .int((c["founderUnread"]?.int ?? 0) + 1)
        conversations[cid] = c
        return m
    }

    @discardableResult
    func reply(_ cid: String, _ text: String, author: String = "founder", quickReplies: [String]? = nil) -> JSONObject {
        let now = clock()
        let m: JSONObject = ["id": .string(id("sm_")), "conversationId": .string(cid), "author": .string(author), "body": .string(text), "createdAt": .int(now),
                             "meta": quickReplies.map { ["quickReplies": .array($0.map(JSON.string))] } ?? .null, "deliveredAt": .null]
        messages[cid, default: []].append(m)
        conversations[cid]?["lastMessageAt"] = .int(now)
        conversations[cid]?["lastPreview"] = .string(text)
        conversations[cid]?["lastAuthor"] = .string(author)
        conversations[cid]?["founderUnread"] = 0
        return m
    }
}
