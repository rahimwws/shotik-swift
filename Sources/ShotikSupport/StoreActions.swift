// The StoreKit 2 and UIKit built-ins behind ShotikSupport when the host leaves a hook nil (PROTOCOL.md 3.8, 3.9, 3.11):
// actions under messages, the review prompt, links, and the opt-in subscription read; change_plan opens the system
// SubscriptionStoreView on iOS 17+. iOS only, so the platform-free SupportClient and its tests never touch them.

#if canImport(StoreKit) && os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import ShotikCore
import StoreKit
import SwiftUI
import UIKit

enum StoreActions {
    // An onAction that runs on main: done gets the outcome, or nil when the URL fallback does the job better.
    static func run(appStoreId: String?) -> (SupportAction, @escaping (ActionResult?) -> Void) -> Void {
        { action, done in
            let d = Unchecked(done)
            Task { @MainActor in d.value(await perform(action, appStoreId: appStoreId)) }
        }
    }

    @MainActor
    static func perform(_ action: SupportAction, appStoreId: String?) async -> ActionResult? {
        guard let scene = activeScene() else { return nil }
        do {
            switch action.kind {
            case .manageSubscription:
                try await AppStore.showManageSubscriptions(in: scene)
                return .done
            case .changePlan:
                if #available(iOS 17.0, *), let id = action.value, let r = await PlanSheet.present(productId: id, in: scene) { return r }
                try await AppStore.showManageSubscriptions(in: scene)
                return .done
            case .restore:
                try await AppStore.sync()
                return .done
            case .redeemCode:
                if action.value != nil && appStoreId != nil { return nil }
                if #available(iOS 16.0, *) {
                    try await AppStore.presentOfferCodeRedeemSheet(in: scene)
                } else {
                    SKPaymentQueue.default().presentCodeRedemptionSheet()
                }
                return .done
            case .requestRefund:
                guard let id = await latest()?.id else { return nil }
                return try await StoreKit.Transaction.beginRefundRequest(for: id, in: scene) == .success ? .done : .cancelled
            case .openUrl, .writeReview:
                return nil
            case .custom:
                return .failed
            }
        } catch StoreKitError.userCancelled {
            return .cancelled
        } catch {
            return .failed
        }
    }

    static func open(_ url: String) {
        MainActor.assumeIsolated {
            if let u = URL(string: url) { UIApplication.shared.open(u) }
        }
    }

    static func requestReview() {
        MainActor.assumeIsolated {
            guard let scene = activeScene() else { return }
            if #available(iOS 16.0, *) { AppStore.requestReview(in: scene) } else { SKStoreReviewController.requestReview(in: scene) }
        }
    }

    @MainActor
    static func activeScene() -> UIWindowScene? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
    }

    // The newest verified auto-renewable transaction: a current entitlement, else the newest in the history (expired or
    // refunded).
    static func latest() async -> StoreKit.Transaction? {
        var best: StoreKit.Transaction?
        for await r in StoreKit.Transaction.currentEntitlements {
            guard case .verified(let t) = r, t.productType == .autoRenewable else { continue }
            if best.map({ t.purchaseDate > $0.purchaseDate }) ?? true { best = t }
        }
        if best != nil { return best }
        for await r in StoreKit.Transaction.all {
            guard case .verified(let t) = r, t.productType == .autoRenewable else { continue }
            if best.map({ t.purchaseDate > $0.purchaseDate }) ?? true { best = t }
        }
        return best
    }

    // The subscription as StoreKit 2 knows it (Product.SubscriptionInfo.status), nil when the user never subscribed.
    static func subscription() async -> SupportSubscription? {
        guard let t = await latest() else { return nil }
        let product = try? await Product.products(for: [t.productID]).first
        let statuses = (try? await product?.subscription?.status) ?? []
        let status = statuses.first { s in
            if case .verified(let x) = s.transaction { return x.productID == t.productID }
            return false
        } ?? statuses.first
        var willRenew: Bool?
        if let s = status, case .verified(let info) = s.renewalInfo { willRenew = info.willAutoRenew }
        let ms = { (d: Date?) in d.map { Int($0.timeIntervalSince1970 * 1000) } }
        let trial = t.offerType == .introductory
        let state: SubscriptionStatus
        if t.revocationDate != nil || status?.state == .revoked {
            state = .refunded
        } else if let s = status?.state {
            if s == .expired {
                state = .expired
            } else if s == .inGracePeriod {
                state = .grace
            } else if s == .inBillingRetryPeriod {
                state = .billingRetry
            } else {
                state = trial ? .trial : willRenew == false ? .cancelled : .active
            }
        } else {
            state = (t.expirationDate.map { $0 > Date() } ?? false) ? .active : .expired
        }
        var period: String?
        if let p = product?.subscription?.subscriptionPeriod {
            switch p.unit {
            case .day: period = p.value % 7 == 0 ? "P\(p.value / 7)W" : "P\(p.value)D"
            case .week: period = "P\(p.value)W"
            case .month: period = "P\(p.value)M"
            case .year: period = "P\(p.value)Y"
            @unknown default: period = nil
            }
        }
        return SupportSubscription(status: state, product: t.productID, period: period, price: product?.displayPrice,
                            renewsAt: willRenew == false ? nil : ms(t.expirationDate), expiresAt: ms(t.expirationDate),
                            trialEndsAt: trial ? ms(t.expirationDate) : nil, willRenew: willRenew, store: .appStore)
    }
}

// change_plan: the system SubscriptionStoreView for the product's subscription group, as a sheet over the top view
// controller. done after a purchase, failed when it fails, cancelled when the user closes the sheet. nil when the product
// isn't found, and the caller opens the subscriptions page instead.
@available(iOS 17.0, *)
@MainActor
final class PlanSheet: NSObject, UIAdaptivePresentationControllerDelegate {
    private var resume: ((ActionResult) -> Void)?
    private weak var host: UIViewController?

    static func present(productId: String, in scene: UIWindowScene) async -> ActionResult? {
        guard let group = try? await Product.products(for: [productId]).first?.subscription?.subscriptionGroupID,
              var top = scene.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene.windows.first?.rootViewController
        else { return nil }
        while let p = top.presentedViewController, !p.isBeingDismissed { top = p }
        let sheet = PlanSheet()
        let presenter = top
        return await withCheckedContinuation { (k: CheckedContinuation<ActionResult, Never>) in
            sheet.resume = { k.resume(returning: $0) }
            let view = SubscriptionStoreView(groupID: group).onInAppPurchaseCompletion { _, result in
                if case .success(.success(_)) = result { await sheet.finish(.done) }
                if case .failure = result { await sheet.finish(.failed) }
            }
            let host = UIHostingController(rootView: view)
            host.presentationController?.delegate = sheet
            sheet.host = host
            presenter.present(host, animated: true)
        }
    }

    func finish(_ r: ActionResult) {
        guard let resume else { return }
        self.resume = nil
        host?.dismiss(animated: true)
        resume(r)
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { finish(.cancelled) }
}
#endif
