import Foundation
import AIUsageCore

struct HistorySeries: Hashable, Sendable {
    let account: UUID
    let key: String

    var balance: HistoryBalance? { HistoryBalance(seriesKey: key) }
    var isCredit: Bool { balance?.isSubscription == true }
    var isPrepaid: Bool { balance?.isSubscription == false }

    func hoverPoint(at date: Date, points: [HistoryPoint], mode: HistoryMode) -> HistoryPoint? {
        if isCredit {
            guard let before = points.last(where: { $0.t <= date }) else { return nil }
            if before.t == points.last?.t, date.timeIntervalSince(before.t) > HistoryMath.gap { return nil }
            if before.t < date, let after = points.first(where: { $0.t > date }), before.segment != after.segment {
                return nil
            }
        }
        switch mode {
        case .remaining:
            return points.min { abs($0.t.timeIntervalSince(date)) < abs($1.t.timeIntervalSince(date)) }
        case .cumulative:
            return points.last(where: { $0.t <= date }) ?? points.first
        case .pace:
            return nil
        }
    }
}

/// Keep the user's choices across refreshes. An account's first credit reading can
/// arrive long after its first quotas, while the history window is already open.
struct HistorySelection {
    private(set) var series: [HistorySeries] = []
    private(set) var active: Set<HistorySeries> = []

    var activeSeries: [HistorySeries] { series.filter(active.contains) }

    mutating func update(_ available: [HistorySeries], showCredits: Bool) {
        let previous = Set(series)
        let previousAccounts = Set(series.map(\.account))
        series = showCredits ? available : available.filter { !$0.isCredit }
        active.formIntersection(series)
        let openAll = active.isEmpty
        var prepaidAccounts = Set<UUID>()
        for item in series {
            if openAll || !previousAccounts.contains(item.account) {
                // DeepSeek opens on one currency. Subscription balances are independent.
                if !item.isPrepaid || prepaidAccounts.insert(item.account).inserted {
                    active.insert(item)
                }
            } else if item.isCredit && !previous.contains(item) {
                active.insert(item)
            }
        }
    }

    mutating func toggle(_ item: HistorySeries) {
        if active.contains(item) {
            if active.count > 1 { active.remove(item) }
        } else {
            if item.isPrepaid {
                active = active.filter { $0.account != item.account || !$0.isPrepaid }
            }
            active.insert(item)
        }
    }
}

/// Windows share their percentage axis. Each active credit unit gets a chart of its own.
struct HistoryChartGroup: Identifiable {
    struct ID: Hashable {
        let account: UUID
        let balance: HistoryBalance?
    }

    let account: Account
    let items: [HistorySeries]
    var id: ID { ID(account: account.id, balance: items.first?.balance) }

    static func groups(accounts: [Account], active: [HistorySeries]) -> [Self] {
        let byAccount = Dictionary(grouping: active, by: \.account)
        var result: [Self] = []
        for account in accounts {
            guard let series = byAccount[account.id] else { continue }
            let windows = series.filter { $0.balance == nil }
            if !windows.isEmpty { result.append(Self(account: account, items: windows)) }
            for item in series where item.balance != nil {
                result.append(Self(account: account, items: [item]))
            }
        }
        return result
    }
}
