import Foundation

/// Built-in deployment defaults (PLAN-v5 decision D3).
enum RelayDefaults {
    /// The default relay baked into the app so a fresh install works with
    /// zero configuration — the one URL the app ever needs. REPLACE with the
    /// production relay URL before any release; users can always change it in
    /// Settings → Relay. Kept nil until an operator URL exists so nothing
    /// silently points at a placeholder domain.
    static let defaultURL: String? = nil
}
