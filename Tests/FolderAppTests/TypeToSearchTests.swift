import Foundation
import Testing
@testable import FolderApp

@Test func lettersDigitsAndPunctuationStartASearch() {
    for typed in ["a", "Z", "7", "ä", "-", "_", "."] {
        #expect(FolderBrowserView.isTypeToSearchText(typed), "\(typed)")
    }
}

@Test func controlAndSpecialKeysDoNotStartASearch() {
    let rightArrow = String(UnicodeScalar(0xF703)!)
    let f5 = String(UnicodeScalar(0xF708)!)
    for typed in ["", " ", "\t", "\r", "\u{1B}", "\u{7F}", rightArrow, f5] {
        #expect(!FolderBrowserView.isTypeToSearchText(typed), "\(typed.unicodeScalars.map(\.value))")
    }
}
