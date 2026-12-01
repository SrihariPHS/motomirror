import Foundation

/// Annex B H.264 NAL-unit handling for companion video frames.
///
/// The phone sends H.264 in Annex B form (start codes `00 00 00 01`, with
/// `00 00 01` also accepted). SPS/PPS are included in every keyframe. This
/// type is pure Swift (no VideoToolbox) so the splitting and keyframe logic
/// is unit-testable on any platform; `VideoDecoder` (macOS) builds on it.
public enum CompanionVideoFraming {
    /// Splits Annex B data into NAL units (without start codes). Handles
    /// both 4-byte (`00 00 00 01`) and 3-byte (`00 00 01`) start codes, and
    /// skips leading zero bytes. Empty units are dropped.
    public static func splitNALUnits(_ data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        let bytes = [UInt8](data)
        var starts: [Int] = []
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0x00, bytes[index + 1] == 0x00 {
                if bytes[index + 2] == 0x01 {
                    starts.append(index + 3)
                    index += 3
                    continue
                }
                if index + 3 < bytes.count, bytes[index + 2] == 0x00, bytes[index + 3] == 0x01 {
                    starts.append(index + 4)
                    index += 4
                    continue
                }
            }
            index += 1
        }
        guard !starts.isEmpty else { return [] }

        var units: [Data] = []
        for (position, start) in starts.enumerated() {
            let end: Int
            if position + 1 < starts.count {
                // The next start code's 0x01 byte sits immediately before
                // the next payload start; walk back over its zero bytes to
                // find where the next start code begins.
                var boundary = starts[position + 1] - 1
                while boundary > start, bytes[boundary - 1] == 0x00 {
                    boundary -= 1
                }
                end = boundary
            } else {
                end = bytes.count
            }
            guard end > start else { continue }
            units.append(Data(bytes[start..<end]))
        }
        return units
    }

    /// H.264 NAL unit type (low 5 bits of the first byte).
    public static func nalType(of unit: Data) -> Int? {
        guard let first = unit.first else { return nil }
        return Int(first & 0x1F)
    }

    /// True when the unit list contains an IDR frame (type 5).
    public static func containsKeyframe(_ units: [Data]) -> Bool {
        units.contains { nalType(of: $0) == 5 }
    }

    /// SPS (type 7) and PPS (type 8) from a unit list, if present.
    public static func parameterSets(_ units: [Data]) -> (sps: Data?, pps: Data?) {
        var sps: Data?
        var pps: Data?
        for unit in units {
            switch nalType(of: unit) {
            case 7: sps = unit
            case 8: pps = unit
            default: break
            }
        }
        return (sps, pps)
    }

    /// True when the payload starts with an Annex B start code.
    public static func hasStartCode(_ data: Data) -> Bool {
        guard data.count >= 3 else { return false }
        let bytes = [UInt8](data.prefix(4))
        if bytes.count >= 3, bytes[0] == 0x00, bytes[1] == 0x00, bytes[2] == 0x01 {
            return true
        }
        if bytes.count >= 4, bytes[0] == 0x00, bytes[1] == 0x00, bytes[2] == 0x00, bytes[3] == 0x01 {
            return true
        }
        return false
    }
}
