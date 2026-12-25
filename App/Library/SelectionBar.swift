import SwiftUI

/// Keep the same glass identity while iOS changes the Select capsule into a Close button.
struct SelectionToggle: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glass
    var localSelection: Binding<Bool>? = nil

    private var selecting: Bool { localSelection?.wrappedValue ?? app.selecting }
    private func toggle() {
        if !selecting { Haptics.selection() }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.32)) {
            if let localSelection { localSelection.wrappedValue.toggle() }
            else if app.selecting { app.endSelection() }
            else { app.selecting = true }
        }
    }

    // The glass is drawn on the label itself (like the filter capsule next to it), not by `.buttonStyle(.glass)`:
    // inside a GlassEffectContainer with a glass ID that style could lose its glass and show plain text.
    var body: some View {
        GlassEffectContainer {
            if selecting {
                Button(role: .close, action: toggle) {
                    Image(systemName: "xmark")
                        .font(BarSize.topSymbol)
                        .frame(width: BarSize.top, height: BarSize.top)
                        .contentShape(.circle)
                }
                .accessibilityLabel(String(localized: "Abbrechen"))
                .accessibilityIdentifier("library.cancel")
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID("selection", in: glass)
                .glassEffectTransition(.matchedGeometry)
            } else {
                Button(action: toggle) {
                    Text(String(localized: "Auswählen"))
                        .font(.system(size: 17, weight: .medium))
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 16)
                        .frame(height: BarSize.top)
                        .contentShape(.capsule)
                }
                .accessibilityIdentifier("library.select")
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("selection", in: glass)
                .glassEffectTransition(.matchedGeometry)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }
}

/// Untere Leiste im Auswahlmodus: Teilen · „N Fotos ausgewählt“ · Löschen (wie Fotos in iOS 26).
/// Weitere Aktionen stecken im „…“-Menü oben (`SelectionMenuButton`).
struct SelectionBar: View {
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @State private var confirmDelete = false

    private var ids: [String] { Array(app.selected) }
    /// Beside a sidebar the three stand close together in the middle, as high as Years · Months · All Photos (as in Photos)
    private var inside: CGFloat { app.sidebar ? BarSize.inTop : BarSize.inBottom }

    var body: some View {
        HStack(spacing: app.sidebar ? 4 : 12) {
            ShareButton(ids: ids, options: { app.sheet = .shareOptions(ids) }) {
                Image(systemName: "square.and.arrow.up").frame(width: inside, height: inside).contentShape(.rect)
            }
            .accessibilityLabel("Share").accessibilityIdentifier("select.share")
            .disabled(ids.isEmpty)
            Group {
                if app.selected.isEmpty {
                    Text(SelectionText.make(app.selected, timeline))
                        .padding(.horizontal, 14).frame(minHeight: app.sidebar ? BarSize.top : BarSize.bottom)
                        .glassEffect(.regular, in: .capsule)
                } else {
                    Button {
                        let selected = app.selected.compactMap { PhotoIndex.shared.anyItem($0)?.asset }
                            .filter { !$0.isHidden || app.privateUnlocked }
                            .sorted { $0.date < $1.date }
                        app.sheet = .selected(selected)
                    } label: {
                        Text(String(localized: "Show Selected (\(app.selected.count))")).frame(minHeight: inside)
                    }
                    .buttonBorderShape(.capsule)
                }
            }
            .font(.system(size: 15, weight: .semibold))
            .lineLimit(1).minimumScaleFactor(0.7)
            .frame(minWidth: app.sidebar ? 152 : nil, maxWidth: app.sidebar ? nil : .infinity)
            .accessibilityIdentifier("library.selectionCount")
            Button { confirmDelete = true } label: {
                Image(systemName: "trash").frame(width: inside, height: inside).contentShape(.rect)
            }
            .disabled(ids.isEmpty)
            .confirmationDialog("", isPresented: $confirmDelete) {
                Button(SelectionText.deleteTitle(app.selected, timeline), role: .destructive) {
                    AssetActions.delete(ids, app: app, timeline: timeline)
                    withAnimation(.snappy) { app.endSelection() }
                }
            } message: { Text(SelectionText.deleteMessage(ids)) }
        }
        .font(BarSize.symbol)
        .foregroundStyle(.primary)
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
    }
}

/// Where the bar of a selection stands in its page
struct SelectionPlace: ViewModifier {
    @Environment(AppModel.self) private var app
    func body(content: Content) -> some View {
        content.frame(maxWidth: 600)
            .padding(.horizontal, BarSize.side - BarSize.slack)
            .padding(.bottom, app.sidebar ? max(0, 20 - AppWindow.safeBottom) : BarSize.below)
    }
}

enum SelectionText {
    /// „Objekte auswählen“, „1 Foto ausgewählt“, „2 Videos ausgewählt“, „3 Objekte ausgewählt“
    @MainActor static func make(_ sel: Set<String>, _ t: TimelineStore) -> String {
        make(t.assets(sel), count: sel.count)
    }
    static func make(_ list: [Asset], count n: Int) -> String {
        if n == 0 { return String(localized: "Objekte auswählen") }
        if !list.isEmpty && list.allSatisfy(\.isImage) { return n == 1 ? String(localized: "1 Foto ausgewählt") : String(localized: "\(n) Fotos ausgewählt") }
        if !list.isEmpty && list.allSatisfy(\.isVideo) { return n == 1 ? String(localized: "1 Video ausgewählt") : String(localized: "\(n) Videos ausgewählt") }
        return n == 1 ? String(localized: "1 Objekt ausgewählt") : String(localized: "\(n) Objekte ausgewählt")
    }
    @MainActor static func deleteMessage(_ ids: [String]) -> String {
        let items = ids.compactMap { PhotoIndex.shared.item($0) }
        let local = items.contains { $0.isLocal }
        let remote = items.contains {
            guard let id = $0.localID else { return true }
            return Ledger.shared.record(local: id) != nil
        }
        if !local { return String(localized: "Move to Drime Trash?") }
        if !remote { return String(localized: "Move to Recently Deleted in Apple Photos?") }
        return String(localized: "iPhone copies move to Recently Deleted. Backups move to Drime Trash.")
    }

    /// „1 Foto löschen“, „3 Videos löschen“ …
    @MainActor static func deleteTitle(_ sel: Set<String>, _ t: TimelineStore) -> String {
        let list = t.assets(sel), n = sel.count
        if !list.isEmpty && list.allSatisfy(\.isImage) { return n == 1 ? String(localized: "Delete Photo") : String(localized: "\(n) Fotos löschen") }
        if !list.isEmpty && list.allSatisfy(\.isVideo) { return n == 1 ? String(localized: "Delete Video") : String(localized: "\(n) Videos löschen") }
        return n == 1 ? String(localized: "1 Objekt löschen") : String(localized: "\(n) Objekte löschen")
    }
}

/// „…“ oben rechts im Auswahlmodus.
struct SelectionMenuButton: View {
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    var body: some View {
        let assets = timeline.assets(app.selected)
        Menu {
            AssetMenu(assets: assets, style: .selection, present: { app.sheet = $0 }) {
                withAnimation(.snappy) { app.endSelection() }
            }
        } label: {
            Image(systemName: "ellipsis").font(BarSize.topSymbol)
                .foregroundStyle(.primary).frame(width: BarSize.top, height: BarSize.top).contentShape(.rect)
        }
        .tint(.primary)
        .disabled(assets.isEmpty)
    }
}
