import SwiftUI
import AppKit
import Combine
import ServiceManagement

/// 透過使用者層級 ~/Library/LaunchAgents 設定檔管理開機自動啟動，
/// 免受 Apple 官方開發者憑證限制，並以 plist 檔案存在與否作為單一事實來源
@MainActor
class LaunchAtLoginManager: ObservableObject {
    /// 登入自動啟動時帶入的命令列旗標，供 App 精準判斷應安靜常駐選單列
    static let launchAtLoginArgument = "--launched-at-login"

    @Published private(set) var isEnabled = false

    // 新版初始化旗標：確保首次安裝或自 v1.4.0 升級時補做一次預設開啟，之後維持「開者恆開、關者恆關」
    private let initializedKey = "hasInitializedLaunchAgentLogin"

    private var launchAgentLabel: String {
        Bundle.main.bundleIdentifier ?? "com.gamanlook.MyGesture"
    }

    private var launchAgentsDirectoryURL: URL {
        let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        return libraryURL.appendingPathComponent("LaunchAgents", isDirectory: true)
    }

    private var plistURL: URL {
        launchAgentsDirectoryURL.appendingPathComponent("\(launchAgentLabel).plist")
    }

    init() {
        refreshStatus()
    }

    /// 首次啟動 App 時預設啟用一次開機自啟，並清理舊版 SMAppService 殘留註冊避免重複啟動
    func registerDefaultIfFirstLaunch() {
        cleanupLegacySMAppServiceIfNeeded()

        if !UserDefaults.standard.bool(forKey: initializedKey) {
            UserDefaults.standard.set(true, forKey: initializedKey)
            if !FileManager.default.fileExists(atPath: plistURL.path) {
                setEnabled(true)
                return
            }
        }
        refreshStatus()
    }

    /// 讀取 LaunchAgents 設定檔真實存在狀態，若 App 曾移動位置則自動同步更新路徑
    func refreshStatus() {
        let exists = FileManager.default.fileExists(atPath: plistURL.path)
        if exists {
            syncBundlePathIfNeeded()
        }
        isEnabled = FileManager.default.fileExists(atPath: plistURL.path)
    }

    /// 寫入或刪除 LaunchAgents 設定檔，並以實際檔案狀態回填介面
    func setEnabled(_ enabled: Bool) {
        cleanupLegacySMAppServiceIfNeeded()

        do {
            if enabled {
                try writeLaunchAgentPlist()
            } else if FileManager.default.fileExists(atPath: plistURL.path) {
                try FileManager.default.removeItem(at: plistURL)
            }
        } catch {
            print("更新開機自動啟動設定失敗: \(error.localizedDescription)")
        }

        isEnabled = FileManager.default.fileExists(atPath: plistURL.path)
    }

    /// 建立標準 LaunchAgent plist：透過系統 open 指令喚起 App 並帶入靜默啟動旗標
    private func writeLaunchAgentPlist() throws {
        try FileManager.default.createDirectory(
            at: launchAgentsDirectoryURL,
            withIntermediateDirectories: true
        )

        let plistContent: [String: Any] = [
            "Label": launchAgentLabel,
            "ProgramArguments": [
                "/usr/bin/open",
                "-a",
                Bundle.main.bundlePath,
                "--args",
                Self.launchAtLoginArgument
            ],
            "RunAtLoad": true,
            "AssociatedBundleIdentifiers": [launchAgentLabel]
        ]

        let data = try PropertyListSerialization.data(
            fromPropertyList: plistContent,
            format: .xml,
            options: 0
        )
        try data.write(to: plistURL, options: .atomic)
    }

    /// 若使用者事後將 MyGesture.app 移動到其他資料夾（例如從桌面拖進「應用程式」），自動同步修正 plist 內的路徑
    private func syncBundlePathIfNeeded() {
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let args = dict["ProgramArguments"] as? [String],
              args.count >= 3 else {
            return
        }

        let recordedPath = args[2]
        if recordedPath != Bundle.main.bundlePath {
            try? writeLaunchAgentPlist()
        }
    }

    /// 若舊版曾透過 SMAppService 註冊過登入項目，主動解除以免開機時重複啟動兩次
    private func cleanupLegacySMAppServiceIfNeeded() {
        if SMAppService.mainApp.status != .notRegistered {
            try? SMAppService.mainApp.unregister()
        }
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
    let mouseScrollManager = MouseScrollManager()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 1. 先檢查本次是否為系統登入自動啟動（包含 LaunchAgent 參數與手動登入項目 Apple Event）
        let isLaunchedAtLogin = checkIfLaunchedAtLogin()

        // 2. 首次安裝或自舊版升級時預設啟用開機自啟，之後維持使用者最後設定
        launchAtLoginManager.registerDefaultIfFirstLaunch()

        // 3. 背景立即檢查輔助使用權限並啟動手勢監聽與滑鼠滾輪管理，不依賴設定視窗開啟
        let hasPermission = gestureManager.refreshPermissionAndStartIfNeeded()
        mouseScrollManager.refreshState(hasPermission: hasPermission)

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
        // 每次回到 App（例如剛從系統設定授權或調整自然捲動回來）統一同步所有核心狀態
        let hasPermission = gestureManager.refreshPermissionAndStartIfNeeded()
        launchAtLoginManager.refreshStatus()
        mouseScrollManager.refreshState(hasPermission: hasPermission)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 任何時候雙擊 App 圖示，喚起偏好設定視窗
        openSettingsWindow()
        return true
    }

    /// 判斷本次啟動是否來自開機自動啟動（優先檢查 LaunchAgent 旗標，並相容系統手動加入的登入項目事件）
    private func checkIfLaunchedAtLogin() -> Bool {
        if CommandLine.arguments.contains(LaunchAtLoginManager.launchAtLoginArgument) {
            return true
        }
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
                    launchAtLoginManager: launchAtLoginManager,
                    mouseScrollManager: mouseScrollManager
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
