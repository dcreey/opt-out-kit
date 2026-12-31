import Foundation

public struct Address: Codable, Equatable, Sendable {
    public var street: String?
    public var city: String, state: String
    public var zip: String?
    public var fromYear: Int?, toYear: Int?
    public var country: String?

    public init(street: String? = nil, city: String, state: String, zip: String? = nil, fromYear: Int? = nil, toYear: Int? = nil, country: String? = nil) {
        self.street = street; self.city = city; self.state = state; self.zip = zip; self.country = country
        self.fromYear = fromYear; self.toYear = toYear
    }
}

public enum Relationship: String, Codable, CaseIterable, Sendable {
    case me, parent, child, sibling, spouse, partner, grandparent, grandchild, auntUncle, nieceNephew, cousin, otherFamily

    public var label: String {
        switch self {
        case .me: return L10n.t("Me")
        case .auntUncle: return L10n.t("Aunt or uncle")
        case .nieceNephew: return L10n.t("Niece or nephew")
        case .otherFamily: return L10n.t("Other family")
        case .parent: return L10n.t("Parent")
        case .child: return L10n.t("Child")
        case .sibling: return L10n.t("Sibling")
        case .spouse: return L10n.t("Spouse")
        case .partner: return L10n.t("Partner")
        case .grandparent: return L10n.t("Grandparent")
        case .grandchild: return L10n.t("Grandchild")
        case .cousin: return L10n.t("Cousin")
        }
    }

    public init(from decoder: Decoder) throws {
        self = Relationship(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .otherFamily
    }
}

public enum NameKind: String, Codable, CaseIterable, Sendable {
    case legal, previousLegal, maiden, nickname, alias

    public var label: String {
        switch self {
        case .legal: return L10n.t("Legal name")
        case .previousLegal: return L10n.t("Previous legal name")
        case .maiden: return L10n.t("Maiden name")
        case .nickname: return L10n.t("Nickname")
        case .alias: return L10n.t("Other / spelling variant")
        }
    }
}

public struct NameEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var kind: NameKind
    public var name: String

    public init(id: UUID = UUID(), kind: NameKind = .alias, name: String = "") {
        self.id = id; self.kind = kind; self.name = name
    }
}

public struct Person: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var displayName: String
    public var relationship: Relationship
    public var names: [NameEntry]
    public var addresses: [Address]
    public var emails: [String], phones: [String]
    public var birthdate: String?
    public var isMinor: Bool, isPublicFigure: Bool, confirmsOwnIdentity: Bool
    public var linkedIn: String?

    public init(id: UUID = UUID(), displayName: String, relationship: Relationship = .otherFamily,
                names: [NameEntry] = [NameEntry(kind: .legal)], addresses: [Address] = [],
                emails: [String] = [], phones: [String] = [], birthdate: String? = nil,
                isMinor: Bool = false, isPublicFigure: Bool = false, confirmsOwnIdentity: Bool = false, linkedIn: String? = nil) {
        self.id = id; self.displayName = displayName; self.relationship = relationship
        self.names = names; self.addresses = addresses; self.emails = emails
        self.phones = phones; self.birthdate = birthdate
        self.isMinor = isMinor; self.isPublicFigure = isPublicFigure; self.confirmsOwnIdentity = confirmsOwnIdentity
        self.linkedIn = linkedIn
    }

    enum CodingKeys: String, CodingKey {
        case id, displayName, relationship, names, addresses, emails, phones, birthdate, isMinor, isPublicFigure, confirmsOwnIdentity, linkedIn
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        relationship = try c.decode(Relationship.self, forKey: .relationship)
        names = try c.decodeIfPresent([NameEntry].self, forKey: .names) ?? [NameEntry(kind: .legal)]
        addresses = try c.decodeIfPresent([Address].self, forKey: .addresses) ?? []
        emails = try c.decodeIfPresent([String].self, forKey: .emails) ?? []
        phones = try c.decodeIfPresent([String].self, forKey: .phones) ?? []
        birthdate = try c.decodeIfPresent(String.self, forKey: .birthdate)
        isMinor = try c.decodeIfPresent(Bool.self, forKey: .isMinor) ?? false
        isPublicFigure = try c.decodeIfPresent(Bool.self, forKey: .isPublicFigure) ?? false
        confirmsOwnIdentity = try c.decodeIfPresent(Bool.self, forKey: .confirmsOwnIdentity) ?? false
        linkedIn = try c.decodeIfPresent(String.self, forKey: .linkedIn)
    }

    public var linkedInURL: String? {
        var s = (linkedIn ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        guard let host = URL(string: s)?.host?.lowercased(), host == "linkedin.com" || host.hasSuffix(".linkedin.com") else { return nil }
        return s
    }

    public func mayConfirmOwnIdentity(on date: Date = Date()) -> Bool { relationship == .me && !isMinorNow(on: date) }

    public func age(on date: Date = Date(), calendar: Calendar = .current) -> Int? {
        guard let birthdate else { return nil }
        let parts = birthdate.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let born = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return nil }
        return calendar.dateComponents([.year], from: born, to: date).year
    }

    public func isMinorNow(on date: Date = Date(), calendar: Calendar = .current) -> Bool {
        isMinor || (age(on: date, calendar: calendar).map { $0 < 18 } ?? false)
    }

    public func canBeSearched(on date: Date = Date(), calendar: Calendar = .current) -> Bool {
        !isMinorNow(on: date, calendar: calendar) && !isPublicFigure
    }

    public var currentAddress: Address? { addresses.first }
    public var countryCode: String? {
        guard let a = currentAddress else { return nil }
        if let c = a.country, !c.isEmpty { return c.uppercased() }
        return USStates.code(for: a.state) != nil || a.state.isEmpty ? "US" : nil
    }

    public var missingRequiredDetails: [String] {
        var out: [String] = []
        if legalFirst.isEmpty { out.append(L10n.noun("Legal first name")) }
        if legalLast.isEmpty { out.append(L10n.noun("Legal last name")) }
        if age() == nil { out.append(L10n.noun("Birthdate")) }
        let a = currentAddress
        if (a?.street ?? "").trimmingCharacters(in: .whitespaces).isEmpty { out.append(L10n.noun("Current street address")) }
        if (a?.city ?? "").trimmingCharacters(in: .whitespaces).isEmpty { out.append(L10n.noun("Current city")) }
        if (a?.state ?? "").trimmingCharacters(in: .whitespaces).isEmpty, (countryCode ?? "US") == "US" { out.append(L10n.noun("Current state")) }
        if (a?.zip ?? "").trimmingCharacters(in: .whitespaces).isEmpty { out.append(L10n.noun("Current ZIP code")) }
        for (i, p) in addresses.enumerated() where i > 0 {
            let started = [p.street ?? "", p.city, p.state].contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            if started, (p.zip ?? "").trimmingCharacters(in: .whitespaces).isEmpty { out.append(L10n.noun("ZIP code for a previous address")); break }
        }
        return out
    }

    public var isComplete: Bool { missingRequiredDetails.isEmpty }
    public var legalName: String { names.first { $0.kind == .legal && !$0.name.isEmpty }?.name ?? "" }
    public var legalFirst: String { legalName.split(separator: " ").first.map(String.init) ?? "" }
    public var legalLast: String { let w = legalName.split(separator: " "); return w.count > 1 ? String(w.last!) : "" }
    public var legalMiddle: String {
        let w = legalName.split(separator: " ").map(String.init)
        return w.count > 2 ? w[1..<(w.count - 1)].joined(separator: " ") : ""
    }

    public static func composeLegalName(first: String, middle: String, last: String) -> String {
        [first, middle, last].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    public var allNames: [String] { names.map(\.name).filter { !$0.isEmpty } }

    public func value(for field: String) -> String? {
        switch field {
        case "full_name": return legalName.isEmpty ? nil : legalName
        case "email": return emails.first
        case "phone": return phones.first
        case "birthdate": return birthdate
        case "address":
            guard let a = addresses.first else { return nil }
            return [a.street, a.city, a.state].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        default: return nil
        }
    }
}

public struct HouseholdSettings: Codable, Equatable, Sendable {
    public var termsApproval: TermsApproval?
    public var consentLog: [ConsentLogEntry] = []
    public var termsDeclinedVersion: Int?
    public var auto = AutoSettings()
    public var healedLinks: [String: HealedLink] = [:]
    public var contactEmail: String?, ownerState: String?, ownerCountry: String?
    public init() {}

    enum CodingKeys: String, CodingKey { case termsApproval, consentLog, termsDeclinedVersion, auto, healedLinks, contactEmail, ownerState, ownerCountry }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        termsApproval = try c.decodeIfPresent(TermsApproval.self, forKey: .termsApproval)
        consentLog = try c.decodeIfPresent([ConsentLogEntry].self, forKey: .consentLog) ?? []
        termsDeclinedVersion = try c.decodeIfPresent(Int.self, forKey: .termsDeclinedVersion)
        auto = try c.decodeIfPresent(AutoSettings.self, forKey: .auto) ?? AutoSettings()
        healedLinks = try c.decodeIfPresent([String: HealedLink].self, forKey: .healedLinks) ?? [:]
        contactEmail = try c.decodeIfPresent(String.self, forKey: .contactEmail)
        ownerState = try c.decodeIfPresent(String.self, forKey: .ownerState)
        ownerCountry = try c.decodeIfPresent(String.self, forKey: .ownerCountry)
    }
}

public enum ContactEmail {
    public static let tag = "+optoutkit"

    public static func isValid(_ email: String) -> Bool {
        let t = email.trimmingCharacters(in: .whitespaces)
        let parts = t.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !t.contains(" ") else { return false }
        let domain = parts[1]
        return domain.contains(".") && !domain.hasPrefix(".") && !domain.hasSuffix(".")
    }

    public static func cleaned(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let edge = CharacterSet(charactersIn: ".,;:!?-_<>()[]\"'").union(.whitespacesAndNewlines)
        let t = raw.trimmingCharacters(in: edge)
        let tld = t.split(separator: ".").last.map { $0.lowercased() } ?? ""
        if ["png", "jpg", "jpeg", "gif", "svg", "webp", "css", "js"].contains(tld) { return nil }
        return isValid(t) ? t : nil
    }

    public static func forForms(_ email: String) -> String { email.trimmingCharacters(in: .whitespaces) }
}

public extension Household {
    var contactEmail: String? { settings.contactEmail }
    var formEmail: String? { settings.contactEmail.flatMap { ContactEmail.isValid($0) ? ContactEmail.forForms($0) : nil } }
    var ownerState: String? { settings.ownerState }
    mutating func setOwnerState(_ code: String?) { settings.ownerState = code }
    var ownerCountry: String? { settings.ownerCountry }
    mutating func setOwnerCountry(_ code: String?) { settings.ownerCountry = code; if code != nil, code != "US" { settings.ownerState = nil } }
    mutating func setContactEmail(_ email: String?) {
        let t = email?.trimmingCharacters(in: .whitespaces)
        settings.contactEmail = (t?.isEmpty ?? true) ? nil : t
    }
}

public struct Household: Codable, Equatable, Sendable {
    public private(set) var people: [Person] = []
    public private(set) var progress: [UUID: Progress] = [:]
    var settings = HouseholdSettings()

    public init() {}

    enum CodingKeys: String, CodingKey { case people, progress, settings }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        people = try c.decodeIfPresent([Person].self, forKey: .people) ?? []
        progress = try c.decodeIfPresent([UUID: Progress].self, forKey: .progress) ?? [:]
        settings = try c.decodeIfPresent(HouseholdSettings.self, forKey: .settings) ?? HouseholdSettings()
    }

    public mutating func add(_ person: Person) {
        guard !people.contains(where: { $0.id == person.id }) else { return }
        people.append(person); progress[person.id] = Progress()
    }

    public mutating func update(_ person: Person) {
        if let i = people.firstIndex(where: { $0.id == person.id }) { people[i] = person }
    }

    public mutating func remove(_ id: UUID) {
        people.removeAll { $0.id == id }; progress[id] = nil
    }

    public var sharedEmails: Set<String> {
        var seen = [String: Int]()
        for p in people { for e in Set(p.emails.map { $0.lowercased() }) { seen[e, default: 0] += 1 } }
        return Set(seen.filter { $0.value > 1 }.keys)
    }

    public func progress(for id: UUID) -> Progress { progress[id] ?? Progress() }

    public mutating func mutateProgress(for id: UUID, _ change: (inout Progress) -> Void) {
        guard people.contains(where: { $0.id == id }) else { return }
        change(&progress[id, default: Progress()])
    }
}
