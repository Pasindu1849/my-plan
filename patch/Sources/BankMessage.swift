import AppIntents
import CryptoKit
import Foundation
import UIKit

/// Reads the amount, account, payee and date from a bank's text message.
struct BankMessage {
    let amount: Decimal
    let isIncome: Bool
    let last4: String?
    let place: String
    let date: Date?

    /// Safety notes such as "Do not Share OTP" end many real payment messages.
    static let warningPattern = #"(?:do not|don.?t|never)\s+(?:share|disclose|reveal)[^\n.]*"#
    static let ignorePattern = #"\b(otp|one[- ]time|verification code|declined|failed|unsuccessful|rejected)\b"#
    static let amountPattern = #"(?:(?:lkr|rs)\.?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?))|(?:([0-9][0-9,]*(?:\.[0-9]{1,2})?)\s*(?:lkr|rs)\b)"#
    static let balancePattern = #"(?:bal|balance|limit|available|avl)\b[^0-9]{0,20}$"#
    static let incomePattern = #"\b(credited|received|deposited|deposit|refund(?:ed)?|reversed|salary|cr)\b"#
    static let expensePattern = #"\b(debited|spent|purchased?|paid|withdrawn|withdrawal|payment|charged|used|transferred|transaction|approved|authori[sz]ed|dr)\b"#
    static let cardPattern = #"(?:\*+|x{2,}|#+|ending(?:\s+(?:with|in))?|card(?:\s+no\.?)?|a/?c(?:\s+no\.?)?)\s*([0-9]{4})\b"#
    static let payeePattern = #"\b(?:at|for)\s+(?!lkr|rs\b|[0-9])(.{2,60}?)(?=\s+[0-9]{1,2}/[0-9]{1,2}/[0-9]{2,4}|\s+on\b|\s+using\b|\s+via\b|[.,;\n]|$)"#
    static let datePattern = #"\b([0-9]{1,2}/[0-9]{1,2}/[0-9]{4})\b"#

    /// True for security codes and failed payments, which should be skipped quietly.
    static func shouldSkip(_ text: String) -> Bool {
        let regex = try? NSRegularExpression(pattern: warningPattern, options: .caseInsensitive)
        let range = NSRange(location: 0, length: (text as NSString).length)
        let rest = regex?.stringByReplacingMatches(in: text, range: range, withTemplate: "") ?? text
        return match(ignorePattern, in: rest) != nil
    }

    init?(_ text: String) {
        let source = text as NSString
        let regex = try? NSRegularExpression(pattern: Self.amountPattern, options: .caseInsensitive)
        let matches = regex?.matches(in: text, range: NSRange(location: 0, length: source.length)) ?? []
        // Use the first amount that isn't an account balance or a card limit.
        let chosen = matches.first {
            Self.match(Self.balancePattern, in: source.substring(to: $0.range.location)) == nil
        }
        guard let chosen else { return nil }
        let group = chosen.range(at: 1).location == NSNotFound ? 2 : 1
        let digits = source.substring(with: chosen.range(at: group)).replacingOccurrences(of: ",", with: "")
        guard let value = Decimal(string: digits, locale: Locale(identifier: "en_US_POSIX")), value > 0
        else { return nil }

        let expense = Self.match(Self.expensePattern, in: text)
        let income = Self.match(Self.incomePattern, in: text)
        guard expense != nil || income != nil else { return nil }

        amount = value
        // When both kinds of word appear, the one that comes first decides.
        isIncome = (income?.range.location ?? Int.max) < (expense?.range.location ?? Int.max)
        last4 = Self.match(Self.cardPattern, in: text).map { source.substring(with: $0.range(at: 1)) }
        let payee = Self.match(Self.payeePattern, in: text)
            .map { source.substring(with: $0.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        // Long transfer references hold account numbers, so they aren't kept.
        place = payee.uppercased().hasPrefix("CEFT") || payee.filter(\.isNumber).count > 6 ? "Bank transfer" : payee

        let reader = Self.formatter("dd/MM/yyyy")
        date = Self.match(Self.datePattern, in: text)
            .flatMap { reader.date(from: source.substring(with: $0.range(at: 1))) }
    }

    static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }

    private static func match(_ pattern: String, in text: String) -> NSTextCheckingResult? {
        let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        return regex?.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }
}

/// The action that Shortcuts runs when a bank message arrives.
struct AddBankMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Bank Message"
    static let description: IntentDescription? = IntentDescription("Adds the payment in a bank message to MY PLAN.")

    @Parameter(title: "Message")
    var message: String

    @MainActor
    func perform() async throws -> some IntentResult {
        if BankMessage.shouldSkip(message) { return .result() }
        guard let bank = BankMessage(message) else {
            Notifier.send("A message wasn't added", "MY PLAN couldn't read it. If it was a payment, add it yourself.")
            return .result()
        }

        // Two automations can pass on the same message, so skip an exact repeat.
        let mark = SHA256.hash(data: Data(message.utf8)).map { String(format: "%02x", $0) }.joined()
        let settings = UserDefaults.standard
        let last = settings.object(forKey: "lastBankTime") as? Date ?? .distantPast
        if settings.string(forKey: "lastBankMark") == mark, abs(last.timeIntervalSinceNow) < 60 {
            return .result()
        }
        try Inbox.add(Inbox.Item(
            id: UUID().uuidString,
            amt: NSDecimalNumber(decimal: bank.amount).doubleValue,
            inc: bank.isIncome,
            last4: bank.last4 ?? "",
            place: bank.place,
            day: BankMessage.formatter("yyyy-MM-dd").string(from: bank.date ?? Date())))
        settings.set(mark, forKey: "lastBankMark")
        settings.set(Date(), forKey: "lastBankTime")

        Notifier.send(bank.isIncome ? "Income received" : "Payment added", "Open MY PLAN to check it.")
        if UIApplication.shared.applicationState == .active {
            NotificationCenter.default.post(name: Inbox.changed, object: nil)
        }
        return .result()
    }
}
