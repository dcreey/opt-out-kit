import Foundation

public struct FieldValue: Equatable, Sendable {
    public var name: String, type: String
    public var candidates: [String]
    public var label: String

    public init(name: String, type: String, candidates: [String], label: String) {
        self.name = name; self.type = type; self.candidates = candidates; self.label = label
    }
}

public struct FillPlan: Equatable, Sendable {
    public enum Verdict: Equatable, Sendable { case ready, needsData([String]), needsYou(String) }
    public var values: [FieldValue]
    public var verdict: Verdict

    public init(values: [FieldValue], verdict: Verdict) { self.values = values; self.verdict = verdict }
}

public enum FormFiller {
    static let humanOnlySignals: [String: String] = [
        "login_required": "needs an account login", "id_required": "may ask for ID",
        "phone_verify": "may verify by phone", "file_upload": "asks for a file upload", "account_hint": "needs an account",
    ]
    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: .caseInsensitive) }
    static let attestation = re("acknowledg|certif|attest|i agree|i accept|consent|under penalty|terms|authori[sz]e|i am the|on behalf")
    static let selfIdentity = re("\\bi (confirm|verify|am|declare)\\b.{0,100}\\b(person|owner|me)\\b.{0,60}(email|e-mail|address|account|request|record|name|information)")
    static let notSelfIdentity = re("penalty|perjury|agent|behalf|representative|authori[sz]ed to|attest|acknowledg|certif|terms|privacy policy|legal")
    static let requestAcknowledgement = re("may be required to verify my identity.{0,200}authori[sz]e .{0,60} to contact me")
    static let notAcknowledgement = re("terms|privacy policy|\\bsell|market|newsletter|advertis|share my|third part")
    static let selfCertification = re("\\bi (hereby )?(certify|declare|attest|affirm|confirm|swear)\\b.{0,300}(\\bi am (the|a) (individual|person|consumer|data subject|resident|subject of (the|this|my) request)\\b|\\b(individual|person|consumer|data subject) whose (personal )?(information|data)|\\b(information|details) (i have |i've )?(submitted|provided|entered|given).{0,30}\\b(is|are) (true|accurate|correct))")
    static let legalOath = re("perjur|under oath|\\bsworn\\b|\\bswear\\b|penalt(y|ies)")
    static let agentOnly = re("written proof|power of attorney|on behalf of (the|a) (data subject|consumer|individual)|authori[sz]ed agent")
    static let selfAsAnswer = re("\\bi am (the|a) (individual|person|consumer|data subject|subject of (the|this|my) request)\\b")

    public static func isSelfIdentityBox(_ text: String) -> Bool {
        let r = NSRange(text.startIndex..., in: text)
        func hit(_ rx: NSRegularExpression) -> Bool { rx.firstMatch(in: text, range: r) != nil }
        if hit(legalOath) { return false }
        if hit(requestAcknowledgement) && !hit(notAcknowledgement) { return true }
        if hit(selfCertification), !hit(notAcknowledgement), !hit(agentOnly) || hit(selfAsAnswer) { return true }
        return hit(selfIdentity) && !hit(notSelfIdentity)
    }

    static func isTypedCode(_ field: FormField) -> Bool {
        guard field.type == "text" || field.type == "tel" || field.type == "number" else { return false }
        return (field.name + " " + field.label).range(of: "captcha|security.?code|verification.?code|enter the (code|text|characters)|type the (code|characters)", options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func hasTypedCode(_ form: OptOutForm) -> Bool { form.fields.contains(where: isTypedCode) }

    static func isListingField(_ field: FormField) -> Bool {
        guard field.type == "text" || field.type == "url" || field.type == "textarea" else { return false }
        let key = (field.name + " " + field.label).lowercased()
        if key.range(of: "linkedin|cookie|facebook|twitter|instagram|website|company|domain", options: .regularExpression) != nil { return false }
        return key.range(of: "(your|my|own|the)[^a-z]{0,3}(listing|profile)|(listing|profile)[^a-z]{0,3}(url|link|address)|link to (your|my|the)|url of (your|my)|\\bpaste (the |your )?(url|link)|\\benter url\\b", options: .regularExpression) != nil
    }

    public static func needsListing(_ form: OptOutForm) -> Bool { form.fields.contains(where: isListingField) }

    public static func plan(for form: OptOutForm, signals: [String]?, person: Person, listingURL: URL? = nil, advertisingID: String? = nil) -> FillPlan {
        if let hit = (signals ?? []).compactMap({ humanOnlySignals[$0] }).first {
            return FillPlan(values: [], verdict: .needsYou(L10n.f("This site %@.", hit)))
        }
        let legal = person.legalName, parts = legal.split(separator: " ").map(String.init)
        let first = parts.first, last = parts.count > 1 ? parts.last : nil
        var values: [FieldValue] = [], missing: [String] = [], needsYou: String?
        let allKeys = form.fields.map { ($0.name + " " + $0.label).lowercased() }
        let hasPrenom = allKeys.contains { $0.range(of: "pr[ée]nom|first|vorname", options: .regularExpression) != nil }
        let hasApellido = allKeys.contains { $0.range(of: "apellido", options: .regularExpression) != nil }
        var extraEmails = 0, extraPhones = 0, emailBoxes = 0
        var seenEmailLabels = Set<String>(), seenPhoneLabels = Set<String>(), seenEmailNames = Set<String>(), seenPhoneNames = Set<String>()
        var usedEmails = Set<String>(), usedPhones = Set<String>(), usedAddresses = Set<Int>(), usedNames = Set<UUID>()
        var messageSlots: [Int] = []
        let hasMyselfBox = form.fields.contains { $0.type == "checkbox" && $0.label.range(of: "\\b(for )?myself\\b|\\bmy own\\b", options: [.regularExpression, .caseInsensitive]) != nil && $0.label.range(of: "agent|behalf", options: [.regularExpression, .caseInsensitive]) == nil }
        for field in form.fields {
            let hint = "\\s*\\(((select|choose|pick|enter|type|please)|[^)]*(country code|area code|including|include|e\\.g|example|format|dashes|digits))[^)]*\\)"
            // Strip synthetic `f0-9` live tokens so digits aren't misread as address indices.
            let tokenFree = field.name.range(of: "^f\\d+-\\d+$", options: .regularExpression) != nil ? "" : field.name
            let key = (tokenFree + " " + field.label).replacingOccurrences(of: hint, with: "", options: [.regularExpression, .caseInsensitive]).lowercased()
            if isTypedCode(field) { continue }
            let visibleLabel = (field.label.components(separatedBy: " | ").first ?? field.label).replacingOccurrences(of: hint, with: "", options: [.regularExpression, .caseInsensitive])
            let optionalWords = field.label.range(of: "not required|\\(optional\\)|optional\\)", options: [.regularExpression, .caseInsensitive]) != nil
            let required = !optionalWords && (field.label.contains("*") || field.label.lowercased().contains("(required)"))
            func has(_ pattern: String) -> Bool { key.range(of: pattern, options: .regularExpression) != nil }
            let labelOnly = visibleLabel.lowercased()
            let phoneWords = "phone|mobile|\\bcell(ular)?\\b|whatsapp|t[ée]l[ée]phone|tel[ée]fono|telefon|handy"
            let labelPhone = labelOnly.range(of: phoneWords, options: .regularExpression) != nil && labelOnly.range(of: "e-?mail|courriel|correo", options: .regularExpression) == nil
            let labelEmail = labelOnly.range(of: "e-?mail|courriel|correo", options: .regularExpression) != nil && labelOnly.range(of: phoneWords, options: .regularExpression) == nil
            let previous = has("\\b(previous|prior|former|old|past)\\b.{0,15}(address|street|city|state|zip|postal)|(address|street|city).{0,12}\\b(previous|prior|former)\\b")
            var addressIndex = 0
            if previous {
                addressIndex = 1
                if let m = key.range(of: "(previous|prior|former|old|past)[^0-9]{0,18}([2-9])|([2-9])(nd|rd|th)?\\s*(previous|prior|former)|\\b(second|2nd)\\b.{0,12}(previous|prior|former)", options: .regularExpression) {
                    let t = String(key[m]); addressIndex = t.contains("second") ? 2 : (t.compactMap(\.wholeNumberValue).first ?? 1)
                } else if has("third|3rd") { addressIndex = 3 }
            }
            let address: Address? = addressIndex < person.addresses.count ? person.addresses[addressIndex] : nil
            if previous, addressIndex < person.addresses.count { usedAddresses.insert(addressIndex) }
            let extraWords = "alternat|secondary|backup|additional|\\bsecond\\b|\\bother\\b|\\banother\\b|\\b(2|two)\\b|2nd"
            let extraLabel = labelOnly.replacingOccurrences(of: "\\S+@\\S+", with: "", options: .regularExpression)
            let isConfirm = labelOnly.range(of: "confirm|re-?enter|repeat|verify|retype|again", options: .regularExpression) != nil
            let isExtraEmail = !isConfirm && extraLabel.range(of: extraWords, options: .regularExpression) != nil
            let isExtraPhone = extraLabel.range(of: extraWords, options: .regularExpression) != nil
            let norm = extraLabel.lowercased().replacingOccurrences(of: "[^a-z]", with: "", options: .regularExpression)
            let codeName = (field.label.components(separatedBy: " | ").dropFirst().joined(separator: " | ").trimmingCharacters(in: .whitespaces).nonEmpty ?? field.name).lowercased()
            func nextEmail() -> String? {
                let byLabel = !isConfirm && !norm.isEmpty && !seenEmailLabels.insert(norm).inserted
                let byName = !isConfirm && !codeName.isEmpty && !seenEmailNames.insert(codeName).inserted
                let plural = emailBoxes > 0 && !isConfirm && codeName.range(of: "(^|[^a-z])emails([^a-z]|$)", options: .regularExpression) != nil
                if !isConfirm { emailBoxes += 1 }
                let repeated = (byLabel || byName || plural) && extraEmails + 1 < person.emails.count
                if !isConfirm, repeated || extraLabel.range(of: extraWords, options: .regularExpression) != nil {
                    extraEmails += 1
                    if extraEmails < person.emails.count { usedEmails.insert(person.emails[extraEmails]); return person.emails[extraEmails] }
                    return nil
                }
                if let e = person.emails.first { usedEmails.insert(e) }
                return person.emails.first
            }
            func nextPhone() -> String? {
                let byLabel = !norm.isEmpty && !seenPhoneLabels.insert(norm).inserted
                let byName = !codeName.isEmpty && !seenPhoneNames.insert(codeName).inserted
                let repeated = (byLabel || byName) && extraPhones + 1 < person.phones.count
                if repeated || extraLabel.range(of: extraWords, options: .regularExpression) != nil {
                    extraPhones += 1
                    if extraPhones < person.phones.count { usedPhones.insert(person.phones[extraPhones]); return person.phones[extraPhones] }
                    return nil
                }
                if let e = person.phones.first { usedPhones.insert(e) }
                return person.phones.first
            }
            func put(_ candidates: [String?], _ what: String) {
                let c = candidates.compactMap { $0 }.filter { !$0.isEmpty }
                if c.isEmpty { if required || field.type == "email" { missing.append(what) } }
                else { values.append(FieldValue(name: field.name, type: field.type, candidates: c, label: field.label)) }
            }
            switch field.type {
            case "hidden", "submit", "button", "image", "reset", "password", "range", "color", "time", "week": continue
            case "checkbox", "radio":
                let agentWords = key.range(of: "authori[sz]ed.?agent|\\bagent\\b|on behalf", options: [.regularExpression, .caseInsensitive]) != nil
                let agentQuestion = agentWords && (field.type == "radio" || hasMyselfBox)
                if !agentQuestion, attestation.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)) != nil, required || key.contains("acknowledg") || key.contains("certif") || isSelfIdentityBox(key) {
                    if isSelfIdentityBox(key) {
                        if !person.mayConfirmOwnIdentity() {
                            needsYou = needsYou ?? L10n.f("This form asks the person to confirm \"I am this person\" (\"%@\"). The app only does that for the account owner, and only if they allowed it.", field.display)
                        }
                    } else {
                        needsYou = needsYou ?? L10n.f("This form asks you to confirm or certify something yourself (\"%@\").", field.display)
                    }
                }
                continue
            default: break
            }
            if has("linkedin"), !has("facebook|twitter|instagram|tiktok|snapchat"), field.type == "text" || field.type == "url" || field.type == "textarea" {
                if let url = person.linkedInURL { put([url], L10n.noun("LinkedIn profile")) }
                else if required { needsYou = needsYou ?? L10n.f("This form asks for your LinkedIn profile (\"%@\"). Add it to your profile, or paste it on the page.", field.display) }
                continue
            }
            if has("\\bssn\\b|social.?security|last.?(4|four)\\b|licen[sc]e|passport|\\bstate.?id\\b|national.?id|\\btax.?id\\b|\\bitin\\b|\\bid.?(number|no\\b|#)|identification.?number|member.?(id|number)|order.?(number|id|no\\b)|reference.?(number|id)|case.?(number|id)|account.?(id|number|no\\b)|claim.?number|policy.?number|\\bhash(ed)?\\b|\\bsha-?(1|256)\\b|\\bmd5\\b|\\bhex\\b|[0-9]+.?character") {
                if required { needsYou = needsYou ?? L10n.f("This form asks for something only you can supply (\"%@\").", field.display) }
                continue
            }
            if !has("mother|father|\\bparent|guardian|spouse|emergency|\\bwitness|referr|\\bfriend"),
               has("maiden|\\balias|nickname|also known|other names?|previous names?|former names?|prior names?|other.{0,10}names?|names? (used|you have used)|\\bakas?\\b") {
                let asked = [has("maiden"), has("nickname"), has("previous|former|prior")].filter { $0 }.count
                let kinds: [NameKind] = asked > 1 ? [.alias, .previousLegal, .maiden, .nickname] : has("maiden") ? [.maiden] : has("nickname") ? [.nickname] : has("previous|former|prior") ? [.previousLegal, .maiden] : [.alias, .previousLegal, .maiden, .nickname]
                let entries = person.names.filter { kinds.contains($0.kind) && !$0.name.isEmpty }
                if entries.isEmpty { if required { needsYou = needsYou ?? L10n.f("This form asks for something we do not have (\"%@\").", field.display) } }
                else {
                    for e in entries { usedNames.insert(e.id) }
                    put([entries.count > 1 ? entries.map(\.name).joined(separator: ", ") : nil, entries[0].name], L10n.noun("Other names"))
                }
                continue
            }
            if has("maiden|mother|father|\\bparent|guardian|spouse|emergency|\\balias|nickname|also known|other names?|previous names?|former names?|prior names?|\\bwitness|referr|facebook|twitter|instagram|linkedin|tiktok|snapchat|(twitter|instagram|social|user|account).{0,8}\\bhandle\\b|username|user name|screen.?name|social media|gender|\\bsex\\b|\\brace\\b|ethnic|marital|employer|occupation|salary|income|birth.?(place|city|state|country|town)|place of birth|country of birth|born in") {
                if required { needsYou = needsYou ?? L10n.f("This form asks for something we do not have (\"%@\").", field.display) }
                continue
            }
            if !required, field.type == "email" || labelEmail, labelOnly.range(of: "alternat|secondary|backup|second e-?mail|other e-?mail|if different", options: .regularExpression) != nil,
               labelOnly.range(of: "confirm|re-?enter|repeat|verify|retype", options: .regularExpression) == nil, extraEmails + 1 >= person.emails.count { continue }
            if key.contains("agent") || key.contains("on behalf") || key.contains("customer id") || key.contains("account number") {
                if required { needsYou = needsYou ?? L10n.f("This form asks for something only you can supply (\"%@\").", field.display) }
                continue
            }
            if key.range(of: "\\b(middle|mn|mi|suffix)\\b|middle.?name|middle.?initial", options: .regularExpression) != nil,
               key.range(of: "first|pr[ée]nom|vorname|given", options: .regularExpression) == nil { continue }
            if key.range(of: "(^|[^a-z])ip.?address|whatismyip|\\bip\\b", options: .regularExpression) != nil { continue }
            if isListingField(field) {
                if let listingURL { values.append(FieldValue(name: field.name, type: field.type, candidates: [listingURL.absoluteString], label: field.label)) }
                else { needsYou = needsYou ?? L10n.t("This form needs the link to your listing on the site, which you find there first.") }
                continue
            }
            if has("\\bmaid\\b|\\bidfa\\b|\\baaid\\b|advertising.?(id|identifier)|mobile.?ad(vertising)?.?(id|identifier)|\\bad.?id\\b|device.?(id|identifier)") {
                if let advertisingID { put([advertisingID], L10n.noun("Advertising ID")) }
                else if required { needsYou = needsYou ?? L10n.t("This form asks for your phone's advertising ID, which needs your permission to read.") }
                continue
            }
            if has("\\bbusiness\\b.{0,20}(street|address|e-?mail|phone|telephone|city|state|zip|postal|contact|fax)") { continue }
            if !has("(first|last|sur|family|given).?name"), has("company|organi[sz]ation|business (name|type)|job.?title|industry|department|company size|\\bemployees\\b|\\brole\\b") {
                if required { needsYou = needsYou ?? L10n.f("This form asks for business details (\"%@\"), so it is a business contact form and not a personal opt-out.", field.display) }
                continue
            }
            if has("today.?s date|current date|date of (request|submission)|\\bdate\\b|\\btoday\\b") && !has("birth|dob|born") {
                let isToday = has("today|current date|date of (request|submission)|(request|submission|signature|signing|signed|submitted).{0,8}date|date.{0,16}(signed|submitted|request)")
                    || visibleLabel.lowercased().range(of: "^\\s*\\*?\\s*date\\s*(\\*|:|\\(required\\))?\\s*$", options: .regularExpression) != nil
                if !isToday {
                    if required { needsYou = needsYou ?? L10n.f("This form asks for something we do not have (\"%@\").", field.display) }
                    continue
                }
                let now = Date(), f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
                let shapes = field.type == "month" ? ["yyyy-MM"] : field.type == "datetime-local" ? ["yyyy-MM-dd'T'HH:mm"] : ["yyyy-MM-dd", "MM/dd/yyyy", "MMMM d, yyyy"]
                put(shapes.map { f.dateFormat = $0; return f.string(from: now) }, L10n.noun("Date")); continue
            }
            if field.type == "month" {
                if has("birth|dob|born"), let b = person.birthdate, b.count == 10 { put([String(b.prefix(7))], L10n.noun("Birth month")) }
                continue
            }
            if has("street.{0,12}city.{0,12}state") {
                if let a = address, let street = a.street { put(["\(street), \(a.city), \(a.state) \(a.zip ?? "")".trimmingCharacters(in: .whitespaces)], L10n.noun("Street address")) }
                else if required { missing.append(L10n.noun("Street address")) }
                continue
            }
            if has("relationship (with|to)|relation to|data subject.?s relationship") {
                put(["Consumer, no business relationship", "Consumer", "No relationship", "None", "Individual", "Other", "Not applicable", "N/A"], L10n.noun("Relationship")); continue
            }
            if has("e-?sign|signature|sign here|typed name|type your (full )?name") && field.type != "file" && field.type != "canvas" {
                put([legal], L10n.noun("Signature")); continue
            }
            if has("\\bage\\b.{0,10}(range|group|bracket)|age.?(range|group|bracket)") {
                if field.type == "select", let age = person.age() { put([String(age)], L10n.noun("Age")) }
                continue
            }
            if has("\\bage\\b") && !has("manage|message|usage|page|image|stage|average") {
                if let age = person.age() { put([String(age)], L10n.noun("Age")) } else if required { missing.append(L10n.noun("Birthdate")) }
                continue
            }
            if let b = person.birthdate, b.count == 10, (has("birth|dob|born") && !has("street|address")) || has("^(month|day|year)\\b|\\b(month|day|year)\\b") {
                let p = b.split(separator: "-").map(String.init)
                if p.count == 3, let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]) {
                    let months = ["January","February","March","April","May","June","July","August","September","October","November","December"]
                    if has("month") { put([String(m), String(format: "%02d", m), months[m - 1], String(months[m - 1].prefix(3))], L10n.noun("Birth month")); continue }
                    if has("\\bday\\b") { put([String(d), String(format: "%02d", d)], L10n.noun("Birth day")); continue }
                    if has("\\byear\\b") { put([String(y)], L10n.noun("Birth year")); continue }
                }
            }
            if visibleLabel.lowercased().range(of: "^\\s*(subject|topic|regarding)\\s*(\\*|:|\\(required\\))?\\s*$", options: .regularExpression) != nil { put(["Privacy opt-out and deletion request"], L10n.noun("Subject")); continue }
            if field.type == "select", has("subject|topic|regarding|reason for|type of (request|inquiry)|inquiry type|how can we help"), !has("state|province|country|month|\\bday\\b|\\byear\\b|birth|dob|city|zip|postal") {
                put(["Privacy opt-out and deletion request", "Privacy request", "Opt out", "Opt-out", "Do not sell", "Delete", "Privacy", "Other"], L10n.noun("Subject")); continue
            }
            if field.type == "select", has("message|comments?|details|description|tell us|your request") { continue }
            if (field.type == "textarea" || field.type == "text"), has("legal.?info|legal basis|basis for (your |the )?request|applicable law|cite .{0,30}law|which law|law that (affords|gives|protects)"), !has("threat|harm|danger") {
                put([FormFiller.legalBasis(for: person)], L10n.noun("Legal basis")); continue
            }
            if has("message|comments?|details|reason|description|how can we help|tell us|additional (info|information)|\\bnotes?\\b|your request|request type description") && (field.type == "textarea" || required) && !has("email|password|address") {
                put([FormFiller.standardRequest(for: person), shortRequest], L10n.noun("Message"))
                if values.last?.name == field.name { messageSlots.append(values.count - 1) }
                continue
            }
            if has("address.?(line.?)?(2|two)|address2|line.?(2|two)|street.?(address.?)?(line.?)?2\\b|second.?(line|address)|\\b(apt|apartment|suite|unit|floor)\\b|adresse.?2|c/o") { if required { put(["N/A"], L10n.noun("Address line 2")) }; continue }
            if has("country|\\bpays\\b|pa[ií]s\\b"), !(labelPhone && field.type != "select") {
                if let code = person.countryCode {
                    if code == "US" { put(["United States", "United States of America", "USA", "US"], L10n.noun("Country")) }
                    else { put([Regions.englishName(code), code, code == "GB" ? "UK" : nil, code == "GB" ? "United Kingdom of Great Britain and Northern Ireland" : nil], L10n.noun("Country")) }
                }
                continue
            }
            if labelOnly.range(of: "\\b(zip|postal)\\b|code postal|c[óo]digo postal|\\bplz\\b", options: .regularExpression) != nil, labelOnly.range(of: "state|province|region|country", options: .regularExpression) == nil {
                put([address?.zip], L10n.noun("Zip code")); continue
            }
            if field.type == "select", has("phone|mobile|tel\\b|ph.?ext|t[ée]l[ée]phone") {
                put(person.countryCode == "US" || person.countryCode == nil ? ["United States", "United States (+1)", "🇺🇸", "+1", "US", "USA"] : [Regions.englishName(person.countryCode ?? "")], L10n.noun("Country code")); continue
            }
            if has("(full|complete|entire|whole).{0,6}address|address.{0,6}(in full|complete)") && !labelEmail && field.type != "email" {
                if let a = address, let street = a.street { put(["\(street), \(a.city), \(a.state) \(a.zip ?? "")".trimmingCharacters(in: .whitespaces), street], L10n.noun("Street address")) }
                else if required { missing.append(L10n.noun("Street address")) }
                continue
            }
            if has("(house|street|building).?(no\\b|number|num\\b|#)|street.?number|\\bhouse\\b|street.?name") {
                let parts = (address?.street ?? "").trimmingCharacters(in: .whitespaces)
                let m = parts.range(of: "^\\d+[A-Za-z]?(-\\d+)?\\s+", options: .regularExpression)
                if has("street.?name") && !has("number|\\bno\\b") { put([m.map { String(parts[$0.upperBound...]) } ?? parts], L10n.noun("Street name")) }
                else { put([m.map { String(parts[..<$0.upperBound]).trimmingCharacters(in: .whitespaces) }], L10n.noun("House number")) }
                continue
            }
            if has("(first|given).{0,12}(and|&|/|\\+|,).{0,12}(last|sur|family)|(last|sur|family).{0,12}(and|&|/|\\+|,).{0,12}(first|given)"), !has("middle") { put([legal], L10n.noun("Full name")); continue }
            if field.type != "email", field.type != "tel", has("e-?mails\\b|email addresses|phone numbers|phones\\b|mobile numbers") {
                let isEmails = has("e-?mails\\b|email addresses"), others = extraLabel.range(of: extraWords, options: .regularExpression) != nil
                let all = isEmails ? person.emails : person.phones
                let list = others ? Array(all.dropFirst()) : all
                if list.isEmpty { continue }
                let glue = field.type == "textarea" || has("per line|newline|line.?break") ? "\n" : ", "
                if isEmails { usedEmails.formUnion(list) } else { usedPhones.formUnion(list) }
                put([list.joined(separator: glue), list.joined(separator: ", ")], isEmails ? L10n.noun("Email address") : L10n.noun("Phone number")); continue
            }
            if labelPhone && field.type != "email" { let v = nextPhone(); if v == nil, isExtraPhone { continue }; put([v], L10n.noun("Phone number")) }
            else if field.type == "email" || labelEmail || has("e-?mail|courriel|correo") { let v = nextEmail() ?? (required && isExtraEmail ? person.emails.first : nil); if v == nil, isExtraEmail { continue }; put([v], L10n.noun("Email address")) }
            else if has("first|fname|given|pr[ée]nom|vorname") || (has("\\bnombre\\b") && hasApellido) { put([first], L10n.noun("First name")) }
            else if has("last|(?<!ful)lname|surname|family|nom de famille|apellido|nachname|familienname") || (has("\\bnom\\b") && hasPrenom) { put([last], L10n.noun("Last name")) }
            else if has("full|\\bname\\b|\\bnom\\b|\\bnombre\\b") { put([legal], L10n.noun("Full name")) }
            else if has("city|\\bville\\b|ciudad|\\bstadt\\b|\\bort\\b") { put([address?.city], L10n.noun("City")) }
            else if has("state|province|jurisdiction|resident|reside|residency|residence|\\bregion\\b|\\b[ée]tat\\b|\\bestado\\b|bundesland") {
                put([address?.state, address.flatMap { USStates.name(for: $0.state) }], L10n.noun("State"))
            }
            else if has("zip|postal|code postal|c[óo]digo postal|\\bplz\\b") { put([address?.zip], L10n.noun("Zip code")) }
            else if has(phoneWords) || field.type == "tel" { let v = nextPhone(); if v == nil, isExtraPhone { continue }; put([v], L10n.noun("Phone number")) }
            else if has("birth|dob|naissance|nacimiento|geburt") && !has("street|address") { put([person.birthdate], L10n.noun("Birthdate")) }
            else if has("address|street|adresse|direcci[óo]n|stra[ßs]e|\\bcalle\\b|\\brue\\b") { put([address?.street], L10n.noun("Street address")) }
            else if required, field.type != "select" { needsYou = needsYou ?? L10n.f("This form asks for something we do not have (\"%@\").", field.display) }
        }
        if let line = unplacedDetails(person: person, usedEmails: usedEmails, usedPhones: usedPhones, usedAddresses: usedAddresses, usedNames: usedNames) {
            for i in messageSlots {
                let c = values[i].candidates
                values[i] = FieldValue(name: values[i].name, type: values[i].type, candidates: [c[0] + " " + line] + c, label: values[i].label)
            }
        }
        if let needsYou { return FillPlan(values: values, verdict: .needsYou(needsYou)) }
        if !missing.isEmpty { return FillPlan(values: values, verdict: .needsData(Array(Set(missing)).sorted())) }
        if values.isEmpty { return FillPlan(values: [], verdict: .needsYou(L10n.t("We could not match any of this form's fields to your profile."))) }
        if person.mayConfirmOwnIdentity() { values.append(FieldValue(name: "", type: confirmIdentityType, candidates: ["on"], label: "")) }
        return FillPlan(values: values, verdict: .ready)
    }

    public static func legalBasis(for person: Person) -> String {
        let country = person.countryCode ?? "US"
        if country != "US" {
            return "I am afforded the right to opt out of the sale and sharing of my personal information, and to have it deleted, under \(Regions.law(forCountry: country)) and the GDPR where it applies to me."
        }
        return "I am afforded the right to opt out of the sale and sharing of my personal information, and to have it deleted, under the California Consumer Privacy Act (CCPA), the GDPR where it applies to me, and similar state privacy laws."
    }

    static func unplacedDetails(person: Person, usedEmails: Set<String>, usedPhones: Set<String>, usedAddresses: Set<Int>, usedNames: Set<UUID>) -> String? {
        var parts: [String] = []
        let emails = person.emails.dropFirst().filter { !usedEmails.contains($0) && !$0.isEmpty }
        if !emails.isEmpty { parts.append("other emails: " + emails.joined(separator: ", ")) }
        let phones = person.phones.dropFirst().filter { !usedPhones.contains($0) && !$0.isEmpty }
        if !phones.isEmpty { parts.append("other phone numbers: " + phones.joined(separator: ", ")) }
        let names = person.names.filter { $0.kind != .legal && !$0.name.isEmpty && !usedNames.contains($0.id) }
        if !names.isEmpty { parts.append("other names: " + names.map(\.name).joined(separator: ", ")) }
        let past = person.addresses.enumerated().filter { $0.offset > 0 && !usedAddresses.contains($0.offset) }.map { Self.oneLine($0.element) }.filter { !$0.isEmpty }
        if !past.isEmpty { parts.append("previous addresses: " + past.joined(separator: "; ")) }
        return parts.isEmpty ? nil : "I may also appear under " + parts.joined(separator: "; ") + "."
    }

    public static func oneLine(_ a: Address, years: Bool = true) -> String {
        let region = [a.state, a.zip ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
        var s = [a.street ?? "", a.city, region].filter { !$0.isEmpty }.joined(separator: ", ")
        if years, !s.isEmpty, a.fromYear != nil || a.toYear != nil { s += " (\([a.fromYear.map(String.init), a.toYear.map(String.init)].compactMap { $0 }.joined(separator: "-")))" }
        return s
    }

    public static let shortRequest = "Please delete my personal information and stop selling or sharing it."

    public static func standardRequest(for person: Person) -> String {
        let country = person.countryCode ?? "US"
        if country != "US" {
            let place = Regions.englishName(country).map { " resident of \($0)" } ?? ""
            return "I am an individual\(place). Under \(Regions.law(forCountry: country)), please stop using my personal information for marketing, profiling and sale, delete the personal information you hold about me, and keep me on your suppression list so it is not collected again. Please confirm by email."
        }
        let state = person.addresses.first.flatMap { USStates.name(for: $0.state) } ?? ""
        let where_ = state.isEmpty ? "" : " and a resident of \(state)"
        return "I am an individual\(where_). Please stop selling or sharing my personal information, delete the personal information you hold about me, and keep me on your suppression list so it is not collected again. Please confirm by email."
    }

    public static let confirmIdentityType = "confirm-identity"
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
