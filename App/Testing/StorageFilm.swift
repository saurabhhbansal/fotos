#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import UIKit

/// The storage film of the website, with example values: Settings › iPhone Storage as iOS 27 shows it (measured in Apple's own
/// picture, support.apple.com/108429), the app's real pages, and the iPhone Storage page again with room on it.
/// The simulator's Settings has no such page, and a real iPhone would show its owner's data.
@MainActor @Observable final class StorageFilm {
    static let shared = StorageFilm()
    nonisolated(unsafe) static var on = false
    static let count = 4_812
    nonisolated static let bytes: Int64 = 149_200_000_000
    struct Part: Identifiable { let id: String; let color: Color; let gb: Double }
    var photos = 178.62
    var parts: [Part] {
        [Part(id: "Applications", color: Color(red: 1, green: 56 / 255, blue: 60 / 255), gb: 31.2), Part(id: "Photos", color: Color(red: 1, green: 141 / 255, blue: 40 / 255), gb: photos),
         Part(id: "Messages", color: Color(red: 1, green: 204 / 255, blue: 0), gb: 6.41),
         Part(id: "iOS", color: Color(red: 174 / 255, green: 174 / 255, blue: 178 / 255), gb: 14.83), Part(id: "System Data", color: Color(red: 199 / 255, green: 199 / 255, blue: 204 / 255), gb: 12.12)]
    }
    var used: Double { parts.reduce(0) { $0 + $1.gb } }

    @ObservationIgnored private var settings: UIWindow?
    private var scene: UIWindowScene? { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first }

    func open() {
        guard let scene, settings == nil else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .normal + 1; w.rootViewController = UIHostingController(rootView: PhoneStorage()); w.isHidden = false
        settings = w
    }

    /// From app to app with the finger along the lower edge
    func change(toApp: Bool) async {
        guard let scene, let settings, let app = scene.windows.first(where: { $0 !== settings && $0.windowLevel == .normal }) else { return }
        let size = settings.bounds.size
        if !toApp { settings.isHidden = false; settings.alpha = 1; try? await Task.sleep(for: .milliseconds(80)) }
        let cover = UIWindow(windowScene: scene)
        cover.windowLevel = .normal + 2; cover.backgroundColor = .black
        guard let one = (toApp ? settings : app).snapshotView(afterScreenUpdates: false) else { settings.isHidden = toApp; return }
        // what comes next is below the page that is seen: its picture is taken while the cover already hides both
        let from = UIView(frame: settings.bounds), to = UIView(frame: settings.bounds)
        for v in [from, to] { v.layer.cornerRadius = 55; v.layer.cornerCurve = .continuous; v.clipsToBounds = true; cover.addSubview(v) }
        from.addSubview(one)
        let side: CGFloat = toApp ? -1 : 1, gap: CGFloat = 26
        to.transform = CGAffineTransform(translationX: side * (size.width + gap), y: 0)
        cover.isHidden = false
        settings.isHidden = toApp
        try? await Task.sleep(for: .milliseconds(60))
        if let two = (toApp ? app : settings).snapshotView(afterScreenUpdates: true) { to.addSubview(two) }
        let dot = UIView(frame: CGRect(x: 0, y: 0, width: 46, height: 46))
        dot.backgroundColor = UIColor(white: 0.55, alpha: 0.42); dot.layer.cornerRadius = 23; dot.layer.borderWidth = 1.5; dot.layer.borderColor = UIColor(white: 1, alpha: 0.75).cgColor
        dot.center = CGPoint(x: size.width * (toApp ? 0.24 : 0.76), y: size.height - 14); dot.alpha = 0; cover.addSubview(dot)
        UIView.animate(withDuration: 0.14) { dot.alpha = 1 }
        try? await Task.sleep(for: .milliseconds(180))
        func place(_ v: UIView, _ x: CGFloat, _ s: CGFloat) { v.transform = CGAffineTransform(translationX: x, y: 0).scaledBy(x: s, y: s) }
        let half = -side * size.width * 0.5
        UIView.animate(withDuration: 0.34, delay: 0, options: .curveEaseIn) {
            place(from, half, 0.93); place(to, half + side * (size.width * 0.93 + gap), 0.93)
            dot.center.x += -side * size.width * 0.5
        }
        try? await Task.sleep(for: .milliseconds(340))
        UIView.animate(withDuration: 0.25) { dot.alpha = 0; dot.center.x += -side * 40 }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            UIView.animate(withDuration: 0.55, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 1.2) {
                place(from, -side * (size.width + gap), 1); to.transform = .identity
            } completion: { _ in c.resume() }
        }
        cover.isHidden = true
    }

    func drop() { withAnimation(.smooth(duration: 1.9)) { photos = 32.5 } }
}

private struct PhoneStorage: View {
    @State private var path = [0]
    var body: some View {
        NavigationStack(path: $path) { Color(.systemGroupedBackground).navigationDestination(for: Int.self) { _ in PhoneStoragePage() } }
    }
}

private struct PhoneStoragePage: View {
    @State private var film = StorageFilm.shared
    private func gb(_ n: Double) -> String { n.formatted(.number.precision(.fractionLength(0...2))) + " GB" }

    var body: some View {
        List {
            Section { summary.listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)) }
            Section {
                row("Photos", "com.apple.mobileslideshow", film.photos, "Today")
                row("Messages", "com.apple.MobileSMS", 6.41, "Today")
                row("Maps", "com.apple.Maps", 3.87, "Yesterday")
                row("Safari", "com.apple.mobilesafari", 1.92, "Today")
                row("Files", "com.apple.DocumentsApp", 1.36, "12/20/26")
                row("Health", "com.apple.Health", 0.74, "Today")
                row("News", "com.apple.news", 0.41, "12/18/26")
                row("Fitness", "com.apple.Fitness", 0.28, "12/23/26")
            }
        }
        .navigationTitle("iPhone Storage").navigationBarTitleDisplayMode(.inline)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("iPhone"); Spacer()
                Text("\(gb(film.used)) of 256 GB used").foregroundStyle(.secondary).monospacedDigit().contentTransition(.numericText(countsDown: true))
            }
            .frame(height: 22).padding(.top, 14)
            GeometryReader { g in
                let w = g.size.width
                HStack(spacing: 0) {
                    ForEach(film.parts) { p in
                        p.color.frame(width: max(0, w * p.gb / 256 - 1)).padding(.trailing, 1)
                    }
                    ZStack {
                        Color(white: 0.988)
                        if film.used < 200 { Text(gb(256 - film.used)).font(.system(size: 15)).foregroundStyle(.black).fixedSize().transition(.opacity) }
                    }
                }
            }
            .frame(height: 21).clipShape(.rect(cornerRadius: 3)).padding(.top, 10)
            HStack(spacing: 11) { ForEach(film.parts.prefix(4)) { legend($0) } }.frame(height: 18).padding(.top, 5.5)
            HStack(spacing: 11) { ForEach(film.parts.suffix(1)) { legend($0) } }.frame(height: 18).padding(.top, 6.5).padding(.bottom, 10)
        }
    }
    private func legend(_ p: StorageFilm.Part) -> some View {
        HStack(spacing: 4) { Circle().fill(p.color).frame(width: 8.5, height: 8.5); Text(p.id).font(.system(size: 13)).fixedSize() }
    }
    private func row(_ name: String, _ bundle: String, _ size: Double, _ last: String) -> some View {
        NavigationLink(value: 1) {
            HStack(spacing: 14) {
                Group { if let i = Self.icon(bundle) { Image(uiImage: i).resizable() } else { Color(.systemGray4).clipShape(.rect(cornerRadius: 7)) } }.frame(width: 29, height: 29)
                VStack(alignment: .leading, spacing: 1) { Text(name); Text("Last Used: \(last)").font(.system(size: 12)).foregroundStyle(.secondary) }
                Spacer()
                Text(size < 1 ? "\(Int(size * 1000)) MB" : gb(size)).foregroundStyle(.secondary).monospacedDigit().contentTransition(.numericText(countsDown: true))
            }
        }
    }
    /// The icon as this system draws it (only in this test build)
    private static func icon(_ bundle: String) -> UIImage? {
        let s = NSSelectorFromString("_applicationIconImageForBundleIdentifier:format:scale:")
        guard let m = class_getClassMethod(UIImage.self, s) else { SiteShots.say("no icon method"); return nil }
        typealias F = @convention(c) (AnyClass, Selector, NSString, Int32, CGFloat) -> UIImage?
        let i = unsafeBitCast(method_getImplementation(m), to: F.self)(UIImage.self, s, bundle as NSString, 0, 3)
        SiteShots.say("icon \(bundle) \(i.map { "\($0.size)" } ?? "none")")
        return i
    }
}

/// Face ID in the Dynamic Island, which a simulator neither draws nor records: the island grows to a square, the face, the turning rings, the tick.
/// Sizes from Apple's own picture of it: 147 × 151 points on a 402 points wide screen, 8 below the top.
@MainActor enum FaceFilm {
    private static var window: UIWindow?
    static func play() async {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .statusBar + 1; w.isUserInteractionEnabled = false; w.backgroundColor = .clear
        let h = UIHostingController(rootView: FaceIsland()); h.view.backgroundColor = .clear
        w.rootViewController = h; w.isHidden = false; window = w
        try? await Task.sleep(for: .milliseconds(2150))                          // the album opens while the island closes
        Task { try? await Task.sleep(for: .milliseconds(900)); w.isHidden = true; if window === w { window = nil } }
    }
}

private struct FaceIsland: View {
    @State private var step = 0            // 1 open, 2 rings, 3 tick, 4 closed
    private let green = Color(red: 0.36, green: 0.87, blue: 0.43)
    var body: some View {
        let open = (1...3).contains(step)
        ZStack {
            RoundedRectangle(cornerRadius: open ? 42 : 18, style: .continuous).fill(.black)
            ZStack {
                Image(systemName: "faceid").font(.system(size: 58, weight: .light)).opacity(step == 1 ? 1 : 0).scaleEffect(step == 1 ? 1 : 0.86)
                rings.opacity(step == 2 ? 1 : 0).scaleEffect(step == 2 ? 1 : 0.8)
                ZStack {
                    Circle().trim(from: 0, to: step >= 3 ? 1 : 0).stroke(style: StrokeStyle(lineWidth: 4, lineCap: .round)).rotationEffect(.degrees(-90))
                    Tick().trim(from: 0, to: step >= 3 ? 1 : 0).stroke(style: StrokeStyle(lineWidth: 4.5, lineCap: .round, lineJoin: .round)).frame(width: 27, height: 20)
                }
                .frame(width: 62, height: 62).opacity(step == 3 ? 1 : 0)
            }
            .foregroundStyle(green)
        }
        .frame(width: open ? 147 : 92, height: open ? 151 : 34)
        .padding(.top, open ? 8 : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).ignoresSafeArea()
        .task {
            withAnimation(.spring(duration: 0.42, bounce: 0.28)) { step = 1 }
            try? await Task.sleep(for: .milliseconds(720)); withAnimation(.easeInOut(duration: 0.22)) { step = 2 }
            try? await Task.sleep(for: .milliseconds(760)); withAnimation(.easeOut(duration: 0.34)) { step = 3 }
            try? await Task.sleep(for: .milliseconds(620)); withAnimation(.spring(duration: 0.4, bounce: 0.12)) { step = 4 }
        }
    }
    /// Many thin circles turning in space, as in Apple's picture
    private var rings: some View {
        TimelineView(.animation) { t in
            let s = t.date.timeIntervalSinceReferenceDate
            ZStack {
                ForEach(0..<14, id: \.self) { i in
                    let k = Double(i)
                    Circle().stroke(lineWidth: i % 7 == 0 ? 2.6 : 0.9).opacity(i % 7 == 0 ? 1 : 0.42).frame(width: 66, height: 66)
                        .rotation3DEffect(.degrees(s * 420 + k * 5 + (i > 6 ? 150 : 0)), axis: (x: i > 6 ? 0.8 : 0.35, y: 1, z: 0), perspective: 0)
                        .rotationEffect(.degrees(k * 3 + (i > 6 ? 62 : 0)))
                }
            }
        }
    }
}
private struct Tick: Shape {
    func path(in r: CGRect) -> Path { Path { p in p.move(to: CGPoint(x: r.minX, y: r.midY + 1)); p.addLine(to: CGPoint(x: r.minX + r.width * 0.37, y: r.maxY)); p.addLine(to: CGPoint(x: r.maxX, y: r.minY)) } }
}
#endif
