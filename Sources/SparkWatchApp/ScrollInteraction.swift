import Foundation
import SwiftUI

/// onScrollGeometryChange 的比较样本：只有偏移变了、内容高度没变才算用户在滚动。
/// 内容高度变化来自数据补拍；把它一起比较可以排除「补拍→clamp→误判滚动」的循环。
private struct ScrollGeometrySample: Equatable {
    var offsetY: CGFloat
    var contentHeight: CGFloat
}

extension View {
    /// 把滚动阶段接到 AppModel：滚动中暂缓 UI 刷新（采集/记账照常），手势停下时补上
    /// 最后一拍。macOS 15+ 用 SwiftUI 原生 ScrollPhase；更早的系统退回原样（仍享受账本
    /// off-main 的收益）。
    ///
    /// region 是逻辑滚动区域的标识：详情窗纵向 / 横向与主窗各自一条，用 Set 记账，
    /// 任一在滚就暂缓；区域消失（切页/关窗）时 onDisappear 移除自己，不会永久冻结。
    @ViewBuilder
    func scrollInteraction(model: AppModel, region: String) -> some View {
        if #available(macOS 15.0, *) {
            self
                .onScrollPhaseChange { _, newPhase in
                    let active = newPhase.isScrolling
                    if CommandLine.arguments.contains("--scroll-trace") {
                        FileHandle.standardError.write(Data("scroll-phase region=\(region) phase=\(newPhase) active=\(active)\n".utf8))
                    }
                    // 回调在主线程上同步到达：不建 Task，直接 assumeIsolated 调用。
                    MainActor.assumeIsolated { model.setScrolling(region, active: active) }
                }
                // 偏移真的变化才算滚动；即使阶段回调不触发也能暂停 UI。
                .onScrollGeometryChange(for: ScrollGeometrySample.self) { geometry in
                    ScrollGeometrySample(
                        offsetY: geometry.contentOffset.y,
                        contentHeight: geometry.contentSize.height
                    )
                } action: { oldValue, newValue in
                    guard oldValue.contentHeight == newValue.contentHeight,
                        abs(oldValue.offsetY - newValue.offsetY) > 0.5 else { return }
                    MainActor.assumeIsolated {
                        model.noteScrollActivity(region)
                    }
                }
                .onAppear {
                    Task { @MainActor in model.setScrolling(region, active: false) }
                }
                .onDisappear {
                    Task { @MainActor in model.setScrolling(region, active: false) }
                }
        } else {
            self
        }
    }
}
