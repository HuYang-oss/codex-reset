import AppKit

/// LSUIElement 菜单栏 App 不会自动获得 nib 主菜单；标准编辑快捷键
/// （⌘A/C/V/X/Z、⇧⌘Z）由 App 主菜单的 key equivalent 经 Responder Chain
/// 发送给当前 first responder。没有主菜单时，SwiftUI TextField 的右键菜单
/// 仍可粘贴，但 ⌘V/⌘A 不会被 AppKit 路由。
@MainActor
enum AppMainMenu {
    static var openSettingsHandler: (() -> Void)?
    static var closeWindowHandler: (() -> Void)?
    static var focusSearchHandler: (() -> Void)?

    private static let actionTarget = ActionTarget()

    private final class ActionTarget: NSObject {
        @objc func showSettings(_ sender: Any?) {
            Task { @MainActor in AppMainMenu.openSettingsHandler?() }
        }

        @objc func closeWindow(_ sender: Any?) {
            Task { @MainActor in AppMainMenu.closeWindowHandler?() }
        }

        @objc func findChat(_ sender: Any?) {
            Task { @MainActor in AppMainMenu.focusSearchHandler?() }
        }
    }

    static func install() {
        let mainMenu = NSMenu()
        mainMenu.autoenablesItems = true

        // Application menu
        let appItem = NSMenuItem()
        appItem.title = L("CodexReset", "CodexReset")
        let appMenu = NSMenu(title: L("CodexReset", "CodexReset"))
        appMenu.addItem(withTitle: L("关于 CodexReset", "About CodexReset"),
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(
            withTitle: L("设置…", "Settings…"),
            action: #selector(ActionTarget.showSettings(_:)),
            keyEquivalent: ","
        )
        settingsItem.target = actionTarget
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("隐藏 CodexReset", "Hide CodexReset"),
                        action: #selector(NSApplication.hide(_:)),
                        keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: L("隐藏其他", "Hide Others"),
                                         action: #selector(NSApplication.hideOtherApplications(_:)),
                                         keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: L("显示全部", "Show All"),
                        action: #selector(NSApplication.unhideAllApplications(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("退出 CodexReset", "Quit CodexReset"),
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // File menu
        let fileItem = NSMenuItem()
        fileItem.title = L("文件", "File")
        let fileMenu = NSMenu(title: L("文件", "File"))
        let closeItem = fileMenu.addItem(
            withTitle: L("关闭窗口", "Close Window"),
            action: #selector(ActionTarget.closeWindow(_:)),
            keyEquivalent: "w"
        )
        closeItem.target = actionTarget
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // Edit menu: actions target nil, so AppKit sends them down the
        // responder chain to the field editor of the focused text field.
        let editItem = NSMenuItem()
        editItem.title = L("编辑", "Edit")
        let editMenu = NSMenu(title: L("编辑", "Edit"))
        editMenu.autoenablesItems = true
        editMenu.addItem(withTitle: L("撤销", "Undo"),
                         action: Selector(("undo:")),
                         keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: L("重做", "Redo"),
                                    action: Selector(("redo:")),
                                    keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L("剪切", "Cut"),
                         action: Selector(("cut:")),
                         keyEquivalent: "x")
        editMenu.addItem(withTitle: L("拷贝", "Copy"),
                         action: Selector(("copy:")),
                         keyEquivalent: "c")
        editMenu.addItem(withTitle: L("粘贴", "Paste"),
                         action: Selector(("paste:")),
                         keyEquivalent: "v")
        editMenu.addItem(withTitle: L("删除", "Delete"),
                         action: Selector(("delete:")),
                         keyEquivalent: "")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L("全选", "Select All"),
                         action: Selector(("selectAll:")),
                         keyEquivalent: "a")
        editMenu.addItem(.separator())
        let findItem = editMenu.addItem(
            withTitle: L("查找对话", "Find Chat"),
            action: #selector(ActionTarget.findChat(_:)),
            keyEquivalent: "f"
        )
        findItem.target = actionTarget
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }
}
