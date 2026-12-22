// 智慧實體滑鼠滾輪方向管理模組
// 透過 CGEventTap 僅攔截無手勢階段的實體滑鼠滾輪事件（不影響內建觸控板、外接巧控板與蘋果巧控滑鼠），
// 並自動追蹤 macOS 系統「自然捲動」設定，僅在系統開啟自然捲動時反轉垂直與水平滾輪，
// 使實體滑鼠永遠維持 Windows 傳統捲動方向；未啟用或無需反轉時完全卸載攔截器，維持零額外負擔。

import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import IOKit
import IOKit.hid
import Combine

/// 跨執行緒保存活躍 CGEventTap 參考的輕量橋樑（供非隔離 C 回呼於系統逾時停用時自動重啟）
nonisolated private final class ScrollTapBridge: @unchecked Sendable {
    static let shared = ScrollTapBridge()

    private let lock = NSLock()
    private var activeTap: CFMachPort?

    func setTap(_ tap: CFMachPort?) {
        lock.lock()
        activeTap = tap
        lock.unlock()
    }

    func reenableIfNeeded() {
        lock.lock()
        let tap = activeTap
        lock.unlock()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }
}

/// 全域 C 相容捲動事件攔截回呼（標註 nonisolated 以相容 Swift 6.2 預設 MainActor 隔離模式）
nonisolated private func mouseScrollEventCallback(
    _ proxy: CGEventTapProxy,
    _ type: CGEventType,
    _ event: CGEvent,
    _ userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        ScrollTapBridge.shared.reenableIfNeeded()
        return Unmanaged.passUnretained(event)
    }

    guard type == .scrollWheel else {
        return Unmanaged.passUnretained(event)
    }

    // 核心本質判斷：內建觸控板、外接巧控板與蘋果巧控滑鼠（Magic Mouse）皆具手勢或慣性階段；
    // 所有實體滾輪滑鼠（含未裝官方驅動的羅技飛輪滑鼠）皆無手勢階段（皆為 0）。
    let scrollPhase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
    let momentumPhase = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
    guard scrollPhase == 0 && momentumPhase == 0 else {
        return Unmanaged.passUnretained(event)
    }

    // 先完整讀出垂直（Axis1）與水平（Axis2）所有精度欄位，避免先寫入行數欄位導致系統覆蓋細部數值
    let lineY = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
    let lineX = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
    let pointY = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
    let pointX = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
    let fixedY = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
    let fixedX = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)

    // 依 macOS 安全順序寫回：先寫行數位移，再寫像素與定點位移，確保各類 App 捲動流暢不抖動
    event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -lineY)
    event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: -lineX)
    event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: -pointY)
    event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: -pointX)
    event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: -fixedY)
    event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: -fixedX)

    return Unmanaged.passUnretained(event)
}

/// 統一管理實體滑鼠傳統滾輪開關、系統自然捲動偵測與事件攔截器生命週期
@MainActor
final class MouseScrollManager: ObservableObject {
    static let enabledKey = "enableClassicMouseScroll"

    /// 使用者開關（預設關閉，避免默默改變既有習慣或與其他滑鼠軟體衝突）
    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            syncEventTapState()
        }
    }

    /// macOS 系統全域「自然捲動」即時狀態（預設為 true）
    @Published private(set) var isSystemNaturalScrollingEnabled: Bool

    /// 系統輔助使用／覆蓋系統防護授權狀態
    private var hasPermission: Bool = AXIsProcessTrusted()

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    /// 僅當使用者開啟本開關、但系統「自然捲動」為關閉時，顯示引導至系統觸控板設定的提示
    var shouldShowNaturalScrollingGuidance: Bool {
        isEnabled && !isSystemNaturalScrollingEnabled
    }

    /// 單一生效條件：已授權 ＋ 使用者開啟本功能 ＋ 系統自然捲動為開啟，三者同時滿足才掛載攔截器
    private var shouldIntercept: Bool {
        hasPermission && isEnabled && isSystemNaturalScrollingEnabled
    }

    init() {
        self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        self.isSystemNaturalScrollingEnabled = Self.readSystemNaturalScrolling()
        setupSystemObservers()
    }

    /// 同步最新系統授權與自然捲動設定，並依單一生效條件啟停攔截器
    func refreshState(hasPermission: Bool? = nil) {
        self.hasPermission = hasPermission ?? AXIsProcessTrusted()
        self.isSystemNaturalScrollingEnabled = Self.readSystemNaturalScrolling()
        syncEventTapState()
    }

    /// 智慧直達對應的系統「自然捲動」設定頁：
    /// 有接外接滑鼠時開「滑鼠」（首頁即有開關），未接滑鼠時開「觸控式軌跡板 > 捲動與縮放」
    func openScrollDirectionSettings() {
        let candidateURLs: [String]
        if Self.hasExternalMouseConnected() {
            candidateURLs = [
                "x-apple.systempreferences:com.apple.Mouse-Settings.extension",
                "x-apple.systempreferences:com.apple.preference.mouse"
            ]
        } else {
            candidateURLs = [
                "x-apple.systempreferences:com.apple.Trackpad-Settings.extension?ScrollAndZoom",
                "x-apple.systempreferences:com.apple.Trackpad-Settings.extension",
                "x-apple.systempreferences:com.apple.preference.trackpad"
            ]
        }

        for urlString in candidateURLs {
            if let url = URL(string: urlString), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    /// 透過唯讀 IOKit 系統登錄查詢是否接有外接滑鼠（不需額外輸入監控權限）
    private static func hasExternalMouseConnected() -> Bool {
        guard let matching = IOServiceMatching("IOHIDDevice") else { return false }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }

            let usagePage = IORegistryEntryCreateCFProperty(
                service, kIOHIDPrimaryUsagePageKey as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? Int
            let usage = IORegistryEntryCreateCFProperty(
                service, kIOHIDPrimaryUsageKey as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? Int

            guard usagePage == Int(kHIDPage_GenericDesktop),
                  usage == Int(kHIDUsage_GD_Mouse) else {
                continue
            }

            let isBuiltIn = IORegistryEntryCreateCFProperty(
                service, kIOHIDBuiltInKey as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? Bool ?? false
            if isBuiltIn { continue }

            let product = IORegistryEntryCreateCFProperty(
                service, kIOHIDProductKey as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? String ?? ""
            if product.localizedCaseInsensitiveContains("Trackpad") { continue }

            return true
        }
        return false
    }

    private func setupSystemObservers() {
        // 1. 即時監聽系統「自然捲動」開關變更廣播
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            forName: Notification.Name("SwipeScrollDirectionDidChangeNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refreshState()
            }
        }

        // 2. 系統睡眠喚醒後重建攔截器（若有啟用），防止喚醒後 Event Tap 失效
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.restartTapIfNeeded()
            }
        }
    }

    private func restartTapIfNeeded() {
        stopEventTap()
        refreshState()
    }

    private func syncEventTapState() {
        if shouldIntercept {
            startEventTap()
        } else {
            stopEventTap()
        }
    }

    private func startEventTap() {
        guard eventTap == nil else { return }

        let eventMask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: mouseScrollEventCallback,
            userInfo: nil
        ) else {
            return
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        eventTap = tap
        runLoopSource = source
        ScrollTapBridge.shared.setTap(tap)
    }

    private func stopEventTap() {
        ScrollTapBridge.shared.setTap(nil)

        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }

        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
    }

    /// 即時讀取 macOS 全域「自然捲動」偏好值（系統從未異動過時預設為 true）
    private static func readSystemNaturalScrolling() -> Bool {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        let value = CFPreferencesCopyAppValue(
            "com.apple.swipescrolldirection" as CFString,
            kCFPreferencesAnyApplication
        )
        return (value as? Bool) ?? true
    }
}
