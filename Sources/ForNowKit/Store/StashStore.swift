import Foundation
import Combine

/// 暂存内容的内存 + 持久化仓库。数组顺序即界面顺序（index 0 在最上方）。
///
/// - 新加入的一批项目整体插入到顶部，且保持批内原有顺序。
/// - 所有变更立即写盘；移入回收站时保留真实文件，满 30 天后才永久删除。
@MainActor
public final class StashStore: ObservableObject {
    @Published public private(set) var items: [StashItem] = []
    @Published public private(set) var trashItems: [TrashedItem] = []

    private let metadataStore: StashMetadataStoring
    private let trashMetadataStore: TrashMetadataStoring
    private let now: () -> Date
    private let trashRetentionInterval: TimeInterval
    /// 只有早于此时间创建的文字项才可能是旧拖放路径误建的 TXT 副本；nil 表示不设时间界限。
    private let legacyTextDropCutoff: Date?
    public let fileStorage: StashFileStoring

    public init(metadataStore: StashMetadataStoring,
                trashMetadataStore: TrashMetadataStoring,
                fileStorage: StashFileStoring,
                trashRetentionDays: Int = 30,
                legacyTextDropCutoff: Date? = nil,
                now: @escaping () -> Date = Date.init) {
        self.legacyTextDropCutoff = legacyTextDropCutoff
        self.metadataStore = metadataStore
        self.trashMetadataStore = trashMetadataStore
        self.fileStorage = fileStorage
        self.trashRetentionInterval = TimeInterval(max(1, trashRetentionDays)) * 24 * 60 * 60
        self.now = now
    }

    /// 默认实现：Application Support/ForNow 下的 JSON + Files 目录。
    public static func makeDefault(defaults: UserDefaults = .standard) -> StashStore {
        let metadata = JSONMetadataStore(fileURL: AppPaths.metadataURL())
        let trashMetadata = JSONTrashMetadataStore(fileURL: AppPaths.trashMetadataURL())
        let files = DiskFileStorage(rootDirectory: AppPaths.filesDirectory())
        let store = StashStore(metadataStore: metadata,
                               trashMetadataStore: trashMetadata,
                               fileStorage: files,
                               legacyTextDropCutoff: legacyTextDropCutoff(in: defaults))
        store.load()
        return store
    }

    /// 旧 TXT 拖放迁移的时间界限：首次运行带界限的版本时记下当前时间，之后固定不变。
    /// 此后新建的文字项都是用户有意录入的，不再参与与 TXT 文件的对账。
    static func legacyTextDropCutoff(in defaults: UserDefaults, now: Date = Date()) -> Date {
        let key = "migration.legacyTextDropCutoff"
        if let stored = defaults.object(forKey: key) as? Date { return stored }
        defaults.set(now, forKey: key)
        return now
    }

    // MARK: - 读取

    public func load() {
        items = (try? metadataStore.load()) ?? []
        trashItems = ((try? trashMetadataStore.load()) ?? [])
            .sorted { $0.trashedAt > $1.trashedAt }
        // 两份元数据跨文件写入时若进程恰好中断，可能暂时同时出现同一 id。
        // 活动列表优先，避免到期清理误删已恢复文件。
        let activeIDs = Set(items.map(\.id))
        let countBeforeReconciliation = trashItems.count
        trashItems.removeAll { activeIDs.contains($0.id) }
        if trashItems.count != countBeforeReconciliation { persistTrash() }
        purgeExpiredTrash()
        // 进程退出后没有任务仍在运行；允许用户重试，避免永久显示「转写中」。
        for item in items + trashItems.map(\.item) {
            if var transcription = item.transcription, transcription.status.isInProgress {
                transcription.status = .interrupted
                setTranscription(transcription, for: item.id)
            }
        }
        if pinLockedItemsToTop() { persist() }
        backfillContentHashes()
        reconcileLegacyTextDropsMatchingTXTFiles()
    }

    /// 为缺少内容哈希的历史项目补算哈希并持久化（一次性迁移），
    /// 使去重对去重功能上线前入库的旧文件同样生效。
    private func backfillContentHashes() {
        var changed = false
        for index in items.indices where items[index].contentHash == nil {
            let item = items[index]
            if item.isContentDeduplicatedFile,
               let url = absoluteURL(for: item),
               let hash = ContentHasher.sha256Hex(ofFileAt: url) {
                items[index].contentHash = hash
                changed = true
            }
        }
        if changed { persist() }
    }

    public var count: Int { items.count }

    public var trashCount: Int { trashItems.count }

    public var activeByteSize: Int64 { items.reduce(0) { $0 + ($1.byteSize ?? 0) } }

    public var trashByteSize: Int64 { trashItems.reduce(0) { $0 + ($1.item.byteSize ?? 0) } }

    public var activeByteSizeText: String {
        ByteCountFormatter.string(fromByteCount: activeByteSize, countStyle: .file)
    }

    public var trashByteSizeText: String {
        ByteCountFormatter.string(fromByteCount: trashByteSize, countStyle: .file)
    }

    public var totalByteSize: Int64 { fileStorage.totalByteSize() }

    public var totalByteSizeText: String {
        ByteCountFormatter.string(fromByteCount: totalByteSize, countStyle: .file)
    }

    public func absoluteURL(for item: StashItem) -> URL? {
        guard let relativePath = item.relativePath else { return nil }
        return fileStorage.absoluteURL(for: relativePath)
    }

    public func audioItem(id: UUID) -> StashItem? {
        (items.first { $0.id == id } ?? trashItems.first { $0.id == id }?.item)
            .flatMap { $0.kind == .audio ? $0 : nil }
    }

    /// 后台完成时按 ID 更新最新副本，保留备注/锁定等并发编辑；不复活已删除项目。
    @discardableResult
    public func setTranscription(_ transcription: AudioTranscription, for id: UUID) -> Bool {
        if let index = items.firstIndex(where: { $0.id == id && $0.kind == .audio }) {
            items[index].transcription = transcription
            persist()
            return true
        }
        if let index = trashItems.firstIndex(where: { $0.id == id && $0.item.kind == .audio }) {
            let entry = trashItems[index]
            var item = entry.item
            item.transcription = transcription
            trashItems[index] = TrashedItem(item: item, trashedAt: entry.trashedAt)
            persistTrash()
            return true
        }
        return false
    }

    /// 若 URL 正是仓库中某个项目的受管文件/目录，则返回该项目。
    /// 这条路径级防线用于阻止把面板里的项目直接拖回面板；目录无需依赖内容哈希。
    public func existingItem(forManagedURL url: URL) -> StashItem? {
        guard url.isFileURL else { return nil }
        let candidate = canonicalFileURL(url)
        let root = canonicalFileURL(fileStorage.rootDirectory)
        guard candidate.path == root.path || candidate.path.hasPrefix(root.path + "/") else { return nil }
        return items.first { item in
            guard let managedURL = absoluteURL(for: item) else { return false }
            return canonicalFileURL(managedURL) == candidate
        }
    }

    // MARK: - 写入（文字 / 链接）

    @discardableResult
    public func addText(_ raw: String) -> StashItem {
        let item = StashItem.makeText(raw)
        insert([item])
        return item
    }

    @discardableResult
    public func addLink(urlString: String, title: String?) -> StashItem {
        let item = StashItem.makeLink(urlString: urlString, title: title)
        insert([item])
        return item
    }

    // MARK: - 写入（文件 / 图片）

    /// 复制一批文件/文件夹进暂存目录，作为一批插入顶部（保持顺序）。失败的逐个跳过并回传错误。
    /// 与已有项目内容相同的文件不重复入库，对应已有项目放入 `duplicates`。
    @discardableResult
    public func addFiles(at urls: [URL]) -> (added: [StashItem], errors: [Error], duplicates: [StashItem]) {
        var created: [StashItem] = []
        var errors: [Error] = []
        var managedDuplicates: [StashItem] = []
        for url in urls {
            if let existing = existingItem(forManagedURL: url) {
                managedDuplicates.append(existing)
                continue
            }
            do {
                created.append(try makeItem(forFileAt: url))
            } catch {
                errors.append(error)
            }
        }
        let duplicates = uniqueItems(managedDuplicates + insert(created))
        // 返回仓库中实际入库的副本（含内容哈希），保持批内顺序。
        let added = created.compactMap { staged in items.first(where: { $0.id == staged.id }) }
        return (added, errors, duplicates)
    }

    /// `addFiles(at:)` 的异步版本：复制与内容哈希在后台线程完成，大文件不阻塞界面。
    /// 界面入口（拖入、粘贴、外部应用发送）应使用这一版本。
    @discardableResult
    public func importFiles(at urls: [URL]) async -> (added: [StashItem], errors: [Error], duplicates: [StashItem]) {
        var managedDuplicates: [StashItem] = []
        var pending: [URL] = []
        for url in urls {
            if let existing = existingItem(forManagedURL: url) {
                managedDuplicates.append(existing)
            } else {
                pending.append(url)
            }
        }
        let storage = fileStorage
        let staged = await Task.detached(priority: .userInitiated) {
            pending.map { url in Result { try Self.stagedItem(forFileAt: url, in: storage) } }
        }.value
        var created: [StashItem] = []
        var errors: [Error] = []
        for result in staged {
            switch result {
            case .success(let item): created.append(item)
            case .failure(let error): errors.append(error)
            }
        }
        let duplicates = uniqueItems(managedDuplicates + insert(created))
        let added = created.compactMap { staged in items.first(where: { $0.id == staged.id }) }
        return (added, errors, duplicates)
    }

    /// 将剪贴板/内存中的图片数据写入暂存目录并入库；内容重复时不入库，
    /// `item` 为 nil、对应已有项目放入 `duplicates`。
    @discardableResult
    public func addImageData(_ data: Data, suggestedName: String, fileExtension: String) throws -> (item: StashItem?, duplicates: [StashItem]) {
        let stored = try fileStorage.importData(data, suggestedName: suggestedName, fileExtension: fileExtension)
        let pixelSize = ImageMetadata.pixelSize(ofFileAt: fileStorage.absoluteURL(for: stored.relativePath))
        let item = StashItem.makeImage(stored: stored, pixelSize: pixelSize)
        let duplicates = insert([item])
        let storedItem = duplicates.isEmpty ? items.first(where: { $0.id == item.id }) : nil
        return (storedItem, duplicates)
    }

    /// 将录音数据写入暂存目录并入库（m4a）。
    @discardableResult
    public func addAudio(data: Data, suggestedName: String, durationSeconds: Double) throws -> StashItem {
        let stored = try fileStorage.importData(data, suggestedName: suggestedName, fileExtension: "m4a")
        let item = StashItem.makeAudio(stored: stored, durationSeconds: durationSeconds)
        let duplicates = insert([item])
        return duplicates.first ?? items.first(where: { $0.id == item.id }) ?? item
    }

    // MARK: - 预备项目（复制文件但不插入，供拖入/粘贴时按顺序批量插入）

    /// 复制文件进暂存目录并生成项目，但不插入列表。
    public func stageFile(at url: URL) throws -> StashItem {
        try makeItem(forFileAt: url)
    }

    /// `stageFile(at:)` 的异步版本：复制与内容哈希在后台线程完成。
    public func stageFileInBackground(at url: URL) async throws -> StashItem {
        let storage = fileStorage
        return try await Task.detached(priority: .userInitiated) {
            try Self.stagedItem(forFileAt: url, in: storage)
        }.value
    }

    /// 将图片数据写入暂存目录并生成项目，但不插入列表。
    public func stageImageData(_ data: Data, suggestedName: String, fileExtension: String) throws -> StashItem {
        let stored = try fileStorage.importData(data, suggestedName: suggestedName, fileExtension: fileExtension)
        let pixelSize = ImageMetadata.pixelSize(ofFileAt: fileStorage.absoluteURL(for: stored.relativePath))
        return StashItem.makeImage(stored: stored, pixelSize: pixelSize)
    }

    /// 将音频 provider 的数据表示写入暂存目录，但暂不插入列表。
    public func stageAudioData(_ data: Data, suggestedName: String, fileExtension: String) throws -> StashItem {
        let stored = try fileStorage.importData(data, suggestedName: suggestedName, fileExtension: fileExtension)
        return StashItem.makeAudio(stored: stored, durationSeconds: nil, displayName: stored.originalName)
    }

    private func makeItem(forFileAt url: URL) throws -> StashItem {
        try Self.stagedItem(forFileAt: url, in: fileStorage)
    }

    /// 复制文件并生成带内容哈希的项目。不触碰仓库状态，可在任意线程执行。
    private nonisolated static func stagedItem(forFileAt url: URL,
                                               in fileStorage: StashFileStoring) throws -> StashItem {
        let stored = try fileStorage.importFile(at: url)
        let storedURL = fileStorage.absoluteURL(for: stored.relativePath)
        let kind = StashItem.inferredKind(forFileName: stored.originalName, isDirectory: url.hasDirectoryPath)
        var item: StashItem
        switch kind {
        case .image:
            item = StashItem.makeImage(stored: stored, pixelSize: ImageMetadata.pixelSize(ofFileAt: storedURL))
        case .audio:
            item = StashItem.makeAudio(stored: stored, durationSeconds: nil, displayName: stored.originalName)
        default:
            item = StashItem.makeFile(stored: stored)
        }
        item.contentHash = ContentHasher.sha256Hex(ofFileAt: storedURL)
        return item
    }

    // MARK: - 通用插入

    /// 插入一批项目到顶部（保持批内顺序）。文件/图片/音频按内容哈希去重：
    /// 与已有（或本批内）项目内容相同的跳过入库、清理其暂存副本，
    /// 对应的已有项目作为结果返回，供界面提示与高亮。
    @discardableResult
    public func insert(_ newItems: [StashItem]) -> [StashItem] {
        guard !newItems.isEmpty else { return [] }
        var duplicates: [StashItem] = []
        var toAdd: [StashItem] = []
        for var item in newItems {
            if item.isContentDeduplicatedFile, let url = absoluteURL(for: item) {
                // 后台预备的项目已带哈希，不在主线程重复读取文件。
                let hash = item.contentHash ?? ContentHasher.sha256Hex(ofFileAt: url)
                item.contentHash = hash
                if let hash, let existing = (items + toAdd).first(where: { $0.contentHash == hash }) {
                    if let relativePath = item.relativePath {
                        try? fileStorage.remove(relativePath: relativePath)
                    }
                    duplicates.append(existing)
                    continue
                }
            }
            toAdd.append(item)
        }
        items.insert(contentsOf: toAdd, at: 0)
        pinLockedItemsToTop()
        persist()
        if newItems.contains(where: Self.isTXTFile) {
            reconcileLegacyTextDropsMatchingTXTFiles()
        }
        return duplicates
    }

    /// 旧拖放路径曾把 Finder `.txt` 错误保存成文字项。只要当前已有对应 TXT 文件项，
    /// 就把内容完全相同、且未锁定的旧文字项移入应用内回收站。数据仍可恢复；锁定项不动。
    /// 每次加载执行一次，并在新 TXT（含文件重复项）进入哈希链路时立即执行。
    /// 只处理早于 `legacyTextDropCutoff` 创建的文字项：之后录入的同内容文字是用户有意保留的。
    @discardableResult
    private func reconcileLegacyTextDropsMatchingTXTFiles() -> Int {
        let candidates = items.filter { item in
            guard item.kind == .text, !item.locked, item.text != nil else { return false }
            if let legacyTextDropCutoff { return item.createdAt < legacyTextDropCutoff }
            return true
        }
        // 没有候选文字项时不读任何文件；有候选时也只读体积可能匹配的 TXT，
        // 避免在主线程把大日志整个载入内存（UTF-16 + BOM 最多约为 UTF-8 字节数的 2 倍）。
        guard !candidates.isEmpty else { return 0 }
        let largestCandidateBytes = candidates.map { $0.text?.utf8.count ?? 0 }.max() ?? 0
        let byteLimit = Int64(largestCandidateBytes) * 4 + 16

        let txtContents = Set(items.compactMap { item -> String? in
            guard Self.isTXTFile(item), (item.byteSize ?? 0) <= byteLimit,
                  let url = absoluteURL(for: item) else { return nil }
            return Self.normalizedTXTContents(at: url)
        })
        guard !txtContents.isEmpty else { return 0 }

        let duplicateIDs = Set(candidates.compactMap { item -> UUID? in
            guard let text = item.text,
                  txtContents.contains(Self.normalizedText(text)) else { return nil }
            return item.id
        })
        return remove(ids: duplicateIDs)
    }

    private static func isTXTFile(_ item: StashItem) -> Bool {
        guard item.kind == .file else { return false }
        return (item.originalFileName as NSString?)?.pathExtension.lowercased() == "txt"
    }

    private static func normalizedTXTContents(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let text: String?
        if data.starts(with: [0xff, 0xfe]) {
            text = String(data: data, encoding: .utf16LittleEndian)
        } else if data.starts(with: [0xfe, 0xff]) {
            text = String(data: data, encoding: .utf16BigEndian)
        } else {
            text = String(data: data, encoding: .utf8)
        }
        guard let text else { return nil }
        return normalizedText(text)
    }

    private static func normalizedText(_ text: String) -> String {
        var result = text
        if result.first == "\u{feff}" { result.removeFirst() }
        return result
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    // MARK: - 回收站（锁定项被跳过，需先解锁）

    /// 将指定项目移入应用内回收站（锁定项跳过），返回实际移动的数量。
    @discardableResult
    public func remove(ids: Set<UUID>) -> Int {
        guard !ids.isEmpty else { return 0 }
        let removedItems = items.filter { ids.contains($0.id) && !$0.locked }
        guard !removedItems.isEmpty else { return 0 }
        let trashedAt = now()
        trashItems.insert(contentsOf: removedItems.map { TrashedItem(item: $0, trashedAt: trashedAt) }, at: 0)
        items.removeAll { ids.contains($0.id) && !$0.locked }
        // 先写回收站再写活动列表；中途退出最多让项目暂时出现两处，load() 会安全归并。
        persistTrash()
        persist()
        return removedItems.count
    }

    @discardableResult
    public func remove(_ item: StashItem) -> Int {
        remove(ids: [item.id])
    }

    /// 将所有未锁定项目移入回收站；锁定项保留在暂存区。
    public func removeAll() {
        let removedItems = items.filter { !$0.locked }
        guard !removedItems.isEmpty else { return }
        let trashedAt = now()
        trashItems.insert(contentsOf: removedItems.map { TrashedItem(item: $0, trashedAt: trashedAt) }, at: 0)
        items.removeAll { !$0.locked }
        persistTrash()
        persist()
    }

    /// 从回收站恢复到暂存区顶部。若同内容文件已存在或底层文件丢失，该项目保持在回收站。
    @discardableResult
    public func restoreFromTrash(ids: Set<UUID>) -> TrashRestoreResult {
        purgeExpiredTrash()
        guard !ids.isEmpty else {
            return TrashRestoreResult(restored: [], duplicates: [], missingFiles: [])
        }

        var hashes = Set(items.compactMap(\.contentHash))
        var restored: [StashItem] = []
        var duplicates: [StashItem] = []
        var missingFiles: [StashItem] = []

        for entry in trashItems where ids.contains(entry.id) {
            let item = entry.item
            if let relativePath = item.relativePath,
               !FileManager.default.fileExists(atPath: fileStorage.absoluteURL(for: relativePath).path) {
                missingFiles.append(item)
                continue
            }
            if item.isContentDeduplicatedFile,
               let hash = item.contentHash,
               hashes.contains(hash) {
                duplicates.append(item)
                continue
            }
            restored.append(item)
            if let hash = item.contentHash { hashes.insert(hash) }
        }

        if !restored.isEmpty {
            let restoredIDs = Set(restored.map(\.id))
            trashItems.removeAll { restoredIDs.contains($0.id) }
            items.insert(contentsOf: restored, at: 0)
            pinLockedItemsToTop()
            // 恢复时先写活动列表；中途退出由 load() 以活动列表为准归并。
            persist()
            persistTrash()
        }
        return TrashRestoreResult(restored: restored,
                                  duplicates: duplicates,
                                  missingFiles: missingFiles)
    }

    /// 永久清理已在回收站保留满 30 天的项目及其受管文件。
    @discardableResult
    public func purgeExpiredTrash(referenceDate: Date? = nil) -> Int {
        let cutoff = (referenceDate ?? now()).addingTimeInterval(-trashRetentionInterval)
        let expired = trashItems.filter { $0.trashedAt <= cutoff }
        guard !expired.isEmpty else { return 0 }
        for entry in expired {
            if let relativePath = entry.item.relativePath {
                try? fileStorage.remove(relativePath: relativePath)
            }
        }
        let expiredIDs = Set(expired.map(\.id))
        trashItems.removeAll { expiredIDs.contains($0.id) }
        persistTrash()
        return expired.count
    }

    // MARK: - 锁定

    /// 设置一批项目的锁定状态（锁定项不受清空与删除影响）。
    public func setLocked(_ locked: Bool, for ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for index in items.indices where ids.contains(items[index].id) {
            items[index].locked = locked
        }
        pinLockedItemsToTop()
        persist()
    }

    // MARK: - 备注

    /// 更新单个暂存项目的备注并立即持久化；传入空白内容会移除备注。
    @discardableResult
    public func setNote(_ note: String?, for id: UUID) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        let normalized = StashItem.normalizedNote(note)
        guard items[index].note != normalized else { return true }
        items[index].note = normalized
        persist()
        return true
    }

    // MARK: - 私有

    private func persist() {
        do {
            try metadataStore.save(items)
        } catch {
            NSLog("[ForNow] 暂存元数据写入失败：%@", error.localizedDescription)
        }
    }

    private func persistTrash() {
        do {
            try trashMetadataStore.save(trashItems)
        } catch {
            NSLog("[ForNow] 回收站元数据写入失败：%@", error.localizedDescription)
        }
    }

    private func canonicalFileURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private func uniqueItems(_ candidates: [StashItem]) -> [StashItem] {
        var seen: Set<UUID> = []
        return candidates.filter { seen.insert($0.id).inserted }
    }

    /// 稳定分区：锁定项目永远位于列表顶部，两个分区内继续保持原有相对顺序。
    @discardableResult
    private func pinLockedItemsToTop() -> Bool {
        let ordered = items.filter(\.locked) + items.filter { !$0.locked }
        guard ordered.map(\.id) != items.map(\.id) else { return false }
        items = ordered
        return true
    }
}

extension StashItem {
    var isContentDeduplicatedFile: Bool {
        kind == .file || kind == .image || kind == .audio
    }
}
