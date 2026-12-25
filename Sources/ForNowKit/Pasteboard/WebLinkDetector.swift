import Foundation

/// 判断一段纯文本是否"恰好就是"一个网页链接。
///
/// macOS 14 起 `URL(string:)` 会把空格、换行、中文等自动百分号编码后仍返回 URL，
/// 因此以网址开头的多行笔记会被误判为链接并丢失原文。这里要求文本去掉首尾空白后
/// 不含任何空白字符，且是带主机名的 http(s) 地址。
public enum WebLinkDetector {
    /// - Returns: 去掉首尾空白后的原始链接文本；不是单个网页链接时返回 nil。
    public static func webURLString(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        return trimmed
    }
}
