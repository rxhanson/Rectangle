import CoreFoundation
import Foundation
import IOKit

// Dynamically resolve private MultitouchSupport symbols so missing APIs degrade gracefully.
final class TrackpadMultitouchAPI {
    typealias CreateList = @convention(c) () -> Unmanaged<CFMutableArray>?
    typealias Register = @convention(c) (MTDeviceRef?, MTContactCallbackFunction?) -> Void
    typealias Start = @convention(c) (MTDeviceRef?, Int32) -> Void
    typealias Stop = @convention(c) (MTDeviceRef?) -> Void

    static let shared = TrackpadMultitouchAPI()
    private let handle: UnsafeMutableRawPointer
    let createList: CreateList
    let register: Register
    let unregister: Register
    let start: Start
    let stop: Stop

    private init?() {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let create = dlsym(handle, "MTDeviceCreateList"),
              let register = dlsym(handle, "MTRegisterContactFrameCallback"),
              let unregister = dlsym(handle, "MTUnregisterContactFrameCallback"),
              let start = dlsym(handle, "MTDeviceStart"),
              let stop = dlsym(handle, "MTDeviceStop") else {
            dlclose(handle)
            return nil
        }
        self.handle = handle
        self.createList = unsafeBitCast(create, to: CreateList.self)
        self.register = unsafeBitCast(register, to: Register.self)
        self.unregister = unsafeBitCast(unregister, to: Register.self)
        self.start = unsafeBitCast(start, to: Start.self)
        self.stop = unsafeBitCast(stop, to: Stop.self)
    }
}

struct TrackpadPoint: Equatable, Sendable {
    var x: Double
    var y: Double

    static let zero = TrackpadPoint(x: 0, y: 0)
}

struct TrackpadTouch: Equatable, Sendable {
    var identifier: Int
    var position: TrackpadPoint
    var velocity: TrackpadPoint
    var fingerID: Int? = nil
    var handID: Int? = nil
    var size: Double? = nil
    var majorAxis: Double? = nil
}

struct TrackpadTouchFrame: Equatable, Sendable {
    var timestamp: Double
    var touches: [TrackpadTouch]
}

func centroid(of touches: [TrackpadTouch]) -> TrackpadPoint {
    guard !touches.isEmpty else { return .zero }
    let count = Double(touches.count)
    let sx = touches.reduce(0.0) { $0 + $1.position.x }
    let sy = touches.reduce(0.0) { $0 + $1.position.y }
    return TrackpadPoint(x: sx / count, y: sy / count)
}

protocol TrackpadTouchSource: AnyObject {
    var onContactFrame: ((TrackpadTouchFrame) -> Void)? { get set }
    var onDeviceOverlap: (() -> Void)? { get set }
    var onContactCount: ((Int) -> Void)? { get set }
    var deviceCount: Int { get }
    func start()
    func stop()
}

struct TrackpadDeviceSession {
    private var owner: UInt?
    private var waitingForLift = Set<UInt>()

    mutating func accepts(device: UInt, contacts: Int) -> Bool {
        if owner == device {
            if contacts == 0 { owner = nil }
            return true
        }
        if contacts == 0 {
            waitingForLift.remove(device)
            return false
        }
        guard owner == nil, waitingForLift.isEmpty else {
            waitingForLift.insert(device)
            return false
        }
        owner = device
        return true
    }
}

private let activeContactState: Int32 = 4
// MultitouchSupport's C callback takes no context pointer, so route through the active source.
private nonisolated(unsafe) var activeMultitouchSource: TrackpadMultitouchTouchSource?

private func multitouchContactCallback(
    device: MTDeviceRef?,
    touches: UnsafeMutablePointer<MTTouch>?,
    numTouches: Int32,
    timestamp: Double,
    frame: Int32
) -> Int32 {
    guard let source = activeMultitouchSource, let device else { return 0 }

    var contacts: [TrackpadTouch] = []
    contacts.reserveCapacity(Int(max(numTouches, 0)))

    if let touches {
        for i in 0..<Int(numTouches) {
            let t = touches[i]
            guard t.state == activeContactState else { continue }
            contacts.append(TrackpadTouch(
                identifier: Int(t.identifier),
                position: TrackpadPoint(x: Double(t.normalized.position.x), y: Double(t.normalized.position.y)),
                velocity: TrackpadPoint(x: Double(t.normalized.velocity.x), y: Double(t.normalized.velocity.y)),
                fingerID: Int(t.fingerID),
                handID: Int(t.handID),
                size: Double(t.size),
                majorAxis: Double(t.majorAxis)
            ))
        }
    }

    source.deliver(TrackpadTouchFrame(timestamp: timestamp, touches: contacts), device: UInt(bitPattern: device))
    return 0
}

final class TrackpadMultitouchTouchSource: TrackpadTouchSource, @unchecked Sendable {
    var onContactFrame: ((TrackpadTouchFrame) -> Void)?
    var onDeviceOverlap: (() -> Void)?
    var onContactCount: ((Int) -> Void)?

    private let lifecycleLock = NSLock()
    private let contactDeliveryLock = NSLock()
    private let stateLock = NSLock()
    private var devices: [MTDeviceRef] = []
    private var started = false
    private var deviceSession = TrackpadDeviceSession()
    private let synchronousContactCallbacks = DispatchGroup()
    private var acceptingFrames: Bool
    // Retain the CFArray backing the MTDeviceRef pointers until callbacks are unregistered.
    private var deviceList: CFArray?

    var deviceCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return devices.count
    }

    init(acceptingFrames: Bool = false) {
        self.acceptingFrames = acceptingFrames
        activeMultitouchSource = self
    }

    func start() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stateLock.lock()
        acceptingFrames = true
        if !started, let api = TrackpadMultitouchAPI.shared {
            started = true
            let enumerated = Self.enumerateDevices()
            deviceList = enumerated.list
            devices = enumerated.devices
            for device in devices {
                api.register(device, multitouchContactCallback)
                api.start(device, 0)
            }
        }
        stateLock.unlock()
    }

    func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stateLock.lock()
        acceptingFrames = false
        deviceSession = TrackpadDeviceSession()
        stateLock.unlock()

        synchronousContactCallbacks.wait()

        stateLock.lock()
        if started, let api = TrackpadMultitouchAPI.shared {
            for device in devices {
                api.stop(device)
                api.unregister(device, multitouchContactCallback)
            }
            devices = []
            deviceList = nil
            started = false
        }
        stateLock.unlock()
    }

    func deliver(_ frame: TrackpadTouchFrame, device: UInt = 0) {
        contactDeliveryLock.lock()
        defer { contactDeliveryLock.unlock() }

        stateLock.lock()
        guard acceptingFrames else {
            stateLock.unlock()
            return
        }
        let acceptsDevice = deviceSession.accepts(device: device, contacts: frame.touches.count)
        synchronousContactCallbacks.enter()
        stateLock.unlock()
        defer { synchronousContactCallbacks.leave() }

        guard acceptsDevice else {
            if !frame.touches.isEmpty { onDeviceOverlap?() }
            return
        }
        onContactCount?(frame.touches.count)
        onContactFrame?(frame)
    }

    private static func enumerateDevices() -> (list: CFArray?, devices: [MTDeviceRef]) {
        guard let list = TrackpadMultitouchAPI.shared?.createList()?.takeRetainedValue() else { return (nil, []) }
        let count = CFArrayGetCount(list)
        let devices = (0..<count).map { i in
            unsafeBitCast(CFArrayGetValueAtIndex(list, i), to: MTDeviceRef.self)
        }
        return (list, devices)
    }
}

final class TrackpadDeviceMonitor {
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var pendingChange = false
    private var generation: UInt = 0
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) { self.onChange = onChange }

    func start() {
        guard port == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        for notification in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(
                port,
                notification,
                IOServiceMatching("AppleMultitouchDevice"),
                { context, iterator in
                    guard let context else { return }
                    let monitor = Unmanaged<TrackpadDeviceMonitor>.fromOpaque(context).takeUnretainedValue()
                    if TrackpadDeviceMonitor.drain(iterator) { monitor.deviceChanged() }
                },
                Unmanaged.passUnretained(self).toOpaque(),
                &iterator
            )
            guard result == KERN_SUCCESS else {
                if iterator != 0 { IOObjectRelease(iterator) }
                stop()
                return
            }
            iterators.append(iterator)
            // Drain the initial IOKit iterator to arm future hotplug notifications.
            _ = Self.drain(iterator)
        }
    }

    func stop() {
        generation &+= 1
        pendingChange = false
        for iterator in iterators { IOObjectRelease(iterator) }
        iterators.removeAll()
        if let port { IONotificationPortDestroy(port) }
        port = nil
    }

    private static func drain(_ iterator: io_iterator_t) -> Bool {
        var found = false
        while case let device = IOIteratorNext(iterator), device != 0 {
            found = true
            IOObjectRelease(device)
        }
        return found
    }

    private func deviceChanged() {
        guard !pendingChange else { return }
        pendingChange = true
        let token = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.port != nil, self.generation == token else { return }
            self.pendingChange = false
            self.onChange()
        }
    }

    deinit { stop() }
}
