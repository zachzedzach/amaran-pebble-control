import CommonCrypto
import Foundation

/// Bluetooth Mesh crypto primitives (AES-CMAC, k2/k4 key derivation, AES-CCM),
/// ported byte-for-byte from `tmp/amaran-ble-control/src/mesh-controller.ts`
/// (which was itself reverse-engineered from com.sidus.link.amaran). Keeping
/// the control logic native means the app doesn't need a separate Node
/// process — and separate process means separate Bluetooth TCC permission,
/// which only Terminal.app happens to hold. See docs/apps/amaran_dock.md.
enum MeshCrypto {

    static func aesEcbEncrypt(key: [UInt8], block: [UInt8]) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: block.count)
        var numBytesEncrypted = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt),
            CCAlgorithm(kCCAlgorithmAES),
            CCOptions(kCCOptionECBMode),
            key, key.count,
            nil,
            block, block.count,
            &output, output.count,
            &numBytesEncrypted
        )
        precondition(status == kCCSuccess, "AES-ECB encrypt failed: \(status)")
        return output
    }

    private static func leftShiftOne(_ b: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var carry: UInt8 = 0
        for i in stride(from: 15, through: 0, by: -1) {
            out[i] = (b[i] << 1) | carry
            carry = (b[i] & 0x80) != 0 ? 1 : 0
        }
        return out
    }

    private static func cmacSubkey(_ b: [UInt8], xorByte: UInt8) -> [UInt8] {
        var out = leftShiftOne(b)
        if xorByte != 0 { out[15] ^= xorByte }
        return out
    }

    static func aesCmac(key: [UInt8], message: [UInt8]) -> [UInt8] {
        let zero = [UInt8](repeating: 0, count: 16)
        let L = aesEcbEncrypt(key: key, block: zero)
        let k1 = cmacSubkey(L, xorByte: (L[0] & 0x80) != 0 ? 0x87 : 0)
        let k2 = cmacSubkey(k1, xorByte: (k1[0] & 0x80) != 0 ? 0x87 : 0)

        let n = max(1, Int(ceil(Double(message.count) / 16.0)))
        let lastComplete = message.count > 0 && message.count % 16 == 0

        var x = [UInt8](repeating: 0, count: 16)
        for i in 0..<(n - 1) {
            let block = Array(message[(i * 16)..<(i * 16 + 16)])
            for j in 0..<16 { x[j] ^= block[j] }
            x = aesEcbEncrypt(key: key, block: x)
        }

        var lastBlock = [UInt8](repeating: 0, count: 16)
        if lastComplete {
            let start = (n - 1) * 16
            let chunk = Array(message[start..<(start + 16)])
            for j in 0..<16 { lastBlock[j] = chunk[j] ^ k1[j] }
        } else {
            let rem = message.count % 16
            var padded = [UInt8](repeating: 0, count: 16)
            if rem > 0 {
                let start = (n - 1) * 16
                let chunk = Array(message[start..<(start + rem)])
                for j in 0..<rem { padded[j] = chunk[j] }
            }
            padded[rem] = 0x80
            for j in 0..<16 { lastBlock[j] = padded[j] ^ k2[j] }
        }

        for j in 0..<16 { x[j] ^= lastBlock[j] }
        return aesEcbEncrypt(key: key, block: x)
    }

    private static func s1(_ m: [UInt8]) -> [UInt8] {
        aesCmac(key: [UInt8](repeating: 0, count: 16), message: m)
    }

    /// Derives NID, EncryptionKey, PrivacyKey from the network key (Mesh spec §3.6.5.1).
    static func k2(netKey: [UInt8]) -> (nid: UInt8, encKey: [UInt8], privKey: [UInt8]) {
        let salt = s1(Array("smk2".utf8))
        let T = aesCmac(key: salt, message: netKey)
        let P: [UInt8] = [0x00]

        let T1 = aesCmac(key: T, message: P + [0x01])
        let T2 = aesCmac(key: T, message: T1 + P + [0x02])
        let T3 = aesCmac(key: T, message: T2 + P + [0x03])

        return (nid: T1[15] & 0x7f, encKey: T2, privKey: T3)
    }

    /// Derives the public Network ID from the network key (Mesh spec §3.9.2.9).
    static func k3(netKey: [UInt8]) -> [UInt8] {
        let salt = s1(Array("smk3".utf8))
        let t = aesCmac(key: salt, message: netKey)
        let result = aesCmac(key: t, message: Array("id64".utf8) + [0x01])
        return Array(result.suffix(8))
    }

    /// Derives AID from the application key (Mesh spec §3.6.5.4).
    static func k4(appKey: [UInt8]) -> UInt8 {
        let salt = s1(Array("smk4".utf8))
        let T = aesCmac(key: salt, message: appKey)
        let result = aesCmac(key: T, message: [0x69, 0x64, 0x36, 0x01]) // "id6\x01"
        return result[15] & 0x3f
    }

    /// AES-CCM* encrypt (RFC 3610 / Bluetooth Mesh §3.8), 13-byte nonce (L=2),
    /// no associated data. Returns ciphertext || MIC(micLen bytes).
    static func aesCcmEncrypt(key: [UInt8], nonce: [UInt8], plaintext: [UInt8], micLen: Int) -> [UInt8] {
        let M = micLen
        let L = 2 // 15 - nonce.count(13)

        var b0: [UInt8] = [UInt8((((M - 2) / 2) << 3) | (L - 1))]
        b0.append(contentsOf: nonce)
        let q = plaintext.count
        b0.append(UInt8((q >> 8) & 0xff))
        b0.append(UInt8(q & 0xff))

        var blocks: [[UInt8]] = [b0]
        var padded = plaintext
        while padded.count % 16 != 0 { padded.append(0) }
        var idx = 0
        while idx < padded.count {
            blocks.append(Array(padded[idx..<(idx + 16)]))
            idx += 16
        }

        var x = [UInt8](repeating: 0, count: 16)
        for block in blocks {
            var xored = [UInt8](repeating: 0, count: 16)
            for j in 0..<16 { xored[j] = x[j] ^ block[j] }
            x = aesEcbEncrypt(key: key, block: xored)
        }
        let T = Array(x[0..<M])

        func ctrBlock(_ i: Int) -> [UInt8] {
            var b: [UInt8] = [UInt8(L - 1)]
            b.append(contentsOf: nonce)
            b.append(UInt8((i >> 8) & 0xff))
            b.append(UInt8(i & 0xff))
            return b
        }

        let s0 = aesEcbEncrypt(key: key, block: ctrBlock(0))
        var mic = [UInt8](repeating: 0, count: M)
        for j in 0..<M { mic[j] = T[j] ^ s0[j] }

        var ciphertext = [UInt8]()
        ciphertext.reserveCapacity(plaintext.count)
        var counter = 1
        var offset = 0
        var remaining = plaintext.count
        while remaining > 0 {
            let s = aesEcbEncrypt(key: key, block: ctrBlock(counter))
            let chunkLen = min(16, remaining)
            for j in 0..<chunkLen { ciphertext.append(plaintext[offset + j] ^ s[j]) }
            offset += chunkLen
            remaining -= chunkLen
            counter += 1
        }

        return ciphertext + mic
    }

    /// Decrypts a CCM ciphertext and verifies its MIC using the same
    /// no-associated-data format as aesCcmEncrypt.
    static func aesCcmDecrypt(key: [UInt8], nonce: [UInt8], ciphertextAndMIC: [UInt8], micLen: Int) -> [UInt8]? {
        guard nonce.count == 13, micLen > 0, ciphertextAndMIC.count >= micLen else { return nil }
        let ciphertext = Array(ciphertextAndMIC.dropLast(micLen))
        let L = 2
        func ctrBlock(_ counter: Int) -> [UInt8] {
            [UInt8(L - 1)] + nonce + [UInt8((counter >> 8) & 0xff), UInt8(counter & 0xff)]
        }
        var plaintext = [UInt8]()
        plaintext.reserveCapacity(ciphertext.count)
        var offset = 0
        var counter = 1
        while offset < ciphertext.count {
            let stream = aesEcbEncrypt(key: key, block: ctrBlock(counter))
            let count = min(16, ciphertext.count - offset)
            for index in 0..<count { plaintext.append(ciphertext[offset + index] ^ stream[index]) }
            offset += count
            counter += 1
        }
        let verified = aesCcmEncrypt(key: key, nonce: nonce, plaintext: plaintext, micLen: micLen)
        guard Array(verified.suffix(micLen)) == Array(ciphertextAndMIC.suffix(micLen)) else { return nil }
        return plaintext
    }

}
