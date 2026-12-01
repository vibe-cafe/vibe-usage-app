import Darwin
import Foundation

/// Binding without SO_REUSEADDR or SO_REUSEPORT reserves the dead proxy for the host's lifetime.
@MainActor
final class SkinLoopbackPort {
    let port: UInt16
    private let descriptor: Int32
    private var monitor: DispatchSourceRead?
    private var received = false

    init(listening: Bool) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SkinHostError.loopback }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(address.sin_len)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0, !listening || listen(fd, SOMAXCONN) == 0 else {
            close(fd)
            throw SkinHostError.loopback
        }
        descriptor = fd
        port = UInt16(bigEndian: address.sin_port)
        if listening {
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            source.setEventHandler { [weak self] in
                // Latch readiness even if WebKit has already reset the connection.
                self?.received = true
                self?.monitor?.cancel()
            }
            source.setCancelHandler { close(fd) }
            monitor = source
            source.resume()
        }
    }

    /// A queued connection counts even if the client already closed without sending a byte.
    func requireSilence() throws {
        guard !received else { throw SkinHostError.connectionReceived }
        let client = accept(descriptor, nil, nil)
        if client >= 0 {
            close(client)
            throw SkinHostError.connectionReceived
        }
        guard errno == EWOULDBLOCK else { throw SkinHostError.loopback }
    }

    deinit {
        if let monitor { monitor.cancel() } else { close(descriptor) }
    }
}
