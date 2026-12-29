#if os(macOS)
import Foundation
import Darwin

private final class SOCKSStart {
    weak var job: StreamJob?
    let deadline: TimeInterval
    init(job: StreamJob, deadline: TimeInterval) { self.job = job; self.deadline = deadline }
}

enum SOCKSRequest {
    private static let startsLock = NSLock()
    private static var starts: [ObjectIdentifier: SOCKSStart] = [:]
    private static let timeout: TimeInterval = 8

    // isSOCKS and negotiate must be called serially for the same job.
    static func isSOCKS(_ job: StreamJob) throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var byte: UInt8 = 0
        while true {
            try wait(job.input, events: Int16(POLLIN), deadline: deadline)
            let count = recv(job.input, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
            if count == 1 {
                if byte == 5 {
                    startsLock.lock()
                    starts = starts.filter { $0.value.job != nil }
                    starts[ObjectIdentifier(job)] = SOCKSStart(job: job, deadline: deadline)
                    startsLock.unlock()
                    return true
                }
                return false
            }
            if count == 0 { throw LabFailure("连接已关闭") }
            if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK { throw LabFailure("无法识别代理协议") }
        }
    }

    static func negotiate(_ job: StreamJob) throws -> String {
        startsLock.lock()
        let saved = starts.removeValue(forKey: ObjectIdentifier(job))
        startsLock.unlock()
        let deadline = saved?.job === job ? saved!.deadline : ProcessInfo.processInfo.systemUptime + timeout
        let greeting = try read(job.input, count: 2, deadline: deadline)
        guard greeting[0] == 5, greeting[1] > 0 else { throw LabFailure("SOCKS 协商无效") }
        let methods = try read(job.input, count: Int(greeting[1]), deadline: deadline)
        guard supportsAnonymous(version: greeting[0], methods: methods) else {
            try send(job.input, bytes: [5, 0xff], deadline: deadline)
            throw LabFailure("SOCKS 不支持认证方式")
        }
        try send(job.input, bytes: [5, 0], deadline: deadline)

        let prefix = try read(job.input, count: 4, deadline: deadline)
        guard prefix[0] == 5, prefix[2] == 0 else {
            try? send(job.input, bytes: response(success: false, failure: 1), deadline: deadline)
            throw LabFailure("SOCKS 请求无效")
        }
        guard prefix[1] == 1 else {
            try? send(job.input, bytes: response(success: false, failure: 7), deadline: deadline)
            throw LabFailure("仅支持 SOCKS CONNECT")
        }
        var request = prefix
        switch prefix[3] {
        case 1:
            request += try read(job.input, count: 6, deadline: deadline)
        case 3:
            let length = try read(job.input, count: 1, deadline: deadline)[0]
            request.append(length)
            request += try read(job.input, count: Int(length) + 2, deadline: deadline)
        default:
            try? send(job.input, bytes: response(success: false, failure: 8), deadline: deadline)
            throw LabFailure("仅支持 IPv4 和域名")
        }
        do { return try host(request) }
        catch {
            try? send(job.input, bytes: response(success: false, failure: 2), deadline: deadline)
            throw error
        }
    }

    static func reply(_ job: StreamJob, success: Bool) throws {
        try job.write(Data(response(success: success, failure: 1)), to: job.input)
    }

    // Pure helpers are also usable in tests without opening sockets or resolving DNS.
    static func supportsAnonymous(version: UInt8, methods: [UInt8]) -> Bool {
        version == 5 && !methods.isEmpty && methods.contains(0)
    }

    static func host(_ request: [UInt8]) throws -> String {
        guard request.count >= 4, request[0] == 5, request[1] == 1, request[2] == 0 else {
            throw LabFailure("SOCKS 请求无效")
        }
        let name: String
        switch request[3] {
        case 1:
            guard request.count == 10 else { throw LabFailure("SOCKS IPv4 长度无效") }
            name = request[4..<8].map { String($0) }.joined(separator: ".")
            guard PublicIPv4.allowed(name) else { throw LabFailure("目标不是公网 IPv4") }
        case 3:
            guard request.count >= 7 else { throw LabFailure("SOCKS 域名长度无效") }
            let length = Int(request[4])
            guard length > 0, request.count == length + 7,
                  let domain = String(bytes: request[5..<(5 + length)], encoding: .ascii) else {
                throw LabFailure("SOCKS 域名无效")
            }
            name = domain.lowercased()
            var address = in_addr()
            if name.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 {
                guard PublicIPv4.allowed(name) else { throw LabFailure("目标不是公网 IPv4") }
            } else {
                let labels = name.split(separator: ".", omittingEmptySubsequences: false)
                let bytes = Array(name.utf8)
                guard bytes.count <= 253, labels.count >= 2,
                      !name.hasSuffix(".local"), !name.hasSuffix(".localhost"),
                      bytes.contains(where: { (97...122).contains($0) }),
                      labels.allSatisfy({ label in
                          (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                          label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
                      }) else { throw LabFailure("SOCKS 域名无效") }
            }
        default:
            throw LabFailure("仅支持 IPv4 和域名")
        }
        guard request[request.count - 2] == 1, request[request.count - 1] == 187 else {
            throw LabFailure("仅支持 443 端口")
        }
        return name
    }

    static func response(success: Bool, failure: UInt8 = 1) -> [UInt8] {
        [5, success ? 0 : failure, 0, 1, 0, 0, 0, 0, 0, 0]
    }

    private static func wait(_ fd: Int32, events: Int16, deadline: TimeInterval) throws {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw LabFailure("SOCKS 协商超时") }
            var item = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&item, 1, Int32(min(remaining * 1000 + 1, 1000)))
            if result < 0 { if errno == EINTR { continue }; throw LabFailure("SOCKS 等待失败") }
            if result == 0 { continue }
            guard item.revents & Int16(POLLERR | POLLNVAL) == 0 else { throw LabFailure("SOCKS 连接已关闭") }
            if item.revents & events != 0 { return }
            if item.revents & Int16(POLLHUP) != 0 { throw LabFailure("SOCKS 连接已关闭") }
        }
    }

    private static func read(_ fd: Int32, count: Int, deadline: TimeInterval) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            try wait(fd, events: Int16(POLLIN), deadline: deadline)
            let n = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress!.advanced(by: offset), count - offset, MSG_DONTWAIT) }
            if n > 0 { offset += n }
            else if n == 0 { throw LabFailure("SOCKS 请求未完成") }
            else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK { throw LabFailure("SOCKS 读取失败") }
        }
        return bytes
    }

    private static func send(_ fd: Int32, bytes: [UInt8], deadline: TimeInterval) throws {
        var offset = 0
        while offset < bytes.count {
            try wait(fd, events: Int16(POLLOUT), deadline: deadline)
            let n = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: offset), bytes.count - offset, MSG_DONTWAIT) }
            if n > 0 { offset += n }
            else if n == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) { throw LabFailure("SOCKS 写入失败") }
        }
    }
}
#endif
