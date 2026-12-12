import XCTest
import SwiftData
@testable import BossAI

@MainActor
final class OfficeSyncTests: XCTestCase {
    func testOversizedRecordsStayQueuedAndDoNotBlockUnrelatedFiles() throws {
        let parent = UUID().uuidString
        let tooLarge = String(repeating: "字", count: 81921)
        let records: [SyncV2Engine.Record] = [
            .init(kind: "conversation", refId: parent, payload: tooLarge, baseVersion: 0),
            .init(kind: "message", refId: "child", payload: "{\"conversationId\":\"\(parent)\"}", baseVersion: 0),
            .init(kind: "message", refId: "oversized", payload: "{\"text\":\"\(tooLarge)\"}", baseVersion: 0),
            .init(kind: "file", refId: "ok", payload: "{}" + String(repeating: " ", count: 240 * 1024 - 2), baseVersion: 0)
        ]
        let pending = Dictionary(uniqueKeysWithValues: records.map { ($0.key, $0) })
        let counts = try SyncV2Engine.referenceCounts(pending)
        XCTAssertEqual(try SyncV2Engine.deferredKeys(pending, counts: counts), ["conversation:" + parent, "message:child", "message:oversized"])
        XCTAssertEqual(pending.count, 4)
    }

    func testSyncBatchCountsThumbnailsAndDefersOversizedImageSets() throws {
        let ref = "{\"id\":\"a\",\"variants\":{\"thumbnail\":{\"id\":\"b\"}}}"
        func message(_ index: Int, images: Int) -> SyncV2Engine.Record {
            let list = Array(repeating: ref, count: images).joined(separator: ",")
            return .init(kind: "message", refId: String(index), payload: "{\"assets\":[\(list)]}", baseVersion: 0)
        }
        let rows = (1...7).map { message($0, images: 8) } + [message(8, images: 17)]
        let pending = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })
        let counts = try SyncV2Engine.referenceCounts(pending)
        XCTAssertEqual(try SyncV2Engine.deferredKeys(pending, counts: counts), ["message:8"])
        let batch = try SyncV2Engine.nextBatch(Array(rows.prefix(7)), counts: counts)
        XCTAssertEqual(batch.count, 6)
        XCTAssertEqual(batch.reduce(0) { $0 + counts[$1.key, default: 0] }, 96)
    }
    func testNativeDocumentMirrorsToWebWithoutDuplicateLibraryRows() throws {
        let schema = Schema([Conversation.self, Message.self, MemoryItem.self, StoredFile.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = container.mainContext
        let owner = "native-office"
        let conversation = Conversation(expertId: "general", title: "月度汇报")
        conversation.ownerKey = owner
        context.insert(conversation)
        let file = StoredFile(name: "月度汇报.pptx", ext: "pptx", storedName: "original.pptx",
                              kind: .generated, category: .presentation, byteCount: 120)
        file.ownerKey = owner
        let first = CloudAssetRef(id: String(repeating: "a", count: 40), sha256: String(repeating: "b", count: 64),
                                  mime: CloudAssetStore.contentType(Data(), ext: "pptx"), byteCount: 120)
        file.cloudAssetJSON = CloudAssetStore.encode([first])
        file.contentHash = first.sha256
        context.insert(file)
        let message = Message(role: "assistant", text: "")
        message.attachmentIds = file.id.uuidString
        message.conversation = conversation
        message.conversationID = conversation.id
        context.insert(message)
        try context.save()
        let records = try SyncV2Engine.records(context: context, owner: owner)
        let row = try XCTUnwrap(records.first { $0.kind == "message" })
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(row.payload.utf8)) as? [String: Any])
        XCTAssertEqual(fields["webDocumentName"] as? String, file.name)
        XCTAssertEqual(fields["nativeDocumentFileID"] as? String, file.id.uuidString)
        try SyncV2Engine.apply(row.json, context: context, owner: owner)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<StoredFile>()), 1)
        XCTAssertEqual(message.attachmentIdList, [file.id.uuidString])
        let fileRow = try XCTUnwrap(records.first { $0.kind == "file" })
        try SyncV2Engine.apply(fileRow.json, context: context, owner: owner)
        XCTAssertEqual(file.storedName, "original.pptx")
        let newHash = String(repeating: "c", count: 64)
        var updated = fileRow.json
        updated["payload"] = fileRow.payload.replacingOccurrences(of: first.sha256, with: newHash)
        try SyncV2Engine.apply(updated, context: context, owner: owner)
        XCTAssertNotEqual(file.storedName, "original.pptx")
        XCTAssertEqual(file.contentHash, newHash)
    }

    func testRenderedDocumentsMatchRequestedFormat() throws {
        for format in [DocumentFormat.word, .ppt, .excel, .pdf] {
            let data = try DocumentBuilder.build(format: format, title: "项目周报", content: "# 交付清单\n已完成三项验收")
            XCTAssertNoThrow(try DocumentUseCase.validateOriginal(data, format: format))
            XCTAssertThrowsError(try DocumentUseCase.validateOriginal(data, format: format == .word ? .ppt : .word))
            XCTAssertThrowsError(try DocumentUseCase.validateOriginal(Data("error".utf8), format: format))
            let ref: [String: Any] = ["id": String(repeating: "a", count: 40), "sha256": CloudAssetStore.sha256(data),
                                       "mime": CloudAssetStore.contentType(Data(), ext: format.ext), "byteCount": data.count]
            XCTAssertNoThrow(try DocumentUseCase.renderReference(["version": 1, "asset": ref], format: format))
            XCTAssertThrowsError(try DocumentUseCase.renderReference(["version": 2, "asset": ref], format: format))
        }
    }

    func testRetryOnlyForTransientFailures() {
        XCTAssertEqual(SyncService.retryDelay(for: URLError(.timedOut), failureCount: 1), 4)
        XCTAssertEqual(SyncService.retryDelay(for: HostedError.server(code: "BUSY", status: 503, message: nil), failureCount: 3), 45)
        XCTAssertNil(SyncService.retryDelay(for: URLError(.timedOut), failureCount: 4))
        XCTAssertNil(SyncService.retryDelay(for: HostedError.server(code: "AUTH", status: 401, message: nil), failureCount: 1))
        XCTAssertNil(SyncService.retryDelay(for: CancellationError(), failureCount: 1))
    }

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
