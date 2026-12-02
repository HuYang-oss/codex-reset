import Foundation
import AppKit
import CoreGraphics

/// 观察交互式会话锁屏状态。仅用于「锁屏时不做 GUI 自动化」，
/// 不尝试解锁、不修改任何安全设置。
///
/// CGSSessionScreenIsLocked 与 com.apple.screenIsLocked 都不是公开 API 保证；
/// 因此 GUI 发送成功与否仍必须由本地回执确认。
@MainActor
final class ScreenLockMonitor {
    private var notificationLocked: Bool?
    private var observers: [NSObjectProtocol] = []
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        let center = DistributedNotificationCenter.default()
        for (event, locked) in [("com.apple.screenIsLocked", true),
                                ("com.apple.screenIsUnlocked", false)] {
            let token = center.addObserver(
                forName: Notification.Name(event), object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.notificationLocked = locked
                    self?.onChange()
                }
            }
            observers.append(token)
        }
    }

    var isLocked: Bool {
        Self.isSessionLocked(notificationLocked: notificationLocked)
    }

    nonisolated static func isSessionLocked(notificationLocked: Bool? = nil) -> Bool {
        // 没有 WindowServer 会话时 GUI 输入不安全。
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return true
        }
        if let locked = session["CGSSessionScreenIsLocked"] as? Bool, locked {
            return true
        }
        if notificationLocked == true { return true }
        if let onConsole = session["kCGSessionOnConsoleKey"] as? Bool, !onConsole {
            return true
        }
        return false
    }

    deinit {
        for token in observers {
            DistributedNotificationCenter.default().removeObserver(token)
        }
    }
}
