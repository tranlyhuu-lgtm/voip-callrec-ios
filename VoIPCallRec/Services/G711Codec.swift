import Foundation

/// Bộ mã hóa / giải mã ITU-T G.711 (µ-law / A-law) chuẩn VoIP 8000 Hz
/// kèm bộ tạo âm DTMF và nhạc chuông chờ (ringback).
enum G711Codec {
    private static let muLawBias: Int32 = 0x84
    private static let muLawClip: Int32 = 32635

    static func encodeMuLaw(_ sample: Int16) -> UInt8 {
        var pcm = Int32(sample)
        var sign: Int32 = 0
        if pcm < 0 {
            sign = 0x80
            pcm = -pcm
        }
        if pcm > muLawClip {
            pcm = muLawClip
        }
        pcm += muLawBias

        var exponent: Int32 = 7
        var expMask: Int32 = 0x4000
        while exponent > 0 && (pcm & expMask) == 0 {
            exponent -= 1
            expMask >>= 1
        }
        let mantissa = (pcm >> (exponent + 3)) & 0x0F
        let byte = ~(sign | (exponent << 4) | mantissa)
        return UInt8(byte & 0xFF)
    }

    static func decodeMuLaw(_ ulaw: UInt8) -> Int16 {
        let u = Int32(~ulaw)
        let sign = u & 0x80
        let exponent = (u >> 4) & 0x07
        let mantissa = u & 0x0F
        var sample = ((mantissa << 3) + muLawBias) << exponent
        sample -= muLawBias
        return Int16(clamping: sign != 0 ? -sample : sample)
    }

    static func encodeALaw(_ sample: Int16) -> UInt8 {
        var pcm = Int32(sample)
        var sign: Int32 = 0
        if pcm < 0 {
            sign = 0x80
            pcm = -pcm - 1
            if pcm < 0 { pcm = 0 }
        }
        if pcm > 32767 { pcm = 32767 }

        let companded: Int32
        if pcm >= 256 {
            var exponent: Int32 = 7
            var expMask: Int32 = 0x4000
            while exponent > 1 && (pcm & expMask) == 0 {
                exponent -= 1
                expMask >>= 1
            }
            let mantissa = (pcm >> (exponent + 3)) & 0x0F
            companded = (exponent << 4) | mantissa
        } else {
            companded = pcm >> 4
        }
        return UInt8((companded ^ (sign ^ 0x55)) & 0xFF)
    }

    static func decodeALaw(_ alaw: UInt8) -> Int16 {
        let a = Int32(alaw ^ 0x55)
        let sign = a & 0x80
        let exponent = (a & 0x70) >> 4
        var sample = (a & 0x0F) << 4
        switch exponent {
        case 0:
            sample += 8
        case 1:
            sample += 0x108
        default:
            sample += 0x108
            sample <<= (exponent - 1)
        }
        return Int16(clamping: sign != 0 ? -sample : sample)
    }

    static func encode(samples: [Int16], codec: AudioCodec) -> Data {
        var out = Data(count: samples.count)
        out.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            switch codec {
            case .pcmu:
                for i in 0..<samples.count {
                    ptr[i] = encodeMuLaw(samples[i])
                }
            case .pcma:
                for i in 0..<samples.count {
                    ptr[i] = encodeALaw(samples[i])
                }
            }
        }
        return out
    }

    static func decode(data: Data, codec: AudioCodec) -> [Int16] {
        var out = [Int16](repeating: 0, count: data.count)
        data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            switch codec {
            case .pcmu:
                for i in 0..<data.count {
                    out[i] = decodeMuLaw(ptr[i])
                }
            case .pcma:
                for i in 0..<data.count {
                    out[i] = decodeALaw(ptr[i])
                }
            }
        }
        return out
    }

    // MARK: - DTMF Helpers

    static func dtmfEventCode(for digit: Character) -> UInt8? {
        switch digit {
        case "0": return 0
        case "1": return 1
        case "2": return 2
        case "3": return 3
        case "4": return 4
        case "5": return 5
        case "6": return 6
        case "7": return 7
        case "8": return 8
        case "9": return 9
        case "*": return 10
        case "#": return 11
        default: return nil
        }
    }

    static func dtmfFrequencies(for digit: Character) -> (Double, Double)? {
        switch digit {
        case "1": return (697, 1209)
        case "2": return (697, 1336)
        case "3": return (697, 1477)
        case "4": return (770, 1209)
        case "5": return (770, 1336)
        case "6": return (770, 1477)
        case "7": return (852, 1209)
        case "8": return (852, 1336)
        case "9": return (852, 1477)
        case "*": return (941, 1209)
        case "0": return (941, 1336)
        case "#": return (941, 1477)
        default: return nil
        }
    }
}
