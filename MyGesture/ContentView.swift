import SwiftUI
import AppKit
import CoreGraphics
import ApplicationServices
import Combine // 確保 ObservableObject 協議正常運作

/// 單一多點觸控裝置的獨立手勢追蹤狀態，確保內建觸控板、外接巧控板與巧控滑鼠互不干擾
private struct DeviceGestureTracker {
    var activeTouches: [Int32: TouchPoint] = [:]
    var startPositions: [Int32: TouchPosition] = [:]
    var lastPositions: [Int32: TouchPosition] = [:] // 記錄手指最終位置
    var maxFingersInCurrentGesture = 0
    var gestureStartTime: Date? // 記錄手勢開始時間
    var startTimes: [Int32: Date] = [:] // 記錄每根手指落下的確切時間

    var hasActiveTouches: Bool {
        !activeTouches.isEmpty
    }

    mutating func reset() {
        activeTouches.removeAll()
        startPositions.removeAll()
        lastPositions.removeAll()
        startTimes.removeAll()
        maxFingersInCurrentGesture = 0
        gestureStartTime = nil
    }
}

@MainActor
class GestureManager: ObservableObject {
    private let engine = MultitouchEngine()

    // 由 GestureManager 統一持有權限與監聽狀態，作為全 App 的單一事實來源
    @Published var isListening = false
    @Published var hasPermission = AXIsProcessTrusted()

    // 依物理裝置識別碼各自隔離手勢狀態，防止不同裝置（如觸控板＋巧控滑鼠）同時接觸時互相干擾
    private var deviceTrackers: [UInt: DeviceGestureTracker] = [:]

    // 定義「手指必須有多同步」，例如 0.15 秒內所有的手指都要碰到觸控板，超過就算分開碰（兩隻手）
    let maxSyncDelay: TimeInterval = 0.15

    private var hasActiveTouchesAcrossDevices: Bool {
        deviceTrackers.values.contains { $0.hasActiveTouches }
    }

    init() {
        engine.onTouchFrame = { [weak self] frame in
            self?.processFrame(frame)
        }
        engine.onDevicesReset = { [weak self] in
            self?.deviceTrackers.removeAll()
        }
        setupWakeListener() // 啟動睡眠狀態與解鎖的監聽器
    }

    /// 冪等啟動全裝置監聽，避免重複建立連線
    func start() {
        guard !isListening else { return }
        engine.startListening()
        isListening = engine.isListening
    }

    /// 即時刷新系統輔助使用權限，若已授權則自動啟動手勢監聽
    @discardableResult
    func refreshPermissionAndStartIfNeeded() -> Bool {
        let trusted = AXIsProcessTrusted()
        hasPermission = trusted
        if trusted {
            start()
        }
        return trusted
    }

    /// 向系統登記權限請求並主動直達對應權限頁面（macOS 26 以下為輔助使用，macOS 27+ 為覆蓋系統與 App 防護）
    func openPermissionSettings() {
        let options: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options)

        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func restart(delay: TimeInterval = 2.0) {
        engine.stopListening()
        deviceTrackers.removeAll()
        isListening = false
        // 延遲等系統的觸控板硬體完全啟動後，再重新連線
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            self?.refreshPermissionAndStartIfNeeded()
        }
    }

    /// 系統開機自動啟動後，於短暫延遲補做一次快速重連，防止冷開機觸控板驅動尚未就緒
    func scheduleColdBootStabilization() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, !self.hasActiveTouchesAcrossDevices else { return }
            guard self.refreshPermissionAndStartIfNeeded() else { return }
            self.restart(delay: 0.1)
        }
    }

    func setupWakeListener() {
        let nc = NSWorkspace.shared.notificationCenter

        // 1. 監聽系統喚醒
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.restart()
            }
        }

        // 2. 監聽螢幕解鎖
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.restart()
            }
        }
    }

    // 讀取偏好設定的開關狀態
    func isEnabled(_ key: String) -> Bool {
        if UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(true, forKey: key) // 預設為開啟
        }
        return UserDefaults.standard.bool(forKey: key)
    }

    /// 處理單一裝置送來的一幀觸控資料
    private func processFrame(_ frame: TouchFrame) {
        if frame.touches.isEmpty {
            // 若硬體已回報無任何手指接觸，清理可能殘留的狀態以避免卡死
            if deviceTrackers[frame.deviceID]?.hasActiveTouches == true {
                deviceTrackers[frame.deviceID]?.reset()
            }
            return
        }

        var tracker = deviceTrackers[frame.deviceID] ?? DeviceGestureTracker()
        for touch in frame.touches {
            processTouch(touch, tracker: &tracker)
        }
        deviceTrackers[frame.deviceID] = tracker
    }

    private func processTouch(_ touch: TouchPoint, tracker: inout DeviceGestureTracker) {
        let state = touch.state
        let touchID = touch.id

        if state == .starting || state == .making {
            if tracker.activeTouches.isEmpty {
                tracker.gestureStartTime = Date() // 開始計時
            }
            tracker.activeTouches[touchID] = touch
            if tracker.startPositions[touchID] == nil {
                tracker.startPositions[touchID] = touch.position
                tracker.startTimes[touchID] = Date() // 記錄這根手指碰到的時間
            }
            tracker.lastPositions[touchID] = touch.position
            if tracker.activeTouches.count > tracker.maxFingersInCurrentGesture {
                tracker.maxFingersInCurrentGesture = tracker.activeTouches.count
            }
        }
        else if state == .touching || state == .lingering {
            tracker.activeTouches[touchID] = touch
            if tracker.startPositions[touchID] == nil {
                tracker.startPositions[touchID] = touch.position
                tracker.startTimes[touchID] = Date() // 記錄這根手指碰到的時間
            }
            tracker.lastPositions[touchID] = touch.position
            if tracker.activeTouches.count > tracker.maxFingersInCurrentGesture {
                tracker.maxFingersInCurrentGesture = tracker.activeTouches.count
            }
        }
        else if state == .breaking || state == .leaving || state == .notTouching {
            tracker.activeTouches.removeValue(forKey: touchID)
            tracker.lastPositions[touchID] = touch.position

            if tracker.activeTouches.isEmpty {
                let duration = Date().timeIntervalSince(tracker.gestureStartTime ?? Date())

                // 檢查這波手勢中，第一根手指跟最後一根手指落下的時間差
                let firstTouchTime = tracker.startTimes.values.min() ?? Date()
                let lastTouchTime = tracker.startTimes.values.max() ?? Date()
                let syncDelay = lastTouchTime.timeIntervalSince(firstTouchTime)

                // 判斷是否為「同步落下」的單手手勢
                let isSynchronized = syncDelay <= maxSyncDelay

                var maxMovement: Float = 0.0
                var swipedDownCount = 0

                for (id, startPos) in tracker.startPositions {
                    if let endPos = tracker.lastPositions[id] {
                        let deltaX = endPos.x - startPos.x
                        let deltaY = endPos.y - startPos.y
                        let movement = sqrt(deltaX * deltaX + deltaY * deltaY)

                        if movement > maxMovement {
                            maxMovement = movement
                        }

                        // Y 向下移動小於 -0.06 視為有效下滑
                        if deltaY < -0.06 {
                            swipedDownCount += 1
                        }
                    }
                }

                let maxFingers = tracker.maxFingersInCurrentGesture
                tracker.reset()

                // 只有在手指是「同步落下」的情況下，才允許觸發手勢
                if isSynchronized {
                    if maxMovement < 0.02 {
                        // 移動距離極小，判定為輕觸 (Tap)
                        if duration < 0.25 {
                            if maxFingers == 3 {
                                if isEnabled("enableMiddleClick") { simulateMiddleClick() }
                            } else if maxFingers == 4 {
                                if isEnabled("enableMaximize") { maximizeFocusedWindow() }
                            }
                        }
                    } else {
                        // 有明顯移動，判定為滑動 (Swipe)
                        // 檢查確實向下滑動的手指數量，並限制在 0.4 秒內完成
                        if duration < 0.4 {
                            if swipedDownCount == 4 {
                                if isEnabled("enableCmdW") { simulateCmdW() }
                            } else if swipedDownCount == 3 {
                                if isEnabled("enableEsc") { simulateEscKey() }
                            }
                        }
                    }
                }
            }
        }
    }
    
    // --- 動作實作區 ---
    func simulateMiddleClick() {
        guard let currentEvent = CGEvent(source: nil) else { return }
        let loc = currentEvent.location
        let src = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(mouseEventSource: src, mouseType: .otherMouseDown, mouseCursorPosition: loc, mouseButton: .center)
        let up = CGEvent(mouseEventSource: src, mouseType: .otherMouseUp, mouseCursorPosition: loc, mouseButton: .center)
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
    
    func simulateCmdW() {
        let src = CGEventSource(stateID: .hidSystemState)
        // virtualKey 13 is 'W'
        let down = CGEvent(keyboardEventSource: src, virtualKey: 13, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: 13, keyDown: false)
        
        // 加上 Command 鍵的作用
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
    
    func simulateEscKey() {
        let src = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: 0x35, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: 0x35, keyDown: false)
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
    
    func maximizeFocusedWindow() {
        let systemWideElement = AXUIElementCreateSystemWide()
        var focusedApp: CFTypeRef?
        AXUIElementCopyAttributeValue(systemWideElement, kAXFocusedApplicationAttribute as CFString, &focusedApp)
        guard let app = focusedApp else { return }
        
        var focusedWindow: CFTypeRef?
        AXUIElementCopyAttributeValue(app as! AXUIElement, kAXFocusedWindowAttribute as CFString, &focusedWindow)
        guard let window = focusedWindow else { return }
        let axWindow = window as! AXUIElement
        
        guard let screen = NSScreen.main else { return }
        let visibleFrame = screen.visibleFrame
        let screenHeight = screen.frame.height
        
        let cgY = screenHeight - visibleFrame.maxY
        var newPosition = CGPoint(x: visibleFrame.minX, y: cgY)
        var newSize = CGSize(width: visibleFrame.width, height: visibleFrame.height)
        
        guard let positionValue = AXValueCreate(.cgPoint, &newPosition),
              let sizeValue = AXValueCreate(.cgSize, &newSize) else { return }
        
        AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, positionValue)
        AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeValue)
    }
}

// --- 介面設計 ---
struct ContentView: View {
    @ObservedObject var gestureManager: GestureManager
    @ObservedObject var launchAtLoginManager: LaunchAtLoginManager
    @ObservedObject var mouseScrollManager: MouseScrollManager
    
    @AppStorage("enableMiddleClick") var enableMiddleClick = true
    @AppStorage("enableEsc") var enableEsc = true
    @AppStorage("enableCmdW") var enableCmdW = true
    @AppStorage("enableMaximize") var enableMaximize = true
    
    var body: some View {
        Form {
            Section {
                if !gestureManager.hasPermission {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("permission_required_message")
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button("permission_open_settings") {
                                gestureManager.openPermissionSettings()
                            }
                        }
                        Text("permission_reassurance_note")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    HStack {
                        Text("permission_status_label")
                        Spacer()
                        Text("permission_status_granted")
                            .foregroundColor(.secondary)
                    }
                }

                Toggle(isOn: Binding(
                    get: { launchAtLoginManager.isEnabled },
                    set: { launchAtLoginManager.setEnabled($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("launch_at_login_title")
                        Text("launch_at_login_desc")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                .toggleStyle(.switch)
            }
            
            Section {
                Toggle(isOn: $enableMiddleClick) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("gesture_3tap_title")
                        Text("gesture_3tap_desc")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                Toggle(isOn: $enableEsc) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("gesture_3swipe_down_title")
                        Text("gesture_3swipe_down_desc")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                Toggle(isOn: $enableMaximize) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("gesture_4tap_title")
                        Text("gesture_4tap_desc")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                Toggle(isOn: $enableCmdW) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("gesture_4swipe_down_title")
                        Text("gesture_4swipe_down_desc")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .toggleStyle(.switch)

            Section {
                Toggle(isOn: $mouseScrollManager.isEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("mouse_classic_scroll_title")
                        Text("mouse_classic_scroll_desc")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)

                if mouseScrollManager.shouldShowNaturalScrollingGuidance {
                    HStack(alignment: .center, spacing: 12) {
                        Text("mouse_natural_scroll_off_notice")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("mouse_open_system_settings") {
                            mouseScrollManager.openScrollDirectionSettings()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: AppDelegate.settingsWindowWidth)
        .fixedSize(horizontal: false, vertical: true)
        .navigationTitle("app_name")
        .onAppear {
            let hasPermission = gestureManager.refreshPermissionAndStartIfNeeded()
            launchAtLoginManager.refreshStatus()
            mouseScrollManager.refreshState(hasPermission: hasPermission)
        }
    }
}
