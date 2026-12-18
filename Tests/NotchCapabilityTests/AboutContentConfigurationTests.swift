import XCTest
@testable import NotchCapabilities

final class AboutContentConfigurationTests: XCTestCase {
    func testInputJSONFileSuppliesTheAboutContent() throws {
        let inputURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "NotchFlow/Resources/input.json")

        let configuration = try AboutContentConfiguration.load(from: Data(contentsOf: inputURL))

        XCTAssertEqual(configuration.name, "NotchFlow")
        XCTAssertEqual(configuration.tagline, "Your menu-bar AI workspace")
        XCTAssertEqual(configuration.website, "https://notchflow.netlify.app/")
        XCTAssertEqual(configuration.privacyURL, "https://sidhxntt.github.io/NotchFlow/privacy/")
        XCTAssertEqual(configuration.aboutMeURL, "https://sidhxntt.dev/")
        XCTAssertEqual(configuration.xURL, "https://x.com/sidhxntt")
        XCTAssertEqual(configuration.feedbackURL, "mailto:siddhantg2002@gmail.com")
    }

    func testInvalidInputJSONIsRejected() {
        XCTAssertThrowsError(try AboutContentConfiguration.load(from: Data("{ \"name\": \"Missing links\" }".utf8)))
    }

    func testAboutContentDoesNotRequireACoffeeSupportURL() throws {
        let json = """
        {
          "name": "NotchFlow",
          "tagline": "Your menu-bar AI workspace",
          "website": "https://notchflow.netlify.app/",
          "aboutMeURL": "https://sidhxntt.dev/",
          "xURL": "https://x.com/notchflow",
          "privacyURL": "https://sidhxntt.github.io/NotchFlow/privacy/",
          "feedbackURL": "https://github.com/sidhxntt/NotchFlow/issues"
        }
        """

        let configuration = try AboutContentConfiguration.load(from: Data(json.utf8))

        XCTAssertEqual(configuration.feedbackURL, "https://github.com/sidhxntt/NotchFlow/issues")
    }
}
