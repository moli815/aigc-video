import Foundation
import SwiftData

/// Builds and stores a document independently of the tool/streaming protocol.
@MainActor
enum DocumentUseCase {
    nonisolated static func format(_ raw: String) -> DocumentFormat? {
        ["word": DocumentFormat.word, "docx": .word, "ppt": .ppt, "pptx": .ppt,
         "powerpoint": .ppt, "slide": .ppt, "excel": .excel, "xlsx": .excel,
         "sheet": .excel, "table": .excel, "pdf": .pdf][raw.lowercased()]
    }
    static func create(arguments: String, expertID: String, capability: ExpertCapability,
                       conversation: Conversation, context: ModelContext) async throws -> String {
        guard let args = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] else {
            throw ExpertSkillError.invalidInput("文档输入未解析完整")
        }
        let rawFormat = (args["format"] as? String ?? "word").lowercased()
        guard let format = Self.format(rawFormat) else { throw ExpertSkillError.invalidInput("仅支持 Word、PPT、Excel 和 PDF") }
        let filename = args["filename"] as? String ?? "文档"
        let title = args["title"] as? String ?? filename
        let content = args["content"] as? String ?? ""
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ExpertSkillError.invalidInput("文档正文为空") }
        let validation = try ExpertSkillRuntime.validateDocument(content, format: format.rawValue, profile: capability)
        guard validation.structurePassed else {
            throw ExpertSkillError.invalidInput("交付结构未通过；缺少：" + validation.missingSections.joined(separator: "、"))
        }
        let owner = conversation.ownerKey
        guard owner == HostedAccount.scopeKey else { throw CancellationError() }
        let theme = (args["theme"] as? String).flatMap { $0.isEmpty ? nil : DocTheme.named($0) } ?? DocTheme.forExpert(expertID)
        let span = PerformanceTrace.begin("DocumentBuild")
        defer { PerformanceTrace.end("DocumentBuild", span) }
        let data = try await render(format: format, title: title, content: content, theme: theme,
                                    style: args["theme"] as? String, expertID: expertID)
        try Task.checkCancellation()
        guard owner == HostedAccount.scopeKey, conversation.modelContext != nil else { throw CancellationError() }
        let safe = DocumentBuilder.safeFilename(filename, fallback: title)
        let finalName = safe.lowercased().hasSuffix("." + format.ext) ? safe : safe + "." + format.ext
        let record = try await FileStore.storeAsync(data: data, filename: finalName, kind: .generated,
            sourceConversationId: conversation.id.uuidString, textContent: content, context: context)
        try Task.checkCancellation()
        guard owner == HostedAccount.scopeKey, conversation.modelContext != nil else { throw CancellationError() }
        try ToolPipeline.persistArtifact(conversation: conversation, attachmentIDs: record.id.uuidString, context: context)
        return finalName
    }

    // A future template service may return a finished document. Only the existing
    // member API and authenticated asset store are trusted, never a URL from chat.
    static func render(format: DocumentFormat, title: String, content: String, theme: DocTheme,
                       style: String?, expertID: String) async throws -> Data {
        if HostedAccount.behaviorValue("officeRenderer") as? String == "asset-v1",
           let session = CloudSession.capture() {
            let body: [String: Any] = ["version": 1, "format": format.ext, "title": title,
                                       "content": content, "theme": style ?? "", "expert": expertID]
            do {
                let result = try await session.request("/documents/render", method: "POST", body: body)
                let ref = try renderReference(result, format: format)
                let data = try await CloudAssetStore.download(ref, session: session)
                try validateOriginal(data, format: format)
                try session.validate()
                return data
            } catch {
                try session.validate()
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
                if case let HostedError.server(_, status, _) = error,
                   (400..<500).contains(status), ![404, 408].contains(status) {
                    throw error // Never render past a rejected request or account policy.
                }
                DiagnosticQueue.shared.record(domain: "document", stage: "render", code: "LOCAL_RENDER_USED")
            }
        }
        return try await DocumentBuilder.buildAsync(format: format, title: title, content: content, theme: theme)
    }

    static func renderReference(_ result: [String: Any], format: DocumentFormat) throws -> CloudAssetRef {
        guard result["version"] as? Int == 1, let raw = result["asset"] as? [String: Any] else {
            throw SyncError.invalidResponse("文档版本或原件引用缺失")
        }
        let ref = try CloudAssetStore.decode(raw)
        guard ref.isValidOriginal, ref.mime == CloudAssetStore.contentType(Data(), ext: format.ext) else {
            throw SyncError.invalidResponse("文档引用不符合请求格式")
        }
        return ref
    }

    static func validateOriginal(_ data: Data, format: DocumentFormat) throws {
        let part: String
        switch format {
        case .word: part = "word/document.xml"
        case .ppt: part = "ppt/presentation.xml"
        case .excel: part = "xl/workbook.xml"
        case .pdf:
            guard data.starts(with: Data("%PDF-".utf8)), data.suffix(1024).range(of: Data("%%EOF".utf8)) != nil else {
                throw SyncError.invalidPayload("PDF 文件不完整")
            }
            return
        }
        let archive = ZipReader(data: data)
        let types = try archive.data(for: "[Content_Types].xml")
        let main = try archive.data(for: part)
        guard !types.isEmpty, !main.isEmpty else { throw SyncError.invalidPayload("文档缺少主要内容") }
    }
}
