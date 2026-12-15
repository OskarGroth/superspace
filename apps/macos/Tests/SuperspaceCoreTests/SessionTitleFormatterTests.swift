import XCTest
@testable import SuperspaceCore

final class SessionTitleFormatterTests: XCTestCase {
    func testSanitizeModelTitleStripsQuotesMarkdownPrefixesAndPunctuation() {
        XCTAssertEqual(
            SessionTitleFormatter.sanitizeModelTitle("  \"SwiftUI Preview Host Check.\"  "),
            "SwiftUI Preview Host Check"
        )
        XCTAssertEqual(
            SessionTitleFormatter.sanitizeModelTitle("Title: **Fix OAuth Token Refresh**!"),
            "Fix OAuth Token Refresh"
        )
        XCTAssertEqual(
            SessionTitleFormatter.sanitizeModelTitle("`Session Title: macOS 26 Audio Glitch`\nExtra explanation ignored"),
            "macOS 26 Audio Glitch"
        )
        XCTAssertEqual(
            SessionTitleFormatter.sanitizeModelTitle("- *Refactor   Stream   State*"),
            "Refactor Stream State"
        )
    }

    func testSanitizeModelTitleEnforcesWordAndCharacterBounds() {
        let sevenWords = SessionTitleFormatter.sanitizeModelTitle("Debugging Apple Silicon Neural Engine Title Formatter")
        XCTAssertNotNil(sevenWords)
        XCTAssertLessThanOrEqual(sevenWords!.split(separator: " ").count, 6)
        XCTAssertLessThanOrEqual(sevenWords!.count, 48)
        XCTAssertEqual(sevenWords, "Debugging Apple Silicon Neural Engine Title")

        let trailingStopWord = SessionTitleFormatter.sanitizeModelTitle("Fix queued banner behavior for the active session turns")
        XCTAssertEqual(trailingStopWord, "Fix queued banner behavior")

        let longWords = SessionTitleFormatter.sanitizeModelTitle("Internationalization Accessibility Virtualization Optimization Benchmark")
        XCTAssertNotNil(longWords)
        XCTAssertLessThanOrEqual(longWords!.count, 48)
    }

    func testSanitizeModelTitleRejectsEmptyRefusalsAndGibberish() {
        XCTAssertNil(SessionTitleFormatter.sanitizeModelTitle(""))
        XCTAssertNil(SessionTitleFormatter.sanitizeModelTitle("   \n\t  "))
        XCTAssertNil(SessionTitleFormatter.sanitizeModelTitle("...---???"))
        XCTAssertNil(SessionTitleFormatter.sanitizeModelTitle("aaaaaaa"))
        XCTAssertNil(SessionTitleFormatter.sanitizeModelTitle("!@#$%^&*()"))
        XCTAssertNil(SessionTitleFormatter.sanitizeModelTitle("I cannot generate a title for this request."))
        XCTAssertNil(SessionTitleFormatter.sanitizeModelTitle("I'm sorry, I can't assist with that."))
        XCTAssertNil(SessionTitleFormatter.sanitizeModelTitle("New session"))
    }

    func testNeedsAutoTitleDetectsUntitledAndPromptEchoesOnly() {
        let prompt = "Do a check of the SwiftUI preview host and make sure live rendering recovers cleanly after sleep"

        XCTAssertTrue(SessionTitleFormatter.needsAutoTitle(currentTitle: nil, firstPrompt: prompt))
        XCTAssertTrue(SessionTitleFormatter.needsAutoTitle(currentTitle: "   ", firstPrompt: prompt))
        XCTAssertTrue(SessionTitleFormatter.needsAutoTitle(currentTitle: "New session", firstPrompt: prompt))
        XCTAssertTrue(SessionTitleFormatter.needsAutoTitle(currentTitle: "Superspace Thread", firstPrompt: prompt))
        XCTAssertTrue(SessionTitleFormatter.needsAutoTitle(currentTitle: prompt, firstPrompt: prompt))
        XCTAssertTrue(SessionTitleFormatter.needsAutoTitle(
            currentTitle: "Do a check of the SwiftUI preview host…",
            firstPrompt: prompt
        ))
        XCTAssertTrue(SessionTitleFormatter.needsAutoTitle(
            currentTitle: "Do a check of the SwiftUI preview host...",
            firstPrompt: prompt
        ))
        XCTAssertTrue(SessionTitleFormatter.needsAutoTitle(
            currentTitle: "Do a check of the SwiftUI preview host",
            firstPrompt: prompt
        ))

        // Custom user titles MUST NOT be overwritten
        XCTAssertFalse(SessionTitleFormatter.needsAutoTitle(
            currentTitle: "SwiftUI Preview Sleep Recovery",
            firstPrompt: prompt
        ))
        XCTAssertFalse(SessionTitleFormatter.needsAutoTitle(
            currentTitle: "Release v2.1 Checklist",
            firstPrompt: prompt
        ))
    }

    func testCompactFallbackTitleStripsFillerAndBoundsCleanly() {
        let title1 = SessionTitleFormatter.compactFallbackTitle(
            for: "Hey Ari, can you please do a check of the SwiftUI preview host? Also inspect memory usage."
        )
        XCTAssertEqual(title1, "The SwiftUI preview host")
        XCTAssertLessThanOrEqual(title1.count, 48)

        let title2 = SessionTitleFormatter.compactFallbackTitle(
            for: "Please fix v2.0 OAuth token refresh timeout during background sync in production services"
        )
        XCTAssertTrue(title2.hasPrefix("Fix v2.0 OAuth token refresh"))
        XCTAssertLessThanOrEqual(title2.count, 48)

        let title3 = SessionTitleFormatter.compactFallbackTitle(
            for: "Do a check of queued message state transitions across Claude, Codex, and Antigravity runners"
        )
        XCTAssertTrue(title3.hasPrefix("Queued message state transitions"))
        XCTAssertLessThanOrEqual(title3.count, 48)

        XCTAssertEqual(SessionTitleFormatter.compactFallbackTitle(for: "   "), "New session")
    }
}
