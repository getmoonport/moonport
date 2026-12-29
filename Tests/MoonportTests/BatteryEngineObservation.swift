import Darwin
import Dispatch
import Foundation

final class BatteryEngineObservation {
    typealias Object = BatteryWorkerJSON.Object

    private let lock = NSLock()
    private var descriptor: Int32?
    private var identity: Object = [:]
    private var sequence = 0
    private var nextIndex = 1
    private var removing: (action: String, actual: Data)?
    private var failure: BatteryWorkerError?

    deinit {
        if let descriptor { close(descriptor) }
    }

    func connect(descriptor: Int32, reservation: Object) throws {
        try lock.withLock {
            try batteryWorkerRequire(self.descriptor == nil, "engine observer already connected")
            var peer = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let connected = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(descriptor, $0, &length) }
            }
            var type: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            let flags = fcntl(descriptor, F_GETFD)
            try batteryWorkerRequire(descriptor > 2 && flags >= 0 && connected == 0 && Int32(peer.ss_family) == AF_UNIX
                                     && getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &type, &size) == 0 && type == SOCK_STREAM,
                                     "expected connected UNIX stream engine observer socket")
            var one: Int32 = 1
            try batteryWorkerRequire(setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, size) == 0
                                     && fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0,
                                     "cannot seal engine observer socket")
            identity = ["version": 1, "run": reservation["run"]!, "launch": reservation["launch"]!,
                        "planSHA": reservation["planSHA"]!, "pid": getpid()]
            self.descriptor = descriptor
        }
    }

    func appended(_ row: Object) throws {
        try observe { descriptor, deadline in
            guard let action = row["action"] as? String, let actual = row["actual"] as? Object,
                  let result = row["result"] as? Object, BatteryWorkerJSON.integer(row["index"]) == nextIndex else {
                throw BatteryWorkerError("invalid engine observer receipt")
            }
            if let removing {
                let bytes = try BatteryWorkerJSON.frame(actual)
                try batteryWorkerRequire(action == removing.action && bytes == removing.actual,
                                         "engine observer removal result differs from its request")
            } else if isRemoval(action) {
                try batteryWorkerRequire(result["status"] as? String == "error", "unpaired engine observer removal success")
            }
            try exchange(descriptor, deadline, step: "appended", action: action, actual: actual)
            removing = nil
            nextIndex += 1
        }
    }

    func beforeRemoval(_ action: String, actual: Object) throws {
        try observe { descriptor, deadline in
            try batteryWorkerRequire(isRemoval(action) && removing == nil, "invalid overlapping engine observer removal")
            let bytes = try BatteryWorkerJSON.frame(actual)
            try exchange(descriptor, deadline, step: "removing", action: action, actual: actual)
            removing = (action, bytes)
        }
    }

    private func isRemoval(_ action: String) -> Bool { action == "raw-remove" || action == "capture-remove" }

    private func observe(_ body: (Int32, UInt64) throws -> Void) throws {
        try lock.withLock {
            if let failure { throw failure }
            guard let descriptor else { throw BatteryWorkerError("missing engine observer socket") }
            let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            do {
                try body(descriptor, deadline)
            } catch {
                let fault = BatteryWorkerError("engine observer failed: \(error)")
                failure = fault
                throw fault
            }
        }
    }

    private func exchange(_ descriptor: Int32, _ deadline: UInt64, step: String, action: String, actual: Object) throws {
        try requireNoPendingReply(descriptor, deadline)
        sequence += 1
        var envelope = identity
        envelope["seq"] = sequence
        envelope["index"] = nextIndex
        envelope["step"] = step
        envelope["action"] = action
        var request = envelope
        request["actual"] = actual
        try send(BatteryWorkerJSON.frame(request), to: descriptor, deadline: deadline)
        let reply = try BatteryWorkerJSON.object(read(from: descriptor, deadline: deadline))
        try BatteryWorkerJSON.fields(reply, "version run launch planSHA pid seq index step action decision")
        for key in ["version", "pid", "seq", "index"] {
            try batteryWorkerRequire(BatteryWorkerJSON.integer(reply[key]) == BatteryWorkerJSON.integer(envelope[key]),
                                     "engine observer reply differs at \(key)")
        }
        for key in ["run", "launch", "planSHA", "step", "action"] {
            try batteryWorkerRequire(reply[key] as? String == envelope[key] as? String,
                                     "engine observer reply differs at \(key)")
        }
        try batteryWorkerRequire(reply["decision"] as? String == "ack", "engine observer did not acknowledge \(step) \(action)")
        try requireNoPendingReply(descriptor, deadline)
    }

    private func send(_ data: Data, to descriptor: Int32, deadline: UInt64) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(descriptor, for: Int16(POLLOUT), deadline: deadline)
                let count = Darwin.send(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, MSG_DONTWAIT)
                if count > 0 {
                    offset += count
                } else if count == 0 || !Self.retryable(errno) {
                    throw BatteryWorkerError("engine observer send failed (\(count), errno \(errno))")
                }
            }
        }
    }

    private func read(from descriptor: Int32, deadline: UInt64) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            try wait(descriptor, for: Int16(POLLIN), deadline: deadline)
            let count = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress!, $0.count, MSG_DONTWAIT) }
            if count > 0 {
                let received = buffer.prefix(count)
                data.append(contentsOf: received)
                if let lf = received.firstIndex(of: 10) {
                    try batteryWorkerRequire(lf == received.index(before: received.endIndex),
                                             "duplicate or trailing engine observer reply")
                    return data
                }
            } else if count == 0 {
                throw BatteryWorkerError("engine observer reply EOF after \(data.count) bytes")
            } else if !Self.retryable(errno) {
                throw BatteryWorkerError("engine observer receive failed (errno \(errno))")
            }
        }
    }

    private func requireNoPendingReply(_ descriptor: Int32, _ deadline: UInt64) throws {
        while true {
            _ = try remaining(deadline)
            var byte: UInt8 = 0
            let count = recv(descriptor, &byte, 1, MSG_DONTWAIT | MSG_PEEK)
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return }
            if count < 0 && errno == EINTR { continue }
            if count == 0 { throw BatteryWorkerError("engine observer reply EOF") }
            throw BatteryWorkerError("premature, duplicate or unreadable engine observer reply")
        }
    }

    private func wait(_ descriptor: Int32, for events: Int16, deadline: UInt64) throws {
        var event = pollfd(fd: descriptor, events: events, revents: 0)
        while true {
            let milliseconds = try remaining(deadline)
            let status = poll(&event, 1, milliseconds)
            if status > 0 {
                _ = try remaining(deadline)
                return
            }
            if status < 0 && errno != EINTR {
                throw BatteryWorkerError("engine observer poll failed (errno \(errno))")
            }
        }
    }

    private func remaining(_ deadline: UInt64) throws -> Int32 {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline else { throw BatteryWorkerError("engine observer exchange exceeded five seconds") }
        return Int32((deadline - now + 999_999) / 1_000_000)
    }

    private static func retryable(_ code: Int32) -> Bool { code == EINTR || code == EAGAIN || code == EWOULDBLOCK }
}
