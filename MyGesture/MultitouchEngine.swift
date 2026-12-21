// 原生全裝置多點觸控橋接模組
// 透過動態載入系統內建 MultitouchSupport.framework 同時監聽所有已連線觸控裝置（內建觸控板、外接巧控板、巧控滑鼠），
// 並搭配 IOKit 監聽硬體熱插拔事件，確保連接任何滑鼠時觸控板手勢皆保持運作且零外部套件依賴。

import Foundation
import Darwin
import IOKit

/// 單一手指接觸點的正規化座標（範圍 0.0 ~ 1.0）
nonisolated struct TouchPosition: Sendable {
    let x: Float
    let y: Float
}

/// 單一手指的觸控狀態（對應 macOS MultitouchSupport 底層列舉值）
nonisolated enum TouchState: Int32, Sendable {
    case notTouching = 0
    case starting = 1
    case hovering = 2
    case making = 3
    case touching = 4
    case breaking = 5
    case lingering = 6
    case leaving = 7
}

/// 從底層 C 結構解析出來的不可變觸控點資料
nonisolated struct TouchPoint: Sendable {
    let id: Int32
    let state: TouchState
    let position: TouchPosition
}

/// 單一裝置送出的一幀完整觸控快照
nonisolated struct TouchFrame: Sendable {
    let deviceID: UInt
    let touches: [TouchPoint]
}

/// 封裝 macOS 私有 MultitouchSupport.framework 的動態符號載入
nonisolated private final class MultitouchFramework: @unchecked Sendable {
    typealias MTDeviceRef = UnsafeMutableRawPointer
    typealias MTContactCallback = @convention(c) (
        MTDeviceRef?,
        UnsafeRawPointer?,
        Int32,
        Double,
        Int32
    ) -> Int32

    private typealias CreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    private typealias RegisterCallbackFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
    private typealias UnregisterCallbackFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
    private typealias DeviceStartFn = @convention(c) (MTDeviceRef, Int32) -> Void
    private typealias DeviceStopFn = @convention(c) (MTDeviceRef) -> Void

    static let shared = MultitouchFramework()

    private let handle: UnsafeMutableRawPointer?
    private let createListFn: CreateListFn?
    private let registerCallbackFn: RegisterCallbackFn?
    private let unregisterCallbackFn: UnregisterCallbackFn?
    private let deviceStartFn: DeviceStartFn?
    private let deviceStopFn: DeviceStopFn?

    // 對應 Apple 64 位元 MTTouch C 結構的固定位元組大小與欄位偏移（不依賴 Swift struct 記憶體排列）
    static let touchStructStride = 96
    static let pathIndexOffset = 16
    static let stateOffset = 20
    static let normalizedXOffset = 32
    static let normalizedYOffset = 36

    private init() {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_LAZY) else {
            self.handle = nil
            self.createListFn = nil
            self.registerCallbackFn = nil
            self.unregisterCallbackFn = nil
            self.deviceStartFn = nil
            self.deviceStopFn = nil
            return
        }
        self.handle = handle
        self.createListFn = dlsym(handle, "MTDeviceCreateList")
            .map { unsafeBitCast($0, to: CreateListFn.self) }
        self.registerCallbackFn = dlsym(handle, "MTRegisterContactFrameCallback")
            .map { unsafeBitCast($0, to: RegisterCallbackFn.self) }
        self.unregisterCallbackFn = dlsym(handle, "MTUnregisterContactFrameCallback")
            .map { unsafeBitCast($0, to: UnregisterCallbackFn.self) }
        self.deviceStartFn = dlsym(handle, "MTDeviceStart")
            .map { unsafeBitCast($0, to: DeviceStartFn.self) }
        self.deviceStopFn = dlsym(handle, "MTDeviceStop")
            .map { unsafeBitCast($0, to: DeviceStopFn.self) }
    }

    /// 取得系統目前所有已連線的多點觸控裝置陣列（由呼叫端持有 CFArray 以維持裝置生命週期）
    func copyDeviceList() -> CFArray? {
        createListFn?()?.takeRetainedValue()
    }

    func registerCallback(_ device: MTDeviceRef, _ callback: MTContactCallback) {
        registerCallbackFn?(device, callback)
    }

    func unregisterCallback(_ device: MTDeviceRef, _ callback: MTContactCallback) {
        unregisterCallbackFn?(device, callback)
    }

    func startDevice(_ device: MTDeviceRef) {
        deviceStartFn?(device, 0)
    }

    func stopDevice(_ device: MTDeviceRef) {
        deviceStopFn?(device)
    }
}

/// 執行緒安全的跨執行緒觸控串流橋樑（確保高頻 C 回呼嚴格依 FIFO 順序交付，不在每幀建立新 Task）
nonisolated private final class MultitouchCallbackBridge: @unchecked Sendable {
    static let shared = MultitouchCallbackBridge()

    private let lock = NSLock()
    private var continuation: AsyncStream<TouchFrame>.Continuation?

    func setContinuation(_ newContinuation: AsyncStream<TouchFrame>.Continuation?) {
        lock.lock()
        let previous = continuation
        continuation = newContinuation
        lock.unlock()
        previous?.finish()
    }

    func yield(_ frame: TouchFrame) {
        lock.lock()
        let current = continuation
        lock.unlock()
        current?.yield(frame)
    }
}

/// 全域 C 相容觸控回呼函式（必須標註 nonisolated 頂層 func，才可在預設 MainActor 模式下轉成 C 函式指標）
nonisolated private func multitouchContactCallback(
    _ device: MultitouchFramework.MTDeviceRef?,
    _ rawTouches: UnsafeRawPointer?,
    _ touchCount: Int32,
    _ timestamp: Double,
    _ frame: Int32
) -> Int32 {
    guard let device else { return 0 }
    let deviceID = UInt(bitPattern: device)
    let count = max(0, Int(touchCount))

    var parsedTouches: [TouchPoint] = []
    if let basePtr = rawTouches, count > 0 {
        parsedTouches.reserveCapacity(count)
        for index in 0..<count {
            let touchPtr = basePtr.advanced(by: index * MultitouchFramework.touchStructStride)
            let pathIndex = touchPtr.loadUnaligned(fromByteOffset: MultitouchFramework.pathIndexOffset, as: Int32.self)
            let rawState = touchPtr.loadUnaligned(fromByteOffset: MultitouchFramework.stateOffset, as: Int32.self)
            let posX = touchPtr.loadUnaligned(fromByteOffset: MultitouchFramework.normalizedXOffset, as: Float.self)
            let posY = touchPtr.loadUnaligned(fromByteOffset: MultitouchFramework.normalizedYOffset, as: Float.self)

            let state = TouchState(rawValue: rawState) ?? .notTouching
            parsedTouches.append(
                TouchPoint(
                    id: pathIndex,
                    state: state,
                    position: TouchPosition(x: posX, y: posY)
                )
            )
        }
    }

    MultitouchCallbackBridge.shared.yield(
        TouchFrame(deviceID: deviceID, touches: parsedTouches)
    )
    return 0
}

/// IOKit 多點觸控硬體熱插拔回呼（必須標註 nonisolated 頂層 func 以符合 C 函式指標規範）
nonisolated private func multitouchHotplugCallback(_ refCon: UnsafeMutableRawPointer?, _ iterator: io_iterator_t) {
    var hasChanges = false
    while case let service = IOIteratorNext(iterator), service != 0 {
        hasChanges = true
        IOObjectRelease(service)
    }
    guard hasChanges, let refCon else { return }
    let engine = Unmanaged<MultitouchEngine>.fromOpaque(refCon).takeUnretainedValue()
    Task { @MainActor in
        engine.handleHardwareTopologyChange()
    }
}

/// 管理所有已連線多點觸控裝置的啟動、停止與熱插拔同步
@MainActor
final class MultitouchEngine {
    /// 保留目前正在監聽的 CFArray 參考，確保所有 MTDeviceRef 在停止前皆有效
    private var retainedDeviceList: CFArray?
    private var activeDevices: [MultitouchFramework.MTDeviceRef] = []

    /// IOKit 熱插拔監聽資源與串流消費任務
    private var notificationPort: IONotificationPortRef?
    private var addedIterator: io_iterator_t = 0
    private var removedIterator: io_iterator_t = 0
    private var hotplugDebounceTask: Task<Void, Never>?
    private var streamTask: Task<Void, Never>?

    /// 每次收到任意裝置觸控幀時通知上層
    var onTouchFrame: (@MainActor (TouchFrame) -> Void)?

    /// 裝置清單變更（例如藍牙滑鼠連線／斷線、休眠重連）並完成重整前通知上層清理殘留狀態
    var onDevicesReset: (@MainActor () -> Void)?

    private(set) var isListening = false

    /// 啟動全裝置多點觸控監聽與硬體熱插拔偵測
    func startListening() {
        guard !isListening else { return }

        let (stream, continuation) = AsyncStream.makeStream(of: TouchFrame.self)
        MultitouchCallbackBridge.shared.setContinuation(continuation)

        streamTask = Task { @MainActor [weak self] in
            for await frame in stream {
                guard let self else { break }
                self.onTouchFrame?(frame)
            }
        }

        attachAllConnectedDevices()
        startHotplugMonitoring()
        isListening = true
    }

    /// 停止所有裝置監聽並釋放熱插拔監聽資源
    func stopListening() {
        hotplugDebounceTask?.cancel()
        hotplugDebounceTask = nil

        stopHotplugMonitoring()
        detachAllDevices()
        MultitouchCallbackBridge.shared.setContinuation(nil)
        streamTask?.cancel()
        streamTask = nil
        isListening = false
    }

    /// 重新掃描並掛載目前所有已連線的多點觸控裝置
    func reloadDevices() {
        guard isListening else { return }
        detachAllDevices()
        onDevicesReset?()
        attachAllConnectedDevices()
    }

    /// 收到 IOKit 硬體增減通知時進行短暫去抖動，避免藍牙連線瞬間反覆重載
    fileprivate func handleHardwareTopologyChange() {
        guard isListening else { return }
        hotplugDebounceTask?.cancel()
        hotplugDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !Task.isCancelled, self.isListening else { return }
            self.reloadDevices()
        }
    }

    private func attachAllConnectedDevices() {
        guard let deviceList = MultitouchFramework.shared.copyDeviceList() else { return }
        let count = CFArrayGetCount(deviceList)
        guard count > 0 else { return }

        var devices: [MultitouchFramework.MTDeviceRef] = []
        devices.reserveCapacity(count)

        for index in 0..<count {
            guard let rawPtr = CFArrayGetValueAtIndex(deviceList, index) else { continue }
            let device = UnsafeMutableRawPointer(mutating: rawPtr)
            MultitouchFramework.shared.registerCallback(device, multitouchContactCallback)
            MultitouchFramework.shared.startDevice(device)
            devices.append(device)
        }

        retainedDeviceList = deviceList
        activeDevices = devices
    }

    private func detachAllDevices() {
        for device in activeDevices {
            MultitouchFramework.shared.unregisterCallback(device, multitouchContactCallback)
            MultitouchFramework.shared.stopDevice(device)
        }
        activeDevices.removeAll()
        retainedDeviceList = nil
    }

    private func startHotplugMonitoring() {
        guard notificationPort == nil else { return }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, .main)

        let refCon = Unmanaged.passUnretained(self).toOpaque()

        if let matchAdded = IOServiceMatching("AppleMultitouchDevice") {
            let status = IOServiceAddMatchingNotification(
                port,
                kIOFirstMatchNotification,
                matchAdded,
                multitouchHotplugCallback,
                refCon,
                &addedIterator
            )
            if status == KERN_SUCCESS {
                drainIterator(addedIterator)
            }
        }

        if let matchRemoved = IOServiceMatching("AppleMultitouchDevice") {
            let status = IOServiceAddMatchingNotification(
                port,
                kIOTerminatedNotification,
                matchRemoved,
                multitouchHotplugCallback,
                refCon,
                &removedIterator
            )
            if status == KERN_SUCCESS {
                drainIterator(removedIterator)
            }
        }

        notificationPort = port
    }

    private func stopHotplugMonitoring() {
        if addedIterator != 0 {
            IOObjectRelease(addedIterator)
            addedIterator = 0
        }
        if removedIterator != 0 {
            IOObjectRelease(removedIterator)
            removedIterator = 0
        }
        if let port = notificationPort {
            IONotificationPortDestroy(port)
            notificationPort = nil
        }
    }

    /// 初始註冊 IOKit 通知後必須先清空迭代器，才會正式開始監聽後續插拔事件
    private func drainIterator(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 {
            IOObjectRelease(service)
        }
    }
}
