import Foundation
import CoreGraphics
import CoreVideo
import VideoToolbox
import CoreMedia
import Network
import AppKit
import os.log
import Shared
import VirtualDisplayBridge

// MARK: - Display Mode
enum DisplayMode: String {
    case extended = "extended" // iMac 独立副屏 (16:9 无黑边)
    case mirror   = "mirror"   // 克隆 MacBook 屏幕
}

private var currentDisplayMode: DisplayMode = .extended

// MARK: - App Delegate & Controller
class SenderAppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var controlWindow: NSWindow!
    var statusLabel: NSTextField!
    var infoLabel: NSTextField!
    var clientLabel: NSTextField!
    var modeSegment: NSSegmentedControl!
    var cursorCheckbox: NSButton!
    var toggleButton: NSButton!
    var isStreaming = true
    private var activityToken: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled],
            reason: "MacDisplay real-time display capture and streaming"
        )
        setupStatusItem()
        setupControlWindow()
        startServer()
        startCursorServer()
        startCursorTracking()

        if !CGPreflightScreenCaptureAccess() {
            print("Screen capture permission missing. Prompting user...")
            CGRequestScreenCaptureAccess()
            showPermissionRequiredUI()
        } else {
            startCapture()
            updateUI()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopCapture()
        VirtualDisplayManager.shared().destroyVirtualDisplay()
    }

    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = "🖥️"
            button.toolTip = "MacDisplay Sender"
        }
        let menu = NSMenu()
        let titleItem = NSMenuItem(title: "MacDisplay Sender: 运行中", action: nil, keyEquivalent: "")
        titleItem.tag = 100
        menu.addItem(titleItem)
        menu.addItem(NSMenuItem.separator())

        let extItem = NSMenuItem(title: "🖥️ 扩展屏模式 (iMac 独立副屏 16:9)", action: #selector(selectExtendedMode), keyEquivalent: "e")
        extItem.tag = 201
        menu.addItem(extItem)

        let mirItem = NSMenuItem(title: "🪞 镜像屏模式 (克隆 MacBook 桌面)", action: #selector(selectMirrorMode), keyEquivalent: "m")
        mirItem.tag = 202
        menu.addItem(mirItem)

        menu.addItem(NSMenuItem.separator())
        let curItem = NSMenuItem(title: "🖱️ 独立硬件光标 (超低延迟)", action: #selector(toggleHardwareCursor), keyEquivalent: "h")
        curItem.tag = 203
        curItem.state = hardwareCursorEnabled ? .on : .off
        menu.addItem(curItem)

        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "显示控制面板…", action: #selector(showWindow), keyEquivalent: "o"))
        menu.addItem(NSMenuItem(title: "暂停 / 继续投屏", action: #selector(toggleStreaming), keyEquivalent: "p"))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "退出 MacDisplay", action: #selector(quitApp), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    @objc func selectExtendedMode() {
        setMode(.extended)
    }

    @objc func selectMirrorMode() {
        setMode(.mirror)
    }

    @objc func toggleHardwareCursor() {
        setHardwareCursor(!hardwareCursorEnabled)
    }

    func setupControlWindow() {
        let frame = NSRect(x: 200, y: 300, width: 390, height: 292)
        controlWindow = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        controlWindow.title = "MacDisplay 投屏控制"
        controlWindow.isReleasedWhenClosed = false
        controlWindow.center()

        let cv = NSView(frame: controlWindow.contentView!.bounds)
        cv.autoresizingMask = [.width, .height]

        // Status badge
        statusLabel = NSTextField(labelWithString: "● 正在投屏 (HEVC 视网膜清晰 / 26Mbps)")
        statusLabel.textColor = .systemGreen
        statusLabel.font = .systemFont(ofSize: 15, weight: .bold)
        statusLabel.frame = NSRect(x: 20, y: 247, width: 350, height: 24)
        cv.addSubview(statusLabel)

        // Mode switch
        let modeTitle = NSTextField(labelWithString: "显示模式:")
        modeTitle.font = .systemFont(ofSize: 13, weight: .medium)
        modeTitle.frame = NSRect(x: 20, y: 210, width: 70, height: 22)
        cv.addSubview(modeTitle)

        modeSegment = NSSegmentedControl(labels: ["🖥️ 扩展屏 (独立副屏)", "🪞 镜像 (克隆屏)"],
                                         trackingMode: .selectOne,
                                         target: self,
                                         action: #selector(modeSegmentChanged(_:)))
        modeSegment.frame = NSRect(x: 95, y: 206, width: 275, height: 28)
        modeSegment.selectedSegment = (currentDisplayMode == .extended) ? 0 : 1
        cv.addSubview(modeSegment)

        // Details
        infoLabel = NSTextField(labelWithString: "分辨率: 2560×1440 (16:9 无黑边)\n编解码: HEVC (H.265 硬件加速 26Mbps)")
        infoLabel.textColor = .secondaryLabelColor
        infoLabel.font = .systemFont(ofSize: 12)
        infoLabel.frame = NSRect(x: 20, y: 150, width: 350, height: 42)
        cv.addSubview(infoLabel)

        // Hardware cursor toggle
        cursorCheckbox = NSButton(checkboxWithTitle: "独立硬件光标（超低延迟指针 / 拖窗口略超前）",
                                  target: self,
                                  action: #selector(toggleHardwareCursor))
        cursorCheckbox.state = hardwareCursorEnabled ? .on : .off
        cursorCheckbox.font = .systemFont(ofSize: 12)
        cursorCheckbox.frame = NSRect(x: 20, y: 116, width: 350, height: 22)
        cv.addSubview(cursorCheckbox)

        clientLabel = NSTextField(labelWithString: "接收设备: 等待连接…")
        clientLabel.textColor = .labelColor
        clientLabel.font = .systemFont(ofSize: 13, weight: .medium)
        clientLabel.frame = NSRect(x: 20, y: 80, width: 350, height: 22)
        cv.addSubview(clientLabel)

        // Action Buttons
        toggleButton = NSButton(title: "暂停投屏", target: self, action: #selector(toggleStreaming))
        toggleButton.bezelStyle = .rounded
        toggleButton.frame = NSRect(x: 20, y: 20, width: 165, height: 36)
        cv.addSubview(toggleButton)

        let quitBtn = NSButton(title: "退出投屏", target: self, action: #selector(quitApp))
        quitBtn.bezelStyle = .rounded
        quitBtn.frame = NSRect(x: 205, y: 20, width: 165, height: 36)
        cv.addSubview(quitBtn)

        controlWindow.contentView = cv
        controlWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func modeSegmentChanged(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == 0 {
            setMode(.extended)
        } else {
            setMode(.mirror)
        }
    }

    func showPermissionRequiredUI() {
        statusLabel.stringValue = "⚠️ 缺少屏幕录制权限"
        statusLabel.textColor = .systemRed
        clientLabel.stringValue = "设置中开启后若有弹窗，请点击【退出并重新打开】"
        clientLabel.textColor = .systemRed
        toggleButton.title = "去设置开启权限"
        toggleButton.action = #selector(openScreenRecordingSettings)
        controlWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openScreenRecordingSettings() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        // Check periodically if granted
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            if CGPreflightScreenCaptureAccess() {
                timer.invalidate()
                self?.toggleButton.action = #selector(self?.toggleStreaming)
                startCapture()
                self?.updateUI()
            }
        }
    }

    @objc func showWindow() {
        controlWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func toggleStreaming() {
        isStreaming.toggle()
        if isStreaming {
            startCapture()
            needKeyframe = true
            cursorQueue.async {
                pollAndSendCursor(force: true)
            }
        } else {
            stopCapture()
            sendHideCursor()
        }
        updateUI()
    }

    @objc func quitApp() {
        stopCapture()
        VirtualDisplayManager.shared().destroyVirtualDisplay()
        NSApp.terminate(nil)
    }

    func updateUI() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let count: Int
            clientsLock.lock()
            count = clients.count
            clientsLock.unlock()

            if self.isStreaming {
                self.statusLabel.stringValue = "● 正在投屏 (HEVC 视网膜清晰 / 26Mbps)"
                self.statusLabel.textColor = .systemGreen
                self.toggleButton.title = "暂停投屏"
                if let item = self.statusItem.menu?.item(withTag: 100) {
                    item.title = "MacDisplay: 正在投屏 (\(count)台设备)"
                }
            } else {
                self.statusLabel.stringValue = "⏸ 投屏已暂停"
                self.statusLabel.textColor = .systemOrange
                self.toggleButton.title = "恢复投屏"
                if let item = self.statusItem.menu?.item(withTag: 100) {
                    item.title = "MacDisplay: 已暂停"
                }
            }

            if count > 0 {
                self.clientLabel.stringValue = "接收设备: 已连接 \(count) 台 (iMac)"
                self.clientLabel.textColor = .systemBlue
            } else {
                self.clientLabel.stringValue = "接收设备: 等待 iMac 连接…"
                self.clientLabel.textColor = .secondaryLabelColor
            }

            if currentDisplayMode == .extended {
                self.infoLabel.stringValue = "模式: 🖥️ 扩展屏 (16:9 铺满 iMac, 零黑边)\n分辨率: \(capturedWidth)×\(capturedHeight) @ 60fps (HEVC 26Mbps)"
                self.modeSegment.selectedSegment = 0
            } else {
                self.infoLabel.stringValue = "模式: 🪞 镜像屏 (克隆 MacBook 桌面)\n分辨率: \(capturedWidth)×\(capturedHeight) @ 60fps (HEVC 26Mbps)"
                self.modeSegment.selectedSegment = 1
            }

            if let extItem = self.statusItem.menu?.item(withTag: 201) {
                extItem.state = (currentDisplayMode == .extended) ? .on : .off
            }
            if let mirItem = self.statusItem.menu?.item(withTag: 202) {
                mirItem.state = (currentDisplayMode == .mirror) ? .on : .off
            }
            if let curItem = self.statusItem.menu?.item(withTag: 203) {
                curItem.state = hardwareCursorEnabled ? .on : .off
            }
            self.cursorCheckbox?.state = hardwareCursorEnabled ? .on : .off
        }
    }
}

// MARK: - Globals
private var appDelegate = SenderAppDelegate()
private var clients: [FramedConnection] = []
private let clientsLock = NSLock()
private var udpCursorClients: [NWConnection] = []
private let udpClientsLock = NSLock()
private var encoderSession: VTCompressionSession?
private var frameIndex: Int64 = 0
private var displayStream: CGDisplayStream?
private var activeTargetDisplayID: CGDirectDisplayID = CGMainDisplayID()
private var capturedWidth  = 0
private var capturedHeight = 0
private var needKeyframe   = false
private var lastFormatData: Data?
private var hardwareCursorEnabled = true

// MARK: - Bonjour Server
func startServer() {
    guard let listener = try? NWListener(using: makeLowLatencyTCPParameters(), on: 7892) else {
        print("Failed to create listener"); return
    }
    listener.service = NWListener.Service(type: kServiceType)
    listener.newConnectionHandler = { conn in
        print("Client connected: \(conn.endpoint)")
        fflush(stdout)
        let fc = FramedConnection(conn)
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                print("Client connection ready: \(conn.endpoint)")
                fflush(stdout)
                let cfg = DisplayConfig(width: UInt32(capturedWidth),
                                        height: UInt32(capturedHeight), fps: 60)
                fc.send(type: MSG_CONFIG, payload: cfg.data)

                clientsLock.lock()
                let fmt = lastFormatData
                clientsLock.unlock()
                if let f = fmt {
                    fc.send(type: MSG_FORMAT, payload: f)
                }

                // Replay cached cursor shapes to newly connected client
                cursorCacheLock.lock()
                let cachedCursors = Array(cursorCache.values)
                cursorCacheLock.unlock()
                for cImg in cachedCursors {
                    fc.send(type: MSG_CURSOR_IMAGE, payload: cImg.data)
                }
                needKeyframe = true
                cursorQueue.async {
                    pollAndSendCursor(force: true)
                }
            case .cancelled, .failed:
                clientsLock.lock()
                clients.removeAll { $0 === fc }
                clientsLock.unlock()
                print("Client disconnected: \(state)")
                fflush(stdout)
                appDelegate.updateUI()
            default: break
            }
        }
        conn.start(queue: .global())

        clientsLock.lock()
        clients.append(fc)
        clientsLock.unlock()
        needKeyframe = true
        appDelegate.updateUI()
    }
    listener.stateUpdateHandler = { state in
        if case .ready = state {
            print("Listening on port 7892, Bonjour: \(kServiceType)")
        }
    }
    listener.start(queue: .global())

    // 1.0s TCP keepalive heartbeat when video stream is idle/paused so Receiver's 3.5s watchdog stays happy
    let hbTimer = DispatchSource.makeTimerSource(queue: .global())
    hbTimer.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(100))
    hbTimer.setEventHandler {
        let now = CFAbsoluteTimeGetCurrent()
        clientsLock.lock()
        let shouldPing = !clients.isEmpty && (now - lastTcpTxTime >= 0.9)
        let snapshot = shouldPing ? clients : []
        if shouldPing { lastTcpTxTime = now }
        clientsLock.unlock()
        for client in snapshot {
            client.send(type: MSG_PING, payload: Data())
        }
    }
    hbTimer.resume()
    tcpHeartbeatTimer = hbTimer
}

private var tcpHeartbeatTimer: DispatchSourceTimer?
private var lastTcpTxTime: CFAbsoluteTime = 0

private func remoteHostKey(_ endpoint: NWEndpoint) -> String {
    if case let .hostPort(host, _) = endpoint {
        return "\(host)"
    }
    return "\(endpoint)"
}

// MARK: - Low-Latency Hardware Cursor Channel (UDP 7893 + Shape Cache)
private var udpCursorListener: NWListener?
private let cursorQueue = DispatchQueue(label: "com.macdisplay.cursor", qos: .userInteractive)
private var cursorTimer: DispatchSourceTimer?
private var cursorShapeTimer: DispatchSourceTimer?
private var mouseMonitor: Any?

private let cursorCacheLock = NSLock()
private var cursorCache: [UInt32: CursorImageMessage] = [:]
private var currentCursorId: UInt32 = 0

private var cursorSeq: UInt32 = 0
private var lastCursorVisible = false
private var lastNormX: Float = -1
private var lastNormY: Float = -1
private var lastSentCursorId: UInt32 = 0
private var lastCursorLogTime: Double = 0

func startCursorServer() {
    guard let port = NWEndpoint.Port(rawValue: kCursorPort),
          let listener = try? NWListener(using: makeLowLatencyUDPParameters(), on: port) else {
        os_log("Failed to create UDP cursor listener on port %u", kCursorPort)
        return
    }
    listener.newConnectionHandler = { udpConn in
        udpConn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let newHost = remoteHostKey(udpConn.endpoint)
                udpClientsLock.lock()
                let stale = udpCursorClients.filter { $0 !== udpConn && remoteHostKey($0.endpoint) == newHost }
                udpCursorClients.removeAll { $0 !== udpConn && remoteHostKey($0.endpoint) == newHost }
                if !udpCursorClients.contains(where: { $0 === udpConn }) {
                    udpCursorClients.append(udpConn)
                }
                udpClientsLock.unlock()
                stale.forEach { $0.cancel() }
                os_log("UDP cursor client registered: %{public}@", String(describing: udpConn.endpoint))
                cursorQueue.async {
                    pollAndSendCursor(force: true)
                }
                receiveUDPKeepalive(on: udpConn)
            case .failed, .cancelled:
                udpClientsLock.lock()
                udpCursorClients.removeAll { $0 === udpConn }
                udpClientsLock.unlock()
            default: break
            }
        }
        udpConn.start(queue: cursorQueue)
    }
    listener.stateUpdateHandler = { state in
        if case .ready = state {
            os_log("UDP cursor listener ready on port %u", kCursorPort)
        }
    }
    listener.start(queue: cursorQueue)
    udpCursorListener = listener
}

private func receiveUDPKeepalive(on udpConn: NWConnection) {
    udpConn.receiveMessage { _, _, _, error in
        if error == nil {
            receiveUDPKeepalive(on: udpConn)
        } else {
            udpClientsLock.lock()
            udpCursorClients.removeAll { $0 === udpConn }
            udpClientsLock.unlock()
        }
    }
}

func startCursorTracking() {
    // 1. Poll cursor shape at 20Hz on main thread (NSCursor.currentSystem requires main thread)
    refreshCurrentCursorShape()
    let sTimer = DispatchSource.makeTimerSource(queue: .main)
    sTimer.schedule(deadline: .now() + 0.05, repeating: 0.05, leeway: .milliseconds(10))
    sTimer.setEventHandler {
        if hardwareCursorEnabled && appDelegate.isStreaming {
            refreshCurrentCursorShape()
        }
    }
    sTimer.resume()
    cursorShapeTimer = sTimer

    // 2. Instant notification on local/global mouse moves without requiring extra TCC prompt
    mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { _ in
        cursorQueue.async {
            pollAndSendCursor(force: false)
        }
    }

    // 3. 125Hz (8ms) deterministic high-priority cursor sampler (works even in secure/fullscreen apps)
    let pTimer = DispatchSource.makeTimerSource(queue: cursorQueue)
    pTimer.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(1))
    pTimer.setEventHandler {
        pollAndSendCursor(force: false)
    }
    pTimer.resume()
    cursorTimer = pTimer
}

private func fnv1a32(_ bytes: UnsafeBufferPointer<UInt8>, seed: UInt32 = 2166136261) -> UInt32 {
    var h = seed
    for b in bytes {
        h ^= UInt32(b)
        h = h &* 16777619
    }
    return h
}

private func refreshCurrentCursorShape() {
    let cursor = NSCursor.currentSystem ?? NSCursor.arrow
    let image = cursor.image
    let size = image.size
    let hotSpot = cursor.hotSpot

    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
          let cfData = cg.dataProvider?.data else { return }

    let byteLen = CFDataGetLength(cfData)
    guard byteLen > 0, let ptr = CFDataGetBytePtr(cfData) else { return }

    var hash: UInt32 = 2166136261
    var meta: (Float, Float, Float, Float) = (Float(size.width), Float(size.height), Float(hotSpot.x), Float(hotSpot.y))
    withUnsafeBytes(of: &meta) { raw in
        let buf = raw.bindMemory(to: UInt8.self)
        hash = fnv1a32(buf, seed: hash)
    }
    // Sample pixels with stride=1 for small cursor icons (usually 32x32..64x80)
    hash = fnv1a32(UnsafeBufferPointer(start: ptr, count: byteLen), seed: hash)
    if hash == 0 { hash = 1 }

    cursorCacheLock.lock()
    let isNew = (cursorCache[hash] == nil)
    currentCursorId = hash
    cursorCacheLock.unlock()

    if isNew {
        let rep = NSBitmapImageRep(cgImage: cg)
        if let png = rep.representation(using: .png, properties: [:]) {
            let msg = CursorImageMessage(
                cursorId: hash,
                width: Float(size.width),
                height: Float(size.height),
                hotSpotX: Float(hotSpot.x),
                hotSpotY: Float(hotSpot.y),
                pngData: png
            )
            cursorCacheLock.lock()
            if cursorCache.count > 64 {
                cursorCache.removeAll()
            }
            cursorCache[hash] = msg
            cursorCacheLock.unlock()

            let payload = msg.data
            clientsLock.lock()
            let snapshot = clients
            clientsLock.unlock()
            snapshot.forEach { $0.send(type: MSG_CURSOR_IMAGE, payload: payload) }
        }
    }
}

private func pollAndSendCursor(force: Bool) {
    guard hardwareCursorEnabled && appDelegate.isStreaming else { return }

    clientsLock.lock()
    let tcpClients = clients
    clientsLock.unlock()
    udpClientsLock.lock()
    let udpClients = udpCursorClients
    udpClientsLock.unlock()

    if tcpClients.isEmpty && udpClients.isEmpty { return }
    guard let loc = CGEvent(source: nil)?.location else { return }

    let displayID = activeTargetDisplayID
    let bounds = CGDisplayBounds(displayID)
    let inside = bounds.width > 0 && bounds.height > 0 && bounds.contains(loc)

    let normX: Float = inside ? min(1.0, max(0.0, Float((loc.x - bounds.origin.x) / bounds.width))) : 0.0
    let normY: Float = inside ? min(1.0, max(0.0, Float((loc.y - bounds.origin.y) / bounds.height))) : 0.0

    cursorCacheLock.lock()
    let cid = currentCursorId
    cursorCacheLock.unlock()

    let visibilityChanged = (inside != lastCursorVisible)
    let posChanged = inside && (abs(normX - lastNormX) > 0.0001 || abs(normY - lastNormY) > 0.0001)
    let shapeChanged = inside && (cid != lastSentCursorId)

    guard force || visibilityChanged || posChanged || shapeChanged else { return }

    lastCursorVisible = inside
    lastNormX = normX
    lastNormY = normY
    lastSentCursorId = cid

    cursorSeq &+= 1
    if cursorSeq == 0 { cursorSeq = 1 }

    let msg = CursorMessage(seq: cursorSeq, visible: inside, x: normX, y: normY, cursorId: cid)
    let payload = msg.data

    // 1. Always push fast 18-byte datagram over dedicated UDP channel (0 Head-of-Line blocking)
    var datagram = Data(capacity: 1 + payload.count)
    datagram.append(MSG_CURSOR)
    datagram.append(payload)
    for uc in udpClients {
        uc.send(content: datagram, completion: .contentProcessed { _ in })
    }

    // 2. Also send reliably over TCP on visibility/force changes so hide/show never drops
    if force || visibilityChanged {
        os_log("[CursorTX] visibility=%d seq=%u pos=(%.3f,%.3f) cid=%u display=%u udpClients=%d tcpClients=%d",
               inside ? 1 : 0, cursorSeq, normX, normY, cid, displayID, udpClients.count, tcpClients.count)
        for tc in tcpClients {
            tc.send(type: MSG_CURSOR, payload: payload)
        }
    } else {
        let nowSec = Date().timeIntervalSinceReferenceDate
        if nowSec - lastCursorLogTime > 1.0 {
            lastCursorLogTime = nowSec
            os_log("[CursorTX] move seq=%u pos=(%.3f,%.3f) cid=%u udpClients=%d",
                   cursorSeq, normX, normY, cid, udpClients.count)
        }
    }
}

func sendHideCursor() {
    cursorQueue.async {
        lastCursorVisible = false
        cursorSeq &+= 1
        if cursorSeq == 0 { cursorSeq = 1 }
        let hideMsg = CursorMessage(seq: cursorSeq, visible: false, x: 0, y: 0, cursorId: 0)
        let payload = hideMsg.data
        var datagram = Data(capacity: 1 + payload.count)
        datagram.append(MSG_CURSOR)
        datagram.append(payload)

        udpClientsLock.lock()
        let ucs = udpCursorClients
        udpClientsLock.unlock()
        ucs.forEach { $0.send(content: datagram, completion: .contentProcessed { _ in }) }

        clientsLock.lock()
        let tcs = clients
        clientsLock.unlock()
        tcs.forEach { $0.send(type: MSG_CURSOR, payload: payload) }
    }
}

func setHardwareCursor(_ enabled: Bool) {
    guard hardwareCursorEnabled != enabled else { return }
    hardwareCursorEnabled = enabled
    os_log("Hardware cursor toggled: %{public}@", enabled ? "ON" : "OFF")

    if !enabled {
        sendHideCursor()
    } else {
        refreshCurrentCursorShape()
        cursorCacheLock.lock()
        let cachedCursors = Array(cursorCache.values)
        cursorCacheLock.unlock()
        clientsLock.lock()
        let tcs = clients
        clientsLock.unlock()
        for cImg in cachedCursors {
            tcs.forEach { $0.send(type: MSG_CURSOR_IMAGE, payload: cImg.data) }
        }
        cursorQueue.async {
            pollAndSendCursor(force: true)
        }
    }

    if appDelegate.isStreaming {
        stopCapture()
        startCapture()
        needKeyframe = true
    }
    appDelegate.updateUI()
}

func setMode(_ mode: DisplayMode) {
    guard mode != currentDisplayMode else { return }
    print("Switching display mode from \(currentDisplayMode.rawValue) to: \(mode.rawValue)")
    stopCapture()

    currentDisplayMode = mode

    if mode == .extended {
        let ok = VirtualDisplayManager.shared().createVirtualDisplay(
            withWidth: 2560,
            height: 1440,
            hiDPI: false,
            name: "iMac 5K 扩展显示器"
        )
        print("createVirtualDisplay returned: \(ok)")
        // Give WindowServer 0.4s to stabilize before starting capture
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            startCapture()
            needKeyframe = true
            appDelegate.updateUI()
        }
    } else {
        VirtualDisplayManager.shared().destroyVirtualDisplay()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            startCapture()
            needKeyframe = true
            appDelegate.updateUI()
        }
    }
}

// MARK: - Capture
func startCapture() {
    guard displayStream == nil else { return }
    guard CGPreflightScreenCaptureAccess() else {
        print("Screen capture permission not granted yet")
        DispatchQueue.main.async {
            appDelegate.showPermissionRequiredUI()
        }
        return
    }

    var targetDisplayID: CGDirectDisplayID = CGMainDisplayID()

    if currentDisplayMode == .extended {
        let vdm = VirtualDisplayManager.shared()
        if !vdm.isRunning {
            _ = vdm.createVirtualDisplay(withWidth: 2560, height: 1440, hiDPI: false, name: "iMac 5K 扩展显示器")
        }
        targetDisplayID = vdm.displayID
        capturedWidth = vdm.activeWidth > 0 ? Int(vdm.activeWidth) : 2560
        capturedHeight = vdm.activeHeight > 0 ? Int(vdm.activeHeight) : 1440
    } else {
        targetDisplayID = CGMainDisplayID()
        if let mode = CGDisplayCopyDisplayMode(targetDisplayID) {
            capturedWidth  = mode.pixelWidth
            capturedHeight = mode.pixelHeight
        } else {
            capturedWidth  = CGDisplayPixelsWide(targetDisplayID) * 2
            capturedHeight = CGDisplayPixelsHigh(targetDisplayID) * 2
        }
    }

    // Safety fallback: ensure width and height are never 0
    if capturedWidth <= 0 { capturedWidth = 2560 }
    if capturedHeight <= 0 { capturedHeight = 1440 }
    capturedWidth  -= (capturedWidth % 2)
    capturedHeight -= (capturedHeight % 2)
    activeTargetDisplayID = targetDisplayID
    print("Capturing Display \(targetDisplayID): \(capturedWidth)×\(capturedHeight) (Mode: \(currentDisplayMode.rawValue))")

    if let session = encoderSession {
        VTCompressionSessionInvalidate(session)
        encoderSession = nil
    }
    setupEncoder(width: capturedWidth, height: capturedHeight)

    // Notify connected clients of current display size
    let cfg = DisplayConfig(width: UInt32(capturedWidth),
                            height: UInt32(capturedHeight), fps: 60)
    clientsLock.lock()
    let snapshot = clients
    if !snapshot.isEmpty { lastTcpTxTime = CFAbsoluteTimeGetCurrent() }
    clientsLock.unlock()
    snapshot.forEach { $0.send(type: MSG_CONFIG, payload: cfg.data) }

    let props: [AnyHashable: Any] = [
        "kCGDisplayStreamMinimumFrameTime": NSNumber(value: 0.0), // 0.0: pass every frame instantly without artificial timing suppression
        "kCGDisplayStreamShowCursor": (hardwareCursorEnabled ? kCFBooleanFalse : kCFBooleanTrue) as Any,
        "kCGDisplayStreamQueueDepth": NSNumber(value: 1) // Critical: 1 frame queue depth eliminates 33-50ms buffering!
    ]
    displayStream = CGDisplayStream(
        dispatchQueueDisplay: targetDisplayID,
        outputWidth:  capturedWidth,
        outputHeight: capturedHeight,
        pixelFormat:  Int32(kCVPixelFormatType_32BGRA),
        properties:   props as CFDictionary,
        queue: DispatchQueue(label: "capture", qos: .userInteractive)
    ) { status, _, ioSurface, _ in
        guard status == .frameComplete, let surface = ioSurface else { return }
        encodeFrame(surface: surface)
    }
    guard let ds = displayStream else {
        print("CGDisplayStream creation returned nil for display \(targetDisplayID)")
        return
    }
    guard ds.start() == .success else {
        print("CGDisplayStream start failed for display \(targetDisplayID)")
        return
    }
    print("Capture started on Display \(targetDisplayID) (60 FPS, QueueDepth=1, Cursor: \(hardwareCursorEnabled ? "Hardware UDP" : "Embedded"))")
}

func stopCapture() {
    displayStream?.stop()
    displayStream = nil
    print("Capture stopped")
}

// MARK: - Encoder Setup
func setupEncoder(width: Int, height: Int) {
    guard width > 0 && height > 0 else {
        print("Invalid encoder dimensions: \(width)x\(height)")
        return
    }

    var session: VTCompressionSession?
    let bitrate = 26_000_000 // 26 Mbps HEVC: crystal-clear text & ultra-low latency for 2560x1440 on LAN

    let cb: VTCompressionOutputCallback = { _, _, status, _, sampleBuffer in
        guard status == noErr, let sb = sampleBuffer else { return }
        broadcastFrame(sampleBuffer: sb)
    }
    let encoderSpec: [CFString: Any] = [
        kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue as Any,
        kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: kCFBooleanTrue as Any
    ]
    let err = VTCompressionSessionCreate(
        allocator: nil,
        width: Int32(width), height: Int32(height),
        codecType: kCMVideoCodecType_HEVC,
        encoderSpecification: encoderSpec as CFDictionary,
        imageBufferAttributes: nil,
        compressedDataAllocator: nil,
        outputCallback: cb,
        refcon: nil,
        compressionSessionOut: &session
    )
    guard err == noErr, let s = session else {
        print("HEVC Encoder create failed: \(err)")
        return
    }

    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime,             value: kCFBooleanTrue)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount,   value: 0 as CFNumber)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel,         value: kVTProfileLevel_HEVC_Main_AutoLevel)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate,       value: bitrate as CFNumber)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality,              value: 0.95 as CFNumber)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate,    value: NSNumber(value: 60))
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,  value: NSNumber(value: 300))
    VTCompressionSessionPrepareToEncodeFrames(s)
    encoderSession = s
    print("HEVC Hardware Encoder ready (\(width)x\(height), \(bitrate / 1_000_000) Mbps, ZeroDelay, 60 FPS, KeyInterval: 300 frames)")
}

// MARK: - Per-Frame Encode
private var debugFrameCount: Int = 0
private var debugSkippedCount: Int = 0
private var debugLastSec: Double = 0

func encodeFrame(surface: IOSurface) {
    guard let session = encoderSession else { return }

    // Backpressure & idle gating BEFORE encoding so HEVC reference chain stays intact:
    // - If no client is connected (once format is cached), skip encoding.
    // - If all connected clients already have >= 2 video frames in flight in TCP, drop this frame pre-encode
    //   to eliminate kernel TCP / Wi-Fi bufferbloat.
    clientsLock.lock()
    let activeClients = clients
    clientsLock.unlock()

    if activeClients.isEmpty && lastFormatData != nil {
        return
    }
    if !activeClients.isEmpty && activeClients.allSatisfy({ $0.pendingVideoSends >= 2 }) {
        debugSkippedCount += 1
        return
    }

    debugFrameCount += 1
    let now = Date().timeIntervalSinceReferenceDate
    if now - debugLastSec >= 1.0 {
        let fps = Double(debugFrameCount) / (now - debugLastSec)
        os_log("[Sender FPS] %.1f FPS (skipped backpressure: %d)", fps, debugSkippedCount)
        print("[Sender FPS] Capturing & encoding at \(String(format: "%.1f", fps)) FPS (skipped backpressure: \(debugSkippedCount))")
        fflush(stdout)
        debugFrameCount = 0
        debugSkippedCount = 0
        debugLastSec = now
    }

    var unmanagedPB: Unmanaged<CVPixelBuffer>?
    let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    let cvErr = CVPixelBufferCreateWithIOSurface(nil, surface, attrs, &unmanagedPB)
    guard cvErr == kCVReturnSuccess, let pixelBuffer = unmanagedPB?.takeRetainedValue() else { return }

    let pts = CMTimeMake(value: frameIndex, timescale: 60)
    frameIndex += 1
    var frameProps: CFDictionary? = nil
    if needKeyframe {
        frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        needKeyframe = false
    }
    VTCompressionSessionEncodeFrame(
        session, imageBuffer: pixelBuffer,
        presentationTimeStamp: pts, duration: .invalid,
        frameProperties: frameProps, sourceFrameRefcon: nil, infoFlagsOut: nil
    )
}

// MARK: - Broadcast
func broadcastFrame(sampleBuffer: CMSampleBuffer) {
    guard let blockBuf = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
    let totalLen = CMBlockBufferGetDataLength(blockBuf)
    guard totalLen > 0 else { return }

    let keyframe = isKeyframe(sampleBuffer)
    if (keyframe || lastFormatData == nil),
       let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
       let psData = extractParameterSets(fmt) {
        lastFormatData = psData
        clientsLock.lock()
        let snapshot = clients
        clientsLock.unlock()
        snapshot.forEach { $0.send(type: MSG_FORMAT, payload: psData) }
    }

    var frameData = Data(count: totalLen)
    _ = frameData.withUnsafeMutableBytes { ptr in
        CMBlockBufferCopyDataBytes(blockBuf, atOffset: 0, dataLength: totalLen, destination: ptr.baseAddress!)
    }

    // Embed 8-byte millisecond timestamp at the beginning of payload
    var videoPayload = Data(capacity: 8 + totalLen)
    var nowMs = UInt64(Date().timeIntervalSince1970 * 1000).littleEndian
    withUnsafeBytes(of: &nowMs) { videoPayload.append(contentsOf: $0) }
    videoPayload.append(frameData)

    clientsLock.lock()
    let snapshot = clients
    if !snapshot.isEmpty { lastTcpTxTime = CFAbsoluteTimeGetCurrent() }
    clientsLock.unlock()

    for client in snapshot {
        client.send(type: MSG_VIDEO, payload: videoPayload)
    }
}

func isKeyframe(_ sb: CMSampleBuffer) -> Bool {
    guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false),
          CFArrayGetCount(arr) > 0 else { return true }
    let rawDict = CFArrayGetValueAtIndex(arr, 0)
    let dict = unsafeBitCast(rawDict, to: CFDictionary.self)
    return !CFDictionaryContainsKey(dict, unsafeBitCast(kCMSampleAttachmentKey_NotSync, to: UnsafeRawPointer.self))
}

func extractParameterSets(_ fmt: CMVideoFormatDescription) -> Data? {
    var count = 0
    let err = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
        fmt, parameterSetIndex: 0,
        parameterSetPointerOut: nil, parameterSetSizeOut: nil,
        parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
    )
    guard err == noErr, count > 0 else { return nil }

    var d = Data()
    d.append(UInt8(count))
    for i in 0..<count {
        var ptr: UnsafePointer<UInt8>?
        var size = 0
        let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            fmt, parameterSetIndex: i,
            parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
        )
        guard status == noErr, let p = ptr, size > 0 else { return nil }
        var sLen = UInt16(size).littleEndian
        withUnsafeBytes(of: &sLen) { d.append(contentsOf: $0) }
        d.append(p, count: size)
    }
    return d
}

// MARK: - Entry Point
let app = NSApplication.shared
app.setActivationPolicy(.regular)
app.delegate = appDelegate
app.run()
