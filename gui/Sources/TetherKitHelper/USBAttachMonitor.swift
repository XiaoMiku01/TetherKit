import Foundation
import IOKit

/// 监听 macOS USB 设备插拔事件（IOUSBHostDevice）。
///
/// 使用 IOKit 原生通知端口挂在专用串行队列上，无需轮询即可在毫秒级捕获设备接入与拔出。
final class USBAttachMonitor {
    private let queue = DispatchQueue(label: "com.tetherkit.helper.usb-monitor")
    private var notificationPort: IONotificationPortRef?
    private var attachIterator: io_iterator_t = 0
    private var detachIterator: io_iterator_t = 0

    private let onAttach: () -> Void
    private let onDetach: () -> Void

    init(onAttach: @escaping () -> Void, onDetach: @escaping () -> Void) {
        self.onAttach = onAttach
        self.onDetach = onDetach
    }

    deinit {
        stop()
    }

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    func stop() {
        queue.sync {
            if attachIterator != 0 {
                IOObjectRelease(attachIterator)
                attachIterator = 0
            }
            if detachIterator != 0 {
                IOObjectRelease(detachIterator)
                detachIterator = 0
            }
            if let port = notificationPort {
                IONotificationPortDestroy(port)
                notificationPort = nil
            }
        }
    }

    private func startOnQueue() {
        guard notificationPort == nil else { return }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, queue)
        notificationPort = port

        let selfPointer = Unmanaged.passUnretained(self).toOpaque()

        if let attachDict = IOServiceMatching("IOUSBHostDevice") {
            let status = IOServiceAddMatchingNotification(
                port,
                kIOFirstMatchNotification,
                attachDict,
                { refCon, iterator in
                    USBAttachMonitor.drain(iterator)
                    guard let refCon else { return }
                    let monitor = Unmanaged<USBAttachMonitor>.fromOpaque(refCon).takeUnretainedValue()
                    monitor.onAttach()
                },
                selfPointer,
                &attachIterator)
            if status == KERN_SUCCESS {
                Self.drain(attachIterator)
            }
        }

        if let detachDict = IOServiceMatching("IOUSBHostDevice") {
            let status = IOServiceAddMatchingNotification(
                port,
                kIOTerminatedNotification,
                detachDict,
                { refCon, iterator in
                    USBAttachMonitor.drain(iterator)
                    guard let refCon else { return }
                    let monitor = Unmanaged<USBAttachMonitor>.fromOpaque(refCon).takeUnretainedValue()
                    monitor.onDetach()
                },
                selfPointer,
                &detachIterator)
            if status == KERN_SUCCESS {
                Self.drain(detachIterator)
            }
        }
    }

    private static func drain(_ iterator: io_iterator_t) {
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            IOObjectRelease(service)
        }
    }
}
