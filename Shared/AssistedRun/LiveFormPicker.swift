import Foundation
import OptOutKitCore

struct LiveField: Decodable, Equatable {
    var token: String
    var name: String
    var type: String
    var label: String
    var required: Bool
    var visible: Bool
    var disabled: Bool?
}

struct LiveForm: Decodable, Equatable {
    var token: String, action: String, method: String
    var visible: Bool
    var fields: [LiveField]
    var buttons: [String]
    var text: String
    var ctx: String?, head: String?

    func asOptOutForm(page: URL) -> OptOutForm {
        OptOutForm(page: page, method: method.lowercased(), action: URL(string: action),
                   fields: fields.filter(\.visible).map { FormField(type: $0.type, name: $0.token, label: ($0.label + ($0.required && !$0.label.contains("*") ? " *" : "") + ($0.name.isEmpty ? "" : " | " + $0.name)).trimmingCharacters(in: .whitespaces)) }, hops: 1)
    }
}

enum LiveFormPicker {
    nonisolated static func movesToNextStep(_ f: LiveForm) -> Bool {
        let forward = f.buttons.filter { $0.range(of: "^\\s*(back|previous|cancel|close)\\s*$", options: [.regularExpression, .caseInsensitive]) == nil }
        return !forward.isEmpty && forward.allSatisfy { $0.range(of: "^\\s*(next|continue|next step|proceed|continue to next step)\\s*[›>→]?\\s*$", options: [.regularExpression, .caseInsensitive]) != nil }
    }

    private nonisolated static func isChoiceField(_ f: LiveField) -> Bool { f.type == "radio" || f.type == "checkbox" }
    private nonisolated static func hasOnlyChoices(_ f: LiveForm) -> Bool { !f.fields.contains { $0.visible && !isChoiceField($0) && $0.type != "hidden" } }

    nonisolated static func isChoiceStep(_ f: LiveForm) -> Bool {
        movesToNextStep(f) && f.fields.contains(where: isChoiceField) && hasOnlyChoices(f)
    }

    nonisolated static func isChoiceOnlyRequest(_ f: LiveForm) -> Bool {
        let ids = f.fields.filter { isChoiceField($0) && has(idKind, $0.label) }
        let byEmail = ids.count >= 3 && ids.contains { $0.label.lowercased().contains("mail") }
        return !movesToNextStep(f) && hasOnlyChoices(f) && (byEmail || f.fields.contains { isChoiceField($0) && has(removalWord, $0.label) })
    }

    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: .caseInsensitive) }
    private static let removalWord = re("delet|opt.?out|do not sell|remov|eras")
    private static let idKind = re("^\\s*(cookie|mobile|e-?mail|ip address|device id|maid)\\b")
    private static let marketing = re("subscribe|free trial|get started|sign.?up|log.?in|sign.?in|search|book a|demo|contact us|get in touch|newsletter|join|download|add another")
    private static let optOut = re("opt.?(me.?)?out|do not sell|don.?t sell|do-not-sell|privacy|delete|deletion|remove|eras(e|ure)|request|rights|unsubscribe|suppress|removal")
    private static let signup = re("subscribe|newsletter|sign.?up|register(?!ed)|create (an? )?account|\\bjoin\\b|waitlist|\\bdemo\\b|free trial|get started|contact sales|talk to|activation|log.?in|sign.?in|shortlist|get in touch|send message|contact us|request a (quote|call)|book a|get my [a-z ]*(guide|report)|show my report|free (guide|report)")
    private static let signupContext = re("newsletter|(?<!un)subscrib(e|ing|ed)|receive (updates|news|emails?)|and receive|in your inbox|to your inbox|stay (updated|in the loop)|get (the )?(latest|updates)|join our|sign.?up for|free trial|updates (and|&) insights|delivered to|receive (communications|marketing)|agree to receive")
    private static let strongOptOut = re("opt.?(me.?)?out|do not sell|don.?t sell|privacy (request|choices|rights)|delete my|deletion request|erasure|data subject|remove (me|my)")
    private static let businessField = re("(business|work|corporate|company) e-?mail|\\bindustry\\b|job (title|function|role)|company size|number of employees")
    private static let notOptOut = re("get a quote|request a (consultation|quote)|consultation|speak with|schedule a|what to report|contact(ing)? us|thank you for contacting|send (us )?a? ?message|put some numbers|confirm you are human|verify you are human")
    private static let passwordWord = re("pass\\s*word|passwort|contrase")
    private static let maskedData = re("ssn|social|last (4|four)|phone|digit|\\bpin\\b|\\btel\\b|mobile")
    private static let navigationToggle = re("navigation|\\bmenu\\b|submenu|hamburger")
    private static let deceasedForm = re("deceased|decedent|late (husband|wife|mother|father)|passed away")
    private static let identity = re("first|last|name|email|e-mail|address|zip|postal|phone|city")
    private static let removalHeading = re("remove[ -](your|my)[ -](personal[ -])?(info|information|data|record|listing)|opt.?out|do not sell|delete (your|my)")
    private static let searchButton = re("^\\s*search( now)?\\s*$")
    private static let ownWords = re("opt.?(me.?)?out|do not sell|unsubscribe|delete|remove|eras(e|ure)")
    private static let emailWord = re("e-?mail")

    private nonisolated static func has(_ re: NSRegularExpression, _ s: String) -> Bool { re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }

    static func isDedicatedOptOut(_ f: LiveForm, pageContext: String = "") -> Bool {
        guard score(f, pageContext: pageContext) >= 3 else { return false }
        let own = f.buttons.joined(separator: " ") + " " + f.text + " " + (f.ctx ?? "")
        return has(strongOptOut, own) || has(ownWords, f.buttons.joined(separator: " "))
    }

    static let contactFormRoutes: [String] = ["affordable background checks"]

    static func score(_ f: LiveForm, pageContext: String = "") -> Int {
        let fields = f.fields.filter { $0.visible && !["hidden", "submit", "button", "image", "password"].contains($0.type) }
        guard !fields.isEmpty else { return -100 }
        let buttons = f.buttons.joined(separator: " "), heading = f.text, ctx = f.ctx ?? ""
        if fields.contains(where: { $0.type == "email" && $0.disabled == true }) { return -100 }
        if contactFormRoutes.contains(where: { pageContext.lowercased().contains($0) }), fields.contains(where: { $0.type == "textarea" }),
           fields.contains(where: { $0.type == "email" || has(identity, $0.label + " " + $0.name) }) { return 6 }
        if has(notOptOut, buttons + " " + String(heading.prefix(200)) + " " + (f.head ?? "")) && !has(strongOptOut, heading + " " + buttons + " " + (f.head ?? "")) { return -100 }
        if f.fields.contains(where: { $0.visible && has(passwordWord, $0.label + " " + $0.name) && !has(maskedData, $0.label + " " + $0.name) }) { return -100 }
        if fields.allSatisfy({ ["checkbox", "radio"].contains($0.type) && has(navigationToggle, $0.label + " " + $0.name) }) { return -100 }
        if f.buttons.isEmpty, fields.allSatisfy({ $0.type == "select" }), !has(optOut, fields.map { $0.label + " " + $0.name }.joined(separator: " ") + " " + heading + " " + (f.head ?? "")) { return -100 }
        if has(signup, buttons + " " + String(heading.prefix(200))) && !has(optOut, buttons) && !has(strongOptOut, heading) { return -100 }
        if fields.count <= 3 && has(signupContext, ctx) && !has(strongOptOut, heading + " " + buttons) { return -100 }
        if fields.contains(where: { has(businessField, $0.label + " " + $0.name) }) && !has(strongOptOut, heading + " " + buttons) && !has(optOut, buttons) { return -100 }
        if fields.count <= 1 && !has(optOut, buttons + " " + heading) && !has(strongOptOut, ctx) { return -100 }
        var s = 0
        if has(optOut, buttons) { s += 4 }
        if has(optOut, heading) { s += 2 }
        if has(deceasedForm, heading + " " + buttons + " " + pageContext.prefix(300)) { s -= 8 }
        let removalHead = has(removalHeading, (f.head ?? "") + " " + heading + " " + pageContext)
        if removalHead { s += 2 }
        if has(marketing, buttons) && !(removalHead && has(searchButton, buttons)) { s -= 6 }
        if has(marketing, heading) && !has(optOut, buttons) { s -= 3 }
        if has(optOut, pageContext) { s += 3 }
        s += min(4, fields.filter { has(identity, $0.label + " " + $0.name) }.count)
        if fields.contains(where: { $0.type == "email" || has(emailWord, $0.label + $0.name) }) { s += 2 }
        return s
    }

    static func pick(_ forms: [LiveForm], pageContext: String = "") -> LiveForm? {
        let ranked = forms.map { ($0, score($0, pageContext: pageContext)) }.sorted { $0.1 > $1.1 }
        return ranked.first.flatMap { $0.1 >= 3 ? $0.0 : nil }
    }
}
