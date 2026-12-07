import Foundation
import AVFoundation
import NaturalLanguage
import Network

// 用 iPhone 自带的声音读书（2026-12-07，用户定）——只在一种情况下顶上：
// 书下载到了本地、这一章的有声书没有下到、此刻又断网。
//
// 做法是「把这一章合成为一个音频文件」，由本地协议（BookOfflineSchemeHandler）当成这一章的有声书
// 交给页面：页面和「听本章」播放器一个字不用改，进度条、连播、锁屏播放照旧。
// 合成用系统的 AVSpeechSynthesizer（不联网、不花钱），结果存在书的文件夹里 `tts/<章>.m4a`，
// 同一章只合成一次；它不是有声书成品，不进 `audio/`，之后联网下到了真成品就不再用它。
//
// 朗读的文字取自本地那份章节网页，规则和服务端有声书（audiobook/[[path]].js 的 autoOrchestrate）
// 一致：标题 + 小标题 / 段落 / 列表 / 引用，脚本和样式不读。

enum BookSpeechText {
    /// 章节网页 → 一段一段要读的文字。
    static func paragraphs(fromHTML html: String) -> [String] {
        var s = remove(html, #"<script[\s\S]*?</script>|<style[\s\S]*?</style>|<!--[\s\S]*?-->"#)
        var out: [String] = []
        if let t = firstGroup(s, #"<h1[^>]*>([\s\S]*?)</h1>"#) ?? firstGroup(s, #"<title[^>]*>([\s\S]*?)</title>"#) {
            let title = strip(t).replacingOccurrences(of: #"\s*·\s*"#, with: "。", options: .regularExpression)
            if !title.isEmpty { out.append(title + "。") }
        }
        // 正文在 <article> 里（没有就读整页）；div.plain 是插话，当一段读
        if let article = firstGroup(s, #"<article[^>]*>([\s\S]*?)</article>"#) { s = article }
        s = s.replacingOccurrences(of: #"<div class="plain">([\s\S]*?)</div>"#, with: "<p>$1</p>", options: .regularExpression)
        guard let re = try? NSRegularExpression(pattern: #"<(h2|h3|p|li|blockquote)[^>]*>([\s\S]*?)</\1>"#, options: .caseInsensitive) else { return out }
        let ns = s as NSString
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let t = strip(ns.substring(with: m.range(at: 2)))
            if !t.isEmpty { out.append(t) }
        }
        return out
    }

    /// 合并成每块几百字：块太碎合成慢，太大一块出错就全丢。
    static func chunks(_ paragraphs: [String], limit: Int = 600) -> [String] {
        var out: [String] = []
        for p in paragraphs {
            if let last = out.last, last.count + p.count < limit { out[out.count - 1] = last + "\n" + p }
            else { out.append(p) }
        }
        return out
    }

    /// 这段文字用哪种语言的声音读（系统声音按语言分）。
    static func voiceLanguage(for text: String) -> String {
        let r = NLLanguageRecognizer()
        r.processString(String(text.prefix(2000)))
        switch r.dominantLanguage {
        case .traditionalChinese?: return "zh-TW"
        case .english?: return "en-US"
        case .japanese?: return "ja-JP"
        default: return "zh-CN"
        }
    }

    private static func remove(_ s: String, _ pattern: String) -> String {
        s.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
    }
    private static func firstGroup(_ s: String, _ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let m = re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) else { return nil }
        return (s as NSString).substring(with: m.range(at: 1))
    }
    static func strip(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: .regularExpression)
        t = t.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (a, b) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            t = t.replacingOccurrences(of: a, with: b)
        }
        t = t.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s*\n\s*"#, with: "\n", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 把文字合成为一个 m4a 文件。一个实例只做一份。
final class BookSpeechFileWriter: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synth = AVSpeechSynthesizer()
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var failed = false
    private var pending: CheckedContinuation<Void, Never>?

    /// 这门语言里手机上音质最好的那个声音（用户在系统设置里下载过「优化 / 高级」音质的会被用上）。
    static func bestVoice(language: String) -> AVSpeechSynthesisVoice? {
        let prefix = String(language.prefix(2))
        let all = AVSpeechSynthesisVoice.speechVoices()
        let exact = all.filter { $0.language == language }
        let pool = exact.isEmpty ? all.filter { $0.language.hasPrefix(prefix) } : exact
        return pool.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: language)
    }

    func render(chunks: [String], language: String, to dest: URL) async -> Bool {
        guard !chunks.isEmpty else { return false }
        let fm = FileManager.default
        let tmp = dest.deletingLastPathComponent().appending(path: ".\(dest.lastPathComponent).part.m4a")
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: tmp)
        let voice = Self.bestVoice(language: language)
        synth.delegate = self
        for chunk in chunks {
            if Task.isCancelled || isFailed { break }
            let u = AVSpeechUtterance(string: chunk)
            u.voice = voice
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.withLock { pending = c }
                synth.write(u) { [weak self] buffer in
                    guard let self, let pcm = buffer as? AVAudioPCMBuffer else { return }
                    if pcm.frameLength == 0 { return self.finishChunk() }      // 空缓冲 = 这一块读完了
                    self.append(pcm, to: tmp)
                }
            }
        }
        let ok: Bool = lock.withLock { let good = !failed && file != nil; file = nil; return good }   // 置空 = 关文件
        guard ok, !Task.isCancelled else { try? fm.removeItem(at: tmp); return false }
        try? fm.removeItem(at: dest)
        return (try? fm.moveItem(at: tmp, to: dest)) != nil
    }

    private var isFailed: Bool { lock.withLock { failed } }

    private func append(_ pcm: AVAudioPCMBuffer, to url: URL) {
        lock.withLock {
            guard !failed else { return }
            do {
                if file == nil {
                    let f = pcm.format
                    file = try AVAudioFile(forWriting: url, settings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: f.sampleRate,
                        AVNumberOfChannelsKey: f.channelCount, AVEncoderBitRateKey: 48_000,
                    ], commonFormat: f.commonFormat, interleaved: f.isInterleaved)
                }
                try file?.write(from: pcm)
            } catch { failed = true }
        }
    }

    private func finishChunk() {
        let c: CheckedContinuation<Void, Never>? = lock.withLock { let c = pending; pending = nil; return c }
        c?.resume()
    }

    // 有的系统版本结尾不给空缓冲，只回调 didFinish / didCancel——两边都接，谁先到算谁的。
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { finishChunk() }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        lock.withLock { failed = true }
        finishChunk()
    }
}

/// 一章一份；全 App 同时只合成一章。
///
/// 合成比播放快不了多少（模拟器实测 2500 字、9 分钟的一章要合成近 3 分钟），而且不能多路同时合成
/// ——实测 3 路并行丢了约五分之一的音频、5 路并行一点没变快。所以靠「提前准备」消掉等待：
/// 断网时翻到某一章就在后台开始合成它（prepare），播到某一章时顺手准备下一章。
/// 用户点了「听本章」的那一章优先：正在提前准备的别的章让路（取消，下次再来）。
@MainActor
final class BookSpeechStore {
    static let shared = BookSpeechStore()
    private var jobs: [String: Task<URL?, Never>] = [:]
    private var prepared = Set<String>()          // 是提前准备（可以被让路）的那些
    private var tail: Task<Void, Never>?           // 排队：一个接一个合成

    /// 这一章的有声书文件（`<书>/audio/<章>.mp3`）对应的本机朗读文件和章节网页。
    nonisolated static func paths(forAudioFile audio: URL) -> (speech: URL, page: URL) {
        let book = audio.deletingLastPathComponent().deletingLastPathComponent()
        let stem = audio.deletingPathExtension().lastPathComponent
        return (book.appending(path: "tts/\(stem).m4a"), book.appending(path: "\(stem).html"))
    }

    /// 本地副本里的一个网页（`<书>/<章>.html`）→ 这一章的有声书文件该在哪。目录、导读没有有声书。
    nonisolated static func audioFile(forChapterPage page: URL) -> URL? {
        let stem = page.deletingPathExtension().lastPathComponent
        guard page.pathExtension == "html", !["index", "intro"].contains(stem) else { return nil }
        return page.deletingLastPathComponent().appending(path: "audio/\(stem).mp3")
    }

    /// 下一章的有声书文件（章号 +1，位数不变）；这一章不是数字编号就没有。
    nonisolated static func nextAudioFile(after audio: URL) -> URL? {
        let stem = audio.deletingPathExtension().lastPathComponent
        guard let n = Int(stem), stem.allSatisfy(\.isNumber) else { return nil }
        let next = String(n + 1)
        let padded = String(repeating: "0", count: max(0, stem.count - next.count)) + next
        return audio.deletingLastPathComponent().appending(path: "\(padded).mp3")
    }

    /// 给出这一章的本机朗读文件：有现成的直接给，没有就现在合成。章节网页不在本地 / 合成不出来给 nil。
    func speech(forAudioFile audio: URL) async -> URL? {
        let (dest, _) = Self.paths(forAudioFile: audio)
        if FileManager.default.fileExists(atPath: dest.path) { return dest }
        // 用户在等这一章：别的章的提前准备让路
        for other in prepared where other != dest.path { jobs[other]?.cancel() }
        prepared.remove(dest.path)
        return await job(for: audio).value
    }

    /// 提前准备：这一章没有有声书、也还没合成过，就在后台开始合成。只在没网时调（有网用线上的）。
    func prepare(audioFile audio: URL) {
        let (dest, page) = Self.paths(forAudioFile: audio)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: audio.path), !fm.fileExists(atPath: dest.path),
              fm.fileExists(atPath: page.path), jobs[dest.path] == nil else { return }
        prepared.insert(dest.path)
        _ = job(for: audio)
    }

    private func job(for audio: URL) -> Task<URL?, Never> {
        let (dest, page) = Self.paths(forAudioFile: audio)
        if let running = jobs[dest.path] { return running }
        let before = tail
        let job = Task.detached(priority: .userInitiated) { () -> URL? in
            await before?.value                                   // 等前面那一章合成完（或让路）
            if FileManager.default.fileExists(atPath: dest.path) { return dest }
            guard !Task.isCancelled, let html = try? String(contentsOf: page, encoding: .utf8) else { return nil }
            let paragraphs = BookSpeechText.paragraphs(fromHTML: html)
            let language = BookSpeechText.voiceLanguage(for: paragraphs.joined(separator: "\n"))
            let ok = await BookSpeechFileWriter().render(chunks: BookSpeechText.chunks(paragraphs), language: language, to: dest)
            return ok ? dest : nil
        }
        jobs[dest.path] = job
        tail = Task { [weak self] in
            _ = await job.value
            self?.jobs[dest.path] = nil
            self?.prepared.remove(dest.path)
        }
        return job
    }
}

/// 现在有没有网。只用来决定要不要提前准备本机朗读——真正「用不用本机声音」看的是联网取音频是否失败。
final class BookNetwork: @unchecked Sendable {
    static let shared = BookNetwork()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var offline = false
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.withLock { self.offline = path.status != .satisfied }
        }
        monitor.start(queue: DispatchQueue(label: "book.network"))
    }
    var isOffline: Bool { lock.withLock { offline } }
}
