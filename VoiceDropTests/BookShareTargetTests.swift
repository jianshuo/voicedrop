import XCTest
@testable import VoiceDrop

// 书章节页分享：两条线路的章节页都要分享当前这一章，书根页分享整本书，外链 / 别的书退回书根页。
// 2026-12-31 之前只认 path 以 "/books/" 开头，海外线路（jianshuo.dev/voicedrop/books/…）的章节页
// 一律退回书根页，分享出去的是整本书。
@MainActor
final class BookShareTargetTests: XCTestCase {
    private let slug = "dudu-koala-quarrel"
    private func u(_ s: String) -> URL { URL(string: s)! }

    func testChapterOnBothRoutes() {
        for s in ["https://voicedrop.cn/books/\(slug)/chapter-03.html",
                  "https://www.voicedrop.cn/books/\(slug)/chapter-03.html",
                  "https://jianshuo.dev/voicedrop/books/\(slug)/chapter-03.html",
                  "https://jianshuo.dev/voicedrop/books/\(slug)/chapter-03.html#p2"] {
            XCTAssertEqual(BookShareTarget.chapterURL(page: u(s), slug: slug), u(s), s)
        }
    }

    func testBookRootIsNotChapter() {
        for s in ["https://voicedrop.cn/books/\(slug)/",
                  "https://voicedrop.cn/books/\(slug)",
                  "https://voicedrop.cn/books/\(slug)/index.html",
                  "https://jianshuo.dev/voicedrop/books/\(slug)/",
                  "https://jianshuo.dev/voicedrop/books/\(slug)",
                  "https://jianshuo.dev/voicedrop/books/\(slug)/index.html"] {
            XCTAssertNil(BookShareTarget.chapterURL(page: u(s), slug: slug), s)
        }
    }

    func testForeignPagesFallBackToRoot() {
        for s in ["https://example.com/books/\(slug)/chapter-03.html",          // 外链
                  "https://evil.voicedrop.cn.example.com/books/\(slug)/x.html",
                  "http://voicedrop.cn/books/\(slug)/chapter-03.html",            // 非 https
                  "https://jianshuo.dev/books/\(slug)/chapter-03.html",           // 少了 /voicedrop 前缀
                  "https://voicedrop.cn/voicedrop/books/\(slug)/chapter-03.html", // 前缀配错主机
                  "https://voicedrop.cn/books/other-book/chapter-03.html",        // 别的书
                  "https://voicedrop.cn/books/\(slug)-2/chapter-03.html",         // slug 前缀撞车
                  "https://voicedrop.cn/books/",                                   // 书架
                  "vdbook://offline/books/\(slug)/chapter-03.html"] {              // 本地地址不外发
            XCTAssertNil(BookShareTarget.chapterURL(page: u(s), slug: slug), s)
        }
        XCTAssertNil(BookShareTarget.chapterURL(page: nil, slug: slug))
    }

    /// 离线副本：BookWebView 把 vdbook:// 换算回线上地址后，两条线路都应认成章节页。
    func testOfflineChapterMapsToPublicHTTPS() {
        let local = u("vdbook://offline/books/\(slug)/chapter-03.html")
        for base in ["https://voicedrop.cn", "https://jianshuo.dev/voicedrop"] {
            let pub = BookOfflineLayout.publicURL(forLocal: local, base: base)
            XCTAssertEqual(pub, u("\(base)/books/\(slug)/chapter-03.html"))
            XCTAssertEqual(BookShareTarget.chapterURL(page: pub, slug: slug), pub, base)
        }
    }

    /// 小程序卡 &page= 带的就是章节地址；小程序端两条线路的根都信任。
    func testMiniProgramPathCarriesChapterOnCFRoute() {
        let ch = u("https://jianshuo.dev/voicedrop/books/\(slug)/chapter-03.html")
        let path = WeChatShare.bookReaderPath(slug: slug, title: "t", main: "m", author: "a",
                                              cover: true, coverAt: 1,
                                              chapterURL: BookShareTarget.chapterURL(page: ch, slug: slug))
        XCTAssertTrue(path.contains("&page=https%3A%2F%2Fjianshuo.dev%2Fvoicedrop%2Fbooks%2F\(slug)%2Fchapter-03.html"), path)
    }
}
