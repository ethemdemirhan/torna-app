import AppKit
import Localization

/// Built by hand, because menus made by SwiftUI cannot change language while running.
@MainActor
enum MainMenu {
    static func make(_ text: Translator, target: AppDelegate) -> NSMenu {
        let app = menu(Brand.name, [
            item(text(.menuAbout, Brand.name), #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item(text(.menuSettings), #selector(AppDelegate.showSettings), ",", target: target),
            .separator(),
            item(text(.menuHide, Brand.name), #selector(NSApplication.hide(_:)), "h"),
            item(text(.menuHideOthers), #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item(text(.menuShowAll), #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item(text(.menuQuit, Brand.name), #selector(NSApplication.terminate(_:)), "q"),
        ])
        let file = menu(text(.menuFile), [
            item(text(.mainChoose), #selector(AppDelegate.chooseFiles), "o", target: target),
            item(text(.menuTools), #selector(AppDelegate.chooseFilesForTools), "o", [.command, .option], target: target),
            item(text(.menuActions), #selector(AppDelegate.chooseFilesForActions), "o", [.command, .shift], target: target),
            item(text(.statusOpen), #selector(AppDelegate.showMain), "0", target: target),
            item(text(.menuCloseWindow), #selector(NSWindow.performClose(_:)), "w"),
        ])
        let edit = menu(text(.menuEdit), [
            item(text(.menuUndo), Selector(("undo:")), "z"),
            item(text(.menuRedo), Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item(text(.menuCut), #selector(NSText.cut(_:)), "x"),
            item(text(.menuCopy), #selector(NSText.copy(_:)), "c"),
            item(text(.menuPaste), #selector(NSText.paste(_:)), "v"),
            item(text(.menuSelectAll), #selector(NSText.selectAll(_:)), "a"),
        ])
        let window = menu(text(.menuWindow), [
            item(text(.shelfTitle), #selector(AppDelegate.showShelf), "1", target: target),
            item(text(.libraryTitle), #selector(AppDelegate.showLibrary), "2", target: target),
            item(text(.menuShowLog), #selector(AppDelegate.showLog), "l", target: target),
            .separator(),
            item(text(.menuMinimize), #selector(NSWindow.performMiniaturize(_:)), "m"),
            item(text(.menuZoom), #selector(NSWindow.performZoom(_:))),
        ])
        let main = NSMenu()
        for submenu in [app, file, edit, window] {
            let holder = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            holder.submenu = submenu
            main.addItem(holder)
        }
        return main
    }

    static func makeStatus(_ text: Translator, target: AppDelegate) -> NSMenu {
        menu("", [
            item(text(.mainChoose), #selector(AppDelegate.chooseFiles), target: target),
            item(text(.menuTools), #selector(AppDelegate.chooseFilesForTools), target: target),
            item(text(.menuActions), #selector(AppDelegate.chooseFilesForActions), target: target),
            .separator(),
            item(text(.shelfTitle), #selector(AppDelegate.showShelf), target: target),
            item(text(.libraryTitle), #selector(AppDelegate.showLibrary), target: target),
            item(text(.statusOpen), #selector(AppDelegate.showMain), target: target),
            item(text(.menuSettings), #selector(AppDelegate.showSettings), target: target),
            .separator(),
            item(text(.menuQuit, Brand.name), #selector(NSApplication.terminate(_:))),
        ])
    }

    private static func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.items = items
        return menu
    }

    private static func item(
        _ title: String, _ action: Selector, _ key: String = "",
        _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        return item
    }
}
