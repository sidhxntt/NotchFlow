import Foundation

/// The identity and destinations shown in Settings → About, supplied by the
/// bundled `input.json` file. The installed version remains build-derived.
public struct AboutContentConfiguration: Codable, Equatable, Sendable {
    public let name: String
    public let tagline: String
    public let website: String
    public let aboutMeURL: String
    public let xURL: String
    public let privacyURL: String
    /// The legal pages beside the Privacy Policy. Optional in `input.json`
    /// (an absent field decodes as empty and its About row is hidden).
    public let termsURL: String
    public let acceptableUseURL: String
    public let pricingURL: String
    public let feedbackURL: String

    private enum CodingKeys: String, CodingKey {
        case name, tagline, website, aboutMeURL, xURL, privacyURL
        case termsURL, acceptableUseURL, pricingURL, feedbackURL
    }

    /// Mirrors `input.json`; `Tests/verify_site_urls.sh` checks they agree.
    public static let `default` = AboutContentConfiguration(
        name: "NotchFlow",
        tagline: "Your menu-bar AI workspace",
        website: "https://notchflow.netlify.app/",
        aboutMeURL: "https://sidhxntt.dev/",
        xURL: "https://x.com/sidhxntt",
        privacyURL: "https://sidhxntt.github.io/NotchFlow/privacy/",
        termsURL: "https://sidhxntt.github.io/NotchFlow/terms/",
        acceptableUseURL: "https://sidhxntt.github.io/NotchFlow/acceptable-use/",
        pricingURL: "https://sidhxntt.github.io/NotchFlow/pricing/",
        feedbackURL: "mailto:siddhantg2002@gmail.com"
    )

    public init(name: String, tagline: String, website: String, aboutMeURL: String,
                xURL: String, privacyURL: String, termsURL: String = "",
                acceptableUseURL: String = "", pricingURL: String = "",
                feedbackURL: String) {
        self.name = name
        self.tagline = tagline
        self.website = website
        self.aboutMeURL = aboutMeURL
        self.xURL = xURL
        self.privacyURL = privacyURL
        self.termsURL = termsURL
        self.acceptableUseURL = acceptableUseURL
        self.pricingURL = pricingURL
        self.feedbackURL = feedbackURL
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        tagline = try container.decode(String.self, forKey: .tagline)
        website = try container.decode(String.self, forKey: .website)
        aboutMeURL = try container.decode(String.self, forKey: .aboutMeURL)
        xURL = try container.decode(String.self, forKey: .xURL)
        privacyURL = try container.decode(String.self, forKey: .privacyURL)
        termsURL = try container.decodeIfPresent(String.self, forKey: .termsURL) ?? ""
        acceptableUseURL = try container.decodeIfPresent(String.self, forKey: .acceptableUseURL) ?? ""
        pricingURL = try container.decodeIfPresent(String.self, forKey: .pricingURL) ?? ""
        feedbackURL = try container.decode(String.self, forKey: .feedbackURL)
    }

    /// The address behind a `mailto:` Feedback link (no query), for the About
    /// support row. Nil when Feedback is a web page instead.
    public var supportEmail: String? {
        let trimmed = feedbackURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("mailto:") else { return nil }
        let address = trimmed.dropFirst("mailto:".count)
            .split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init)?.removingPercentEncoding ?? ""
        return address.contains("@") ? address : nil
    }

    public init(json: String) throws {
        let decoded = try JSONDecoder().decode(Self.self, from: Data(json.utf8))
        try decoded.validate()
        self = decoded
    }

    public static func load(from data: Data) throws -> Self {
        try Self(json: String(decoding: data, as: UTF8.self))
    }

    /// A malformed or absent resource must never prevent Settings from opening.
    /// The default is only a safe fallback; project edits belong in input.json.
    public static func bundled(in bundle: Bundle = .main) -> Self {
        guard let url = bundle.url(forResource: "input", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let configuration = try? load(from: data) else {
            return .default
        }
        return configuration
    }

    private func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AboutContentConfigurationError.emptyName
        }
        guard !tagline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AboutContentConfigurationError.emptyTagline
        }
        try validateURL(website, field: "website", required: true)
        try validateURL(aboutMeURL, field: "aboutMeURL", required: false)
        try validateURL(xURL, field: "xURL", required: false)
        try validateURL(privacyURL, field: "privacyURL", required: false)
        try validateURL(termsURL, field: "termsURL", required: false)
        try validateURL(acceptableUseURL, field: "acceptableUseURL", required: false)
        try validateURL(pricingURL, field: "pricingURL", required: false)
        try validateURL(feedbackURL, field: "feedbackURL", required: false, allowsMail: true)
    }

    /// Web links only, except where `allowsMail` lets a field be a `mailto:`
    /// address instead (Feedback can open a new email).
    private func validateURL(_ string: String, field: String, required: Bool, allowsMail: Bool = false) throws {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if required { throw AboutContentConfigurationError.missingURL(field) }
            return
        }
        if allowsMail, let url = URL(string: trimmed), url.scheme?.lowercased() == "mailto" {
            guard url.absoluteString.dropFirst("mailto:".count).contains("@") else {
                throw AboutContentConfigurationError.invalidURL(field)
            }
            return
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host?.isEmpty == false else {
            throw AboutContentConfigurationError.invalidURL(field)
        }
    }
}

public enum AboutContentConfigurationError: LocalizedError, Equatable {
    case emptyName
    case emptyTagline
    case missingURL(String)
    case invalidURL(String)

    public var errorDescription: String? {
        switch self {
        case .emptyName: return "name cannot be empty."
        case .emptyTagline: return "tagline cannot be empty."
        case .missingURL(let field): return "\(field) is required."
        case .invalidURL(let field): return "\(field) must be an http or https URL."
        }
    }
}
