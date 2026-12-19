import Foundation
import SparkWatchCore

/// 机器详情页 GPU 历史图的完整展示数据：几何 + 原始桶值 + 平滑序列。
///
/// 全部在 `LedgerStore` actor 上算好并一次送回 MainActor；视图 body 只负责装配，
/// 不再在每次刷新时 `historySpan / binnedHistory / movingAverage`。
struct GpuChartSeries: Sendable, Equatable {
    /// 调用方请求的跨度（秒）。用于识别异步返回是否已经过期（span 已切换）。
    var requested: TimeInterval
    var available: TimeInterval
    var window: TimeInterval
    var buckets: Int
    var zoomed: Bool
    var bucketSeconds: Double
    var util: [Double?]
    var power: [Double?]
    var temp: [Double?]
    var utilLow: [Double?]
    var utilHigh: [Double?]
    var maxUtil: Double?
    var maxPower: Double?
    var maxTemp: Double?
    var smoothUtil: [Double?]
    var smoothPower: [Double?]
    var smoothTemp: [Double?]

    /// 原始桶值，对应 `GpuHistory.binned` 的返回形状。
    var series: (
        util: [Double?], power: [Double?], temp: [Double?],
        utilLow: [Double?], utilHigh: [Double?],
        maxUtil: Double?, maxPower: Double?, maxTemp: Double?
    ) {
        (util, power, temp, utilLow, utilHigh, maxUtil, maxPower, maxTemp)
    }

    /// 展示层平滑序列（断口感知），对应 `ChartSmoothing.movingAverage`。
    var smooth: (util: [Double?], power: [Double?], temp: [Double?]) {
        (smoothUtil, smoothPower, smoothTemp)
    }
}
