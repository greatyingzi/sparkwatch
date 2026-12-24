import Foundation
import IOReportShim

/// macOS 本机硬件采样（供 `isLocal` 推理节点使用）：不经过 SSH，直接读本机的
/// `sysctl` / `vm_stat` / `ioreg`，产出与 DGX 节点同一套 `SystemSample` /
/// `GpuSample` 字段，UI 的 GPU 利用率环、内存条与「可用内存」行可以直接渲染。
///
/// 口径说明：
///   - 统一内存已用 = `hw.memsize` − (free + inactive + speculative + purgeable)；
///     与 DGX 的 MemTotal − MemAvailable 同一语义（Mac 没有 MemAvailable 接口）。
///   - 压力级别 `kern.memorystatus_vm_pressure_level`（1 正常 / 2 预警 / 4 紧急）
///     映射到 `memPressureAvg10` 供既有健康规则复用（0 / 0.2 / 0.5）。
///   - GPU 利用率取 IOAccelerator `PerformanceStatistics` 的
///     `"Device Utilization %"`（Renderer/Tiler 是分项，不取）。
///   - GPU 温度/功耗：macOS 只有 `powermetrics` 能报且需要管理员权限，
///     因此保持 nil（UI 显示占位），不做 sudo 提权。
public enum LocalHardware {
    public struct Snapshot: Sendable, Equatable {
        public var gpu = GpuSample()
        public var system = SystemSample()
        public init() {}
    }

    /// 一次采集：单次 bash 把各数据源拼起来并打 marker（约 100 ms）。
    public static func collect() -> Snapshot? {
        let script = """
        echo '#mem'; sysctl -n hw.memsize
        echo '#vm'; vm_stat
        echo '#swap'; sysctl -n vm.swapusage 2>/dev/null
        echo '#pressure'; sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null
        echo '#gpu'; ioreg -r -d 1 -c IOAccelerator -w 0 2>/dev/null | grep -o '"PerformanceStatistics" = {[^}]*}'
        echo '#smc'; [ -x '/Applications/Stats.app/Contents/Resources/smc' ] && '/Applications/Stats.app/Contents/Resources/smc' list -t 2>/dev/null
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var snapshot = parse(text)
        // IOReport Energy Model 功耗 / host_processor_info CPU 占用：
        // 首次调用只建立基线并返回 0，下一拍起返回 1 出值。
        var cpuWatts = 0.0
        var gpuWatts = 0.0
        if sw_local_power_sample(&cpuWatts, &gpuWatts) == 1 {
            snapshot?.gpu.powerW = gpuWatts
            snapshot?.gpu.powerInstantW = gpuWatts
        }
        var cpuPct = 0.0
        if sw_local_cpu_usage(&cpuPct) == 1 {
            snapshot?.system.cpuUsagePct = cpuPct
        }
        return snapshot
    }

    /// 纯解析函数（测试用 fixture 覆盖）。
    static func parse(_ output: String) -> Snapshot? {
        var sections: [String: String] = [:]
        var current = ""
        var buffer: [String] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.hasPrefix("#") {
                sections[current] = buffer.joined(separator: "\n")
                current = String(line.dropFirst())
                buffer = []
            } else {
                buffer.append(line)
            }
        }
        sections[current] = buffer.joined(separator: "\n")

        guard let memText = sections["mem"],
            let memTotal = UInt64(memText.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        var snapshot = Snapshot()
        snapshot.system.memTotalBytes = memTotal

        // vm_stat → 可用/空闲（页大小由输出头部声明，Apple Silicon 为 16384）
        if let vm = sections["vm"] {
            let pageSize = Int(firstCapture(in: vm, pattern: #"page size of (\d+) bytes"#) ?? "") ?? 16384
            var pages: [String: UInt64] = [:]
            for line in vm.split(whereSeparator: \.isNewline) {
                guard let m = regexMatch(String(line), pattern: #"^Pages ([A-Za-z][A-Za-z ]*?):\s+(\d+)\."#)
                else { continue }
                pages[m[1].trimmingCharacters(in: .whitespaces)] = UInt64(m[2]) ?? 0
            }
            let free = pages["free"] ?? 0
            let inactive = pages["inactive"] ?? 0
            let speculative = pages["speculative"] ?? 0
            let purgeable = pages["purgeable"] ?? 0
            let available = (free + inactive + speculative + purgeable) * UInt64(pageSize)
            snapshot.system.memFreeBytes = free * UInt64(pageSize)
            snapshot.system.memAvailableBytes = min(available, memTotal)
        }

        // swap
        if let swap = sections["swap"] {
            snapshot.system.swapTotalBytes = swapBytes(from: swap, key: "total")
            snapshot.system.swapFreeBytes = swapBytes(from: swap, key: "free")
        }

        // pressure level → memPressureAvg10
        if let pressure = sections["pressure"],
            let level = Int(pressure.trimmingCharacters(in: .whitespacesAndNewlines))
        {
            switch level {
            case 2: snapshot.system.memPressureAvg10 = 0.2
            case 3, 4: snapshot.system.memPressureAvg10 = 0.5
            default: snapshot.system.memPressureAvg10 = 0.0
            }
        }

        // GPU 利用率（Device Utilization % 是整体占用）
        if let gpu = sections["gpu"],
            let utilText = firstCapture(in: gpu, pattern: #""Device Utilization %"\s*=\s*([0-9.]+)"#),
            let util = Double(utilText)
        {
            snapshot.gpu.utilPct = util
        }
        // SMC 温度（Stats.app 自带 smc CLI，免 root；键组按 Stats 源码的 M4 映射）：
        //   CPU：Te05/Te09/Te0H/Te0S/Tp01/Tp05/Tp09/Tp0D/Tp0V/Tp0Y/Tp0b/Tp0e 均值
        //        （取存在的 10..120 键，行为与 Stats 的 TemperatureReader 一致）；
        //   GPU：Tg0* 传感器均值（M4 Max 实测 14 个，空闲 ~57–63°C）。
        if let smc = sections["smc"] {
            var temps: [String: Double] = [:]
            for line in smc.split(whereSeparator: \.isNewline) {
                guard let m = regexMatch(String(line), pattern: #"^\[([0-9A-Za-z]+)\]\s+([0-9.]+)"#),
                    let value = Double(m[2])
                else { continue }
                temps[m[1]] = value
            }
            let cpuKeys = ["Te05", "Te09", "Te0H", "Te0S", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"]
            let cpuValues = cpuKeys.compactMap { temps[$0] }.filter { $0 >= 10 && $0 <= 120 }
            if !cpuValues.isEmpty {
                snapshot.system.cpuTempC = cpuValues.reduce(0, +) / Double(cpuValues.count)
            }
            let gpuValues = temps.filter { $0.key.hasPrefix("Tg0") && $0.value >= 10 && $0.value <= 120 }.map(\.value)
            if !gpuValues.isEmpty {
                snapshot.gpu.tempC = gpuValues.reduce(0, +) / Double(gpuValues.count)
            }
        }
        snapshot.gpu.memTotalBytes = memTotal
        if let available = snapshot.system.memAvailableBytes {
            snapshot.gpu.memUsedBytes = memTotal > available ? memTotal - available : 0
        }
        return snapshot
    }

    private static func swapBytes(from text: String, key: String) -> UInt64? {
        guard let m = regexMatch(text, pattern: "\(key)\\s*=\\s*([0-9.]+)([KMGT])?"),
            let value = Double(m[1])
        else { return nil }
        let multiplier: Double
        switch m.count > 2 ? m[2] : "" {
        case "K": multiplier = 1024
        case "M": multiplier = 1024 * 1024
        case "G": multiplier = 1024 * 1024 * 1024
        case "T": multiplier = 1024 * 1024 * 1024 * 1024
        default: multiplier = 1
        }
        return UInt64(value * multiplier)
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let m = regexMatch(text, pattern: pattern), m.count > 1 else { return nil }
        return m[1]
    }

    /// 返回全部捕获组（[0] 为整段匹配）；无匹配/无捕获返回 nil。
    private static func regexMatch(_ text: String, pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let match = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length))
        else { return nil }
        return (0..<match.numberOfRanges).map { index in
            let range = match.range(at: index)
            return range.location == NSNotFound ? "" : ns.substring(with: range)
        }
    }
}
