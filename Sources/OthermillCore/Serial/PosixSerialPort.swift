import Foundation

#if canImport(Darwin)
import Darwin

/// Raw POSIX serial port: 115200 8N1, no flow control, DTR+RTS asserted,
/// 3 open attempts with 50 ms sleeps (protocol spec §2).
/// The port is opened exclusively (TIOCEXCL, failure aborts the open); all
/// writes/drains/flushes are serialized on a dedicated queue (no interleaved
/// mid-line writes, no fd-use-after-close); USB unplug is reported via
/// `onDisconnected` instead of spinning on EOF.
public final class PosixSerialPort: @unchecked Sendable {
    public private(set) var path: String
    private var fd: Int32 = -1
    private var closed = false
    private let queue = DispatchQueue(label: "othermill.serial.read")
    /// All FD-mutating I/O (write/drain/flush) runs here, serialized.
    private let ioQueue = DispatchQueue(label: "othermill.serial.io")
    private var readSource: DispatchSourceRead?
    private var buffer = Data()
    private let bufferSize = 4096
    private static let maxBufferBytes = 8192
    private static let maxLineBytes = 8192
    public var onLine: ((String) -> Void)?
    public var onError: ((String) -> Void)?
    public var onDisconnected: ((String) -> Void)?
    private let stateLock = NSLock()
    /// Round 8 P2-1: registered by openOnce before cancelling a stale read
    /// source; the source's cancel handler signals it AFTER the old fd is
    /// closed on the io queue — openOnce waits on it so the reopen can never
    /// race the close (EBUSY on TIOCEXCL).
    private var closeWaiter: DispatchSemaphore?

    public init(path: String) { self.path = path }

    public var isOpen: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return !closed && fd >= 0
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
        stateLock.lock()
        let wasOpen = !closed && fd >= 0
        stateLock.unlock()

        if wasOpen {
            // cancel the source; its cancel handler owns closing the old fd
            // (never close it manually here — double-close risk, review P1-3)
            stateLock.lock()
            let stale = readSource
            readSource = nil
            fd = -1
            closed = true
            let sem = DispatchSemaphore(value: 0)
            closeWaiter = sem
            stateLock.unlock()
            stale?.cancel()
            // Round 8 P2-1: WAIT (bounded) for the cancel handler to run —
            // ioQueue.sync {} only drained in-flight I/O; Darwin.open +
            // TIOCEXCL below could still execute while the stale descriptor
            // was exclusively locked, failing the reopen with EBUSY.
            if sem.wait(timeout: .now() + 2.0) == .timedOut {
                onError?("stale serial fd close timed out — reopening anyway")
            }
            stateLock.lock()
            closeWaiter = nil
            stateLock.unlock()
        }

        let f = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
        guard f >= 0 else { return false }
        // exclusive access: no second process can interleave bytes mid-line;
        // if the lock cannot be taken, someone else owns this port
        guard ioctl(f, TIOCEXCL) == 0 else {
            Darwin.close(f)
            onError?("port \(path) is locked by another process")
            return false
        }

        var tio = termios()
        guard tcgetattr(f, &tio) == 0 else { Darwin.close(f); return false }

        // 115200 8N1, raw mode
        cfmakeraw(&tio)
        let speed = speed_t(B115200)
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

        tcflush(f, TCIFLUSH)
        stateLock.lock()
        fd = f
        closed = false
        buffer.removeAll(keepingCapacity: true)
        stateLock.unlock()

        let src = DispatchSource.makeReadSource(fileDescriptor: f, queue: queue)
        src.setEventHandler { [weak self] in
            self?.pump()
        }
        // close ONLY on the io queue so no in-flight write/drain can touch a
        // closed (or OS-recycled) descriptor (review P0-7.1). The handler
        // also releases any openOnce() close-waiter registered for THIS
        // source (Round 8 P2-1).
        src.setCancelHandler { [f, ioQueue, weak self] in
            ioQueue.async {
                Darwin.close(f)
                self?.stateLock.lock()
                let waiter = self?.closeWaiter
                self?.closeWaiter = nil
                self?.stateLock.unlock()
                waiter?.signal()
            }
        }
        src.resume()
        stateLock.lock()
        readSource = src
        stateLock.unlock()
        return true
    }

    private func pump() {
        stateLock.lock()
        if closed { stateLock.unlock(); return }
        let f = fd
        stateLock.unlock()
        guard f >= 0 else { return }
        var chunk = [UInt8](repeating: 0, count: bufferSize)
        let n = read(f, &chunk, bufferSize)
        guard n > 0 else {
            if n == 0 {
                // EOF: USB device unplugged — report instead of spinning
                reportDisconnected("USB device removed (\(path))")
            } else if errno != EAGAIN {
                // Round 11 P1-8: snapshot errno FIRST — onError interpolation
                // (and anything it calls) can clobber the thread-local errno
                // before the USB-disconnect classification runs.
                let err = errno
                onError?("read error: \(err)")
                if err == ENXIO || err == EIO || err == ENODEV {
                    reportDisconnected("I/O error \(err) (\(path))")
                }
            }
            return
        }
        stateLock.lock()
        buffer.append(contentsOf: chunk[0..<n])
        // split complete lines FIRST, then bound only the unterminated tail
        // (a multi-line burst must never wipe valid footers — review P1-3)
        var lines: [String] = []
        while let idx = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let lineData = buffer.subdata(in: buffer.startIndex..<idx)
            buffer.removeSubrange(buffer.startIndex...idx)
            if let s = String(data: lineData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespaces), !s.isEmpty {
                lines.append(String(s.prefix(Self.maxLineBytes)))
            }
        }
        var overflow = false
        if buffer.count > Self.maxBufferBytes {
            buffer.removeAll(keepingCapacity: true)
            overflow = true
        }
        stateLock.unlock()
        if overflow {
            onError?("serial buffer overflow (>\(Self.maxBufferBytes) unterminated bytes) — resync")
        }
        for l in lines { onLine?(l) }
    }

    private func reportDisconnected(_ reason: String) {
        stateLock.lock()
        let alreadyClosed = closed
        closed = true
        let src = readSource
        readSource = nil
        fd = -1
        stateLock.unlock()
        guard !alreadyClosed else { return }
        src?.cancel()
        // dispatched off the io queue — a callback that touches write()/close()
        // must not deadlock ioQueue.sync (review P0-7.2)
        DispatchQueue.global().async { [weak self] in
            self?.onDisconnected?(reason)
        }
    }

    @discardableResult
    public func write(_ bytes: [UInt8]) -> Bool {
        // serialized: no concurrent write() can interleave a partial line
        stateLock.lock()
        let isClosed = closed
        stateLock.unlock()
        guard !isClosed else { return false }
        var ok = false
        ioQueue.sync {
            stateLock.lock()
            let f = fd
            let closedNow = closed
            stateLock.unlock()
            guard !closedNow, f >= 0 else { return }
            var remaining = bytes[...]
            var deadline = DispatchTime.now() + .seconds(2)   // monotonic (review P2-2)

            while !remaining.isEmpty {
                if DispatchTime.now() > deadline { return }
                // short-circuit if the port closed while we were retrying
                stateLock.lock()
                let gone = closed || fd != f
                stateLock.unlock()
                if gone { return }
                let n = remaining.withContiguousStorageIfAvailable { ptr -> Int in
                    Darwin.write(f, ptr.baseAddress, ptr.count)
                } ?? -1
                if n > 0 {
                    remaining = remaining.dropFirst(n)
                } else if n == 0 {
                    // Round 10 P2-6: a 0-byte write return must not spin the
                    // CPU for the full 2 s deadline.
                    usleep(2_000)
                } else if n < 0 {
                    // Round 11 P1-8: snapshot errno before any call that
                    // could clobber it.
                    let err = errno
                    if err == EAGAIN || err == EINTR { usleep(2_000); continue }
                    if err == ENXIO || err == EIO || err == ENODEV {
                        reportDisconnected("write I/O error \(err)")
                    }
                    return
                }
            }
            ok = remaining.isEmpty
        }
        return ok
    }

    /// Drain TX (tcdrain) — synchronous; can block indefinitely on a stalled
    /// USB CDC device. Prefer drainAsync().
    @available(*, deprecated, message: "Use drainAsync() — sync tcdrain can hang on stalled CDC")
    public func drain() {
        stateLock.lock()
        let isClosed = closed
        stateLock.unlock()
        guard !isClosed else { return }
        ioQueue.sync {
            stateLock.lock()
            let f = fd
            let closedNow = closed
            stateLock.unlock()
            guard !closedNow, f >= 0 else { return }
            _ = tcdrain(f)
        }
    }

    /// Flush TX only — used BEFORE writing halt bytes so the halt itself is
    /// never discarded (review P0-1.1).
    public func flushTX() {
        // NOTE: the software RX buffer is intentionally NOT cleared here —
        // pump() may hold partial valid frames (round-3 review P2-1)
        stateLock.lock()
        let isClosed = closed
        stateLock.unlock()
        guard !isClosed else { return }
        ioQueue.sync {
            stateLock.lock()
            let f = fd
            let closedNow = closed
            stateLock.unlock()
            guard !closedNow, f >= 0 else { return }
            tcflush(f, TCOFLUSH)
        }
    }

    /// Flush RX only — used AFTER halt bytes are on the wire.
    public func flushRX() {
        stateLock.lock()
        buffer.removeAll(keepingCapacity: true)
        let isClosed = closed
        stateLock.unlock()
        guard !isClosed else { return }
        ioQueue.sync {
            stateLock.lock()
            let f = fd
            let closedNow = closed
            stateLock.unlock()
            guard !closedNow, f >= 0 else { return }
            tcflush(f, TCIFLUSH)
        }
    }

    /// Fire-and-forget drain — tcdrain can block indefinitely on a stalled USB
    /// CDC device and must never run synchronously on the caller thread (P0-7.2).
    public func drainAsync() {
        stateLock.lock()
        let isClosed = closed
        stateLock.unlock()
        guard !isClosed else { return }
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let f = self.fd
            let closedNow = self.closed
            self.stateLock.unlock()
            guard !closedNow, f >= 0 else { return }
            _ = tcdrain(f)
        }
    }

    /// Flush RX+TX (used on estop: OUSBConnection::flushData).
    public func flushData() {
        stateLock.lock()
        buffer.removeAll(keepingCapacity: true)
        let isClosed = closed
        stateLock.unlock()
        guard !isClosed else { return }
        ioQueue.sync {
            stateLock.lock()
            let f = fd
            let closedNow = closed
            stateLock.unlock()
            guard !closedNow, f >= 0 else { return }
            tcflush(f, TCIOFLUSH)
        }
    }

    /// Bounded drain-then-close: polls `TIOCOUTQ` until the kernel TX queue
    /// is empty or `timeout` elapses, then closes. Unlike `tcdrain` it can
    /// never hang on a stalled USB CDC device, and unlike close()-then-drain
    /// it actually lets queued bytes (the final M5) leave the port (issue 3).
    public func drainAndClose(timeout: TimeInterval = 0.5) {
        let deadline = Date().addingTimeInterval(timeout)
        // Round 9 P2-1: the FD is ONLY valid on the io queue — a concurrent
        // reportDisconnected() closes it there, and an ioctl on a stale
        // (OS-recycled) descriptor would query an unrelated file.
        while Date() < deadline {
            var drained = false
            ioQueue.sync { [self] in
                stateLock.lock()
                let f = fd
                let isClosed = closed
                stateLock.unlock()
                guard !isClosed, f >= 0 else { drained = true; return }
                var pending: Int32 = 0
                if ioctl(f, UInt(TIOCOUTQ), &pending) != 0 { drained = true; return }
                drained = pending <= 0
            }
            if drained { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        close()
    }

    public func close() {
        stateLock.lock()
        let alreadyClosed = closed
        closed = true
        fd = -1
        let src = readSource
        readSource = nil
        stateLock.unlock()
        guard !alreadyClosed else { return }
        src?.cancel()
    }

    deinit { close() }
}
#endif
