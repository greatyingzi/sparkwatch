import Foundation
import Testing
@testable import SparkWatchCore

/// 本轮性能改造的回归：窗口查询改成二分查找、跨度不再复制整段点、分桶对乱序输入
/// 保持同一语义。它们保证「省掉主线程扫描」没有改变图表/账本读到的数值。
@Suite("GPU 历史窗口（二分/跨度/乱序输入）")
struct GpuHistoryWindowTests {
    private let node = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!
    private let start = Date(timeIntervalSinceReferenceDate: 800_000)

    private func seeded() -> GpuHistory {
        var history = GpuHistory(maxAge: 3600, minGap: 1)
        for step in 0..<30 {
            history.record(
                GpuHistory.Point(
                    at: start.addingTimeInterval(Double(step) * 2),
                    utilPct: Double(step),
                    powerW: 40 + Double(step),
                    tempC: 60 + Double(step) / 2
                ),
                nodeID: node
            )
        }
        return history
    }

    /// 二分查找到的窗口起点必须与「取全部点再按时间过滤」完全一致。
    @Test func windowedPointsMatchFilterReference() {
        let history = seeded()
        let now = start.addingTimeInterval(60)
        let all = history.points(nodeID: node, window: 3600, now: now)
        for window in [0.0, 5.0, 10.0, 20.0, 59.0, 3600.0] {
            let cutoff = now.addingTimeInterval(-window)
            let reference = all.filter { $0.at >= cutoff }
            let actual = history.points(nodeID: node, window: window, now: now)
            #expect(actual.map(\.at) == reference.map(\.at))
        }
    }

    /// 环缓冲的跨度 = 最新点 − 最旧点（不再为取首尾去 filter 整段 8 h）。
    @Test func spanIsNewestMinusOldest() {
        let history = seeded()
        let span = history.span(nodeID: node)
        #expect(span == 58)   // 30 个点，间隔 2 s
        #expect(history.span(nodeID: UUID()) == 0)
    }

    /// 外部调用者传乱序点时分桶应自动排序，结果与有序输入一致。
    @Test func binnedHandlesUnsortedInputIdentically() {
        let history = seeded()
        let now = start.addingTimeInterval(60)
        let points = history.points(nodeID: node, window: 60, now: now)
        let ordered = GpuHistory.binned(points, into: 6, window: 60, now: now)
        let shuffled = GpuHistory.binned(points.reversed(), into: 6, window: 60, now: now)
        #expect(shuffled.util == ordered.util)
        #expect(shuffled.power == ordered.power)
        #expect(shuffled.temp == ordered.temp)
        #expect(shuffled.utilLow == ordered.utilLow)
        #expect(shuffled.utilHigh == ordered.utilHigh)
        #expect(shuffled.maxUtil == ordered.maxUtil)
        #expect(shuffled.maxPower == ordered.maxPower)
        #expect(shuffled.maxTemp == ordered.maxTemp)
    }
}
