//
//  SegmentSpeedSheet.swift
//  Navix+
//

import SwiftUI

struct SegmentSpeedSheet: View {
    @ObservedObject var routeEngine: RouteSimulationEngine
    @Environment(\.dismiss) private var dismiss

    @State private var snapshotSegments: [RouteSegment] = []
    @State private var selectedSegmentIDs: Set<UUID> = []
    @State private var targetSpeed: Double = 30.0
    @State private var targetVariance: Double = 5.0
    @State private var targetPauseAtEnd: Bool = false

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                HStack {
                    Button(selectedSegmentIDs.count == snapshotSegments.count && !snapshotSegments.isEmpty ? "Bỏ chọn" : "Chọn tất cả") {
                        if selectedSegmentIDs.count == snapshotSegments.count {
                            selectedSegmentIDs.removeAll()
                        } else {
                            selectedSegmentIDs = Set(snapshotSegments.map { $0.id })
                        }
                    }
                    .font(.subheadline.weight(.medium))

                    Spacer()

                    Text("Tổng cộng: \(snapshotSegments.count) đoạn")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
                .background(Color(UIColor.systemGroupedBackground))

                List {
                    ForEach(snapshotSegments) { seg in
                        segmentRow(seg)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                toggleSelection(for: seg)
                            }
                    }
                }
                .listStyle(.plain)

                editorFooter
            }
            .navigationTitle("Chi tiết từng đoạn")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                reloadSnapshot()
                targetSpeed = routeEngine.globalBaseSpeedKmh
                targetVariance = routeEngine.globalSpeedVarianceKmh
            }
            .onChange(of: routeEngine.routeRevision) { _ in
                reloadSnapshot()
            }
        }
        .navigationViewStyle(.stack)
    }

    private func reloadSnapshot() {
        snapshotSegments = routeEngine.displaySegments
        let validIDs = Set(snapshotSegments.map { $0.id })
        selectedSegmentIDs = selectedSegmentIDs.intersection(validIDs)
    }

    private func toggleSelection(for seg: RouteSegment) {
        if selectedSegmentIDs.contains(seg.id) {
            selectedSegmentIDs.remove(seg.id)
        } else {
            selectedSegmentIDs.insert(seg.id)
            if selectedSegmentIDs.count == 1 {
                targetSpeed = seg.customSpeedKmh ?? routeEngine.globalBaseSpeedKmh
                targetVariance = seg.customVarianceKmh ?? routeEngine.globalSpeedVarianceKmh
                targetPauseAtEnd = seg.pauseAtEnd
            }
        }
    }

    @ViewBuilder
    private func segmentRow(_ seg: RouteSegment) -> some View {
        let isSelected = selectedSegmentIDs.contains(seg.id)
        let speed = seg.customSpeedKmh ?? routeEngine.globalBaseSpeedKmh
        let variance = seg.customVarianceKmh ?? routeEngine.globalSpeedVarianceKmh
        let isCustomSpeed = seg.customSpeedKmh != nil

        HStack(spacing: 12) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundColor(isSelected ? .blue : .gray)
                .font(.title3)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(seg.title)
                        .font(.headline)

                    if seg.kind == .leadIn {
                        Text("Dẫn đầu")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.18))
                            .foregroundColor(.orange)
                            .cornerRadius(4)
                    } else if seg.kind == .loopReturn {
                        Text("Xoay vòng")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.teal.opacity(0.18))
                            .foregroundColor(.teal)
                            .cornerRadius(4)
                    }

                    Spacer()

                    Text(formatDistanceMeters(seg.distanceMeters))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }

                HStack(spacing: 6) {
                    Text("\(Int(speed)) ± \(Int(variance)) km/h")
                        .font(.caption.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(isCustomSpeed ? Color.blue.opacity(0.15) : Color.gray.opacity(0.15))
                        .foregroundColor(isCustomSpeed ? .blue : .secondary)
                        .cornerRadius(4)

                    if isCustomSpeed {
                        Text("Riêng")
                            .font(.caption2.bold())
                            .foregroundColor(.blue)
                    }

                    if seg.pauseAtEnd {
                        Text("Dừng cuối đoạn")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.15))
                            .foregroundColor(.purple)
                            .cornerRadius(4)
                    }

                    if seg.isSharpTurn {
                        Text("Cua 40m")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.15))
                            .foregroundColor(.orange)
                            .cornerRadius(4)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var editorFooter: some View {
        VStack(spacing: 10) {
            Text(selectedSegmentIDs.isEmpty ? "Chọn một hoặc nhiều đoạn ở trên để chỉnh" : "Đang chọn \(selectedSegmentIDs.count) đoạn")
                .font(.subheadline.bold())
                .foregroundColor(selectedSegmentIDs.isEmpty ? .secondary : .primary)

            HStack {
                Text("Tốc độ:")
                    .font(.caption.bold())
                Button("-5") { targetSpeed = max(10, targetSpeed - 5) }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(.systemGray5))
                    .cornerRadius(4)

                Slider(value: $targetSpeed, in: 10...120, step: 1)

                Button("+5") { targetSpeed = min(120, targetSpeed + 5) }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(.systemGray5))
                    .cornerRadius(4)

                Text("\(Int(targetSpeed)) km/h")
                    .font(.caption.bold())
                    .frame(width: 56, alignment: .trailing)
            }

            HStack {
                Text("Độ lệch:")
                    .font(.caption.bold())
                Button("-1") { targetVariance = max(0, targetVariance - 1) }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(.systemGray5))
                    .cornerRadius(4)

                Slider(value: $targetVariance, in: 0...15, step: 1)

                Button("+1") { targetVariance = min(15, targetVariance + 1) }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(.systemGray5))
                    .cornerRadius(4)

                Text("±\(Int(targetVariance)) km/h")
                    .font(.caption.bold())
                    .frame(width: 56, alignment: .trailing)
            }

            VStack(alignment: .leading, spacing: 3) {
                Toggle(isOn: $targetPauseAtEnd) {
                    HStack(spacing: 6) {
                        Image(systemName: "pause.circle.fill")
                            .foregroundColor(.purple)
                        Text("Tạm dừng ở cuối đoạn đã chọn")
                            .font(.subheadline.weight(.medium))
                    }
                }
                .disabled(selectedSegmentIDs.isEmpty)

                if routeEngine.waypointPauseMode == .pauseAtEachPoint {
                    Text("Chế độ chính đang là \"Dừng điểm\" (tự dừng mọi điểm). Tùy chọn này hoạt động khi chuyển về \"Liên tục\".")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }

            HStack(spacing: 12) {
                Button("Khôi phục mặc định") {
                    routeEngine.applySegmentSettings(
                        segmentIDs: selectedSegmentIDs,
                        speedKmh: nil,
                        varianceKmh: nil,
                        pauseAtEnd: false
                    )
                    reloadSnapshot()
                    selectedSegmentIDs.removeAll()
                    dismiss()
                }
                .font(.subheadline)
                .padding(.vertical, 8)
                .padding(.horizontal, 12)
                .background(Color(.systemGray5))
                .foregroundColor(.primary)
                .cornerRadius(8)
                .disabled(selectedSegmentIDs.isEmpty)

                Spacer()

                Button("Áp dụng") {
                    routeEngine.applySegmentSettings(
                        segmentIDs: selectedSegmentIDs,
                        speedKmh: targetSpeed,
                        varianceKmh: targetVariance,
                        pauseAtEnd: targetPauseAtEnd
                    )
                    reloadSnapshot()
                    selectedSegmentIDs.removeAll()
                    dismiss()
                }
                .font(.subheadline.bold())
                .padding(.vertical, 8)
                .padding(.horizontal, 18)
                .background(selectedSegmentIDs.isEmpty ? Color.gray : Color.blue)
                .foregroundColor(.white)
                .cornerRadius(8)
                .disabled(selectedSegmentIDs.isEmpty)
            }
        }
        .padding()
        .background(Color(UIColor.secondarySystemGroupedBackground))
    }
}
