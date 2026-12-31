import Foundation

extension AudioTrack {
    func resolveURL() -> URL {
        guard let bookmark else { return url }

        var isStale = false
        return (try? URL(
            resolvingBookmarkData: bookmark,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )) ?? url
    }
}
