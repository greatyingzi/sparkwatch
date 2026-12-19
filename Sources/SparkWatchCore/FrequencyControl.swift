import Foundation

/// DGX CPU / GPU 频率控制（立即生效，不做开机持久化）。
///
/// 实测的 GB10 机队：
///  * 20 个 cppc_cpufreq policy（一核一个）：10 核硬件上限 2808 MHz（当前上限 1500），
///    10 核硬件上限 3900 MHz（当前上限 2000），默认 governor = schedutil、boost = 0；
///  * GPU：nvidia-smi -lgc 锁 GPU/SM 时钟，-rgc 恢复默认（重启后锁频不复存在）；
///  * 登录用户有免密 sudo，root 可写 governor / scaling_min_freq / scaling_max_freq / boost。
///
/// CPU 不提供「精确写某个 kHz」：cppc_cpufreq 没有可用的 scaling_setspeed。可调的是
/// governor（auto=调度、performance=锁定上限、powerSave=最低）与 scaling_max_freq
/// 上限（按每组硬件上限 clamp；超过现有上限时同时打开 boost）。
public enum FrequencyControl {
    public enum CPUMode: String, CaseIterable, Sendable {
        case auto = "schedutil"
        case performance = "performance"
        case powerSave = "powersave"

        public var label: String {
            switch self {
            case .auto: "自动 (schedutil)"
            case .performance: "性能 (锁定上限)"
            case .powerSave: "省电 (powersave)"
            }
        }
    }

    public struct CPUPolicy: Sendable, Equatable {
        public var policy: String
        public var cpus: String
        public var governor: String
        public var cpuInfoMinKHz: Int
        public var cpuInfoMaxKHz: Int
        public var scalingMinKHz: Int
        public var scalingMaxKHz: Int
        public var scalingCurKHz: Int
    }

    /// 一组硬件上限相同的策略（GB10：10 核 @ 2.808 GHz、10 核 @ 3.9 GHz）。
    public struct CPUCluster: Sendable, Equatable {
        public var hardwareMinKHz: Int
        public var hardwareMaxKHz: Int
        public var coreCount: Int
        public var currentMinKHz: Int
        public var currentMaxKHz: Int
        public var governor: String
        public var policies: [String]
    }

    public struct Support: Sendable, Equatable {
        public var sudoAvailable: Bool
        public var boostSupported: Bool
        public var boostEnabled: Bool
        public var policies: [CPUPolicy]
        public var gpuCurrentSM: Int?
        public var gpuMaxSM: Int?
        public var gpuAppGraphics: Int?
        public var gpuControlAvailable: Bool
        public var note: String

        public var canControlCPU: Bool { sudoAvailable && !policies.isEmpty }
        public var canControlGPU: Bool { sudoAvailable && gpuControlAvailable }

        /// 按硬件上限分组，保留策略原始顺序。
        public var clusters: [CPUCluster] {
            var order: [Int] = []
            var grouped: [Int: [CPUPolicy]] = [:]
            for policy in policies {
                if grouped[policy.cpuInfoMaxKHz] == nil { order.append(policy.cpuInfoMaxKHz) }
                grouped[policy.cpuInfoMaxKHz, default: []].append(policy)
            }
            return order.compactMap { hardwareMax in
                guard let list = grouped[hardwareMax], let first = list.first else { return nil }
                return CPUCluster(
                    hardwareMinKHz: first.cpuInfoMinKHz,
                    hardwareMaxKHz: hardwareMax,
                    coreCount: list.count,
                    currentMinKHz: first.scalingMinKHz,
                    currentMaxKHz: first.scalingMaxKHz,
                    governor: first.governor,
                    policies: list.map(\.policy)
                )
            }
        }
    }

    public struct Request: Sendable, Equatable {
        /// nil = 不改 governor；.auto 对应 schedutil。
        public var cpuMode: CPUMode?
        /// 单值上限（MHz），应用到每个 policy 时按各自 cpuinfo 范围 clamp；nil = 不改上限。
        public var cpuCapMHz: Int?
        /// GPU 锁频（MHz）；nil = 不改 GPU。
        public var gpuClockMHz: Int?

        public init(cpuMode: CPUMode? = nil, cpuCapMHz: Int? = nil, gpuClockMHz: Int? = nil) {
            self.cpuMode = cpuMode
            self.cpuCapMHz = cpuCapMHz
            self.gpuClockMHz = gpuClockMHz
        }
    }

    // MARK: - Probe

    public static func support(user: String, host: String, timeout: TimeInterval = 12) async -> Support {
        do {
            let output = try await SshRunner.run(user: user, host: host, script: supportScript, timeout: timeout)
            return parseSupport(output)
        } catch {
            return Support(
                sudoAvailable: false, boostSupported: false, boostEnabled: false,
                policies: [], gpuCurrentSM: nil, gpuMaxSM: nil, gpuAppGraphics: nil,
                gpuControlAvailable: false,
                note: "无法读取该机的频率信息：\(String(describing: error).prefix(120))"
            )
        }
    }

    static let supportScript = """
    echo '##sudo'; sudo -n true 2>/dev/null && echo ok || echo no
    echo '##boost'; sudo -n cat /sys/devices/system/cpu/cpufreq/boost 2>/dev/null || echo -1
    echo '##cpu'
    for p in /sys/devices/system/cpu/cpufreq/policy*; do
      [ -d "$p" ] || continue
      echo "$(basename "$p")|$(cat "$p/related_cpus" 2>/dev/null)|$(cat "$p/scaling_governor" 2>/dev/null)|$(cat "$p/cpuinfo_min_freq" 2>/dev/null)|$(cat "$p/cpuinfo_max_freq" 2>/dev/null)|$(cat "$p/scaling_min_freq" 2>/dev/null)|$(cat "$p/scaling_max_freq" 2>/dev/null)|$(cat "$p/scaling_cur_freq" 2>/dev/null)"
    done
    echo '##gpu'
    nvidia-smi --query-gpu=clocks.current.sm,clocks.max.sm,clocks.applications.graphics --format=csv,noheader,nounits 2>/dev/null || echo fail
    echo '##gpuprocs'
    nvidia-smi --query-compute-apps=pid,process_name --format=csv,noheader 2>/dev/null | head -5
    echo '##done'
    """

    static func parseSupport(_ text: String) -> Support {
        var sudo = false
        var boost: Int?
        var policies: [CPUPolicy] = []
        var gpuCurrent: Int?
        var gpuMax: Int?
        var gpuApp: Int?
        var section = ""
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("##") {
                section = String(line.dropFirst(2))
                continue
            }
            guard !line.isEmpty else { continue }
            switch section {
            case "sudo":
                sudo = (line == "ok")
            case "boost":
                boost = Int(line)
            case "cpu":
                let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 8 else { continue }
                guard let cpuMin = Int(parts[3]), let cpuMax = Int(parts[4]),
                    let scaleMin = Int(parts[5]), let scaleMax = Int(parts[6]),
                    let scaleCur = Int(parts[7]) else { continue }
                policies.append(CPUPolicy(
                    policy: parts[0], cpus: parts[1], governor: parts[2],
                    cpuInfoMinKHz: cpuMin, cpuInfoMaxKHz: cpuMax,
                    scalingMinKHz: scaleMin, scalingMaxKHz: scaleMax,
                    scalingCurKHz: scaleCur
                ))
            case "gpu":
                let parts = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count >= 3 {
                    gpuCurrent = Int(parts[0])
                    gpuMax = Int(parts[1])
                    gpuApp = Int(parts[2])
                }
            default:
                break
            }
        }
        var notes: [String] = []
        if !sudo { notes.append("免密 sudo 不可用，无法改频率") }
        if policies.isEmpty { notes.append("没有读到 cpufreq policy") }
        if gpuMax == nil { notes.append("读不到 nvidia-smi 时钟") }
        return Support(
            sudoAvailable: sudo,
            boostSupported: boost != nil && boost! >= 0,
            boostEnabled: (boost ?? 0) == 1,
            policies: policies,
            gpuCurrentSM: gpuCurrent,
            gpuMaxSM: gpuMax,
            gpuAppGraphics: gpuApp,
            gpuControlAvailable: gpuMax != nil,
            note: notes.isEmpty ? "频率接口可用（立即生效，重启后复位）" : notes.joined(separator: "；")
        )
    }

    // MARK: - Apply / reset

    /// GB10 默认的 CPU 上限：2.808 GHz 组 = 1.5 GHz，3.9 GHz 组 = 2.0 GHz。
    /// 其他硬件则退回硬件上限（保守：恢复后不限制）。
    static func factoryMaxKHz(forHardwareMax hardwareMax: Int) -> Int {
        switch hardwareMax {
        case 2_808_000: 1_500_000
        case 3_900_000: 2_000_000
        default: hardwareMax
        }
    }

    static func applyScript(_ request: Request) -> String {
        let mode = request.cpuMode?.rawValue ?? ""
        let cap = request.cpuCapMHz.map(String.init) ?? ""
        let gpu = request.gpuClockMHz.map(String.init) ?? ""
        let inner = """
        set +e
        fail=0
        MODE='\(mode)'
        CAP='\(cap)'
        GPU='\(gpu)'
        if [ -n "$CAP" ]; then
          need=0
          for p in /sys/devices/system/cpu/cpufreq/policy*; do
            [ -d "$p" ] || continue
            hi=$(cat "$p/cpuinfo_max_freq" 2>/dev/null)
            cur=$(cat "$p/scaling_max_freq" 2>/dev/null)
            target=$((CAP * 1000))
            [ "$target" -gt "$hi" ] && target=$hi
            [ "$target" -gt "$cur" ] && need=1
          done
          if [ "$need" = 1 ] && [ -w /sys/devices/system/cpu/cpufreq/boost ]; then
            echo 1 > /sys/devices/system/cpu/cpufreq/boost || fail=1
          fi
          for p in /sys/devices/system/cpu/cpufreq/policy*; do
            [ -d "$p" ] || continue
            lo=$(cat "$p/cpuinfo_min_freq" 2>/dev/null)
            hi=$(cat "$p/cpuinfo_max_freq" 2>/dev/null)
            target=$((CAP * 1000))
            [ "$target" -lt "$lo" ] && target=$lo
            [ "$target" -gt "$hi" ] && target=$hi
            echo "$target" > "$p/scaling_max_freq" || fail=1
          done
        fi
        if [ -n "$MODE" ]; then
          for p in /sys/devices/system/cpu/cpufreq/policy*; do
            [ -d "$p" ] || continue
            echo "$MODE" > "$p/scaling_governor" || fail=1
          done
        fi
        if [ -n "$GPU" ]; then
          nvidia-smi -lgc "$GPU" >/tmp/sparkwatch-nvidia-lgc.out 2>&1 || fail=1
        fi
        echo "##fail $fail"
        echo "##gpu-output"
        head -5 /tmp/sparkwatch-nvidia-lgc.out 2>/dev/null
        echo "##done"
        """
        return "sudo -n bash -s <<'SPARKWATCH_FREQ'\n\(inner)\nSPARKWATCH_FREQ\necho \"##done\"\n"
    }

    static func resetScript() -> String {
        let inner = """
        set +e
        fail=0
        for p in /sys/devices/system/cpu/cpufreq/policy*; do
          [ -d "$p" ] || continue
          lo=$(cat "$p/cpuinfo_min_freq" 2>/dev/null)
          hi=$(cat "$p/cpuinfo_max_freq" 2>/dev/null)
          echo schedutil > "$p/scaling_governor" || fail=1
          echo "$lo" > "$p/scaling_min_freq" || fail=1
          case "$hi" in
            2808000) def=1500000 ;;
            3900000) def=2000000 ;;
            *) def=$hi ;;
          esac
          echo "$def" > "$p/scaling_max_freq" || fail=1
        done
        echo 0 > /sys/devices/system/cpu/cpufreq/boost || fail=1
        nvidia-smi -rgc >/tmp/sparkwatch-nvidia-rgc.out 2>&1 || fail=1
        echo "##fail $fail"
        echo "##done"
        """
        return "sudo -n bash -s <<'SPARKWATCH_RESET'\n\(inner)\nSPARKWATCH_RESET\necho \"##done\"\n"
    }

    static func parseOutcome(
        _ text: String,
        successMessage: String = "频率已应用（立即生效；重启后回默认）"
    ) -> NodeControl.Outcome {
        var failed: Int?
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("##fail ") {
                failed = Int(trimmed.dropFirst("##fail ".count))
            }
        }
        if failed == 0 {
            return NodeControl.Outcome(ok: true, message: successMessage)
        }
        return NodeControl.Outcome(
            ok: false,
            message: "频率写入未完全成功（fail=\(failed ?? -1)）：\(text.suffix(160))"
        )
    }

    public static func apply(
        user: String, host: String, request: Request, timeout: TimeInterval = 25
    ) async -> NodeControl.Outcome {
        do {
            let output = try await SshRunner.run(
                user: user, host: host, script: applyScript(request), timeout: timeout
            )
            return parseOutcome(output)
        } catch {
            return NodeControl.Outcome(
                ok: false,
                message: "频率应用失败：\(String(describing: error).prefix(160))"
            )
        }
    }

    public static func reset(user: String, host: String, timeout: TimeInterval = 25) async -> NodeControl.Outcome {
        do {
            let output = try await SshRunner.run(
                user: user, host: host, script: resetScript(), timeout: timeout
            )
            return parseOutcome(
                output,
                successMessage: "已恢复默认（schedutil · CPU 上限 1500/2000 MHz · boost 0 · GPU -rgc）"
            )
        } catch {
            return NodeControl.Outcome(
                ok: false,
                message: "恢复默认失败：\(String(describing: error).prefix(160))"
            )
        }
    }
}
