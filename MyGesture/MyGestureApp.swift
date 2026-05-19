import SwiftUI
import AppKit

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    
    // 準備一個變數來存放偏好設定視窗
    var settingsWindow: NSWindow?
    
    // 將 GestureManager 綁定到 AppDelegate 以維持生命週期
    let gestureManager = GestureManager()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // App 第一次啟動時，直接打開視窗
        openSettingsWindow()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 任何時候雙擊 App Icon，打開視窗
        openSettingsWindow()
        return true
    }
    
    @objc func openSettingsWindow() {
        // 1. 喚醒 App 並移至最上層
        NSApp.activate(ignoringOtherApps: true)
        
        // 2. 檢查視窗是否已存在
        if let window = settingsWindow {
            // 如果存在，直接將其移至最前面
            window.makeKeyAndOrderFront(nil)
        } else {
            // 如果不存在，則建立新的 NSWindow
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 450, height: 320),
                styleMask:[.titled, .closable, .miniaturizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = String(localized: "app_name")
            window.center()
            window.isReleasedWhenClosed = false // 關閉時不銷毀，以便下次快速開啟
            
            window.contentView = NSHostingView(rootView: ContentView(gestureManager: gestureManager))
            
            self.settingsWindow = window
            window.makeKeyAndOrderFront(nil)
        }
    }
}

@main
struct MyGestureApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        MenuBarExtra("app_name", systemImage: "hand.point.up.left.fill") {
            
            Button(action: {
                appDelegate.openSettingsWindow()
            }) {
                Label("menu_preferences", systemImage: "gearshape")
            }
            .keyboardShortcut(",", modifiers: .command)
            
            Divider()
            
            Button(action: {
                NSApplication.shared.terminate(nil)
            }) {
                Label("menu_quit", systemImage: "xmark.square")
            }
        }
    }
}
