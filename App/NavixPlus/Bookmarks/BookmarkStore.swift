//
//  BookmarkStore.swift
//  Navix+
//

import Foundation
import CoreLocation
import SwiftUI

let navixPlusSharedSuiteName = "group.com.navixplus.bookmarks"

struct SavedBookmark: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var latitude: Double
    var longitude: Double
    var dateAdded: Date = Date()
    var subtitle: String? = nil

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct SavedSegmentPreset: Codable, Equatable {
    var isLeadIn: Bool
    var index: Int
    var customSpeedKmh: Double?
    var customVarianceKmh: Double?
    var pauseAtEnd: Bool
}

struct SavedRoute: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var dateAdded: Date = Date()
    var waypoints: [CodableCoordinate]
    var isAutoRouting: Bool
    var loopMode: RouteLoopMode
    var waypointPauseMode: WaypointPauseMode
    var globalBaseSpeedKmh: Double
    var globalSpeedVarianceKmh: Double
    var segmentPresets: [SavedSegmentPreset]
    var leadInPreset: SavedSegmentPreset?
    var loopReturnPreset: SavedSegmentPreset?
}

@MainActor
final class BookmarkStore: ObservableObject {
    static let shared = BookmarkStore()

    private let bookmarksKey = "com.navixplus.bookmarks.saved"
    private let routesKey = "com.navixplus.routes.saved"

    @Published var bookmarks: [SavedBookmark] = []
    @Published var savedRoutes: [SavedRoute] = []

    private var storageDefaults: UserDefaults {
        UserDefaults(suiteName: navixPlusSharedSuiteName) ?? UserDefaults.standard
    }

    init() {
        loadAll()
    }

    func loadAll() {
        if let data = storageDefaults.data(forKey: bookmarksKey) ?? UserDefaults.standard.data(forKey: bookmarksKey),
           let list = try? JSONDecoder().decode([SavedBookmark].self, from: data) {
            self.bookmarks = list
        }
        if let data = storageDefaults.data(forKey: routesKey) ?? UserDefaults.standard.data(forKey: routesKey),
           let list = try? JSONDecoder().decode([SavedRoute].self, from: data) {
            self.savedRoutes = list
        }
    }

    func addBookmark(name: String, coordinate: CLLocationCoordinate2D, subtitle: String? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "Vị trí đã lưu" : trimmed
        let newBm = SavedBookmark(
            name: finalName,
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            dateAdded: Date(),
            subtitle: subtitle
        )
        bookmarks.insert(newBm, at: 0)
        saveBookmarks()
    }

    func deleteBookmark(at offsets: IndexSet) {
        bookmarks.remove(atOffsets: offsets)
        saveBookmarks()
    }

    func addSavedRoute(_ route: SavedRoute) {
        savedRoutes.insert(route, at: 0)
        saveRoutes()
    }

    func deleteSavedRoute(at offsets: IndexSet) {
        savedRoutes.remove(atOffsets: offsets)
        saveRoutes()
    }

    private func saveBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            storageDefaults.set(data, forKey: bookmarksKey)
            UserDefaults.standard.set(data, forKey: bookmarksKey)
        }
    }

    private func saveRoutes() {
        if let data = try? JSONEncoder().encode(savedRoutes) {
            storageDefaults.set(data, forKey: routesKey)
            UserDefaults.standard.set(data, forKey: routesKey)
        }
    }
}
