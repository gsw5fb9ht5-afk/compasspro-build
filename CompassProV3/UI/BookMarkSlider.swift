import CoreLocation
import SwiftUI

public struct BookMarkSlider: View {
    @ObservedObject public var bookmarkManager: BookmarkManager
    public var currentCoordinate: CLLocationCoordinate2D?
    public var onSelectBookmark: (SavedBookmark) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var newBookmarkName = ""
    @State private var showSavePrompt = false

    public init(
        bookmarkManager: BookmarkManager,
        currentCoordinate: CLLocationCoordinate2D?,
        onSelectBookmark: @escaping (SavedBookmark) -> Void
    ) {
        self.bookmarkManager = bookmarkManager
        self.currentCoordinate = currentCoordinate
        self.onSelectBookmark = onSelectBookmark
    }

    private var filteredBookmarks: [SavedBookmark] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return bookmarkManager.bookmarks }
        return bookmarkManager.bookmarks.filter {
            $0.name.localizedCaseInsensitiveContains(query)
        }
    }

    public var body: some View {
        NavigationView {
            List {
                if let coord = currentCoordinate {
                    Section {
                        Button {
                            newBookmarkName = ""
                            showSavePrompt = true
                        } label: {
                            Label(
                                String(format: "Lưu tọa độ hiện tại (%.4f, %.4f)", coord.latitude, coord.longitude),
                                systemImage: "bookmark.fill"
                            )
                            .foregroundColor(.accentColor)
                        }
                    }
                }

                if filteredBookmarks.isEmpty {
                    Section {
                        VStack(spacing: 10) {
                            Image(systemName: "bookmark.slash")
                                .font(.largeTitle)
                                .foregroundColor(.secondary)
                            Text("Chưa có điểm đã lưu")
                                .font(.headline)
                            Text("Chạm vào bản đồ rồi lưu lại các vị trí thường dùng để chọn nhanh.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    }
                } else {
                    Section(header: Text("Danh sách vị trí (\(filteredBookmarks.count))")) {
                        ForEach(filteredBookmarks) { item in
                            Button {
                                onSelectBookmark(item)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.name)
                                        .font(.headline)
                                        .foregroundColor(.primary)
                                    Text(String(format: "%.6f, %.6f", item.latitude, item.longitude))
                                        .font(.caption.monospaced())
                                        .foregroundColor(.secondary)
                                }
                                .padding(.vertical, 3)
                            }
                        }
                        .onDelete { offsets in
                            // Map filtered offsets back to store items safely
                            let idsToDelete = offsets.map { filteredBookmarks[$0].id }
                            for id in idsToDelete {
                                bookmarkManager.deleteBookmark(id: id)
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Tìm trong điểm đã lưu...")
            .navigationTitle("Điểm đã lưu")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    EditButton()
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") { dismiss() }
                }
            }
            .alert("Đặt tên điểm lưu", isPresented: $showSavePrompt) {
                TextField("Ví dụ: Nhà riêng, Công ty...", text: $newBookmarkName)
                Button("Lưu") {
                    if let coord = currentCoordinate {
                        bookmarkManager.addBookmark(name: newBookmarkName, coordinate: coord)
                    }
                }
                Button("Hủy", role: .cancel) {}
            } message: {
                if let coord = currentCoordinate {
                    Text(String(format: "Tọa độ: %.5f, %.5f", coord.latitude, coord.longitude))
                }
            }
        }
    }
}
