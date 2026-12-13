import Foundation
import TetherKitCore
import TetherKitIPC

/// helper 的 XPC 服务实现。
///
/// ★ 线程模型 ★
///
///   XPC 的方法在连接自己的队列上被调用。凡是可能耗时的操作（启动会话要做 USB
///   握手、DHCP 要等租约）都**立刻派发到自己的串行队列并异步回复**，绝不在
///   XPC 队列上阻塞 —— 否则同一条连接上后续的状态轮询会被一起卡住，界面表现
///   成「整个卡死」。
///
///   会话生命周期与网卡配置各用一条串行队列：两者互不阻塞，但各自内部严格串行
///   （并发的 start/stop 或并发的 ipconfig 都是灾难）。状态查询不排队，直接打到
///   C 层 —— 那边的快照本来就是线程安全的。
final class HelperService: NSObject, TetherKitHelperProtocol {
    private let lifecycleQueue = DispatchQueue(label: "com.tetherkit.helper.lifecycle")
    private let networkQueue = DispatchQueue(label: "com.tetherkit.helper.network")

    /// 保护 session 与 notices。持有时间都极短，用普通锁足够。
    private let stateLock = NSLock()
    private let enumerationLock = NSLock()
    private var session: TetherKitSession?
    /// startSession 正在构造 / 握手中。这段窗口里 session 还没登记，但设备
    /// **已经**被本进程打开了 —— 枚举的占用判定必须把它算进去，否则字符串
    /// 读取会往握手中的控制端点再插一笔传输。
    private var sessionStarting = false
    /// 尚未被 App 取走的提示。
    private var pendingNotices: [String] = []

    /// 自动连接配置与状态。
    private var autoConnectConfig: AutoConnectConfiguration
    /// 用户手动点「断开」时记录当前在线的设备键，拔掉重插前不再自动重连。
    private var suppressedDeviceKeys: Set<String> = []
    /// 某台设备自动连接失败后的退避截止时间，避免坏状态高频重试。
    private var failedBackoffUntil: [String: Date] = [:]
    private var activeDeviceKey: String?
    private var usbMonitor: USBAttachMonitor?
    private var fallbackTimer: DispatchSourceTimer?

    override init() {
        self.autoConnectConfig = Self.loadAutoConnectConfig()
        super.init()
    }

    // MARK: - 不需要授权的探测接口

    func helperVersion(reply: @escaping (String) -> Void) {
        // 带上 XPC 接口修订号，让 App 能发现「helper 是升级前的旧版本」。
        reply(HelperConstants.encodeVersion(TetherKitLibrary.versionInfo.version))
    }

    func environment(reply: @escaping (Data?, String?) -> Void) {
        respond(with: TetherKitLibrary.checkEnvironment(), reply: reply)
    }

    func listDevices(reply: @escaping (Data?, String?) -> Void) {
        // 设备被本进程持有期间不读字符串描述符：读要 libusb_open，白白失败一遍，
        // 还会往正在握手的控制端点插传输。判定用「真的持有」而不是「session
        // 非 nil」—— failed / stopped 的死会话早就把 USB 拆干净了，把它们也算
        // 「占用」会让设备拔掉重插后一直读不到名字。
        // 跳过不会丢名字：C 层会回填上次成功读到的值（见 environment.cc）。
        let deviceHeld = stateLock.withLock { () -> Bool in
            if sessionStarting { return true }
            guard let session else { return false }
            switch session.status().runState {
            case .starting, .running, .stopping: return true
            case .idle, .stopped, .failed: return false
            }
        }
        do {
            let devices = try enumerateDevices(readStrings: !deviceHeld)
            respond(with: devices, reply: reply)
        } catch {
            reply(nil, error.localizedDescription)
        }
    }

    func sessionStatus(reply: @escaping (Data?, String?) -> Void) {
        let status = withState { $0?.status() } ?? .idle
        // 顺带把会话事件收进提示队列 —— 状态轮询本来就是每个刷新周期一次，
        // 搭车过来不用多一次 XPC 往返。
        if let notices = withState({ $0?.drainNotices() }), !notices.isEmpty {
            appendNotices(notices)
        }
        respond(with: status, reply: reply)
    }

    func queryNetwork(interface: String, reply: @escaping (Data?, String?) -> Void) {
        do {
            respond(with: try NetworkConfigurator.query(interface: interface), reply: reply)
        } catch {
            reply(nil, error.localizedDescription)
        }
    }

    func drainFeed(reply: @escaping (Data?) -> Void) {
        let drained = TetherKitLibrary.drainLogs()
        let notices = takeNotices()
        let feed = HelperFeed(logs: drained.entries, droppedLogs: drained.dropped, notices: notices)
        reply(try? JSONEncoder().encode(feed))
    }

    func setLanguage(_ rawValue: String, reply: @escaping () -> Void) {
        // 认不出来就保持原样。宁可继续用上一种语言，也不要因为 App 传了个新值
        // 就退回默认 —— 那会表现成「切了个语言，helper 的日志反而变回英文」。
        if let language = Language(rawValue: rawValue) {
            L10n.apply(language == .chinese ? .chinese : .english)
            TetherKitLibrary.setLanguage(language)
        }
        reply()
    }

    func autoConnectConfiguration(reply: @escaping (Data?, String?) -> Void) {
        let config = stateLock.withLock { autoConnectConfig }
        respond(with: config, reply: reply)
    }

    // MARK: - 需要授权的特权接口

    func setAutoConnectConfiguration(authorization: Data, configuration: Data,
                                     reply: @escaping (String?, Bool) -> Void) {
        guard let configuration = decode(AutoConnectConfiguration.self, from: configuration,
                                         reply: reply),
              authorize(authorization, reply: reply) else {
            return
        }
        if let message = NetworkValidator.validationMessage(for: configuration.networkConfiguration) {
            reply(message, false)
            return
        }

        do {
            try Self.saveAutoConnectConfig(configuration)
        } catch {
            reply(error.localizedDescription, false)
            return
        }

        stateLock.withLock {
            autoConnectConfig = configuration
            if configuration.enabled {
                suppressedDeviceKeys.removeAll()
                failedBackoffUntil.removeAll()
            }
        }
        if configuration.enabled {
            startAutoConnectMonitor()
        } else {
            stopAutoConnectMonitor()
        }
        reply(nil, false)
    }

    func startSession(authorization: Data, configuration: Data,
                      reply: @escaping (String?, Bool) -> Void) {
        guard let configuration = decode(SessionConfiguration.self, from: configuration, reply: reply),
              authorize(authorization, reply: reply) else {
            return
        }

        lifecycleQueue.async { [weak self] in
            guard let self else { return }

            self.stateLock.withLock {
                self.suppressedDeviceKeys.removeAll()
                self.failedBackoffUntil.removeAll()
            }

            // 已经彻底死掉（失败 / 已停）的旧会话不能挡住新的连接。
            //
            // 典型场景：设备被拔掉 → 保活连续失败 → 会话进入 failed。C++ 侧
            // 此时已经把 USB、网卡全部拆干净了，Swift 这层只剩一个壳 —— 但它
            // 非 nil。若只按「session != nil 就拒绝」，用户重插设备后永远
            // 连不上，只能重装 helper。这个坑真实踩过。
            if let existing = self.withState({ $0 }) {
                let state = existing.status().runState
                guard state == .failed || state == .stopped else {
                    reply(L(.helperSessionAlreadyRunning), false)
                    return
                }
                existing.stop()  // 幂等，只是保险
                self.stateLock.withLock {
                    self.session = nil
                    self.activeDeviceKey = nil
                }
            }

            // 从构造到 start() 返回的整个握手期间把「设备已被持有」亮出来，
            // 让并发到来的 listDevices 跳过字符串读取（见那边的说明）。
            self.stateLock.withLock { self.sessionStarting = true }
            defer { self.stateLock.withLock { self.sessionStarting = false } }
            do {
                let session = try TetherKitSession(configuration: configuration)
                try session.start()
                self.stateLock.withLock {
                    self.session = session
                    if configuration.busNumber != 0 || configuration.deviceAddress != 0 {
                        self.activeDeviceKey = "\(configuration.vendorID):\(configuration.productID):\(configuration.busNumber).\(configuration.deviceAddress)"
                    }
                }
                reply(nil, false)
            } catch {
                reply(error.localizedDescription, false)
            }
        }
    }

    func stopSession(authorization: Data, reply: @escaping (String?, Bool) -> Void) {
        guard authorize(authorization, reply: reply) else { return }

        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            // 先把 session 从状态里摘出来再停：停机要 join 控制线程、可能耗时
            // 数百毫秒，期间不该继续对外声称「会话在运行」。
            let (session, previousKey) = self.stateLock.withLock { () -> (TetherKitSession?, String?) in
                defer {
                    self.session = nil
                    self.activeDeviceKey = nil
                }
                return (self.session, self.activeDeviceKey)
            }
            session?.stop()

            // 记录当前仍插着的设备，避免手动「断开」后立刻被自动连接重新拉起。
            var suppressed = Set((try? self.enumerateDevices(readStrings: false))?.map(Self.deviceKey(for:)) ?? [])
            if let previousKey {
                suppressed.insert(previousKey)
            }
            self.stateLock.withLock {
                self.suppressedDeviceKeys.formUnion(suppressed)
            }

            self.appendNotices([L(.helperSessionStopped)])
            reply(nil, false)
        }
    }

    func applyNetwork(authorization: Data, interface: String, configuration: Data,
                      reply: @escaping (String?, Bool) -> Void) {
        guard let configuration = decode(NetworkConfiguration.self, from: configuration, reply: reply),
              authorize(authorization, reply: reply) else {
            return
        }
        // 界面已经校验过一遍，但 XPC 是任何本机进程都能连的，helper 必须自己再挡
        // 一道 —— 而且用的是同一份规则，不会出现两边判断不一致。
        if let message = NetworkValidator.validationMessage(for: configuration) {
            reply(message, false)
            return
        }

        // DHCP 会阻塞到拿到租约（库内部上限 10 秒），所以必须异步回复。
        networkQueue.async { [weak self] in
            do {
                try NetworkConfigurator.apply(configuration, to: interface)
                self?.appendNotices([L(.helperNetworkApplied, configuration.mode.displayName)])
                reply(nil, false)
            } catch {
                reply(error.localizedDescription, false)
            }
        }
    }

    // MARK: - 自动连接

    func startAutoConnectMonitor() {
        let shouldStart = stateLock.withLock {
            autoConnectConfig.enabled && usbMonitor == nil
        }
        guard shouldStart else { return }

        let monitor = USBAttachMonitor(
            onAttach: { [weak self] in
                self?.scheduleAutoConnectProbes(delaysMilliseconds: [0, 350, 1000])
            },
            onDetach: { [weak self] in
                self?.handleUSBDetach()
            })

        let timer = DispatchSource.makeTimerSource(queue: lifecycleQueue)
        timer.schedule(deadline: .now() + .seconds(5), repeating: .seconds(5))
        timer.setEventHandler { [weak self] in
            self?.attemptAutoConnect()
        }

        let installed = stateLock.withLock { () -> Bool in
            guard autoConnectConfig.enabled, usbMonitor == nil else { return false }
            usbMonitor = monitor
            fallbackTimer = timer
            return true
        }
        guard installed else {
            timer.cancel()
            return
        }

        monitor.start()
        timer.resume()

        // 启动时也立即探测一次（例如刚装完 helper 或重启时手机已经插着）。
        scheduleAutoConnectProbes(delaysMilliseconds: [0, 500])
    }

    private func stopAutoConnectMonitor() {
        let (monitor, timer) = stateLock.withLock { () -> (USBAttachMonitor?, DispatchSourceTimer?) in
            defer {
                self.usbMonitor = nil
                self.fallbackTimer = nil
            }
            return (self.usbMonitor, self.fallbackTimer)
        }
        timer?.cancel()
        monitor?.stop()
    }

    private func scheduleAutoConnectProbes(delaysMilliseconds: [Int]) {
        for delay in delaysMilliseconds {
            lifecycleQueue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                self?.attemptAutoConnect()
            }
        }
    }

    private func handleUSBDetach() {
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            let active = self.stateLock.withLock { () -> Bool in
                guard let session = self.session else { return false }
                let state = session.status().runState
                return state == .starting || state == .running || state == .stopping
            }
            guard !active else { return }

            let present = Set((try? self.enumerateDevices(readStrings: false))?.map(Self.deviceKey(for:)) ?? [])
            self.stateLock.withLock {
                self.suppressedDeviceKeys.formIntersection(present)
                self.failedBackoffUntil = self.failedBackoffUntil.filter { present.contains($0.key) }
            }
        }
    }

    private func attemptAutoConnect() {
        let config = stateLock.withLock { autoConnectConfig }
        guard config.enabled else { return }

        if let existing = withState({ $0 }) {
            let state = existing.status().runState
            guard state == .failed || state == .stopped else { return }
            existing.stop()
            stateLock.withLock {
                self.session = nil
                self.activeDeviceKey = nil
            }
        }

        let devices: [DeviceDescriptor]
        do {
            devices = try enumerateDevices(readStrings: true)
        } catch {
            return
        }

        let presentKeys = Set(devices.map(Self.deviceKey(for:)))
        let now = Date()
        let candidate: DeviceDescriptor? = stateLock.withLock {
            suppressedDeviceKeys.formIntersection(presentKeys)
            failedBackoffUntil = failedBackoffUntil.filter { presentKeys.contains($0.key) && $0.value > now }

            return devices.first { device in
                let key = Self.deviceKey(for: device)
                if suppressedDeviceKeys.contains(key) { return false }
                if let until = failedBackoffUntil[key], until > now { return false }
                return true
            }
        }

        guard let device = candidate else { return }
        let key = Self.deviceKey(for: device)

        let configuration = SessionConfiguration(
            vendorID: 0,
            productID: 0,
            busNumber: device.busNumber,
            deviceAddress: device.deviceAddress,
            mtu: config.mtu,
            adoptDeviceMAC: config.adoptDeviceMAC)

        stateLock.withLock { sessionStarting = true }
        defer { stateLock.withLock { sessionStarting = false } }

        do {
            let newSession = try TetherKitSession(configuration: configuration)
            try newSession.start()
            stateLock.withLock {
                self.session = newSession
                self.activeDeviceKey = key
            }
            let message = L(.helperAutoConnectStarted, device.displayName)
            appendNotices([message])
            writeToStandardError(message)

            let deviceName = device.displayName
            let networkConfig = config.networkConfiguration
            networkQueue.async { [weak self] in
                self?.applyAutoNetwork(for: newSession,
                                       deviceName: deviceName,
                                       configuration: networkConfig)
            }
        } catch {
            stateLock.withLock {
                self.failedBackoffUntil[key] = Date().addingTimeInterval(3)
            }
            let message = L(.helperAutoConnectFailed, error.localizedDescription)
            appendNotices([message])
            writeToStandardError(message)
        }
    }

    private func applyAutoNetwork(for targetSession: TetherKitSession,
                                  deviceName: String,
                                  configuration: NetworkConfiguration) {
        var readyInterface: String?
        for _ in 0..<200 {
            let current = stateLock.withLock { self.session }
            guard current === targetSession else { return }

            let status = targetSession.status()
            if status.runState == .running, !status.systemInterface.isEmpty {
                readyInterface = status.systemInterface
                break
            }
            if status.runState == .failed || status.runState == .stopped || status.runState == .stopping {
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        guard let interface = readyInterface else { return }

        do {
            try NetworkConfigurator.apply(configuration, to: interface)
            let message = L(.helperNetworkApplied, configuration.mode.displayName)
            appendNotices([message])
            writeToStandardError(message)

            let state = try? NetworkConfigurator.query(interface: interface)
            let endpoint: String
            if let state, state.hasAddress, !state.address.isEmpty {
                endpoint = "\(interface) · \(state.address)"
            } else {
                endpoint = interface
            }
            UserNotificationSender.send(
                title: "TetherKit",
                message: L(.helperConnectedNotification, deviceName, endpoint))
        } catch {
            let message = L(.helperAutoNetworkFailed, error.localizedDescription)
            appendNotices([message])
            writeToStandardError(message)
        }
    }

    private func enumerateDevices(readStrings: Bool) throws -> [DeviceDescriptor] {
        try enumerationLock.withLock {
            try TetherKitLibrary.listDevices(readStrings: readStrings)
        }
    }

    private static func deviceKey(for device: DeviceDescriptor) -> String {
        "\(device.vendorID):\(device.productID):\(device.busNumber).\(device.deviceAddress)"
    }

    private static func loadAutoConnectConfig() -> AutoConnectConfiguration {
        let url = URL(fileURLWithPath: HelperConstants.autoConnectConfigPath)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(AutoConnectConfiguration.self, from: data) else {
            return .default
        }
        return decoded
    }

    private static func saveAutoConnectConfig(_ config: AutoConnectConfiguration) throws {
        let url = URL(fileURLWithPath: HelperConstants.autoConnectConfigPath)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(config)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - 停机清理

    /// 收到 SIGTERM（`launchctl bootout`）时调用。
    ///
    /// Swift 的 deinit 在进程被终止时不会跑，不主动停一下就会把 feth 网卡漏在
    /// 内核里。落盘登记能兜住 SIGKILL，但能优雅退出时还是该优雅退出 ——
    /// 那样连「下次启动清理」这一步都省了。
    func shutdown() {
        let (monitor, timer, activeSession) = stateLock.withLock {
            () -> (USBAttachMonitor?, DispatchSourceTimer?, TetherKitSession?) in
            defer {
                self.usbMonitor = nil
                self.fallbackTimer = nil
                self.session = nil
                self.activeDeviceKey = nil
            }
            return (self.usbMonitor, self.fallbackTimer, self.session)
        }
        timer?.cancel()
        monitor?.stop()
        activeSession?.stop()
    }

    // MARK: - 内部工具

    /// 复核授权；不通过时回复错误并把第二个参数置为 true，告诉 App
    /// 「这是授权问题，重新弹框再来一次也许就成了」。
    private func authorize(_ data: Data, reply: @escaping (String?, Bool) -> Void) -> Bool {
        do {
            try AuthorizationVerifier.verify(externalForm: data)
            return true
        } catch {
            reply(error.localizedDescription, true)
            return false
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data,
                                      reply: @escaping (String?, Bool) -> Void) -> T? {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            reply(L(.helperRequestDecodeFailed, error.localizedDescription), false)
            return nil
        }
    }

    private func respond<T: Encodable>(with value: T, reply: (Data?, String?) -> Void) {
        do {
            reply(try JSONEncoder().encode(value), nil)
        } catch {
            reply(nil, L(.helperReplyEncodeFailed, error.localizedDescription))
        }
    }

    private func withState<T>(_ body: (TetherKitSession?) -> T) -> T {
        stateLock.withLock { body(session) }
    }

    private func appendNotices(_ notices: [String]) {
        guard !notices.isEmpty else { return }
        stateLock.withLock {
            pendingNotices.append(contentsOf: notices)
            // 上限 200：App 若长时间不来取（比如被挂起），不该让它无限增长。
            if pendingNotices.count > 200 {
                pendingNotices.removeFirst(pendingNotices.count - 200)
            }
        }
    }

    private func takeNotices() -> [String] {
        stateLock.withLock {
            defer { pendingNotices.removeAll() }
            return pendingNotices
        }
    }
}

/// XPC 监听器代理。
final class HelperListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let service: HelperService

    init(service: HelperService) {
        self.service = service
    }

    func listener(_ listener: NSXPCListener,
                  shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // ★ 为什么这里无条件接受 ★
        //
        //   安全性不建立在「谁能连上」，而建立在「每次特权调用都要附带一份用户刚
        //   确认过的授权凭据」。这是刻意的选择：另一条路是校验调用方的代码签名
        //   （SMJobBless 的做法），但那依赖证书的 designated requirement，而源码
        //   分发下每台机器编出的 cdhash 都不同，写死的 DR 必然对不上。
        //
        //   对开源、源码分发的工具，凭据复核是更合适的模型：谁编译的都一样安全。
        connection.exportedInterface = NSXPCInterface(with: TetherKitHelperProtocol.self)
        connection.exportedObject = service
        connection.resume()
        return true
    }
}
