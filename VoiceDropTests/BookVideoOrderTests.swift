import XCTest
@testable import VoiceDrop

/// 动画版下单桥：只替自家域名的页面下单，slug 不像样的不发。
final class BookVideoOrderTests: XCTestCase {
    func testOrdersOnlyForOurOwnPages() {
        let u = BookVideoOrderBridge.orderURL(slug: "softbank-son", pageHost: "voicedrop.cn")
        XCTAssertEqual(u?.absoluteString, "https://lab.jianshuo.dev/api/video-book?slug=softbank-son")
        XCTAssertNotNil(BookVideoOrderBridge.orderURL(slug: "crwv", pageHost: "jianshuo.dev"))
        XCTAssertNotNil(BookVideoOrderBridge.orderURL(slug: "crwv", pageHost: "VoiceDrop.cn"))
        // 书里的外链页面、本地副本、仿冒域名：叫不动
        XCTAssertNil(BookVideoOrderBridge.orderURL(slug: "crwv", pageHost: "example.com"))
        XCTAssertNil(BookVideoOrderBridge.orderURL(slug: "crwv", pageHost: "evil-voicedrop.cn"))
        XCTAssertNil(BookVideoOrderBridge.orderURL(slug: "crwv", pageHost: "offline"))
        XCTAssertNil(BookVideoOrderBridge.orderURL(slug: "crwv", pageHost: ""))
    }

    func testRejectsBadSlugs() {
        for bad: Any? in [nil, 42, "", "A-B", "a/b", "a&x=1", "../x", "-abc", String(repeating: "a", count: 90)] {
            XCTAssertNil(BookVideoOrderBridge.orderURL(slug: bad, pageHost: "voicedrop.cn"), "\(String(describing: bad))")
        }
    }
}
