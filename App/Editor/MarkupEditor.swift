import SwiftUI
import PencilKit

/// Markieren wie in Fotos: mit Stift, Marker, Radierer, Lineal und Farben auf das Foto zeichnen (PencilKit).
/// Die Zeichnung wird in den Bearbeitungsstand übernommen und beim Sichern ins Bild gerechnet.
struct MarkupEditor: View {
    /// The edited photo without its drawing
    let image: UIImage
    let drawing: Data?
    let canvas: CGSize?
    /// nil = nothing changes
    let done: ((data: Data?, size: CGSize)?) -> Void
    @State private var model = MarkupModel()
    @State private var confirmDiscard = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                button("xmark", String(localized: "Abbrechen")) { if model.changed { confirmDiscard = true } else { done(nil) } }
                    .confirmationDialog(String(localized: "Möchtest du deine Änderungen wirklich verwerfen?"), isPresented: $confirmDiscard, titleVisibility: .visible) {
                        Button(String(localized: "Änderungen verwerfen"), role: .destructive) { done(nil) }
                    }
                HStack(spacing: 8) {
                    step("arrow.uturn.backward", String(localized: "Widerrufen")) { model.canvas.undoManager?.undo() }
                    step("arrow.uturn.forward", "Redo") { model.canvas.undoManager?.redo() }
                }
                .glassEffect(.regular.interactive(), in: .capsule)
                Text("Markup").font(.system(size: 17, weight: .semibold)).lineLimit(1).fixedSize().padding(.leading, 4)
                Spacer(minLength: 0)
                Button {
                    let d = model.canvas.drawing
                    done((d.strokes.isEmpty ? nil : d.dataRepresentation(), model.size))
                } label: {
                    Image(systemName: "checkmark").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white).frame(width: 32, height: 32)
                }
                .buttonStyle(.glassProminent).buttonBorderShape(.circle).tint(.blue)
                .accessibilityLabel(String(localized: "Fertig")).accessibilityIdentifier("markup.done")
            }
            .frame(height: 44).padding(.horizontal, 16).padding(.bottom, 9)
            GeometryReader { g in
                let fit = fitted(image.size, in: g.size)
                ZStack {
                    Image(uiImage: image).resizable().frame(width: fit.width, height: fit.height)
                    CanvasView(model: model).frame(width: fit.width, height: fit.height)
                }
                .frame(width: g.size.width, height: g.size.height)
                .onAppear { model.load(drawing, from: canvas, to: fit) }
                .onChange(of: fit) { _, new in model.resize(to: new) }      // iPhone turned
            }
            .padding(.bottom, 90)       // Platz für die Werkzeugleiste
        }
        .foregroundStyle(.white)
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .onDisappear { model.close() }
    }

    private func button(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(width: 32, height: 32) }
            .foregroundStyle(.white).buttonStyle(.glass).buttonBorderShape(.circle).accessibilityLabel(label)
    }

    private func step(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 19, weight: .medium)).frame(width: 44, height: 44).contentShape(.rect) }
            .buttonStyle(.plain).accessibilityLabel(label)
    }

    private func fitted(_ img: CGSize, in box: CGSize) -> CGSize {
        let s = max(0, min(box.width / max(1, img.width), box.height / max(1, img.height)))
        return CGSize(width: img.width * s, height: img.height * s)
    }
}

@MainActor
final class MarkupModel {
    let canvas = PKCanvasView()
    let picker = PKToolPicker()
    private let alive = Alive("MarkupModel")
    private(set) var size: CGSize = .zero
    private var start = PKDrawing()
    var changed: Bool { canvas.drawing != start }

    /// Frühere Zeichnung auf die aktuelle Größe umrechnen (Zeichenfläche kann anders groß sein).
    func load(_ data: Data?, from old: CGSize?, to new: CGSize) {
        guard size == .zero else { return }
        size = new
        guard let data, var d = try? PKDrawing(data: data) else { return }
        if let old, old.width > 0, old.height > 0 { d.transform(using: CGAffineTransform(scaleX: new.width / old.width, y: new.height / old.height)) }
        canvas.drawing = d; start = d
    }
    func resize(to new: CGSize) {
        guard size.width > 0, size.height > 0, new.width > 0, new != size else { return }
        let k = CGAffineTransform(scaleX: new.width / size.width, y: new.height / size.height)
        size = new
        start.transform(using: k)
        canvas.drawing = canvas.drawing.transformed(using: k)
    }
    func close() {
        picker.setVisible(false, forFirstResponder: canvas)
        picker.removeObserver(canvas)
        canvas.resignFirstResponder()
    }
}

private struct CanvasView: UIViewRepresentable {
    let model: MarkupModel
    func makeUIView(context: Context) -> PKCanvasView {
        let c = model.canvas
        c.backgroundColor = .clear; c.isOpaque = false
        // The photo is no dark-mode page: otherwise PencilKit shows black ink white and white ink black
        c.overrideUserInterfaceStyle = .light
        model.picker.colorUserInterfaceStyle = .light
        model.picker.overrideUserInterfaceStyle = .dark
        c.drawingPolicy = .anyInput          // auch mit dem Finger
        c.tool = PKInkingTool(.pen, color: .systemRed, width: 6)
        model.picker.setVisible(true, forFirstResponder: c)
        model.picker.addObserver(c)
        DispatchQueue.main.async { c.becomeFirstResponder() }
        return c
    }
    func updateUIView(_ uiView: PKCanvasView, context: Context) {}
}
