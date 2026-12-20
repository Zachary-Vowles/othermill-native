import Foundation

#if canImport(Darwin)
import Darwin

/// Raw POSIX serial port: 115200 8N1, no flow control, DTR+RTS asserted,
/// 3 open attempts with 50 ms sleeps (protocol spec §2).
public final class PosixSerialPort: @unchecked Sendable {
    public private(set) var path: String
    private var fd: Int32 = -1
    private let queue = DispatchQueue(label: "othermill.serial.read")
    private var readSource: DispatchSourceRead?
    private var buffer = Data()
    private let bufferSize = 4096
    public var onLine: ((String) -> Void)?
    public var onError: ((String) -> Void)?
    private let stateLock = NSLock()

    public init(path: String) { self.path = path }

    public var isOpen: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return fd >= 0
    }

    /// Opens with up to 3 attempts, 50 ms apart. Asserts DTR/RTS.
    public func open() -> Bool {
        for attempt in 0..<3 {
            if openOnce() { return true }
            if attempt < 2 { usleep(50_000) }
        }
        return false
    }

    private func openOnce() -> Bool {
        let f = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard f >= 0 else { return false }
        var tio = termios()
        guard tcgetattr(f, &tio) == 0 else { Darwin.close(f); return false }

        // 115200 8N1, raw mode
        cfmakeraw(&tio)
        var speed = speed_t(B115200)
        cfsetispeed(&tio, speed)
        cfsetospeed(&tio, speed)
        tio.c_cflag &= ~tcflag_t(CSTOPB)       // 1 stop bit
        tio.c_cflag &= ~tcflag_t(PARENB)       // no parity
        tio.c_cflag &= ~tcflag_t(CSIZE)
        tio.c_cflag |= tcflag_t(CS8)           // 8 data bits
        tio.c_cflag &= ~tcflag_t(CRTSCTS)      // no hardware flow control
        tio.c_cflag |= tcflag_t(CLOCAL | CREAD)
        tio.c_lflag &= ~tcflag_t(ICANON | ECHO | ECHOE | ISIG)
        tio.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY) // no software flow control
        tio.c_iflag &= ~tcflag_t(INLCR | ICRNL)        // keep \n / \r as-is
        tio.c_oflag &= ~tcflag_t(OPOST)
        // VMIN=0, VTIME=0 (c_cc is a tuple in Swift — patch via pointer)
        withUnsafeMutableBytes(of: &tio.c_cc) { ccPtr in
            let p = ccPtr.baseAddress!.assumingMemoryBound(to: cc_t.self)
            p[Int(VMIN)] = 0
            p[Int(VTIME)] = 0
        }
        guard tcsetattr(f, TCSANOW, &tio) == 0 else { Darwin.close(f); return false }

        // Assert DTR + RTS (the original app calls setDTR/setRTS after open)
        var bits: Int32 = 0
        if ioctl(f, TIOCMGET, &bits) == 0 {
            bits |= TIOCM_DTR | TIOCM_RTS
            _ = ioctl(f, TIOCMSET, &bits)
        }

        // Drain any garbage, then arm the read source
        tcflush(f, TCIFLUSH)
        stateLock.lock()
        fd = f
        buffer.removeAll(keepingCapacity: true)
        stateLock.unlock()

        let src = DispatchSource.makeReadSource(fileDescriptor: f, queue: queue)
        src.setEventHandler { [weak self] in
            self?.pump()
        }
        src.setCancelHandler { [f] in
            Darwin.close(f)
        }
        src.resume()
        readSource = src
        return true
    }

    private func pump() {
        stateLock.lock()
        let f = fd
        stateLock.unlock()
        guard f >= 0 else { return }
        var chunk = [UInt8](repeating: 0, count: bufferSize)
        let n = read(f, &chunk, bufferSize)
        guard n > 0 else {
            if n < 0 && errno != EAGAIN { onError?("read error: \(errno)") }
            return
        }
        stateLock.lock()
        buffer.append(contentsOf: chunk[0..<n])
        // split lines on \n and \r (firmware treats both as terminators)
        var lines: [String] = []
        while let idx = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let lineData = buffer.subdata(in: buffer.startIndex..<idx)
            buffer.removeSubrange(buffer.startIndex...idx)
            if let s = String(data: lineData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespaces), !s.isEmpty {
                lines.append(s)
            }
        }
        stateLock.unlock()
        for l in lines { onLine?(l) }
    }

    @discardableResult
    public func write(_ bytes: [UInt8]) -> Bool {
        stateLock.lock()
        let f = fd
        stateLock.unlock()
        guard f >= 0 else { return false }
        var remaining = bytes[...]
        while !remaining.isEmpty {
            let n = remaining.withContiguousStorageIfAvailable { ptr -> Int in
                Darwin.write(f, ptr.baseAddress, ptr.count)
            } ?? -1
            if n <= 0 {
                if errno == EAGAIN { usleep(5_000); continue }
                return false
            }
            remaining = remaining.dropFirst(n)
        }
        return true
    }

    /// Drain TX (tcdrain) — used after feedhold/flush markers.
    public func drain() {
        stateLock.lock()
        let f = fd
        stateLock.unlock()
        guard f >= 0 else { return }
        _ = Darwin.tcdrain(f)
    }

    /// Flush RX+TX (used on estop: OUSBConnection::flushData).
    public func flushData() {
        stateLock.lock()
        let f = fd
        buffer.removeAll(keepingCapacity: true)
        stateLock.unlock()
        guard f >= 0 else { return }
        tcflush(f, TCIOFLUSH)
    }

    /// 1200-baud touch → SAM-BA reboot. Not used by v1 (flashing excluded)
    /// but implemented for completeness/diagnostics.
    public func rebootToBootloader() {
        stateLock.lock()
        let f = fd
        stateLock.unlock()
        guard f >= 0 else { return }
        var tio = termios()
        guard tcgetattr(f, &tio) == 0 else { return }
        var speed = speed_t(B1200)
        cfsetispeed(&tio, speed)
        cfsetospeed(&tio, speed)
        tcsetattr(f, TCSANOW, &tio)
        close()
    }

    public func close() {
        stateLock.lock()
        let src = readSource
        readSource = nil
        fd = -1
        stateLock.unlock()
        src?.cancel()
    }

    deinit { close() }
}
#endif
