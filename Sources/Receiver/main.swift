import Foundation
import Network
import CoreMedia
import CoreVideo
import VideoToolbox
import QuartzCore
import AppKit
import os.log
import Shared

// MARK: - App Entry
let app = NSApplication.shared
app.setActivationPolicy(.regular)

let delegate = AppDelegate()
app.delegate = delegate
app.run()

// MARK: - Interactive Video View
struct CachedCursorImage {
    let cgImage: CGImage
    let logicalSize: CGSize
    let hotSpot: CGPoint
}

class VideoContainerView: NSView {
    let videoLayer = CALayer()
    let cursorLayer = CALayer()
    var floatingBar: NSView!
    var floatingScaleBtn: NSButton!
    var floatingCloseBtn: NSButton!
    var isStretched = false

    private var videoWidth: CGFloat = 2560
    private var videoHeight: CGFloat = 1440
    private var cursorCache: [UInt32: CachedCursorImage] = [:]
    private var lastCursorMsg: CursorMessage?
    private let fallbackCursor: CachedCursorImage? = {
        let img = NSCursor.arrow.image
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return CachedCursorImage(cgImage: cg, logicalSize: img.size, hotSpot: NSCursor.arrow.hotSpot)
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        videoLayer.frame = bounds
        videoLayer.contentsGravity = .resizeAspect
        videoLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        videoLayer.backgroundColor = NSColor.black.cgColor
        videoLayer.isOpaque = true

        cursorLayer.isHidden = true
        cursorLayer.anchorPoint = CGPoint(x: 0, y: 0)
        cursorLayer.contentsGravity = .resize
        cursorLayer.zPosition = 100
        videoLayer.addSublayer(cursorLayer)

        layer?.addSublayer(videoLayer)

        setupFloatingControls()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
        layoutCursorLayer()
    }

    func updateVideoDimensions(width: Int, height: Int) {
        guard width > 0 && height > 0 else { return }
        if Int(videoWidth) != width || Int(videoHeight) != height {
            videoWidth = CGFloat(width)
            videoHeight = CGFloat(height)
            layoutCursorLayer()
        }
    }

    func storeCursorImage(_ msg: CursorImageMessage) {
        guard let nsImg = NSImage(data: msg.pngData),
              let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let entry = CachedCursorImage(
            cgImage: cg,
            logicalSize: CGSize(width: CGFloat(msg.width), height: CGFloat(msg.height)),
            hotSpot: CGPoint(x: CGFloat(msg.hotSpotX), y: CGFloat(msg.hotSpotY))
        )
        if cursorCache.count > 64 {
            cursorCache.removeAll()
        }
        cursorCache[msg.cursorId] = entry
        if lastCursorMsg?.cursorId == msg.cursorId {
            layoutCursorLayer()
        }
    }

    func applyCursor(_ msg: CursorMessage) {
        lastCursorMsg = msg
        layoutCursorLayer()
    }

    func hideCursor() {
        lastCursorMsg = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.isHidden = true
        CATransaction.commit()
    }

    private func layoutCursorLayer() {
        guard let msg = lastCursorMsg, msg.visible else {
            if !cursorLayer.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cursorLayer.isHidden = true
                CATransaction.commit()
            }
            return
        }

        let b = videoLayer.bounds
        guard b.width > 0, b.height > 0, videoWidth > 0, videoHeight > 0 else { return }

        let originX: CGFloat
        let originY: CGFloat
        let renderW: CGFloat
        let renderH: CGFloat

        if isStretched {
            originX = 0
            originY = 0
            renderW = b.width
            renderH = b.height
        } else {
            let scale = min(b.width / videoWidth, b.height / videoHeight)
            renderW = videoWidth * scale
            renderH = videoHeight * scale
            originX = (b.width - renderW) / 2.0
            originY = (b.height - renderH) / 2.0
        }

        guard let entry = cursorCache[msg.cursorId] ?? fallbackCursor else { return }

        let scaleX = renderW / videoWidth
        let scaleY = renderH / videoHeight
        let cursorW = entry.logicalSize.width * scaleX
        let cursorH = entry.logicalSize.height * scaleY
        let hsX = entry.hotSpot.x * scaleX
        let hsY = entry.hotSpot.y * scaleY

        let tipX = originX + CGFloat(msg.x) * renderW
        let tipY = originY + (1.0 - CGFloat(msg.y)) * renderH

        let frame = CGRect(
            x: tipX - hsX,
            y: tipY - (cursorH - hsY),
            width: cursorW,
            height: cursorH
        )

        let wasHidden = cursorLayer.isHidden
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.contents = entry.cgImage
        cursorLayer.frame = frame
        cursorLayer.isHidden = false
        CATransaction.commit()
        if wasHidden {
            os_log("[CursorUI] shown frame=(%.1f,%.1f,%.1f,%.1f) bounds=(%.1f,%.1f)",
                   frame.origin.x, frame.origin.y, frame.width, frame.height, b.width, b.height)
        }
    }

    func setupFloatingControls() {
        floatingBar = NSView(frame: NSRect(x: bounds.width - 180, y: bounds.height - 50, width: 165, height: 38))
        floatingBar.autoresizingMask = [.minXMargin, .minYMargin]
        floatingBar.wantsLayer = true
        floatingBar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.65).cgColor
        floatingBar.layer?.cornerRadius = 19
        floatingBar.layer?.masksToBounds = true

        floatingScaleBtn = NSButton(title: "填满屏幕", target: self, action: #selector(toggleScaleMode))
        floatingScaleBtn.bezelStyle = .inline
        floatingScaleBtn.font = .systemFont(ofSize: 12, weight: .medium)
        floatingScaleBtn.frame = NSRect(x: 10, y: 5, width: 70, height: 28)
        floatingBar.addSubview(floatingScaleBtn)

        floatingCloseBtn = NSButton(title: "退出 ✕", target: self, action: #selector(closeApp))
        floatingCloseBtn.bezelStyle = .inline
        floatingCloseBtn.font = .systemFont(ofSize: 12, weight: .medium)
        floatingCloseBtn.frame = NSRect(x: 88, y: 5, width: 68, height: 28)
        floatingBar.addSubview(floatingCloseBtn)

        addSubview(floatingBar)
    }

    @objc func closeApp() {
        NSApp.terminate(nil)
    }

    @objc func toggleScaleMode() {
        isStretched.toggle()
        if isStretched {
            videoLayer.contentsGravity = .resize
            floatingScaleBtn.title = "等比居中"
        } else {
            videoLayer.contentsGravity = .resizeAspect
            floatingScaleBtn.title = "填满屏幕"
        }
        layoutCursorLayer()
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: isStretched ? "✓ 画面比例: 充满屏幕 (拉伸)" : "画面比例: 充满屏幕 (拉伸)", action: #selector(setStretch), keyEquivalent: "2"))
        menu.addItem(NSMenuItem(title: !isStretched ? "✓ 画面比例: 等比居中 (清晰推荐)" : "画面比例: 等比居中 (清晰推荐)", action: #selector(setAspect), keyEquivalent: "1"))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "切换全屏 / 窗口", action: #selector(toggleFullScreen), keyEquivalent: "f"))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "退出 MacDisplay", action: #selector(closeApp), keyEquivalent: "q"))
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc func setAspect() {
        isStretched = false
        videoLayer.contentsGravity = .resizeAspect
        floatingScaleBtn.title = "填满屏幕"
        layoutCursorLayer()
    }

    @objc func setStretch() {
        isStretched = true
        videoLayer.contentsGravity = .resize
        floatingScaleBtn.title = "等比居中"
        layoutCursorLayer()
    }

    @objc func toggleFullScreen() {
        window?.toggleFullScreen(nil)
    }
}

// MARK: - Key-Handling Window
class ReceiverWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        // Esc (keyCode 53) -> exit fullscreen
        if event.keyCode == 53 {
            if styleMask.contains(.fullScreen) {
                toggleFullScreen(nil)
                return
            }
        }
        // Cmd + F -> toggle fullscreen
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "f" {
            toggleFullScreen(nil)
            return
        }
        // Cmd + Q -> quit
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "q" {
            NSApp.terminate(nil)
            return
        }
        // Cmd + 1 -> aspect
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "1" {
            if let view = contentView as? VideoContainerView {
                view.setAspect()
            }
            return
        }
        // Cmd + 2 -> stretch
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "2" {
            if let view = contentView as? VideoContainerView {
                view.setStretch()
            }
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - App Delegate
class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: ReceiverWindow!
    var videoView: VideoContainerView!
    var client: DisplayClient!
    private var activityToken: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled],
            reason: "MacDisplay active remote display receiver"
        )
        setupMainMenu()
        setupWindow()
        client = DisplayClient(videoView: videoView)
        client.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func setupMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "退出 MacDisplay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu

        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "视图")
        viewMenu.addItem(NSMenuItem(title: "切换全屏", action: #selector(toggleFullScreen), keyEquivalent: "f"))
        viewMenu.addItem(NSMenuItem(title: "等比居中 (清晰)", action: #selector(setAspect), keyEquivalent: "1"))
        viewMenu.addItem(NSMenuItem(title: "充满屏幕 (拉伸)", action: #selector(setStretch), keyEquivalent: "2"))
        viewMenuItem.submenu = viewMenu

        NSApp.mainMenu = mainMenu
    }

    @objc func toggleFullScreen() { window.toggleFullScreen(nil) }
    @objc func setAspect() { videoView.setAspect() }
    @objc func setStretch() { videoView.setStretch() }

    func setupWindow() {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let frame  = screen.frame

        window = ReceiverWindow(
            contentRect: NSRect(x: 100, y: 100, width: frame.width * 0.85, height: frame.height * 0.85),
            styleMask:   [.titled, .closable, .miniaturizable, .resizable],
            backing:     .buffered,
            defer:       false
        )
        window.delegate = self
        window.title = "MacDisplay Receiver"
        window.backgroundColor = .black
        window.collectionBehavior = [.fullScreenPrimary]
        window.center()

        videoView = VideoContainerView(frame: window.contentView!.bounds)
        videoView.autoresizingMask = [.width, .height]
        window.contentView = videoView

        // Status label
        let label = NSTextField(labelWithString: "正在连接 MacDisplay Sender…")
        label.textColor = .white
        label.font      = .systemFont(ofSize: 20, weight: .medium)
        label.frame     = NSRect(x: 0, y: videoView.bounds.height/2 - 25, width: videoView.bounds.width, height: 50)
        label.alignment = .center
        label.isBezeled = false
        label.drawsBackground = false
        label.tag       = 999
        label.autoresizingMask = [.width, .minYMargin, .maxYMargin]
        videoView.addSubview(label)

        window.makeKeyAndOrderFront(nil)
        window.toggleFullScreen(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }
}

// MARK: - Network Client & Zero-Bloat Hardware Decoder
class DisplayClient {
    private let videoView: VideoContainerView
    private let videoLayer: CALayer
    private var browser: NWBrowser?
    private var framed: FramedConnection?
    private var formatDesc: CMVideoFormatDescription?
    private var lastFormatPayload: Data?
    private var decompressionSession: VTDecompressionSession?
    private let decodeQueue = DispatchQueue(label: "com.macdisplay.decode", qos: .userInteractive)

    // Dedicated UDP cursor channel
    private let cursorQueue = DispatchQueue(label: "com.macdisplay.rxcursor", qos: .userInteractive)
    private var udpCursorConn: NWConnection?
    private var udpKeepaliveTimer: DispatchSourceTimer?
    private let cursorLock = NSLock()
    private var lastCursorSeq: UInt32 = 0
    private var lastCursorRxLogTime: Double = 0
    private var rxCursorCount: Int64 = 0
    private var pendingCursorMsg: CursorMessage?
    private var isCursorSwapScheduled = false

    // Latest-frame slot (keeps at most 1 decoded frame pending for VSYNC presentation)
    private let frameLock = NSLock()
    private var pendingPixelBuffer: CVPixelBuffer?
    private var displayedPixelBuffer: CVPixelBuffer?
    private var isSwapScheduled = false

    // Diagnostics
    private var frameCount: Int64 = 0
    private var decodedWindow: Int64 = 0
    private var displayedWindow: Int64 = 0
    private var overwrittenWindow: Int64 = 0
    private var totalDecodeMs: Double = 0
    private var maxDecodeMs: Double = 0
    private var minLatencyMs: Int64 = Int64.max
    private var lastLatencyResetTime: Double = 0
    private var lastLogTime: Double = 0
    private var isConnected = false
    private let stateLock = NSLock()
    private var isRestartScheduled = false
    private var lastTcpRxTime: CFAbsoluteTime = 0
    private var watchdogTimer: DispatchSourceTimer?

    init(videoView: VideoContainerView) {
        self.videoView = videoView
        self.videoLayer = videoView.videoLayer
    }

    func start() {
        stateLock.lock()
        isRestartScheduled = false
        let alreadyActive = isConnected || framed != nil
        stateLock.unlock()
        guard !alreadyActive else { return }

        // 1. Direct connection to MacBook IP (instant <1ms on LAN, bypassing system proxies)
        let targetHost = "10.140.2.206"
        let targetPort: UInt16 = kVideoPort
        os_log("Connecting directly (no-proxy) to %{public}@:%u...", targetHost, targetPort)
        connect(to: NWEndpoint.hostPort(host: NWEndpoint.Host(targetHost), port: NWEndpoint.Port(rawValue: targetPort)!))

        // 2. Start Bonjour browsing as fallback/discovery
        let params = makeLowLatencyTCPParameters()
        browser = NWBrowser(for: .bonjourWithTXTRecord(type: kServiceType, domain: kServiceDomain), using: params)
        browser?.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self = self else { return }
            self.stateLock.lock()
            let busy = self.isConnected || self.framed != nil
            self.stateLock.unlock()
            guard !busy else { return }
            if let result = results.first {
                os_log("Discovered Bonjour service: %{public}@", String(describing: result.endpoint))
                self.connect(to: result.endpoint)
            }
        }
        browser?.stateUpdateHandler = { _ in }
        browser?.start(queue: .global())
    }

    private func connect(to endpoint: NWEndpoint) {
        stateLock.lock()
        let busy = isConnected || framed != nil
        stateLock.unlock()
        guard !busy, let cEndpoint = toCEndpoint(endpoint) else { return }

        os_log("Initiating direct TCP connection to %{public}@...", String(describing: endpoint))
        let rawConn = nw_connection_create(cEndpoint, makeNoProxyLowLatencyTCPParameters())
        let fc = FramedConnection(rawConnection: rawConn)
        stateLock.lock()
        framed = fc
        stateLock.unlock()

        let timeoutWork = DispatchWorkItem { [weak self, weak fc] in
            guard let self = self else { return }
            self.stateLock.lock()
            let stillConnecting = !self.isConnected && (self.framed === fc)
            self.stateLock.unlock()
            guard stillConnecting else { return }
            os_log("Connection to %{public}@ timed out, resetting...", String(describing: endpoint))
            fc?.cancel()
            self.cleanupAndRestart()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3.0, execute: timeoutWork)

        nw_connection_set_queue(rawConn, DispatchQueue.global())
        nw_connection_set_state_changed_handler(rawConn) { [weak self, weak fc] state, err in
            guard let self = self else { return }
            switch state {
            case nw_connection_state_ready:
                timeoutWork.cancel()
                self.stateLock.lock()
                self.isConnected = true
                self.lastTcpRxTime = CFAbsoluteTimeGetCurrent()
                self.stateLock.unlock()
                os_log("Successfully connected (direct no-proxy) to %{public}@", String(describing: endpoint))
                DispatchQueue.main.async {
                    if let win = NSApplication.shared.windows.first,
                       let view = win.contentView,
                       let label = view.viewWithTag(999) {
                        label.removeFromSuperview()
                    }
                }
                self.cursorLock.lock()
                self.lastCursorSeq = 0
                self.cursorLock.unlock()

                let udpHost: NWEndpoint.Host
                if case let .hostPort(host, _) = endpoint {
                    udpHost = host
                } else {
                    udpHost = NWEndpoint.Host("10.140.2.206")
                }
                self.startCursorUDP(host: udpHost)
                self.startWatchdog(for: fc)

                fc?.startReceiving(handler: { [weak self] type, payload in
                    self?.handle(type: type, payload: payload)
                })
            case nw_connection_state_waiting:
                os_log("Connection waiting (%{public}@): %{public}@", String(describing: endpoint), String(describing: err))
            case nw_connection_state_failed, nw_connection_state_cancelled:
                timeoutWork.cancel()
                os_log("Connection ended (%{public}@) state=%d", String(describing: endpoint), Int32(state.rawValue))
                self.cleanupAndRestart()
            default:
                break
            }
        }
        nw_connection_start(rawConn)
    }

    private func startWatchdog(for fc: FramedConnection?) {
        watchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self, weak fc] in
            guard let self = self else { return }
            self.stateLock.lock()
            let active = self.isConnected && (self.framed === fc)
            let idleSec = CFAbsoluteTimeGetCurrent() - self.lastTcpRxTime
            self.stateLock.unlock()
            if active && idleSec > 3.5 {
                os_log("[Watchdog] No TCP data/heartbeat for %.1fs, forcing reconnect!", idleSec)
                fc?.cancel()
                self.cleanupAndRestart()
            }
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func cleanupAndRestart() {
        stateLock.lock()
        if isRestartScheduled {
            stateLock.unlock()
            return
        }
        isRestartScheduled = true
        isConnected = false
        let oldFramed = framed
        framed = nil
        stateLock.unlock()

        oldFramed?.cancel()
        watchdogTimer?.cancel()
        watchdogTimer = nil

        udpKeepaliveTimer?.cancel()
        udpKeepaliveTimer = nil
        udpCursorConn?.cancel()
        udpCursorConn = nil

        cursorLock.lock()
        lastCursorSeq = 0
        pendingCursorMsg = nil
        isCursorSwapScheduled = false
        cursorLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.videoView.hideCursor()
        }

        frameLock.lock()
        pendingPixelBuffer = nil
        isSwapScheduled = false
        frameLock.unlock()

        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.formatDesc = nil
            self.lastFormatPayload = nil
            if let session = self.decompressionSession {
                VTDecompressionSessionInvalidate(session)
                self.decompressionSession = nil
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.start()
        }
    }

    private func startCursorUDP(host: NWEndpoint.Host) {
        udpKeepaliveTimer?.cancel()
        udpCursorConn?.cancel()

        guard let port = NWEndpoint.Port(rawValue: kCursorPort) else { return }
        let conn = NWConnection(host: host, port: port, using: makeLowLatencyUDPParameters())
        udpCursorConn = conn

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn else { return }
            if case .ready = state {
                os_log("UDP cursor channel ready -> %{public}@:%u", String(describing: host), kCursorPort)
                let ping = Data([MSG_PING])
                conn.send(content: ping, completion: .contentProcessed { _ in })
                self.receiveCursorUDP(on: conn)

                let timer = DispatchSource.makeTimerSource(queue: self.cursorQueue)
                timer.schedule(deadline: .now() + 4.0, repeating: 4.0, leeway: .milliseconds(500))
                timer.setEventHandler { [weak conn] in
                    conn?.send(content: Data([MSG_PING]), completion: .contentProcessed { _ in })
                }
                timer.resume()
                self.udpKeepaliveTimer = timer
            }
        }
        conn.start(queue: cursorQueue)
    }

    private func receiveCursorUDP(on conn: NWConnection) {
        conn.receiveMessage { [weak self, weak conn] data, _, _, error in
            guard let self = self, let conn = conn else { return }
            if let d = data, d.count > 1, d[d.startIndex] == MSG_CURSOR {
                let payload = d.subdata(in: (d.startIndex + 1) ..< d.endIndex)
                self.handleCursor(payload)
            }
            if error == nil {
                self.receiveCursorUDP(on: conn)
            }
        }
    }

    private func handle(type: UInt8, payload: Data) {
        stateLock.lock()
        lastTcpRxTime = CFAbsoluteTimeGetCurrent()
        stateLock.unlock()

        switch type {
        case MSG_PING:
            break
        case MSG_CONFIG:
            guard let cfg = DisplayConfig(data: payload) else { return }
            os_log("Config: %u×%u @%ufps", cfg.width, cfg.height, cfg.fps)
            DispatchQueue.main.async { [weak self] in
                self?.videoView.updateVideoDimensions(width: Int(cfg.width), height: Int(cfg.height))
            }
        case MSG_CURSOR:
            handleCursor(payload)
        case MSG_CURSOR_IMAGE:
            guard let cImg = CursorImageMessage(data: payload) else { return }
            DispatchQueue.main.async { [weak self] in
                self?.videoView.storeCursorImage(cImg)
            }
        case MSG_FORMAT:
            decodeQueue.async { [weak self] in
                self?.handleFormat(payload)
            }
        case MSG_VIDEO:
            decodeQueue.async { [weak self] in
                self?.handleVideo(payload)
            }
        default:
            break
        }
    }

    private func handleCursor(_ payload: Data) {
        guard let msg = CursorMessage(data: payload) else { return }
        cursorLock.lock()
        let accept = (lastCursorSeq == 0) || (msg.seq > lastCursorSeq) || (lastCursorSeq &- msg.seq > 1_000_000)
        if !accept {
            cursorLock.unlock()
            return
        }
        lastCursorSeq = msg.seq
        rxCursorCount += 1
        let nowSec = Date().timeIntervalSinceReferenceDate
        let shouldLog = (nowSec - lastCursorRxLogTime > 1.0)
        if shouldLog {
            lastCursorRxLogTime = nowSec
        }
        let totalRx = rxCursorCount
        pendingCursorMsg = msg
        let shouldSchedule = !isCursorSwapScheduled
        if shouldSchedule {
            isCursorSwapScheduled = true
        }
        cursorLock.unlock()

        if shouldLog {
            os_log("[CursorRX] count=%lld seq=%u vis=%d pos=(%.3f,%.3f) cid=%u",
                   totalRx, msg.seq, msg.visible ? 1 : 0, msg.x, msg.y, msg.cursorId)
        }

        if shouldSchedule {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.cursorLock.lock()
                let latest = self.pendingCursorMsg
                self.pendingCursorMsg = nil
                self.isCursorSwapScheduled = false
                self.cursorLock.unlock()
                if let m = latest {
                    self.videoView.applyCursor(m)
                }
            }
        }
    }

    private func setupDecompressionSession(for fmt: CMVideoFormatDescription) {
        if let existing = decompressionSession {
            VTDecompressionSessionInvalidate(existing)
            decompressionSession = nil
        }

        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: kCFBooleanTrue as Any
        ]
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA as CFNumber,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: fmt,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        if status == noErr, let s = session {
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            self.decompressionSession = s
            os_log("Created VTDecompressionSession (Hardware HEVC -> 32BGRA IOSurface, RealTime)")
        } else {
            os_log("VTDecompressionSessionCreate failed: %d", status)
        }
    }

    private func handleFormat(_ payload: Data) {
        if let last = lastFormatPayload, last == payload, formatDesc != nil, decompressionSession != nil {
            return
        }
        guard payload.count >= 1 else { return }
        let count = Int(payload[payload.startIndex])
        guard count > 0 else { return }

        var offset = payload.startIndex + 1
        var paramSetDataList: [Data] = []

        for _ in 0..<count {
            guard payload.count >= offset + 2 else { return }
            let l0 = UInt16(payload[offset])
            let l1 = UInt16(payload[offset + 1])
            let len = Int(l0 | (l1 << 8))
            offset += 2
            guard payload.count >= offset + len else { return }
            let sub = payload.subdata(in: offset ..< (offset + len))
            paramSetDataList.append(sub)
            offset += len
        }
        guard paramSetDataList.count == count else { return }

        var ptrs: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        var heapBlocks: [UnsafeMutablePointer<UInt8>] = []

        for data in paramSetDataList {
            let block = UnsafeMutablePointer<UInt8>.allocate(capacity: data.count)
            data.copyBytes(to: block, count: data.count)
            heapBlocks.append(block)
            ptrs.append(UnsafePointer(block))
            sizes.append(data.count)
        }
        defer {
            for b in heapBlocks { b.deallocate() }
        }

        var desc: CMVideoFormatDescription?
        let err = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: count,
            parameterSetPointers: ptrs,
            parameterSetSizes: sizes,
            nalUnitHeaderLength: 4,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        if err == noErr, let d = desc {
            self.formatDesc = d
            self.lastFormatPayload = payload
            setupDecompressionSession(for: d)
            os_log("Updated HEVC FormatDesc (%d parameter sets: VPS/SPS/PPS)", count)
        } else {
            os_log("HEVC FormatDesc error: %d", err)
        }
    }

    private func handleVideo(_ payload: Data) {
        guard let fmt = formatDesc else { return }
        if decompressionSession == nil {
            setupDecompressionSession(for: fmt)
        }
        guard let session = decompressionSession else { return }
        guard payload.count > 8 else { return }

        frameCount += 1

        let start = payload.startIndex
        let b0 = UInt32(payload[start])
        let b1 = UInt32(payload[start + 1])
        let b2 = UInt32(payload[start + 2])
        let b3 = UInt32(payload[start + 3])
        let low = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)

        let b4 = UInt32(payload[start + 4])
        let b5 = UInt32(payload[start + 5])
        let b6 = UInt32(payload[start + 6])
        let b7 = UInt32(payload[start + 7])
        let high = b4 | (b5 << 8) | (b6 << 16) | (b7 << 24)

        let sentTimeMs = Int64(UInt64(low) | (UInt64(high) << 32))
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let rawDelta = nowMs - sentTimeMs

        // Dynamic baseline latency calibration for diagnostics
        let nowSec = Date().timeIntervalSinceReferenceDate
        if minLatencyMs == Int64.max || rawDelta < minLatencyMs || (nowSec - lastLatencyResetTime > 30.0) {
            minLatencyMs = rawDelta
            lastLatencyResetTime = nowSec
        }

        let count = payload.count - 8
        let mem = malloc(count)!
        payload.copyBytes(to: mem.assumingMemoryBound(to: UInt8.self), from: (start + 8) ..< (start + 8 + count))

        var blockBuf: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: mem,
            blockLength: count,
            blockAllocator: kCFAllocatorMalloc,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: count,
            flags: 0,
            blockBufferOut: &blockBuf
        )
        guard status == kCMBlockBufferNoErr, let bb = blockBuf else {
            free(mem)
            return
        }

        var sb: CMSampleBuffer?
        var sampleSize = count
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: fmt,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sb
        )
        guard sbStatus == noErr, let sampleBuffer = sb else { return }

        // Decode EVERY frame synchronously on decodeQueue so HEVC P-frame reference chain
        // remains 100% intact, while decoded pixel buffers only retain the freshest frame!
        let decodeStart = CFAbsoluteTimeGetCurrent()
        var infoFlags = VTDecodeInfoFlags()
        let decStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { [weak self] outStatus, _, imageBuffer, _, _ in
            guard let self = self, outStatus == noErr, let pb = imageBuffer else {
                if outStatus != noErr {
                    os_log("Decode output error: %d", outStatus)
                }
                return
            }
            let decodeMs = (CFAbsoluteTimeGetCurrent() - decodeStart) * 1000.0
            self.enqueueDecodedFrame(pb, decodeMs: decodeMs)
        }

        if decStatus != noErr {
            os_log("VTDecompressionSessionDecodeFrame failed: %d, resetting session", decStatus)
            setupDecompressionSession(for: fmt)
        }

        if nowSec - lastLogTime > 5.0 {
            let elapsed = nowSec - lastLogTime
            lastLogTime = nowSec
            let estimatedTransitMs = max(0, rawDelta - minLatencyMs)

            frameLock.lock()
            let dec = decodedWindow
            let disp = displayedWindow
            let over = overwrittenWindow
            let totDec = totalDecodeMs
            let maxDec = maxDecodeMs
            decodedWindow = 0
            displayedWindow = 0
            overwrittenWindow = 0
            totalDecodeMs = 0
            maxDecodeMs = 0
            frameLock.unlock()

            let meanDec = dec > 0 ? totDec / Double(dec) : 0.0
            let dispFps = elapsed > 0 && elapsed < 100.0 ? Double(disp) / elapsed : 0.0
            os_log("[Receiver Stats] fps=%.1f decoded=%lld displayed=%lld overwritten=%lld decodeMean=%.2fms decodeMax=%.2fms transitJitter=~%lldms",
                   dispFps, dec, disp, over, meanDec, maxDec, estimatedTransitMs)
        }
    }

    private func enqueueDecodedFrame(_ pb: CVPixelBuffer, decodeMs: Double) {
        frameLock.lock()
        decodedWindow += 1
        totalDecodeMs += decodeMs
        if decodeMs > maxDecodeMs {
            maxDecodeMs = decodeMs
        }
        if pendingPixelBuffer != nil {
            overwrittenWindow += 1
        }
        pendingPixelBuffer = pb
        let shouldSchedule = !isSwapScheduled
        if shouldSchedule {
            isSwapScheduled = true
        }
        frameLock.unlock()

        if shouldSchedule {
            DispatchQueue.main.async { [weak self] in
                self?.commitLatestFrameToLayer()
            }
        }
    }

    private func commitLatestFrameToLayer() {
        frameLock.lock()
        let pb = pendingPixelBuffer
        pendingPixelBuffer = nil
        isSwapScheduled = false
        if pb != nil {
            displayedWindow += 1
        }
        frameLock.unlock()

        guard let pixelBuffer = pb,
              let ioSurface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else {
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.videoLayer.contents = ioSurface
        CATransaction.commit()

        // Keep pixelBuffer retained on main thread until the next frame replaces it
        self.displayedPixelBuffer = pixelBuffer
    }
}
