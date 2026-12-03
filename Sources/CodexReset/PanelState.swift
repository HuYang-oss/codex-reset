import SwiftUI

/// 菜单栏面板内部的轻量路由。选择对话不再新开窗口，而是在同一个 Popover 内切换。
@MainActor
final class PanelState: ObservableObject {
    enum Route: Equatable {
        case overview
        case chooser
    }

    @Published private(set) var route: Route = .overview

    func showOverview() {
        guard route != .overview else { return }
        route = .overview
    }

    func showChooser() {
        guard route != .chooser else { return }
        route = .chooser
    }
}

/// 面板尺寸只由路由和已选任务数决定，避免 SwiftUI 反复测量后产生跳动。
enum PanelLayout {
    static let width: CGFloat = 400

    static func height(route: PanelState.Route,
                       selectedCount: Int,
                       screenHeight: CGFloat) -> CGFloat {
        let available = max(120, screenHeight - 88)

        switch route {
        case .chooser:
            return min(448, available)
        case .overview:
            let rows = min(max(selectedCount, 0), 4)
            let content: CGFloat = rows == 0 ? 186 : 207 + CGFloat(rows) * RestDesign.taskRow
            return min(content, min(460, available))
        }
    }
}
