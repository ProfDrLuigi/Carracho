import Foundation
import Dispatch
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct LegacyTrackerRuntimeStatus: Equatable {
    var isRunning: Bool
    var port: UInt16?
    var registeredServers: Int
}

enum LegacyTrackerRuntimeError: LocalizedError {
    case alreadyRunning
    case socket(String)
    case protocolFailure(String)
    case stopped

    var errorDescription: String? {
        switch self {
        case .alreadyRunning: return "The tracker is already running."
        case let .socket(message): return "Tracker socket error: \(message)"
        case let .protocolFailure(message): return "Tracker protocol error: \(message)"
        case .stopped: return "The tracker stopped."
        }
    }
}

final class LegacyTrackerRuntime {
    private struct Key: Hashable {
        var ipv4: Data
        var port: UInt16
    }
    private struct Registration {
        var entry: LegacyTrackerServerEntry
        var lastSeen: Date
    }

    var onLog: ((String) -> Void)?
    var onStatus: ((LegacyTrackerRuntimeStatus) -> Void)?

    private let expirationInterval: TimeInterval
    private let cleanupInterval: TimeInterval
    private let stateLock = NSLock()
    private var listenerFD: Int32 = -1
    private var registrationFD: Int32 = -1
    private var boundPort: UInt16?
    private var running = false
    private var runID = UUID()
    private var approvedEndpoints: Set<Key> = []
    private var registrations: [Key: Registration] = [:]
    private var pendingRegistrations: [Key: LegacyTrackerServerEntry] = [:]
    private let acceptQueue = DispatchQueue(label: "com.carracho.tracker.accept", qos: .userInitiated)
    private let registrationQueue = DispatchQueue(label: "com.carracho.tracker.registration", qos: .utility)
    private let verificationQueue = DispatchQueue(label: "com.carracho.tracker.verification", qos: .utility)
    private let cleanupQueue = DispatchQueue(label: "com.carracho.tracker.cleanup", qos: .utility)
    private let timerLock = NSLock()
    private var cleanupTimer: DispatchSourceTimer?

    /// Classic servers refresh tracker registration every five minutes. The modern tracker
    /// expires a server after two missed refresh cycles; tests may inject shorter intervals.
    init(expirationInterval: TimeInterval = 600, cleanupInterval: TimeInterval = 60) {
        self.expirationInterval = max(0.05, expirationInterval)
        self.cleanupInterval = max(0.05, cleanupInterval)
    }

    deinit { stop() }

    var status: LegacyTrackerRuntimeStatus {
        stateLock.lock(); defer { stateLock.unlock() }
        return LegacyTrackerRuntimeStatus(isRunning: running, port: boundPort,
                                          registeredServers: registrations.count)
    }

    @discardableResult
    func start(port: UInt16 = LegacyTrackerProtocol.port, approvedEndpoints: [String] = []) throws -> UInt16 {
        let approved = try Set(approvedEndpoints.map { endpoint in
            let parts = endpoint.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let ipv4 = TrackerSocket.ipv4Data(String(parts[0])),
                  let port = UInt16(parts[1]), port > 0 else {
                throw LegacyTrackerRuntimeError.protocolFailure("invalid approved server endpoint \(endpoint); expected IPv4:port")
            }
            return Key(ipv4: ipv4, port: port)
        })
        stateLock.lock()
        if running { stateLock.unlock(); throw LegacyTrackerRuntimeError.alreadyRunning }
        var listener: Int32 = -1
        let actualPort: UInt16
        let registrationSocket: Int32
        do {
            listener = try TrackerSocket.makeListener(port: port)
            actualPort = try TrackerSocket.localPort(fd: listener)
            registrationSocket = try TrackerSocket.makeDatagramListener(port: actualPort)
        } catch {
            TrackerSocket.shutdownAndClose(listener)
            stateLock.unlock()
            throw error
        }
        let id = UUID()
        runID = id
        self.approvedEndpoints = approved
        listenerFD = listener
        registrationFD = registrationSocket
        boundPort = actualPort
        running = true
        stateLock.unlock()
        emitStatus()
        log("Tracker listening on TCP/UDP \(actualPort) with \(approved.count) approved server endpoints")
        acceptQueue.async { [weak self, listener] in self?.acceptLoop(fd: listener, runID: id) }
        registrationQueue.async { [weak self] in self?.registrationLoop(fd: registrationSocket, runID: id) }
        scheduleCleanup()
        return actualPort
    }

    func stop() {
        stateLock.lock()
        guard running || listenerFD >= 0 || registrationFD >= 0 else { stateLock.unlock(); return }
        running = false
        let fd = listenerFD
        let udpFD = registrationFD
        listenerFD = -1
        registrationFD = -1
        boundPort = nil
        registrations.removeAll()
        pendingRegistrations.removeAll()
        stateLock.unlock()
        cancelCleanup()
        if fd >= 0 { TrackerSocket.shutdownAndClose(fd) }
        if udpFD >= 0 { TrackerSocket.closeDatagram(udpFD) }
        emitStatus()
        log("Tracker stopped")
    }

    func entries(now: Date = Date()) -> [LegacyTrackerServerEntry] {
        pruneExpired(now: now)
        stateLock.lock(); defer { stateLock.unlock() }
        return registrations.values.map(\.entry).sorted { lhs, rhs in
            let left = String(data: lhs.serverName, encoding: .macOSRoman) ?? ""
            let right = String(data: rhs.serverName, encoding: .macOSRoman) ?? ""
            let comparison = left.localizedCaseInsensitiveCompare(right)
            if comparison != .orderedSame { return comparison == .orderedAscending }
            if lhs.ipv4 != rhs.ipv4 { return lhs.ipv4.lexicographicallyPrecedes(rhs.ipv4) }
            return lhs.port < rhs.port
        }
    }

    @discardableResult
    func pruneExpired(now: Date = Date()) -> Int {
        stateLock.lock()
        let before = registrations.count
        registrations = registrations.filter { now.timeIntervalSince($0.value.lastSeen) <= expirationInterval }
        let removed = before - registrations.count
        stateLock.unlock()
        if removed > 0 {
            log("Expired \(removed) tracker registration\(removed == 1 ? "" : "s")")
            emitStatus()
        }
        return removed
    }

    private func acceptLoop(fd: Int32, runID: UUID) {
        while true {
            stateLock.lock(); let shouldRun = running && self.runID == runID; stateLock.unlock()
            guard shouldRun else { return }
            do {
                let accepted = try TrackerSocket.accept(fd: fd)
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    defer { TrackerSocket.shutdownAndClose(accepted.fd) }
                    do { try self?.handleConnection(fd: accepted.fd, peerIP: accepted.peerIP, runID: runID) }
                    catch { self?.log("Tracker connection from \(accepted.peerIP) failed: \(error.localizedDescription)") }
                }
            } catch {
                stateLock.lock(); let stillRunning = running && self.runID == runID; stateLock.unlock()
                if stillRunning { log("Tracker accept failed: \(error.localizedDescription)") }
                return
            }
        }
    }

    private func registrationLoop(fd: Int32, runID: UUID) {
        while true {
            stateLock.lock()
            let shouldRun = running && self.runID == runID
            stateLock.unlock()
            guard shouldRun else { return }
            do {
                let datagram = try TrackerSocket.receiveDatagram(fd: fd, maximumBytes: 256)
                let registration = try LegacyTrackerRegistration.decode(datagram.data)
                try verifyRegistration(registration, peerIP: datagram.peerIP, runID: runID)
            } catch {
                stateLock.lock()
                let stillRunning = running && self.runID == runID
                stateLock.unlock()
                if stillRunning {
                    log("Tracker UDP registration failed: \(error.localizedDescription)")
                    continue
                }
                return
            }
        }
    }

    private func handleConnection(fd: Int32, peerIP: String, runID: UUID) throws {
        let magic = try TrackerSocket.readExactly(fd: fd, count: 4)
        if magic == LegacyTrackerProtocol.queryMagic {
            let operation = try TrackerSocket.readExactly(fd: fd, count: LegacyTrackerProtocol.listQuery.count)
            guard operation == LegacyTrackerProtocol.listQuery else {
                throw LegacyTrackerRuntimeError.protocolFailure("unknown tracker query operation")
            }
            let list = entries()
            try TrackerSocket.writeAll(fd: fd, data: try LegacyTrackerProtocol.encodeListResponse(list))
            log("Tracker list served to \(peerIP): \(list.count) server\(list.count == 1 ? "" : "s")")
            return
        }
        if magic == LegacyTrackerProtocol.registrationMagic {
            var wire = magic
            wire.append(try TrackerSocket.readExactly(fd: fd, count: 6)) // IPv4 + port
            let nameLengthData = try TrackerSocket.readExactly(fd: fd, count: 1)
            guard let nameLength = nameLengthData.first else { throw LegacyTrackerRuntimeError.protocolFailure("missing tracker server-name length") }
            wire.append(nameLengthData)
            wire.append(try TrackerSocket.readExactly(fd: fd, count: Int(nameLength)))
            let descriptionLengthData = try TrackerSocket.readExactly(fd: fd, count: 1)
            guard let descriptionLength = descriptionLengthData.first else { throw LegacyTrackerRuntimeError.protocolFailure("missing tracker description length") }
            wire.append(descriptionLengthData)
            wire.append(try TrackerSocket.readExactly(fd: fd, count: Int(descriptionLength)))
            wire.append(try TrackerSocket.readExactly(fd: fd, count: 6)) // users + flags
            let registration = try LegacyTrackerRegistration.decode(wire)
            try verifyRegistration(registration, peerIP: peerIP, runID: runID)
            return
        }
        throw LegacyTrackerRuntimeError.protocolFailure("unknown tracker magic/version")
    }

    private func verifyRegistration(_ registration: LegacyTrackerRegistration, peerIP: String, runID: UUID) throws {
        guard registration.serverName.count <= LegacyTrackerProtocol.maxRegistrationServerNameBytes,
              registration.description.count <= LegacyTrackerProtocol.maxRegistrationDescriptionBytes else {
            throw LegacyTrackerRuntimeError.protocolFailure("Classic Tracker registration exceeds 40/100-byte text limits")
        }
        guard let ipv4 = TrackerSocket.ipv4Data(peerIP) else {
            throw LegacyTrackerRuntimeError.protocolFailure("registration peer has no usable IPv4 address")
        }
        let key = Key(ipv4: ipv4, port: registration.port)
        let entry = LegacyTrackerServerEntry(ipv4: ipv4, port: registration.port,
                                             serverName: registration.serverName, description: registration.description,
                                             users: registration.users, flags: registration.flags)
        stateLock.lock()
        guard running, self.runID == runID, approvedEndpoints.contains(key) else {
            stateLock.unlock()
            return
        }
        let alreadyPending = pendingRegistrations[key] != nil
        pendingRegistrations[key] = entry
        stateLock.unlock()
        guard !alreadyPending else { return }
        verificationQueue.async { [weak self] in
            self?.finishVerification(key: key, peerIP: peerIP, runID: runID)
        }
    }

    private func finishVerification(key: Key, peerIP: String, runID: UUID) {
        stateLock.lock()
        let shouldVerify = running && self.runID == runID
        stateLock.unlock()
        guard shouldVerify else { return }
        let verified = (try? TrackerSocket.verifyCarrachoServer(host: peerIP, port: key.port)) != nil
        stateLock.lock()
        guard running, self.runID == runID, let entry = pendingRegistrations.removeValue(forKey: key) else {
            stateLock.unlock()
            return
        }
        if verified {
            registrations[key] = Registration(entry: entry, lastSeen: Date())
        } else {
            registrations.removeValue(forKey: key)
        }
        stateLock.unlock()
        emitStatus()
        if verified {
            let name = String(data: entry.serverName, encoding: .macOSRoman) ?? "?"
            log("Tracker registration verified from \(peerIP):\(key.port): \(name) (\(entry.users) users)")
        } else {
            log("Tracker registration rejected from \(peerIP):\(key.port): Carracho handshake failed")
        }
    }

    private func scheduleCleanup() {
        cancelCleanup()
        guard status.isRunning else { return }
        let timer = DispatchSource.makeTimerSource(queue: cleanupQueue)
        timer.schedule(deadline: .now() + cleanupInterval, repeating: cleanupInterval,
                       leeway: .milliseconds(Int(min(cleanupInterval * 100, 1000))))
        timer.setEventHandler { [weak self] in _ = self?.pruneExpired() }
        timerLock.lock(); cleanupTimer = timer; timerLock.unlock()
        timer.resume()
    }

    private func cancelCleanup() {
        timerLock.lock(); let timer = cleanupTimer; cleanupTimer = nil; timerLock.unlock()
        timer?.cancel()
    }

    private func emitStatus() { onStatus?(status) }
    private func log(_ message: String) { onLog?(message) }
}

private enum TrackerSocket {
    #if canImport(Darwin)
    static let streamType = SOCK_STREAM
    static let datagramType = SOCK_DGRAM
    #else
    static let streamType = Int32(SOCK_STREAM.rawValue)
    static let datagramType = Int32(SOCK_DGRAM.rawValue)
    #endif

    static func verifyCarrachoServer(host: String, port: UInt16) throws {
        do {
            try verifyHandshake(host: host, port: port, clientVersion: CarrachoModernCrypto.clientHelloVersion)
        } catch {
            try verifyHandshake(host: host, port: port, clientVersion: 1)
        }
    }

    private static func verifyHandshake(host: String, port: UInt16, clientVersion: UInt16) throws {
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else { throw socketError("socket") }
        defer { closeFD(fd) }
        #if canImport(Darwin)
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &address.sin_addr) }) == 1 else {
            throw LegacyTrackerRuntimeError.protocolFailure("invalid server IPv4 address")
        }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw socketError("fcntl") }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected != 0 {
            guard errno == EINPROGRESS else { throw socketError("connect") }
            var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout.size(ofValue: error))
            guard poll(&event, 1, 1500) == 1,
                  getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else {
                throw LegacyTrackerRuntimeError.socket("server connection failed or timed out")
            }
        }
        guard fcntl(fd, F_SETFL, 0) == 0 else { throw socketError("fcntl") }
        var timeout = timeval(tv_sec: 1, tv_usec: 500_000)
        let timeoutSize = socklen_t(MemoryLayout.size(ofValue: timeout))
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, timeoutSize) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, timeoutSize) == 0 else {
            throw socketError("setsockopt(timeout)")
        }
        try writeAll(fd: fd, data: LegacyWire.clientHello(version: clientVersion))
        let classicHello = LegacyWire.serverHello()
        let hello = try readProbeBytes(fd: fd, count: classicHello.count)
        guard hello == classicHello ||
                (clientVersion == CarrachoModernCrypto.clientHelloVersion &&
                 hello == LegacyWire.serverHello(version: CarrachoModernCrypto.serverHelloVersion)) else {
            throw LegacyTrackerRuntimeError.protocolFailure("invalid Carracho server hello")
        }
        var frame = try readProbeBytes(fd: fd, count: 4)
        var cursor = LegacyByteCursor(frame)
        let length = Int(try cursor.readUInt32BE())
        guard length > 0, length <= 256, length.isMultiple(of: 8) else {
            throw LegacyTrackerRuntimeError.protocolFailure("invalid Carracho login challenge length")
        }
        frame.append(try readProbeBytes(fd: fd, count: length))
        let packet = try LegacyControlCodec.decode(frame, key: LegacyAuthentication.initialControlKey)
        guard packet.command == LegacyCommand.challenge, packet.firstField(type: 1)?.value.count == 12 else {
            throw LegacyTrackerRuntimeError.protocolFailure("invalid Carracho login challenge")
        }
    }

    private static func readProbeBytes(fd: Int32, count: Int) throws -> Data {
        var data = Data(count: count)
        let received = data.withUnsafeMutableBytes { raw in
            recv(fd, raw.baseAddress, count, Int32(MSG_WAITALL))
        }
        guard received == count else {
            throw LegacyTrackerRuntimeError.socket("server closed connection or handshake timed out")
        }
        return data
    }

    static func makeListener(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else { throw socketError("socket") }
        do {
            var yes: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0 else {
                throw socketError("setsockopt(SO_REUSEADDR)")
            }
            #if canImport(Darwin)
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
            #endif
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr = in_addr(s_addr: INADDR_ANY)
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else { throw socketError("bind") }
            guard listen(fd, 64) == 0 else { throw socketError("listen") }
            return fd
        } catch {
            closeFD(fd)
            throw error
        }
    }

    static func makeDatagramListener(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, datagramType, 0)
        guard fd >= 0 else { throw socketError("socket(SOCK_DGRAM)") }
        do {
            var yes: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes,
                             socklen_t(MemoryLayout.size(ofValue: yes))) == 0 else {
                throw socketError("setsockopt(SO_REUSEADDR)")
            }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr = in_addr(s_addr: INADDR_ANY)
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else { throw socketError("bind(SOCK_DGRAM)") }
            return fd
        } catch {
            closeFD(fd)
            throw error
        }
    }

    static func localPort(fd: Int32) throws -> UInt16 {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard result == 0 else { throw socketError("getsockname") }
        return UInt16(bigEndian: address.sin_port)
    }

    static func accept(fd: Int32) throws -> (fd: Int32, peerIP: String) {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let clientFD = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { platformAccept(fd, $0, &length) }
        }
        guard clientFD >= 0 else { throw socketError("accept") }
        #if canImport(Darwin)
        var yes: Int32 = 1
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        #endif
        return (clientFD, peerAddress(storage))
    }

    static func receiveDatagram(fd: Int32, maximumBytes: Int) throws -> (data: Data, peerIP: String) {
        guard maximumBytes > 0 else {
            throw LegacyTrackerRuntimeError.protocolFailure("invalid tracker datagram limit")
        }
        // One byte beyond the Classic 256-byte limit lets us reject oversized datagrams
        // instead of accepting a silently truncated CTT packet.
        var buffer = [UInt8](repeating: 0, count: maximumBytes + 1)
        let bufferCapacity = buffer.count
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let received = buffer.withUnsafeMutableBytes { raw -> Int in
            withUnsafeMutablePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    platformRecvFrom(fd, raw.baseAddress, bufferCapacity, $0, &length)
                }
            }
        }
        if received < 0 {
            if errno == EINTR { return try receiveDatagram(fd: fd, maximumBytes: maximumBytes) }
            throw socketError("recvfrom")
        }
        guard received <= maximumBytes else {
            throw LegacyTrackerRuntimeError.protocolFailure("tracker registration exceeds 256 bytes")
        }
        return (Data(buffer.prefix(received)), peerAddress(storage))
    }

    static func readExactly(fd: Int32, count: Int) throws -> Data {
        guard count >= 0 else { throw LegacyTrackerRuntimeError.protocolFailure("negative read length") }
        var result = Data(count: count)
        var offset = 0
        try result.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < count {
                let n = platformRecv(fd, base.advanced(by: offset), count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw socketError("recv")
                }
                if n == 0 { throw LegacyTrackerRuntimeError.stopped }
                offset += n
            }
        }
        return result
    }

    static func writeAll(fd: Int32, data: Data) throws {
        var offset = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < data.count {
                let n = platformSend(fd, base.advanced(by: offset), data.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw socketError("send")
                }
                guard n > 0 else { throw LegacyTrackerRuntimeError.stopped }
                offset += n
            }
        }
    }

    static func ipv4Data(_ value: String) -> Data? {
        var address = in_addr()
        guard value.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Data($0.prefix(4)) }
    }

    static func shutdownAndClose(_ fd: Int32) {
        guard fd >= 0 else { return }
        _ = shutdown(fd, Int32(SHUT_RDWR))
        closeFD(fd)
    }

    static func closeDatagram(_ fd: Int32) {
        guard fd >= 0 else { return }
        closeFD(fd)
    }

    private static func peerAddress(_ storage: sockaddr_storage) -> String {
        var copy = storage
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return withUnsafePointer(to: &copy) { pointer -> String in
            if Int32(storage.ss_family) == AF_INET {
                return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                    var addr = p.pointee.sin_addr
                    guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)) != nil else { return "unknown" }
                    return String(cString: buffer)
                }
            }
            return "unknown"
        }
    }

    private static func socketError(_ operation: String) -> LegacyTrackerRuntimeError {
        LegacyTrackerRuntimeError.socket("\(operation): \(String(cString: strerror(errno)))")
    }

    #if canImport(Darwin)
    private static func platformAccept(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>?, _ length: UnsafeMutablePointer<socklen_t>?) -> Int32 {
        Darwin.accept(fd, address, length)
    }
    private static func platformRecv(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
        Darwin.recv(fd, buffer, count, 0)
    }
    private static func platformRecvFrom(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int,
                                         _ address: UnsafeMutablePointer<sockaddr>?,
                                         _ length: UnsafeMutablePointer<socklen_t>?) -> Int {
        Darwin.recvfrom(fd, buffer, count, 0, address, length)
    }
    private static func platformSend(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
        Darwin.send(fd, buffer, count, 0)
    }
    private static func closeFD(_ fd: Int32) { _ = Darwin.close(fd) }
    #else
    private static func platformAccept(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>?, _ length: UnsafeMutablePointer<socklen_t>?) -> Int32 {
        Glibc.accept(fd, address, length)
    }
    private static func platformRecv(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
        Glibc.recv(fd, buffer, count, 0)
    }
    private static func platformRecvFrom(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int,
                                         _ address: UnsafeMutablePointer<sockaddr>?,
                                         _ length: UnsafeMutablePointer<socklen_t>?) -> Int {
        Glibc.recvfrom(fd, buffer, count, 0, address, length)
    }
    private static func platformSend(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
        Glibc.send(fd, buffer, count, Int32(MSG_NOSIGNAL))
    }
    private static func closeFD(_ fd: Int32) { _ = Glibc.close(fd) }
    #endif
}
