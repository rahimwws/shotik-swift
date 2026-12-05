// StoreKit 2 purchases without wrapping the app's code: Transaction.updates (Ask to Buy, other devices) and a scan of
// Transaction.all newer than a persisted watermark when the app becomes active (the App Store sheet makes the app resign
// and regain active, so a purchase made with product.purchase() anywhere is picked up seconds later). Auto-renewable
// subscriptions go through the core's store-truth watermark (Analytics.entitled): a renewal or re-subscribe is a done with
// renew: 1 (revenue, never a new purchase), the first paid period after a trial adds conv: 1, and every done carries the
// store's purchase time as at. The app's own purchase call sends its done itself and only moves the watermark. Other
// products send one done per transaction. Price and currency come from the transaction, else from the Product (cached by
// id, loaded off main).

#if canImport(StoreKit)
import Foundation
import ShotikCore
import StoreKit

@available(iOS 15.0, macOS 12.0, *)
actor StoreKitWatcher {
    static let shared = StoreKitWatcher()
    private var updates: Task<Void, Never>?
    private var products: [String: Product] = [:]
    private var watermark: Int?
    private var seen: [String] = []
    private var scanning = false

    struct Info: Sendable {
        var price: Double?
        var currency: String?
        var trial: Bool
    }

    nonisolated func start() {
        Task { await self.listen() }
    }

    nonisolated func scanSoon() {
        Task {
            await self.scan()
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await self.scan()
        }
    }

    private func listen() {
        guard updates == nil else { return }
        loadState()
        updates = Task.detached(priority: .utility) {
            for await result in Transaction.updates {
                if case .verified(let t) = result { await StoreKitWatcher.shared.record(t, fallback: nil) }
            }
        }
    }

    private func loadState() {
        guard watermark == nil else { return }
        let raw = Shotik.sync { Shotik.storage.get(StorageKey.storeKit) }
        if let j = raw.flatMap(JSON.parse), let w = j["w"]?.int {
            watermark = w
            seen = (j["ids"]?.array ?? []).compactMap(\.string)
        } else {
            watermark = Int(Date().timeIntervalSince1970 * 1000)
            saveState()
        }
    }

    private func saveState() {
        let j: JSON = ["w": .int(watermark ?? 0), "ids": .array(seen.suffix(50).map(JSON.string))]
        let s = j.serialized()
        Shotik.queue.async { Shotik.storage.set(StorageKey.storeKit, s) }
    }

    func scan() async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        loadState()
        let mark = watermark ?? 0
        var found: [Transaction] = []
        for await result in Transaction.all {
            if case .verified(let t) = result, Int(t.purchaseDate.timeIntervalSince1970 * 1000) > mark { found.append(t) }
        }
        for t in found.sorted(by: { $0.purchaseDate < $1.purchaseDate }) { await record(t, fallback: nil) }
        await trialRenewals()
    }

    // Trials whose auto-renew was turned off: each current free-trial entitlement's renewal info (willAutoRenew false).
    private func trialRenewals() async {
        for await result in Transaction.currentEntitlements {
            guard case .verified(let t) = result, t.productType == .autoRenewable, StoreKitWatcher.transactionInfo(t).trial,
                  let statuses = try? await product(t.productID)?.subscription?.status else { continue }
            for s in statuses {
                guard case .verified(let st) = s.transaction, st.originalID == t.originalID, case .verified(let r) = s.renewalInfo else { continue }
                let at = Int(t.purchaseDate.timeIntervalSince1970 * 1000)
                let id = t.productID
                let renews = r.willAutoRenew
                AnalyticsHub.shared.run { a in a.trialRenewal(product: id, at: at, willRenew: renews) }
            }
        }
    }

    func record(_ t: Transaction, fallback: Info?) async {
        loadState()
        let id = String(t.id)
        guard t.revocationDate == nil, !seen.contains(id) else { return }
        seen.append(id)
        if seen.count > 50 { seen.removeFirst(seen.count - 50) }
        watermark = max(watermark ?? 0, Int(t.purchaseDate.timeIntervalSince1970 * 1000))
        saveState()
        var info = StoreKitWatcher.transactionInfo(t)
        if info.price == nil || info.currency == nil {
            let p = await product(t.productID)
            let fromProduct = p.map { Info(price: NSDecimalNumber(decimal: $0.price).doubleValue, currency: $0.priceFormatStyle.currencyCode, trial: false) }
            info.price = info.price ?? fallback?.price ?? fromProduct?.price
            info.currency = info.currency ?? fallback?.currency ?? fromProduct?.currency
        }
        let e = Entitled(product: t.productID, at: Int(t.purchaseDate.timeIntervalSince1970 * 1000), first: Int(t.originalPurchaseDate.timeIntervalSince1970 * 1000),
                         trial: info.trial, price: info.price, currency: info.currency)
        let own = fallback != nil
        let auto = t.productType == .autoRenewable
        AnalyticsHub.shared.run { a in
            if own || !auto {
                a.purchase(product: e.product, status: .done, price: e.price, currency: e.currency, store: "app_store", trial: e.trial, at: e.at)
            }
            if auto { a.entitled([e], quiet: own) }
        }
    }

    private func product(_ id: String) async -> Product? {
        if let p = products[id] { return p }
        guard let p = try? await Product.products(for: [id]).first else { return nil }
        products[id] = p
        return p
    }

    // Offer fields moved to Transaction.offer in iOS 17.2; earlier systems only tell the offer type, so a free trial is an
    // introductory offer with price 0. Currency is Locale.Currency from iOS 16, a code string before.
    static func transactionInfo(_ t: Transaction) -> Info {
        let price = t.price.map { NSDecimalNumber(decimal: $0).doubleValue }
        var currency: String?
        if #available(iOS 16.0, macOS 13.0, *) { currency = t.currency?.identifier } else { currency = t.currencyCode }
        var trial = false
        if #available(iOS 17.2, macOS 14.2, *) {
            trial = t.offer?.paymentMode == .freeTrial
        } else {
            trial = t.offerType == .introductory && (price ?? 1) == 0
        }
        return Info(price: price, currency: currency, trial: trial)
    }

    // Price and currency for the start, cancel and fail events. trial comes only from the bought transaction's offer.
    static func info(_ p: Product) async -> Info {
        Info(price: NSDecimalNumber(decimal: p.price).doubleValue, currency: p.priceFormatStyle.currencyCode, trial: false)
    }
}
#endif
