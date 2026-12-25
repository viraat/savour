import XCTest
#if canImport(FoodLogPerformance)
@testable import FoodLogPerformance
#else
@testable import FoodLog
#endif

final class FoodSpeechMatcherTests: XCTestCase {
    private let matcher = FoodSpeechMatcher(knownFoods: [
        "peanut curd", "palli podi", "palli chutney", "Idli", "Dal makhani", "tawa paratha", "masala dosa",
        "coconut chutney", "3x Dosa", "Dosa", "roti", "rice", "mushrooms", "fried rice", "vankaya curry",
        "Broccoli and tofu soup", "sourdough bread", "mosambi juice", "dondakaya vepudu", "gunta ponganalu",
        "Five Guys fries", "peanut butter", "cookies", "hummus", "cake", "quinoa kichidi"
    ])

    private func names(_ transcript: String) -> [String] { matcher.items(in: transcript).map(\.name) }

    func testKnownFoodsKeepTheJournalsSpelling() {
        // Actual recognizer output for these foods.
        XCTAssertEqual(names("Dal Makhni Tava Paratha"), ["Dal makhani", "tawa paratha"])
        XCTAssertEqual(names("Palli Podi Idli and Pali Chutney"), ["palli podi", "Idli", "palli chutney"])
        XCTAssertEqual(names("Gunta Ponga Nalu with Mausambi juice"), ["gunta ponganalu", "mosambi juice"])
        XCTAssertTrue(matcher.items(in: "Dal Makhni Tava Paratha").allSatisfy(\.isKnown))
    }

    func testPunctuationAndSeparatorsInsideAKnownFoodDoNotSplitIt() {
        XCTAssertEqual(names("Masala, dosa, and coconut chutney."), ["masala dosa", "coconut chutney"])
        XCTAssertEqual(names("Broccoli and tofu soup with sourdough bread"), ["Broccoli and tofu soup", "sourdough bread"])
    }

    func testNewFoodsStayAsHeard() {
        XCTAssertEqual(matcher.items(in: "paneer tikka and roti"),
                       [SpokenFood(name: "Paneer tikka", isKnown: false), SpokenFood(name: "roti", isKnown: true)])
        XCTAssertEqual(names("toast with jam"), ["Toast with jam"])
        // A known food inside a longer name must not swallow it.
        XCTAssertEqual(names("mushroom fried rice"), ["Mushroom fried rice"])
        XCTAssertEqual(names("jeera rice"), ["Jeera rice"])
    }

    func testSimilarButDifferentFoodsAreNotSwapped() {
        XCTAssertEqual(names("peanut curry"), ["Peanut curry"])
        XCTAssertEqual(names("bendakaya vepudu"), ["Bendakaya vepudu"])
        XCTAssertEqual(names("coke"), ["Coke"])
    }

    func testAmountsUseTheJournalsFormat() {
        XCTAssertEqual(names("three dosas"), ["3x Dosa"])
        XCTAssertEqual(names("two rotis and a bowl of rice"), ["2x roti", "rice"])
        XCTAssertEqual(names("a dosa"), ["Dosa"])
        XCTAssertEqual(names("two eggs"), ["2x eggs"])
        XCTAssertEqual(names("five guys fries and two percent milk"), ["Five Guys fries", "Two percent milk"])
        XCTAssertEqual(FoodSpeechMatcher(knownFoods: ["3x Dosa"]).items(in: "dosa").map(\.name), ["Dosa"])
    }

    func testChatterAndEmptySpeech() {
        XCTAssertEqual(names("um for lunch I had rice and hummus"), ["rice", "hummus"])
        XCTAssertEqual(names("rice and rice"), ["rice"])
        for text in ["", "um", "and", "with", "a", "...", "for lunch"] {
            XCTAssertEqual(names(text), [], text)
        }
        XCTAssertEqual(FoodSpeechMatcher(knownFoods: []).items(in: "idli and vada").map(\.name), ["Idli", "Vada"])
    }

    func testModelIsOnlyNeededForNewOrRunTogetherFoods() {
        XCTAssertFalse(matcher.isUncertain("roti and Mausambi juice"))
        XCTAssertTrue(matcher.isUncertain("roti and paneer tikka"))
        XCTAssertTrue(matcher.isUncertain("peanut butter cookie"))
    }

    func testModelReadingCanFixMisheardFoods() throws {
        let text = "roti with Vankaya Karin peanut Khand"
        let checked = try XCTUnwrap(matcher.checked(
            [("roti", "roti"), ("Vankaya Karin", "vankaya curry"), ("peanut Khand", "peanut curd")], transcript: text))
        XCTAssertEqual(checked.items.map(\.name), ["roti", "vankaya curry", "peanut curd"])
        XCTAssertTrue(checked.items.allSatisfy(\.isKnown))
        // It may also decide that run-together words are one new food.
        let cookie = try XCTUnwrap(matcher.checked([("peanut butter cookie", "")], transcript: "peanut butter cookie"))
        XCTAssertEqual(cookie.items, [SpokenFood(name: "Peanut butter cookie", isKnown: false)])
    }

    func testModelReadingCannotInventSwapOrDropFoods() throws {
        XCTAssertNil(matcher.checked([("roti", "roti"), ("dal", "Dal makhani")], transcript: "roti and paneer tikka"))
        XCTAssertNil(matcher.checked([("paneer tikka", "")], transcript: "roti and paneer tikka"))
        XCTAssertNil(matcher.checked([], transcript: "paneer tikka"))
        // Implausible or unlisted suggestions fall back to the words heard.
        for suggestion in ["tawa paratha", "peanut curd", "Pizza"] {
            let checked = try XCTUnwrap(matcher.checked([("peanut curry", suggestion)], transcript: "peanut curry"))
            XCTAssertEqual(checked.items, [SpokenFood(name: "Peanut curry", isKnown: false)])
        }
    }

    func testModelReadingReportsWordsItLeftOut() throws {
        let checked = try XCTUnwrap(matcher.checked(
            [("samosa", ""), ("rice", "rice")], transcript: "samosa at the office and rice"))
        XCTAssertEqual(checked.items.map(\.name), ["Samosa", "rice"])
        XCTAssertEqual(checked.leftOut, ["at", "office"])
    }

    func testCandidatesIncludeMisheardFoodsFirst() {
        XCTAssertEqual(matcher.candidates(for: "Shiva kichidi", limit: 3).first, "quinoa kichidi")
        XCTAssertEqual(matcher.candidates(for: "", limit: 3).count, 3)
    }
}
