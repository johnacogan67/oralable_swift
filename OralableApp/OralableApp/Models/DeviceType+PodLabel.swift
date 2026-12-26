//
//  DeviceType+PodLabel.swift
//  OralableApp
//
//  Firmware names the clip MAM- plus the low 16 bits of the FICR id
//  that GATT 3A0FF005 returns. OralableCore does not define this label.
//

import Foundation
import OralableCore

extension DeviceType {
    /// `MAM-D961` from the decimal chip id. Nil when the text is not a UInt64.
    static func podLabel(decimalId: String) -> String? {
        let trimmed = decimalId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = UInt64(trimmed) else { return nil }
        return String(format: "MAM-%04X", UInt16(truncatingIfNeeded: value))
    }
}
