import Darwin
import Foundation

/// Socket UDP IPv4 nhẹ, hỗ trợ symmetric NAT (1 cổng cố định vừa gửi vừa nhận) cho cả SIP và RTP.
final class UDPSocket {
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let queue: DispatchQueue
    private var resolvedCache: [String: sockaddr_in] = [:]
    private let lock = NSLock()

    var localPort: UInt16 = 0
    var onReceive: ((Data, String, UInt16) -> Void)?

    init(label: String) {
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
    }

    deinit {
        close()
    }

    @discardableResult
    func bind(port: UInt16 = 0) -> Bool {
        close()

        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return false }

        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(sock)
            return false
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(sock, $0, &boundLen)
            }
        }

        self.fd = sock
        self.localPort = UInt16(bigEndian: boundAddr.sin_port)

        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainIncoming()
        }
        source.setCancelHandler { [sock] in
            Darwin.close(sock)
        }
        self.readSource = source
        source.resume()
        return true
    }

    func send(data: Data, toHost host: String, port: UInt16) {
        queue.async { [weak self] in
            guard let self, self.fd >= 0 else { return }
            guard var dest = self.resolve(host: host, port: port) else { return }
            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                _ = withUnsafePointer(to: &dest) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        Darwin.sendto(self.fd, base, data.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    func clearDNSCache() {
        lock.lock()
        resolvedCache.removeAll()
        lock.unlock()
    }

    func close() {
        if let src = readSource {
            readSource = nil
            fd = -1
            src.cancel()
        } else if fd >= 0 {
            let old = fd
            fd = -1
            Darwin.close(old)
        }
        localPort = 0
    }

    private func drainIncoming() {
        guard fd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            var fromAddr = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &fromAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.recvfrom(fd, &buffer, buffer.count, 0, saPtr, &fromLen)
                }
            }
            if count <= 0 { break }
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddr = fromAddr.sin_addr
            inet_ntop(AF_INET, &sinAddr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
            let senderIP = String(cString: ipBuf)
            let senderPort = UInt16(bigEndian: fromAddr.sin_port)
            let packet = Data(buffer[0..<count])
            onReceive?(packet, senderIP, senderPort)
        }
    }

    private func resolve(host: String, port: UInt16) -> sockaddr_in? {
        let key = "\(host):\(port)"
        lock.lock()
        if let cached = resolvedCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian

        if inet_pton(AF_INET, host, &addr.sin_addr) == 1 {
            lock.lock()
            resolvedCache[key] = addr
            lock.unlock()
            return addr
        }

        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else {
            return nil
        }
        defer { freeaddrinfo(first) }
        if let sa = first.pointee.ai_addr {
            addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            lock.lock()
            resolvedCache[key] = addr
            lock.unlock()
            return addr
        }
        return nil
    }

    /// Lấy địa chỉ IPv4 hiện tại của iPhone (ưu tiên Wi-Fi en0, sau đó đến 4G/5G pdp_ip0).
    static func localIPv4Address() -> String {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "127.0.0.1" }
        defer { freeifaddrs(first) }

        var wifiIP: String?
        var cellularIP: String?
        var fallbackIP: String?

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback, let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = String(cString: buf)
                    let name = String(cString: current.pointee.ifa_name)
                    if name == "en0" {
                        wifiIP = ip
                    } else if name.hasPrefix("pdp_ip") {
                        cellularIP = ip
                    } else if fallbackIP == nil {
                        fallbackIP = ip
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return wifiIP ?? cellularIP ?? fallbackIP ?? "127.0.0.1"
    }
}
