import SwiftUI
import Testing
@testable import Verse

struct SmallFixTests {
    /// Display P3 green sits outside sRGB: the hex must still be six digits the theme can read.
    @Test func wideGamutColourGivesAUsableHex() {
        let hex = Pref.hex(of: Color(.displayP3, red: 0, green: 1, blue: 0))
        #expect(hex.count == 6)
        #expect(UInt32(hex, radix: 16) != nil)
        #expect(Pref.hex(of: Pref.color(for: "3366CC")) == "3366CC")
    }
}
