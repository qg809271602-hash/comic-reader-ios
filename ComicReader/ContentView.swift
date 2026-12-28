import SwiftUI
import PhotosUI

struct ContentView: View {
    @AppStorage("agreedContentNotice") private var agreedContentNotice = false
    @AppStorage("privacyMode") private var privacyMode = false
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        TabView {
            ShelfView()
                .tabItem { Label("书架", systemImage: "books.vertical") }
            ShelfView(localOnly: true)
                .tabItem { Label("本地", systemImage: "folder") }
            ImportView()
                .tabItem { Label("导入", systemImage: "square.and.arrow.down") }
            SiteCrawlView()
                .tabItem { Label("网页导入", systemImage: "globe") }
        }
        .sheet(isPresented: Binding(get: { !agreedContentNotice },
                                    set: { if !$0 { agreedContentNotice = true } })) {
            ContentNoticeView { agreedContentNotice = true }
                .interactiveDismissDisabled()
        }
        // Privacy mode: mask everything in the app switcher / background.
        .overlay {
            if privacyMode && scenePhase != .active {
                ZStack {
                    Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
                    VStack(spacing: 10) {
                        Image(systemName: "lock.shield").font(.largeTitle)
                        Text("隐私模式").font(.headline)
                    }.foregroundColor(.secondary)
                }
            }
        }
    }
}

/// First-launch content notice; shown once until the user agrees.
struct ContentNoticeView: View {
    let onAgree: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("内容声明").font(.title2).bold()
            ScrollView {
                Text(AppCompliance.firstLaunchNotice)
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button("同意") { onAgree() }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
        }
        .padding()
    }
}

/// Compliance copy, kept in one place. Fill in the complaint email
/// before public release.
enum AppCompliance {
    /// TODO(推广前填写): 版权投诉邮箱。
    static let copyrightComplaintEmail = "请在推广前填写投诉邮箱"

    static let positioning = """
    耄耄漫画是一款本地漫画阅读工具，帮助你整理和阅读你自己的漫画文件。

    本应用不提供、不出售任何漫画内容，也不内置任何内容来源。书架中的内容全部来自你自行导入的本地文件、你自己的网盘，或你自行输入网址导入的网页内容。
    """

    static let userAgreement = """
    使用本应用即表示你同意以下条款：

    1. 本应用是本地阅读工具，不提供任何漫画内容。
    2. 你只能导入你拥有权利或已获权利人授权的内容；不得利用本应用获取、复制或传播未经授权的作品。
    3. 因你导入或使用未经授权内容产生的一切后果与责任，由你自行承担。
    4. 如你不同意以上条款，请停止使用本应用。
    """

    static let privacyPolicy = """
    本应用重视你的隐私：

    1. 书架、阅读进度、导入的文件和缓存图片只保存在你的设备本地，不会上传到任何服务器。
    2. 本应用不收集账号信息，不做用户追踪，不向第三方出售或共享你的数据。
    3. 网盘导入时填写的服务器地址和账号保存在设备本地，密码仅在连接期间使用、不落盘保存；连接请求直接发往你填写的服务器。
    4. 网页导入功能只访问你自行输入的网址。
    """

    static var copyrightComplaint: String {
        """
        如果你是权利人，认为本应用涉及侵犯你的合法权益，请通过以下邮箱联系我们：

        \(copyrightComplaintEmail)

        来信请附上：权利证明、涉嫌侵权内容的具体说明，以及你的联系方式。我们会在核实后及时处理。
        """
    }

    static let firstLaunchNotice = """
    耄耄漫画是本地漫画阅读工具，不提供任何漫画内容，也不内置任何内容来源。

    书架中的内容全部由你自行导入。请只导入你拥有权利或已获权利人授权的内容；因导入或使用未经授权内容产生的一切后果，由你自行承担。

    点「同意」即表示你已阅读并接受用户协议与隐私政策（可在「网页导入」页右上角的设置中查看）。
    """
}

// MARK: - Shelf
struct ShelfView: View {
    @EnvironmentObject var store: LibraryStore
    /// 本地 tab: only comics with local chapters (file / LAN / WebDAV imports).
    var localOnly = false
    @AppStorage("privacyMode") private var privacyMode = false
    let columns = [GridItem(.adaptive(minimum: 104), spacing: 14)]
    var shown: [Comic] {
        localOnly
            ? store.comics.filter { $0.chapters.contains { !$0.localImages.isEmpty } }
            : store.comics
    }
    /// Same author together: groups sorted by author name (未知作者 last),
    /// comics inside a group sorted by title.
    var authorGroups: [(author: String?, comics: [Comic])] {
        var byAuthor: [String: [Comic]] = [:]
        var unknown: [Comic] = []
        for comic in shown {
            let a = (comic.author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if a.isEmpty { unknown.append(comic) } else { byAuthor[a, default: []].append(comic) }
        }
        func byTitle(_ list: [Comic]) -> [Comic] {
            list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        var groups = byAuthor.keys
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { (author: Optional($0), comics: byTitle(byAuthor[$0] ?? [])) }
        if !unknown.isEmpty { groups.append((author: nil, comics: byTitle(unknown))) }
        return groups
    }
    var body: some View {
        NavigationStack {
            Group {
                if shown.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: localOnly ? "folder" : "books.vertical")
                            .font(.system(size: 44)).foregroundColor(.secondary)
                        Text(localOnly ? "还没有本地漫画" : "书架还空着").font(.headline)
                        Text(localOnly
                             ? "去「导入」选本地文件、局域网传输\n或网盘下载，漫画会存到这里"
                             : "在「导入」里选自己的本地文件，\n或用「网页导入」导入网页中的图片目录")
                            .multilineTextAlignment(.center).foregroundColor(.secondary).font(.subheadline)
                    }.padding()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            ForEach(authorGroups, id: \.author) { group in
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Text(privacyMode ? "隐私模式" : (group.author ?? "未知作者"))
                                            .font(.headline)
                                        Text("\(group.comics.count) 本")
                                            .font(.caption).foregroundColor(.secondary)
                                    }
                                    LazyVGrid(columns: columns, spacing: 16) {
                                        ForEach(group.comics) { comic in
                                            shelfCell(comic)
                                        }
                                    }
                                }
                            }
                        }.padding()
                    }
                }
            }
            .navigationTitle(localOnly ? "本地" : "耄耄漫画")
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button { privacyMode.toggle() } label: {
                        Image(systemName: privacyMode ? "eye.slash.fill" : "eye.slash")
                    }
                    .accessibilityLabel(privacyMode ? "关闭隐私模式" : "开启隐私模式")
                }
            }
            .navigationDestination(for: UUID.self) { id in
                if let comic = store.comics.first(where: { $0.id == id }) {
                    ComicDetailView(comic: comic)
                }
            }
        }
    }
}

extension ShelfView {
    @ViewBuilder func shelfCell(_ comic: Comic) -> some View {
        NavigationLink(value: comic.id) {
            VStack(alignment: .leading, spacing: 6) {
                CoverImage(comic: comic)
                    .aspectRatio(3/4, contentMode: .fit)
                    .background(Color.secondary.opacity(0.12))
                    .cornerRadius(10).clipped()
                    .blur(radius: privacyMode ? 18 : 0)
                    .overlay {
                        if privacyMode {
                            Image(systemName: "lock.fill")
                                .foregroundColor(.secondary)
                        }
                    }
                Text(privacyMode ? "••••••" : comic.title)
                    .font(.subheadline).lineLimit(2)
                    .foregroundColor(.primary)
                if !privacyMode {
                    ComicProgressView(comic: comic)
                }
            }
        }
        .contextMenu {
            Button(role: .destructive) { store.deleteComic(comic) } label: {
                Label("从书架删除", systemImage: "trash")
            }
        }
    }
}

struct ComicDetailView: View {
    @EnvironmentObject var store: LibraryStore
    let comic: Comic
    @State private var coverItem: PhotosPickerItem? = nil
    @State private var authorText = ""
    @State private var authorLoaded = false
    var live: Comic { store.comics.first(where: { $0.id == comic.id }) ?? comic }
    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    CoverImage(comic: live)
                        .frame(width: 84, height: 112).background(Color.secondary.opacity(0.12))
                        .cornerRadius(8).clipped()
                    VStack(alignment: .leading, spacing: 6) {
                        Text(live.title).font(.headline)
                        if let author = live.author, !author.isEmpty {
                            Text("作者：\(author)").font(.subheadline).foregroundColor(.secondary)
                        }
                        Text("共 \(live.chapters.count) 话").font(.subheadline).foregroundColor(.secondary)
                        ComicProgressView(comic: live, detailed: true)
                        if let lastID = live.lastChapterID,
                           let ch = live.chapters.first(where: { $0.id == lastID }) {
                            Text("上次读到：\(ch.title) 第 \(live.lastPage + 1) 页")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
            Section("作者") {
                HStack {
                    TextField("作者名（可留空）", text: $authorText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("保存") { store.setAuthor(comicID: live.id, author: authorText) }
                        .disabled(authorText.trimmingCharacters(in: .whitespaces)
                                    == (live.author ?? ""))
                }
                Text("同一作者的漫画在书架里会排在一起；改完点保存。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Section("封面") {
                PhotosPicker(selection: $coverItem, matching: .images) {
                    Label("从相册选图设为封面", systemImage: "photo.badge.plus")
                }
                .onChange(of: coverItem) { item in
                    guard let item else { return }
                    Task {
                        if let data = try? await item.loadTransferable(type: Data.self) {
                            store.setCover(comicID: live.id, data: data)
                        }
                        coverItem = nil
                    }
                }
                if live.coverLocalFile == "cover-custom.jpg" {
                    Button("恢复默认封面", role: .destructive) { store.clearCover(comicID: live.id) }
                }
            }
            if live.chapters.contains(where: { !$0.url.isEmpty }) {
                Section("下载到本地") {
                    downloadControls
                }
            }
            Section("章节") {
                ForEach(live.chapters) { chapter in
                    NavigationLink {
                        ReaderView(comic: live, chapter: chapter)
                    } label: {
                        HStack {
                            Text(chapter.title).lineLimit(1)
                            Spacer()
                            if !chapter.localImages.isEmpty && !chapter.url.isEmpty {
                                Label("已下载", systemImage: "arrow.down.circle.fill")
                                    .font(.caption).foregroundColor(.green)
                            }
                            chapterProgressLabel(chapter)
                            if chapter.id == live.lastChapterID {
                                Image(systemName: "bookmark.fill").foregroundColor(.orange).font(.caption)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(live.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !authorLoaded { authorText = live.author ?? ""; authorLoaded = true }
        }
    }

    /// Whole-comic download: progress, cancel, resume/retry-failed.
    /// Already-downloaded chapters are skipped, so the same button
    /// resumes after cancel and retries only failed chapters.
    @ViewBuilder var downloadControls: some View {
        let pending = store.pendingDownloadChapters(live).count
        let failures = store.downloadFailures[live.id] ?? []
        if store.isDownloading(live.id) {
            VStack(alignment: .leading, spacing: 8) {
                ProgressView(value: store.downloadFraction)
                Text(store.downloadStatus)
                    .font(.footnote).foregroundColor(.secondary)
                Button("取消下载", role: .destructive) { store.cancelDownload() }
            }
        } else if pending == 0 {
            Label("已全部下载到本地，断网也能看", systemImage: "checkmark.circle.fill")
                .foregroundColor(.green)
            if store.lastDownloadComicID == live.id, !store.downloadStatus.isEmpty {
                Text(store.downloadStatus)
                    .font(.footnote).foregroundColor(.secondary)
            }
        } else {
            Button {
                store.startDownload(comicID: live.id)
            } label: {
                Label(failures.isEmpty
                      ? "下载全本到本地（还剩 \(pending) 话）"
                      : "重试失败章节（还剩 \(pending) 话）",
                      systemImage: "arrow.down.circle")
            }
            .disabled(store.downloadingComicID != nil)
            if store.downloadingComicID != nil {
                Text("另一本漫画正在下载，等它下完再下这本")
                    .font(.footnote).foregroundColor(.secondary)
            } else if store.lastDownloadComicID == live.id,
                      !store.downloadStatus.isEmpty {
                Text(store.downloadStatus)
                    .font(.footnote).foregroundColor(.secondary)
            }
            Text("逐话下载到手机本地，断网可看；已下载的章节自动跳过，可断点续下。")
                .font(.footnote).foregroundColor(.secondary)
        }
    }

    /// Per-chapter progress: checkmark when finished, r/t 页 when partly
    /// read, total pages when known but untouched, nothing when unknown.
    @ViewBuilder func chapterProgressLabel(_ chapter: Chapter) -> some View {
        let read = live.readPages(of: chapter)
        let total = live.totalPages(of: chapter)
        if let total, total > 0, read >= total {
            Label("读完", systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundColor(.green)
        } else if read > 0 {
            Text(total != nil ? "\(read)/\(total!) 页" : "已读 \(read) 页")
                .font(.caption).foregroundColor(.secondary)
        } else if let total, total > 0 {
            Text("\(total) 页").font(.caption).foregroundColor(.secondary)
        }
    }
}

// MARK: - Reading progress (bar + 已读 X/Y 页 · Z%, with fallbacks)
struct ComicProgressView: View {
    let comic: Comic
    var detailed = false
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let fraction = comic.progressFraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(.orange)
                Text(progressText)
                    .font(detailed ? .subheadline : .caption)
                    .foregroundColor(.secondary).lineLimit(1)
            } else {
                Text(progressText)
                    .font(detailed ? .subheadline : .caption)
                    .foregroundColor(.secondary).lineLimit(1)
            }
        }
    }
    var progressText: String {
        let read = comic.totalReadPages
        if comic.allPageCountsKnown, comic.knownTotalPages > 0 {
            if read == 0 { return "共 \(comic.knownTotalPages) 页 · 未读" }
            let pct = Int((Double(read) / Double(comic.knownTotalPages) * 100).rounded())
            return "已读 \(read)/\(comic.knownTotalPages) 页 · \(pct)%"
        }
        if comic.hasStartedReading {
            if let n = comic.lastChapterNumber {
                return read > 0
                    ? "共 \(comic.chapters.count) 话 · 读到第 \(n) 话 · 已读 \(read) 页"
                    : "共 \(comic.chapters.count) 话 · 读到第 \(n) 话"
            }
            return "共 \(comic.chapters.count) 话 · 已读 \(read) 页"
        }
        return "共 \(comic.chapters.count) 话 · 未读"
    }
}

// MARK: - Cover (custom local cover first, then first local page, then remote)
struct CoverImage: View {
    let comic: Comic
    var body: some View {
        if let file = LibraryStore.coverFileURL(for: comic),
           let img = UIImage(contentsOfFile: file.path) {
            Image(uiImage: img).resizable().scaledToFill()
        } else {
            RemoteImage(urlString: comic.coverURL, referer: comic.sourceURL)
        }
    }
}
