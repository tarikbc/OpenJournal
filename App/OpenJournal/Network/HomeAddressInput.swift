import Foundation
import OpenJournalCore

/// Why a home address is refused.
enum HomeAddressError: Error, Equatable {
    /// No `http://` or `https://` in front.
    case needsScheme
    /// Plain HTTP to a host off the local network, a user or password in the address, or text that is not a URL.
    case notLocal

    var message: String {
        switch self {
        case .needsScheme: "Start the address with http://"
        case .notLocal: HomeAddress.refusedMessage
        }
    }

    /// The error for a URL that breaks the home address rule, or nil.
    static func check(_ url: URL) -> HomeAddressError? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return .needsScheme }
        return HomeAddress.isAllowed(url) ? nil : .notLocal
    }
}

/// The text of a "Home address (optional)" field.
enum HomeAddressInput: Equatable {
    /// An empty field: no home address.
    case empty
    case invalid(HomeAddressError)
    /// A URL, normalized (`HomeAddress.normalized`), not yet checked against the rule.
    case address(URL)

    init(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            self = .empty
        } else if !trimmed.contains("://") {
            self = .invalid(.needsScheme)
        } else if let url = URL(string: trimmed) {
            self = .address(HomeAddress.normalized(url))
        } else {
            self = .invalid(.notLocal)
        }
    }

    var url: URL? {
        if case .address(let url) = self { url } else { nil }
    }

    /// The address to store, nil for none, or why it is refused.
    var validated: Result<URL?, HomeAddressError> {
        switch self {
        case .empty: .success(nil)
        case .invalid(let error): .failure(error)
        case .address(let url): HomeAddressError.check(url).map { .failure($0) } ?? .success(url)
        }
    }
}
