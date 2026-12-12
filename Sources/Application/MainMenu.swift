import AppKit

/// The app's main menu: the system's standard menus for an app with no documents. It is in
/// the menu bar while one of the app's windows is open and the app is active (`Foreground`),
/// and it is what makes standard key equivalents such as Copy, Paste and Close work in the
/// app's windows at any time.
enum MainMenu {
    static func make(target: AnyObject, aboutAction: Selector, settingsAction: Selector) -> NSMenu {
        // No window of the app takes tabs or a full screen of its own, so the system adds
        // to the View menu none of its items for them ("Show Tab Bar", "Show All Tabs",
        // "Enter Full Screen"), which would do nothing here.
        NSWindow.allowsAutomaticWindowTabbing = false
        UserDefaults.standard.register(defaults: ["NSFullScreenMenuItemEverywhere": false])
        let mainMenu = NSMenu()

        let appMenu = NSMenu(title: LocalizedText.appName)
        appMenu.addItem(withTitle: String(localized: "About \(LocalizedText.appName)", comment: "A command of the app's menu that shows the app's name, version and copyright. The placeholder is the app's name as translated for the Finder; where your language gives the name another form here, write that form instead of the placeholder."), action: aboutAction, keyEquivalent: "").target = target
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: SystemString.settings.text, action: settingsAction, keyEquivalent: ",").target = target
        appMenu.addItem(.separator())
        let servicesMenu = NSMenu(title: SystemString.services.text)
        appMenu.addItem(withTitle: SystemString.services.text, action: nil, keyEquivalent: "").submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Hide \(LocalizedText.appName)", comment: "A command of the app's menu that hides the app's windows. The placeholder is the app's name as translated for the Finder; where your language gives the name another form here, write that form instead of the placeholder."), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: String(localized: "Hide Others", comment: "A command of the app's menu that hides the windows of every other app."), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: String(localized: "menu.showAll", defaultValue: "Show All", comment: "A command of the app's menu that shows the windows of every app that was hidden."), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Quit \(LocalizedText.appName)", comment: "A command of the app's menu that quits the app. The placeholder is the app's name as translated for the Finder; where your language gives the name another form here, write that form instead of the placeholder."), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let fileMenu = NSMenu(title: SystemString.file.text)
        fileMenu.addItem(withTitle: SystemString.closeWindow.text, action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let editMenu = NSMenu(title: String(localized: "Edit", comment: "The title of the Edit menu."))
        editMenu.addItem(withTitle: String(localized: "Undo", comment: "A command of the Edit menu."), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: String(localized: "Redo", comment: "A command of the Edit menu."), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: SystemString.cut.text, action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: SystemString.copy.text, action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: SystemString.paste.text, action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: SystemString.delete.text, action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: SystemString.selectAll.text, action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        // Settings answers these while it is the key window.
        let viewMenu = NSMenu(title: SystemString.view.text)
        viewMenu.addItem(withTitle: String(localized: "Back", comment: "A button or command that goes back to the view shown before: the back button of a page or of the Settings window, or the View menu’s command for Settings."), action: #selector(SettingsWindowController.goBack(_:)), keyEquivalent: "[")
        viewMenu.addItem(withTitle: String(localized: "Forward", comment: "A button or command that goes forward to the Settings pane shown after: the forward button of the Settings window, or the View menu’s command."), action: #selector(SettingsWindowController.goForward(_:)), keyEquivalent: "]")
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: SystemString.search.text, action: #selector(SettingsWindowController.focusSearch(_:)), keyEquivalent: "f")

        let windowMenu = NSMenu(title: SystemString.window.text)
        windowMenu.addItem(withTitle: SystemString.minimize.text, action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: String(localized: "menu.zoom", defaultValue: "Zoom", comment: "A command of the Window menu that makes the window fill the screen or returns it to its size."), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: SystemString.bringAllToFront.text, action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        // The system lists the open windows here.
        NSApp.windowsMenu = windowMenu

        // The system puts its search of the menus here.
        let helpMenu = NSMenu(title: SystemString.help.text)
        NSApp.helpMenu = helpMenu

        for menu in [appMenu, fileMenu, editMenu, viewMenu, windowMenu, helpMenu] {
            let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
            item.submenu = menu
            mainMenu.addItem(item)
        }
        return mainMenu
    }
}
