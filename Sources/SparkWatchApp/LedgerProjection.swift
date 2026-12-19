import SparkWatchCore

/// 一拍里所有账本派生值的只读快照。
///
/// 由 `LedgerStore` actor 在后台计算；MainActor 只接收并赋值一次，
/// SwiftUI 因此只失效一次而不是十个 `@Published` 逐个失效。
struct LedgerProjection: Sendable, Equatable {
    var energySnapshot: EnergyLedger.Snapshot?
    var hourlyWatts: [Double?] = []
    var tokenTotals = TokenLedger.Totals(prompt: 0, completion: 0, cached: 0)
    var tokenRows: [TokenLedger.ModelRow] = []
    var tokenDaily: [TokenLedger.DailyEntry] = []
    var energyDaily: [EnergyLedger.DailyEntry] = []
    var tokenDayDetail: TokenDayDetail?
    var energyDayDetail: EnergyDayDetail?
    var events: [WatchEvent] = []
}
