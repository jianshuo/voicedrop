import XCTest
@testable import VoiceDrop

/// 书的 PDF：认地址、起文件名、验内容、不重复触发。
@MainActor
final class BookPDFTests: XCTestCase {

    func testRecognizesBookPDFLink() {
        for host in ["jianshuo.dev", "voicedrop.cn", "www.voicedrop.cn"] {
            XCTAssertEqual(BookPDF.slug(from: URL(string: "https://\(host)/agent/books/pdf/dudu-koala")!), "dudu-koala")
        }
    }

    func testOtherAddressesAreNotBookPDF() {
        for s in ["https://voicedrop.cn/books/dudu-koala/", "https://voicedrop.cn/books/dudu-koala/01.html",
                  "https://jianshuo.dev/voicedrop/books/dudu-koala/video/",
                  "https://jianshuo.dev/agent/books/pdf/", "https://jianshuo.dev/agent/books/pdf/a/b",
                  "https://jianshuo.dev/agent/books/pdf/Bad_Slug",
                  "https://example.com/agent/books/pdf/dudu-koala",
                  "vdbook://offline/agent/books/pdf/dudu-koala"] {
            XCTAssertNil(BookPDF.slug(from: URL(string: s)!), s)
        }
    }

    func testFileNameIsBookTitle() {
        XCTAssertEqual(BookPDF.fileName(title: "谁在钉住市场", fallback: "x"), "谁在钉住市场.pdf")
        XCTAssertEqual(BookPDF.fileName(title: "AI/人：谁赢?\n下册", fallback: "x"), "AI／人：谁赢？ 下册.pdf")
        XCTAssertEqual(BookPDF.fileName(title: "../../etc", fallback: "x"), "／..／etc.pdf")
        XCTAssertEqual(BookPDF.fileName(title: " 书.PDF", fallback: "x"), "书.pdf")
        XCTAssertEqual(BookPDF.fileName(title: "", fallback: "服务端书名.pdf"), "服务端书名.pdf")
        XCTAssertEqual(BookPDF.fileName(title: "...", fallback: ""), "book.pdf")
        let long = BookPDF.fileName(title: String(repeating: "长", count: 300), fallback: "x")
        XCTAssertLessThanOrEqual(long.utf8.count, 255)
        XCTAssertTrue(long.hasSuffix("长.pdf"))
    }

    func testOnlyPDFHeaderCounts() {
        XCTAssertTrue(BookPDF.looksLikePDF(Data("%PDF-1.4\n".utf8)))
        XCTAssertFalse(BookPDF.looksLikePDF(Data("{\"error\":\"render-failed\"}".utf8)))
        XCTAssertFalse(BookPDF.looksLikePDF(Data()))
    }

    func testFailureMessages() {
        XCTAssertEqual(BookPDF.Failure.from(URLError(.notConnectedToInternet)), .offline)
        XCTAssertEqual(BookPDF.Failure.from(URLError(.timedOut)), .unavailable)
        XCTAssertNil(BookPDF.Failure.from(URLError(.cancelled)).message)
        XCTAssertNil(BookPDF.Failure.from(CancellationError()).message)
        XCTAssertNotNil(BookPDF.Failure.notPDF.message)
    }

    private let url = URL(string: "https://jianshuo.dev/agent/books/pdf/x")!

    private func settle(_ loader: BookPDFLoader) async throws {
        for _ in 0..<200 where loader.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(loader.isLoading)
    }

    func testSecondTapWhileLoadingIsIgnored() async throws {
        let loader = BookPDFLoader()
        let out = URL(fileURLWithPath: "/tmp/书.pdf")
        XCTAssertTrue(loader.start(url, title: "书", fetch: { _, _ in
            try await Task.sleep(for: .milliseconds(100)); return out
        }, onFailure: { XCTFail($0) }))
        XCTAssertFalse(loader.start(url, title: "书", fetch: { _, _ in XCTFail("重复下载"); return out },
                                    onFailure: { XCTFail($0) }))
        try await settle(loader)
        XCTAssertEqual(loader.file?.url, out)
    }

    func testFailureReportsAndAllowsRetry() async throws {
        let loader = BookPDFLoader()
        var message: String?
        loader.start(url, title: "书", fetch: { _, _ in throw BookPDF.Failure.notPDF }, onFailure: { message = $0 })
        try await settle(loader)
        XCTAssertEqual(message, BookPDF.Failure.notPDF.message)
        XCTAssertNil(loader.file)
        XCTAssertTrue(loader.start(url, title: "书", fetch: { u, _ in u }, onFailure: { _ in }))
        try await settle(loader)
    }

    func testCancelIsSilent() async throws {
        let loader = BookPDFLoader()
        loader.start(url, title: "书", fetch: { u, _ in try await Task.sleep(for: .seconds(5)); return u },
                     onFailure: { XCTFail("取消不该提示：\($0)") })
        loader.cancel()
        try await settle(loader)
        XCTAssertNil(loader.file)
    }
}
