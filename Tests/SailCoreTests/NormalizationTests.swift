import Foundation
import Testing
@testable import SailCore

struct NormalizationTests {
    private func compare(_ value: String) {
        // Byte equality also catches changes between canonically equivalent strings.
        let reference = value.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN")
        ).components(separatedBy: .whitespacesAndNewlines).joined().lowercased()
        #expect(value.normalized.utf8.elementsEqual(reference.utf8))
        let stripped = value.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(value.trimmed.utf8.elementsEqual(stripped.utf8))
    }

    @Test func commonAlphabet() {
        compare("")
        compare(String((0x21...0x7E).compactMap { Unicode.Scalar($0).map(Character.init) }))
        for start in stride(from: 0x4E00, to: 0xA000, by: 128) {
            let scalars = (start..<min(start + 128, 0xA000)).compactMap(Unicode.Scalar.init)
            compare(String(String.UnicodeScalarView(scalars)))
        }
    }

    @Test func mixedScriptsAndBoundaries() {
        let parts = ["", "打开日历", "GoTo", "File-01", "A", "é", "e\u{301}", "\u{301}", "Iİıß", "ΟΣ", "能否？",
                     "ＡＢＣ", "１２", "👨‍👩‍👧", "。", "\t", " ", "\u{a0}", "\u{3000}", "\r\n", "\u{200b}", "\u{feff}"]
        for head in parts {
            for tail in parts {
                compare(head + tail)
                compare(head + "请打开Safari" + tail)
            }
        }
    }
}
