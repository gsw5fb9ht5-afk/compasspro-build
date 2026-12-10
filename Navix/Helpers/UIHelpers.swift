//
//  UIHelpers.swift
//  Navix
//

import Foundation
import CoreLocation
import SwiftUI
import UIKit
import UserNotifications

// MARK: - Haptic Feedback

func impactHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .medium) {
    DispatchQueue.main.async {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}

func successHaptic() {
    DispatchQueue.main.async {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}

// MARK: - Distance & Coordinate Formatting / Parsing (WGS-84)

func formatDistanceMeters(_ meters: Double) -> String {
    if meters >= 1000 {
        return String(format: "%.2f km", meters / 1000.0)
    }
    return "\(Int(meters.rounded())) m"
}

/// Parses either a pair pasted into the first field ("21.0285, 105.8542" or "21.0285 105.8542")
/// or separate latitude / longitude strings. Always validates pure WGS-84 bounds.
func parseCoordinateInput(first: String?, second: String?) -> CLLocationCoordinate2D? {
    let fTrim = (first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let sTrim = (second ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

    var latVal: Double?
    var lonVal: Double?

    if !fTrim.isEmpty && sTrim.isEmpty {
        // Support pasting "lat, lon" or "lat lon" in the first box
        let separators = CharacterSet(charactersIn: ",; \t\n")
        let parts = fTrim.components(separatedBy: separators).filter { !$0.isEmpty }
        if parts.count == 2, let la = Double(parts[0]), let lo = Double(parts[1]) {
            latVal = la
            lonVal = lo
        }
    } else if let la = Double(fTrim), let lo = Double(sTrim) {
        latVal = la
        lonVal = lo
    }

    guard let lat = latVal, let lon = lonVal,
          lat.isFinite, lon.isFinite,
          lat >= -90.0, lat <= 90.0,
          lon >= -180.0, lon <= 180.0 else {
        return nil
    }
    return CLLocationCoordinate2D(latitude: lat, longitude: lon)
}

// MARK: - Scene-Safe UIAlertController Presentation

extension UIApplication {
    private func activeTopViewController() -> UIViewController? {
        let scenes = connectedScenes.compactMap { $0 as? UIWindowScene }
        let preferredScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let keyWindow = preferredScene?.windows.first(where: { $0.isKeyWindow }) ?? preferredScene?.windows.first
        guard var top = keyWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    func navixAlert(title: String, body: String) {
        DispatchQueue.main.async {
            guard let top = self.activeTopViewController(), !top.isBeingDismissed else { return }
            let alert = UIAlertController(title: title, message: body, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Đóng", style: .cancel))
            top.present(alert, animated: true)
        }
    }

    func navixConfirmAlert(
        title: String,
        body: String,
        confirmTitle: String = "Xác nhận",
        destructive: Bool = false,
        onConfirm: @escaping () -> Void
    ) {
        DispatchQueue.main.async {
            guard let top = self.activeTopViewController(), !top.isBeingDismissed else { return }
            let alert = UIAlertController(title: title, message: body, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Hủy", style: .cancel))
            alert.addAction(UIAlertAction(
                title: confirmTitle,
                style: destructive ? .destructive : .default
            ) { _ in
                onConfirm()
            })
            top.present(alert, animated: true)
        }
    }

    func navixTextFieldAlert(
        title: String,
        message: String? = nil,
        firstPlaceholder: String,
        firstInitialText: String? = nil,
        secondPlaceholder: String? = nil,
        keyboardType: UIKeyboardType = .default,
        confirmTitle: String = "Xác nhận",
        completion: @escaping (String?, String?) -> Void
    ) {
        DispatchQueue.main.async {
            guard let top = self.activeTopViewController(), !top.isBeingDismissed else { return }
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)

            alert.addTextField { tf in
                tf.placeholder = firstPlaceholder
                tf.text = firstInitialText
                tf.keyboardType = keyboardType
                tf.clearButtonMode = .whileEditing
            }

            if let secondPlaceholder {
                alert.addTextField { tf in
                    tf.placeholder = secondPlaceholder
                    tf.keyboardType = keyboardType
                    tf.clearButtonMode = .whileEditing
                }
            }

            alert.addAction(UIAlertAction(title: "Hủy", style: .cancel))
            alert.addAction(UIAlertAction(title: confirmTitle, style: .default) { _ in
                let firstText = alert.textFields?.first?.text
                let secondText = (secondPlaceholder != nil && (alert.textFields?.count ?? 0) > 1)
                    ? alert.textFields?[1].text
                    : nil
                completion(firstText, secondText)
            })

            top.present(alert, animated: true)
        }
    }
}

// MARK: - Local Notification Helper for Background Waypoint Pause

enum NavixNotifier {
    static func requestPermissionIfNeeded() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    static func notifyBackgroundPause(atWaypointLabel label: String) {
        DispatchQueue.main.async {
            guard UIApplication.shared.applicationState != .active else { return }
            let content = UNMutableNotificationContent()
            content.title = "Navix đã tạm dừng"
            content.body = "Đã đến \(label). Mở Navix và bấm Tiếp tục để đi tiếp."
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: "com.navix.pause.\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request)
        }
    }
}
