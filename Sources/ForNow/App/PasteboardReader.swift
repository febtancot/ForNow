import AppKit
import ForNowKit

/// 从 `NSPasteboard` 读取内容，供 `PasteboardImporter` 归类。
struct NSPasteboardReader: PasteboardReading {
    let pasteboard: NSPasteboard

    init(_ pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    func fileURLs() -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
        return urls.filter { $0.isFileURL }
    }

    func imageData() -> (data: Data, fileExtension: String)? {
        if let data = pasteboard.data(forType: .png) {
            return (data, "png")
        }
        if let tiff = pasteboard.data(forType: .tiff) {
            // 统一转成 PNG，便于通用与拖出。
            if let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                return (png, "png")
            }
            return (tiff, "tiff")
        }
        return nil
    }

    func webURL() -> String? {
        if let url = NSURL(from: pasteboard) as URL?, !url.isFileURL {
            return url.absoluteString
        }
        // 纯文本恰好是 http(s) 链接时也视为链接。
        // 带空格/换行的文字（如以网址开头的笔记）不算链接，按文字保存原文。
        return pasteboard.string(forType: .string).flatMap(WebLinkDetector.webURLString(from:))
    }

    func plainText() -> String? {
        pasteboard.string(forType: .string)
    }
}

/// 将归类后的剪贴板内容写入仓库。
@MainActor
enum PasteboardCommit {
    /// 文件复制与哈希在后台完成，其余类型立即入库。
    /// - Returns: 实际入库数量与遇到的重复项（对应仓库中已有的项目，未入库）。
    @discardableResult
    static func commit(_ content: PasteboardContent, to store: StashStore) async -> (addedCount: Int, duplicates: [StashItem]) {
        switch content {
        case .files(let urls):
            let result = await store.importFiles(at: urls)
            return (result.added.count, result.duplicates)
        case .image(let data, let ext):
            if let result = try? store.addImageData(data, suggestedName: "剪贴板图片", fileExtension: ext) {
                return (result.item != nil ? 1 : 0, result.duplicates)
            }
            return (0, [])
        case .link(let url, let title):
            store.addLink(urlString: url, title: title)
            return (1, [])
        case .text(let text):
            store.addText(text)
            return (1, [])
        case .empty:
            return (0, [])
        }
    }
}
