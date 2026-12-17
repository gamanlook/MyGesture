import SwiftUI
import AppKit
import Combine
import ServiceManagement

/// 封裝 macOS 原生登入項目 API，以系統真實狀態作為開機自動啟動的單一事實來源
@MainActor
class LaunchAtLoginManager: ObservableObject {
    @Published private(set) var isEnabled = false
    @Published private(set) var requiresApproval = false

    // 記錄是否已完成首次預設註冊，確保之後「開者恆開、關者恆關」
    private let initializedKey = "hasInitializedLaunchAtLogin"

    init() {
        refreshStatus()
    }

    /// 首次啟動 App 時預設自動註冊一次開機自啟，之後完全尊重使用者設定
    func registerDefaultIfFirstLaunch() {
        if !UserDefaults.standard.bool(forKey: initializedKey) {
            UserDefaults.standard.set(true, forKey: initializedKey)
            if SMAppService.mainApp.status == .notRegistered {
                do {
                    try SMAppService.mainApp.register()
                } catch {
                    print("首次自動註冊開機啟動失敗: \(error.localizedDescription)")
                }
            }
        }
        refreshStatus()
    }

    /// 讀取 macOS 系統設定中的真實登入項目狀態
    func refreshStatus() {
        let status = SMAppService.mainApp.status
        isEnabled = (status == .enabled)
        requiresApproval = (status == .requiresApproval)
    }

    /// 切換開機自動啟動並以系統實際結果回填介面
    func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            print("更新開機自動啟動狀態失敗: \(error.localizedDescription)")
        }
        refreshStatus()
    }

    /// 系統要求核准時，直接開啟 macOS「系統設定 > 一般 > 登入項目」
    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    // 偏好設定視窗寬度的單一事實來源（高度由 SwiftUI 內容自動貼合 Hug）
    static let settingsWindowWidth: CGFloat = 450

    // 存放偏好設定視窗實例
    var settingsWindow: NSWindow?

    // 由 AppDelegate 統一持有核心管理器，確保不開視窗也能於背景運作
    let gestureManager = GestureManager()
    let launchAtLoginManager = LaunchAtLoginManager()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 1. 先檢查本次是否由 macOS 登入項目自動啟動（必須在啟動初期立即讀取 Apple Event）
        let isLaunchedAtLogin = checkIfLaunchedAtLogin()

        // 2. 首次安裝開啟時預設註冊開機自啟，之後維持使用者最後設定
        launchAtLoginManager.registerDefaultIfFirstLaunch()

        // 3. 背景立即檢查輔助使用權限並啟動手勢監聽，不依賴設定視窗開啟
        let hasPermission = gestureManager.refreshPermissionAndStartIfNeeded()

        // 若為系統登入自動啟動且已具備權限，補做一次冷開機觸控板連線穩定檢查
        if isLaunchedAtLogin && hasPermission {
            gestureManager.scheduleColdBootStabilization()
        }

        // 4. 單一核心開窗規則：手動開啟 App 或尚未開啟輔助使用權限時顯示視窗；
        //    系統登入自動啟動且已具備權限時，安靜常駐選單列不打擾
        if !isLaunchedAtLogin || !hasPermission {
            openSettingsWindow()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // 每次回到 App（例如剛從系統設定授權完回來）統一同步權限與登入項目狀態
        gestureManager.refreshPermissionAndStartIfNeeded()
        launchAtLoginManager.refreshStatus()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 任何時候雙擊 App 圖示，喚起偏好設定視窗
        openSettingsWindow()
        return true
    }

    /// 透過 macOS 啟動事件判斷目前是否為系統登入自動啟動
    private func checkIfLaunchedAtLogin() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEOpenApplication),
              let propData = event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData)) else {
            return false
        }
        return propData.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    @objc func openSettingsWindow() {
        // 1. 喚醒 App 並移至最上層
        NSApp.activate(ignoringOtherApps: true)

        // 2. 檢查視窗是否已存在
        if let window = settingsWindow {
            // 如果存在，直接將其移至最前面
            window.makeKeyAndOrderFront(nil)
        } else {
            // 如果不存在，則透過 NSHostingController 建立會自動貼合內容高度的 NSWindow
            let hostingController = NSHostingController(
                rootView: ContentView(
                    gestureManager: gestureManager,
                    launchAtLoginManager: launchAtLoginManager
                )
            )
            // 讓視窗自動依據 SwiftUI 內容的實際尺寸伸縮（類似 Figma 的垂直 Hug）
            hostingController.sizingOptions = .standardBounds

            let window = NSWindow(contentViewController: hostingController)
            window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            window.title = String(localized: "app_name")
            window.isReleasedWhenClosed = false // 關閉時不銷毀，以便下次快速開啟
            window.layoutIfNeeded() // 先依內容算出最終高度再置中
            window.center()

            self.settingsWindow = window
            window.makeKeyAndOrderFront(nil)
        }
    }
}

/// 獨立子視圖以正確觀察 GestureManager 權限變化，讓選單列即時反映授權狀態
private struct MenuBarContentView: View {
    @ObservedObject var gestureManager: GestureManager
    let openPreferences: () -> Void

    var body: some View {
        if !gestureManager.hasPermission {
            Button(action: openPreferences) {
                Label("menu_permission_required", systemImage: "exclamationmark.triangle")
            }

            Divider()
        }

        Button(action: openPreferences) {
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

@main
struct MyGestureApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        MenuBarExtra("app_name", systemImage: "hand.point.up.left.fill") {
            MenuBarContentView(
                gestureManager: appDelegate.gestureManager,
                openPreferences: { appDelegate.openSettingsWindow() }
            )
        }
    }
}
