import Foundation

enum BonjourFixture {
    /// Encodes RFC 1035 DNS-SD TXT record carrying the persistent `hostID` (`hid`) and protocol version (`v`).
    public static func buildBonjourTXTRecord(hostID: String, protocolVersion: Int) -> Data {
        let entries = [
            "hid=\(hostID)",
            "v=\(protocolVersion)",
        ]
        var data = Data()
        for entry in entries {
            let bytes = Array(entry.utf8)
            guard !bytes.isEmpty, bytes.count <= 255 else { continue }
            data.append(UInt8(bytes.count))
            data.append(contentsOf: bytes)
        }
        return data
    }

    public static func parseBonjourTXTRecord(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        var idx = data.startIndex
        while idx < data.endIndex {
            let length = Int(data[idx])
            idx = data.index(after: idx)
            guard length > 0, idx + length <= data.endIndex else { break }
            let slice = data[idx..<(idx + length)]
            idx += length
            if let text = String(data: slice, encoding: .utf8),
               let eq = text.firstIndex(of: "=") {
                let key = String(text[..<eq])
                let val = String(text[text.index(after: eq)...])
                result[key] = val
            }
        }
        return result
    }
}
