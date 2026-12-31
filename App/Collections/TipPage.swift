#if APPSTORE
import StoreKit
import SwiftUI

/// Tips to the developer, only in the App Store build. They unlock nothing, so nothing is written down about them: a purchase is
/// thanked for, finished and forgotten.
@MainActor @Observable
final class TipJar {
    static let shared = TipJar()
    /// Consumables in App Store Connect (docs/app-store/tips.md) and in UITests/Tips.storekit. An ID can never be used again, so don't rename them.
    static let ids = ["dev.saurabhbansal.fotos.tip.small", "dev.saurabhbansal.fotos.tip.medium", "dev.saurabhbansal.fotos.tip.large", "dev.saurabhbansal.fotos.tip.huge"]

    enum Message: Equatable { case thanks, waiting, failed(String) }

    /// Cheapest first. Empty: the App Store has none for this person now, and the app shows no way to them.
    private(set) var products: [Product] = []
    private(set) var buying: String?
    var message: Message?
    @ObservationIgnored private var updates: Task<Void, Never>?

    /// From the start of the app on: a purchase a parent allows later, or one the app was closed over, arrives here.
    func listen() {
        guard updates == nil else { return }
        updates = Task {
            for await result in StoreKit.Transaction.updates {
                await finish(result)
                if result.unsafePayloadValue.revocationDate == nil { message = .thanks }      // else: money given back
            }
        }
    }

    func load() async {
        guard products.isEmpty, AppStore.canMakePayments else { return }
        products = ((try? await Product.products(for: Self.ids)) ?? []).sorted { $0.price < $1.price }
    }

    func buy(_ p: Product, with purchase: PurchaseAction) async {
        guard buying == nil else { return }
        buying = p.id; message = nil
        defer { buying = nil }
        do {
            switch try await purchase(p) {
            case .success(let result): await finish(result); Haptics.success(); message = .thanks
            case .pending: message = .waiting
            case .userCancelled: break
            @unknown default: break
            }
        } catch { message = .failed(error.localizedDescription) }
    }

    /// Nothing hangs on a tip, so there is nothing to check first. One that isn't finished would come back at every start.
    private func finish(_ result: VerificationResult<StoreKit.Transaction>) async {
        await result.unsafePayloadValue.finish()
    }
}

struct TipPage: View {
    @State private var jar = TipJar.shared
    @Environment(\.purchase) private var purchase

    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    Image(systemName: "heart.fill").font(.system(size: 44)).foregroundStyle(.pink).accessibilityHidden(true)
                    Text("Fotos is free and stays free. If you like it, you can leave the developer a tip.")
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            .listRowBackground(Color.clear)
            Section {
                ForEach(jar.products) { p in
                    Button { Task { await jar.buy(p, with: purchase) } } label: {
                        LabeledContent {
                            if jar.buying == p.id { LoadingIndicator() } else { Text(verbatim: p.displayPrice).foregroundStyle(.tint) }
                        } label: { Text(verbatim: p.displayName).foregroundStyle(Color.primary) }
                    }
                    .disabled(jar.buying != nil)
                    .accessibilityIdentifier(p.id)
                }
            } footer: {
                Text("A tip goes to Saurabh Bansal, who makes Fotos. It unlocks nothing: every feature is there without one, and the app is the same afterwards. It is a single payment, not a subscription and not a donation to a charity. There is nothing to restore on another device.")
            }
            if let m = jar.message {
                Section {
                    switch m {
                    case .thanks: Label("Thank you for your support!", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .waiting: Label("Your tip waits to be allowed. Nothing else is needed from you here.", systemImage: "clock")
                    case .failed(let why): Label { Text(verbatim: why) } icon: { Image(systemName: "exclamationmark.triangle") }
                    }
                }
                .accessibilityIdentifier("tip.message")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Support").navigationBarTitleDisplayMode(.inline)
        .task { await jar.load() }
        .onDisappear { jar.message = nil }
    }
}
#endif
