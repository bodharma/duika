import CommonCrypto
import CryptoKit
import Foundation

public enum HeaterError: LocalizedError {
    case invalid(String)
    case timeout
    case network(String)
    case rejected
    case unconfirmed
    case timerUncertain(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let reason): reason
        case .timeout: "The heater is not responding. Check Wi-Fi and its IP address."
        case .network(let reason): "Network error: \(reason)"
        case .rejected: "The heater rejected the command."
        case .unconfirmed: "The heater did not confirm the change. Refresh its status before trying again."
        case .timerUncertain(let reason): reason
        }
    }
}

// Philips wire protocol, ported from aioairctrl (see THIRD_PARTY_NOTICES.md).
struct PhilipsCipher {
    var counter: UInt32

    mutating func encrypt(_ plaintext: Data) throws -> String {
        counter &+= 1
        let key = String(format: "%08X", counter)
        let encrypted = try Self.crypt(plaintext, key: key, operation: CCOperation(kCCEncrypt))
        let body = key + encrypted.hex
        return body + Self.sha256(body)
    }

    static func decrypt(_ envelope: String) throws -> Data {
        guard envelope.utf8.count >= 104, envelope.utf8.count == envelope.count,
              envelope.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw HeaterError.invalid("The heater response is corrupted.")
        }
        let body = String(envelope.dropLast(64))
        guard sha256(body) == String(envelope.suffix(64)),
              let encrypted = Data(hex: String(body.dropFirst(8))), encrypted.count.isMultiple(of: 16) else {
            throw HeaterError.invalid("The response failed its integrity check.")
        }
        return try crypt(encrypted, key: String(body.prefix(8)), operation: CCOperation(kCCDecrypt))
    }

    private static func sha256(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).hex
    }

    private static func crypt(_ input: Data, key: String, operation: CCOperation) throws -> Data {
        let seed = Data(("JiangPan" + key).utf8)
        // Philips requires MD5 here to match the device's existing wire protocol.
        let material = Array(Data(Insecure.MD5.hash(data: seed)).hex.utf8)
        let aesKey = Array(material.prefix(16))
        let iv = Array(material.suffix(16))
        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        let capacity = output.count
        var written = 0
        let status = input.withUnsafeBytes { bytes in
            CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    aesKey, aesKey.count, iv, bytes.baseAddress, input.count, &output, capacity, &written)
        }
        guard status == kCCSuccess else { throw HeaterError.invalid("Could not decrypt the response.") }
        return Data(output.prefix(written))
    }
}

extension Data {
    var hex: String { map { String(format: "%02X", $0) }.joined() }

    init?(hex: String) {
        let bytes = Array(hex.utf8)
        guard bytes.count.isMultiple(of: 2) else { return nil }
        var result = [UInt8]()
        for index in stride(from: 0, to: bytes.count, by: 2) {
            guard let byte = UInt8(String(bytes: bytes[index...index + 1], encoding: .utf8) ?? "", radix: 16) else { return nil }
            result.append(byte)
        }
        self.init(result)
    }
}
