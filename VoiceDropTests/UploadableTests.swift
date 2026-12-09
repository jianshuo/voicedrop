import XCTest
import AVFoundation
@testable import VoiceDrop

/// 「这个录音文件完好、可以上传吗」。2026-12-09 事故：2 小时以上的录音被误判成损坏，悄悄不上传。
@MainActor
final class UploadableTests: XCTestCase {
    private var dir: URL!
    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "uploadable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    /// 用录音器同样的格式写一段指定时长的录音（静音，编码很快）。
    private func record(seconds: Double, sampleRate: Double, bitRate: Int, name: String) throws -> URL {
        let url = dir.appending(path: name)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        var file: AVAudioFile? = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue, AVEncoderBitRateKey: bitRate,
        ])
        let block = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(sampleRate * 10))!
        block.frameLength = block.frameCapacity
        // 填上噪声：静音会被压到几乎没有体积，文件形状就不像真录音了
        let ch = block.floatChannelData![0]
        for i in 0..<Int(block.frameLength) { ch[i] = Float.random(in: -0.3...0.3) }
        for _ in 0..<Int(seconds / 10) { try file?.write(from: block) }
        file = nil                                            // 关文件 = 写 moov
        return url
    }

    /// 旧判据（头尾各 512KB 里搜 moov），留着证明事故确实是它造成的。
    private func oldRule(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        let probe = 512 * 1024, moov = Data("moov".utf8)
        if data.count <= probe * 2 { return data.range(of: moov) != nil }
        return data.range(of: moov, in: 0..<probe) != nil || data.range(of: moov, in: (data.count - probe)..<data.count) != nil
    }

    func testTwoHourRecordingIsUploadable() throws {
        // 真机那条：2:06:14。两种音质都测。
        for (label, rate, bits) in [("normal", 16_000.0, 32_000), ("high", 24_000.0, 64_000)] {
            let take = try record(seconds: 2 * 3600 + 6 * 60 + 14, sampleRate: rate, bitRate: bits, name: "VoiceDrop-2h06-\(label).m4a")
            let data = try Data(contentsOf: take, options: .mappedIfSafe)
            let at = data.range(of: Data("moov".utf8), options: .backwards)?.lowerBound ?? -1
            print("UPLOADABLE 2h06", label, "bytes", data.count, "moov bytes from end:", data.count - at, "old rule:", oldRule(take), "new rule:", Uploader.isUploadable(take))
            XCTAssertFalse(oldRule(take), "\(label)：旧判据应当复现事故（把这条录音判成损坏）")
            XCTAssertTrue(Uploader.isUploadable(take), label)
        }
    }

    func testLongHighQualityRecordingIsUploadable() throws {
        // 高音质（24kHz / 64kbps）一个半小时多就会踩到；3 小时是服务端收的上限
        let take = try record(seconds: 3 * 3600, sampleRate: 24_000, bitRate: 64_000, name: "VoiceDrop-3h.m4a")
        print("UPLOADABLE 3h high: old rule:", oldRule(take), "new rule:", Uploader.isUploadable(take))
        XCTAssertTrue(Uploader.isUploadable(take))
    }

    func testShortRecordingStillUploadable() throws {
        let take = try record(seconds: 60, sampleRate: 16_000, bitRate: 32_000, name: "VoiceDrop-1m.m4a")
        XCTAssertTrue(Uploader.isUploadable(take))
    }

    func testUnfinishedOrJunkFilesAreNotUploadable() throws {
        // 录到一半的文件：把一条完好录音的尾巴（moov）砍掉
        let whole = try record(seconds: 600, sampleRate: 16_000, bitRate: 32_000, name: "whole.m4a")
        let data = try Data(contentsOf: whole)
        let cut = dir.appending(path: "VoiceDrop-cut.m4a")
        try data.prefix(data.count / 2).write(to: cut)
        XCTAssertFalse(Uploader.isUploadable(cut))
        // 空文件、太小、乱码、内容里恰好有 moov 四个字节但不是顶层盒子
        let empty = dir.appending(path: "empty.m4a"); try Data().write(to: empty)
        XCTAssertFalse(Uploader.isUploadable(empty))
        let junk = dir.appending(path: "junk.m4a"); try Data(repeating: 0x41, count: 50_000).write(to: junk)
        XCTAssertFalse(Uploader.isUploadable(junk))
        var fake = Data([0, 0, 0, 0x20]) + Data("ftypM4A ".utf8) + Data(repeating: 0, count: 20)   // 32 字节的 ftyp
        fake += Data([0, 0, 0, 0]) + Data("mdat".utf8) + Data("....moov....".utf8) + Data(repeating: 7, count: 4000)   // mdat 到文件尾，里面有 moov 字样
        let tricky = dir.appending(path: "tricky.m4a"); try fake.write(to: tricky)
        XCTAssertFalse(Uploader.isUploadable(tricky))
        XCTAssertFalse(Uploader.isUploadable(dir.appending(path: "missing.m4a")))
    }
}
