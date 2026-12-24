import Foundation
import UserNotifications
import os.log

import SparkWatchCore

/// 沿触发式系统通知：菜单栏 ⚠（`HealthReport.alert`）之外的第二条腿。
///
/// 只在「未告警→告警」跳变沿推送（同一告警持续期间按 `repeatCooldown` 限频重提），
/// 恢复时推一条恢复通知；App 冷启动时若已处于告警态也推一条——刚打开监控就该知道
/// 盒子正热，而不是等下一次跳变。通知权限在首次运行时请求一次；用户拒绝后静默
/// 降级（菜单栏 ⚠ 与 popover 仍然完整），不重试弹窗。
///
/// 自检：以 `SPARKWATCH_TEST_ALERT=1` 启动时推一条测试通知，用于验证通道，
/// 不触碰任何阈值（`Health.swift` 的 GPU/热区规则保持原样）。
@MainActor
final class AlertNotifier {
    private struct Episode {
        var active = false
        var lastAlertPush = Date.distantPast
    }

    /// 同一告警持续期间的重复提醒间隔。
    private let repeatCooldown: TimeInterval = 600
    /// 恢复通知与上一条告警的最小间隔，过滤秒级抖动造成的告警/恢复风暴。
    private let recoveryMinGap: TimeInterval = 60

    private var episodes: [UUID: Episode] = [:]
    private var lastByNode: [UUID: HealthReport] = [:]
    private let log = Logger(subsystem: "com.yingzi.sparkwatch", category: "alert")

    init() {
        requestAuthorization()
        if ProcessInfo.processInfo.environment["SPARKWATCH_TEST_ALERT"] == "1" {
            push(title: "SparkWatch 通知自检", body: "通道测试：能看到这条说明系统通知已打通")
        }
    }

    /// 每个真实样本（`AppModel` 应用 snapshots 后）调用一次；demo/preview 路径不接。
    func observe(id: UUID, name: String, report: HealthReport) {
        let previous = lastByNode[id]
        lastByNode[id] = report
        var episode = episodes[id] ?? Episode()
        defer { episodes[id] = episode }
        let now = Date()

        if report.alert {
            guard !episode.active || now.timeIntervalSince(episode.lastAlertPush) >= repeatCooldown
            else { return }
            push(title: "\(name) ⚠ 健康告警", body: summary(of: report))
            episode.active = true
            episode.lastAlertPush = now
        } else if episode.active {
            episode.active = false
            guard now.timeIntervalSince(episode.lastAlertPush) >= recoveryMinGap else { return }
            push(title: "\(name) 已恢复", body: "上一条告警：\(previous.map { summary(of: $0) } ?? "-")")
        }
    }

    private func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            let logger = Logger(subsystem: "com.yingzi.sparkwatch", category: "alert")
            if let error {
                logger.error("通知授权失败: \(error.localizedDescription, privacy: .public)")
            } else {
                logger.notice("通知授权: \(granted)")
            }
        }
    }

    /// `reasons` 本身就是给人读的中文结论，取前两条足够定位。
    private func summary(of report: HealthReport) -> String {
        report.reasons.prefix(2).joined(separator: "；")
    }

    private func push(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        log.notice("推送: \(title, privacy: .public) | \(body, privacy: .public)")
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                Logger(subsystem: "com.yingzi.sparkwatch", category: "alert")
                    .error("通知投递失败: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
