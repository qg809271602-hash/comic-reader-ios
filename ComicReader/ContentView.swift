import SwiftUI
import PhotosUI

struct ContentView: View {
    var body: some View {
        TabView {
            ShelfView()
                .tabItem { Label("书架", systemImage: "books.vertical") }
            ShelfView(localOnly: true)
                .tabItem { Label("本地", systemImage: "folder") }
            ImportView()
                .tabItem { Label("导入", systemImage: "square.and.arrow.down") }
            SiteCrawlView()
                .tabItem { Label("抓取", systemImage: "globe") }
        }
    }
}

// MARK: - Shelf
struct ShelfView: View {
    @EnvironmentObject var store: LibraryStore
    /// 本地 tab: only comics with local chapters (file / LAN / WebDAV imports).
    var localOnly = false
    let columns = [GridItem(.adaptive(minimum: 104), spacing: 14)]
    var shown: [Comic] {
        localOnly
            ? store.comics.filter { $0.chapters.contains { !$0.localImages.isEmpty } }
            : store.comics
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
                             : "去「抓取」贴一个漫画站网址，\n或在「导入」里贴单话链接 / 选本地文件")
                            .multilineTextAlignment(.center).foregroundColor(.secondary).font(.subheadline)
                    }.padding()
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 16) {
                            ForEach(shown) { comic in
                                NavigationLink(value: comic.id) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        CoverImage(comic: comic)
                                            .aspectRatio(3/4, contentMode: .fit)
                                            .background(Color.secondary.opacity(0.12))
                                            .cornerRadius(10).clipped()
                                        Text(comic.title).font(.subheadline).lineLimit(2)
                                            .foregroundColor(.primary)
                                        ComicProgressView(comic: comic)
                                    }
                                }
                                .contextMenu {
                                    Button(role: .destructive) { store.deleteComic(comic) } label: {
                                        Label("从书架删除", systemImage: "trash")
                                    }
                                }
                            }
                        }.padding()
                    }
                }
            }
            .navigationTitle(localOnly ? "本地" : "耄耄漫画")
            .navigationDestination(for: UUID.self) { id in
                if let comic = store.comics.first(where: { $0.id == id }) {
                    ComicDetailView(comic: comic)
                }
            }
        }
    }
}

struct ComicDetailView: View {
    @EnvironmentObject var store: LibraryStore
    let comic: Comic
    @State private var coverItem: PhotosPickerItem? = nil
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
            Section("章节") {
                ForEach(live.chapters) { chapter in
                    NavigationLink {
                        ReaderView(comic: live, chapter: chapter)
                    } label: {
                        HStack {
                            Text(chapter.title).lineLimit(1)
                            Spacer()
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
