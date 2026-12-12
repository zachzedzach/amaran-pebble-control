import Foundation

/// Telink proprietary 0x26 packet builders, ported byte-for-byte from
/// `tmp/amaran-ble-control/src/telink.ts` (itself ported from the verified
/// ESP32 firmware `telink.c`). Every builder returns a 10-byte payload:
/// p[0] is a checksum (sum of p[1..9] & 0xff) and p[9] is the command type.
enum Telink {

    private static func checksum(_ p: [UInt8]) -> UInt8 {
        var s: Int = 0
        for i in 1..<10 { s += Int(p[i]) }
        return UInt8(s & 0xff)
    }

    private static func finalize(_ p: inout [UInt8]) -> [UInt8] {
        p[0] = checksum(p)
        return p
    }

    /// Status-request (cmd_type 0x0e).
    static func statusRequest() -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 10)
        p[9] = 0x0e
        return finalize(&p)
    }

    /// On/off (cmd_type 0x8c).
    static func onoff(_ on: Bool) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 10)
        p[8] = on ? 0x01 : 0x00
        p[9] = 0x8c
        return finalize(&p)
    }

    /// Brightness (cmd_type 0x8f). intensity 0..1000.
    static func brightness(_ intensity0to1000: Double) -> [UInt8] {
        let v = Int(max(0, min(1000, intensity0to1000.rounded())))
        var p = [UInt8](repeating: 0, count: 10)
        p[7] = UInt8((v & 3) << 6)
        p[8] = UInt8((v >> 2) & 0xff)
        p[9] = 0x8f
        return finalize(&p)
    }

    /// CCT + green/magenta (cmd_type 0x82). kelvin in K, intensity 0..1000,
    /// gmOffset -10..+10 (0 = neutral). The CCT field is kelvin/10 packed
    /// into bits 52-61 of the low 64 — using raw kelvin overflows that
    /// 10-bit field and produces the wrong color.
    static func cct(kelvin: Double, intensity0to1000: Double, gmOffset: Int = 0) -> [UInt8] {
        let v = Int(max(0, min(1000, intensity0to1000.rounded())))

        // kelvin -> telink CCT. Match the firmware's C integer division exactly:
        // (kelvin + 5) / 10 truncated toward zero.
        var tcct = Int((kelvin + 5) / 10)
        if tcct < 80 { tcct = 80 }
        if tcct > 2000 { tcct = 2000 }

        var g = gmOffset + 10 // -10..+10 -> 0..20 (neutral 10)
        if g < 0 { g = 0 }
        if g > 20 { g = 20 }
        let gmFlag = 0

        var low: UInt64 = UInt64(v & 3) << 62
        var high: UInt32 = 0x8200 | UInt32((v >> 2) & 0xff)
        if tcct < 1001 {
            low |= UInt64(tcct) << 52
            high |= UInt32((tcct >> 12) & 0xff)
        } else {
            low |= UInt64((tcct + 0x18) & 0x3ff) << 52
            low |= 0x0000040000000000
        }
        low |= UInt64(gmFlag & 1) << 43
        low |= UInt64(g & 0x7f) << 45

        var p = [UInt8](repeating: 0, count: 10)
        for i in 0..<8 { p[i] = UInt8((low >> (UInt64(i) * 8)) & 0xff) }
        p[8] = UInt8(high & 0xff)
        p[9] = UInt8((high >> 8) & 0xff)
        return finalize(&p)
    }

    /// HSI/color (cmd_type 0x81). hue 0..360, saturation 0..100, intensity 0..1000.
    static func hsi(hueDeg: Double, saturation0to100: Double, intensity0to1000: Double) -> [UInt8] {
        let v = Int(max(0, min(1000, intensity0to1000.rounded())))
        let h = Int(max(0, min(360, hueDeg.rounded()))) & 0x1ff
        let s = Int(max(0, min(100, saturation0to100.rounded()))) & 0x7f

        var p = [UInt8](repeating: 0, count: 10)
        p[5] = UInt8((s & 3) << 6)
        p[6] = UInt8(((h & 7) << 5) | ((s >> 2) & 0x1f))
        p[7] = UInt8(((h >> 3) & 0x3f) | ((v & 3) << 6))
        p[8] = UInt8((v >> 2) & 0xff)
        p[9] = 0x81
        return finalize(&p)
    }

    /// Decodes the fixture's 10-byte CCT state reply.
    static func decodeCCTStatus(_ p: [UInt8]) -> (brightnessPercent: Int, kelvin: Int, isOn: Bool)? {
        guard p.count >= 10 else { return nil }
        var check: UInt8 = 0
        for byte in p[1..<10] { check = check &+ byte }
        guard check == p[0], (p[9] & 0x7f) == 0x02 else { return nil }
        var low: UInt64 = 0
        for index in 0..<8 { low |= UInt64(p[index]) << (UInt64(index) * 8) }
        let high = UInt32(p[8]) | (UInt32(p[9]) << 8)
        let intensity = Int(((high << 2) | UInt32((low >> 62) & 3)) & 0x3ff)
        let rawCCT = Int((low >> 52) & 0x3ff)
        let cctFlag = Int((low >> 42) & 1)
        let kelvin = (rawCCT + (cctFlag == 1 ? 1000 : 0)) * 10
        return (Int((Double(intensity) / 10).rounded()), kelvin, ((low >> 8) & 1) == 1)
    }

}
