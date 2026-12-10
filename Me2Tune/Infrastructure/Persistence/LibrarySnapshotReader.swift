import Foundation
import SwiftData

nonisolated enum LibrarySnapshotReader {
    static var orderedAlbums: FetchDescriptor<SDAlbum> {
        FetchDescriptor(sortBy: [SortDescriptor(\.displayOrder), SortDescriptor(\.stableId)])
    }

    @concurrent
    static func albums(in container: ModelContainer) async throws -> [Album] {
        let context = ModelContext(container)
        return try context.fetch(orderedAlbums).map { album in
            try Task.checkCancellation()
            return album.toAlbum()
        }
    }
}
