import Foundation
import OpenJournalCore

/// The text of a "Home address (optional)" field.
enum HomeAddressInput: Equatable {
    /// An empty field: no home address.
    case empty
    /// Text that is not a URL.
    case invalid
    case address(URL)

    init(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            self = .empty
        } else if let url = URL(string: trimmed), url.scheme != nil {
            self = .address(url)
        } else {
            self = .invalid
        }
    }

    var url: URL? {
        if case .address(let url) = self { url } else { nil }
    }

    /// The address to store, nil for none, or the `HomeAddress` refusal for text that breaks the rule.
    var validated: Result<URL?, HomeAddressError> {
        switch self {
        case .empty: .success(nil)
        case .invalid: .failure(HomeAddressError())
        case .address(let url): HomeAddress.isAllowed(url) ? .success(url) : .failure(HomeAddressError())
        }
    }
}

struct HomeAddressError: Error, Equatable {
    var message: String { HomeAddress.refusedMessage }
}
