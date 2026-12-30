import SwiftUI
import UIKit

// 书的 PDF：点书页底部「下载 PDF 版」→ 下成本地文件 → 系统分享面板分享文件本身。
//
// 之前阅读器对这个链接照常放行，PDF 直接显示在 WKWebView 里，而右上角的分享只认
// 「书名 + 链接」，存到「文件」得到的是一个文本文件（2026-12-31 用户录屏反馈）。

/// 纯逻辑：认地址、起文件名、验内容。
enum BookPDF {
    /// 整本书 PDF 的下载地址（https://jianshuo.dev/agent/books/pdf/<slug>）→ slug；别的地址返回 nil。
    static func slug(from url: URL) -> String? {
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(),
              [API.cfHost, API.cnHost, "www.\(API.cfHost)", "www.\(API.cnHost)"].contains(host) else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count == 4, Array(parts[0..<3]) == ["agent", "books", "pdf"],
              parts[3].range(of: "^[a-z0-9][a-z0-9-]{0,62}$", options: .regularExpression) != nil else { return nil }
        return parts[3]
    }

    /// 书名 → 能落盘的文件名（带 .pdf）。书名里的 / : 等换成全角或空格，保留中文；
    /// 文件系统一个名字最多 255 字节（一个汉字 3 字节），这里截到 200 字节。空名退回 fallback。
    static func fileName(title: String, fallback: String) -> String {
        let clean = sanitize(title)
        return (clean.isEmpty ? (sanitize(fallback).isEmpty ? "book" : sanitize(fallback)) : clean) + ".pdf"
    }

    private static func sanitize(_ s: String) -> String {
        let fullWidth: [Character: Character] = [":": "：", "?": "？", "*": "＊", "\"": "＂",
                                                 "<": "＜", ">": "＞", "|": "｜", "/": "／", "\\": "＼"]
        var out = ""
        for ch in s {
            if let f = fullWidth[ch] { out.append(f)
            } else if ch.unicodeScalars.allSatisfy({ CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) {
                out.append(" ")
            } else { out.append(ch) }
        }
        out = out.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        if out.lowercased().hasSuffix(".pdf") { out = String(out.dropLast(4)) }
        while out.hasPrefix(".") { out.removeFirst() }     // 点开头 = 隐藏文件
        while out.utf8.count > 200 { out.removeLast() }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// 内容真是 PDF 吗——只认文件头，不信状态码和 Content-Type。
    static func looksLikePDF(_ head: Data) -> Bool { head.starts(with: Data("%PDF-".utf8)) }

    enum Failure: Error, Equatable {
        case offline, unavailable, notPDF, cancelled

        /// 取消（用户退出了阅读器）不用提示。
        var message: String? {
            switch self {
            case .offline: String(localized: "没有网络，联网后可以下载 PDF")
            case .unavailable: String(localized: "PDF 没下载成功，过会儿再试")
            case .notPDF: String(localized: "服务器返回的不是 PDF，过会儿再试")
            case .cancelled: nil
            }
        }

        static func from(_ error: Error) -> Failure {
            if let f = error as? Failure { return f }
            if error is CancellationError { return .cancelled }
            switch (error as? URLError)?.code {
            case .cancelled: return .cancelled
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return .offline
            default: return .unavailable
            }
        }
    }

    static let folder = FileManager.default.temporaryDirectory.appending(path: "BookPDF")

    /// 下载并验明是 PDF，返回以书名命名的本地文件。title 为空时用服务端给的文件名（也是书名）。
    static func download(_ url: URL, title: String, session: URLSession = .shared) async throws -> URL {
        var req = URLRequest(url: url)
        // 第一次要等服务端现场排版，期间一个字节都不来；默认 60 秒会误判超时（服务端自己的上限是两段各 120 秒）。
        req.timeoutInterval = 240
        req.cachePolicy = .reloadIgnoringLocalCacheData    // 几十 MB，别占 URLCache；修过的书也要拿新的
        let (tmp, resp) = try await session.download(for: req)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard resp.isOK else { throw Failure.unavailable }
        let handle = try FileHandle(forReadingFrom: tmp)
        let head = try handle.read(upToCount: 5) ?? Data()
        try? handle.close()
        guard looksLikePDF(head) else { throw Failure.notPDF }
        try Task.checkCancellation()

        // 每次清掉上一份：分享完就没用了，单本可达几十 MB。
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = folder.appending(path: fileName(title: title, fallback: resp.suggestedFilename ?? url.lastPathComponent))
        try fm.moveItem(at: tmp, to: dest)
        return dest
    }
}

/// 阅读器里的一次 PDF 下载：同时只有一个，进行中再点不重复发起。
@MainActor
@Observable
final class BookPDFLoader {
    struct File: Identifiable { let url: URL; var id: URL { url } }

    private(set) var isLoading = false
    /// 下好了 → 弹分享面板。
    var file: File?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// 返回 false = 已经在下了，这次点击不算。
    @discardableResult
    func start(_ url: URL, title: String,
               fetch: @escaping @Sendable (URL, String) async throws -> URL = { try await BookPDF.download($0, title: $1) },
               onFailure: @escaping (String) -> Void) -> Bool {
        guard !isLoading else { return false }
        isLoading = true
        // 等的时间可能超过自动锁屏；锁屏会挂起 App、断掉连接。
        let app = UIApplication.shared
        let idleWasDisabled = app.isIdleTimerDisabled
        app.isIdleTimerDisabled = true
        let bg = app.beginBackgroundTask(withName: "book-pdf")
        task = Task {
            defer {
                isLoading = false
                app.isIdleTimerDisabled = idleWasDisabled
                app.endBackgroundTask(bg)
            }
            do {
                let url = try await fetch(url, title)
                guard !Task.isCancelled else { return }
                file = File(url: url)
            } catch {
                guard !Task.isCancelled, let msg = BookPDF.Failure.from(error).message else { return }
                onFailure(msg)
            }
        }
        return true
    }

    func cancel() { task?.cancel() }
}
