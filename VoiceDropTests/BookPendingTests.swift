import XCTest
@testable import VoiceDrop

// 占位书：有人下了订单，服务端立刻往书架上放一本「等着写」的书（书单条目带 pending:true），
// 真书目录页一发布它就从书单里消失。这里钉书单条目的解码——字段是可选的，老缓存 / 普通的书不受影响。
final class BookPendingTests: XCTestCase {

    private func decode(_ json: String) throws -> ShelfBook {
        try JSONDecoder().decode(ShelfBook.self, from: Data(json.utf8))
    }

    func testPendingPlaceholderDecodes() throws {
        // 服务端 ?format=json 给占位书的条目：0 章、没封面、pending:true
        let b = try decode(##"{"slug":"order-5cfc4899eac5","title":"CRWV","main":"CRWV","sub":"","c":"#3a4a5a","c2":"#2a3a4a","cover":false,"coverAt":0,"chapters":0,"author":"","category":"","createdAt":1795532344000,"pending":true}"##)
        XCTAssertEqual(b.pending, true)
        XCTAssertEqual(b.chapters, 0)
        XCTAssertFalse(b.cover)
        XCTAssertEqual(b.pageURL?.path.hasSuffix("/books/order-5cfc4899eac5"), true)   // 点开是服务端出的等待页
    }

    func testOrdinaryBooksAndOldCachesHaveNoPendingFlag() throws {
        let b = try decode(##"{"slug":"entropy","title":"熵","main":"熵","sub":"","c":"#000","c2":"#000","cover":true,"coverAt":1,"chapters":12,"author":"王建硕"}"##)
        XCTAssertNil(b.pending)
        XCTAssertNotEqual(b.pending, true)
    }

    func testHiddenOrdersPlaceholderIsMineAndHidden() throws {
        // 勾了「隐藏」的订单：占位书只有主人的书单里有，带 hidden + mine
        let b = try decode(##"{"slug":"order-aa","title":"x","main":"x","sub":"","c":"#000","c2":"#000","cover":false,"coverAt":0,"chapters":0,"author":"","hidden":true,"mine":true,"pending":true}"##)
        XCTAssertEqual(b.pending, true)
        XCTAssertEqual(b.hidden, true)
        XCTAssertEqual(b.mine, true)
    }
}
