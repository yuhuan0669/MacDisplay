import Foundation
import Network

// MARK: - Message Types
public let MSG_CONFIG:       UInt8 = 0x01
public let MSG_VIDEO:        UInt8 = 0x02
public let MSG_FORMAT:       UInt8 = 0x03
public let MSG_CURSOR:       UInt8 = 0x04
public let MSG_CURSOR_IMAGE: UInt8 = 0x05
public let MSG_PING:         UInt8 = 0xFF

// MARK: - Ports & Bonjour Service
public let kVideoPort: UInt16 = 7892
public let kCursorPort: UInt16 = 7893
public let kServiceType = "_macdisplay._tcp"
public let kServiceDomain = "local."

// MARK: - TCP / UDP Network Parameters
public func makeLowLatencyTCPParameters() -> NWParameters {
    let tcpOptions = NWProtocolTCP.Options()
    tcpOptions.noDelay = true                // Disable Nagle algorithm for immediate packet dispatch
    tcpOptions.enableKeepalive = true
    tcpOptions.keepaliveIdle = 2             // 2 seconds
    tcpOptions.keepaliveInterval = 1         // 1 second

    let params = NWParameters(tls: nil, tcp: tcpOptions)
    params.allowFastOpen = true
    params.serviceClass = .responsiveData    // Low-latency priority traffic
    return params
}

public func makeLowLatencyUDPParameters() -> NWParameters {
    let params = NWParameters.udp
    params.allowFastOpen = true
    params.serviceClass = .responsiveData
    return params
}

// MARK: - Config Payload
public struct DisplayConfig {
    public let width: UInt32
    public let height: UInt32
    public let fps: UInt32

    public init(width: UInt32, height: UInt32, fps: UInt32) {
        self.width = width; self.height = height; self.fps = fps
    }

    public var data: Data {
        var d = Data(count: 12)
        d.withUnsafeMutableBytes { ptr in
            ptr.storeBytes(of: width.littleEndian,  toByteOffset: 0, as: UInt32.self)
            ptr.storeBytes(of: height.littleEndian, toByteOffset: 4, as: UInt32.self)
            ptr.storeBytes(of: fps.littleEndian,    toByteOffset: 8, as: UInt32.self)
        }
        return d
    }

    public init?(data: Data) {
        guard data.count >= 12 else { return nil }
        width  = data.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 0, as: UInt32.self)) }
        height = data.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 4, as: UInt32.self)) }
        fps    = data.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 8, as: UInt32.self)) }
    }
}

// MARK: - Cursor Payloads
/// Hardware cursor message: normalized coordinates [0.0 ... 1.0] relative to active display (17 bytes)
public struct CursorMessage {
    public let seq: UInt32
    public let visible: Bool
    public let x: Float           // Normalized coordinate: 0.0 ... 1.0
    public let y: Float           // Normalized coordinate: 0.0 ... 1.0 (top-down Quartz)
    public let cursorId: UInt32   // Hash of cursor image + hotSpot

    public init(seq: UInt32, visible: Bool, x: Float, y: Float, cursorId: UInt32 = 0) {
        self.seq = seq
        self.visible = visible
        self.x = x
        self.y = y
        self.cursorId = cursorId
    }

    public var data: Data {
        var d = Data(count: 17)
        d.withUnsafeMutableBytes { ptr in
            ptr.storeBytes(of: seq.littleEndian, toByteOffset: 0, as: UInt32.self)
            ptr.storeBytes(of: visible ? UInt8(1) : UInt8(0), toByteOffset: 4, as: UInt8.self)
            ptr.storeBytes(of: x.bitPattern.littleEndian, toByteOffset: 5, as: UInt32.self)
            ptr.storeBytes(of: y.bitPattern.littleEndian, toByteOffset: 9, as: UInt32.self)
            ptr.storeBytes(of: cursorId.littleEndian, toByteOffset: 13, as: UInt32.self)
        }
        return d
    }

    public init?(data: Data) {
        guard data.count >= 17 else { return nil }
        seq = data.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 0, as: UInt32.self)) }
        visible = (data[data.startIndex + 4] != 0)
        let xBits = data.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 5, as: UInt32.self)) }
        let yBits = data.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 9, as: UInt32.self)) }
        x = Float(bitPattern: xBits)
        y = Float(bitPattern: yBits)
        cursorId = data.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 13, as: UInt32.self)) }
    }
}

/// Cursor bitmap payload sent reliably via TCP once per unique cursorId
public struct CursorImageMessage {
    public let cursorId: UInt32
    public let width: Float
    public let height: Float
    public let hotSpotX: Float
    public let hotSpotY: Float
    public let pngData: Data

    public init(cursorId: UInt32, width: Float, height: Float, hotSpotX: Float, hotSpotY: Float, pngData: Data) {
        self.cursorId = cursorId
        self.width = width
        self.height = height
        self.hotSpotX = hotSpotX
        self.hotSpotY = hotSpotY
        self.pngData = pngData
    }

    public var data: Data {
        var d = Data(capacity: 20 + pngData.count)
        d.count = 20
        d.withUnsafeMutableBytes { ptr in
            ptr.storeBytes(of: cursorId.littleEndian, toByteOffset: 0, as: UInt32.self)
            ptr.storeBytes(of: width.bitPattern.littleEndian, toByteOffset: 4, as: UInt32.self)
            ptr.storeBytes(of: height.bitPattern.littleEndian, toByteOffset: 8, as: UInt32.self)
            ptr.storeBytes(of: hotSpotX.bitPattern.littleEndian, toByteOffset: 12, as: UInt32.self)
            ptr.storeBytes(of: hotSpotY.bitPattern.littleEndian, toByteOffset: 16, as: UInt32.self)
        }
        d.append(pngData)
        return d
    }

    public init?(data: Data) {
        guard data.count > 20 else { return nil }
        cursorId = data.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 0, as: UInt32.self)) }
        let wBits = data.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 4, as: UInt32.self)) }
        let hBits = data.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 8, as: UInt32.self)) }
        let hxBits = data.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 12, as: UInt32.self)) }
        let hyBits = data.withUnsafeBytes { UInt32(littleEndian: $0.load(fromByteOffset: 16, as: UInt32.self)) }
        width = Float(bitPattern: wBits)
        height = Float(bitPattern: hBits)
        hotSpotX = Float(bitPattern: hxBits)
        hotSpotY = Float(bitPattern: hyBits)
        pngData = data.subdata(in: (data.startIndex + 20) ..< data.endIndex)
    }
}

// MARK: - Framed Transport
/// Wire format per message: [4-byte payload-len LE][1-byte type][payload]
public final class FramedConnection {
    public let connection: NWConnection
    private var buf = Data()
    private let lock = NSLock()

    // Backpressure tracker: number of MSG_VIDEO frames currently in flight in NWConnection
    private let sendLock = NSLock()
    private var _pendingVideoSends: Int = 0
    public var pendingVideoSends: Int {
        sendLock.lock()
        defer { sendLock.unlock() }
        return _pendingVideoSends
    }

    public init(_ connection: NWConnection) {
        self.connection = connection
    }

    public func send(type: UInt8, payload: Data, completion: ((NWError?) -> Void)? = nil) {
        var msg = Data(capacity: 5 + payload.count)
        var len = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &len) { msg.append(contentsOf: $0) }
        msg.append(type)
        msg.append(payload)

        let isVideo = (type == MSG_VIDEO)
        if isVideo {
            sendLock.lock()
            _pendingVideoSends += 1
            sendLock.unlock()
        }

        connection.send(content: msg, completion: .contentProcessed { [weak self] error in
            if isVideo, let self = self {
                self.sendLock.lock()
                self._pendingVideoSends = max(0, self._pendingVideoSends - 1)
                self.sendLock.unlock()
            }
            completion?(error)
        })
    }

    public func startReceiving(handler: @escaping (UInt8, Data) -> Void) {
        receive(handler: handler)
    }

    private func receive(handler: @escaping (UInt8, Data) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) {
            [weak self] data, _, isDone, error in
            guard let self = self else { return }
            if let d = data, !d.isEmpty {
                self.lock.lock()
                self.buf.append(d)
                self.lock.unlock()
                self.drain(handler: handler)
            }
            if !isDone && error == nil {
                self.receive(handler: handler)
            } else if isDone || error != nil {
                self.connection.cancel()
            }
        }
    }

    private func drain(handler: @escaping (UInt8, Data) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        while buf.count >= 5 {
            let start = buf.startIndex
            let b0 = UInt32(buf[start])
            let b1 = UInt32(buf[start + 1])
            let b2 = UInt32(buf[start + 2])
            let b3 = UInt32(buf[start + 3])
            let payloadLen = Int(b0 | (b1 << 8) | (b2 << 16) | (b3 << 24))

            let total = 5 + payloadLen
            guard buf.count >= total else { break }
            let type = buf[start + 4]
            let payload = buf.subdata(in: (start + 5) ..< (start + total))
            buf.removeFirst(total)
            if buf.isEmpty {
                buf = Data()
            }
            lock.unlock()
            handler(type, payload)
            lock.lock()
        }
    }
}
