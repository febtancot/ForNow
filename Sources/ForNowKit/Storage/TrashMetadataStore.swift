import Foundation

/// 回收站元数据的持久化；真实文件仍由 `StashFileStoring` 管理。
public protocol TrashMetadataStoring: AnyObject {
    func load() throws -> [TrashedItem]
    func save(_ items: [TrashedItem]) throws
}

/// 以独立 JSON 文件保存回收站项目及其清除时间。
public final class JSONTrashMetadataStore: TrashMetadataStoring {
    private let fileURL: URL
    private let fileManager: FileManager

    public init(fileURL: URL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
    }

    public func load() throws -> [TrashedItem] {
        // 逐条容错：单条记录不可读只跳过该条；读不完整的原文件会先备份。
        try ResilientJSONArray.load(TrashedItem.self, from: fileURL, fileManager: fileManager) {
            try save($0)
        }
    }

    public func save(_ items: [TrashedItem]) throws {
        let directory = fileURL.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(items).write(to: fileURL, options: .atomic)
    }
}
