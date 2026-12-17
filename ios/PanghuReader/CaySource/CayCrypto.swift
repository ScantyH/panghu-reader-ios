import Foundation
import CommonCrypto

/// Cay 宿主加密/摘要（`cay.crypto.*`）。与孤岛 prelude.js 的参数形态对齐：
/// opts = { mode, key, iv, input, padding, inputEncoding, outputEncoding, keyEncoding, ivEncoding }。
enum CayCrypto {

    static func digest(algorithm: String, text: String) -> String {
        let data = Data(text.utf8)
        let name = algorithm.lowercased()
        var output = [UInt8](repeating: 0, count: 64)
        var length: UInt32 = 0
        switch name {
        case "md5":
            CC_MD5([UInt8](data), CC_LONG(data.count), &output); length = 16
        case "sha1":
            CC_SHA1([UInt8](data), CC_LONG(data.count), &output); length = 20
        case "sha256":
            CC_SHA256([UInt8](data), CC_LONG(data.count), &output); length = 32
        default:
            return ""
        }
        return hex(Array(output.prefix(Int(length))))
    }

    static func hmac(algorithm: String, key: String, text: String) -> String {
        let name = algorithm.lowercased()
        let keyData = Data(key.utf8)
        let message = [UInt8](Data(text.utf8))
        let alg: CCHmacAlgorithm
        var size = 0
        switch name {
        case "md5": alg = CCHmacAlgorithm(kCCHmacAlgMD5); size = 16
        case "sha1": alg = CCHmacAlgorithm(kCCHmacAlgSHA1); size = 20
        case "sha256": alg = CCHmacAlgorithm(kCCHmacAlgSHA256); size = 32
        case "sha512": alg = CCHmacAlgorithm(kCCHmacAlgSHA512); size = 64
        default: return ""
        }
        var output = [UInt8](repeating: 0, count: size)
        keyData.withUnsafeBytes { keyPtr in
            CCHmac(alg, keyPtr.baseAddress, keyData.count, message, message.count, &output)
        }
        return hex(output)
    }

    static func aes(operation: String, options: CayJSON) -> String {
        crypt(operation: operation, options: options, algorithm: CCAlgorithm(kCCAlgorithmAES), blockSize: Int(kCCBlockSizeAES128))
    }

    static func tripleDES(operation: String, options: CayJSON) -> String {
        crypt(operation: operation, options: options, algorithm: CCAlgorithm(kCCAlgorithm3DES), blockSize: Int(kCCBlockSize3DES))
    }

    // MARK: - 对称加解密

    private static func crypt(operation: String, options: CayJSON,
                              algorithm: CCAlgorithm, blockSize: Int) -> String {
        let mode = (options["mode"]?.stringValue ?? "cbc").lowercased()
        if mode == "gcm" {
            return CayJSON.object(["__error": .string("GCM 模式尚未实现")]).serialized()
        }
        let encrypting = operation.lowercased().hasPrefix("enc")
        let inputEncoding = (options["inputEncoding"]?.stringValue ?? (encrypting ? "utf8" : "auto")).lowercased()
        let outputEncoding = (options["outputEncoding"]?.stringValue ?? (encrypting ? "base64" : "utf8")).lowercased()
        let paddingName = (options["padding"]?.stringValue ?? "PKCS7").lowercased()
        let padding: Bool = !paddingName.contains("no") && !paddingName.contains("zero")

        let keyData = decode(options["key"]?.stringValue ?? "",
                             encoding: (options["keyEncoding"]?.stringValue ?? "utf8").lowercased())
        var ivText = options["iv"]?.stringValue ?? ""
        if mode == "ecb" { ivText = "" }
        var ivData = decode(ivText, encoding: (options["ivEncoding"]?.stringValue ?? "utf8").lowercased())
        if ivData.count < blockSize {
            ivData.append(contentsOf: [UInt8](repeating: 0, count: blockSize - ivData.count))
        }
        let inputText = options["input"]?.stringValue ?? ""
        let inputData = decode(inputText, encoding: inputEncoding)
        guard keyData.count == blockSize || keyData.count == 24 || keyData.count == 32
                || algorithm == kCCAlgorithm3DES, !keyData.isEmpty else {
            return CayJSON.object(["__error": .string("密钥长度无效")]).serialized()
        }
        let bufferSize = inputData.count + blockSize + 8
        var output = [UInt8](repeating: 0, count: bufferSize)
        var moved = 0
        let flags = CCOptions(mode == "ecb" ? kCCOptionECBMode : 0) | CCOptions(padding ? kCCOptionPKCS7Padding : 0)
        let status = CCCrypt(
            CCOperation(encrypting ? kCCEncrypt : kCCDecrypt),
            algorithm, flags,
            [UInt8](keyData), keyData.count,
            ivData.isEmpty ? nil : [UInt8](ivData),
            [UInt8](inputData), inputData.count,
            &output, bufferSize, &moved
        )
        guard status == kCCSuccess else {
            return CayJSON.object(["__error": .string("加解密失败（CCCrypt \(status)）")]).serialized()
        }
        let result = Data(output.prefix(moved))
        let text: String
        switch outputEncoding {
        case "hex": text = hex([UInt8](result))
        case "utf8", "text": text = String(data: result, encoding: .utf8) ?? ""
        default: text = result.base64EncodedString()
        }
        return CayJSON.string(text).serialized()
    }

    private static func decode(_ text: String, encoding: String) -> Data {
        switch encoding {
        case "base64": return Data(base64Encoded: text, options: [.ignoreUnknownCharacters]) ?? Data()
        case "hex": return hexToData(text) ?? Data()
        case "auto":
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let hex = hexToData(trimmed), trimmed.count % 2 == 0, trimmed.count >= 8,
               trimmed.range(of: "^[0-9a-fA-F]+$", options: .regularExpression) != nil {
                return hex
            }
            return Data(base64Encoded: trimmed, options: [.ignoreUnknownCharacters]) ?? Data(text.utf8)
        default: return Data(text.utf8)
        }
    }

    static func hexToData(_ text: String) -> Data? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count % 2 == 0, !cleaned.isEmpty else { return nil }
        var data = Data(capacity: cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
