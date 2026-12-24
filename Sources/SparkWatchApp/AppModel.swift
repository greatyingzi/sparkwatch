import AppKit
import Foundation
import SparkWatchCore

/// UI-facing state: snapshots plus the short history the sparklines need.
///
/// The collector is an actor and publishes on its own cadence; this model is the
/// single MainActor bridge so SwiftUI never touches actor state directly.
@MainActor
final class AppModel: ObservableObject {
    /// One minute of 1 Hz samples is plenty for a glance-level trend.
    private static let historyLength = 60

    struct History {
        var util: [Double] = []
        var memPct: [Double] = []
        var tps: [Double] = []
    }

    @Published private(set) var nodes: [NodeSnapshot] = []
    /// 沿触发式系统通知（菜单栏 ⚠ 之外的第二条腿），见 `AlertNotifier`。
    private let alertNotifier = AlertNotifier()
    @Published private(set) var history: [UUID: History] = [:]
    @Published var lastUpdate = Date()
    @Published var statusBarText = "DGX …"
    /// Coloured version of the same string, for the status item.
    @Published var statusBarAttributed = NSAttributedString(string: "DGX …")
    @Published private(set) var isPaused = false
    private var statusBarSettings = StatusBarSettings()
    /// node -> chosen inference source, mirrored from settings for the pickers.
    private var settingsSource: [UUID: InferenceSource] = [:]
    @Published private(set) var powerEstimate = PowerEstimate()
    /// Power display smoothing window in seconds (0 = raw). Mirrored for the
    /// tooltips, which explain what the shown number is a mean of.
    @Published private(set) var powerWindowSeconds: Double = 8
    /// Deployments spanning several machines. Rebuilt from the process tables on
    /// the slow channel, so this is a topology view, not a per-node guess.
    @Published private(set) var tasks: [ClusterTask] = []
    private var lastTaskRefresh = Date.distantPast
    /// Which palette to paint with. Mirrored from settings so the views can
    /// resolve tokens without re-reading the config file.
    @Published private(set) var theme: AppTheme = .system
    /// Hardware stream cadence, shown in the popover header. Kept here so the
    /// header states the real number instead of a hard-coded one.
    @Published private(set) var pollSeconds: Double = 2

    // MARK: - Time series
    //
    // The ledgers own the arithmetic; these are the mirrors SwiftUI reads. They
    // are refreshed once per tick rather than on demand, so a chart and a footer
    // can never disagree about the same instant.
    /// Preview and command-line instances may read the ledgers but must **not** write
    /// them. A render run used to load the shared file, add the couple of seconds it
    /// had collected and save that back — which is how the real machine's persisted
    /// history ended up looking threadbare.
    let ledgers: LedgerStore
    /// --data-dir 回放：非 nil 时账本从该目录加载，demo 播种跳过（别盖掉真数据），
    /// 且 demo 节点 id 重映射为账本里出现过的真实节点 id。
    let ledgerDirectory: URL?
    /// 一拍的全部账本派生值，**一次赋值**发布。原先是十个 @Published 逐个
    /// 赋值，每个都触发一次 objectWillChange；现在后台 actor 一次算好、这里一次
    /// 接住，SwiftUI 每个采样只失效一次。
    @Published private(set) var ledgerProjection = LedgerProjection()
    var energySnapshot: EnergyLedger.Snapshot? { ledgerProjection.energySnapshot }
    var hourlyWatts: [Double?] { ledgerProjection.hourlyWatts }
    var tokenTotals: TokenLedger.Totals { ledgerProjection.tokenTotals }
    var tokenRows: [TokenLedger.ModelRow] { ledgerProjection.tokenRows }
    /// 按本地日聚合的 token 分量账（14 天），最旧在前。hasData == false 的那天
    /// **没有任何记录**——页面把它画成小竖条：「没记录」不能被画成「测得为零」。
    var tokenDaily: [TokenLedger.DailyEntry] { ledgerProjection.tokenDaily }
    /// 按本地日聚合的能耗（31 天），最旧在前。kwh == nil ⇔ 那天无覆盖。
    var energyDaily: [EnergyLedger.DailyEntry] { ledgerProjection.energyDaily }
    /// 「按天」图当前选中的本地日（yyyy-MM-dd）。UI 可写（DailyBars 的 selection
    /// 经 setTokenDay/setEnergyDay 进来，那里会立即镜像一次详情）。
    @Published var selectedTokenDay: String?
    @Published var selectedEnergyDay: String?
    /// 选中日的详情镜像；未选中时为 nil。选中「今天」时每个刷新 tick 重算，
    /// 面板跟数据一样是活的。
    var tokenDayDetail: TokenDayDetail? { ledgerProjection.tokenDayDetail }
    var energyDayDetail: EnergyDayDetail? { ledgerProjection.energyDayDetail }
    var events: [WatchEvent] { ledgerProjection.events }
    /// Which window the token pages show. The ledger keeps 35 days, so this is a
    /// view choice rather than a data limit.
    @Published var tokenRange: TokenLedger.Range = .today
    /// The stored machine configs. Kept here so a page that needs an SSH user
    /// (benchmarks reaching a loopback-bound engine, shutting a machine down) does
    /// not have to re-read the settings file.
    @Published private(set) var nodeConfigs: [NodeConfig] = []

    let collector: ClusterCollector

    /// `readOnlyLedgers: true` keeps a preview/CLI run from writing the ledgers on disk
    /// (it still reads them) — see the note on `ledgers`.
    init(collector: ClusterCollector, readOnlyLedgers: Bool = false, ledgerDirectory: URL? = nil) {
        self.collector = collector
        self.ledgers = LedgerStore(readOnly: readOnlyLedgers, directory: ledgerDirectory)
        self.ledgerDirectory = ledgerDirectory
    }

    func start() async {
        let current = await collector.currentSettings()
        statusBarSettings = current.statusBar
        powerEstimate = current.powerEstimate
        powerWindowSeconds = current.powerWindowSeconds
        theme = current.appearance
        pollSeconds = current.sampleIntervalSeconds
        nodeConfigs = current.nodes
        settingsSource = Dictionary(
            uniqueKeysWithValues: current.nodes.map { ($0.id, $0.inferenceSource) }
        )
        await collector.start()
        tasks = await collector.refreshClusterTasks()
        lastTaskRefresh = Date()
        await refresh()
    }

    func setPaused(_ paused: Bool) async {
        guard paused != isPaused else { return }
        await togglePause()
    }

    func togglePause() async {
        if isPaused {
            await collector.resume()
            isPaused = false
        } else {
            await collector.pause()
            isPaused = true
        }
        await refresh()
    }

    /// Debug/preview only: render a fleet we do not own. Set by --demo-devices.
    private var demoNodes: [NodeSnapshot]?

    func useDemoData(nodeCount: Int) async {
        demoNodes = DemoData.snapshots(count: nodeCount)
        nodes = demoNodes ?? []
        // --data-dir 回放：把 demo 节点 id 换成账本里真实出现过的节点 id，
        // 否则机器详情页按 nodeID 取历史会对不上号（舰队级页面不受影响）。
        if ledgerDirectory != nil, !nodes.isEmpty {
            let fixtureIDs = await ledgers.knownNodeIDs()
            if !fixtureIDs.isEmpty {
                nodes = nodes.enumerated().map { index, node in
                    var remapped = node
                    remapped.id = fixtureIDs[index % fixtureIDs.count]
                    return remapped
                }
                demoNodes = nodes
            }
        }
        tasks = DemoData.tasks(for: nodes)
        lastUpdate = Date()
        seedHistory()
        // demo 机队需要**跨天**的账本，两张按天图与详情面板才有东西可画。
        // 只在只读实例里铺：预览/CLI 全是 readOnly（save() 直接返回），种子只活
        // 在内存；可写实例铺了就会随 save() 落盘，污染真实账本文件。
        // --data-dir 回放时跳过：真数据已经在账本里，别用合成种子盖掉。
        if ledgers.isReadOnly && ledgerDirectory == nil {
            await ledgers.seedDemoHistory(now: Date())
        }
        // demo 模式 refresh() 直接返回，镜像必须在这里补一次，页面才有数据。
        await mirrorLedgers()
    }

    /// CLI/preview only: force a palette without touching stored settings, so
    /// `--preview --theme oled` renders what the user would actually get.
    func overrideTheme(_ theme: AppTheme) {
        self.theme = theme
    }

    /// A flat history so sparklines render something meaningful in a still frame.
    private func seedHistory() {
        for node in nodes {
            var entry = History()
            let base = node.gpu.utilPct ?? 0
            entry.util = (0..<40).map { _ in min(100, max(0, base + Double.random(in: -12...12))) }
            entry.memPct = Array(repeating: node.gpu.memUsedPct ?? 0, count: 40)
            let tps = node.inference?.decodeTPS ?? 0
            entry.tps = (0..<40).map { _ in max(0, tps + Double.random(in: -3...3)) }
            history[node.id] = entry
        }
    }

    /// 上一次真正落到 UI 的样本戳（各节点 `updatedAt` 的最大值——它只在运行时
    /// 真正落了新样本/状态翻转时前进）与暂停态。
    ///
    /// 刷新定时器是 1 s 一拍，样本节奏却是 `pollSeconds`（默认 2 s）。不设闸的话，
    /// 每个样本的镜像聚合、状态栏、整个主窗重渲染都要做**两遍**，第二遍用的还是
    /// 同一份缓存数据——滚动时每秒被冻结一下、拖十字线时每秒顿一下
    /// （主人报「滚动卡顿、十字线迟滞」的主因），还把火花线 ring 按 1 Hz 重复采样。
    private var lastAppliedSampleStamp: Date?
    private var lastAppliedPaused = false

    // MARK: - 滚动期间暂停 UI 刷新
    //
    // 样本来自 dashboard 的 1 Hz 遥测流，所以「重拍」实际每秒一次。账本数学搬去
    // actor 后主线程还剩下一笔固定开销：整个详情窗 / 机器页的 SwiftUI 图重建
    // （sample 实测 idle 时约 27–40 ms/拍，足够在滚动惯性中丢帧）。滚动本身就是
    // 主线程上的连续手势，不能让 1 Hz 的重渲染插进来。
    //
    // 规则：滚动中照常采集、记账、持久化（数据一条不丢），但把 **UI 赋值** 延后；
    // 手势停下后只补一次最新快照。多个滚动区域（纵向 / 横向 / 主窗）用 Set 记账，
    // 任一区域在滚就暂缓；各自 onDisappear 会把自己的区域移除，避免卡死。
    private var scrollingRegions: Set<String> = []
    private var pendingSnapshots: [NodeSnapshot]?
    private var pendingTasks: [ClusterTask]?
    private var pendingPaused = false

    /// 图表 .task 等异步 UI 写入用它判断当前是否应暂缓落盘到画面。
    var scrollActive: Bool { !scrollingRegions.isEmpty }

    func setScrolling(_ region: String, active: Bool) {
        guard active != scrollingRegions.contains(region) else { return }
        if active {
            scrollingRegions.insert(region)
        } else {
            scrollingRegions.remove(region)
        }
        flushPendingAfterScroll()
    }

    // 滚动检测的第二条通路：onScrollGeometryChange 只在滚动真的改变内容偏移
    // 时触发（滚轮/触控板/惯性减速都算）。用它兜底 ScrollPhase：即使阶段回调
    // 不触发，也能从「偏移变化」知道自己正在滚动；250 ms 没有新偏移（手势停下
    // 或惯性结束）就补齐最后一拍。
    //
    // 关键约束：只有 contentSize 不变时的偏移变化才算滚动。数据补拍会让内容变高，
    // 此时 ScrollView 可能把偏移 clamp 一下——若不排除，会形成
    // 「补拍 → 内容变高 → 偏移 clamp → 又判定为滚动」的自锁循环。
    private var scrollLastActivity = Date.distantPast
    /// 只在滚动期间运行的一个 150 ms 检查 Timer（不是每个滚动事件建一个 Task）。
    /// 快速滑动 120 Hz 时每帧都 new Task+250 ms sleep 曾是额外的主线程开销；
    /// 现在每帧只更新日期 + Set 成员，空闲检查由单个 Timer 完成。
    private var scrollIdleTimer: Timer?

    func noteScrollActivity(_ region: String) {
        scrollingRegions.insert(region)
        scrollLastActivity = Date()
        if scrollIdleTimer == nil {
            // Timer 默认加在 default runloop mode；滚动进行时若 runloop 在
            // tracking mode，它会等手势结束回到 default 后再响——那正是空闲检查
            // 需要的时刻。
            scrollIdleTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.scrollIdleTick() }
            }
        }
    }

    private func scrollIdleTick() {
        guard Date().timeIntervalSince(scrollLastActivity) >= 0.25 else { return }
        scrollIdleTimer?.invalidate()
        scrollIdleTimer = nil
        finishScrolling()
    }

    private func finishScrolling() {
        scrollingRegions.removeAll()
        scrollLastActivity = .distantPast
        scrollIdleTimer?.invalidate()
        scrollIdleTimer = nil
        flushPendingAfterScroll()
    }

    /// 手势停下且缓冲区里有一拍没上屏 → 补一次（只一次，最新快照）。
    private func flushPendingAfterScroll() {
        guard scrollingRegions.isEmpty, let pending = pendingSnapshots else { return }
        let nextTasks = pendingTasks
        let nextPaused = pendingPaused
        pendingSnapshots = nil
        pendingTasks = nil
        pendingPaused = false
        Task { await self.applyPendingTick(pending, tasks: nextTasks, paused: nextPaused) }
    }

    func refresh() async {
        if demoNodes != nil { return }   // synthetic fleet: nothing to poll
        // Topology changes only when a deployment starts or stops, which the
        // slow channel sees; refreshing it every second would just re-persist
        // the same settings.
        // Refresh on the interval, and immediately while nothing has been
        // detected yet: the first slow probe lands a few seconds after launch
        // and waiting the full interval just delays the task banner for no
        // reason (the topology is derived from cached process tables, so an
        // extra pass is nearly free).
        // 不直接写 tasks：滚动期间 @Published 赋值本身就会触发整窗重绘，
        // 所以新版任务先随这一拍一起缓冲。
        var refreshedTasks: [ClusterTask]?
        if tasks.isEmpty || Date().timeIntervalSince(lastTaskRefresh) >= 15 {
            lastTaskRefresh = Date()
            refreshedTasks = await collector.refreshClusterTasks()
        }
        let snapshots = await collector.snapshots()
        // **样本闸门**：样本没推进、拓扑没刷新、暂停态没变 → 本拍没有任何新信息，
        // 定时器空转近乎零成本。登录/改名这类动作最多晚一个样本周期（≤ pollSeconds）出现。
        let stamp = snapshots.map { $0.updatedAt }.max()
        if refreshedTasks == nil, stamp == lastAppliedSampleStamp, isPaused == lastAppliedPaused { return }
        lastAppliedSampleStamp = stamp
        lastAppliedPaused = isPaused
        // Feed the time series from what the collector already produced — no extra
        // traffic on the boxes. This hop runs the whole ledger bookkeeping on the
        // ledger actor, not on the main thread. 滚动期间它也照常跑。
        await ledgers.record(nodes: snapshots, tasks: refreshedTasks ?? tasks, power: powerEstimate)
        // 持久化在本拍发布之后排队到账本 actor 上执行：编码 ~250 ms 不再挡
        // 下一拍的投影，也不占主线程。
        if !ledgers.isReadOnly {
            Task { await ledgers.persistIfDue() }
        }
        if scrollActive {
            // 只缓冲最新一拍；中间的旧拍没有必要补——读者看到的是最新数字。
            pendingSnapshots = snapshots
            pendingTasks = refreshedTasks
            pendingPaused = isPaused
            return
        }
        pendingSnapshots = nil
        pendingTasks = nil
        if let refreshedTasks { tasks = refreshedTasks }
        await applyTick(snapshots, paused: isPaused)
    }

    /// 把手势结束后缓冲的最后一拍送上屏（只赋值一次，避免补帧风暴）。
    private func applyPendingTick(_ snapshots: [NodeSnapshot], tasks nextTasks: [ClusterTask]?, paused: Bool) async {
        if let nextTasks { tasks = nextTasks }
        await applyTick(snapshots, paused: paused)
    }

    /// 一次 UI 落值：nodes / history / 账本镜像 / 状态栏。账本计算仍是 actor 的活。
    private func applyTick(_ snapshots: [NodeSnapshot], paused: Bool) async {
        nodes = snapshots
        lastUpdate = Date()
        // 账本镜像只在有页面真正展示它们时才算。状态栏、弹窗、详情窗口都不读
        // 能耗 / token / 活动账本；主窗没开时跳过这轮查询。预览/CLI 实例
        // (readOnly) 必须始终镜像，因为 harness 直接读这些属性做断言。
        if ledgers.isReadOnly || MainWindowManager.shared.isVisible {
            await mirrorLedgers()
        }
        for snapshot in snapshots {
            alertNotifier.observe(id: snapshot.id, name: snapshot.name, report: snapshot.health)
            var entry = history[snapshot.id] ?? History()
            if let util = snapshot.gpu.utilPct { entry.util.append(util) }
            if let pct = snapshot.gpu.memUsedPct { entry.memPct.append(pct) }
            entry.tps.append(snapshot.inference?.decodeTPS ?? 0)
            entry.util = entry.util.suffix(Self.historyLength)
            entry.memPct = entry.memPct.suffix(Self.historyLength)
            entry.tps = entry.tps.suffix(Self.historyLength)
            history[snapshot.id] = entry
        }
        if paused {
            statusBarText = "⏸ 已暂停"
            statusBarAttributed = NSAttributedString(
                string: "⏸ 已暂停",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]
            )
            return
        }
        statusBarText = Self.summary(
            for: snapshots, settings: statusBarSettings, powerEstimate: powerEstimate
        )
        statusBarAttributed = Self.attributedSummary(
            for: snapshots, settings: statusBarSettings, powerEstimate: powerEstimate
        )
    }

    func login(nodeID: UUID, username: String, password: String) async -> String? {
        let result = await collector.login(nodeID: nodeID, username: username, password: password)
        await refresh()
        if case let .failure(error) = result { return error.message }
        return nil
    }

    /// Set which inference service a machine shows (the scan proposes, the user
    /// decides), persist it, and rebuild that runtime.
    func setInferenceSource(nodeID: UUID, source: InferenceSource) async {
        var settings = await collector.currentSettings()
        guard let index = settings.nodes.firstIndex(where: { $0.id == nodeID }),
            settings.nodes[index].inferenceSource != source
        else { return }
        settings.nodes[index].inferenceSource = source
        settingsSource[nodeID] = source
        await apply(settings: settings)
    }

    /// The stored source choice for a machine (the picker's current value).
    func inferenceSource(for nodeID: UUID) -> InferenceSource {
        nodes.first { $0.id == nodeID }.map { _ in
            settingsSource[nodeID] ?? .auto
        } ?? .auto
    }

    func signedInUsername(nodeID: UUID) -> String? {
        SessionStore.username(for: nodeID)
    }

    /// Apply an edited configuration: rebuild the runtimes and drop history for
    /// nodes that no longer exist (otherwise a re-added node inherits the old
    /// sparkline).
    func apply(settings: AppSettings) async {
        let previousIDs = Set(nodes.map(\.id))
        statusBarSettings = settings.statusBar
        powerEstimate = settings.powerEstimate
        powerWindowSeconds = settings.powerWindowSeconds
        theme = settings.appearance
        pollSeconds = settings.sampleIntervalSeconds
        nodeConfigs = settings.nodes
        await collector.apply(settings: settings)
        tasks = await collector.refreshClusterTasks()
        lastTaskRefresh = Date()
        await refresh()
        let currentIDs = Set(nodes.map(\.id))
        for stale in previousIDs.subtracting(currentIDs) {
            history.removeValue(forKey: stale)
        }
    }

    func signOut(nodeID: UUID) async {
        await collector.signOut(nodeID: nodeID)
        await refresh()
    }

    // MARK: - Ledger access

    /// 屏上账本镜像。**全部计算都在 LedgerStore actor 上**，这里只是接住结果：
    /// 原来 10 个查询逐个跑在主线程（sample 实测 ~77 ms/拍），现在是后台 77 ms，
    /// 主线程一次赋值。
    func mirrorLedgers() async {
        let now = Date()
        let range = tokenRange
        let tokenDay = selectedTokenDay
        let energyDay = selectedEnergyDay
        ledgerProjection = await ledgers.projection(
            tokenRange: range, selectedTokenDay: tokenDay, selectedEnergyDay: energyDay,
            now: now
        )
    }

    /// 选中/取消某天（nil = 取消）。点柱后在后台立即镜像一次：不用等下一个刷新 tick，
    /// 主线程只挂起等待 actor 的结果。
    func setTokenDay(_ day: String?) async {
        guard day != selectedTokenDay else { return }
        selectedTokenDay = day
        await mirrorLedgers()
    }

    func setEnergyDay(_ day: String?) async {
        guard day != selectedEnergyDay else { return }
        selectedEnergyDay = day
        await mirrorLedgers()
    }

    func setTokenRange(_ range: TokenLedger.Range) async {
        guard range != tokenRange else { return }
        tokenRange = range
        await mirrorLedgers()
    }

    /// Recent GPU samples for one machine (CLI/preview diagnostics).
    func historyPoints(for nodeID: UUID, window: TimeInterval) async -> [GpuHistory.Point] {
        await ledgers.historyPoints(nodeID: nodeID, window: window, now: Date())
    }

    /// GPU 历史图的完整展示数据：后台完成 `historySpan / binned / movingAverage`。
    /// 视图在 `.task` 里 await 它，body 不再做计算。
    func chartSeries(for nodeID: UUID, requested: TimeInterval) async -> GpuChartSeries {
        await ledgers.chartSeries(nodeID: nodeID, requested: requested, now: Date())
    }

    /// 离屏预览 harness 预热的图表缓存（真机窗口不走这里，走 .task）。
    private var chartCache: [UUID: GpuChartSeries] = [:]
    func cachedChart(for nodeID: UUID, requested: TimeInterval) -> GpuChartSeries? {
        guard let cached = chartCache[nodeID], cached.requested == requested else { return nil }
        return cached
    }
    func warmChartCache(requested: TimeInterval = 1800) async {
        var cache: [UUID: GpuChartSeries] = [:]
        for node in nodes {
            cache[node.id] = await ledgers.chartSeries(
                nodeID: node.id, requested: requested, now: Date()
            )
        }
        chartCache = cache
    }

    /// Change the palette from anywhere (palette command, settings window).
    func setTheme(_ theme: AppTheme) async {
        var settings = await collector.currentSettings()
        guard settings.appearance != theme else { return }
        settings.appearance = theme
        await apply(settings: settings)
    }

    func noteAction(_ message: String, severity: WatchEvent.Severity = .info, kind: String, node: NodeSnapshot? = nil) async {
        await ledgers.note(message, severity: severity, kind: kind, node: node)
        await mirrorLedgers()
    }

    func saveLedgers() async {
        await ledgers.save(force: true)
    }

    /// The one-line glance. Every element is decided in `StatusBarText` (pure,
    /// unit-tested); this layer only injects the settings and colours the result.
    static func summary(
        for snapshots: [NodeSnapshot],
        settings: StatusBarSettings,
        powerEstimate: PowerEstimate = PowerEstimate()
    ) -> String {
        StatusBarText.text(for: snapshots, settings: settings, powerEstimate: powerEstimate)
    }

    static func segments(
        for snapshots: [NodeSnapshot],
        settings: StatusBarSettings,
        powerEstimate: PowerEstimate = PowerEstimate()
    ) -> [StatusSegment] {
        StatusBarText.segments(for: snapshots, settings: settings, powerEstimate: powerEstimate)
    }

    static func color(for tone: StatusTone) -> NSColor {
        switch tone {
        case .normal: .labelColor
        case .good: .systemGreen
        case .degraded: .systemOrange
        case .warning: .systemYellow
        case .critical: .systemRed
        }
    }

    /// Same content, with each segment coloured by its tone.
    static func attributedSummary(
        for snapshots: [NodeSnapshot],
        settings: StatusBarSettings,
        powerEstimate: PowerEstimate = PowerEstimate()
    ) -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let result = NSMutableAttributedString()
        let segments = StatusBarText.segments(
            for: snapshots, settings: settings, powerEstimate: powerEstimate
        )
        for (index, segment) in segments.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(
                    string: " ",
                    attributes: [.font: font, .foregroundColor: NSColor.labelColor]
                ))
            }
            result.append(NSAttributedString(
                string: segment.text,
                attributes: [.font: font, .foregroundColor: Self.color(for: segment.tone)]
            ))
        }
        return result
    }
}
