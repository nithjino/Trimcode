#if os(Linux)
import CLinux
import Foundation

/// The part of CryptoKit's `SHA256` the app uses, on GLib's checksum.
struct SHA256 {
    private final class State {
        let checksum = g_checksum_new(G_CHECKSUM_SHA256)
        deinit { g_checksum_free(checksum) }
    }
    private let state = State()

    mutating func update(data: Data) {
        data.withUnsafeBytes { g_checksum_update(state.checksum, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }

    func finalize() -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: 32)
        var length = gsize(digest.count)
        g_checksum_get_digest(state.checksum, &digest, &length)
        return digest
    }

    static func hash(data: Data) -> [UInt8] {
        var hash = SHA256()
        hash.update(data: data)
        return hash.finalize()
    }
}
#endif
