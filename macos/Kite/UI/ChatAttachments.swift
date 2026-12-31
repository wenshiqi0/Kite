import AVKit
import Combine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// Android ItemBlocks.kt keeps document links inside prose. AttachmentPreview.kt renders
// consecutive pictures together and opens media and documents in an in-app preview.
enum ChatAttachmentKind {
    case image, audio, video, text, other

    init(_ file: AttachmentInfo) {
        let mime = chatAttachmentMIME(file.mime)
        let ext = (file.name as NSString).pathExtension.lowercased()
        let generic = mime.isEmpty || mime == "application/octet-stream"
        if isSVGChatAttachment(file) || mime.hasPrefix("image/") || generic && ["png", "jpg", "jpeg", "jfif", "webp", "gif", "bmp", "heic", "heif", "avif", "ico", "tif", "tiff"].contains(ext) {
            self = .image
        } else if mime.hasPrefix("video/") || (generic || mime == "application/ogg") && ["mp4", "webm", "mov", "mkv", "m4v", "3gp", "3g2", "avi", "mpeg", "mpg", "ogv"].contains(ext) {
            self = .video
        } else if mime.hasPrefix("audio/") || mime == "application/ogg" || generic && ["mp3", "m4a", "aac", "wav", "ogg", "oga", "opus", "flac", "amr", "aif", "aiff", "caf", "weba"].contains(ext) {
            self = .audio
        } else if mime.hasPrefix("text/") || ["application/json", "application/xml", "application/yaml"].contains(mime)
                    || ["txt", "md", "log", "json", "yaml", "yml", "csv", "tsv", "xml", "html", "css", "js", "ts", "py", "rs", "kt", "sh", "toml", "ini", "conf"].contains(ext) {
            self = .text
        } else {
            self = .other
        }
    }

    fileprivate var icon: String {
        switch self {
        case .image: "photo"
        case .audio: "waveform"
        case .video: "film"
        case .text: "doc.text"
        case .other: "doc"
        }
    }
}

private func chatAttachmentMIME(_ value: String) -> String {
    (value.components(separatedBy: ";").first ?? "").trimmingCharacters(in: .whitespaces).lowercased()
}

private func isSVGChatAttachment(_ file: AttachmentInfo) -> Bool {
    let mime = chatAttachmentMIME(file.mime)
    return mime == "image/svg+xml" || (file.name as NSString).pathExtension.lowercased() == "svg"
        && ["", "application/octet-stream", "application/xml", "text/xml", "text/plain", "image/*"].contains(mime)
}

func isInlineChatAttachment(_ file: AttachmentInfo) -> Bool {
    let kind = ChatAttachmentKind(file)
    return kind == .text || kind == .other
}

private let chatAttachmentLinkScheme = "kite-attachment"

func chatAttachmentLinkIndex(_ url: URL, count: Int) -> Int? {
    guard url.scheme?.lowercased() == chatAttachmentLinkScheme,
          let separator = url.absoluteString.firstIndex(of: ":") else { return nil }
    let argument = url.absoluteString[url.absoluteString.index(after: separator)...]
    guard let index = Int(argument), index >= 0, index < count,
          argument == String(index) else { return nil }
    return index
}

struct ChatAttachmentLinks {
    let model: ClientModel
    let files: [AttachmentInfo]
    let target: Destination
    let inspect: () -> Void
}

private struct ChatAttachmentLinksKey: EnvironmentKey {
    static let defaultValue: ChatAttachmentLinks? = nil
}

extension EnvironmentValues {
    var chatAttachmentLinks: ChatAttachmentLinks? {
        get { self[ChatAttachmentLinksKey.self] }
        set { self[ChatAttachmentLinksKey.self] = newValue }
    }
}

extension View {
    @ViewBuilder
    func chatAttachmentLinks(_ links: ChatAttachmentLinks?) -> some View {
        if let links { modifier(ChatAttachmentLinkPreview(links: links)) }
        else { self }
    }
}

private struct ChatAttachmentLinkPreview: ViewModifier {
    let links: ChatAttachmentLinks
    @Environment(\.openURL) private var openURL
    @Environment(\.openChatReadingPage) private var openPage

    func body(content: Content) -> some View {
        content
            .environment(\.chatAttachmentLinks, links)
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme?.lowercased() == chatAttachmentLinkScheme else {
                    openURL(url)
                    return .handled
                }
                guard let index = chatAttachmentLinkIndex(url, count: links.files.count),
                      links.model.destination == links.target else { return .discarded }
                links.inspect()
                openPage(ChatAttachmentPreview.page(model: links.model, file: links.files[index], target: links.target))
                return .handled
            })
    }
}

struct ChatAttachmentContent: View {
    let model: ClientModel
    let files: [AttachmentInfo]
    let context: String?
    var inlineMarkdown: String? = nil
    var streaming = false
    var expandedSpacing = false
    var authoritativeCopySource: String? = nil
    var inspect: () -> Void = {}
    var beginSelectionInspect: (() -> Void)? = nil
    var endSelectionInspect: () -> Void = {}
    @Environment(\.openChatReadingPage) private var openPage

    var body: some View {
        let destination = model.destination
        let target = context == destination.conversation && !destination.conversation.isEmpty ? destination : nil
        Group {
            if let inlineMarkdown {
                let links = target.map { ChatAttachmentLinks(model: model, files: files, target: $0, inspect: inspect) }
                ChatMarkdown(
                    source: inlineMarkdown,
                    streaming: streaming,
                    allowsAttachmentLinks: links != nil,
                    expandedSpacing: expandedSpacing,
                    authoritativeCopySource: authoritativeCopySource,
                    inspect: inspect,
                    beginSelectionInspect: beginSelectionInspect,
                    endSelectionInspect: endSelectionInspect
                )
                    .chatAttachmentLinks(links)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                        if let target, group.first.map(ChatAttachmentKind.init) == .image {
                            imageGroup(group, at: target)
                        } else {
                            ForEach(Array(group.enumerated()), id: \.offset) { _, file in
                                if let target {
                                    Button { open(file, at: target) } label: { fileLabel(file) }
                                        .buttonStyle(.plain).help(tr("chat_attachment_open"))
                                } else {
                                    fileLabel(file)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var groups: [[AttachmentInfo]] {
        var groups: [[AttachmentInfo]] = []
        for file in files {
            if ChatAttachmentKind(file) == .image, let last = groups.indices.last,
               groups[last].first.map(ChatAttachmentKind.init) == .image {
                groups[last].append(file)
            } else {
                groups.append([file])
            }
        }
        return groups
    }

    @ViewBuilder
    private func imageGroup(_ files: [AttachmentInfo], at target: Destination) -> some View {
        if files.count == 1, let file = files.first {
            ChatAttachmentThumbnail(model: model, file: file, target: target, square: false) { open(file, at: target) }
        } else {
            let count = files.count == 2 || files.count == 4 ? 2 : 3
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: count), spacing: 5) {
                ForEach(Array(files.enumerated()), id: \.offset) { _, file in
                    ChatAttachmentThumbnail(model: model, file: file, target: target, square: true) { open(file, at: target) }
                }
            }
        }
    }

    private func open(_ file: AttachmentInfo, at target: Destination) {
        guard model.destination == target else { return }
        inspect()
        openPage(ChatAttachmentPreview.page(model: model, file: file, target: target))
    }

    private func fileLabel(_ file: AttachmentInfo) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: file.name)
                    .font(.callout)
                    .foregroundStyle(KitePalette.text)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if file.size > 0 {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: file.size), countStyle: .file))
                        .font(.caption2)
                        .foregroundStyle(KitePalette.muted)
                }
            }
        } icon: {
            Image(systemName: ChatAttachmentKind(file).icon).foregroundStyle(KitePalette.link)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(KitePalette.toolSurface, in: shape)
        .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
        .contentShape(Rectangle())
    }
}

private struct ChatAttachmentThumbnail: View {
    private static let downloads = ChatAttachmentThumbnailDownloads()
    let model: ClientModel
    let file: AttachmentInfo
    let target: Destination
    let square: Bool
    let open: () -> Void
    @State private var attempt = 0
    @State private var loaded: (Request, Result<CGImage?, Error>)?

    private struct Request: Hashable {
        let target: Destination
        let file: AttachmentInfo
        let attempt: Int
    }

    var body: some View {
        let request = Request(target: target, file: file, attempt: attempt)
        let result = loaded?.0 == request ? loaded?.1 : nil
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let badgeShape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Group {
            if square { KitePalette.toolSurface.aspectRatio(1, contentMode: .fit) }
            else { KitePalette.toolSurface.frame(height: 156) }
        }
        .overlay {
            switch result {
            case .success(let image):
                Button(action: open) {
                    GeometryReader { geometry in
                        if let image {
                            let long = !square && image.height > 2 * image.width
                            Image(decorative: image, scale: 1).resizable()
                                .aspectRatio(contentMode: square || long ? .fill : .fit)
                                .frame(width: geometry.size.width, height: geometry.size.height,
                                       alignment: long ? .top : .center).clipped()
                                .background(isSVGChatAttachment(file) ? Color.white : Color.clear)
                                .overlay(alignment: .bottomTrailing) {
                                    if long {
                                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                                            .font(.caption)
                                            .foregroundStyle(KitePalette.text)
                                            .padding(6)
                                            .background(KitePalette.surface.opacity(0.88), in: badgeShape)
                                            .overlay {
                                                badgeShape.strokeBorder(KitePalette.line, lineWidth: 1)
                                                    .allowsHitTesting(false)
                                            }
                                            .padding(6).accessibilityHidden(true)
                                    }
                                }
                        } else {
                            Label(file.name, systemImage: "photo")
                                .lineLimit(2)
                                .font(.caption)
                                .foregroundStyle(KitePalette.muted)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(file.name)
                .accessibilityLabel(file.name).accessibilityHint(tr("chat_attachment_open"))
            case .failure:
                VStack(spacing: 4) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(KitePalette.error)
                        .accessibilityHidden(true)
                    Text(tr("chat_attachment_failed"))
                        .font(.caption2)
                        .foregroundStyle(KitePalette.error)
                        .multilineTextAlignment(.center)
                    Button(tr("retry")) { attempt += 1 }
                        .buttonStyle(KiteSecondaryButtonStyle(minHeight: 22, horizontalPadding: 8, cornerRadius: 6))
                }.padding(4)
            case nil:
                ProgressView()
                    .controlSize(.small)
                    .tint(KitePalette.running)
                    .accessibilityLabel(tr("chat_attachment_loading"))
            }
        }
        .clipShape(shape)
        .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
        .task(id: request, priority: .utility) {
            do {
                let data = try await Self.downloads.load {
                    guard model.destination == target else { throw CancellationError() }
                    return try await model.loadChatAttachment(context: target.conversation, file: file)
                }
                let image = await decodeChatAttachmentImage(data, file: file, maxPixels: 720)
                try Task.checkCancellation()
                guard model.destination == target else { return }
                loaded = (request, .success(image))
            } catch {
                guard !Task.isCancelled, !(error is CancellationError), model.destination == target else { return }
                loaded = (request, .failure(error))
            }
        }
    }
}

// Every Core download opens an SSH exec channel. Limit speculative thumbnail reads
// and leave explicit previews free to start while the thumbnails are queued.
@MainActor
final class ChatAttachmentThumbnailDownloads {
    private var active = 0
    private var queued: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    func load(_ fetch: @MainActor () async throws -> Data) async throws -> Data {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if active < 2 {
                    active += 1
                    continuation.resume()
                } else {
                    queued.append((id, continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
        defer {
            if queued.isEmpty { active -= 1 }
            else { queued.removeFirst().continuation.resume() }
        }
        try Task.checkCancellation()
        return try await fetch()
    }

    private func cancel(_ id: UUID) {
        guard let index = queued.firstIndex(where: { $0.id == id }) else { return }
        queued.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

func decodeChatAttachmentImage(_ data: Data, file: AttachmentInfo, maxPixels: Int) async -> CGImage? {
    guard !Task.isCancelled else { return nil }
    let imageData: Data
    if isSVGChatAttachment(file) {
        guard let png = renderAttachmentSvg(bytes: data, maxPixels: UInt32(maxPixels)) else { return nil }
        imageData = png
    } else {
        imageData = data
    }
    guard let source = CGImageSourceCreateWithData(imageData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixels
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
}

private func chatAttachmentGIFAnimation(_ data: Data, file: AttachmentInfo) -> Data? {
    guard chatAttachmentMIME(file.mime) == "image/gif" || (file.name as NSString).pathExtension.lowercased() == "gif",
          let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let type = CGImageSourceGetType(source), type as String == UTType.gif.identifier,
          let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = info[kCGImagePropertyPixelWidth] as? Int,
          let height = info[kCGImagePropertyPixelHeight] as? Int,
          (1...2048).contains(width), (1...2048).contains(height) else { return nil }
    let frames = CGImageSourceGetCount(source)
    guard frames > 1, frames <= 32_000_000 / (width * height) else { return nil }
    return data
}

struct ChatAttachmentText {
    let text: String
    let truncated: Bool

    init(data: Data, maxBytes: Int = 128 * 1024) {
        let prefix = data.prefix(3)
        let littleEndian = prefix.starts(with: [0xFF, 0xFE])
        let bigEndian = prefix.starts(with: [0xFE, 0xFF])
        let hasUTF16BOM = littleEndian || bigEndian
        let bomSize = hasUTF16BOM ? 2 : (prefix.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0)
        let bytes = data.dropFirst(bomSize)
        let byteCount = min(bytes.count, max(0, maxBytes))
        let start = bytes.startIndex
        var end = start + byteCount
        truncated = end < bytes.endIndex
        if hasUTF16BOM {
            end -= byteCount % 2
            var units = stride(from: start, to: end, by: 2).map { index -> UInt16 in
                let a = UInt16(bytes[index])
                let b = UInt16(bytes[index + 1])
                return littleEndian ? a | (b << 8) : (a << 8) | b
            }
            if truncated, let last = units.last, (0xD800...0xDBFF).contains(last) { units.removeLast() }
            if !truncated, byteCount % 2 != 0 { units.append(0xFFFD) }
            text = String(decoding: units, as: UTF16.self)
        } else {
            if truncated {
                while end > start, bytes[end] & 0xC0 == 0x80 { end -= 1 }
            }
            text = String(decoding: bytes[start..<end], as: UTF8.self)
        }
    }
}

func chatAttachmentSaveName(_ name: String) -> String {
    let leaf = name.unicodeScalars.split(whereSeparator: { [0x2F, 0x5C, 0x3A].contains($0.value) }).last
    let safe = leaf?.filter { !CharacterSet.controlCharacters.contains($0) } ?? []
    let clean = String(String.UnicodeScalarView(safe))
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let filename = String(clean.drop(while: { $0 == "." })).trimmingCharacters(in: .whitespaces)
    let ext = (filename as NSString).pathExtension
    let suffix = !ext.isEmpty && ext.utf8.count <= 24 ? "." + ext : ""
    let stem = suffix.isEmpty ? filename : (filename as NSString).deletingPathExtension
    var length = suffix.utf8.count
    let shortened = stem.prefix(while: { character in
        length += character.utf8.count
        return length <= 240
    })
    return (shortened.isEmpty ? "attachment" : String(shortened)) + suffix
}

private final class ChatAttachmentMediaFile {
    let asset: AVURLAsset
    private let directory: URL

    private init(directory: URL, url: URL) {
        self.directory = directory
        asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
        ])
    }

    static func create(data: Data, file: AttachmentInfo) async throws -> ChatAttachmentMediaFile {
        try Task.checkCancellation()
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("kite-preview-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let mime = chatAttachmentMIME(file.mime)
        let ext = (["application/octet-stream", "application/ogg"].contains(mime) ? nil : UTType(mimeType: mime)?.preferredFilenameExtension)
            ?? (chatAttachmentSaveName(file.name) as NSString).pathExtension
        let validExtension = !ext.isEmpty && ext.utf8.count <= 12 && ext.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
        let url = directory.appendingPathComponent(validExtension ? "media.\(ext)" : "media", isDirectory: false)
        let local = ChatAttachmentMediaFile(directory: directory, url: url)
        try data.write(to: url, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try Task.checkCancellation()
        return local
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

struct ChatAttachmentPreview: View {
    let model: ClientModel
    let file: AttachmentInfo
    let target: Destination
    @State private var state = LoadState.loading
    @State private var attempt = 0
    @State private var saveURL: URL?
    @State private var saveFailed = false

    private enum LoadState {
        case loading, failed, loaded(Data, Content)
    }

    private enum Content {
        case image(CGImage, animation: Data?), text(ChatAttachmentText), media(ChatAttachmentMediaFile), unsupported, failed
    }

    static func page(model: ClientModel, file: AttachmentInfo, target: Destination) -> ChatReadingPage {
        let width: CGFloat? = switch ChatAttachmentKind(file) {
        case .image, .video: 720
        case .text: 620
        default: nil
        }
        return ChatReadingPage(title: file.name, preferredWidth: width) {
            ChatAttachmentPreview(model: model, file: file, target: target)
        }
    }

    var body: some View {
        if model.destination == target {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    if file.size > 0 {
                        Label(ByteCountFormatter.string(fromByteCount: Int64(clamping: file.size), countStyle: .file),
                              systemImage: ChatAttachmentKind(file).icon)
                            .font(.callout).foregroundStyle(KitePalette.muted)
                    }
                    Spacer(minLength: 4)
                    Button(action: chooseSaveLocation) {
                        Label(tr("chat_attachment_save_as"), systemImage: "arrow.down.to.line")
                    }
                    .buttonStyle(KiteSecondaryButtonStyle())
                    .disabled(saveURL != nil || bytes == nil)
                }
                preview.frame(maxWidth: .infinity, maxHeight: .infinity)
                if saveFailed {
                    Label(tr("chat_attachment_save_failed"), systemImage: "exclamationmark.circle")
                        .foregroundStyle(KitePalette.error)
                        .font(.callout)
                }
            }
            .padding(16)
            .task(id: attempt) { await load() }
            .task(id: saveURL) { await save() }
        }
    }

    @ViewBuilder
    private var preview: some View {
        let textShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        switch state {
        case .loading:
            ProgressView(tr("chat_attachment_loading"))
                .tint(KitePalette.running)
                .foregroundStyle(KitePalette.muted)
        case .failed, .loaded(_, .failed):
            VStack(spacing: 10) {
                Label(tr("chat_attachment_failed"), systemImage: "exclamationmark.circle")
                    .foregroundStyle(KitePalette.error)
                Button(tr("retry")) { attempt += 1 }
                    .buttonStyle(KiteSecondaryButtonStyle())
                    .disabled(saveURL != nil)
            }
        case .loaded(_, .unsupported):
            Label(tr("chat_attachment_unsupported"), systemImage: "doc").foregroundStyle(KitePalette.muted)
        case .loaded(_, .image(let image, let animation)):
            ChatAttachmentImagePreview(image: image, name: file.name,
                                       svg: isSVGChatAttachment(file), animation: animation)
        case .loaded(_, .text(let value)):
            if value.text.isEmpty {
                Text(tr("chat_attachment_empty_text")).foregroundStyle(KitePalette.muted)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    if value.truncated {
                        Text(tr("chat_attachment_text_truncated"))
                            .font(.caption)
                            .foregroundStyle(KitePalette.warning)
                    }
                    ScrollView {
                        Text(verbatim: value.text)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(KitePalette.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentMargins(12, for: .scrollContent)
                    .background(KitePalette.toolSurface, in: textShape)
                    .overlay { textShape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
                }
            }
        case .loaded(_, .media(let file)):
            ChatAttachmentMediaPreview(file: file, audio: ChatAttachmentKind(self.file) == .audio)
        }
    }

    private var bytes: Data? {
        if case .loaded(let bytes, _) = state { return bytes }
        return nil
    }

    private func load() async {
        guard model.destination == target else { return }
        state = .loading
        saveFailed = false
        do {
            let data = try await model.loadChatAttachment(context: target.conversation, file: file)
            let content = try await prepare(data: data, file: file)
            try Task.checkCancellation()
            guard model.destination == target else { return }
            state = .loaded(data, content)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), model.destination == target else { return }
            state = .failed
        }
    }

    private func prepare(data: Data, file: AttachmentInfo) async throws -> Content {
        let kind = ChatAttachmentKind(file)
        switch kind {
        case .image:
            if let image = await decodeChatAttachmentImage(data, file: file, maxPixels: 4096) {
                return .image(image, animation: chatAttachmentGIFAnimation(data, file: file))
            }
        case .text:
            return .text(ChatAttachmentText(data: data))
        case .audio, .video:
            let local: ChatAttachmentMediaFile
            do { local = try await ChatAttachmentMediaFile.create(data: data, file: file) }
            catch is CancellationError { throw CancellationError() }
            catch { return .failed }
            do {
                let playable = try await local.asset.load(.isPlayable)
                let tracks = try await local.asset.loadTracks(withMediaType: kind == .audio ? .audio : .video)
                if playable && !tracks.isEmpty { return .media(local) }
            } catch {
                try Task.checkCancellation()
            }
        case .other:
            break
        }
        return .unsupported
    }

    private func chooseSaveLocation() {
        guard model.destination == target, bytes != nil, saveURL == nil else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = chatAttachmentSaveName(file.name)
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url, url.isFileURL, model.destination == target {
            saveFailed = false
            saveURL = url
        }
    }

    private func save() async {
        guard let saveURL, let bytes, model.destination == target else { return }
        var failed = false
        do { try await writeChatAttachment(bytes, to: saveURL) }
        catch { failed = true }
        guard !Task.isCancelled, model.destination == target else { return }
        saveFailed = failed
        self.saveURL = nil
    }
}

private func writeChatAttachment(_ data: Data, to url: URL) async throws {
    try Task.checkCancellation()
    try data.write(to: url, options: .atomic)
}

private struct ChatAttachmentImagePreview: View {
    let image: CGImage
    let name: String
    let svg: Bool
    let animation: Data?
    @State private var zoom = CGFloat(1)
    @GestureState private var magnification = CGFloat(1)

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geometry in
                let viewport = geometry.size
                let width = CGFloat(image.width)
                let height = CGFloat(image.height)
                let fit = min(viewport.width / width, viewport.height / height)
                let scale = fit * min(8, max(1, zoom * magnification))
                ScrollView([.horizontal, .vertical]) {
                    Group {
                        if let animation {
                            ChatAttachmentAnimatedImage(data: animation).accessibilityLabel(name)
                        } else {
                            Image(image, scale: 1, label: Text(verbatim: name)).resizable()
                        }
                    }
                        .frame(width: width * scale, height: height * scale)
                        .background(svg ? Color.white : Color.clear)
                        .frame(minWidth: viewport.width, minHeight: viewport.height)
                }
                .simultaneousGesture(MagnifyGesture()
                    .updating($magnification) { value, state, _ in state = value.magnification }
                    .onEnded { zoom = min(8, max(1, zoom * $0.magnification)) })
            }
            HStack(spacing: 4) {
                Spacer()
                Button { zoom = max(1, zoom / 2) } label: { Image(systemName: "minus.magnifyingglass").font(.system(size: 13, weight: .medium)) }
                    .buttonStyle(KiteIconButtonStyle())
                    .help(tr("chat_attachment_zoom_out")).accessibilityLabel(tr("chat_attachment_zoom_out")).disabled(zoom <= 1)
                Button { zoom = min(8, zoom * 2) } label: { Image(systemName: "plus.magnifyingglass").font(.system(size: 13, weight: .medium)) }
                    .buttonStyle(KiteIconButtonStyle())
                    .help(tr("chat_attachment_zoom_in")).accessibilityLabel(tr("chat_attachment_zoom_in")).disabled(zoom >= 8)
            }
        }
    }
}

private struct ChatAttachmentAnimatedImage: NSViewRepresentable {
    let data: Data
    @Environment(\.workspacePageActive) private var active

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.image = NSImage(data: data)
        view.animates = active
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) { view.animates = active }

    static func dismantleNSView(_ view: NSImageView, coordinator: Void) {
        view.animates = false
    }
}

private struct ChatAttachmentMediaPreview: View {
    let file: ChatAttachmentMediaFile
    let audio: Bool
    @Environment(\.workspacePageActive) private var active
    @State private var player: AVPlayer?
    @State private var loading = true
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        Group {
            if failed {
                VStack(spacing: 10) {
                    Label(tr("chat_attachment_playback_failed"), systemImage: "exclamationmark.circle")
                        .foregroundStyle(KitePalette.error)
                    Button(tr("retry")) { attempt += 1 }
                        .buttonStyle(KiteSecondaryButtonStyle())
                }
            } else if let player, let item = player.currentItem {
                ChatAttachmentPlayerView(player: active ? player : nil)
                    .frame(height: audio ? 72 : nil)
                    .overlay { if loading { ProgressView().controlSize(.small).tint(KitePalette.running) } }
                    .onReceive(item.publisher(for: \.status).receive(on: RunLoop.main)) { status in
                        guard self.player?.currentItem === item else { return }
                        loading = status == .unknown
                        if status == .failed { failed = true }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item).receive(on: RunLoop.main)) { _ in
                        if self.player?.currentItem === item { failed = true }
                    }
            } else {
                ProgressView(tr("chat_attachment_loading"))
                    .tint(KitePalette.running)
                    .foregroundStyle(KitePalette.muted)
            }
        }
        .task(id: attempt) {
            let player = AVPlayer(playerItem: AVPlayerItem(asset: file.asset))
            player.allowsExternalPlayback = false
            self.player = player
            loading = true
            failed = false
        }
        .onChange(of: active) { _, visible in
            if !visible { player?.pause() }
        }
        .onDisappear { player?.pause(); player = nil }
    }
}

private struct ChatAttachmentPlayerView: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.allowsVideoFrameAnalysis = false
        view.updatesNowPlayingInfoCenter = false
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Void) {
        view.player?.pause()
        view.player = nil
    }
}
