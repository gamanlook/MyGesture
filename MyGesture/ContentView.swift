import SwiftUI
import AppKit
import OpenMultitouchSupport
import CoreGraphics
import ApplicationServices
import Combine // 確保 ObservableObject 協議正常運作

@MainActor
class GestureManager: ObservableObject {
    let manager = OMSManager.shared
    
    // 加上 @Published 確保編譯器自動合成 ObservableObject 需要的實作
    @Published var isListening = false
    
    var activeTouches:[Int32: OMSTouchData] = [:]
    var startPositions:[Int32: OMSPosition] = [:]
    var lastPositions:[Int32: OMSPosition] = [:] // 記錄手指最終位置
    var maxFingersInCurrentGesture = 0
    var gestureStartTime: Date? // 記錄手勢開始時間
    var startTimes:[Int32: Date] = [:] // 記錄每根手指落下的確切時間
    
    // 定義「手指必須有多同步」，例如 0.15 秒內所有的手指都要碰到觸控板，超過就算分開碰（兩隻手）
    let maxSyncDelay: TimeInterval = 0.15
    
    init() {
        Task {
            for await touches in manager.touchDataStream {
                for touch in touches {
                    processTouch(touch)
                }
            }
        }
        setupWakeListener() // 啟動睡眠狀態與解鎖的監聽器
    }
    
    func start() {
        manager.startListening()
        isListening = true
    }
    
    func restart() {
        manager.stopListening()
        isListening = false
        // 延遲兩秒等系統的觸控板硬體完全啟動後，再重新連線
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            self.manager.startListening()
            self.isListening = true
        }
    }
    
    func setupWakeListener() {
        let nc = NSWorkspace.shared.notificationCenter
        
        // 1. 監聽系統喚醒
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            // 確保在 MainActor 執行
            Task { @MainActor in
                self.restart()
            }
        }
        
        // 2. 監聽螢幕解鎖
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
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
    
    func processTouch(_ touch: OMSTouchData) {
        let state = touch.state
        let touchID = touch.id
        
        if state == .starting || state == .making {
            if activeTouches.isEmpty {
                gestureStartTime = Date() // 開始計時
            }
            activeTouches[touchID] = touch
            if startPositions[touchID] == nil {
                startPositions[touchID] = touch.position
                startTimes[touchID] = Date() // 記錄這根手指碰到的時間
            }
            lastPositions[touchID] = touch.position
            if activeTouches.count > maxFingersInCurrentGesture {
                maxFingersInCurrentGesture = activeTouches.count
            }
        }
        else if state == .touching || state == .lingering {
            activeTouches[touchID] = touch
            if startPositions[touchID] == nil {
                startPositions[touchID] = touch.position
                startTimes[touchID] = Date() // 記錄這根手指碰到的時間
            }
            lastPositions[touchID] = touch.position
            if activeTouches.count > maxFingersInCurrentGesture {
                maxFingersInCurrentGesture = activeTouches.count
            }
        }
        else if state == .breaking || state == .leaving || state == .notTouching {
            activeTouches.removeValue(forKey: touchID)
            lastPositions[touchID] = touch.position
            
            if activeTouches.isEmpty {
                let duration = Date().timeIntervalSince(gestureStartTime ?? Date())
                
                // 檢查這波手勢中，第一根手指跟最後一根手指落下的時間差
                let firstTouchTime = startTimes.values.min() ?? Date()
                let lastTouchTime = startTimes.values.max() ?? Date()
                let syncDelay = lastTouchTime.timeIntervalSince(firstTouchTime)
                
                // 判斷是否為「同步落下」的單手手勢
                let isSynchronized = syncDelay <= maxSyncDelay
                
                var maxMovement: Float = 0.0
                var swipedDownCount = 0
                
                for (id, startPos) in startPositions {
                    if let endPos = lastPositions[id] {
                        let deltaX = endPos.x - startPos.x
                        let deltaY = endPos.y - startPos.y
                        let movement = sqrt(deltaX*deltaX + deltaY*deltaY)
                        
                        if movement > maxMovement {
                            maxMovement = movement
                        }
                        
                        // Y 向下移動小於 -0.06 視為有效下滑
                        if deltaY < -0.06 {
                            swipedDownCount += 1
                        }
                    }
                }
                
                // 只有在手指是「同步落下」的情況下，才允許觸發手勢
                if isSynchronized {
                    if maxMovement < 0.02 { 
                        // 移動距離極小，判定為輕觸 (Tap)
                        if duration < 0.25 {
                            if maxFingersInCurrentGesture == 3 {
                                if isEnabled("enableMiddleClick") { simulateMiddleClick() }
                            } else if maxFingersInCurrentGesture == 4 {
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
                
                maxFingersInCurrentGesture = 0
                startPositions.removeAll()
                lastPositions.removeAll()
                startTimes.removeAll() // 清除落下時間紀錄
                gestureStartTime = nil // 清除計時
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
    @State var hasPermission = false
    
    @AppStorage("enableMiddleClick") var enableMiddleClick = true
    @AppStorage("enableEsc") var enableEsc = true
    @AppStorage("enableCmdW") var enableCmdW = true
    @AppStorage("enableMaximize") var enableMaximize = true
    
    var body: some View {
        Form {
            Section {
                if !hasPermission {
                    HStack {
                        Text("permission_required_message")
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("permission_open_settings") {
                            let options: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                            _ = AXIsProcessTrustedWithOptions(options)
                        }
                    }
                } else {
                    HStack {
                        Text("permission_status_label")
                        Spacer()
                        Text("permission_status_granted")
                            .foregroundColor(.secondary)
                    }
                }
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
        }
        .formStyle(.grouped)
        .frame(width: 450, height: 380)
        .navigationTitle("app_name")
        .onAppear {
            NSApp.activate(ignoringOtherApps: true) // 確保視窗顯示在最前面
            hasPermission = AXIsProcessTrusted()
            if hasPermission { gestureManager.start() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            let currentPermission = AXIsProcessTrusted()
            if currentPermission != hasPermission {
                hasPermission = currentPermission
                if hasPermission && !gestureManager.isListening {
                    gestureManager.start()
                }
            }
        }
    }
}
