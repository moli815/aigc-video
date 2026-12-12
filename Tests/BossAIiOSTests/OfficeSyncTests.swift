import XCTest
import SwiftData
@testable import BossAI

@MainActor
final class OfficeSyncTests: XCTestCase {
    func testWebOfficeOriginalsSurviveReplayAndNativeSerialization() throws {
        let schema = Schema([Conversation.self, Message.self, MemoryItem.self, StoredFile.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = container.mainContext
        let parent = UUID()
        let owner = "office-sync-test"
        for ext in ["docx", "pptx", "xlsx"] {
            let id = UUID(), other = UUID()
            let name = "业务交接." + ext
            let asset = CloudAssetRef(id: String(repeating: "a", count: 40), sha256: String(repeating: "b", count: 64),
                                      mime: CloudAssetStore.contentType(Data(), ext: ext), byteCount: 123)
            let payload: [String: Any] = ["id": id.uuidString, "conversationId": parent.uuidString, "role": "assistant",
                                          "text": "", "webDocumentName": name, "attachmentIds": other.uuidString,
                                          "asset": try JSONSerialization.jsonObject(with: JSONEncoder().encode(asset))]
            let row: [String: Any] = ["kind": "message", "payload": String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)]
            for _ in 0..<2 { try SyncV2Engine.apply(row, context: context, owner: owner) }
            var legacy = payload
            legacy.removeValue(forKey: "asset")
            legacy.removeValue(forKey: "webDocumentName")
            legacy["text"] = "交接说明已更新"
            try SyncV2Engine.apply(["kind": "message", "payload": String(decoding: try JSONSerialization.data(withJSONObject: legacy), as: UTF8.self)], context: context, owner: owner)
            try context.save()
            let msg = try XCTUnwrap(context.fetch(FetchDescriptor<Message>()).first { $0.id == id })
            let file = try XCTUnwrap(context.fetch(FetchDescriptor<StoredFile>()).first { $0.name == name })
            XCTAssertEqual(msg.attachmentIdList, [other.uuidString, file.id.uuidString])
            XCTAssertEqual(file.sourceConversationId, parent.uuidString)
            XCTAssertEqual(file.ownerKey, owner)
            XCTAssertEqual(file.category, FileCategory.from(ext: ext))
            XCTAssertEqual(CloudAssetStore.references(file.cloudAssetJSON).first, asset)
            let records = try SyncV2Engine.records(context: context, owner: owner)
            let raw = try XCTUnwrap(records.first { $0.kind == "message" && $0.refId == id.uuidString }?.payload)
            let roundTrip = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            XCTAssertEqual(roundTrip["attachmentIds"] as? String, other.uuidString)
            XCTAssertEqual(roundTrip["webDocumentName"] as? String, name)
            XCTAssertEqual(try CloudAssetStore.decode(XCTUnwrap(roundTrip["asset"] as? [String: Any])), asset)
            let differentOwner = try XCTUnwrap(SyncedOfficeDocument.read(payload, messageID: id, owner: "another-test-owner"))
            XCTAssertNotEqual(differentOwner.fileID, file.id)
        }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<StoredFile>()), 3)
        XCTAssertTrue(try SyncV2Engine.records(context: context, owner: "another-test-owner").isEmpty)
    }

    /// 实际页处理：同一页里先坏引用、再合法引用。坏的那条保留正文且不产生空文件，
    /// 合法的那条照常写入资料库；整页回放两次不重复。applyPage 成功返回后调用方才推进游标。
    func testPageReplaySkipsBadReferenceKeepsTextAndDoesNotDuplicate() throws {
        let schema = Schema([Conversation.self, Message.self, MemoryItem.self, StoredFile.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = container.mainContext
        let owner = "office-page-test"
        let parent = UUID()
        try SyncV2Engine.applyPage([try row("conversation", ["id": parent.uuidString, "title": "页回放", "expertId": "general"])],
                                   context: context, owner: owner)

        let badID = UUID(), goodID = UUID()
        let mismatch = CloudAssetRef(id: String(repeating: "c", count: 40), sha256: String(repeating: "d", count: 64),
                                     mime: "application/pdf", byteCount: 9)
        let goodAsset = CloudAssetRef(id: String(repeating: "e", count: 40), sha256: String(repeating: "f", count: 64),
                                      mime: CloudAssetStore.contentType(Data(), ext: "docx"), byteCount: 42)
        let badPayload: [String: Any] = ["id": badID.uuidString, "conversationId": parent.uuidString, "role": "assistant",
                                         "text": "正文仍在", "webDocumentName": "报表.docx",
                                         "asset": try JSONSerialization.jsonObject(with: JSONEncoder().encode(mismatch))]
        let goodPayload: [String: Any] = ["id": goodID.uuidString, "conversationId": parent.uuidString, "role": "assistant",
                                          "text": "第二份", "webDocumentName": "报价.docx",
                                          "asset": try JSONSerialization.jsonObject(with: JSONEncoder().encode(goodAsset))]
        let page = [try row("message", badPayload), try row("message", goodPayload)]

        let outcomes = try SyncV2Engine.applyPage(page, context: context, owner: owner)
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertTrue(outcomes.allSatisfy { !$0.deleted })

        let badMessage = try XCTUnwrap(context.fetch(FetchDescriptor<Message>()).first { $0.id == badID })
        XCTAssertEqual(badMessage.text, "正文仍在")
        XCTAssertNil(badMessage.webDocumentData)
        XCTAssertEqual(badMessage.attachmentIdList, [])

        let goodMessage = try XCTUnwrap(context.fetch(FetchDescriptor<Message>()).first { $0.id == goodID })
        XCTAssertNotNil(goodMessage.webDocumentData)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<StoredFile>()), 1)
        let file = try XCTUnwrap(context.fetch(FetchDescriptor<StoredFile>()).first)
        XCTAssertEqual(file.name, "报价.docx")
        XCTAssertEqual(file.ownerKey, owner)

        // 同一页原样重放：游标回退或断线重连都不会产生第二条资料记录。
        _ = try SyncV2Engine.applyPage(page, context: context, owner: owner)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<StoredFile>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Message>()), 2)
        XCTAssertEqual(goodMessage.attachmentIdList, [file.id.uuidString])
    }

    /// 容错只覆盖单条引用的解析与校验。其它错误必须穿过 applyPage 抛出，
    /// 调用方因此不会推进游标、也不会把这一页写成已完成。
    func testPageErrorsStillPropagateSoCursorDoesNotAdvance() throws {
        let schema = Schema([Conversation.self, Message.self, MemoryItem.self, StoredFile.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = container.mainContext
        let owner = "office-page-error"
        let broken: [String: Any] = ["kind": "message", "refId": UUID().uuidString, "payload": "{不是 JSON", "deleted": false]
        XCTAssertThrowsError(try SyncV2Engine.applyPage([broken], context: context, owner: owner))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Message>()), 0)
    }

    private func row(_ kind: String, _ payload: [String: Any]) throws -> [String: Any] {
        ["kind": kind, "refId": payload["id"] as? String ?? "", "version": 1, "deleted": false,
         "payload": String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)]
    }
}
