import Foundation
import Darwin
#if os(macOS)
import SystemConfiguration
#endif

private func nonblocking(_ fd: Int32) throws {
    let flags = fcntl(fd, F_GETFL, 0)
    guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
        throw LabFailure("无法设置非阻塞套接字")
    }
    var enabled: Int32 = 1
    guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
        throw LabFailure("无法设置套接字")
    }
}

private func monotonic() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

private func waitFor(_ fd: Int32, _ events: Int16, until deadline: TimeInterval) throws {
    while true {
        let remaining = deadline - monotonic()
        guard remaining > 0 else { throw LabFailure("连接超时") }
        var item = pollfd(fd: fd, events: events, revents: 0)
        let result = poll(&item, 1, Int32(min(remaining * 1000 + 1, 1000)))
        if result > 0 {
            guard item.revents & Int16(POLLNVAL) == 0 else { throw LabFailure("连接已关闭") }
            return
        }
        if result < 0 && errno != EINTR { throw LabFailure("连接等待失败") }
    }
}

enum PublicIPv4 {
    static func allowed(_ ip: String) -> Bool {
        var address = in_addr()
        guard ip.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return false }
        let value = UInt32(bigEndian: address.s_addr)
        func inRange(_ base: UInt32, _ mask: UInt32) -> Bool { value & mask == base }
        return !(inRange(0x00000000, 0xff000000) || inRange(0x0a000000, 0xff000000) ||
                 inRange(0x64400000, 0xffc00000) || inRange(0x7f000000, 0xff000000) ||
                 inRange(0xa9fe0000, 0xffff0000) || inRange(0xac100000, 0xfff00000) ||
                 inRange(0xc0000000, 0xffffff00) || inRange(0xc0000200, 0xffffff00) ||
                 inRange(0xc0586300, 0xffffff00) || inRange(0xc0a80000, 0xffff0000) ||
                 inRange(0xc6120000, 0xfffe0000) || inRange(0xc6336400, 0xffffff00) ||
                 inRange(0xcb007100, 0xffffff00) || inRange(0xe0000000, 0xe0000000))
    }

    static func resolve(_ host: String) throws -> String {
        var numeric = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &numeric) }) == 1 {
            guard allowed(host) else { throw LabFailure("目标不是公网 IPv4") }
            return host
        }
        // Reject ambiguous numeric addresses, IPv6, whitespace and resolver search syntax.
        let bytes = Array(host.utf8)
        guard !bytes.isEmpty, bytes.count <= 253,
              bytes.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 }),
              bytes.contains(where: { (65...90).contains($0) || (97...122).contains($0) }),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0.count <= 63 && $0.first != "-" && $0.last != "-" }) else {
            throw LabFailure("目标域名无效")
        }
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM,
                             ai_protocol: IPPROTO_TCP, ai_addrlen: 0, ai_canonname: nil,
                             ai_addr: nil, ai_next: nil)
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else {
            throw LabFailure("无法解析目标域名")
        }
        defer { freeaddrinfo(first) }
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cursor {
            if entry.pointee.ai_family == AF_INET, let address = entry.pointee.ai_addr {
                var v4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &v4, &buffer, socklen_t(buffer.count)) != nil {
                    let ip = String(cString: buffer)
                    if allowed(ip) { return ip }
                }
            }
            cursor = entry.pointee.ai_next
        }
        throw LabFailure("域名没有公网 IPv4")
    }
}

final class StreamJob: @unchecked Sendable {
    let input: Int32
    private let lock = NSLock()
    private var descriptors: Set<Int32>
    private var cancelled = false

    fileprivate init(_ fd: Int32) { input = fd; descriptors = [fd] }

    func adopt(_ fd: Int32) throws {
        lock.lock()
        if descriptors.contains(fd) { lock.unlock(); throw LabFailure("套接字已经被接管") }
        if cancelled || fd < 0 {
            lock.unlock()
            if fd >= 0 { Darwin.close(fd) }
            throw LabFailure("连接已取消")
        }
        do { try nonblocking(fd) } catch {
            _ = shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
            lock.unlock()
            throw error
        }
        descriptors.insert(fd)
        lock.unlock()
    }

    fileprivate func cancel() {
        lock.lock()
        cancelled = true
        for fd in descriptors { _ = shutdown(fd, SHUT_RDWR) }
        lock.unlock()
    }

    fileprivate func finish() {
        lock.lock()
        cancelled = true
        for fd in descriptors { _ = shutdown(fd, SHUT_RDWR); Darwin.close(fd) }
        descriptors.removeAll()
        lock.unlock()
    }

    var isStopped: Bool { lock.withLock { cancelled } }

    private func checkActive() throws {
        lock.lock(); let stopped = cancelled; lock.unlock()
        if stopped { throw LabFailure("连接已取消") }
    }

    func connectWiFi(ip: String) throws -> Int32 {
        guard PublicIPv4.allowed(ip) else { throw LabFailure("目标不是公网 IPv4") }
        try checkActive()
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw LabFailure("无法创建连接") }
        try adopt(fd)
        #if os(iOS)
        let interfaceName = "en0"
        #else
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface],
              let interface = interfaces.first(where: { SCNetworkInterfaceGetInterfaceType($0) == kSCNetworkInterfaceTypeIEEE80211 }),
              let name = SCNetworkInterfaceGetBSDName(interface) as String? else {
            throw LabFailure("无法找到 Wi-Fi 接口")
        }
        let interfaceName = name
        #endif
        var index = if_nametoindex(interfaceName)
        guard index != 0, setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout.size(ofValue: index))) == 0 else {
            throw LabFailure("无法绑定 Wi-Fi 接口")
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(443).bigEndian
        guard ip.withCString({ inet_pton(AF_INET, $0, &address.sin_addr) }) == 1 else { throw LabFailure("无效的 IPv4") }
        lock.lock()
        guard !cancelled else { lock.unlock(); throw LabFailure("连接已取消") }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        let connectError = errno
        lock.unlock()
        if result != 0 {
            guard connectError == EINPROGRESS else { throw LabFailure("Wi-Fi 连接失败") }
            try waitFor(fd, Int16(POLLOUT), until: monotonic() + 5)
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else { throw LabFailure("Wi-Fi 连接失败") }
        }
        try checkActive()
        return fd
    }

    func readHeader(_ fd: Int32, max: Int) throws -> Data {
        guard max >= 4 else { throw LabFailure("首部长度无效") }
        let deadline = monotonic() + 8
        var header = Data()
        while header.count < max {
            try checkActive()
            try waitFor(fd, Int16(POLLIN), until: deadline)
            var byte: UInt8 = 0
            let count = recv(fd, &byte, 1, 0)
            if count == 1 {
                header.append(byte)
                if header.suffix(4).elementsEqual([13, 10, 13, 10]) { return header }
            } else if count == 0 { throw LabFailure("首部未完成") }
            else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { throw LabFailure("读取首部失败") }
        }
        throw LabFailure("首部过长")
    }

    func write(_ data: Data, to fd: Int32) throws {
        var deadline = monotonic() + 180
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try checkActive()
                try waitFor(fd, Int16(POLLOUT), until: deadline)
                let count = send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                if count > 0 { offset += count; deadline = monotonic() + 180 }
                else if count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) { throw LabFailure("写入失败") }
            }
        }
    }

    func pump(_ remote: Int32, tally: @escaping @Sendable (Int, Int) -> Void) throws {
        var buffers = [[UInt8]](repeating: [UInt8](repeating: 0, count: 65536), count: 2)
        var offsets = [0, 0], lengths = [0, 0]
        var eof = [false, false], ended = [false, false]
        let fds = [input, remote]
        var lastActivity = monotonic()
        while true {
            try checkActive()
            for i in 0..<2 where eof[i] && lengths[i] == 0 && !ended[i] {
                _ = shutdown(fds[1 - i], SHUT_WR)
                ended[i] = true
            }
            if ended[0] && ended[1] { return }
            guard monotonic() - lastActivity < 180 else { throw LabFailure("连接空闲超时") }
            var items = (0..<2).map { i -> pollfd in
                var events: Int16 = 0
                if !eof[i] && lengths[i] == 0 { events |= Int16(POLLIN) }
                if lengths[1 - i] > 0 { events |= Int16(POLLOUT) }
                return pollfd(fd: events == 0 ? -1 : fds[i], events: events, revents: 0)
            }
            let result = poll(&items, nfds_t(items.count), 1000)
            if result < 0 { if errno == EINTR { continue }; throw LabFailure("转发等待失败") }
            for i in 0..<2 {
                let flags = items[i].revents
                if flags & Int16(POLLNVAL) != 0 { throw LabFailure("连接已关闭") }
                if lengths[1 - i] > 0 && flags & Int16(POLLOUT | POLLERR | POLLHUP) != 0 {
                    let j = 1 - i
                    let count = buffers[j].withUnsafeBytes { send(fds[i], $0.baseAddress!.advanced(by: offsets[j]), lengths[j], 0) }
                    if count > 0 {
                        offsets[j] += count; lengths[j] -= count; lastActivity = monotonic()
                        if j == 0 { tally(count, 0) } else { tally(0, count) }
                    } else if count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) { throw LabFailure("转发写入失败") }
                }
                if !eof[i] && lengths[i] == 0 && flags & Int16(POLLIN | POLLERR | POLLHUP) != 0 {
                    let count = buffers[i].withUnsafeMutableBytes { recv(fds[i], $0.baseAddress!, $0.count, 0) }
                    if count > 0 { offsets[i] = 0; lengths[i] = count; lastActivity = monotonic() }
                    else if count == 0 { eof[i] = true; lastActivity = monotonic() }
                    else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { throw LabFailure("转发读取失败") }
                }
            }
        }
    }
}

private final class StreamServerState: @unchecked Sendable {
    let lock = NSLock()
    let listener: Int32
    let limit: Int
    var stopped = false
    var jobs: [ObjectIdentifier: StreamJob] = [:]
    init(_ listener: Int32, _ limit: Int) { self.listener = listener; self.limit = limit }
    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        // accept is nonblocking and serialized with stop. Close before returning so
        // a rapid re-enable can bind this same port, even on a saturated queue.
        _ = shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
        for job in jobs.values { job.cancel() }
        lock.unlock()
    }
}

final class LocalStreamServer: @unchecked Sendable {
    private let lock = NSLock()
    private var state: StreamServerState?
    init() {}

    @discardableResult
    func start(port: UInt16, limit: Int, handler: @escaping @Sendable (StreamJob) -> Void) throws -> UInt16 {
        guard limit > 0 else { throw LabFailure("监听参数无效") }
        lock.lock(); defer { lock.unlock() }
        guard state == nil else { throw LabFailure("服务已经启动") }
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw LabFailure("无法创建本地监听") }
        var boundPort = port
        do {
            try nonblocking(fd)
            var reuse: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw LabFailure("不能配置本地监听")
            }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard result == 0, listen(fd, Int32(min(limit, 128))) == 0 else { throw LabFailure("无法监听本地端口") }
            if port == 0 {
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let status = withUnsafeMutablePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
                }
                guard status == 0, address.sin_port != 0 else { throw LabFailure("无法获取本地端口") }
                boundPort = UInt16(bigEndian: address.sin_port)
            }
        } catch { Darwin.close(fd); throw error }
        let current = StreamServerState(fd, limit)
        state = current
        // poll and the per-client pumps can block indefinitely. Sharing a
        // width-limited global queue can leave no worker to answer a PING.
        Self.startWorker("listener") {
            while true {
                current.lock.lock(); let stopped = current.stopped; current.lock.unlock()
                if stopped { break }
                var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let result = poll(&item, 1, 250)
                if result < 0 { if errno == EINTR { continue }; break }
                if result == 0 { continue }
                if item.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { break }
                current.lock.lock()
                guard !current.stopped else { current.lock.unlock(); break }
                let client = accept(fd, nil, nil)
                let failure = errno
                current.lock.unlock()
                if client < 0 {
                    if failure == EINTR || failure == EAGAIN || failure == EWOULDBLOCK { continue }
                    break
                }
                do { try nonblocking(client) } catch { Darwin.close(client); continue }
                let job = StreamJob(client)
                current.lock.lock()
                if current.stopped || current.jobs.count >= current.limit {
                    current.lock.unlock(); job.finish(); continue
                }
                current.jobs[ObjectIdentifier(job)] = job
                current.lock.unlock()
                // Reserve the slot before starting the worker. stop() shuts
                // down every reserved socket, including workers still starting.
                Self.startWorker("connection") {
                    handler(job)
                    current.lock.lock()
                    current.jobs.removeValue(forKey: ObjectIdentifier(job))
                    job.finish()
                    current.lock.unlock()
                }
            }
            current.stop()
        }
        return boundPort
    }

    private static func startWorker(_ role: String, _ work: @escaping @Sendable () -> Void) {
        let thread = Thread {
            autoreleasepool { work() }
        }
        thread.name = "MacPilot.DualLink." + role
        thread.qualityOfService = .utility
        thread.start()
    }

    deinit { stop() }

    func stop() {
        lock.lock()
        let previous = state
        state = nil
        previous?.stop()
        lock.unlock()
    }
}
