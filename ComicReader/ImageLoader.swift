import SwiftUI
import CryptoKit

/// Downloads page images with a browser UA + Referer (many comic CDNs check it)
/// and caches them on disk so re-reading works offline.
enum ImageLoader {
    static var cacheDir: URL {
        let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("pages", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static func cacheFile(for urlString: String) -> URL {
        let hash = SHA256.hash(data: Data(urlString.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent(hash + ".img")
    }
    static func load(_ urlString: String, referer: String?) async -> UIImage? {
        let file = cacheFile(for: urlString)
        if let data = try? Data(contentsOf: file), let img = UIImage(data: data) { return img }
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.setValue(Fetcher.userAgent, forHTTPHeaderField: "User-Agent")
        if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
        req.timeoutInterval = 30
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              ((resp as? HTTPURLResponse)?.statusCode ?? 200) < 400,
              let img = UIImage(data: data) else { return nil }
        try? data.write(to: file)
        return img
    }
    static func cacheSizeMB() -> Double {
        let files = (try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let total = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return Double(total) / 1_048_576
    }
    static func clearCache() { try? FileManager.default.removeItem(at: cacheDir) }
}

struct RemoteImage: View {
    let urlString: String?
    var referer: String? = nil
    var fillWidth: CGFloat? = nil   // manga mode: stretch page to screen width
    @State private var image: UIImage?
    @State private var failed = false
    var body: some View {
        Group {
            if let image {
                if let fillWidth {
                    Image(uiImage: image).resizable().scaledToFit().frame(width: fillWidth)
                } else {
                    Image(uiImage: image).resizable().scaledToFit()
                }
            } else if failed {
                VStack(spacing: 6) {
                    Image(systemName: "photo.badge.exclamationmark").font(.title2)
                    Text("图片加载失败").font(.caption)
                }.foregroundColor(.secondary).frame(maxWidth: .infinity, minHeight: 180)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 180)
            }
        }
        .task(id: urlString) {
            guard let urlString else { failed = true; return }
            image = await ImageLoader.load(urlString, referer: referer)
            failed = image == nil
        }
    }
}
