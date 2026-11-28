import AppKit
import SwiftUI

final class ScreenOCROverlayViewModel: ObservableObject {
    @Published var hoveredWordID: UUID?
    let words: [RecognizedWordBox]
    let backgroundImage: NSImage
    let screenFrame: CGRect

    init(words: [RecognizedWordBox], cgImage: CGImage, screenFrame: CGRect) {
        self.words = words
        self.backgroundImage = NSImage(cgImage: cgImage, size: screenFrame.size)
        self.screenFrame = screenFrame
    }
}

struct ScreenOCROverlayView: View {
    @ObservedObject var vm: ScreenOCROverlayViewModel
    var onSelectWord: (RecognizedWordBox) -> Void
    var onCancel: () -> Void

    var body: some View {
        ZStack(alignment: .top) {
            // Frozen screenshot background
            Image(nsImage: vm.backgroundImage)
                .resizable()
                .frame(width: vm.screenFrame.width, height: vm.screenFrame.height)

            // Subtle dark scrim so detected word boxes stand out clearly
            Color.black.opacity(0.28)
                .contentShape(Rectangle())
                .onTapGesture {
                    onCancel()
                }

            // Clickable word boxes mapped from AppKit bottom-left coordinates to SwiftUI top-left coordinates
            ForEach(vm.words) { box in
                let localX = box.screenRect.minX - vm.screenFrame.minX
                let localY = vm.screenFrame.maxY - box.screenRect.maxY
                let w = max(box.screenRect.width + 6, 16)
                let h = max(box.screenRect.height + 4, 16)
                let isHovered = (vm.hoveredWordID == box.id)

                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isHovered ? Color.accentColor.opacity(0.35) : Color.yellow.opacity(0.16))
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(isHovered ? Color.accentColor : Color.yellow.opacity(0.75), lineWidth: isHovered ? 2 : 1)
                }
                .frame(width: w, height: h)
                .position(x: localX + box.screenRect.width / 2.0, y: localY + box.screenRect.height / 2.0)
                .onHover { hovering in
                    if hovering {
                        vm.hoveredWordID = box.id
                        NSCursor.pointingHand.push()
                    } else {
                        if vm.hoveredWordID == box.id { vm.hoveredWordID = nil }
                        NSCursor.pop()
                    }
                }
                .onTapGesture {
                    onSelectWord(box)
                }
            }

            // Floating top instruction HUD
            HStack(spacing: 12) {
                Image(systemName: "text.viewfinder")
                    .foregroundColor(.accentColor)
                if let hoveredID = vm.hoveredWordID,
                   let hovered = vm.words.first(where: { $0.id == hoveredID }) {
                    Text("Click to look up: \(hovered.word)")
                        .font(.system(size: 13, weight: .semibold))
                } else {
                    Text("Click any highlighted word to look up (\(vm.words.count) words detected)")
                        .font(.system(size: 13, weight: .medium))
                }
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
