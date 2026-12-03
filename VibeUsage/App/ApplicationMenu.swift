import AppKit

@MainActor
struct ApplicationMenu {
    let main = NSMenu()
    private let services: NSMenu
    private let window: NSMenu
    private let help: NSMenu

    init(settingsTarget: AnyObject, language: String? = Bundle.main.preferredLocalizations.first) {
        func submenu(_ title: String, in parent: NSMenu) -> NSMenu {
            let menu = NSMenu(title: title)
            parent.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }

        // Match the app's effective language, which AppKit uses for the items it adds.
        let usesSimplifiedChinese = language == "zh-Hans"
        func title(_ english: String, _ chinese: String) -> String {
            usesSimplifiedChinese ? chinese : english
        }

        let name = AppConfig.displayName
        let app = submenu(name, in: main)
        app.addItem(withTitle: title("About \(name)", "关于 \(name)"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: title("Settings…", "设置…"), action: #selector(AppDelegate.showSettings(_:)), keyEquivalent: ",").target = settingsTarget
        app.addItem(.separator())
        services = submenu(title("Services", "服务"), in: app)
        app.addItem(.separator())
        app.addItem(withTitle: title("Hide \(name)", "隐藏 \(name)"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: title("Hide Others", "隐藏其他"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            .keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: title("Show All", "全部显示"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: title("Quit \(name)", "退出 \(name)"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = submenu(title("File", "文件"), in: main)
        file.addItem(withTitle: title("Close Window", "关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        // Leave editing actions untargeted so the active field editor handles them.
        let edit = submenu(title("Edit", "编辑"), in: main)
        edit.addItem(withTitle: title("Undo", "撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: title("Redo", "重做"), action: Selector(("redo:")), keyEquivalent: "z")
            .keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: title("Cut", "剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: title("Copy", "拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: title("Paste", "粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: title("Delete", "删除"), action: #selector(NSText.delete(_:)), keyEquivalent: "")
        edit.addItem(withTitle: title("Select All", "全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let view = submenu(title("View", "显示"), in: main)
        view.addItem(withTitle: title("Toggle Sidebar", "显示边栏"), action: #selector(NSSplitViewController.toggleSidebar(_:)), keyEquivalent: "s")
            .keyEquivalentModifierMask = [.command, .control]
        view.addItem(withTitle: title("Enter Full Screen", "进入全屏幕"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.command, .control]

        window = submenu(title("Window", "窗口"), in: main)
        window.addItem(withTitle: title("Minimize", "最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: title("Zoom", "缩放"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(withTitle: title("Bring All to Front", "前置全部窗口"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        help = submenu(title("Help", "帮助"), in: main)
        help.addItem(withTitle: title("\(name) Help", "\(name) 帮助"), action: #selector(NSApplication.showHelp(_:)), keyEquivalent: "?")
    }

    func install(in application: NSApplication) {
        application.mainMenu = main
        application.servicesMenu = services
        application.windowsMenu = window
        application.helpMenu = help
    }
}
