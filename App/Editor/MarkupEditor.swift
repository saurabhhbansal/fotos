import SwiftUI
import PencilKit

/// Markieren wie in Fotos: mit Stift, Marker, Radierer, Lineal und Farben auf das Foto zeichnen (PencilKit).
/// Die Zeichnung wird in den Bearbeitungsstand übernommen und beim Sichern ins Bild gerechnet.
struct MarkupEditor: View {
    /// The edited photo without its drawing
    let image: UIImage
    let drawing: Data?
    let canvas: CGSize?
    let session: EditSession
    /// nil = nothing changes
    let done: ((data: Data?, size: CGSize)?) -> Void
    @State private var model = MarkupModel()
    @State private var confirmDiscard = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                button("xmark", String(localized: "Abbrechen")) { if model.changed { confirmDiscard = true } else { done(nil) } }
                    .confirmationDialog(String(localized: "Möchtest du deine Änderungen wirklich verwerfen?"), isPresented: $confirmDiscard, titleVisibility: .visible) {
                        Button(String(localized: "Änderungen verwerfen"), role: .destructive) { done(nil) }
                    }
                HStack(spacing: 12) {
                    step("arrow.uturn.backward", String(localized: "Widerrufen")) { model.canvas.undoManager?.undo() }
                    step("arrow.uturn.forward", "Redo") { model.canvas.undoManager?.redo() }
                }
                .glassEffect(.regular.interactive(), in: .capsule)
                Text("Markup").font(.system(size: 17, weight: .semibold)).lineLimit(1).fixedSize()
                Spacer(minLength: 0)
                Button {
                    let d = model.canvas.drawing
                    done((d.strokes.isEmpty ? nil : d.dataRepresentation(), model.size))
                } label: {
                    Image(systemName: "checkmark").font(BarSize.topSymbol).foregroundStyle(.white).frame(width: BarSize.inTop, height: BarSize.inTop)
                }
                .buttonStyle(.glassProminent).buttonBorderShape(.circle).tint(.blue)
                .accessibilityLabel(String(localized: "Fertig")).accessibilityIdentifier("markup.done")
            }
            .frame(height: 44).padding(.horizontal, 16 - BarSize.slack).padding(.bottom, 9)
            GeometryReader { g in
                let fit = fitted(image.size, in: g.size)
                ZStack {
                    Image(uiImage: image).resizable().frame(width: fit.width, height: fit.height)
                    CanvasView(model: model).frame(width: fit.width, height: fit.height)
                }
                .frame(width: g.size.width, height: g.size.height)
                .onAppear { model.load(drawing, from: canvas, to: fit) }
                .onChange(of: fit) { _, new in
                    if model.size == .zero { model.load(drawing, from: canvas, to: new) }
                    else { model.resize(to: new) }
                }      // iPhone turned
            }
            .padding(.bottom, 90)       // Platz für die Werkzeugleiste
        }
        .foregroundStyle(.white)
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .onAppear { session.unfinished = { [weak model] in model?.changed ?? false } }
        .onDisappear { session.unfinished = { false }; model.close() }
    }

    private func button(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(BarSize.topSymbol).frame(width: BarSize.inTop, height: BarSize.inTop) }
            .foregroundStyle(.white).buttonStyle(.glass).buttonBorderShape(.circle).accessibilityLabel(label)
    }

    private func step(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(BarSize.topSymbol).frame(width: 48, height: BarSize.top).contentShape(.rect) }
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
        guard size == .zero, new.width > 0, new.height > 0 else { return }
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
