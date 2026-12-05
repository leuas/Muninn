import AppKit
import SwiftUI

/// Edits the pictures that make up a card's screenshot. Each picture shows a region of its wide original capture:
/// drag to move that region, scroll or pinch to zoom it, trim its edges with the sliders. Cards with several
/// pictures (a sentence brushed across frames) are combined stacked or side by side. Apply renders the result with
/// `ScreenshotCompositor`, the same layout as the preview.
@MainActor
final class ScreenshotEditorViewModel: ObservableObject {
    struct Part: Identifiable {
        let id = UUID()
        let originalFilename: String
        let image: CGImage
        let nsImage: NSImage
        let initialCrop: NormalizedCropRect
        let highlights: [NormalizedCropRect]
        var crop: NormalizedCropRect

        /// Width / height of the shown region, in pixels
        var aspect: CGFloat {
            CGFloat(crop.width) * CGFloat(image.width) / max(CGFloat(crop.height) * CGFloat(image.height), 1)
        }
    }

    @Published private(set) var parts: [Part] = []
    @Published var layout: ScreenshotLayout = .stacked
    @Published var selectedIndex = 0
    private(set) var wordID: UUID?

    /// The picture under the pointer; scrolling zooms it.
    var hoveredIndex: Int?
    private var gestureStartCrop: NormalizedCropRect?
    private var scrollMonitor: Any?

    /// Loads a card's pictures. Returns false when it has none that can be read.
    func load(_ word: SavedWord) -> Bool {
        parts = word.pictureParts.compactMap { part in
            guard let nsImage = WordStore.shared.image(named: part.originalFilename),
                  let image = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            return Part(
                originalFilename: part.originalFilename,
                image: image,
                nsImage: nsImage,
                initialCrop: part.cropRect,
                highlights: part.highlights,
                crop: part.cropRect
            )
        }
        layout = word.screenshotLayout ?? .stacked
        selectedIndex = 0
        wordID = word.id
        return !parts.isEmpty
    }

    // MARK: Zoom & pan (keep each picture's shape)

    func zoom(_ index: Int, by factor: Double) {
        guard parts.indices.contains(index) else { return }
        parts[index].crop = parts[index].crop.zoomed(by: factor)
    }

    /// `translation` is how far the pointer moved over a picture shown at `viewSize`; the picture follows it.
    func pan(_ index: Int, translation: CGSize, viewSize: CGSize) {
        guard parts.indices.contains(index), viewSize.width > 0, viewSize.height > 0 else { return }
        let start = gestureStartCrop ?? parts[index].crop
        gestureStartCrop = start
        selectedIndex = index
        parts[index].crop = start.panned(
            dx: -Double(translation.width / viewSize.width) * start.width,
            dy: -Double(translation.height / viewSize.height) * start.height
        )
    }

    func pinch(_ index: Int, magnification: CGFloat) {
        guard parts.indices.contains(index) else { return }
        let start = gestureStartCrop ?? parts[index].crop
        gestureStartCrop = start
        selectedIndex = index
        parts[index].crop = start.zoomed(by: Double(magnification))
    }

    func endGesture() {
        gestureStartCrop = nil
    }

    /// Scroll-wheel zoom for the picture under the pointer, while the editor is open.
    func startScrollZoom() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, let index = self.hoveredIndex else { return event }
            let step = event.hasPreciseScrollingDeltas ? 0.01 : 0.1
            self.zoom(index, by: exp(Double(event.scrollingDeltaY) * step))
            return nil
        }
    }

    func stopScrollZoom() {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
    }

    // MARK: Edge trim (changes the selected picture's shape)

    enum Edge { case top, bottom, left, right }

    /// How far `edge` of the selected picture is trimmed in from the image border (0...1).
    func trim(_ edge: Edge) -> Double {
        guard parts.indices.contains(selectedIndex) else { return 0 }
        let crop = parts[selectedIndex].crop
        switch edge {
        case .top: return crop.top
        case .bottom: return 1 - crop.bottom
        case .left: return crop.left
        case .right: return 1 - crop.right
        }
    }

    func setTrim(_ edge: Edge, to value: Double) {
        guard parts.indices.contains(selectedIndex) else { return }
        var crop = parts[selectedIndex].crop
        let minimum = NormalizedCropRect.minimumSize
        switch edge {
        case .top: crop.top = min(value, crop.bottom - minimum)
        case .bottom: crop.bottom = max(1 - value, crop.top + minimum)
        case .left: crop.left = min(value, crop.right - minimum)
        case .right: crop.right = max(1 - value, crop.left + minimum)
        }
        parts[selectedIndex].crop = crop
    }

    func resetSelected() {
        guard parts.indices.contains(selectedIndex) else { return }
        parts[selectedIndex].crop = parts[selectedIndex].initialCrop
    }

    func showWholeSelected() {
        guard parts.indices.contains(selectedIndex) else { return }
        parts[selectedIndex].crop = .full
    }

    func removePart(_ index: Int) {
        guard parts.count > 1, parts.indices.contains(index) else { return }
        parts.remove(at: index)
        selectedIndex = min(selectedIndex, parts.count - 1)
        hoveredIndex = nil
    }

    // MARK: Output

    /// The pictures to save, and the card image rendered from them.
    func render() -> (parts: [ScreenshotPart], png: Data)? {
        guard let png = ScreenshotCompositor.renderPNG(
            parts.map { ScreenshotCompositor.Piece(image: $0.image, cropRect: $0.crop, highlights: $0.highlights) },
            layout: layout
        ) else { return nil }
        let saved = parts.map {
            ScreenshotPart(originalFilename: $0.originalFilename, cropRect: $0.crop, highlights: $0.highlights)
        }
        return (saved, png)
    }
}

struct ScreenshotEditorSheet: View {
    @ObservedObject var vm: ScreenshotEditorViewModel
    var onApply: ([ScreenshotPart], ScreenshotLayout, Data) -> Void
    var onCancel: () -> Void

    private let previewSize = CGSize(width: 660, height: 340)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(vm.parts.count > 1 ? "Edit Screenshots (\(vm.parts.count) pictures)" : "Edit Screenshot")
                    .font(.title3.bold())
                Spacer()
                if vm.parts.count > 1 {
                    Picker("Layout", selection: $vm.layout) {
                        ForEach(ScreenshotLayout.allCases) { layout in
                            Text(layout.title).tag(layout)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 220)
                }
            }

            Text("Drag a picture to move it, scroll or pinch to zoom it. Trim the selected picture's edges with the sliders (handy for hiding a second subtitle line).")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            preview
                .frame(width: previewSize.width, height: previewSize.height)
                .background(Color.black.opacity(0.85))
                .cornerRadius(8)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    trimSlider("Top", .top)
                    trimSlider("Bottom", .bottom)
                }
                GridRow {
                    trimSlider("Left", .left)
                    trimSlider("Right", .right)
                }
            }

            HStack {
                Button("Whole Picture") { vm.showWholeSelected() }
                Button("Reset") { vm.resetSelected() }
                if vm.parts.count > 1 {
                    Text("Editing picture \(vm.selectedIndex + 1)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Cancel") { onCancel() }
                    .keyboardShortcut(.escape, modifiers: [])
                Button("Apply") {
                    if let output = vm.render() {
                        onApply(output.parts, vm.layout, output.png)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: previewSize.width + 40)
        .onAppear { vm.startScrollZoom() }
        .onDisappear { vm.stopScrollZoom() }
    }

    /// The pictures laid out exactly as `ScreenshotCompositor` will render them, scaled to fit the preview.
    private var preview: some View {
        let aspects = vm.parts.map(\.aspect)
        let unit = ScreenshotCompositor.layoutFrames(aspects: aspects, layout: vm.layout, commonLength: 1)
        let scale = min(
            (previewSize.width - 24) / max(unit.size.width, 0.001),
            (previewSize.height - 24) / max(unit.size.height, 0.001)
        )
        let layout = ScreenshotCompositor.layoutFrames(aspects: aspects, layout: vm.layout, commonLength: scale)

        return ZStack(alignment: .topLeading) {
            ForEach(Array(zip(vm.parts.indices, layout.frames)), id: \.0) { index, frame in
                partView(index: index, size: frame.size)
                    .offset(x: frame.minX, y: frame.minY)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
    }

    private func partView(index: Int, size: CGSize) -> some View {
        let part = vm.parts[index]
        // The whole original, scaled so the cropped region fills `size`, shifted so that region is in view
        let fullWidth = size.width / CGFloat(max(part.crop.width, 0.0001))
        let fullHeight = size.height / CGFloat(max(part.crop.height, 0.0001))
        let isSelected = index == vm.selectedIndex && vm.parts.count > 1

        return ZStack(alignment: .topLeading) {
            Image(nsImage: part.nsImage)
                .resizable()
                .interpolation(.high)
                .frame(width: fullWidth, height: fullHeight)
                .offset(x: -CGFloat(part.crop.left) * fullWidth, y: -CGFloat(part.crop.top) * fullHeight)
            // The marker, placed exactly as ScreenshotCompositor draws it in the saved image
            ForEach(Array(part.highlights.enumerated()), id: \.offset) { _, highlight in
                let rect = ScreenshotCompositor.markerRect(highlight, of: part.crop, in: CGRect(origin: .zero, size: size))
                RoundedRectangle(cornerRadius: min(rect.height * 0.2, 6))
                    .fill(Color(cgColor: ScreenshotCompositor.markerColor))
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX, y: rect.minY)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .overlay(
            Rectangle().stroke(isSelected ? Color.accentColor : Color.white.opacity(0.25), lineWidth: isSelected ? 2 : 1)
        )
        .overlay(alignment: .topTrailing) {
            if vm.parts.count > 1 {
                Button {
                    vm.removePart(index)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white, .black.opacity(0.6))
                }
                .buttonStyle(.plain)
                .padding(4)
                .help("Remove this picture from the card")
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                vm.hoveredIndex = index
            } else if vm.hoveredIndex == index {
                vm.hoveredIndex = nil
            }
        }
        .onTapGesture { vm.selectedIndex = index }
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { vm.pan(index, translation: $0.translation, viewSize: size) }
                .onEnded { _ in vm.endGesture() }
        )
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { vm.pinch(index, magnification: $0) }
                .onEnded { _ in vm.endGesture() }
        )
    }

    private func trimSlider(_ label: String, _ edge: ScreenshotEditorViewModel.Edge) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(width: 44, alignment: .leading)
            Slider(
                value: Binding(get: { vm.trim(edge) }, set: { vm.setTrim(edge, to: $0) }),
                in: 0...(1 - NormalizedCropRect.minimumSize)
            )
        }
    }
}
