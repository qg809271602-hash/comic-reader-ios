import SwiftUI

struct ReaderView: View {
    @EnvironmentObject var store: LibraryStore
    let comic: Comic
    @State var chapter: Chapter
    var ephemeral: Bool = false

    @State private var pageURLs: [String] = []
    @State private var localFiles: [URL] = []
    @State private var loading = true
    @State private var errorText: String? = nil
    @State private var pageIndex = 0
    @AppStorage("readerMode") private var mode = "scroll"   // scroll(条漫) | manga(日漫下滑) | page(翻页)
    @AppStorage("readerTheme") private var theme = "black"   // black | paper

    var bg: Color { theme == "paper" ? Color(red: 0.96, green: 0.93, blue: 0.86) : .black }
    var pageCount: Int { max(pageURLs.count, localFiles.count) }
    var chapterIndex: Int { comic.chapters.firstIndex(where: { $0.id == chapter.id }) ?? 0 }

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()
            if loading {
                VStack(spacing: 10) { ProgressView(); Text("加载图片中…").foregroundColor(.secondary) }
            } else if let errorText {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").font(.title)
                    Text(errorText).multilineTextAlignment(.center).padding(.horizontal)
                    Button("重试") { Task { await load() } }.buttonStyle(.borderedProminent)
                }.foregroundColor(theme == "paper" ? .primary : .white)
            } else if mode == "scroll" {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(0..<pageCount, id: \.self) { i in
                            pageView(i).onAppear { pageIndex = i; saveProgress() }
                        }
                        chapterNav.padding(.vertical, 24)
                    }
                }
            } else if mode == "manga" {
                GeometryReader { geo in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(0..<pageCount, id: \.self) { i in
                                pageView(i, width: geo.size.width)
                                    .onAppear { pageIndex = i; saveProgress() }
                            }
                            chapterNav.padding(.vertical, 24)
                        }
                    }
                }
            } else {
                TabView(selection: $pageIndex) {
                    ForEach(0..<pageCount, id: \.self) { i in
                        ScrollView { pageView(i) }.tag(i)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .onChange(of: pageIndex) { _ in saveProgress() }
            }
        }
        .navigationTitle(chapter.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    mode = mode == "scroll" ? "manga" : (mode == "manga" ? "page" : "scroll")
                } label: {
                    Label(modeTitle, systemImage: modeIcon).font(.caption)
                }
                Button { theme = theme == "black" ? "paper" : "black" } label: {
                    Image(systemName: theme == "black" ? "sun.max" : "moon")
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button("上一话") { goChapter(-1) }.disabled(chapterIndex <= 0)
                Spacer()
                Text(pageCount > 0 ? "\(min(pageIndex + 1, pageCount)) / \(pageCount)" : "")
                    .font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("下一话") { goChapter(1) }.disabled(chapterIndex >= comic.chapters.count - 1)
            }
        }
        .task(id: chapter.id) { await load() }
    }

    var modeTitle: String {
        switch mode {
        case "manga": return "日漫下滑"
        case "page": return "翻页"
        default: return "条漫下滑"
        }
    }
    var modeIcon: String {
        switch mode {
        case "manga": return "rectangle.portrait.on.rectangle.portrait"
        case "page": return "book.pages"
        default: return "arrow.up.arrow.down"
        }
    }

    @ViewBuilder func pageView(_ i: Int, width: CGFloat? = nil) -> some View {
        if i < localFiles.count {
            if let img = UIImage(contentsOfFile: localFiles[i].path) {
                if let width {
                    Image(uiImage: img).resizable().scaledToFit().frame(width: width)
                } else {
                    Image(uiImage: img).resizable().scaledToFit()
                }
            }
        } else if i < pageURLs.count {
            RemoteImage(urlString: pageURLs[i], referer: chapter.url, fillWidth: width)
        }
    }

    var chapterNav: some View {
        HStack(spacing: 16) {
            Button("上一话") { goChapter(-1) }.disabled(chapterIndex <= 0)
            Button("下一话") { goChapter(1) }.disabled(chapterIndex >= comic.chapters.count - 1)
        }.buttonStyle(.borderedProminent)
    }

    func goChapter(_ delta: Int) {
        let next = chapterIndex + delta
        guard comic.chapters.indices.contains(next) else { return }
        chapter = comic.chapters[next]
        pageIndex = 0
    }
    func saveProgress() {
        if !ephemeral {
            store.recordProgress(comicID: comic.id, chapterID: chapter.id,
                                 page: pageIndex, totalPages: pageCount > 0 ? pageCount : nil)
        }
    }
    func load() async {
        loading = true; errorText = nil; pageURLs = []; localFiles = []
        if !chapter.localImages.isEmpty {
            let dir = LibraryStore.localRoot.appendingPathComponent(comic.id.uuidString)
            localFiles = chapter.localImages.map { dir.appendingPathComponent($0) }
            if !ephemeral {
                store.recordChapterPageCount(comicID: comic.id, chapterID: chapter.id,
                                             totalPages: localFiles.count)
            }
            loading = false; return
        }
        guard let url = URL(string: chapter.url) else {
            errorText = "章节链接无效"; loading = false; return
        }
        do {
            let html = try await Fetcher.fetchHTML(url)
            pageURLs = Parser.chapterImages(html, base: url)
            if pageURLs.isEmpty {
                errorText = "这一话没有加载到图片，网页可能需要登录或限制访问"
            } else if !ephemeral {
                store.recordChapterPageCount(comicID: comic.id, chapterID: chapter.id,
                                             totalPages: pageURLs.count)
            }
        } catch {
            errorText = error.localizedDescription
        }
        loading = false
    }
}
