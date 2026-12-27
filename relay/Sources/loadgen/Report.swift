import Foundation

/// Machine-readable run summary (`--json`) and the source of the human table.
struct ScenarioReport: Codable {
    let scenario: String
    let pass: Bool
    let parameters: [String: String]
    let results: [String: String]
    let latency: [String: SeriesSummary]
    let counters: [String: Int]
    let checks: [Check]
    let adminBefore: AdminStatsSummary?
    let adminAfter: AdminStatsSummary?
}

/// `name  value` rows, column-aligned for the terminal.
func printTable(_ title: String, _ rows: [(name: String, value: String)]) {
    guard !rows.isEmpty else { return }
    let width = rows.map { $0.name.count }.max() ?? 0
    print("-- \(title)")
    for row in rows {
        print("  \(row.name.padding(toLength: width, withPad: " ", startingAt: 0))  \(row.value)")
    }
}

func printAdminStats(_ title: String, _ stats: AdminStatsSummary?) {
    guard let stats else {
        print("-- \(title): n/a (no --admin-token)")
        return
    }
    printTable(title, stats.tableRows)
}

/// The full human-readable summary + optional JSON block.
func printReport(_ report: ScenarioReport, json: Bool) {
    let resultRows = report.results
        .sorted { $0.key < $1.key }
        .map { (name: $0.key, value: $0.value) }
    printTable("results", resultRows)
    let latencyRows = report.latency
        .sorted { $0.key < $1.key }
        .map { summary -> (name: String, value: String) in
            (summary.key, "p50 \(ms(summary.value.p50Ms)) ms · p95 \(ms(summary.value.p95Ms)) ms · p99 \(ms(summary.value.p99Ms)) ms · max \(ms(summary.value.maxMs)) ms · n=\(summary.value.count)")
        }
    printTable("latency", latencyRows)
    printTable("checks", report.checks.map { check -> (name: String, value: String) in
        (check.ok ? "PASS" : "FAIL", "\(check.name) — \(check.detail)")
    })
    print("VERDICT \(report.scenario): \(report.pass ? "PASS" : "FAIL")")
    if json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        if let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }
}
