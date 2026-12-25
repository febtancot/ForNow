import Foundation

/// 元数据 JSON 数组的容错读取。
///
/// 单条记录无法识别（例如降级后遇到新版本写入的类型）时只跳过该条；
/// 任何读不完整的原始文件都会先另存一份，避免随后的写入覆盖掉唯一副本。
enum ResilientJSONArray {
    private struct Lossy<Element: Decodable>: Decodable {
        let value: Element?

        init(from decoder: Decoder) throws {
            value = try? Element(from: decoder)
        }
    }

    /// 读取并解码数组文件；文件不存在或为空时返回空数组。
    /// - Parameter rewrite: 有记录被跳过时，用可读部分重写原文件（原文件已先行备份）。
    static func load<Element: Decodable>(_ type: Element.Type,
                                         from fileURL: URL,
                                         fileManager: FileManager,
                                         rewrite: ([Element]) throws -> Void) throws -> [Element] {
        guard fileManager.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        guard !data.isEmpty else { return [] }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let boxes: [Lossy<Element>]
        do {
            boxes = try decoder.decode([Lossy<Element>].self, from: data)
        } catch {
            // 整份文件不可读：挪到备份名，原路径留空，后续写入不会覆盖它。
            let backupURL = preserve(fileURL, fileManager: fileManager, moving: true)
            NSLog("[ForNow] 元数据无法解码，已保留原文件：%@（%@）",
                  backupURL?.path ?? "备份失败", error.localizedDescription)
            throw error
        }

        let elements = boxes.compactMap(\.value)
        let skippedCount = boxes.count - elements.count
        if skippedCount > 0 {
            let backupURL = preserve(fileURL, fileManager: fileManager, moving: false)
            NSLog("[ForNow] 元数据中有 %d 条记录无法识别，已跳过；原文件备份：%@",
                  skippedCount, backupURL?.path ?? "备份失败")
            // 只有备份成功才重写，否则保持原文件不动。
            if backupURL != nil { try? rewrite(elements) }
        }
        return elements
    }

    /// 把原文件另存为 `<名称>.unreadable-<时间戳>.<扩展名>`，返回备份路径。
    private static func preserve(_ fileURL: URL, fileManager: FileManager, moving: Bool) -> URL? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let baseName = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.pathExtension
        let directory = fileURL.deletingLastPathComponent()

        var candidate = directory.appendingPathComponent("\(baseName).unreadable-\(stamp).\(ext)")
        if fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent(
                "\(baseName).unreadable-\(stamp)-\(UUID().uuidString.prefix(8)).\(ext)")
        }
        do {
            if moving {
                try fileManager.moveItem(at: fileURL, to: candidate)
            } else {
                try fileManager.copyItem(at: fileURL, to: candidate)
            }
            return candidate
        } catch {
            return nil
        }
    }
}
