import Foundation
import Testing
@testable import SparkWatchCore

@Suite("DGX CPU / GPU 频率控制")
struct FrequencyControlTests {
    static let sample = """
    ##sudo
    ok
    ##boost
    0
    ##cpu
    policy0|0|schedutil|338000|2808000|338000|1500000|746974
    policy1|1|schedutil|338000|2808000|338000|1500000|1500000
    policy5|5|schedutil|1378000|3900000|1378000|2000000|2000000
    policy6|6|performance|1378000|3900000|1378000|2000000|2000000
    ##gpu
    1768, 3003, 2418
    ##gpuprocs
    2408401, /home/leon/.local/lib/flare-agent/flare
    ##done
    """

    @Test func parsesBothClustersAndGPU() {
        let support = FrequencyControl.parseSupport(Self.sample)
        #expect(support.sudoAvailable)
        #expect(support.boostSupported)
        #expect(!support.boostEnabled)
        #expect(support.policies.count == 4)
        #expect(support.gpuCurrentSM == 1768)
        #expect(support.gpuMaxSM == 3003)
        #expect(support.gpuAppGraphics == 2418)
        let clusters = support.clusters
        #expect(clusters.count == 2)
        #expect(clusters[0].hardwareMaxKHz == 2_808_000)
        #expect(clusters[0].coreCount == 2)
        #expect(clusters[0].currentMaxKHz == 1_500_000)
        #expect(clusters[0].governor == "schedutil")
        #expect(clusters[1].hardwareMaxKHz == 3_900_000)
        #expect(clusters[1].coreCount == 2)
        #expect(clusters[1].currentMaxKHz == 2_000_000)
    }

    @Test func reportsMissingSudoAndGPU() {
        let support = FrequencyControl.parseSupport("##sudo\nno\n##cpu\n##gpu\nfail\n##done\n")
        #expect(!support.sudoAvailable)
        #expect(support.policies.isEmpty)
        #expect(!support.canControlCPU)
        #expect(!support.canControlGPU)
        #expect(support.note.contains("sudo"))
    }

    /// GB10 的出厂上限；恢复默认时不能把上限回成硬件天花板（3.9 GHz 会一直拉满）。
    @Test func factoryCapRestoresGB10Defaults() {
        #expect(FrequencyControl.factoryMaxKHz(forHardwareMax: 2_808_000) == 1_500_000)
        #expect(FrequencyControl.factoryMaxKHz(forHardwareMax: 3_900_000) == 2_000_000)
        #expect(FrequencyControl.factoryMaxKHz(forHardwareMax: 2_500_000) == 2_500_000)
    }

    @Test func applyScriptCarriesModeCapAndGPULock() {
        let script = FrequencyControl.applyScript(
            FrequencyControl.Request(cpuMode: .performance, cpuCapMHz: 3900, gpuClockMHz: 2200)
        )
        #expect(script.contains("sudo -n bash -s"))
        #expect(script.contains("MODE='performance'"))
        #expect(script.contains("CAP='3900'"))
        #expect(script.contains("GPU='2200'"))
        #expect(script.contains("nvidia-smi -lgc"))
        #expect(script.contains("scaling_max_freq"))
        #expect(script.contains("cpufreq/boost"))
        // 上限 cap 要按每组的 cpuinfo 范围 clamp，而不是直接盲写 3900。
        #expect(script.contains("target=$((CAP * 1000))"))
        #expect(script.contains("[ \"$target\" -gt \"$hi\" ] && target=$hi"))
    }

    @Test func applyScriptWithEmptyFieldsIsAValidNoopShape() {
        let script = FrequencyControl.applyScript(FrequencyControl.Request(cpuMode: .auto))
        #expect(script.contains("MODE='schedutil'"))
        #expect(script.contains("CAP=''"))
        #expect(script.contains("GPU=''"))
        #expect(!script.contains("nvidia-smi -lgc \"\""))
    }

    @Test func resetScriptRestoresGovernorDefaultCapsBoostAndGPU() {
        let script = FrequencyControl.resetScript()
        #expect(script.contains("echo schedutil"))
        #expect(script.contains("2808000) def=1500000"))
        #expect(script.contains("3900000) def=2000000"))
        #expect(script.contains("echo 0 > /sys/devices/system/cpu/cpufreq/boost"))
        #expect(script.contains("nvidia-smi -rgc"))
    }

    @Test func outcomeParsingUsesTheFailMarker() {
        let ok = FrequencyControl.parseOutcome("noise\n##fail 0\n##done\n")
        #expect(ok.ok)
        let bad = FrequencyControl.parseOutcome("denied\n##fail 1\n##done\n")
        #expect(!bad.ok)
        #expect(bad.message.contains("fail=1"))
    }
}
