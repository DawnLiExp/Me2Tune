import Foundation

extension AudioTrack {
    func resolveURL() -> URL? {
        guard let bookmark else { return url }

        var isStale = false
        guard let resolved = try? URL(
            resolvingBookmarkData: bookmark,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }

        return resolved
    }
}
