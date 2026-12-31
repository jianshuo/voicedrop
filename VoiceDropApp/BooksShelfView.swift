import SwiftUI
import UIKit
import WebKit
import ImageIO

// MARK: - 「写书」tab · 图书馆（设计稿 Books.dc.html ①）
//
// 实体书书架：两本一排，排下一条木质搁板。第一格固定是「写书」入口（虚线封面 +
// 红色加号），点开现有的 BookWritingSheet；后面是公开书架 voicedrop.cn/books/ 上
// 已出版的书。有 cover.jpg 的书直接铺封面图（保留书脊、页口、投影的实体感），
// 没有的用书名＋副标题排一张布面缺省封面，颜色由服务端按 slug 哈希稳定分配。
// 点一本书 → 原地推入 BookReaderView（同一导航栈，像打开一篇文章），内嵌
// WKWebView 显示 voicedrop.cn/books/<slug>/ 的网页书（阅读体验沿用网页版）。
//
// 数据 = GET voicedrop.cn/books/?format=json（公开无鉴权，60s 缓存）：
// {books:[{slug,title,main,sub,c,c2,cover,chapters}]}。最近一次成功的响应存
// UserDefaults，离线/加载中先画上次的书架。

struct ShelfBook: Decodable, Identifiable, Equatable, Hashable {
    let slug: String
    let title: String
    let main: String
    let sub: String
    let c: String        // 封面色（深）
    let c2: String       // 封面色（更深，渐变尾）
    let cover: Bool      // <slug>/cover.jpg 存在 → 直接铺图
    let coverAt: Double? // cover.jpg 上传时间戳（ms）；老缓存里没有 → optional
    let chapters: Int    // 顶层章节 html 数；单页书为 0
    let author: String?  // <meta name="author">；老缓存里没有 → optional
    let hidden: Bool?    // 自己的隐藏书（登录态下服务端才会给）；公开条目无此字段
    let mine: Bool?      // 这本是我自己的（登录态下服务端才给）；别人的书无此字段
    let category: String? // 类目（八词之一，服务端 book.json 自报；没类目 = "" 或缺）
    /// 有动画版（book.json 的 video.url）：封面叠播放水印、「视频」筛选据此过滤。
    /// var + 默认 nil：老缓存/别处手拼的 ShelfBook 不用跟着改。
    var video: Bool? = nil
    /// 占位书（2026-12-02）：有人刚下了订单、还没开写。服务端收单即上架（一本只有 book.json 的书），
    /// 书架标「等着写」；真书目录页一发布它就从书单里消失，原地址 302 到真书。
    var pending: Bool? = nil
    var id: String { slug }

    /// ?v=coverAt 与网页书架同款破缓存：修书换封面 → 时间戳变 → URL 变，
    /// 绕开 EdgeOne 边缘 + URLCache 的旧图（否则 App 只能干等缓存过期）。
    // 书架资源随 APIRoute 线路走：国内 voicedrop.cn（EO 边缘缓存）、海外
    // jianshuo.dev/voicedrop（CF 直连），两边路径由 publicWebBase 归一。
    var coverURL: URL? { URL(string: "\(API.publicWebBase)/books/\(slug)/cover.jpg?v=\(Int64(coverAt ?? 0))") }
    var pageURL: URL? { URL(string: "\(API.publicWebBase)/books/\(slug)/") }
}

/// 阅读器当前页 → 能不能作为「这一章」分享出去。纯函数，单测见 BookShareTargetTests。
///
/// 两条线路的书页路径不一样：voicedrop.cn/books/<slug>/…、jianshuo.dev/voicedrop/books/<slug>/…。
/// 2026-12-31 之前只认 path 以 "/books/" 开头，海外线路的章节页因此全部退回书根页
/// （分享出去的是整本书）。这里两个主机各认各的前缀，与小程序 trustedReaderRoots 同口径；
/// 深链从另一条线路的域名打开也照认。离线副本（vdbook://）的地址在 BookWebView 里已换算回线上地址。
enum BookShareTarget {
    private static let roots: [(hosts: Set<String>, prefix: String)] = [
        ([API.cnHost, "www.\(API.cnHost)"], "/books/"),
        ([API.cfHost, "www.\(API.cfHost)"], "/voicedrop/books/"),
    ]

    /// 是这本书自己的某一页（不是书根页）→ 返回它；书根页 / 外链 / 别的书 → nil（调用方退回书根页）。
    static func chapterURL(page: URL?, slug: String) -> URL? {
        guard let u = page, u.scheme == "https", let host = u.host?.lowercased(),
              let root = roots.first(where: { $0.hosts.contains(host) }) else { return nil }
        let bookPrefix = "\(root.prefix)\(slug)/"
        guard u.path.hasPrefix(bookPrefix) else { return nil }
        let rest = String(u.path.dropFirst(bookPrefix.count))
        guard !rest.isEmpty, rest != "index.html" else { return nil }
        return u
    }
}

@MainActor
@Observable
final class BooksShelfStore {
    var books: [ShelfBook] = []
    var loading = false
    var error: String?

    private static var indexURL: URL { URL(string: "\(API.publicWebBase)/books/?format=json")! }
    private static let cacheKey = "books.shelf.cache"
    private struct Index: Decodable { let books: [ShelfBook] }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode(Index.self, from: data) {
            books = cached.books
        }
    }

    func load() async {
        loading = true
        defer { loading = false }
        do {
            // 带登录态：服务端把「自己的 hidden 书」也列进来（条目带 hidden:true），
            // 书架给它们贴「隐藏」角标；未登录/别人的隐藏书照旧不可见。
            var req = URLRequest(url: Self.indexURL)
            let bearer = AuthStore.shared.bearer
            if !bearer.isEmpty { req.setBearer(bearer) }
            // 别吃本地 URLCache：匿名那份书单（public,max-age=60）里没有 mine/hidden，
            // URLCache 按 URL 存、不认 Authorization，命中了就看不到自己的书是自己的。
            req.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard resp.isOK else { throw URLError(.badServerResponse) }
            // 内容没变就不赋值：赋值会让整个书架视图树无效重建（几十本书一帧内
            // 重排 = 打开后几秒的整屏卡死），而绝大多数刷新书单其实没变。
            let fresh = try JSONDecoder().decode(Index.self, from: data).books
            if fresh != books { books = fresh }
            error = nil
            UserDefaults.standard.set(data, forKey: Self.cacheKey)
        } catch {
            // 有缓存就静默用缓存；全空才把错误亮出来。
            if books.isEmpty { self.error = error.localizedDescription }
        }
    }

    // MARK: 搜索索引（?format=search）

    /// 章节级搜索索引：副标题 / 导读 / 每章标题 + 一句 brief。书名、作者、类目页面
    /// 上已有，只有搜章节才需要它，所以第一次打字才拉，拉一次整个会话复用。
    struct SearchEntry: Decodable {
        struct Chapter: Decodable { let t: String; let b: String }
        let slug: String
        let sub: String
        let intro: String
        let toc: [Chapter]
    }
    var searchIndex: [String: SearchEntry]?
    var searchIndexLoading = false
    private static var searchURL: URL { URL(string: "\(API.publicWebBase)/books/?format=search")! }
    private struct SearchIndex: Decodable { let books: [SearchEntry] }

    func loadSearchIndex() async {
        if searchIndex != nil || searchIndexLoading { return }
        searchIndexLoading = true
        defer { searchIndexLoading = false }
        do {
            var req = URLRequest(url: Self.searchURL)
            let bearer = AuthStore.shared.bearer
            if !bearer.isEmpty { req.setBearer(bearer) }   // 自己的 hidden 书也进索引
            req.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard resp.isOK else { throw URLError(.badServerResponse) }
            let entries = try JSONDecoder().decode(SearchIndex.self, from: data).books
            searchIndex = Dictionary(entries.map { ($0.slug, $0) }, uniquingKeysWith: { a, _ in a })
        } catch {
            // 拉不到就只按书名/作者/类目搜——下次打字再试一次。
        }
    }
}

// MARK: - 书架筛选（全部 / 我的 / 视频 / 类目）

enum ShelfFilter: Hashable {
    case all
    case mine
    case video
    case category(String)

    /// 类目顺序与网页书架、服务端 lib/books-shelf.js 的 CATEGORY_ORDER 一致。
    static let categoryOrder = ["商业", "投资", "AI", "科学", "人文", "身心", "生活", "故事"]

    /// 书架上实际有书的类目，按固定顺序（没书的类目不出 tab）。
    static func present(in books: [ShelfBook]) -> [String] {
        let have = Set(books.compactMap { $0.category }.filter { !$0.isEmpty })
        return categoryOrder.filter { have.contains($0) }
    }

    func matches(_ book: ShelfBook) -> Bool {
        switch self {
        case .all: return true
        case .mine: return book.mine == true
        case .video: return book.video == true
        case .category(let c): return book.category == c
        }
    }
}

/// 书架搜索的纯逻辑（可单测）：先书名/主副题/作者/类目，再落到章节索引；
/// 返回 nil = 不匹配，"" = 书名等直接命中，非空 = 只在章节里命中，值是命中的章题
/// （书名下提示一行）。中文子串不用分词，大小写不敏感。
enum ShelfSearch {
    static func hit(_ book: ShelfBook, query: String, index: BooksShelfStore.SearchEntry?) -> String? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return "" }
        let direct = [book.title, book.main, book.sub, book.author ?? "", book.category ?? ""]
        if direct.contains(where: { $0.localizedCaseInsensitiveContains(q) }) { return "" }
        guard let e = index else { return nil }
        if e.sub.localizedCaseInsensitiveContains(q) || e.intro.localizedCaseInsensitiveContains(q) { return "" }
        for ch in e.toc where ch.t.localizedCaseInsensitiveContains(q) || ch.b.localizedCaseInsensitiveContains(q) {
            return ch.t.isEmpty ? "" : ch.t
        }
        return nil
    }
}

struct BooksShelfView: View {
    @State private var store = BooksShelfStore()
    @State private var showBookWriting = false
    @State private var openBook: ShelfBook?
    // 筛选条（全部 / 我的 / 类目）+ 搜索态，与网页书架、社区 tabRow 同一套交互。
    @State private var filter: ShelfFilter = .all
    @State private var searching = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    /// 封面文字用的奶油白（布面书封上的烫字）。
    private static let cream = Color(hex: "F7F1DF")

    var body: some View {
        VStack(spacing: 0) {
            filterRow
            ScrollView {
                // LazyVStack：书多了以后只构建可见的几排（每格有渐变/Canvas/阴影/封面图，
                // 全量构建 + 全量起封面加载任务是整屏卡死的主因之一），滚到哪建到哪。
                LazyVStack(spacing: 8) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .top, spacing: 22) {
                            ForEach(row) { cell in
                                cellView(cell)
                            }
                            if row.count == 1 {
                                Color.clear.frame(maxWidth: .infinity)
                            }
                        }
                        shelfBar
                    }
                    if store.loading && store.books.isEmpty {
                        ProgressView().tint(Theme.recordRed).padding(.top, 24)
                    } else if let err = store.error, store.books.isEmpty {
                        Text("书架没加载出来：\(err)")
                            .font(.system(size: 13)).foregroundStyle(Theme.secondary)
                            .padding(.top, 18)
                    } else if let hint = emptyHint {
                        Text(hint)
                            .font(.system(size: 14)).foregroundStyle(Theme.metaChrome)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 44)
                    }
                }
                .padding(.top, 6).padding(.horizontal, 20).padding(.bottom, 20)
            }
            .contentMargins(.bottom, 24, for: .scrollContent)
            .refreshable { await store.load() }
            .scrollDismissesKeyboard(.immediately)
        }
        .task { await store.load() }
        .onAppear { Analytics.screen("书架") }
        // 写书 sheet 关掉就重拉书单：下单成功的话，服务端已经把「等着写」的占位书放上书架了。
        .sheet(isPresented: $showBookWriting, onDismiss: { Task { await store.load() } }) { BookWritingSheet() }
        // 书架上有占位书时每 20 秒重拉一次：真书一上架，占位书就换成真书（目录、章节数跟着出来）。
        .task(id: store.books.contains { $0.pending == true }) {
            while !Task.isCancelled, store.books.contains(where: { $0.pending == true }) {
                try? await Task.sleep(for: .seconds(20))
                if Task.isCancelled { break }
                await store.load()
            }
        }
        .navigationDestination(item: $openBook) { book in
            BookReaderView(book: book, onHiddenChanged: { Task { await store.load() } })
        }
    }

    // MARK: 筛选条（全部 / 我的 / 类目 … + 右侧搜索）

    /// 网页书架同款：只列实际有书的类目；「我的」始终在（没登录/没书时给一句提示）。
    @ViewBuilder private var filterRow: some View {
        if searching {
            searchRow
        } else {
            HStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 18) {
                        filterLabel(String(localized: "全部"), .all)
                        filterLabel(String(localized: "我的"), .mine)
                        if store.books.contains(where: { $0.video == true }) {
                            filterLabel(String(localized: "视频"), .video)
                        }
                        ForEach(ShelfFilter.present(in: store.books), id: \.self) { c in
                            filterLabel(c, .category(c))   // 类目词是服务端数据，不走本地化
                        }
                    }
                    .padding(.horizontal, 20)
                }
                Button {
                    searching = true
                    searchFocused = true
                    Analytics.capture("书架搜索")
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Theme.metaChrome)
                        .frame(width: 32, height: 28)   // 补足热区
                }
                .buttonStyle(.plain)
                .padding(.trailing, 12)
                .accessibilityLabel("搜索")
            }
            .padding(.top, 2)
            .padding(.bottom, 10)
        }
    }

    private func filterLabel(_ title: String, _ f: ShelfFilter) -> some View {
        Button {
            filter = f
            Analytics.capture("书架筛选", ["tab": filterAnalyticsName(f)])
        } label: {
            Text(title)
                .font(.system(size: 15, weight: filter == f ? .semibold : .regular))
                .foregroundStyle(filter == f ? Theme.ink : Theme.metaChrome)
        }
        .buttonStyle(.plain)
    }

    private func filterAnalyticsName(_ f: ShelfFilter) -> String {
        switch f {
        case .all: return "全部"
        case .mine: return "我的"
        case .video: return "视频"
        case .category(let c): return c
        }
    }

    /// 搜索态的顶行：胶囊输入框 + 取消（与社区搜索同款）。第一次打字才拉章节索引。
    private var searchRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.metaChrome)
                TextField(String(localized: "搜书名、作者、章节"), text: $query)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.ink)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .onChange(of: query) { _, q in
                        if !q.trimmingCharacters(in: .whitespaces).isEmpty { Task { await store.loadSearchIndex() } }
                    }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.metaChrome)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(Theme.card, in: Capsule())
            .overlay(Capsule().stroke(Theme.borderRead, lineWidth: 1))
            Button {
                searching = false
                query = ""
                searchFocused = false
            } label: {
                Text("取消")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.ink)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.top, 2)
        .padding(.bottom, 10)
    }

    // MARK: rows（第一格永远是写书入口，两格一排；搜索时只出结果）

    private enum Cell: Identifiable {
        case write
        case book(ShelfBook, hit: String)   // hit = 只在章节里命中时的章题，否则 ""
        var id: String {
            switch self {
            case .write: return "·write·"
            case .book(let b, _): return b.id
            }
        }
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearching: Bool { searching && !trimmedQuery.isEmpty }

    /// 先按筛选条过滤，再按搜索词过滤（两者叠加）。
    private var visible: [(ShelfBook, String)] {
        let base = store.books.filter { filter.matches($0) }
        if !isSearching { return base.map { ($0, "") } }
        let q = trimmedQuery
        return base.compactMap { b in
            ShelfSearch.hit(b, query: q, index: store.searchIndex?[b.slug]).map { (b, $0) }
        }
    }

    private var rows: [[Cell]] {
        let books: [Cell] = visible.map { .book($0.0, hit: $0.1) }
        let cells: [Cell] = isSearching ? books : [.write] + books
        return stride(from: 0, to: cells.count, by: 2).map { Array(cells[$0..<min($0 + 2, cells.count)]) }
    }

    /// 筛完/搜完一本都没有时的提示；正常有书时 nil。
    private var emptyHint: String? {
        guard !store.books.isEmpty, visible.isEmpty else { return nil }
        if isSearching {
            return store.searchIndexLoading
                ? String(localized: "正在翻章节…")
                : String(localized: "没有找到「\(trimmedQuery)」")
        }
        if filter == .mine {
            return AuthStore.shared.bearer.isEmpty
                ? String(localized: "登录后这里是你写的书")
                : String(localized: "还没有你的书，点「写书」开始")
        }
        return nil
    }

    @ViewBuilder private func cellView(_ cell: Cell) -> some View {
        switch cell {
        case .write: writeEntry
        case .book(let b, let hit): bookCell(b, hit: hit)
        }
    }

    // MARK: 写书入口（第一本书的位置）

    private var writeEntry: some View {
        Button {
            showBookWriting = true
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                ZStack {
                    Color(hex: "F3ECE0")
                    VStack(spacing: 9) {
                        ZStack {
                            Circle().fill(Theme.recordRed)
                                .frame(width: 34, height: 34)
                                .shadow(color: Theme.recordRed.opacity(0.30), radius: 4.5, y: 3)
                            Image(systemName: "plus")
                                .font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                        }
                        Text("写书")
                            .font(.system(size: 15, weight: .semibold)).tracking(1)
                            .foregroundStyle(Color(hex: "6F685D"))
                    }
                }
                .aspectRatio(0.7, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .clipShape(coverShape)
                .overlay(coverShape.stroke(Color(hex: "CFC0A6"), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])))
                caption(title: String(localized: "写一本新书"), meta: " ")
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: 一本书

    private func bookCell(_ book: ShelfBook, hit: String = "") -> some View {
        Button {
            openBook = book
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                bookCover(book)
                caption(title: book.main, meta: hit.isEmpty ? metaLine(book) : hit)
            }
        }
        .buttonStyle(.plain)
    }

    /// 「12 章 · 科学」：章数 + 类目（网页书架是章数 + 小胶囊标签，这里一行文字够了）。
    private func metaLine(_ book: ShelfBook) -> String {
        var parts: [String] = []
        if book.pending == true { parts.append(String(localized: "等着写")) }
        else if book.chapters > 0 { parts.append(String(localized: "\(book.chapters) 章")) }
        else if !book.sub.isEmpty { parts.append(book.sub) }
        if let c = book.category, !c.isEmpty { parts.append(c) }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }

    @ViewBuilder private func bookCover(_ book: ShelfBook) -> some View {
        ZStack {
            clothCover(book)
            if book.cover {
                // 有 cover.jpg：直接铺封面图，出图前布面封面（带书名）当占位。
                CoverImage(book: book)
            }
        }
        .aspectRatio(0.7, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .leading) { spine }
        .overlay(alignment: .trailing) { pageEdge }
        .overlay { if book.video == true { playMark } }
        .overlay(alignment: .topLeading) {
            // 占位书：刚下单、还没开写。
            if book.pending == true {
                Text("等着写")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color(hex: "C9862B").opacity(0.92), in: Capsule())
                    .padding(.top, 6).padding(.leading, 18)   // 让开书脊
            }
        }
        .overlay(alignment: .topTrailing) {
            if book.hidden == true {
                Text("隐藏")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(6)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            // 已下载到本地（断网也能看、能听）；下载中显示转圈。
            if BookOfflineStore.shared.isDownloaded(book.slug) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white, .black.opacity(0.55))
                    .padding(7)
                    .accessibilityLabel("已下载")
            } else if BookOfflineStore.shared.isDownloading(book.slug) {
                ProgressView().controlSize(.small).tint(.white)
                    .padding(6).background(.black.opacity(0.45), in: Circle())
                    .padding(6)
            } else if BookOfflineStore.shared.isPaused(book.slug) {
                // 下到一半停住了：回到前台 / 下次启动会自动接着下，也可以进书里点「继续下载」。
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white, .black.opacity(0.55))
                    .padding(7)
                    .accessibilityLabel("下载未完成")
            }
        }
        .clipShape(coverShape)
        .shadow(color: Color(.sRGB, red: 60/255, green: 45/255, blue: 30/255, opacity: 0.35), radius: 8, y: 7)
        .shadow(color: Color(.sRGB, red: 60/255, green: 45/255, blue: 30/255, opacity: 0.20), radius: 2, y: 2)
    }

    /// 封面图：弃 AsyncImage（无持久缓存、失败即终态，弱网下随机哪本就空白了），
    /// 改 DiskCache 持久缓存 + 指数退避重试。命中磁盘 = 零网络秒出；未命中才拉网，
    /// 成功落盘，下次冷启动也不再依赖网络。key 带 coverAt，修书换封面自动失效。
    private struct CoverImage: View {
        let book: ShelfBook
        @State private var image: UIImage?

        var body: some View {
            ZStack {
                if let image {
                    Color.clear.overlay(Image(uiImage: image).resizable().scaledToFill())
                }
            }
            .task(id: book.coverURL) { image = await Self.load(book) }
        }

        static func load(_ book: ShelfBook) async -> UIImage? {
            let name = "cover-\(book.slug)-\(Int64(book.coverAt ?? 0)).jpg"
            if let d = DiskCache.loadData(name), let img = decoded(d) { return img }
            guard let url = book.coverURL else { return nil }
            for attempt in 0..<4 {
                if Task.isCancelled { return nil }   // 划走的格子别白费流量
                if attempt > 0 { try? await Task.sleep(for: .seconds(Double(1 << attempt))) }
                var req = URLRequest(url: url)
                // 头两次走正常缓存；再失败就怀疑 URLCache 钉了坏响应，穿透重拉
                if attempt >= 2 { req.cachePolicy = .reloadIgnoringLocalCacheData }
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200,
                   let img = decoded(data) {
                    DiskCache.saveData(data, name)
                    return img
                }
            }
            return nil
        }

        /// ImageIO 降采样 + 立即解码：`UIImage(data:)` 只包壳，真正的 JPEG 解码
        /// 拖到主线程首次渲染那一刻——几十本封面一起到齐就是整屏冻住 1-2 秒。
        /// 这里在后台线程按显示尺寸（格宽 ~170pt，640px 富余）出预解码位图，
        /// 主线程只画现成像素。
        private static func decoded(_ data: Data) -> UIImage? {
            guard let src = CGImageSourceCreateWithData(data as CFData,
                    [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceThumbnailMaxPixelSize: 640] as CFDictionary
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts) else { return nil }
            return UIImage(cgImage: cg)
        }
    }

    /// 布面缺省封面：深色渐变 + 左上高光 + 书名／细线／副题（竖版书封的横排版）。
    private func clothCover(_ book: ShelfBook) -> some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(hex: book.c), Color(hex: book.c2)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [.white.opacity(0.10), .clear],
                           center: UnitPoint(x: 0.25, y: 0.15), startRadius: 0, endRadius: 190)
            // 书名常驻布面：有封面图时它是加载占位/失败兜底（图是不透明 JPEG，
            // 载入后完全盖住），此前 `if !book.cover` 的门导致图挂了就剩纯色块。
            VStack(alignment: .leading, spacing: 9) {
                    Text(book.main)
                        .font(.custom("Songti SC", size: 22).weight(.bold))
                        .tracking(3).lineSpacing(4)
                        .foregroundStyle(Self.cream)
                        .shadow(color: .black.opacity(0.35), radius: 1.5, y: 1)
                    Rectangle().fill(Self.cream.opacity(0.55)).frame(width: 26, height: 1)
                    if !book.sub.isEmpty {
                        Text(book.sub)
                            .font(.custom("Songti SC", size: 11.5))
                            .foregroundStyle(Self.cream.opacity(0.72))
                            .lineSpacing(3)
                    }
                }
            .padding(.top, 26).padding(.leading, 24).padding(.trailing, 16)
        }
    }

    /// 书脊：左缘一条 13pt 的暗→亮渐变，压出圆脊的弧面。
    private var spine: some View {
        LinearGradient(stops: [
            .init(color: .black.opacity(0.36), location: 0),
            .init(color: .black.opacity(0.10), location: 0.55),
            .init(color: .white.opacity(0.12), location: 1),
        ], startPoint: .leading, endPoint: .trailing)
        .frame(width: 13)
        .allowsHitTesting(false)
    }

    /// 页口：右缘 3pt，一深一浅的横纹画出纸页。
    private var pageEdge: some View {
        Canvas { ctx, size in
            var y: CGFloat = 0
            while y < size.height {
                ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(.white.opacity(0.85)))
                ctx.fill(Path(CGRect(x: 0, y: y + 1, width: size.width, height: 1)),
                         with: .color(Color(hex: "D6CAB4").opacity(0.9)))
                y += 2
            }
        }
        .frame(width: 3)
        .allowsHitTesting(false)
    }

    private func caption(title: String, meta: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.custom("Songti SC", size: 14.5).weight(.semibold))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
            Text(meta)
                .font(.system(size: 12.5)).foregroundStyle(Theme.metaChrome)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 有动画版的书：封面正中一枚淡淡的半透明播放键（网页书架 .play 同款）。
    private var playMark: some View {
        Image(systemName: "play.fill")
            .font(.system(size: 14))
            .foregroundStyle(.white.opacity(0.85))
            .offset(x: 1.5)
            .frame(width: 40, height: 40)
            .background(.black.opacity(0.18), in: Circle())
            .background(.ultraThinMaterial.opacity(0.5), in: Circle())
            .overlay(Circle().stroke(.white.opacity(0.6), lineWidth: 1.2))
            .allowsHitTesting(false)
    }

    /// 书封外形：书脊侧 2pt 小圆角，翻口侧 5pt——跟设计稿一致的「精装书」轮廓。
    private var coverShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: 2, bottomLeadingRadius: 2,
                               bottomTrailingRadius: 5, topTrailingRadius: 5)
    }

    /// 搁板：一条 6pt 的木色渐变，向两侧各探出 6pt。
    private var shelfBar: some View {
        RoundedRectangle(cornerRadius: 1)
            .fill(LinearGradient(colors: [Color(hex: "E3D7C2"), Color(hex: "C9B99E")],
                                 startPoint: .top, endPoint: .bottom))
            .frame(height: 6)
            .shadow(color: Color(.sRGB, red: 120/255, green: 95/255, blue: 60/255, opacity: 0.18), radius: 3.5, y: 3)
            .padding(.horizontal, -6)
            .padding(.bottom, 14)
    }
}

// MARK: - 读一本书（原地推入，设计稿 Books.dc.html ④ 的头部样式）

/// 点书后推入同一导航栈：暖纸顶栏（返回键 + 宋体书名）+ 内嵌 WKWebView 显示
/// voicedrop.cn/books/<slug>/ 的网页书。章节跳转都在这个 WebView 里进行，
/// 左缘手势先回退网页历史，退无可退时由系统 pop 回书架。
struct BookReaderView: View {
    @Environment(\.dismiss) private var dismiss
    let book: ShelfBook
    /// 从哪一页开始读：书链接深链带过来的章节页；nil = 书根页。
    var startURL: URL? = nil
    /// 隐藏态改完通知书架重拉——书架的 store 在上一层，阅读页够不着。
    var onHiddenChanged: () -> Void = {}
    @State private var isHidden = false
    /// 「这本是我的吗」——开场问服务端拿权威答案。列表里的 book.mine 只当首帧
    /// 兜底：那份数据可能来自 App 本地缓存或边缘缓存，而菜单显不显示必须是当下
    /// 的真相（2026-08-31：自己的书上菜单也不出现）。
    @State private var isMine = false
    @State private var sharePayload: SharePayload?
    @State private var toast: String?
    @State private var showRevise = false
    @State private var reloadStamp = 0   // 修改 sheet 关掉后 +1，强制 WebView 重载看最新版
    @State private var pageURL: URL?     // WebView 当前页（章节跳转跟着变）
    @State private var pageTitle: String?
    @State private var pdf = BookPDFLoader()      // 整本 PDF：下成文件再分享
    @State private var pdfPages: Set<URL> = []    // 阅读器里直接显示成 PDF 的页面（书里链到的外部 PDF 等）
    @AppStorage(ReadingFont.key) private var readingScale = 1.0
    /// 本地书库（下载到本地）。@Observable——body 里读到的状态变了会自动重画。
    private var offline: BookOfflineStore { .shared }
    /// 这次打开是从本地读还是从网上读：进页面时定一次，下载完成不中途换（免得把读到一半的页面刷掉），
    /// 删除本地副本时才切回线上。nil = 还没定。
    @State private var readingLocal: Bool?

    /// WebView 起始地址：下载过就走 vdbook:// 本地协议（同一份页面，由 App 从本地文件应答），否则走线上。
    private var readerURL: URL? {
        let online = startURL ?? book.pageURL
        guard readingLocal ?? offline.isDownloaded(book.slug) else { return online }
        if let online, let local = BookOfflineLayout.localURL(forPublic: online, slug: book.slug) { return local }
        return BookOfflineLayout.rootURL(slug: book.slug) ?? online
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                NavSquare(systemName: "chevron.left") { dismiss() }.accessibilityLabel("返回")
                // 深链来的书拿不到元数据时 main 是空的，用网页 <title> 顶上（KVO 跟着页面变）。
                Text(book.main.isEmpty ? (pageTitle ?? "") : book.main)
                    .font(.custom("Songti SC", size: 21).weight(.semibold))
                    .foregroundStyle(Theme.ink).lineLimit(1)
                Spacer()
                moreMenu
            }
            .padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 10)
            if let p = offline.progress[book.slug] {
                ProgressView(value: p)
                    .tint(Theme.ink.opacity(0.55))
                    .padding(.horizontal, 20).padding(.bottom, 6)
                    .accessibilityLabel("下载进度")
            }
            if let url = readerURL {
                BookWebView(url: url, zoom: readingScale, pageURL: $pageURL, pageTitle: $pageTitle,
                            onExitToShelf: { dismiss() },
                            onUnavailableOffline: { showToast(String(localized: "这部分没有下载到本地，联网后可以看")) },
                            onDownloadPDF: { sharePDF($0) },
                            onShowingPDF: { pdfPages.insert($0) })
                    .id(reloadStamp)   // 修改 sheet 关掉后换实例重载，立刻看到新版
                    .ignoresSafeArea(edges: .bottom)
            }
        }
        .background(Theme.appBG.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            Analytics.screen("读书")
            if readingLocal == nil { readingLocal = offline.isDownloaded(book.slug) }
        }
        .task { await loadOwnership() }
        .sheet(item: $sharePayload) { ShareSheet(items: $0.activityItems) }
        .sheet(item: $pdf.file) { ShareSheet(items: [$0.url]) }
        .onDisappear { pdf.cancel() }
        .sheet(isPresented: $showRevise, onDismiss: { reloadStamp += 1 }) { BookReviseSheet(book: book) }
        .overlay(alignment: .bottom) { toastView }
        .animation(.easeInOut(duration: 0.2), value: toast)
        .animation(.easeInOut(duration: 0.2), value: pdf.isLoading)
    }

    /// 顶栏右上角的 ⋯（与文章页 moreMenu 同款）：白底灰点 + 描边，展开分享。
    private var moreMenu: some View {
        Menu {
            // 只有书的主人看得到这两项：别人的书上点了必然 403，与其事后解释
            // 不如根本不显示（2026-08-31）。归属由服务端书单的 mine 字段给。
            if isMine {
                Toggle(isOn: Binding(get: { isHidden }, set: { v in Task { await setHidden(v) } })) {
                    Label("隐藏本书", systemImage: "eye.slash")
                }
                Button { showRevise = true } label: {
                    Label("修改这本书", systemImage: "pencil.line")
                }
                Divider()
            }
            Button { Task { await shareToWechat(timeline: false) } } label: {
                Label("分享给微信好友", systemImage: "message")
            }
            Button { Task { await shareToWechat(timeline: true) } } label: {
                Label("分享到朋友圈", systemImage: "person.2")
            }
            Button { Task { await shareBook() } } label: {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            Divider()
            // 下载到本地：整本书的网页和每章有声书存进手机，断网也能看、能听。
            if let p = offline.progress[book.slug] {
                Button {} label: {
                    Label("正在下载 \(Int((p * 100).rounded()))%", systemImage: "arrow.down.circle.dotted")
                }.disabled(true)
            } else if offline.isDownloaded(book.slug) {
                Button { Task { await downloadBook() } } label: {
                    Label("重新下载", systemImage: "arrow.clockwise")
                }
                Button(role: .destructive) { removeDownload() } label: {
                    Label("删除本地下载", systemImage: "trash")
                }
            } else if offline.isPaused(book.slug) {
                // 上次没下完（被切到后台杀掉 / 断网）：接着下，已经下好的不重下。
                Button { Task { await downloadBook() } } label: {
                    Label("继续下载", systemImage: "arrow.down.circle")
                }
                Button(role: .destructive) { removeDownload() } label: {
                    Label("取消下载", systemImage: "xmark.circle")
                }
            } else {
                Button { Task { await downloadBook() } } label: {
                    Label("下载到本地", systemImage: "arrow.down.circle")
                }
            }
            Divider()
            ReadingFontMenu()
        } label: {
            RoundedRectangle(cornerRadius: Theme.R.nav)
                .fill(Theme.card)
                .frame(width: 38, height: 38)
                .overlay {
                    Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.secondary)
                }
                .overlay(RoundedRectangle(cornerRadius: Theme.R.nav).stroke(Theme.borderRead, lineWidth: 1))
                .navButtonShadow()
        }
        .accessibilityLabel("更多")
    }

    /// 分享目标 = WebView 当前浏览的页面（章节跳转跟着变）。只认这本书自己的
    /// 页面（两条线路都认，见 BookShareTarget；防外链），拿不到就退回书根页。章节页标题用网页 <title>，书根页
    /// （或标题还没加载出来）用《书名》— 作者。
    private var currentShare: (url: URL, title: String, isChapter: Bool)? {
        guard let root = book.pageURL else { return nil }
        let byline = (book.author?.isEmpty == false) ? " — \(book.author!)" : ""
        // 深链壳子没书名时退回网页标题，别分享出「《》」。
        let bookTitle = book.title.isEmpty ? (pageTitle ?? "") : "《\(book.title)》\(byline)"
        guard let u = BookShareTarget.chapterURL(page: pageURL, slug: book.slug) else {
            return (root, bookTitle, false)
        }
        let t = (pageTitle?.isEmpty == false) ? pageTitle! : bookTitle
        return (u, t, true)
    }

    /// 微信好友 / 朋友圈：OpenSDK 正规分享——弹微信原生确认页，链接卡片带封面
    /// 缩略图。没装微信才退回旧的「剪贴板直达」。
    private func shareToWechat(timeline: Bool) async {
        guard let target = currentShare else { return }
        Analytics.capture(timeline ? "分享书到朋友圈" : "分享书给微信好友",
                          ["书": book.slug, "章节页": target.isChapter])
        guard WeChatShare.isInstalled else {
            UIPasteboard.general.string = "\(target.title)\n\(target.url.absoluteString)"
            showToast(String(localized: "没检测到微信，链接在剪贴板里"))
            return
        }
        var thumb: UIImage?
        if book.cover, let coverURL = book.coverURL,
           let (data, resp) = try? await URLSession.shared.data(from: coverURL), resp.isOK {
            thumb = UIImage(data: data)
        }
        let byline = (book.author?.isEmpty == false) ? " — \(book.author!)" : ""
        let desc = target.isChapter ? "《\(book.title)》\(byline)"
                                    : String(localized: "VoiceDrop 图书馆 · 点开即读")
        // 好友出小程序卡（book-reader 页，章节分享带 &page= 直接翻到那一页）；
        // 朋友圈仍走网页卡。
        if !timeline {
            WeChatShare.shareMiniProgram(
                webpageUrl: target.url,
                path: WeChatShare.bookReaderPath(slug: book.slug, title: book.title,
                                                 main: book.main, author: book.author ?? "",
                                                 cover: book.cover, coverAt: Int64(book.coverAt ?? 0),
                                                 chapterURL: target.isChapter ? target.url : nil),
                title: target.title, description: desc, thumb: thumb)
        } else {
            WeChatShare.shareWebpage(url: target.url, title: target.title,
                                     description: desc, thumb: thumb, timeline: timeline)
        }
    }

    private func showToast(_ msg: String) {
        toast = msg
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if toast == msg { toast = nil }
        }
    }

    @ViewBuilder private var toastView: some View {
        if let toast {
            Text(toast)
                .font(.system(size: 15)).foregroundStyle(Theme.inkRead)
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Theme.borderRead, lineWidth: 1))
                .padding(.bottom, 32)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if pdf.isLoading {
            // 一直挂着直到下完：第一次要等服务端排版，约一分钟。
            HStack(spacing: 10) {
                ProgressView()
                Text("正在准备 PDF，第一次约需一分钟")
                    .font(.system(size: 15)).foregroundStyle(Theme.inkRead)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Theme.borderRead, lineWidth: 1))
            .padding(.bottom, 32)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// 分享（系统面板）：同样跟着 WebView 当前页走——微信拿裸链接出富卡片（有
    /// cover.jpg 就带上当缩略图），X / 复制等拿「标题 + 链接」的整段文字。
    /// GET /books/<slug>/hidden → {mine, hidden}。首帧先用列表里的 book.mine/hidden
    /// 兜底（避免菜单闪现），拿到服务端答案后以它为准。拉不到就维持兜底值。
    private func loadOwnership() async {
        isMine = (book.mine == true)
        isHidden = (book.hidden == true)
        struct R: Decodable { let mine: Bool; let hidden: Bool }
        guard let url = URL(string: "\(API.publicWebBase)/books/\(book.slug)/hidden") else { return }
        var req = URLRequest(url: url)
        req.setBearer(AuthStore.shared.bearer)
        req.cachePolicy = .reloadIgnoringLocalCacheData   // 归属不许吃本地缓存
        req.timeoutInterval = 15
        guard let (data, resp) = try? await URLSession.shared.data(for: req), resp.isOK,
              let r = try? JSONDecoder().decode(R.self, from: data) else { return }
        isMine = r.mine
        isHidden = r.hidden
    }

    /// 隐藏本书 = 不在书架列表里出现（直链照样能看），与写书 skill 里绘本缺省
    /// hidden 完全同义。真源是服务端 `_src/book.json` 的 hidden 字段（书单读的就是
    /// 它），所以这里只 POST 一个开关，不碰任何页面产物。失败不改本地态——
    /// 打勾必须代表服务端真的改了。
    private func setHidden(_ v: Bool) async {
        guard let url = URL(string: "\(API.publicWebBase)/books/\(book.slug)/hidden") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setBearer(AuthStore.shared.bearer)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["hidden": v])
        req.timeoutInterval = 20
        let code = (try? await URLSession.shared.data(for: req))
            .map { ($0.1 as? HTTPURLResponse)?.statusCode ?? 0 } ?? 0
        guard (200...299).contains(code) else {
            // 403 是确定性拒绝（不是你的书），别说「过会儿再试」骗人——正常情况下
            // 菜单根本不该出现在别人的书上，走到这儿说明归属信息过期了。
            showToast(code == 403 ? String(localized: "这不是你的书，改不了")
                                  : String(localized: "没改成，过会儿再试"))
            return
        }
        isHidden = v
        Analytics.capture("隐藏本书", ["隐藏": v, "书": book.slug])
        showToast(v ? String(localized: "已隐藏，书架上看不到了") : String(localized: "已取消隐藏"))
        onHiddenChanged()
    }

    /// 下载（或重新下载）到本地。可以离开这一页——下载在本地书库里继续，书架封面上有进度圈。
    private func downloadBook() async {
        let again = offline.isDownloaded(book.slug)
        let resuming = offline.isPaused(book.slug)
        Analytics.capture(resuming ? "继续下载书" : again ? "重新下载书" : "下载书到本地", ["书": book.slug])
        showToast(resuming ? String(localized: "接着上次的进度下载") : String(localized: "开始下载，可以先接着看"))
        let title = book.title.isEmpty ? (pageTitle ?? book.slug) : book.title
        switch await offline.download(slug: book.slug, title: title) {
        case .done(let m):
            let mb = String(format: "%.0f", Double(m.bytes) / 1_048_576)
            let total = m.audio + m.audioMissing
            showToast(m.audioMissing == 0
                ? String(localized: "已下载到本地（\(mb) MB），断网也能看和听")
                : m.audio == 0
                    ? String(localized: "正文已下载到本地，断网也能看；有声书联网时可以听")
                    : String(localized: "正文已下载到本地；有声书存了 \(m.audio)/\(total) 章，其余联网时可以听"))
        case .failed(let why):
            showToast(why)
        case .busy:
            break
        }
    }

    private func removeDownload() {
        let wasPartial = !offline.isDownloaded(book.slug)
        offline.remove(book.slug)
        Analytics.capture(wasPartial ? "取消下载书" : "删除本地下载", ["书": book.slug])
        // 正从本地读着的话，切回线上重载——本地文件已经没了。
        if readingLocal == true { readingLocal = false; reloadStamp += 1 }
        showToast(wasPartial ? String(localized: "已取消下载") : String(localized: "已删除本地下载"))
    }

    /// 下载 PDF 并分享文件本身。这本书自己的 PDF 用书名命名，别的 PDF 用服务端给的文件名。
    private func sharePDF(_ url: URL) {
        let title = BookPDF.slug(from: url) == book.slug ? book.title : ""
        if pdf.start(url, title: title, onFailure: { showToast($0) }) {
            Analytics.capture("下载书 PDF", ["书": book.slug])
        }
    }

    /// 同社区的 SharePayload 通路。
    private func shareBook() async {
        // 阅读器正停在一个 PDF 上：分享 PDF 文件，不是书的链接。
        if let u = pageURL, pdfPages.contains(u) { sharePDF(u); return }
        guard let target = currentShare else { return }
        let text = "\(target.title)\n\(target.url.absoluteString)"
        var image: UIImage?
        if book.cover, let coverURL = book.coverURL,
           let (data, resp) = try? await URLSession.shared.data(from: coverURL), resp.isOK {
            image = UIImage(data: data)
        }
        Analytics.capture("分享书", ["书": book.slug, "章节页": target.isChapter])
        sharePayload = SharePayload(text: text, url: target.url, title: target.title, image: image)
    }
}

private struct BookWebView: UIViewRepresentable {
    let url: URL
    /// 阅读字号档位 → 注入 `-webkit-text-size-adjust`，只放大文字、版面宽度不变。
    /// 不用 pageZoom：它把可视区缩成 402/zoom 但网页仍按 402 排版，内容比屏宽，
    /// 1.5 档实测内容 603pt 宽 → 横向滚动（2026-10-11）。
    let zoom: Double
    @Binding var pageURL: URL?     // 当前浏览到的页面（章节跳转跟着变）——分享分享的是它
    @Binding var pageTitle: String?
    /// 本地副本里点了页面顶栏的「书架」（../）：本地没有书架页，直接退出阅读器。
    var onExitToShelf: () -> Void = {}
    /// 本地副本里点到了没下载的东西（动画版、PDF 等只在线上有的）。
    var onUnavailableOffline: () -> Void = {}
    /// 点了「下载 PDF 版」（线上页面、本地副本都一样）：不在网页里打开，交给外面下成文件。
    var onDownloadPDF: (URL) -> Void = { _ in }
    /// 网页里直接显示出了一个 PDF（参数与 pageURL 同口径）。
    var onShowingPDF: (URL) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(onExitToShelf: onExitToShelf, onUnavailableOffline: onUnavailableOffline,
                    onDownloadPDF: onDownloadPDF, onShowingPDF: onShowingPDF)
    }

    func makeUIView(context: Context) -> WKWebView {
        // vdbook://：下载到本地的书用它打开——页面还是线上那一份，请求由 App 从本地文件应答
        // （见 BookOffline.swift）。线上阅读不经过它，注册了也无妨。
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(BookOfflineSchemeHandler(), forURLScheme: BookOfflineLayout.scheme)
        config.userContentController.addScriptMessageHandler(BookVideoOrderBridge(), contentWorld: .page, name: BookVideoOrderBridge.name)
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = context.coordinator
        Self.installZoomScript(wv, zoom: zoom)
        context.coordinator.zoom = zoom
        wv.allowsBackForwardNavigationGestures = true
        wv.isOpaque = false
        wv.backgroundColor = UIColor(Theme.appBG)   // 加载间隙透出暖纸色，不闪白
        wv.scrollView.backgroundColor = UIColor(Theme.appBG)
        // KVO 跟踪 url/title（WebKit 在主线程发）；SPA 内跳转、前进后退都会触发。
        let webBase = API.publicWebBase
        context.coordinator.urlObs = wv.observe(\.url, options: [.initial, .new]) { wv, _ in
            // 本地副本的地址换算回线上地址：分享出去的必须是别人打得开的链接。
            let u = wv.url.map { BookOfflineLayout.publicURL(forLocal: $0, base: webBase) ?? $0 }
            Task { @MainActor in pageURL = u }
        }
        context.coordinator.titleObs = wv.observe(\.title, options: [.initial, .new]) { wv, _ in
            let t = wv.title
            Task { @MainActor in pageTitle = t }
        }
        wv.load(URLRequest(url: url))
        return wv
    }

    func updateUIView(_ wv: WKWebView, context: Context) {
        guard context.coordinator.zoom != zoom else { return }
        context.coordinator.zoom = zoom
        Self.installZoomScript(wv, zoom: zoom)          // 之后翻到的章节
        wv.evaluateJavaScript(Self.zoomJS(zoom))        // 当前这页立即生效
    }

    /// 每页 documentStart 就挂上字号样式，翻章节不闪回原字号。
    private static func installZoomScript(_ wv: WKWebView, zoom: Double) {
        let ucc = wv.configuration.userContentController
        ucc.removeAllUserScripts()
        ucc.addUserScript(WKUserScript(source: zoomJS(zoom), injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    private static func zoomJS(_ zoom: Double) -> String {
        let css = "html{-webkit-text-size-adjust:\(Int((zoom * 100).rounded()))% !important}"
        return """
        (function(){var s=document.getElementById('vd-reading-zoom');
        if(!s){s=document.createElement('style');s.id='vd-reading-zoom';document.documentElement.appendChild(s);}
        s.textContent='\(css)';})();
        """
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var zoom: Double = 1
        var urlObs: NSKeyValueObservation?
        var titleObs: NSKeyValueObservation?
        let onExitToShelf: () -> Void
        let onUnavailableOffline: () -> Void
        let onDownloadPDF: (URL) -> Void
        let onShowingPDF: (URL) -> Void

        init(onExitToShelf: @escaping () -> Void, onUnavailableOffline: @escaping () -> Void,
             onDownloadPDF: @escaping (URL) -> Void, onShowingPDF: @escaping (URL) -> Void) {
            self.onExitToShelf = onExitToShelf
            self.onUnavailableOffline = onUnavailableOffline
            self.onDownloadPDF = onDownloadPDF
            self.onShowingPDF = onShowingPDF
        }

        /// 记下哪些页面是 PDF，分享时据此给文件。放行规则与系统默认一致。
        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            if response.isForMainFrame, response.canShowMIMEType,
               response.response.mimeType == "application/pdf", let url = response.response.url {
                onShowingPDF(BookOfflineLayout.publicURL(forLocal: url, base: API.publicWebBase) ?? url)
            }
            return response.canShowMIMEType ? .allow : .cancel
        }

        /// 网页内容进程崩了（白屏）→ 重载一次。动画版的脚本很重，模拟器上见过 JavaScript 引擎
        /// 垃圾回收时崩溃（线上、本地副本都会）；重载通常就好。10 秒内连崩两次就不再重试，免得死循环。
        private var lastCrashReload = Date.distantPast
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard Date().timeIntervalSince(lastCrashReload) > 10 else { return }
            lastCrashReload = Date()
            webView.reload()
        }

        /// 只管本地副本（vdbook://）里的整页跳转：「书架」链接 → 退出阅读器；本地没有的页面
        /// （动画版等）→ 不跳、提示一句。整本书的 PDF 链接哪里点都拦下来另行下载；
        /// 其余线上阅读和页面内的子资源请求一律放行。
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if let url = action.request.url, BookPDF.slug(from: url) != nil {
                onDownloadPDF(url)
                return .cancel
            }
            guard let url = action.request.url, url.scheme == BookOfflineLayout.scheme,
                  action.targetFrame?.isMainFrame != false else { return .allow }
            switch BookOfflineLayout.target(forPath: url.path) {
            case .shelf:
                onExitToShelf()
                return .cancel
            case .file(let rel):
                let file = BookOfflineStore.root.appending(path: rel)
                if FileManager.default.fileExists(atPath: file.path) {
                    // 断网时翻到一章：这章没有有声书就先在后台用本机声音合成着，点「听本章」时少等
                    if BookNetwork.shared.isOffline, let audio = BookSpeechStore.audioFile(forChapterPage: file) {
                        BookSpeechStore.shared.prepare(audioFile: audio)
                    }
                    return .allow
                }
                onUnavailableOffline()
                return .cancel
            case .invalid:
                return .cancel
            }
        }
    }
}

// MARK: - 动画版下单桥

/// 视频书（动画版）只有登录用户能下单（2026-12-05，用户定；此前页面脚本一打开就下单，爬虫也能触发）。
/// 网页没有登录身份，所以还没做动画版的那张等待页把下单交给 App：
/// `window.webkit.messageHandlers.vdVideoOrder.postMessage({slug})` → 这里带登录身份去下，
/// 把服务端的回答原样交还页面。令牌不进页面；只认自家域名的页面（书里的外链页面叫不动它）。
/// 没登录时服务端答 `login_required`，页面自己提示。
final class BookVideoOrderBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let name = "vdVideoOrder"

    /// 纯逻辑：这个请求该不该发、发到哪。页面域名必须是自家的，slug 必须像个 slug。
    nonisolated static func orderURL(slug: Any?, pageHost: String) -> URL? {
        guard [API.cnHost, API.cfHost].contains(pageHost.lowercased()),
              let slug = slug as? String,
              slug.range(of: "^[a-z0-9][a-z0-9-]{0,80}$", options: .regularExpression) != nil,
              var c = URLComponents(url: API.videoBookAPIBase, resolvingAgainstBaseURL: false) else { return nil }
        c.queryItems = [URLQueryItem(name: "slug", value: slug)]
        return c.url
    }

    @MainActor
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) async -> (Any?, String?) {
        let body = message.body as? [String: Any]
        guard let url = Self.orderURL(slug: body?["slug"], pageHost: message.frameInfo.securityOrigin.host) else {
            return (nil, "bad request")
        }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 60
        // 登录证明优先（没登录就是匿名密钥，服务端会答 login_required）
        req.setValue("Bearer \(AuthStore.shared.accountableBearer)", forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, "network")
        }
        return (obj, nil)
    }
}
