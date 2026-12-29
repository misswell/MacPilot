#if os(macOS)
import Foundation
import Darwin

enum USBTransport {
    // usbmuxd can report both Network and USB for one physical phone.
    static func wiredDevice(in list: [String: Any]) throws -> UInt32 {
        let devices = (list["DeviceList"] as? [[String: Any]] ?? []).filter {
            ($0["Properties"] as? [String: Any])?["ConnectionType"] as? String == "USB"
        }
        guard devices.count == 1, let id = devices[0]["DeviceID"] as? UInt32 else {
            throw Failure("请用数据线连接且仅连接一台 iPhone，并信任这台 Mac")
        }
        return id
    }

    // The stream is handed to the caller only after usbmuxd confirms USB Connect.
    static func openTunnel(cancelled: @escaping () -> Bool) throws -> Int32 {
        let operation = Operation(deadline: DispatchTime.now().uptimeNanoseconds + 5_000_000_000)
        operation.isStopped = cancelled
        return try operation.takeTunnel()
    }

    static func verifySession(code: String) async throws {
        guard TunnelHandshake.validCode(code) else { throw Failure("请输入 8 位会话码") }
        let operation = Operation(deadline: DispatchTime.now().uptimeNanoseconds + 6_000_000_000)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try operation.ping(code) })
                }
            }
        } onCancel: {
            operation.cancel()
        }
    }

    static func checkSession(code: String, cancelled: @escaping () -> Bool = { false }) throws {
        guard TunnelHandshake.validCode(code) else { throw Failure("请输入 8 位会话码") }
        let operation = Operation(deadline: DispatchTime.now().uptimeNanoseconds + 6_000_000_000)
        operation.isStopped = cancelled
        try operation.ping(code)
    }

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private final class Operation: @unchecked Sendable {
        private let lock = NSLock()
        private var descriptor: Int32 = -1
        var isStopped: () -> Bool = { false }
        private var cancelled = false
        private let deadline: UInt64
        private let maximumMuxPayload: UInt32 = 1024 * 1024

        init(deadline: UInt64) { self.deadline = deadline }

        func cancel() {
            lock.lock()
            cancelled = true
            if descriptor >= 0 { _ = Darwin.shutdown(descriptor, SHUT_RDWR) }
            lock.unlock()
        }

        private func check() throws {
            lock.lock()
            let isCancelled = cancelled
            lock.unlock()
            if isCancelled || isStopped() { throw CancellationError() }
            if DispatchTime.now().uptimeNanoseconds >= deadline { throw Failure("USB 传输超时") }
        }

        private func closeSocket() {
            lock.lock()
            if descriptor >= 0 {
                _ = Darwin.close(descriptor)
                descriptor = -1
            }
            lock.unlock()
        }

        private func openSocket() throws -> Int32 {
            try check()
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Failure("无法创建 USB 连接") }
            lock.lock()
            if cancelled {
                lock.unlock()
                _ = Darwin.close(fd)
                throw CancellationError()
            }
            descriptor = fd
            lock.unlock()
            var noSigPipe: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                throw Failure("无法配置 USB 连接")
            }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let path = Array("/var/run/usbmuxd".utf8CString)
            withUnsafeMutableBytes(of: &address.sun_path) { destination in
                path.withUnsafeBytes { source in
                    destination.copyBytes(from: source)
                }
            }
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if result != 0 {
                guard errno == EINPROGRESS else { try check(); throw Failure("无法连接 USB 服务") }
                try wait(fd, for: Int16(POLLOUT))
                var socketError: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &size) == 0, socketError == 0 else {
                    try check()
                    throw Failure("无法连接 USB 服务")
                }
            }
            try check()
            return fd
        }

        private func wait(_ fd: Int32, for events: Int16) throws {
            while true {
                try check()
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { throw Failure("USB 传输超时") }
                let remaining = deadline - now
                let milliseconds = Int32(min((remaining + 999_999) / 1_000_000, 200))
                var item = pollfd(fd: fd, events: events, revents: 0)
                let result = Darwin.poll(&item, 1, milliseconds)
                if result > 0 {
                    if item.revents & Int16(POLLNVAL) != 0 { throw Failure("USB 连接已失效") }
                    return
                }
                if result < 0 && errno != EINTR { try check(); throw Failure("USB 连接等待失败") }
            }
        }

        private func writeAll(_ data: Data, to fd: Int32) throws {
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    try check()
                    let count = Darwin.send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                    if count > 0 { offset += count; continue }
                    if count < 0 && errno == EINTR { continue }
                    if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        try wait(fd, for: Int16(POLLOUT)); continue
                    }
                    try check()
                    throw Failure("USB 数据发送失败")
                }
            }
        }

        private func readExactly(_ count: Int, from fd: Int32) throws -> Data {
            var data = Data(count: count)
            try data.withUnsafeMutableBytes { bytes in
                var offset = 0
                while offset < count {
                    try check()
                    let received = Darwin.recv(fd, bytes.baseAddress!.advanced(by: offset), count - offset, 0)
                    if received > 0 { offset += received; continue }
                    if received < 0 && errno == EINTR { continue }
                    if received < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        try wait(fd, for: Int16(POLLIN)); continue
                    }
                    try check()
                    throw Failure("USB 连接提前关闭或读取失败")
                }
            }
            return data
        }

        private func integer(_ data: Data, offset: Int, bigEndian: Bool) -> UInt32 {
            let bytes = data[offset..<(offset + 4)]
            return bytes.reduce(UInt32(0)) { result, byte in
                bigEndian ? (result << 8) | UInt32(byte) : (result >> 8) | (UInt32(byte) << 24)
            }
        }

        private func encoded(_ value: UInt32, bigEndian: Bool) -> Data {
            var number = bigEndian ? value.bigEndian : value.littleEndian
            return withUnsafeBytes(of: &number) { Data($0) }
        }

        private func request(_ values: [String: Any], tag: UInt32, fd: Int32) throws -> [String: Any] {
            let payload = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
            var packet = encoded(UInt32(payload.count + 16), bigEndian: false)
            packet.append(encoded(1, bigEndian: false))
            packet.append(encoded(8, bigEndian: false))
            packet.append(encoded(tag, bigEndian: false))
            packet.append(payload)
            try writeAll(packet, to: fd)
            let header = try readExactly(16, from: fd)
            let length = integer(header, offset: 0, bigEndian: false)
            guard length > 16, length <= maximumMuxPayload + 16,
                  integer(header, offset: 4, bigEndian: false) == 1,
                  integer(header, offset: 8, bigEndian: false) == 8,
                  integer(header, offset: 12, bigEndian: false) == tag else {
                throw Failure("USB 服务响应格式无效")
            }
            let response = try readExactly(Int(length) - 16, from: fd)
            guard let plist = try? PropertyListSerialization.propertyList(from: response, options: [], format: nil),
                  let dictionary = plist as? [String: Any] else {
                throw Failure("USB 服务响应格式无效")
            }
            return dictionary
        }

        private func connect(port: UInt16) throws -> Int32 {
            var fd = try openSocket()
            let list = try request(["MessageType": "ListDevices", "ClientVersionString": "MacPilot", "ProgName": "MacPilot"], tag: 1, fd: fd)
            let deviceID = try USBTransport.wiredDevice(in: list)
            closeSocket()
            fd = try openSocket()
            let response = try request(["MessageType": "Connect", "ClientVersionString": "MacPilot", "ProgName": "MacPilot", "DeviceID": deviceID, "PortNumber": UInt32(port.bigEndian)], tag: 2, fd: fd)
            guard response["MessageType"] as? String == "Result", let result = response["Number"] as? Int, result == 0 else {
                throw Failure("请在 iPhone 前台打开PilotNest并开启服务")
            }
            return fd
        }

        func ping(_ code: String) throws {
            defer { closeSocket() }
            let fd = try connect(port: 39358)
            try writeAll(Data("TWIN1 \(code) PING\r\n\r\n".utf8), to: fd)
            guard try readExactly(6, from: fd) == Data("OK\r\n\r\n".utf8) else {
                throw Failure("手机未确认会话码")
            }
        }

        func takeTunnel() throws -> Int32 {
            defer { closeSocket() }
            let fd = try connect(port: 39358)
            lock.lock()
            descriptor = -1
            lock.unlock()
            return fd
        }

    }
}
#endif
