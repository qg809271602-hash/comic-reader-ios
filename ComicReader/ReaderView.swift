import SwiftUI
import ImageIO

struct ReaderView: View {
    @EnvironmentObject var store: LibraryStore
    let comic: Comic
    @State var chapter: Chapter
    var ephemeral: Bool = false

    @State private var pageURLs: [String] = []
    @State private var localFiles: [URL] = []
    @State private var pageSizes: [CGSize?] = []   // known pixel sizes (local/cached)
    @State private var loading = true
    @State private var errorText: String? = nil
    @State private var chapterPageReferer: String? = nil  // final chapter URL after redirects
    @State private var pageIndex = 0              // index into displayPages
    @State private var lastSourceIndex = 0        // for remapping on setting changes
    @AppStorage("readerMode") private var mode = "scroll"   // scroll(条漫) | manga(日漫下滑) | page(翻页)
    @AppStorage("readerTheme") private var theme = "black"   // black | paper | texture
    @AppStorage("readerRTL") private var rtl = false          // 翻页从右到左（日漫）
    @AppStorage("readerSplitWide") private var splitWide = true   // 宽图切成两页
    @AppStorage("readerTrimMargins") private var trimMargins = false // 去白边
    @AppStorage("readerFitHeight") private var fitHeight = false     // 贴合高度

    var bg: Color {
        switch theme {
        case "paper": return Color(red: 0.96, green: 0.93, blue: 0.86)
        case "texture": return Color(red: 0.16, green: 0.14, blue: 0.12)
        default: return .black
        }
    }
    var pageCount: Int { max(pageURLs.count, localFiles.count) }
    var chapterIndex: Int { comic.chapters.firstIndex(where: { $0.id == chapter.id }) ?? 0 }

    /// One screen page: a whole source page, or one half of a split wide page.
    struct DisplayPage: Identifiable {
        let source: Int
        let half: Int   // 0 whole, 1 left, 2 right
        var id: String { "\(source)-\(half)" }
    }
    /// Reading order. Wide pages (known size, width > height) split into two
    /// halves in page mode; RTL reads the right half first. The array is
    /// reversed for RTL so TabView's swipe-right moves to the next page.
    var displayPages: [DisplayPage] {
        var pages: [DisplayPage] = []
        for i in 0..<pageCount {
            let wide = splitWide && mode == "page"
                && i < pageSizes.count
                && (pageSizes[i].map { $0.width > $0.height } ?? false)
            if wide {
                if rtl {
                    pages.append(DisplayPage(source: i, half: 2))
                    pages.append(DisplayPage(source: i, half: 1))
                } else {
                    pages.append(DisplayPage(source: i, half: 1))
                    pages.append(DisplayPage(source: i, half: 2))
                }
            } else {
                pages.append(DisplayPage(source: i, half: 0))
            }
        }
        return rtl && mode == "page" ? pages.reversed() : pages
    }
    var currentSource: Int {
        displayPages.indices.contains(pageIndex) ? displayPages[pageIndex].source : 0
    }

    var body: some View {
        ZStack {
            if theme == "texture" {
                TextureBackground().ignoresSafeArea()
            } else {
                bg.ignoresSafeArea()
            }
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
                GeometryReader { geo in
                    TabView(selection: $pageIndex) {
                        ForEach(Array(displayPages.enumerated()), id: \.element.id) { idx, dp in
                            ScrollView([.vertical, .horizontal]) {
                                pageView(dp.source, half: dp.half, screen: geo.size)
                                    .frame(minWidth: geo.size.width,
                                           minHeight: geo.size.height)
                            }.tag(idx)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                }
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
                Menu {
                    Toggle("从右到左翻页（日漫）", isOn: $rtl)
                    Toggle("宽图自动切成两页", isOn: $splitWide)
                    Toggle("自动去白边", isOn: $trimMargins)
                    Toggle("贴合高度显示", isOn: $fitHeight)
                    Divider()
                    Picker("阅读背景", selection: $theme) {
                        Text("深色").tag("black")
                        Text("纸色").tag("paper")
                        Text("纹理").tag("texture")
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button("上一话") { goChapter(-1) }.disabled(chapterIndex <= 0)
                Spacer()
                Text(pageCount > 0 ? "\(currentSource + 1) / \(pageCount)" : "")
                    .font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("下一话") { goChapter(1) }.disabled(chapterIndex >= comic.chapters.count - 1)
            }
        }
        .task(id: chapter.id) { await load() }
        .onChange(of: mode) { _ in remapPageIndex() }
        .onChange(of: rtl) { _ in remapPageIndex() }
        .onChange(of: splitWide) { _ in remapPageIndex() }
    }

    var modeTitle: String {
        switch mode {
        case "manga": return "日漫下滑"
        case "page": return rtl ? "翻页·右到左" : "翻页"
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

    /// Keep showing the same source page after mode/direction/split changes.
    func remapPageIndex() {
        let pages = displayPages
        guard !pages.isEmpty else { return }
        if mode == "page" {
            // RTL array is reversed: first match from the end is reading-first.
            if rtl, let idx = pages.lastIndex(where: { $0.source == lastSourceIndex }) {
                pageIndex = idx
            } else if let idx = pages.firstIndex(where: { $0.source == lastSourceIndex }) {
                pageIndex = idx
            }
        } else {
            pageIndex = lastSourceIndex
        }
    }

    @ViewBuilder func pageView(_ i: Int, half: Int = 0,
                               width: CGFloat? = nil, screen: CGSize? = nil) -> some View {
        if i < localFiles.count {
            ReaderPageImage(file: localFiles[i], half: half,
                            trim: trimMargins, fitHeight: fitHeight && screen != nil,
                            width: width, screen: screen)
        } else if i < pageURLs.count {
            ReaderPageImage(urlString: pageURLs[i],
                            referer: chapterPageReferer ?? chapter.url, half: half,
                            trim: trimMargins, fitHeight: fitHeight && screen != nil,
                            width: width, screen: screen)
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
        lastSourceIndex = 0
    }
    func saveProgress() {
        lastSourceIndex = mode == "page" ? currentSource : pageIndex
        if !ephemeral {
            store.recordProgress(comicID: comic.id, chapterID: chapter.id,
                                 page: lastSourceIndex,
                                 totalPages: pageCount > 0 ? pageCount : nil)
        }
    }
    /// Pixel size from the file header only (no full decode).
    static func pixelSize(ofFile url: URL) -> CGSize? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? NSNumber,
              let h = props[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
        return CGSize(width: w.doubleValue, height: h.doubleValue)
    }
    func load() async {
        loading = true; errorText = nil; pageURLs = []; localFiles = []; pageSizes = []
        if !chapter.localImages.isEmpty {
            let dir = LibraryStore.localRoot.appendingPathComponent(comic.id.uuidString)
            localFiles = chapter.localImages.map { dir.appendingPathComponent($0) }
            pageSizes = localFiles.map { Self.pixelSize(ofFile: $0) }
            if !ephemeral {
                store.recordChapterPageCount(comicID: comic.id, chapterID: chapter.id,
                                             totalPages: localFiles.count)
            }
            pageIndex = (mode == "page" && rtl) ? max(displayPages.count - 1, 0) : 0
            lastSourceIndex = 0
            loading = false; return
        }
        guard let url = Fetcher.normalize(chapter.url) else {
            errorText = "章节链接无效（\(chapter.url)）"; loading = false; return
        }
        do {
            // Resolve relative image URLs against where redirects landed,
            // and use that as the Referer the image CDN will check.
            let fetched = try await Fetcher.fetchHTMLWithFinalURL(url)
            chapterPageReferer = fetched.finalURL.absoluteString
            pageURLs = Parser.chapterImages(fetched.html, base: fetched.finalURL)
            // Wide-page splitting for online pages uses already-cached files.
            pageSizes = pageURLs.map {
                Self.pixelSize(ofFile: ImageLoader.cacheFile(for: $0))
            }
            if pageURLs.isEmpty {
                errorText = "这一话没抓到图片：网页可能需要登录、限制访问，或图片由脚本动态加载。点重试，或换一话试试。"
            } else if !ephemeral {
                store.recordChapterPageCount(comicID: comic.id, chapterID: chapter.id,
                                             totalPages: pageURLs.count)
            }
            pageIndex = (mode == "page" && rtl) ? max(displayPages.count - 1, 0) : 0
            lastSourceIndex = 0
        } catch {
            errorText = error.localizedDescription
        }
        loading = false
    }
}

/// Procedural paper-like texture: warm gradient + deterministic grain.
struct TextureBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.20, green: 0.17, blue: 0.13),
                                    Color(red: 0.12, green: 0.10, blue: 0.09)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Canvas { ctx, size in
                var seed: UInt64 = 0x9E3779B97F4A7C15
                func rnd() -> Double {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    return Double(seed >> 33) / Double(1 << 31)
                }
                for _ in 0..<2600 {
                    let x = rnd() * size.width, y = rnd() * size.height
                    let r = 0.6 + rnd() * 1.3
                    let light = rnd() > 0.5
                    ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: r, height: r)),
                             with: .color(light ? Color.white.opacity(0.05)
                                                : Color.black.opacity(0.16)))
                }
            }
        }
    }
}

/// One reader page image: loads (local file or remote), optionally trims
/// white margins and/or crops to the left/right half, processed off-main
/// and cached. Falls back to the original image on any failure.
struct ReaderPageImage: View {
    var file: URL? = nil
    var urlString: String? = nil
    var referer: String? = nil
    var half: Int = 0
    var trim: Bool = false
    var fitHeight: Bool = false
    var width: CGFloat? = nil
    var screen: CGSize? = nil
    @State private var image: UIImage?
    @State private var failed = false
    @State private var attempt = 0

    private var cacheKey: String {
        "\(file?.path ?? urlString ?? "")|\(half)|\(trim)"
    }
    var body: some View {
        Group {
            if let image {
                if fitHeight, let screen {
                    Image(uiImage: image).resizable().scaledToFit()
                        .frame(height: screen.height)
                } else if let width {
                    Image(uiImage: image).resizable().scaledToFit().frame(width: width)
                } else if let screen {
                    Image(uiImage: image).resizable().scaledToFit()
                        .frame(width: screen.width)
                } else {
                    Image(uiImage: image).resizable().scaledToFit()
                }
            } else if failed {
                Button {
                    failed = false
                    attempt += 1
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.badge.exclamationmark").font(.title2)
                        Text("这一页图片下载失败，点这里重试").font(.caption)
                    }.foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 180)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 180)
            }
        }
        .task(id: "\(cacheKey)|\(attempt)") { await loadImage() }
    }

    private func loadImage() async {
        if let hit = PageImageCache.shared.object(forKey: cacheKey as NSString) {
            image = hit; failed = false; return
        }
        let source: UIImage?
        if let file {
            source = await Task.detached(priority: .userInitiated) {
                UIImage(contentsOfFile: file.path)
            }.value
        } else if let urlString {
            source = await ImageLoader.load(urlString, referer: referer)
        } else {
            source = nil
        }
        guard let source else { failed = true; return }
        let halfCopy = half, trimCopy = trim
        let processed = await Task.detached(priority: .userInitiated) {
            PageImageProcessor.process(source, half: halfCopy, trim: trimCopy)
        }.value
        PageImageCache.shared.setObject(processed, forKey: cacheKey as NSString)
        image = processed
        failed = false
    }
}

enum PageImageCache {
    static let shared: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 60
        return c
    }()
}

enum PageImageProcessor {
    static func process(_ image: UIImage, half: Int, trim: Bool) -> UIImage {
        var img = normalized(image)
        if trim, let cropped = trimWhiteMargins(img) { img = cropped }
        if half == 1 || half == 2, let cg = img.cgImage {
            let w = cg.width, h = cg.height
            let rect = half == 1
                ? CGRect(x: 0, y: 0, width: w / 2, height: h)
                : CGRect(x: w / 2, y: 0, width: w - w / 2, height: h)
            if let part = cg.cropping(to: rect) {
                img = UIImage(cgImage: part, scale: img.scale, orientation: .up)
            }
        }
        return img
    }

    /// Redraw so cgImage pixels match the displayed orientation.
    private static func normalized(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(at: .zero)
        }
    }

    /// Scan a downscaled copy for near-white/transparent borders and crop
    /// them off. Returns nil (keep original) when nothing meaningful trims.
    private static func trimWhiteMargins(_ image: UIImage) -> UIImage? {
        guard let cg = image.cgImage, cg.width > 40, cg.height > 40 else { return nil }
        let scanW = 200
        let scanH = max(1, scanW * cg.height / cg.width)
        var pixels = [UInt8](repeating: 0, count: scanW * scanH * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &pixels, width: scanW, height: scanH,
                                  bitsPerComponent: 8, bytesPerRow: scanW * 4,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        // Flip so buffer row 0 is the image top.
        ctx.translateBy(x: 0, y: CGFloat(scanH))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: scanW, height: scanH))
        func isBlank(_ x: Int, _ y: Int) -> Bool {
            let o = (y * scanW + x) * 4
            if pixels[o + 3] < 12 { return true }
            return pixels[o] > 242 && pixels[o + 1] > 242 && pixels[o + 2] > 242
        }
        var minX = scanW, maxX = -1, minY = scanH, maxY = -1
        for y in 0..<scanH {
            for x in 0..<scanW where !isBlank(x, y) {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        // Content already fills the page: nothing to trim.
        if minX <= 1, minY <= 1, maxX >= scanW - 2, maxY >= scanH - 2 { return nil }
        let sx = Double(cg.width) / Double(scanW)
        let sy = Double(cg.height) / Double(scanH)
        let pad = 4.0
        let rect = CGRect(
            x: max(0, Double(minX) * sx - pad),
            y: max(0, Double(minY) * sy - pad),
            width: min(Double(cg.width), Double(maxX - minX + 1) * sx + pad * 2),
            height: min(Double(cg.height), Double(maxY - minY + 1) * sy + pad * 2))
        guard rect.width > 20, rect.height > 20,
              let cropped = cg.cropping(to: rect) else { return nil }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: .up)
    }
}
