import CoreLocation
import Foundation

public struct SavedBookmark: Identifiable, Codable, Equatable {
    public let id: UUID
    public var name: String
    public var latitude: Double
    public var longitude: Double
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        latitude: Double,
        longitude: Double,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.createdAt = createdAt
    }

    public var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

@MainActor
public final class BookmarkManager: ObservableObject {
    @Published public private(set) var bookmarks: [SavedBookmark] = []

    private let storageKey = "compassv3.bookmarks"

    public init() {
        load()
    }

    public func addBookmark(name: String, coordinate: CLLocationCoordinate2D) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let item = SavedBookmark(name: trimmed, latitude: coordinate.latitude, longitude: coordinate.longitude)
        bookmarks.insert(item, at: 0)
        save()
    }

    public func deleteBookmarks(at offsets: IndexSet) {
        bookmarks.remove(atOffsets: offsets)
        save()
    }

    public func deleteBookmark(id: UUID) {
        bookmarks.removeAll { $0.id == id }
        save()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([SavedBookmark].self, from: data) else {
            return
        }
        bookmarks = decoded
    }

    private func save() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}
