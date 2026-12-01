import CoreLocation
import Foundation
import SwiftUI

@main
public struct CompassProV3App: App {
    @StateObject private var bridge = VirtualAccessoryBridge.shared
    @StateObject private var routeEngine = RouteSimulationEngine()
    @StateObject private var bookmarkManager = BookmarkManager()

    @State private var selectedTab: Int = 0
    @State private var controlMode: LocationControlMode = .fixed
    @State private var gpxAlertMessage: String?

    public init() {}

    public var body: some Scene {
        WindowGroup {
            TabView(selection: $selectedTab) {
                LocSimView(
                    bridge: bridge,
                    routeEngine: routeEngine,
                    bookmarkManager: bookmarkManager,
                    mode: $controlMode
                )
                .tabItem {
                    Label("La bàn GPS", systemImage: "location.north.circle.fill")
                }
                .tag(0)

                AccessorySettingsView(bridge: bridge)
                    .tabItem {
                        Label("Phụ kiện & Cài đặt", systemImage: "antenna.radiowaves.left.and.right.circle.fill")
                    }
                    .tag(1)
            }
            .onOpenURL { url in
                importGPX(from: url)
            }
            .alert("Nhập lộ trình GPX", isPresented: Binding(
                get: { gpxAlertMessage != nil },
                set: { if !$0 { gpxAlertMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(gpxAlertMessage ?? "")
            }
        }
    }

    private func importGPX(from url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            gpxAlertMessage = "Không thể đọc tệp GPX được chọn."
            return
        }
        let coords = GPXRouteParser.parse(data: data)
        guard !coords.isEmpty else {
            gpxAlertMessage = "Không tìm thấy tọa độ hợp lệ (<trkpt> / <rtept> / <wpt>) trong tệp GPX."
            return
        }
        selectedTab = 0
        controlMode = .route
        routeEngine.loadGPXCoordinates(coords, currentAnchor: bridge.currentEffectiveCoordinate)
        gpxAlertMessage = "Đã nhập \(coords.count) tọa độ GPX (tự động dẫn từ vị trí hiện tại tới Điểm 1)."
    }
}

// MARK: - Lightweight GPX XML Parser

public final class GPXRouteParser: NSObject, XMLParserDelegate {
    private var coordinates: [CLLocationCoordinate2D] = []

    public static func parse(data: Data) -> [CLLocationCoordinate2D] {
        let parserDelegate = GPXRouteParser()
        let parser = XMLParser(data: data)
        parser.delegate = parserDelegate
        parser.parse()
        return parserDelegate.coordinates
    }

    public func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let tag = elementName.lowercased()
        guard tag == "trkpt" || tag == "rtept" || tag == "wpt" else { return }
        guard let latStr = attributeDict["lat"], let lonStr = attributeDict["lon"],
              let lat = Double(latStr), let lon = Double(lonStr) else {
            return
        }
        let coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        if CLLocationCoordinate2DIsValid(coord) {
            coordinates.append(coord)
        }
    }
}
