import AppKit
import SwiftUI

final class ScreenOCROverlayViewModel: ObservableObject {
    @Published var hoveredWordID: UUID?
    @Published var dragStart: CGPoint?
    @Published var dragCurrent: CGPoint?
    @Published var draggedWordIDs: Set<UUID> = []

    let words: [RecognizedWordBox]
    let backgroundImage: NSImage
    let screenFrame: CGRect

    init(words: [RecognizedWordBox], cgImage: CGImage, screenFrame: CGRect) {
        self.words = words
        self.backgroundImage = NSImage(cgImage: cgImage, size: screenFrame.size)
        self.screenFrame = screenFrame
    }

    var dragRect: CGRect? {
        guard let s = dragStart, let c = dragCurrent else { return nil }
        let x = min(s.x, c.x)
        let y = min(s.y, c.y)
        let w = abs(c.x - s.x)
        let h = abs(c.y - s.y)
        guard w > 8 || h > 8 else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    func localRect(for box: RecognizedWordBox) -> CGRect {
        let localX = box.screenRect.minX - screenFrame.minX
        let localY = screenFrame.maxY - box.screenRect.maxY
        return CGRect(x: localX, y: localY, width: box.screenRect.width, height: box.screenRect.height)
    }

    func updateDragSelection() {
        guard let selRect = dragRect else {
            draggedWordIDs = []
            return
        }
        var ids = Set<UUID>()
        for box in words {
            if localRect(for: box).intersects(selRect) {
                ids.insert(box.id)
            }
        }
        draggedWordIDs = ids
    }

    func selectedBoxesInOrder() -> [RecognizedWordBox] {
        let picked = words.filter { draggedWordIDs.contains($0.id) }
        guard !picked.isEmpty else { return [] }
        let avgH = max(picked.map { $0.screenRect.height }.reduce(0, +) / CGFloat(picked.count), 14.0)
        return picked.sorted { a, b in
            if abs(a.screenRect.midY - b.screenRect.midY) > avgH * 0.55 {
                return a.screenRect.midY > b.screenRect.midY
            }
            return a.screenRect.minX < b.screenRect.minX
        }
    }

    var hudInstruction: String {
        if !draggedWordIDs.isEmpty {
            let preview = selectedBoxesInOrder().map(\.word).joined(separator: " ")
            return "Release to look up: \(preview)"
        }
        if let hoveredID = hoveredWordID,
           let hovered = words.first(where: { $0.id == hoveredID }) {
            return "Click to look up: \(hovered.word)  •  Or drag across multiple words for a phrase"
        }
        return "Click a word or drag across a phrase / sentence (\(words.count) words detected)"
    }
}

struct ScreenOCROverlayView: View {
    @ObservedObject var vm: ScreenOCROverlayViewModel
    var onSelectWords: ([RecognizedWordBox]) -> Void
    var onCancel: () -> Void

    var body: some View {
        ZStack(alignment: .top) {
            Image(nsImage: vm.backgroundImage)
                .resizable()
                .frame(width: vm.screenFrame.width, height: vm.screenFrame.height)

            Color.black.opacity(0.28)

            // Highlighted boxes for every recognized OCR word
            ForEach(vm.words) { box in
                let r = vm.localRect(for: box)
                let w = max(r.width + 6, 16)
                let h = max(r.height + 4, 16)
                let isDragged = vm.draggedWordIDs.contains(box.id)
                let isHovered = (vm.hoveredWordID == box.id) && vm.dragRect == nil

                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isDragged ? Color.accentColor.opacity(0.42) : (isHovered ? Color.accentColor.opacity(0.32) : Color.yellow.opacity(0.16)))
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(isDragged || isHovered ? Color.accentColor : Color.yellow.opacity(0.75), lineWidth: (isDragged || isHovered) ? 2 : 1)
                }
                .frame(width: w, height: h)
                .position(x: r.minX + r.width / 2.0, y: r.minY + r.height / 2.0)
                .allowsHitTesting(false)
            }

            // Rubber-band drag selection rectangle
            if let dragRect = vm.dragRect {
                Rectangle()
                    .fill(Color.accentColor.opacity(0.16))
                    .overlay(
                        Rectangle()
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                    )
                    .frame(width: dragRect.width, height: dragRect.height)
                    .position(x: dragRect.midX, y: dragRect.midY)
                    .allowsHitTesting(false)
            }

            // Full-canvas transparent interaction layer supporting hover, single click, and drag-box phrase selection
            Color.clear
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        if let hit = vm.words.first(where: { vm.localRect(for: $0).insetBy(dx: -4, dy: -4).contains(loc) }) {
                            vm.hoveredWordID = hit.id
                        } else {
                            vm.hoveredWordID = nil
                        }
                    case .ended:
                        vm.hoveredWordID = nil
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            vm.dragStart = value.startLocation
                            vm.dragCurrent = value.location
                            vm.updateDragSelection()
                        }
                        .onEnded { value in
                            let dx = abs(value.location.x - value.startLocation.x)
                            let dy = abs(value.location.y - value.startLocation.y)
                            if dx < 8 && dy < 8 {
                                // Single click: look up word under cursor, or cancel if empty background clicked
                                if let hit = vm.words.first(where: { vm.localRect(for: $0).insetBy(dx: -5, dy: -5).contains(value.location) }) {
                                    onSelectWords([hit])
                                } else {
                                    onCancel()
                                }
                            } else {
                                let selected = vm.selectedBoxesInOrder()
                                if !selected.isEmpty {
                                    onSelectWords(selected)
                                }
                            }
                            vm.dragStart = nil
                            vm.dragCurrent = nil
                            vm.draggedWordIDs = []
                        }
                )

            // Floating top HUD
            HStack(spacing: 12) {
                Image(systemName: "text.viewfinder")
                    .foregroundColor(.accentColor)
                Text(vm.hudInstruction)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Button("Cancel (Esc)") {
                    onCancel()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThickMaterial)
            .cornerRadius(20)
            .shadow(radius: 10)
            .padding(.top, 28)
        }
        .frame(width: vm.screenFrame.width, height: vm.screenFrame.height)
    }
}
