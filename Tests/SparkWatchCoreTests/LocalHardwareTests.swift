import Foundation
import Testing

@testable import SparkWatchCore

// 夹具取自本机真实输出（Mac16,6 / M4 Max，macOS 15）：sysctl + vm_stat + ioreg
// 拼合格式见 `LocalHardware.collect()` 的脚本 marker（#mem/#vm/#swap/#pressure/#gpu）。
@Suite("本机硬件采样：macOS")
struct LocalHardwareTests {
    static let fixture = """
    #mem
    137438953472
    #vm
    Mach Virtual Memory Statistics: (page size of 16384 bytes)
    Pages free:                               91597.
    Pages active:                           1909321.
    Pages inactive:                         2605457.
    Pages speculative:                         6684.
    Pages throttled:                              0.
    Pages wired down:                       2790254.
    Pages purgeable:                         472087.
    "Translation faults":                8390216670.
    Pages stored in compressor:             1906829.
    Pages occupied by compressor:            907349.
    #swap
    total = 2048.00M  used = 1508.44M  free = 539.56M  (encrypted)
    #pressure
    1
    #gpu
    "PerformanceStatistics" = {"In use system memory (driver)"=0,"Alloc system memory"=63208013824,"Tiler Utilization %"=3,"recoveryCount"=0,"lastRecoveryTime"=0,"Renderer Utilization %"=4,"TiledSceneBytes"=589824,"Device Utilization %"=70,"SplitSceneCount"=0,"Allocated PB Size"=327155712,"In use system memory"=40561852416}
    """

    @Test func parsesMemoryFromVmStat() throws {
        let snapshot = try #require(LocalHardware.parse(Self.fixture))
        #expect(snapshot.system.memTotalBytes == 137_438_953_472)
        // free+inactive+speculative+purgeable = 3 175 825 页 × 16384
        let expectedAvailable = UInt64(91597 + 2605457 + 6684 + 472087) * 16384
        #expect(snapshot.system.memAvailableBytes == expectedAvailable)
        #expect(snapshot.system.memFreeBytes == UInt64(91597) * 16384)
        // DGX 同口径：统一内存已用 = 总量 − 可用
        #expect(snapshot.gpu.memTotalBytes == 137_438_953_472)
        #expect(snapshot.gpu.memUsedBytes == 137_438_953_472 - expectedAvailable)
    }

    @Test func parsesSwapAndPressureAndGPUUtil() throws {
        let snapshot = try #require(LocalHardware.parse(Self.fixture))
        #expect(snapshot.system.swapTotalBytes == UInt64(2048.0 * 1024 * 1024))
        #expect(snapshot.system.swapFreeBytes == UInt64(539.56 * 1024 * 1024))
        #expect(snapshot.system.memPressureAvg10 == 0.0)   // level 1 = normal
        #expect(snapshot.gpu.utilPct == 70.0)            // Device Utilization %
    }

    @Test func mapsWarningAndCriticalPressure() throws {
        var warn = Self.fixture.replacingOccurrences(of: "#pressure\n1", with: "#pressure\n2")
        var crit = Self.fixture.replacingOccurrences(of: "#pressure\n1", with: "#pressure\n4")
        #expect(LocalHardware.parse(warn)?.system.memPressureAvg10 == 0.2)
        #expect(LocalHardware.parse(crit)?.system.memPressureAvg10 == 0.5)
        warn = ""
        crit = ""
    }

    @Test func missingMemoryLinesFailsClosed() {
        #expect(LocalHardware.parse("#gpu\n") == nil)
    }

    /// SMC 温度：CPU 取 M4 键组存在键的平均（10..120°C 过滤，同 Stats 口径），
    /// GPU 取 Tg0* 传感器平均。
    @Test func parsesSMCTemperatures() throws {
        let fixture = """
        #mem
        137438953472
        #smc
        [Te05]     60.0
        [Te0S]     70.0
        [Tp01]     40.0
        [Tg04]     50.0
        [Tg05]     60.0
        [notakey]  999.0
        """
        let snapshot = try #require(LocalHardware.parse(fixture))
        #expect(abs((snapshot.system.cpuTempC ?? 0) - (60.0 + 70.0 + 40.0) / 3) < 0.001)
        #expect(abs((snapshot.gpu.tempC ?? 0) - 55.0) < 0.001)
    }
}
