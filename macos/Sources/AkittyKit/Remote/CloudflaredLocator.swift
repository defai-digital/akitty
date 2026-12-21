import Foundation

/// Finds the Quick Tunnel hostname in cloudflared output and locates the binary.
enum CloudflaredLocator {
    private static let scheme = Array("https://".utf8)
    private static let suffix = Array(".trycloudflare.com".utf8)

    /// Returns the first valid `https://<label>.trycloudflare.com` URL in a log line.
    /// Only the bare hostname with an empty or "/" path is accepted: userinfo, ports,
    /// longer hosts and other paths are rejected so a lookalike line cannot redirect the QR.
    static func tunnelURL(in line: String) -> URL? {
        let bytes = Array(line.utf8)
        guard bytes.count >= scheme.count + suffix.count else { return nil }
        var index = 0
        while index + scheme.count <= bytes.count {
            if matches(bytes, at: index, pattern: scheme),
               index == 0 || isBoundaryBefore(bytes[index - 1]),
               let url = parseHost(in: bytes, afterSchemeAt: index + scheme.count) {
                return url
            }
            index += 1
        }
        return nil
    }

    /// Preferred install locations first, then absolute PATH entries, then the app-managed
    /// download, de-duplicated in order.
    static func candidates(pathEnvironment: String?, managedPath: String? = CloudflaredInstaller.managedPath) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        func add(_ path: String) {
            if seen.insert(path).inserted { result.append(path) }
        }
        add("/opt/homebrew/bin/cloudflared")
        add("/usr/local/bin/cloudflared")
        if let pathEnvironment {
            for entry in pathEnvironment.split(separator: ":", omittingEmptySubsequences: false) {
                guard entry.hasPrefix("/") else { continue }
                var base = String(entry)
                while base.count > 1 && base.hasSuffix("/") { base.removeLast() }
                let path = base == "/" ? "/cloudflared" : base + "/cloudflared"
                add(path)
            }
        }
        if let managedPath, !managedPath.isEmpty {
            add(managedPath)
        }
        return result
    }

    static func locate(pathEnvironment: String?, managedPath: String? = CloudflaredInstaller.managedPath,
                       isExecutable: (String) -> Bool) -> String? {
        candidates(pathEnvironment: pathEnvironment, managedPath: managedPath).first(where: isExecutable)
    }

    private static func parseHost(in bytes: [UInt8], afterSchemeAt start: Int) -> URL? {
        var end = start
        while end < bytes.count, isLabelByte(bytes[end]) { end += 1 }
        guard end > start, isValidLabel(bytes[start..<end]) else { return nil }
        guard matches(bytes, at: end, pattern: suffix) else { return nil }
        let hostEnd = end + suffix.count
        if hostEnd < bytes.count {
            let next = bytes[hostEnd]
            if next == 0x2f {
                let afterSlash = hostEnd + 1
                if afterSlash < bytes.count, !isTerminator(bytes[afterSlash]) { return nil }
            } else if !isTerminator(next) {
                return nil
            }
        }
        let host = String(decoding: bytes[start..<hostEnd], as: UTF8.self)
        return URL(string: "https://" + host)
    }

    private static func isValidLabel(_ label: ArraySlice<UInt8>) -> Bool {
        guard !label.isEmpty else { return false }
        var previousWasHyphen = true
        for byte in label {
            if isLabelByte(byte), byte != 0x2d {
                previousWasHyphen = false
            } else if byte == 0x2d {
                guard !previousWasHyphen else { return false }
                previousWasHyphen = true
            } else {
                return false
            }
        }
        guard !previousWasHyphen else { return false }
        return !(label.count == 3 && label.elementsEqual("api".utf8))
    }

    private static func isLabelByte(_ byte: UInt8) -> Bool {
        (byte >= 0x61 && byte <= 0x7a) || (byte >= 0x30 && byte <= 0x39) || byte == 0x2d
    }

    /// A URL embedded in a longer token is not the one cloudflared printed.
    private static func isBoundaryBefore(_ byte: UInt8) -> Bool {
        let tokenByte = isLabelByte(byte) || (byte >= 0x41 && byte <= 0x5a)
            || byte == 0x2e || byte == 0x5f || byte == 0x2f || byte == 0x40
        return !tokenByte
    }

    private static func isTerminator(_ byte: UInt8) -> Bool {
        if byte <= 0x20 { return true }
        switch byte {
        case 0x7c, 0x22, 0x27, 0x3c, 0x3e, 0x29, 0x5d, 0x7d, 0x2c, 0x3b, 0x60:
            return true
        default:
            return false
        }
    }

    private static func matches(_ bytes: [UInt8], at start: Int, pattern: [UInt8]) -> Bool {
        guard start >= 0, start + pattern.count <= bytes.count else { return false }
        return bytes[start..<(start + pattern.count)].elementsEqual(pattern)
    }
}
