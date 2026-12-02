import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

enum GUISendError: Swift.Error, CustomStringConvertible {
    /// 预检失败，尚未输入任何内容。
    case preflight(String)
    /// 输入框已有用户草稿；拒绝覆盖/提交。
    case draft(String)
    /// 已经尝试输入但无法确认状态；调用方必须停止自动重发。
    case inputUncertain(String)

    var description: String {
        switch self {
        case .preflight(let message): return message
        case .draft(let message): return message
        case .inputUncertain(let message): return message
        }
    }
}

/// GUI 输入失败后的残留清理结果。
enum DraftCleanupResult: Equatable {
    /// 输入框内容精确等于本次输入，已清除。
    case cleared
    /// 输入框本来就是空的。
    case alreadyClean
    /// 输入框内容不是本次输入（可能是用户写的），未触碰。
    case userContentPresent
    /// 无法安全清理（不在前台/窗口不匹配/辅助功能不可用等）。
    case notAttempted(String)
}

/// 桌面端 GUI 发送事务（最后手段）：
/// 深链打开目标对话 → 校验前台窗口标题 → 找到唯一输入框 →
/// 确认输入框为空（有草稿就拒绝）→ 聚焦 → 粘贴 → 校验 → 回车。
/// 只在 app-server 明确未提交时调用；成功与否仍由本地回执确认。
@MainActor
enum GUIContinuation {
    static func sendContinue(threadId: String,
                             command: String,
                             expectedTitle: String,
                             desktopApp: CodexRuntime.DesktopApp,
                             onWillInput: () -> Void = {}) throws {
        guard ThreadID.isValid(threadId),
              let scheme = desktopApp.urlScheme,
              let url = URL(string: "\(scheme)://threads/\(threadId)") else {
            throw GUISendError.preflight("无效的线程 ID 或 deep link")
        }
        guard !ScreenLockMonitor.isSessionLocked() else {
            throw GUISendError.preflight("屏幕已锁定，未执行 GUI 输入")
        }
        guard AppleScriptAutomation.hasAccessibilityPermission() else {
            throw GUISendError.preflight("辅助功能未授权")
        }
        if #available(macOS 15.0, *), !CGPreflightPostEventAccess() {
            throw GUISendError.preflight("未授权发送事件权限（PostEvent）")
        }
        guard !expectedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GUISendError.preflight("目标对话标题为空")
        }
        guard let app = NSRunningApplication.runningApplications(
            withBundleIdentifier: desktopApp.bundleIdentifier
        ).first else {
            throw GUISendError.preflight("Codex 桌面 app 未运行")
        }

        // 如果目标对话已经在前台，不重新打开深链，也不打扰用户；
        // 先做一次只读草稿检查，有草稿立即拒绝（连窗口都不切换）。
        let alreadyFront = app.isActive && {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            guard let window = focusedWindow(root) else { return false }
            return ChatTitleIdentity.matches(
                windowTitle: string(window, kAXTitleAttribute), expected: expectedTitle
            )
        }()
        if alreadyFront {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            if let window = focusedWindow(root), let composer = uniqueComposer(window: window) {
                let value = try composerValue(composer)
                guard value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw GUISendError.draft("Codex 输入框已有未发送内容，已拒绝覆盖/提交")
                }
            }
        } else {
            guard NSWorkspace.shared.open(url) else {
                throw GUISendError.preflight("无法打开目标对话")
            }
            Thread.sleep(forTimeInterval: 2.0)
            app.activate(options: [.activateIgnoringOtherApps])
            let activateDeadline = Date().addingTimeInterval(2)
            while !app.isActive && Date() < activateDeadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
            guard app.isActive else {
                throw GUISendError.preflight("无法激活 Codex 桌面 app")
            }
        }

        let root = AXUIElementCreateApplication(app.processIdentifier)
        let window = try waitForTargetWindow(root: root, expectedTitle: expectedTitle)
        let windowFrame = frame(of: window) ?? .zero
        let composer = try waitForComposer(window: window, windowFrame: windowFrame)

        // 关键安全门槛：已有任何未发送草稿都拒绝，绝不覆盖或提交用户内容。
        let value = try composerValue(composer)
        guard value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GUISendError.draft("Codex 输入框已有未发送内容，已拒绝覆盖/提交")
        }

        try focus(composer: composer, root: root)
        try verifyFront(app: app, root: root, window: window, expectedTitle: expectedTitle,
                        afterInput: false)
        // 聚焦后再次确认，防止用户在等待期间输入。
        let afterFocus = try composerValue(composer)
        guard afterFocus.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GUISendError.draft("Codex 输入框出现未发送内容，已停止输入")
        }

        // 真正输入前落 claim；之后即使崩溃，重启也先核对再决定是否重发。
        onWillInput()

        let pasteboard = NSPasteboard.general
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]] = pasteboard.pasteboardItems?.map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        } ?? []
        defer {
            pasteboard.clearContents()
            let items = savedItems.map { contents -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in contents { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { pasteboard.writeObjects(items) }
        }
        pasteboard.clearContents()
        pasteboard.setString(command, forType: .string)

        try postKey(9, flags: .maskCommand) // Cmd+V
        Thread.sleep(forTimeInterval: 0.5)
        let pasted = (try? composerValue(composer)) ?? ""
        guard pasted.contains(command.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw GUISendError.inputUncertain("粘贴后未在输入框读到指令；不会盲按回车")
        }
        try verifyFront(app: app, root: root, window: window, expectedTitle: expectedTitle,
                        afterInput: true)
        do {
            try postKey(36, flags: []) // Return
        } catch {
            throw GUISendError.inputUncertain("无法发送回车；输入框可能已有内容")
        }
        Thread.sleep(forTimeInterval: 0.2)
    }

    /// 输入失败后的安全清理：只有在 Codex 位于前台、前台窗口确实是目标对话、
    /// 且输入框内容精确等于本次指令时，才 Cmd+A + Delete 清掉自己留下的残留。
    /// 任何条件不满足都保持原样，绝不触碰用户草稿或抢焦点。
    static func cleanupOwnedDraft(threadId: String,
                                  command: String,
                                  expectedTitle: String,
                                  desktopApp: CodexRuntime.DesktopApp) -> DraftCleanupResult {
        guard ThreadID.isValid(threadId) else {
            return .notAttempted("无效的线程 ID")
        }
        guard !ScreenLockMonitor.isSessionLocked() else {
            return .notAttempted("屏幕已锁定")
        }
        guard AppleScriptAutomation.hasAccessibilityPermission() else {
            return .notAttempted("辅助功能未授权")
        }
        guard let app = NSRunningApplication.runningApplications(
            withBundleIdentifier: desktopApp.bundleIdentifier
        ).first else {
            return .notAttempted("Codex 桌面端未运行")
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            return .notAttempted("Codex 不在前台")
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = focusedWindow(root) else {
            return .notAttempted("无法读取前台窗口")
        }
        let title = string(window, kAXTitleAttribute)
        guard ChatTitleIdentity.matches(windowTitle: title, expected: expectedTitle) else {
            return .notAttempted("前台窗口不是目标对话")
        }
        guard let composer = uniqueComposer(window: window) else {
            return .notAttempted("无法唯一定位输入框")
        }
        let value = (try? composerValue(composer)) ?? ""
        let current = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if current.isEmpty { return .alreadyClean }
        let expected = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expected.isEmpty, current == expected else {
            return .userContentPresent
        }
        do {
            try focus(composer: composer, root: root)
            try postKey(0, flags: .maskCommand) // Cmd+A
            try postKey(51, flags: [])          // Delete
            Thread.sleep(forTimeInterval: 0.25)
            let after = (try? composerValue(composer)) ?? ""
            return after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .cleared
                : .notAttempted("清除后输入框仍非空")
        } catch {
            return .notAttempted("清理失败：\(error)")
        }
    }

    /// 只读诊断：不做深链跳转、不点击、不输入，只报告当前前台窗口、
    /// 输入框数量和草稿是否存在（不输出草稿内容）。
    static func preflightReport() -> String {
        guard let desktop = CodexRuntime.discoverDesktopApp(),
              let app = NSRunningApplication.runningApplications(
                withBundleIdentifier: desktop.bundleIdentifier
              ).first else {
            return "desktop=not-running axTrusted=\(AXIsProcessTrusted())"
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = focusedWindow(root) else {
            return "desktop=\(app.bundleIdentifier ?? "?") window=none axTrusted=\(AXIsProcessTrusted())"
        }
        let windowFrame = frame(of: window) ?? .zero
        let title = string(window, kAXTitleAttribute)
        let candidates = scan(window, limit: 8000, seconds: 2).filter { element in
            isComposerCandidate(
                role: string(element, kAXRoleAttribute),
                enabled: (attr(element, kAXEnabledAttribute) as? Bool) ?? false,
                frame: frame(of: element) ?? .zero,
                windowFrame: windowFrame
            )
        }
        var lines = [
            "desktop=\(app.bundleIdentifier ?? "?")",
            "axTrusted=\(AXIsProcessTrusted())",
            "locked=\(ScreenLockMonitor.isSessionLocked())",
            "windowTitle=\(title.prefix(120))",
            "composers=\(candidates.count)"
        ]
        if candidates.count == 1 {
            let value = (try? composerValue(candidates[0])) ?? ""
            lines.append("valueLength=\(value.count)")
            lines.append("wouldRefuseDraft=\(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)")
        }
        return lines.joined(separator: "\n")
    }

    /// 判断 AX 元素是否像底部输入框：可编辑文本区域、宽度至少 40% 窗口、
    /// 位于窗口下半部且不出界。用于单元测试和运行时筛选。
    nonisolated static func isComposerCandidate(role: String,
                                                enabled: Bool,
                                                frame: CGRect,
                                                windowFrame: CGRect) -> Bool {
        guard role == kAXTextAreaRole, enabled else { return false }
        guard frame.width.isFinite, frame.height.isFinite,
              windowFrame.width > 0, windowFrame.height > 0 else { return false }
        guard frame.width >= max(200, windowFrame.width * 0.4),
              frame.height >= 24,
              frame.width <= windowFrame.width + 8,
              frame.height <= windowFrame.height * 0.5 else { return false }
        guard frame.midY >= windowFrame.midY else { return false }
        return windowFrame.insetBy(dx: -4, dy: -4).contains(CGRect(x: frame.midX, y: frame.midY,
                                                                  width: 1, height: 1))
    }

    // MARK: - AX 辅助

    private static func attr(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    private static func string(_ element: AXUIElement, _ name: String) -> String {
        (attr(element, name) as? String) ?? ""
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let p = attr(element, kAXPositionAttribute),
              let s = attr(element, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(),
              CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(p, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeBitCast(s, to: AXValue.self), .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func focusedWindow(_ root: AXUIElement) -> AXUIElement? {
        guard let value = attr(root, kAXFocusedWindowAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func scan(_ root: AXUIElement, limit: Int, seconds: TimeInterval) -> [AXUIElement] {
        var stack: [AXUIElement] = [root]
        var result: [AXUIElement] = []
        var seen = Set<CFHashCode>()
        let deadline = Date().addingTimeInterval(seconds)
        while let element = stack.popLast(), result.count < limit, Date() < deadline {
            let hash = CFHash(element)
            guard seen.insert(hash).inserted else { continue }
            result.append(element)
            if let children = attr(element, kAXChildrenAttribute) as? [AXUIElement] {
                stack.append(contentsOf: children)
            }
        }
        return result
    }

    private static func waitForTargetWindow(root: AXUIElement, expectedTitle: String) throws -> AXUIElement {
        let deadline = Date().addingTimeInterval(6)
        var lastTitle = ""
        repeat {
            if let window = focusedWindow(root) {
                lastTitle = string(window, kAXTitleAttribute)
                if ChatTitleIdentity.matches(windowTitle: lastTitle, expected: expectedTitle) {
                    return window
                }
            }
            Thread.sleep(forTimeInterval: 0.5)
        } while Date() < deadline
        throw GUISendError.preflight("无法确认目标对话窗口（当前标题：\(lastTitle.prefix(120))）")
    }

    private static func waitForComposer(window: AXUIElement, windowFrame: CGRect) throws -> AXUIElement {
        let deadline = Date().addingTimeInterval(6)
        repeat {
            if let composer = uniqueComposer(window: window, windowFrame: windowFrame) {
                return composer
            }
            Thread.sleep(forTimeInterval: 0.5)
        } while Date() < deadline
        throw GUISendError.preflight("无法唯一定位输入框；未输入任何内容")
    }

    /// 唯一输入框（用于清理残留；不做等待）。
    private static func uniqueComposer(window: AXUIElement) -> AXUIElement? {
        let windowFrame = Self.frame(of: window) ?? .zero
        return uniqueComposer(window: window, windowFrame: windowFrame)
    }

    private static func uniqueComposer(window: AXUIElement, windowFrame: CGRect) -> AXUIElement? {
        guard windowFrame.width > 0, windowFrame.height > 0 else { return nil }
        let candidates = scan(window, limit: 8000, seconds: 2).filter { element in
            isComposerCandidate(
                role: string(element, kAXRoleAttribute),
                enabled: (attr(element, kAXEnabledAttribute) as? Bool) ?? false,
                frame: frame(of: element) ?? .zero,
                windowFrame: windowFrame
            )
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private static func composerValue(_ composer: AXUIElement) throws -> String {
        guard let value = attr(composer, kAXValueAttribute) as? String else {
            throw GUISendError.preflight("无法读取输入框内容；拒绝盲发")
        }
        return value
    }

    private static func focus(composer: AXUIElement, root: AXUIElement) throws {
        _ = AXUIElementSetAttributeValue(composer, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(composer, kAXPressAction as CFString)
        Thread.sleep(forTimeInterval: 0.3)
        guard let focusedValue = attr(root, kAXFocusedUIElementAttribute),
              CFGetTypeID(focusedValue) == AXUIElementGetTypeID() else {
            throw GUISendError.preflight("无法确认输入框焦点")
        }
        var node = unsafeBitCast(focusedValue, to: AXUIElement.self)
        for _ in 0..<6 {
            if CFEqual(node, composer) { return }
            guard let parent = attr(node, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            node = unsafeBitCast(parent, to: AXUIElement.self)
        }
        throw GUISendError.preflight("输入框未获得焦点；未输入任何内容")
    }

    private static func verifyFront(app: NSRunningApplication,
                                    root: AXUIElement,
                                    window: AXUIElement,
                                    expectedTitle: String,
                                    afterInput: Bool) throws {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        let sameWindow: Bool
        let title: String
        if let current = focusedWindow(root) {
            sameWindow = CFEqual(current, window)
            title = string(current, kAXTitleAttribute)
        } else {
            sameWindow = false
            title = ""
        }
        guard front, sameWindow,
              ChatTitleIdentity.matches(windowTitle: title, expected: expectedTitle) else {
            if afterInput {
                throw GUISendError.inputUncertain("输入后目标窗口/前台应用发生变化")
            }
            throw GUISendError.preflight("目标窗口/前台应用发生变化；未输入任何内容")
        }
    }

    private static func postKey(_ code: CGKeyCode, flags: CGEventFlags) throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
            throw GUISendError.preflight("无法创建键盘事件")
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
