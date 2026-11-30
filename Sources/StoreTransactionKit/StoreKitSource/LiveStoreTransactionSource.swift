import Dispatch
import Foundation
import StoreKit
import Synchronization

#if canImport(UIKit) && !os(watchOS)
    import UIKit
#endif

package extension StoreTransactionSource {
    static func live(subscriptionGroupID: SubscriptionGroupID) -> StoreTransactionSource {
        let refreshes = LiveSubscriptionRefreshes()
        return StoreTransactionSource(
            runUpdates: { beginIteration, consume in
                var iterator = Transaction.updates.makeAsyncIterator()
                while let lease = beginIteration() {
                    defer { lease.end() }
                    guard let result = await iterator.next() else { return }
                    await consume(LiveTransactionAdapter.delivery(result))
                }
            },
            runSubscriptionStatusUpdates: { beginIteration, consume in
                await refreshes.observe(beginIteration: beginIteration, consume: consume)
            },
            currentEntitlements: {
                var snapshots: [StoreTransactionSnapshot] = []
                var verificationFailures: [CurrentEntitlementQueryResult.VerificationFailure] = []
                for await result in Transaction.currentEntitlements {
                    switch LiveTransactionAdapter.entitlement(result) {
                    case .success(let snapshot):
                        snapshots.append(snapshot)
                    case .failure(let failure):
                        verificationFailures.append(failure)
                    }
                }
                let transactions = CurrentEntitlementQueryResult(
                    snapshots: snapshots,
                    verificationFailures: verificationFailures
                )
                let queryDate = Date()
                let statuses = try await Product.SubscriptionInfo.status(
                    for: subscriptionGroupID.rawValue
                )
                refreshes.schedule(for: statuses, queriedAt: queryDate)
                // Query the managed group through subscription status: on a
                // physical device, Xcode StoreKit Testing can omit an active
                // subscription from currentEntitlements even after relaunch.
                return transactions.replacingSubscriptionGroup(
                    subscriptionGroupID,
                    with: statuses.map { status in
                        (state: status.state, transaction: LiveTransactionAdapter.entitlement(status.transaction))
                    }
                )
            },
            queryUnfinished: {
                var deliveries: [StoreTransactionDelivery] = []
                for await result in Transaction.unfinished {
                    deliveries.append(LiveTransactionAdapter.delivery(result))
                }
                return deliveries
            },
            history: { productID in
                var snapshots: [StoreTransactionSnapshot] = []
                for await result in Transaction.all(for: productID) {
                    snapshots.append(try LiveTransactionAdapter.snapshot(result))
                }
                return snapshots
            },
            synchronize: {
                try await AppStore.sync()
            },
            purchaseDelivery: { result in
                LiveTransactionAdapter.delivery(result)
            }
        )
    }
}

private final class LiveSubscriptionRefreshes: Sendable {
    private let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let timer = DispatchSource.makeTimerSource()
    private let deadlines = Mutex<[Date]>([])

    init() {
        timer.setEventHandler { [weak self] in self?.timerFired() }
        timer.activate()
    }

    func schedule(for statuses: [Product.SubscriptionInfo.Status], queriedAt queryDate: Date) {
        let dates = statuses.compactMap { status -> Date? in
            guard case .verified(let transaction) = status.transaction else { return nil }
            switch status.state {
            case .subscribed:
                return transaction.expirationDate
            case .inGracePeriod:
                guard case .verified(let info) = status.renewalInfo else { return nil }
                return info.gracePeriodExpirationDate
            default:
                return nil
            }
        }.filter { $0 > queryDate }
        deadlines.withLock { pending in
            pending = dates
            armTimer(for: pending.min())
        }
    }

    private func timerFired() {
        let now = Date()
        let reachedDeadline = deadlines.withLock { pending in
            let count = pending.count
            pending.removeAll { $0 <= now }
            // Keep later deadlines armed even if this reconciliation fails.
            armTimer(for: pending.min())
            return pending.count < count
        }
        if reachedDeadline {
            events.continuation.yield(())
        }
    }

    private func armTimer(for date: Date?) {
        timer.schedule(wallDeadline: date.map { .now() + max(0, $0.timeIntervalSinceNow) } ?? .distantFuture)
    }

    func observe(
        beginIteration: @Sendable () -> FiniteOperationLease?,
        consume: @Sendable () async -> Void
    ) async {
        let continuation = events.continuation
        #if canImport(UIKit) && !os(watchOS)
            let foreground = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
            ) { _ in continuation.yield(()) }
            defer { NotificationCenter.default.removeObserver(foreground) }
        #endif
        defer { timer.cancel() }

        await withDiscardingTaskGroup { group in
            group.addTask {
                for await _ in Product.SubscriptionInfo.Status.updates {
                    continuation.yield(())
                }
            }
            defer { group.cancelAll() }
            var iterator = events.stream.makeAsyncIterator()
            while let lease = beginIteration() {
                defer { lease.end() }
                guard await iterator.next() != nil else { return }
                await consume()
            }
        }
    }
}
