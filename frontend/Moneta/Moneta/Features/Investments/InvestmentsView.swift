import SwiftUI

/// Navigation value for an investment (distinct from account UUID routes).
struct InvestmentRoute: Hashable { let id: UUID }

@MainActor
@Observable
final class InvestmentsViewModel {
    var overview: InvestmentOverview?
    var showArchived = false
    var isLoading = false
    var errorMessage: String?

    func load(api: MonetaAPI) async {
        isLoading = true
        defer { isLoading = false }
        do {
            overview = try await api.investments(status: showArchived ? "archived" : "active")
            errorMessage = nil
        } catch {
            errorMessage = error.userMessage
        }
    }
}

/// Gain or loss as a percentage of net contributions, e.g. "+4.25%", using
/// integer arithmetic only. Nil when there's no positive base.
enum InvestmentMath {
    static func percent(gain: Int64, base: Int64) -> String? {
        guard base > 0 else { return nil }
        let (scaled, overflow) = gain.multipliedReportingOverflow(by: 10_000)
        guard !overflow else { return nil }
        let bp = scaled / base // basis points, truncated toward zero
        let sign = bp > 0 ? "+" : (bp < 0 ? "-" : "")
        let mag = bp.magnitude
        let frac = mag % 100
        return "\(sign)\(mag / 100).\(frac < 10 ? "0" : "")\(frac)%"
    }
}

/// "+KES 1,200.00 (+4.25%)" in gain/loss colours.
struct GainLabel: View {
    let gain: Int64
    var base: Int64 = 0
    var currency: String = "KES"
    var font: Font = .amount(14, weight: .semibold)

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: gain > 0 ? "arrow.up.right" : (gain < 0 ? "arrow.down.right" : "minus"))
                .font(.caption2.weight(.bold))
            AmountText(minor: gain, currency: currency, font: font, colored: true, showPlus: true)
            if let p = InvestmentMath.percent(gain: gain, base: base) {
                Text("(\(p))").font(.caption.weight(.medium))
            }
        }
        .foregroundStyle(gain > 0 ? Theme.income : (gain < 0 ? Theme.expense : .secondary))
        .accessibilityElement(children: .combine)
    }
}
