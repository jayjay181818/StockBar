import Foundation

extension Data {
    /// Keep readable text around malformed UTF-8, replacing invalid sequences with U+FFFD.
    var utf8StringRepairingInvalidBytes: String {
        if let text = String(validating: self, as: UTF8.self) { return text }

        // The String initializer repairs malformed UTF-8 after the copy. The
        // byte count returned by copyBytes is the initialized buffer length.
        return String(unsafeUninitializedCapacity: count) { buffer in
            self.copyBytes(to: buffer)
        }
    }
}
