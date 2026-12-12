//
//  MessageRow.swift
//  BossAI
//
//  聊天消息行及其附属组件（Views 层）：
//  - 职责：单条消息的渲染（用户气泡 / AI 平铺内容 + 图片 + 文件卡片），以及
//    AI 回答的操作按钮（复制 / 重新生成）、引用来源展示、图片预览与缩略图解码。
//  - 交互流程：用户消息右对齐气泡；AI 消息左侧头像 + 全宽 Markdown 正文；
//    流式输出时显示闪烁光标，结束后出现复制/重新生成按钮与引用来源区。
//  - 关键设计决策：
//    1) 流式期间用 streamingText 实时展示文本，库里的 message.text 尚为空——
//       两条数据源在视图内合并，避免流式期间反复写库。
//    2) AssistantAnswerView / MessageImageView 实现 Equatable：
//       新消息流式渲染时历史行仅做值比较，零成本跳过，长会话滚动不卡。
//    3) 引用来源默认折叠到前 5 条（参考豆包），其余按需展开——此前来源列表比正文还长；
//       引用编号若未匹配到检索记录，明确提示"不能作为已核实证据"（防 AI 幻觉引用）。
//    4) 图片缩略图经 ImageThumbnailWorker actor 后台解码，限制最大像素，
//       避免大图在主线程解码造成掉帧与内存峰值。
//    5) 文件预览用 QuickLook，打开前先检查磁盘文件是否存在，失效引用给出明确空态。
//

import SwiftUI
import UIKit
import ImageIO

/// 消息行：用户右对齐气泡，AI 全宽平铺 + 头像 + 图片 + 文件卡片（ChatGPT 式）
struct MessageRow: View {
    @Environment(\.appTheme) private var theme
    /// 消息数据（role/text/imageData/sourcesJSON 等）
    let message: Message
    /// 非空表示这条消息正在流式输出，展示实时文本而非库里的空文本
    var streamingText: String? = nil
    /// 随消息展示的附件文件卡片
    var files: [StoredFile] = []
    /// 点击文件卡片时的预览回调
    var onPreview: (StoredFile) -> Void = { _ in }
    /// 是否为最后一条 AI 回复（决定是否显示「重新生成」）
    var isLastAssistant: Bool = false
    /// 「重新生成」回调；为 nil 时不显示按钮
    var onRegenerate: (() -> Void)? = nil
    /// 组图「继续生成剩余」回调；为 nil 时不显示按钮（历史消息也可用）
    var onResumeSeries: ((Message) -> Void)? = nil
    /// P0-68 深度思考中（最高档推理模型首字延迟 ~11s）：流式且无正文时显示"深度思考中…"
    var isReasoning: Bool = false
    /// 10-23 P0：这条消息是否仍处于"活跃流式"回合。
    /// 只有活跃流才允许画闪烁光标；已完成/失败/部分成功的历史空消息必须保持静止，
    /// 否则超时报错后仍会看到一个永不停的光标。
    var isLive: Bool = false

    /// 按角色分流：user 右对齐气泡；AI 左侧头像 + 平铺内容
    /// 该消息是否"以文字开头"——决定头像是否需要光学微调
    private var startsWithText: Bool {
        message.thumbnailData == nil && message.imageData == nil
            && message.extraImagesJSON == nil && files.isEmpty
    }

    /// 组图（10-24）：有元信息且有额外图片时走网格；单图/旧消息保持原渲染路径不变
    private var isSeriesMessage: Bool {
        // 只要带了组图元信息就走网格：1/2 成功时也要显示"已完成 1/2 · 失败 #2"
        message.seriesMeta != nil
    }

    /// 图片区（单图 / 组图 / 缺原图占位）。
    /// 抽成独立 @ViewBuilder：body 里再堆分支容易触发 SwiftUI 类型检查超时。
    @ViewBuilder
    private var imageSection: some View {
        if message.imageData == nil, !CloudAssetStore.references(message.imageAssetsJSON).isEmpty {
            if let meta = message.seriesMeta { Text(meta.statusLine).font(.caption).foregroundStyle(.secondary) }
            ForEach(Array(CloudAssetStore.references(message.imageAssetsJSON).enumerated()), id: \.offset) { _, asset in
                CloudMessageImage(asset: asset, owner: message.conversation?.ownerKey ?? "")
            }
        } else if isSeriesMessage, let meta = message.seriesMeta {
            SeriesImageGrid(messageID: message.id,
                            meta: meta,
                            firstImage: message.imageData,
                            extraImagesJSON: message.extraImagesJSON,
                            onResume: onResumeSeries == nil ? nil : { onResumeSeries?(message) })
        } else if let original = message.imageData {
            MessageImageView(thumbnailData: message.thumbnailData,
                             originalData: original,
                             canRegenerate: onRegenerate != nil,
                             onRegenerate: onRegenerate).equatable()
        } else if message.thumbnailData != nil {
            Text("原图未下载，无法放大/保存。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
        }
    }

    var body: some View {
        Group {
            if message.role == "user" {
                VStack(alignment: .trailing, spacing: 6) {
                    if !message.text.isEmpty {
                        Text(message.text)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(theme.userBubble,
                                        in: RoundedRectangle(cornerRadius: theme.cardRadius, style: .continuous))
                            .overlay {
                                // 极细的主题色描边：让气泡在深空底上浮起来
                                RoundedRectangle(cornerRadius: theme.cardRadius, style: .continuous)
                                    .strokeBorder(theme.accent.opacity(0.30), lineWidth: 1)
                            }
                            .textSelection(.enabled)
                    }
                    ForEach(files, id: \.id) { file in
                        FileCardView(file: file) { onPreview(file) }
                    }
                }
                .frame(maxWidth: theme.messageWidth, alignment: .trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            } else {
                // 10-23 视觉稳定性：间距统一为 12；以文字开头的消息，头像上移 2pt 做光学对齐
                // （对齐圆形视觉中心与首行文字重心，而不是两个视图的布局边界）
                HStack(alignment: .top, spacing: 12) {
                    AssistantAvatar(isReasoning: streamingText != nil && isReasoning)
                        .offset(y: startsWithText ? -2 : 0)
                    VStack(alignment: .leading, spacing: 8) {
                        // 10-23 P3：列表渲染用缩略图，全屏/保存/分享必须用原图，避免用户存下 400px 小图。
                        // 只有原图存在时才显示图片；原图缺失时显示"未下载原图"占位，不拿缩略图冒充原图。
                        imageSection
                        ForEach(files, id: \.id) { file in
                            FileCardView(file: file) { onPreview(file) }
                        }
                        // 两条数据源合并：流式期间用实时文本，否则用库里已存的正文
                        let content = streamingText ?? message.text
                        if !content.isEmpty {
                            AssistantAnswerView(text: content, sourcesJSON: message.sourcesJSON,
                                                streaming: streamingText != nil,
                                                isLastAssistant: isLastAssistant,
                                                onRegenerate: onRegenerate).equatable()
                        } else if message.imageData == nil && message.extraImagesJSON == nil && files.isEmpty {
                            // 既无文本也无图片/文件：仅"活跃流式"才显示等待态。
                            // 10-23 P0：失败/完成后残留的空消息不再画光标（此前会一直闪）。
                            if isLive {
                                if isReasoning {
                                    ReasoningIndicator()
                                } else {
                                    BlinkingCursor()
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: theme.messageWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            }
        }
    }
}

/// P0-68 深度思考文案（推理模型首字延迟期间显示）：图标已归并到 AssistantAvatar，
/// 这里只保留脉动文字，避免头像容器重复。
struct ReasoningIndicator: View {
    @State private var phase = false
    var body: some View {
        Text("深度思考中…")
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .opacity(phase ? 1.0 : 0.55)
            .padding(.vertical, 6)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { phase = true }
            }
            .accessibilityLabel("深度思考中")
    }
}

/// ChatGPT 式 AI 头像：10-23 升级为玻璃徽章；推理态复用同一 28×28 几何容器，
/// 只替换内部图标并加脉动动画，切换为正式回答时视觉重心不变。
private struct AssistantAvatar: View {
    @Environment(\.appTheme) private var theme
    var isReasoning = false
    @State private var phase = false
    var body: some View {
        Image(systemName: isReasoning ? "sparkles" : "sparkles")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isReasoning ? .secondary : theme.accent)
            .opacity(isReasoning ? (phase ? 1.0 : 0.35) : 1.0)
            .frame(width: 28, height: 28)
            .background(Circle().fill(isReasoning ? Color.secondary.opacity(0.12) : theme.accent.opacity(0.18)))
            .liquidGlassCompat(Circle(), elevated: !isReasoning)
            .accessibilityHidden(true)
            .onAppear {
                if isReasoning {
                    withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { phase = true }
                }
            }
    }
}

/// 流式输出尾部闪烁光标（替代 spinner）
private struct BlinkingCursor: View {
    @State private var visible = true
    var body: some View {
        Text("▍")
            .font(.body)
            .foregroundStyle(Color.accentColor)
            .opacity(visible ? 1 : 0.15)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { visible = false }
            }
            .accessibilityHidden(true)
    }
}

/// Only a small derivative is loaded by scrolling. Full bytes are fetched on tap.
private struct CloudMessageImage: View {
    let asset: CloudAssetRef
    let owner: String
    @State private var thumbnail: UIImage?
    @State private var original: Data?
    @State private var loadingOriginal = false
    @State private var errorText: String?
    @State private var fullscreen = false
    @State private var retry = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let thumbnail {
                Image(uiImage: thumbnail).resizable().scaledToFit()
                    .frame(maxWidth: 560, maxHeight: 420)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .onTapGesture { Task { await openOriginal() } }
                Button(loadingOriginal ? "正在下载原图…" : "查看原图") { Task { await openOriginal() } }
                    .font(.caption).disabled(loadingOriginal)
            } else if errorText == nil {
                ProgressView("正在读取图片…").padding()
            }
            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(.secondary)
                Button("重新读取") { retry += 1 }.font(.caption)
            }
        }
        .task(id: retry) {
            guard let session = CloudSession.capture(), session.owner == owner else { return }
            errorText = nil
            do {
                let small = asset.variants?["thumbnail"] ?? asset
                let data = try await CloudAssetStore.download(small, session: session)
                if !Task.isCancelled { thumbnail = UIImage(data: data) }
            } catch { errorText = "图片暂时没有读取成功，记录仍在，可以稍后重试。" }
        }
        .fullScreenCover(isPresented: $fullscreen) {
            if let original { ImageFullscreenView(data: original) }
        }
    }
    private func openOriginal() async {
        guard !loadingOriginal, let session = CloudSession.capture(), session.owner == owner else { return }
        loadingOriginal = true
        defer { loadingOriginal = false }
        do {
            let data = try await CloudAssetStore.download(asset, session: session)
            try session.validate()
            original = data; fullscreen = true
        } catch {
            errorText = "原图暂时没有下载完成，可以稍后重试。"
            DiagnosticQueue.shared.record(domain: "assets", stage: "image_download", code: "ASSET_DOWNLOAD_FAILED")
        }
    }
}

/// 文件预览弹窗（QuickLook + 分享/保存）
struct FilePreviewSheet: View {
    @Environment(\.appTheme) private var theme
    let file: StoredFile
    @Environment(\.dismiss) private var dismiss
    @State private var downloading = false
    @State private var downloadError: String?
    @State private var retry = 0
    @State private var recoveredURL: URL?

    private var url: URL { FileStore.url(for: file) }

    var body: some View {
        NavigationStack {
            Group {
                if file.ownerKey != HostedAccount.scopeKey || file.modelContext == nil {
                    ContentUnavailableView("请在原账号中重新打开文件", systemImage: "person.crop.circle")
                } else if recoveredURL == url || FileManager.default.fileExists(atPath: url.path) {
                    QuickLookPreview(url: url)
                        .id(url)
                } else if downloading {
                    ProgressView("正在下载文件…")
                } else if !file.cloudAssetJSON.isEmpty {
                    VStack(spacing: 12) {
                        Text(downloadError ?? "文件保存在云端，可以重新下载。")
                        Button("重新下载") { retry += 1 }
                    }.padding()
                } else {
                    ContentUnavailableView("文件已不存在", systemImage: "exclamationmark.triangle")
                }
            }
            .navigationTitle(file.name)
            .task(id: file.storedName + ":" + String(retry)) {
                guard !FileManager.default.fileExists(atPath: url.path),
                      !file.cloudAssetJSON.isEmpty,
                      let session = CloudSession.capture(), session.owner == file.ownerKey else { return }
                downloading = true
                defer { downloading = false }
                do {
                    try await CloudAssetHydrator.file(file, session: session)
                    recoveredURL = url
                } catch {
                    downloadError = "文件暂时没有下载完成，云端记录仍保留，可以稍后重试。"
                    DiagnosticQueue.shared.record(domain: "assets", stage: "file_download", code: "ASSET_DOWNLOAD_FAILED")
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if file.ownerKey == HostedAccount.scopeKey, file.modelContext != nil,
                       FileManager.default.fileExists(atPath: url.path) {
                        ShareLink(item: url) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
        }
    }
}


/// Value-only subview: streaming a new message does not reparse historical answers.
/// AI 回答正文子视图（值类型比较）：只有 text/sourcesJSON/streaming/isLastAssistant
/// 四个值都相同才跳过重渲染，流式新消息时历史行零成本复用。
private struct AssistantAnswerView: View, Equatable {
    /// 回答正文（流式期间为增量文本）
    let text: String
    /// 引用来源 JSON（由 CitationPresentation 解析）
    let sourcesJSON: String
    /// 是否处于流式输出中（流式时隐藏操作按钮，只显示光标）
    let streaming: Bool
    /// 是否为最后一条 AI 回复
    var isLastAssistant: Bool = false
    /// 重新生成回调
    var onRegenerate: (() -> Void)? = nil
    /// 复制按钮的"已复制"状态
    @State private var copied = false
    /// 值相等判断：数据没变就整行跳过 diff
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.sourcesJSON == rhs.sourcesJSON && lhs.streaming == rhs.streaming && lhs.isLastAssistant == rhs.isLastAssistant
    }
    var body: some View {
        // 投影：把正文拆成"引用标记剥离后的正文 + 来源列表"，正文交给 MarkdownView
        let projection = CitationPresentation.projection(text: text, json: sourcesJSON)
        VStack(alignment: .leading, spacing: 10) {
            MarkdownView(projection.body, collapseDisabled: streaming).equatable()
            if streaming {
                BlinkingCursor()
            } else {
                // ChatGPT 式：操作按钮在消息底部一排小图标
                HStack(spacing: 18) {
                    Button {
                        UIPasteboard.general.string = text; copied = true
                    } label: {
                        Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityIdentifier("copy-answer")
                    if isLastAssistant, let onRegenerate {
                        Button(action: onRegenerate) {
                            Label("重新生成", systemImage: "arrow.clockwise")
                                .font(.caption)
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityIdentifier("regenerate-answer")
                    }
                }
                if !projection.sources.isEmpty {
                    CitationSourcesView(sources: projection.sources, answer: projection.body)
                }
            }
        }
    }
}

/// 引用来源展示区：列出被正文实际引用的来源，未匹配的编号给出警示，另可查看全部检索记录
struct CitationSourcesView: View {
    /// 本轮检索得到的全部来源
    let sources: [CitationSource]
    /// 剥离引用标记后的回答正文（用于判断哪些来源被实际引用）
    let answer: String
    /// 是否弹出"全部检索记录"sheet
    @State private var showSearchRecords = false
    // P0-12：来源默认只展示前 5 条（参考豆包），其余折叠——此前源列表比正文还长
    @State private var showAllSources = false
    var body: some View {
        // cited：正文里真实引用（[N]）的来源；unknown：正文出现 [N] 但检索记录里没有的编号
        let cited = CitationPresentation.cited(sources, in: answer)
        let known = Set(sources.map(\.id))
        let unknown = CitationPresentation.referencedIDs(in: answer).subtracting(known).sorted()
        let visible = showAllSources ? cited : Array(cited.prefix(5))
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text("引用来源（\(cited.count) 条）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            // 检索了但没有一条被引用：如实告知，提示用户自行核对（防幻觉引用的诚实设计）
            if cited.isEmpty {
                Text("本轮检索了 \(sources.count) 条结果，但回答未标明具体引用，请核对原文。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            ForEach(visible) { source in CitationSourceRow(source: source) }
            if cited.count > 5 {
                Button(showAllSources ? "收起" : "展开其余 \(cited.count - 5) 条") {
                    withAnimation(.easeInOut(duration: 0.18)) { showAllSources.toggle() }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("toggle-sources")
            }
            // 正文引用了不存在的编号：橙色警示，明确声明"不能作为已核实证据"——AI 幻觉防呆
            if !unknown.isEmpty {
                Text("引用编号 \(unknown.map(String.init).joined(separator: "、")) 未匹配到检索记录，不能作为已核实证据。")
                    .font(.caption2).foregroundStyle(.orange)
            }
            // 检索条数多于被引用条数：提供入口查看全部原始检索记录，保证可溯源
            if sources.count > cited.count {
                Button("查看本轮检索记录（\(sources.count) 条）") { showSearchRecords = true }
                    .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("search-records")
            }
        }
        .sheet(isPresented: $showSearchRecords) {
            NavigationStack {
                List(sources) { source in CitationSourceRow(source: source) }
                    .navigationTitle("本轮检索记录")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("关闭") { showSearchRecords = false } } }
            }
        }
    }
}

/// 单条来源行：可点的标题链接 + 域名与日期；非法/不可用链接降级为纯文本并标注
private struct CitationSourceRow: View {
    /// 一条检索来源（id/label/url/domain/dateLabel）
    let source: CitationSource
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // 只放行 http/https 链接：其他 scheme（如 javascript:）直接降级为纯文本，防止注入
            if let url = URL(string: source.url), ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                Link("[\(source.id)] \(source.label)", destination: url)
                    .font(.caption)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("citation-\(source.id)")
            } else { Text("[\(source.id)] \(source.label) · 链接不可用").font(.caption) }
            Text(source.domain + " · " + source.dateLabel)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
    }
}

/// 消息内图片：列表用缩略图，点击/全屏/保存/分享用原图；避免用户存下小图。
private struct MessageImageView: View, Equatable {
    /// 列表展示的缩略图数据（可能为空，此时用原图解码缩略图）
    let thumbnailData: Data?
    /// 原图数据：全屏预览、保存相册、分享均走这里
    let originalData: Data
    /// 「换一版」按钮是否显示——转成 Bool 纳入 Equatable，避免 closure 不可比较导致状态不及时刷新
    let canRegenerate: Bool
    /// 10-22：外部的「换一版」动作。此前直接引用父视图的 onRegenerate，
    /// 但本结构是独立 View，作用域里找不到 → 编译失败。现在显式传参。
    var onRegenerate: (() -> Void)? = nil
    /// 后台解码出的列表缩略图
    @State private var thumbnail: UIImage?
    /// 缩略图解码中
    @State private var loading = true
    /// 是否打开全屏预览
    @State private var fullscreen = false
    /// 值相等判断：数据与可重新生成状态没变就跳过重渲染（解码不重复触发）
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.thumbnailData == rhs.thumbnailData && lhs.originalData == rhs.originalData && lhs.canRegenerate == rhs.canRegenerate
    }
    /// 单图在对话气泡里的最大高度：340pt。
    /// 取值的理由：低于 320 时名片/海报上的字看不清，高于 360 时 iPad 竖屏一屏放不下前后文。
    /// 只做「上限」不做固定高度——小图仍按原始比例显示，不会被拉伸。
    private static let maxInlineHeight: CGFloat = 340
    /// 内联图片最大宽度：iPhone 上气泡本来就窄，这个值不生效；
    /// iPad 横屏消息区可到 760pt，不加限制会让一张图横铺满屏（10-25 审查 §4.2）。
    private static let maxInlineWidth: CGFloat = 520

    var body: some View {
        Group {
            if let thumbnail {
                // 10-23：去掉固定 420pt 宽度上限（iPad 横向时图片缩在角落）。
                // 10-24 真机反馈：只限宽不限高 → iPad 竖屏的 3:4 海报直接占满整屏，把对话挤没。
                // 现在改为「限宽 + 限高」：等比缩放到 maxInlineHeight 以内，仍用 scaledToFit
                // （绝不 scaledToFill 裁切，否则名片文字/Logo/海报边缘会被切掉）；点图进全屏看原图。
                Image(uiImage: thumbnail).resizable().scaledToFit()
                    .frame(maxWidth: Self.maxInlineWidth, maxHeight: Self.maxInlineHeight, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .onTapGesture { fullscreen = true }
                    .contextMenu {
                        Button("保存到相册", systemImage: "square.and.arrow.down") {
                            if let original = UIImage(data: originalData) { UIImageWriteToSavedPhotosAlbum(original, nil, nil, nil) }
                        }
                        if canRegenerate {
                            Button(action: { onRegenerate?() }) {
                                Label("换一版", systemImage: "arrow.clockwise")
                            }
                        }
                    }
            } else if loading { ProgressView("正在读取图片…").frame(height: 120) }
            else { Text("图片无法读取，可尝试重新生成。").font(.footnote).foregroundStyle(.secondary) }
        }
        .accessibilityLabel("生成的图片，点按可放大查看")
        .fullScreenCover(isPresented: $fullscreen) {
            ImageFullscreenView(data: originalData)
        }
        .task(id: EquatableTuple(thumbnailData: thumbnailData, originalData: originalData)) {
            // 优先用预生成缩略图；没有则拿原图在 actor 后台解码，避免主线程解大图掉帧
            let source = thumbnailData ?? originalData
            let image = await ImageThumbnailWorker.shared.thumbnail(source)
            // 任务可能已被取消（视图销毁/数据变化），取消后不再写状态
            if !Task.isCancelled { thumbnail = image.map { UIImage(cgImage: $0) }; loading = false }
        }
    }
    /// 让 Data? + Data 能作为 .task(id:) 的标识
    private struct EquatableTuple: Equatable {
        let thumbnailData: Data?
        let originalData: Data
    }
}

/// 图片全屏预览：双指缩放、双击放大、保存与分享
private struct ImageFullscreenView: View {
    /// 图片原始数据
    let data: Data
    @Environment(\.dismiss) private var dismiss
    /// 保存成功标记（保存一次后按钮禁用，防止重复写入相册）
    @State private var saved = false
    /// 当前缩放倍数（1–6 倍钳制）
    @State private var scale: CGFloat = 1
    /// 手势结束时的缩放基数，下一次捏合从它累乘
    @State private var lastScale: CGFloat = 1
    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFit()
                        .scaleEffect(scale)
                        .gesture(
                            // 捏合缩放：以 lastScale 为基数累乘，钳制在 1–6 倍，防止缩过头
                            MagnificationGesture()
                                .onChanged { value in scale = min(6, max(1, lastScale * value)) }
                                .onEnded { _ in lastScale = scale }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                scale = scale > 1 ? 1 : 2; lastScale = scale
                            }
                        }
                }
            }
            .navigationTitle("图片预览").navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if let image = UIImage(data: data) {
                            UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil); saved = true
                        }
                    } label: {
                        Label(saved ? "已保存" : "保存", systemImage: saved ? "checkmark" : "square.and.arrow.down")
                    }
                    .disabled(saved)
                }
            }
        }
    }
}

/// 图片缩略图后台解码 actor：ImageIO 按最大边 1260px 出图，立即解码不延迟
actor ImageThumbnailWorker {
    static let shared = ImageThumbnailWorker()
    /// 生成缩略图；输入无效或任务已取消时返回 nil
    func thumbnail(_ data: Data) -> CGImage? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1260,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}
