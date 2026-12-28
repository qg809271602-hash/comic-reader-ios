import Foundation

struct Chapter: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var title: String
    var url: String = ""                 // empty for local chapters
    var localImages: [String] = []       // file names under Documents/local/<comicID>/
    var number: Double? = nil
}

struct Comic: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var title: String
    var coverURL: String? = nil
    var coverLocalFile: String? = nil   // relative path under Documents/local/<comicID>/
    var sourceURL: String? = nil
    var chapters: [Chapter] = []
    var addedAt: Date = Date()
    var lastChapterID: UUID? = nil
    var lastPage: Int = 0
}

struct CatalogComic: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var title: String
    var url: String
    var coverURL: String? = nil
    var chapters: [Chapter] = []
}

struct SiteCatalog: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var baseURL: String
    var comics: [CatalogComic] = []
    var pagesVisited: Int = 0
    var crawledAt: Date = Date()
    /// Domain shown as a subtitle under the site's own name.
    var hostName: String { URL(string: baseURL)?.host ?? baseURL }
}

struct LibraryData: Codable {
    var comics: [Comic] = []
    var sites: [SiteCatalog] = []
}
