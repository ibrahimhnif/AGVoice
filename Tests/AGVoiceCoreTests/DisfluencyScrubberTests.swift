import XCTest
@testable import AGVoiceCore

final class DisfluencyScrubberTests: XCTestCase {
    func testRemovesIndonesianFillersAndStuttersFromRealExample() {
        let input = "Oke, udah, udah aman sih sekarang. Ee, tapi gue pengin ee, kita bisa customize apa, shortcut juga buat Buat nge-pin text box-nya, jadi enggak harus double tap gitu loh. Apakah possible?"
        let cleaned = DisfluencyScrubber.clean(input, mode: .smartCleanup)
        XCTAssertEqual(
            cleaned,
            "Oke, udah aman sih sekarang. Tapi gue pengin kita bisa customize apa, shortcut juga buat nge-pin text box-nya, jadi enggak harus double tap gitu loh. Apakah possible?"
        )
    }

    func testPreservesHyphenatedIndonesianReduplication() {
        let input = "Ketika gue pindah-pindah app dan kadang-kadang ngomong pelan-pelan."
        XCTAssertEqual(DisfluencyScrubber.clean(input, mode: .smartCleanup), input)
    }

    func testVerbatimModeLeavesInputUntouched() {
        let input = "Ee, buat Buat tes anu hmm"
        XCTAssertEqual(DisfluencyScrubber.clean(input, mode: .verbatim), input)
    }

    func testCapitalizesSentenceAfterRemovedLeadingFiller() {
        let input = "Eee, tolong cek yang yang ini ya."
        XCTAssertEqual(DisfluencyScrubber.clean(input, mode: .smartCleanup), "Tolong cek yang ini ya.")
    }
}
