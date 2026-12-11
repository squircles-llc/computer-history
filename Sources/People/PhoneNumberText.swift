import Contacts
import OSLog

/// A phone number written as the system writes it, by the Contacts framework's own
/// formatting (`-[CNPhoneNumber formattedStringValue]`, the format Contacts and Messages
/// show), which reads no contact and needs no permission.
///
/// Only a number in the international form, with "+" and its country code, is formatted:
/// writing any other number in a country's format would take the country for granted.
/// The interface is private, so it is looked up by name; while it is missing a number is
/// shown as the system gave it and the log names what is missing.
nonisolated enum PhoneNumberText {
    private static let key = "formattedStringValue"
    private static let logger = Logger(subsystem: "People", category: "PhoneNumberText")

    /// Whether this macOS has the interface; checked once, and logged when it does not.
    private static let isAvailable: Bool = {
        let isAvailable = CNPhoneNumber.instancesRespond(to: NSSelectorFromString(key))
        if !isAvailable { logger.fault("Phone numbers are shown unformatted: -[CNPhoneNumber formattedStringValue] is missing.") }
        return isAvailable
    }()

    /// The number in the international format, or `nil` for a handle that is not a number
    /// in the international form.
    static func formatted(_ handle: String) -> String? {
        guard handle.hasPrefix("+"), handle.dropFirst().allSatisfy({ $0.isNumber || " -().".contains($0) }), isAvailable else { return nil }
        return CNPhoneNumber(stringValue: handle).value(forKey: key) as? String
    }
}
