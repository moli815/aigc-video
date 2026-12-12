import Foundation
import SwiftData

struct SyncedOfficeDocument: Codable {
    let fileID: UUID
    let name: String
    let asset: CloudAssetRef

    static func read(_ payload: [String: Any], messageID: UUID, owner: String) throws -> Self? {
        guard let name = payload["webDocumentName"] as? String,
              let raw = payload["asset"] as? [String: Any] else { return nil }
        let ext = (name as NSString).pathExtension.lowercased()
        guard ["docx", "pptx", "xlsx", "pdf"].contains(ext) else { return nil }
        let asset = try CloudAssetStore.decode(raw)
        guard asset.isValidOriginal, asset.mime == CloudAssetStore.contentType(Data(), ext: ext) else {
            throw SyncError.invalidPayload("文档引用与原件类型不一致")
        }
        // Local paths never contain user-provided names. Retries and separate devices
        // converge on the same library row; a revised original has its own cached bytes.
        let hash = CloudAssetStore.sha256(Data(("office:" + owner + ":" + messageID.uuidString + ":" + asset.sha256).utf8))
        let hex = Array(hash.prefix(32))
        let uuid = [String(hex[0..<8]), String(hex[8..<12]), String(hex[12..<16]), String(hex[16..<20]), String(hex[20..<32])].joined(separator: "-")
        guard let id = UUID(uuidString: uuid) else { throw SyncError.invalidPayload("文档编号无效") }
        return Self(fileID: id, name: name, asset: asset)
    }
}

/// Message-level sync, a disk-backed outbox and server-committed revision cursor.
/// Existing SwiftData models remain readable; large binary data never enters sync JSON.
@MainActor
enum SyncV2Engine {
    struct Record: Codable {
        let kind: String
        let refId: String
        let payload: String
        var baseVersion: Int
        var key: String { kind + ":" + refId }
        var fingerprint: String { CloudAssetStore.sha256(Data(payload.utf8)) }
        var json: [String: Any] { ["kind": kind, "refId": refId, "payload": payload, "baseVersion": baseVersion] }
    }
    // Keep large records in the persisted outbox. One oversize message must not
    // prevent unrelated conversations and files from uploading or pulling.
    // The server counts each thumbnail and nested variant as a separate reference.
    // Count once per snapshot rather than decoding all remaining records per push.
    static func referenceCounts(_ pending: [String: Record]) throws -> [String: Int] {
        func count(_ ref: [String: Any], depth: Int) -> Int {
            guard depth <= 2 else { return 101 }
            guard let variants = ref["variants"] as? [String: [String: Any]] else { return 1 }
            guard variants.count <= 3 else { return 101 }
            return variants.values.reduce(1) { $0 + count($1, depth: depth + 1) }
        }
        return try pending.mapValues { record in
            guard record.kind == "file" || record.kind == "message" else { return 0 }
            guard record.payload.utf8.count <= 240 * 1024 else { return 101 }
            guard let data = try JSONSerialization.jsonObject(with: Data(record.payload.utf8)) as? [String: Any]
            else { throw SyncError.invalidPayload("同步记录格式错误") }
            var refs = data["assets"] as? [[String: Any]] ?? []
            guard refs.count <= 16 else { return 101 }
            if let single = data["asset"] as? [String: Any] { refs.append(single) }
            return refs.reduce(0) { $0 + count($1, depth: 0) }
        }
    }

    static func deferredKeys(_ pending: [String: Record], counts: [String: Int]) throws -> Set<String> {
        let oversized = pending.values.filter { $0.payload.utf8.count > 240 * 1024 || counts[$0.key, default: 0] > 100 }
        var keys = Set(oversized.map(\.key))
        let parents = Set(oversized.filter { $0.kind == "conversation" }.map(\.refId))
        guard !parents.isEmpty else { return keys }
        for record in pending.values where record.kind == "message" {
            let fields = try JSONSerialization.jsonObject(with: Data(record.payload.utf8)) as? [String: Any]
            if let parent = fields?["conversationId"] as? String, parents.contains(parent.uppercased()) {
                keys.insert(record.key)
            }
        }
        return keys
    }

    static func nextBatch(_ ordered: [Record], counts: [String: Int]) throws -> [Record] {
        var batch: [Record] = [], bytes = 0, references = 0
        for record in ordered.prefix(25) {
            let size = try JSONSerialization.data(withJSONObject: record.json).count + 1
            let cost = counts[record.key, default: 0]
            if !batch.isEmpty && (bytes + size + 16 > 512 * 1024 || references + cost > 100) { break }
            batch.append(record)
            references += cost
            bytes += size
        }
        return batch
    }
    final class Checkpoint: Codable {
        var cursor = 0
        var legacyImported = false
        var officeReferencesImported: Bool?
        var versions: [String: Int] = [:]
        var acknowledged: [String: String] = [:]
        var pending: [String: Record] = [:]
        var deletedConversationIDs: Set<String>?
    }
    private static var checkpoints: [String: Checkpoint] = [:]
    static func location(_ owner: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SyncV2", isDirectory: true)
            .appendingPathComponent(CloudAssetStore.sha256(Data(owner.utf8)) + ".json")
    }
    static func load(_ owner: String) throws -> Checkpoint {
        if let cached = checkpoints[owner] { return cached }
        let url = location(owner)
        let state: Checkpoint
        if FileManager.default.fileExists(atPath: url.path) {
            state = try JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: url))
        } else { state = Checkpoint() }
        checkpoints[owner] = state
        return state
    }
    static func save(_ state: Checkpoint, owner: String) throws {
        let url = location(owner)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    static func needsLegacyImport(_ owner: String) throws -> Bool { try !load(owner).legacyImported }
    static func enqueueDeletion(kind: String, id: UUID, owner: String) throws {
        var state = try load(owner)
        let payload = "{\"id\":\"\(id.uuidString)\",\"isDeleted\":true}"
        let key = kind + ":" + id.uuidString
        state.pending[key] = Record(kind: kind, refId: id.uuidString, payload: payload, baseVersion: state.versions[key] ?? 0)
        try save(state, owner: owner)
    }
    static func cancelDeletion(kind: String, id: UUID, owner: String) {
        guard let state = try? load(owner) else { return }
        state.pending.removeValue(forKey: kind + ":" + id.uuidString)
        try? save(state, owner: owner)
    }
    static func isDeletedConversation(_ id: UUID, owner: String) -> Bool {
        guard let state = try? load(owner) else { return false }
        return state.deletedConversationIDs?.contains(id.uuidString) == true || hasPendingDeletion(kind: "conversation", id: id, owner: owner)
    }
    static func hasPendingDeletion(kind: String, id: UUID, owner: String) -> Bool {
        guard let state = try? load(owner), let pending = state.pending[kind + ":" + id.uuidString],
              let raw = pending.payload.data(using: .utf8),
              let payload = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { return false }
        return payload["isDeleted"] as? Bool == true
    }
    static func noteDeletedConversation(_ id: UUID, owner: String) throws {
        let state = try load(owner)
        var ids = state.deletedConversationIDs ?? []
        ids.insert(id.uuidString)
        state.deletedConversationIDs = ids
        try save(state, owner: owner)
    }

    static func synchronize(context: ModelContext, session: CloudSession) async throws {
        var state = try load(session.owner)
        try session.validate()
        if !state.legacyImported {
            try await bootstrapRemote(context: context, session: session, state: &state)
        } else if state.officeReferencesImported != true {
            try await recoverOfficeReferences(context: context, session: session)
        }
        state.officeReferencesImported = true
        let assetFailure = try await uploadLocalAssets(context: context, session: session)
        let snapshots = try records(context: context, owner: session.owner)
        for record in snapshots where state.acknowledged[record.key] != record.fingerprint {
            var pending = record
            pending.baseVersion = state.pending[record.key]?.baseVersion ?? state.versions[record.key] ?? 0
            state.pending[record.key] = pending
        }
        state.legacyImported = true
        try save(state, owner: session.owner) // Outbox precedes every network write.

        var conflictPasses = 0
        var counts = try referenceCounts(state.pending)
        var deferred = try deferredKeys(state.pending, counts: counts)
        while !state.pending.isEmpty {
            try session.validate()
            let ordered = state.pending.values.filter { !deferred.contains($0.key) }.sorted {
                let a = $0.kind == "conversation" ? 0 : 1, b = $1.kind == "conversation" ? 0 : 1
                return a == b ? $0.key < $1.key : a < b
            }
            if ordered.isEmpty { break }
            let batch = try nextBatch(ordered, counts: counts)
            let result = try await session.request("/sync/v2/push", method: "POST", body: ["records": batch.map(\.json)])
            guard let acks = result["acknowledged"] as? [[String: Any]] else { throw SyncError.invalidResponse("缺少同步回执") }
            for ack in acks {
                let key = (ack["kind"] as? String ?? "") + ":" + (ack["refId"] as? String ?? "")
                guard let sent = batch.first(where: { $0.key == key }) else { continue }
                state.versions[key] = (ack["version"] as? NSNumber)?.intValue ?? 0
                state.acknowledged[key] = sent.fingerprint
                if state.pending[key]?.fingerprint == sent.fingerprint { state.pending.removeValue(forKey: key) }
            }
            let conflicts = result["conflicts"] as? [[String: Any]] ?? []
            for remote in conflicts {
                let key = (remote["kind"] as? String ?? "") + ":" + (remote["refId"] as? String ?? "")
                guard var pending = state.pending[key] else { continue }
                let version = (remote["version"] as? NSNumber)?.intValue ?? 0
                if remote["deleted"] as? Bool == true {
                    try apply(remote, context: context, owner: session.owner)
                    state.pending.removeValue(forKey: key)
                    state.acknowledged.removeValue(forKey: key)
                } else if pending.kind == "message" {
                    // Keep both concurrent message revisions. Save the local copy before
                    // accepting the server version, rather than stalling the entire outbox.
                    try preserveLocalMessage(id: pending.refId, context: context, owner: session.owner)
                    try apply(remote, context: context, owner: session.owner)
                    state.pending.removeValue(forKey: key)
                    if let local = try records(context: context, owner: session.owner).first(where: { $0.key == key }) {
                        state.acknowledged[key] = local.fingerprint
                    }
                } else {
                    // Metadata edits can be rebased; the server version is now known.
                    pending.baseVersion = version
                    state.pending[key] = pending
                }
                state.versions[key] = version
            }
            if !conflicts.isEmpty {
                try context.save()
                for var local in try records(context: context, owner: session.owner)
                    where state.pending[local.key] == nil && state.acknowledged[local.key] != local.fingerprint {
                    local.baseVersion = state.versions[local.key] ?? 0
                    state.pending[local.key] = local
                }
                counts = try referenceCounts(state.pending)
                deferred = try deferredKeys(state.pending, counts: counts)
                conflictPasses += 1
            }
            try save(state, owner: session.owner)
            guard conflictPasses < 4 else { throw SyncError.invalidPayload("多台设备正在修改，本机内容已保留，稍后再同步") }
            if acks.isEmpty && conflicts.isEmpty { throw SyncError.invalidResponse("同步未确认任何记录") }
        }

        var after = state.cursor, watermark: Int?
        for page in 0..<1000 {
            try session.validate()
            var path = "/sync/v2/pull?since=\(state.cursor)&after=\(after)&limit=50"
            if let watermark { path += "&watermark=\(watermark)" }
            let response = try await session.request(path, responseLimit: 16 * 1024 * 1024)
            guard let rows = response["items"] as? [[String: Any]],
                  let water = (response["watermark"] as? NSNumber)?.intValue,
                  let next = (response["after"] as? NSNumber)?.intValue else { throw SyncError.invalidResponse("同步分页不完整") }
            watermark = water
            // Snapshot comparison prevents incoming updates overwriting edits made while awaiting HTTP.
            let live = Dictionary(uniqueKeysWithValues: try records(context: context, owner: session.owner).map { ($0.key, $0) })
            var applicable: [[String: Any]] = []
            for row in rows {
                let key = (row["kind"] as? String ?? "") + ":" + (row["refId"] as? String ?? "")
                let deleted = row["deleted"] as? Bool ?? false
                if !deleted, state.pending[key] != nil { continue }
                if !deleted, let local = live[key], let acknowledged = state.acknowledged[key], local.fingerprint != acknowledged {
                    var pending = local; pending.baseVersion = state.versions[key] ?? 0
                    state.pending[key] = pending; continue
                }
                applicable.append(row)
            }
            var appliedKeys = Set<String>()
            // 整页先落库再记状态：applyPage 抛出时游标不前进，页面可原样重放。
            for outcome in try applyPage(applicable, context: context, owner: session.owner) {
                state.versions[outcome.key] = outcome.version
                if outcome.deleted { state.pending.removeValue(forKey: outcome.key); state.acknowledged.removeValue(forKey: outcome.key) }
                else { appliedKeys.insert(outcome.key) }
            }
            for local in try records(context: context, owner: session.owner) where appliedKeys.contains(local.key) {
                state.acknowledged[local.key] = local.fingerprint
            }
            let hasMore = response["hasMore"] as? Bool ?? false
            if !hasMore {
                state.cursor = water
                try save(state, owner: session.owner)
                break
            }
            guard next > after, page < 999 else { throw SyncError.invalidResponse("同步游标未前进") }
            after = next
        }
        if let assetFailure { throw assetFailure }
        if !deferred.isDisjoint(with: state.pending.keys) {
            throw SyncError.invalidPayload("部分内容超过同步上限，已保留在本机。请拆分文字或附件后重试。")
        }
    }

    static func preserveLocalMessage(id rawID: String, context: ModelContext, owner: String) throws {
        guard let id = UUID(uuidString: rawID) else { throw SyncError.invalidPayload("无效消息编号") }
        let candidates = try context.fetch(FetchDescriptor<Message>(predicate: #Predicate { $0.id == id }))
        guard let local = candidates.first(where: { $0.conversation?.ownerKey == owner }), let conv = local.conversation else { return }
        let fingerprint = try records(context: context, owner: owner).first { $0.key == "message:" + rawID }?.fingerprint ?? local.text
        let digest = CloudAssetStore.sha256(Data((owner + rawID + fingerprint).utf8))
        let hex = Array(digest.prefix(32))
        let stable = [String(hex[0..<8]), String(hex[8..<12]), String(hex[12..<16]), String(hex[16..<20]), String(hex[20..<32])].joined(separator: "-")
        guard let copyID = UUID(uuidString: stable) else { throw SyncError.invalidPayload("无法保存冲突副本") }
        if conv.messages.contains(where: { $0.id == copyID }) { return }
        let copy = Message(role: local.role, text: local.text, imageData: local.imageData)
        copy.id = copyID
        copy.conversation = conv; copy.conversationID = conv.id
        copy.sourcesJSON = local.sourcesJSON; copy.attachmentIds = local.attachmentIds
        copy.extraImagesJSON = local.extraImagesJSON; copy.imageAssetsJSON = local.imageAssetsJSON
        copy.webDocumentData = local.webDocumentData
        copy.seriesMetaJSON = local.seriesMetaJSON; copy.createdAt = local.createdAt.addingTimeInterval(0.001)
        context.insert(copy)
    }

    static func records(context: ModelContext, owner: String) throws -> [Record] {
        var output: [Record] = []
        func append(_ kind: String, _ id: UUID, _ payload: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
            guard let json = String(data: data, encoding: .utf8) else { throw SyncError.invalidPayload("编码失败") }
            output.append(Record(kind: kind, refId: id.uuidString, payload: json, baseVersion: 0))
        }
        let convs = try context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.ownerKey == owner }))
        let files = try context.fetch(FetchDescriptor<StoredFile>(predicate: #Predicate { $0.ownerKey == owner }))
        let byID = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for conv in convs {
            try append("conversation", conv.id, ["id": conv.id.uuidString, "expertId": conv.expertId, "title": conv.title,
                "rollingSummary": conv.rollingSummary, "summarizedCount": conv.summarizedCount, "isDeleted": conv.isDeleted,
                "createdAt": milliseconds(conv.createdAt), "updatedAt": milliseconds(conv.updatedAt)])
            guard !conv.isDeleted else { continue }
            for msg in conv.messages {
                guard !msg.text.isEmpty || msg.imageData != nil || !msg.attachmentIds.isEmpty || !msg.imageAssetsJSON.isEmpty || msg.webDocumentData != nil else { continue }
                let assets = CloudAssetStore.references(msg.imageAssetsJSON)
                let rawAssets = try JSONSerialization.jsonObject(with: JSONEncoder().encode(assets))
                var payload: [String: Any] = ["id": msg.id.uuidString, "conversationId": conv.id.uuidString,
                    "role": msg.role, "text": msg.text, "sourcesJSON": msg.sourcesJSON, "attachmentIds": msg.attachmentIds,
                    "createdAt": milliseconds(msg.createdAt), "seriesMetaJSON": msg.seriesMetaJSON, "assets": rawAssets]
                if let data = msg.webDocumentData {
                    let original = try JSONDecoder().decode(SyncedOfficeDocument.self, from: data)
                    payload["webDocumentName"] = original.name
                    payload["asset"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original.asset))
                    payload["clientSurface"] = "web"
                } else if msg.role == "assistant", let id = UUID(uuidString: msg.attachmentIds),
                          let file = byID[id], file.kind == .generated,
                          ["docx", "pptx", "xlsx", "pdf"].contains(file.ext),
                          let ref = CloudAssetStore.references(file.cloudAssetJSON).first,
                          ref.isValidOriginal, ref.mime == CloudAssetStore.contentType(Data(), ext: file.ext) {
                    // Web reads the singular asset. Native clients still use the file row.
                    payload["webDocumentName"] = file.name
                    payload["asset"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ref))
                    payload["nativeDocumentFileID"] = id.uuidString
                }
                try append("message", msg.id, payload)
            }
        }
        for memory in try context.fetch(FetchDescriptor<MemoryItem>(predicate: #Predicate { $0.ownerKey == owner })) {
            try append("memory", memory.id, ["id": memory.id.uuidString, "content": memory.content, "source": memory.source,
                "isDeleted": memory.isDeleted, "createdAt": milliseconds(memory.createdAt), "updatedAt": milliseconds(memory.updatedAt)])
        }
        for file in files {
            var payload: [String: Any] = ["id": file.id.uuidString, "name": file.name, "ext": file.ext,
                "kindRaw": file.kindRaw, "categoryRaw": file.categoryRaw, "byteCount": file.byteCount,
                "createdAt": milliseconds(file.createdAt), "sourceConversationId": file.sourceConversationId,
                "textContent": String(file.textContent.prefix(40000)), "isFavorite": file.isFavorite]
            if let asset = CloudAssetStore.references(file.cloudAssetJSON).first {
                payload["asset"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(asset))
            }
            try append("file", file.id, payload)
        }
        return output
    }

    private static func uploadLocalAssets(context: ModelContext, session: CloudSession) async throws -> Error? {
        let owner = session.owner
        // Finish syncing other records but preserve a transient cause for the scheduler.
        var failure: Error?
        func remember(_ error: Error) {
            if failure == nil || SyncService.retryDelay(for: error, failureCount: 1) != nil { failure = error }
        }
        let convs = try context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.ownerKey == owner && !$0.isDeleted }))
        for conv in convs {
            for message in conv.messages {
                do {
                let images = message.allImages
                guard !images.isEmpty else { continue }
                let existing = CloudAssetStore.references(message.imageAssetsJSON)
                if existing.map(\.sha256) == images.map(CloudAssetStore.sha256) { continue }
                var refs: [CloudAssetRef] = []
                for data in images {
                    if let old = existing.first(where: { $0.sha256 == CloudAssetStore.sha256(data) }) { refs.append(old) }
                    else { refs.append(try await CloudAssetStore.uploadImage(data, session: session)) }
                }
                try session.validate()
                guard message.modelContext != nil, conv.modelContext != nil, !conv.isDeleted else { throw CancellationError() }
                message.imageAssetsJSON = CloudAssetStore.encode(refs)
                try context.save()
                } catch {
                    try session.validate()
                    if error is CancellationError { throw error }
                    remember(error)
                    DiagnosticQueue.shared.record(domain: "asset", stage: "message_upload", code: "ASSET_UPLOAD_PENDING")
                }
            }
        }
        for file in try context.fetch(FetchDescriptor<StoredFile>(predicate: #Predicate { $0.ownerKey == owner })) {
            do {
            if !file.cloudAssetJSON.isEmpty { continue }
            let url = FileStore.url(for: file)
            guard FileManager.default.fileExists(atPath: url.path) else { continue } // Legacy lost bytes cannot be recreated.
            let data = try Data(contentsOf: url)
            guard !data.isEmpty else { continue }
            let asset = try await CloudAssetStore.upload(data, mime: CloudAssetStore.contentType(data, ext: file.ext), session: session)
            try session.validate()
            guard file.modelContext != nil else { throw CancellationError() }
            file.cloudAssetJSON = CloudAssetStore.encode([asset]); file.contentHash = asset.sha256; try context.save()
            } catch {
                try session.validate()
                if error is CancellationError { throw error }
                remember(error)
                DiagnosticQueue.shared.record(domain: "asset", stage: "file_upload", code: "ASSET_UPLOAD_PENDING")
            }
        }
        return failure
    }

    private static func bootstrapRemote(context: ModelContext, session: CloudSession, state: inout Checkpoint) async throws {
        var after = 0, watermark: Int?
        for page in 0..<1000 {
            var path = "/sync/v2/pull?since=0&after=\(after)&limit=50"
            if let watermark { path += "&watermark=\(watermark)" }
            let response = try await session.request(path, responseLimit: 16 * 1024 * 1024)
            guard let rows = response["items"] as? [[String: Any]],
                  let water = (response["watermark"] as? NSNumber)?.intValue,
                  let next = (response["after"] as? NSNumber)?.intValue else { throw SyncError.invalidResponse("首次恢复缺少游标") }
            watermark = water
            var appliedKeys = Set<String>()
            for row in rows {
                // Preserve an unversioned old client's different message as a distinct local copy.
                if row["kind"] as? String == "message", let raw = row["payload"] as? String,
                   let data = raw.data(using: .utf8), let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let id = UUID(uuidString: payload["id"] as? String ?? ""), let remoteText = payload["text"] as? String {
                    let owner = session.owner
                    let messages = try context.fetch(FetchDescriptor<Message>(predicate: #Predicate { $0.id == id }))
                    if let local = messages.first(where: { $0.conversation?.ownerKey == owner }),
                       !local.text.isEmpty, local.text != remoteText, let conv = local.conversation {
                        let copy = Message(role: local.role, text: local.text, imageData: local.imageData)
                        copy.conversation = conv; copy.conversationID = conv.id
                        copy.sourcesJSON = local.sourcesJSON; copy.attachmentIds = local.attachmentIds
                        copy.extraImagesJSON = local.extraImagesJSON; copy.imageAssetsJSON = local.imageAssetsJSON
                        copy.webDocumentData = local.webDocumentData
                        copy.seriesMetaJSON = local.seriesMetaJSON; copy.createdAt = local.createdAt.addingTimeInterval(0.001)
                        context.insert(copy)
                    }
                }
                try apply(row, context: context, owner: session.owner)
                let key = (row["kind"] as? String ?? "") + ":" + (row["refId"] as? String ?? "")
                state.versions[key] = (row["version"] as? NSNumber)?.intValue ?? 0
                appliedKeys.insert(key)
            }
            try context.save()
            for record in try records(context: context, owner: session.owner) where appliedKeys.contains(record.key) {
                state.acknowledged[record.key] = record.fingerprint
            }
            if !(response["hasMore"] as? Bool ?? false) { state.cursor = water; return }
            guard next > after, page < 999 else { throw SyncError.invalidResponse("首次恢复游标未前进") }
            after = next
        }
    }

    /// 单页回放的最小入口：逐条 apply 后统一保存一次。
    /// 解析之外的错误（SwiftData 存储、取消）照常向上抛出，调用方因此不会推进游标；
    /// 单条坏引用只在 apply 内部被限定跳过，不会掩盖存储错误。
    @discardableResult
    static func applyPage(_ rows: [[String: Any]], context: ModelContext, owner: String) throws -> [(key: String, deleted: Bool, version: Int)] {
        var outcomes: [(key: String, deleted: Bool, version: Int)] = []
        for row in rows {
            try apply(row, context: context, owner: owner)
            outcomes.append(((row["kind"] as? String ?? "") + ":" + (row["refId"] as? String ?? ""),
                             row["deleted"] as? Bool ?? false,
                             (row["version"] as? NSNumber)?.intValue ?? 0))
        }
        try context.save()
        return outcomes
    }

    static func apply(_ row: [String: Any], context: ModelContext, owner: String) throws {
        guard let kind = row["kind"] as? String, let raw = row["payload"] as? String,
              let data = raw.data(using: .utf8), let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = UUID(uuidString: payload["id"] as? String ?? "") else { throw SyncError.invalidPayload("无效同步记录") }
        let deleted = row["deleted"] as? Bool ?? false
        switch kind {
        case "conversation":
            let found = try context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == id && $0.ownerKey == owner })).first
            if deleted {
                try noteDeletedConversation(id, owner: owner)
                if let found { context.delete(found) }
                ConversationDeletion.confirmRemoteDeleted(id)
                return
            }
            if isDeletedConversation(id, owner: owner) { return }
            if ConversationDeletion.isPendingDelete(id) { return }
            let conv = found ?? Conversation(expertId: payload["expertId"] as? String ?? "general", title: "")
            if found == nil { conv.id = id; conv.ownerKey = owner; context.insert(conv) }
            conv.title = payload["title"] as? String ?? "对话"; conv.expertId = payload["expertId"] as? String ?? "general"
            conv.rollingSummary = payload["rollingSummary"] as? String ?? ""; conv.summarizedCount = payload["summarizedCount"] as? Int ?? 0
            conv.createdAt = date(payload["createdAt"]); conv.updatedAt = date(payload["updatedAt"])
        case "message":
            guard let parent = UUID(uuidString: payload["conversationId"] as? String ?? "") else { throw SyncError.invalidPayload("消息缺少会话") }
            if ConversationDeletion.isPendingDelete(parent) || isDeletedConversation(parent, owner: owner) { return }
            var conv = try context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == parent && $0.ownerKey == owner })).first
            if conv == nil { let stub = Conversation(expertId: "general", title: "对话"); stub.id = parent; stub.ownerKey = owner; context.insert(stub); conv = stub }
            guard let conv else { return }
            let found = conv.messages.first { $0.id == id }
            if deleted { if let found { context.delete(found) }; return }
            let msg = found ?? Message(role: payload["role"] as? String ?? "assistant", text: "")
            if found == nil { msg.id = id; msg.conversation = conv; msg.conversationID = parent; context.insert(msg) }
            msg.text = payload["text"] as? String ?? ""; msg.sourcesJSON = payload["sourcesJSON"] as? String ?? ""
            msg.attachmentIds = payload["attachmentIds"] as? String ?? ""; msg.createdAt = date(payload["createdAt"])
            msg.seriesMetaJSON = payload["seriesMetaJSON"] as? String ?? ""
            // 容错只限定在“这一条引用本身解析或校验不通过”。attach 之后的 SwiftData 读写、
            // 编码与取消错误必须继续向上抛出，不能被当成坏附件吞掉，也不能写入 checkpoint。
            let document: SyncedOfficeDocument?
            do {
                document = try SyncedOfficeDocument.read(payload, messageID: id, owner: owner)
            } catch {
                document = nil
                DiagnosticQueue.shared.record(domain: "sync", stage: "office_reference", code: "OFFICE_REFERENCE_INVALID")
            }
            if let document, !hasNativeFile(payload) { try attach(document, to: msg, context: context, owner: owner) }
            // Older clients omit both document fields on text edits. Only a new
            // original or a message tombstone replaces the confirmed reference.
            if let assets = payload["assets"] as? [[String: Any]] {
                let encoded = try JSONSerialization.data(withJSONObject: assets)
                let refs = try JSONDecoder().decode([CloudAssetRef].self, from: encoded)
                if !refs.isEmpty, !msg.allImages.isEmpty, refs.map(\.sha256) != msg.allImages.map(CloudAssetStore.sha256) {
                    msg.imageData = nil; msg.extraImagesJSON = nil; msg.thumbnailData = nil
                }
                msg.imageAssetsJSON = String(data: encoded, encoding: .utf8) ?? "[]"
            }
        case "memory":
            let found = try context.fetch(FetchDescriptor<MemoryItem>(predicate: #Predicate { $0.id == id && $0.ownerKey == owner })).first
            let item = found ?? MemoryItem(content: "")
            if found == nil { item.id = id; item.ownerKey = owner; context.insert(item) }
            item.isDeleted = deleted; item.content = payload["content"] as? String ?? ""; item.source = payload["source"] as? String ?? ""
            item.createdAt = date(payload["createdAt"]); item.updatedAt = date(payload["updatedAt"])
        case "file":
            let found = try context.fetch(FetchDescriptor<StoredFile>(predicate: #Predicate { $0.id == id && $0.ownerKey == owner })).first
            if deleted { if let found { context.delete(found) }; return }
            let ext = (payload["ext"] as? String ?? "dat").filter { $0.isLetter || $0.isNumber }
            let diskID = CloudAssetStore.sha256(Data((owner + ":" + id.uuidString).utf8))
            let file = found ?? StoredFile(name: "文件", ext: ext, storedName: "\(diskID).\(ext)", kind: .uploaded, category: .other, byteCount: 0)
            if found == nil { file.id = id; file.ownerKey = owner; context.insert(file) }
            file.name = payload["name"] as? String ?? "文件"; file.ext = ext
            file.kindRaw = payload["kindRaw"] as? String ?? "uploaded"; file.categoryRaw = payload["categoryRaw"] as? String ?? "other"
            file.byteCount = payload["byteCount"] as? Int ?? 0; file.createdAt = date(payload["createdAt"])
            file.sourceConversationId = payload["sourceConversationId"] as? String ?? ""; file.textContent = payload["textContent"] as? String ?? ""
            file.isFavorite = payload["isFavorite"] as? Bool ?? false
            if let rawAsset = payload["asset"] as? [String: Any] {
                let asset = try CloudAssetStore.decode(rawAsset)
                // A download of the previous revision may still be in flight.
                if file.contentHash != asset.sha256 || (file.storedName as NSString).pathExtension != ext {
                    let revision = CloudAssetStore.sha256(Data((diskID + asset.sha256).utf8))
                    file.storedName = "\(revision).\(ext)"
                }
                file.cloudAssetJSON = CloudAssetStore.encode([asset]); file.contentHash = asset.sha256
            }
        default: throw SyncError.invalidPayload("需要更新客户端以读取此类型")
        }
    }
    private static func hasNativeFile(_ fields: [String: Any]) -> Bool {
        guard let raw = fields["nativeDocumentFileID"] as? String, let id = UUID(uuidString: raw),
              let attachment = fields["attachmentIds"] as? String else { return false }
        return UUID(uuidString: attachment) == id
    }

    private static func attach(_ document: SyncedOfficeDocument, to message: Message, context: ModelContext, owner: String) throws {
        let id = document.fileID
        let ext = (document.name as NSString).pathExtension.lowercased()
        let found = try context.fetch(FetchDescriptor<StoredFile>(predicate: #Predicate { $0.id == id && $0.ownerKey == owner })).first
        let file = found ?? StoredFile(name: document.name, ext: ext, storedName: "\(id.uuidString).\(ext)",
                                       kind: .generated, category: .from(ext: ext), byteCount: document.asset.byteCount)
        if found == nil {
            file.id = id
            file.ownerKey = owner
            file.sourceConversationId = message.conversation?.id.uuidString ?? ""
            file.createdAt = message.createdAt
            context.insert(file)
        }
        file.name = document.name
        file.contentHash = document.asset.sha256
        file.cloudAssetJSON = CloudAssetStore.encode([document.asset])
        message.webDocumentData = try JSONEncoder().encode(document)
    }

    /// Old checkpoints already advanced past these messages. Restore only document
    /// references, leaving local edits, tombstones and the existing outbox intact.
    private static func recoverOfficeReferences(context: ModelContext, session: CloudSession) async throws {
        var after = 0, watermark: Int?
        let owner = session.owner
        for _ in 0..<1000 {
            var path = "/sync/v2/pull?since=0&after=\(after)&limit=50"
            if let watermark { path += "&watermark=\(watermark)" }
            let page = try await session.request(path, responseLimit: 16 * 1024 * 1024)
            try session.validate()
            guard let rows = page["items"] as? [[String: Any]], let water = page["watermark"] as? Int else {
                throw SyncError.invalidResponse("文档恢复缺少同步页")
            }
            watermark = water
            for row in rows where row["kind"] as? String == "message" && row["deleted"] as? Bool != true {
                // 单条回放的解析与校验失败只跳过这一条；网络、分页、读取与持久化错误不在此范围内，
                // 仍然向上抛出，恢复轮次不会因此被标成已完成。
                let id: UUID, parent: UUID, document: SyncedOfficeDocument?
                do {
                    guard let raw = row["payload"] as? String,
                          let fields = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                          !hasNativeFile(fields),
                          let rowID = UUID(uuidString: fields["id"] as? String ?? ""),
                          let rowParent = UUID(uuidString: fields["conversationId"] as? String ?? "") else { continue }
                    id = rowID; parent = rowParent
                    document = try SyncedOfficeDocument.read(fields, messageID: rowID, owner: owner)
                } catch {
                    DiagnosticQueue.shared.record(domain: "sync", stage: "office_reference", code: "OFFICE_REFERENCE_INVALID")
                    continue
                }
                guard let document,
                      !isDeletedConversation(parent, owner: owner),
                      !hasPendingDeletion(kind: "message", id: id, owner: owner) else { continue }
                let matches = try context.fetch(FetchDescriptor<Message>(predicate: #Predicate { $0.id == id }))
                if let msg = matches.first(where: { $0.conversation?.ownerKey == owner && $0.conversation?.id == parent }),
                   msg.webDocumentData == nil {
                    try attach(document, to: msg, context: context, owner: owner)
                }
            }
            try context.save()
            if page["hasMore"] as? Bool == false { return }
            guard let next = page["after"] as? Int, next > after else { throw SyncError.invalidResponse("文档恢复游标未前进") }
            after = next
        }
        throw SyncError.invalidResponse("文档恢复页数超出限制")
    }

    private static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    private static func date(_ value: Any?) -> Date { Date(timeIntervalSince1970: ((value as? NSNumber)?.doubleValue ?? 0) / 1000) }
}
