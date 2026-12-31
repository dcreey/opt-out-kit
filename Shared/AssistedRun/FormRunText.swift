import Foundation
import OptOutKitCore

enum FormRun {
    static let pageGone = "the page was gone (not found)"
    static let pageRefused = "the site would not show its page to this phone (it blocked the connection; a VPN can cause this)"
    nonisolated static let humanCheckAfterSending = "a human check the page asked for after sending"
    nonisolated static let wrongCodeReason = "the site did not accept the code"
    nonisolated static let wrongCountry = "the site does not take requests from the country the phone was connecting from (a VPN can cause this)"

    private nonisolated static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    nonisolated static func newText(before: String, after: String) -> String {
        let seen = Set(before.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) })
        return after.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !seen.contains($0) }.joined(separator: "\n")
    }

    nonisolated static func classifyConfirmed(_ text: String) -> SubmitOutcome {
        let kept = text.split(whereSeparator: \.isNewline).map(String.init).filter { !isInstruction($0) && !isCheckStatus($0) }.joined(separator: "\n")
        if text.isEmpty { return .failed("") }
        if rejectsCode(text) { return .rejected(wrongCodeReason) }
        if asksForCode(kept) { return .failed("the page is waiting for a code from the person") }
        if asksForHumanCheck(text) { return .challenged(humanCheckAfterSending) }
        if saysNoRecordFound(kept) { return .notListed }
        return kept.isEmpty ? .failed("no success message was shown") : classify(kept)
    }

    nonisolated static func asksForHumanCheck(_ text: String) -> Bool {
        matches(text, "(complete|finish|pass|solve) the (verification|security|captcha|human|bot|robot) ?(challenge|check|verification|test)?|(verify|confirm|prove) (that )?you('| a)?re (a )?human|(verify|confirm) you are not a (robot|bot)|captcha (is )?(required|failed|missing|not (completed|solved))|(failed|missing) (the )?(captcha|human|security) (check|verification|challenge)")
    }

    nonisolated static func rejectsCode(_ text: String) -> Bool {
        matches(text, "(code|otp|passcode)[^.\\n]{0,40}(not (right|correct|valid|accepted)|incorrect|invalid|did not match|does not match|doesn.t match|didn.t match|expired|wrong)|(incorrect|invalid|wrong|expired) (verification |security |one[- ]?time |confirmation )?(code|otp|passcode)")
    }

    nonisolated static func isCheckStatus(_ line: String) -> Bool {
        matches(line.trimmingCharacters(in: .whitespaces), "^(success!?|verified!?|verification (complete|successful)!?|you are verified!?|you('re| are) (a )?human!?|i'?m not a robot|verifying\\.*)$")
    }

    nonisolated static func isInstruction(_ line: String) -> Bool {
        if matches(line, "\\byou (agree|state|acknowledge|confirm|certify|consent)\\b|\\bby (submitting|clicking|checking|signing)\\b|\\bi agree\\b|will be (processed|reviewed|handled|completed)|within \\d+ (business )?(days|hours)|select (one|from|your)|list below|your choices|\\(required\\)") { return true }
        if matches(line, "thank you|thanks for|has been (received|submitted|sent|processed)|have been (received|submitted)|was (received|submitted|sent)|successfully|is complete") { return false }
        return matches(line, "^\\s*(note:|\\*)|\\b(if you|if we|when you|once you|until you|before you|after you|clicking|click|select this|does not submit|not submit|only after|to process|unless|you must|please (enter|provide|select|choose))\\b")
    }

    nonisolated static func asksForCode(_ text: String) -> Bool {
        matches(text, "(enter|type|input|submit|paste) (the |your |a |this )?((\\d+|six|four|five)[- ]?(digit|character) |verification |confirmation |one[- ]?time |security |email |e-?mail |authentication )*(code|otp|passcode)|\\botp\\b|(check|look in|see) (your|the) (e-?mail|inbox|messages?)[^.]{0,40}\\bcode|\\bcode (has been |was |is being |is |will be |gets )?(sent|e-?mailed|emailed)|(sent|e-?mailed|emailed) (you |to you |the address[^.]{0,30} )?(an? |the )?([a-z0-9-]+ )?code|[0-9]-digit code")
    }

    nonisolated static func looksFinished(_ text: String) -> Bool {
        matches(text, "(removal|opt.?out|deletion|request|verification) (is |has been |was )?(now )?(complete[d]?|confirmed|successful(ly)?|verified|finali[sz]ed)|(has|have) been (removed|deleted|suppressed|opted.?out)|(successfully|now) (removed|deleted|opted.?out|unsubscribed|verified|confirmed)|you (have|'ve) been (removed|opted.?out|unsubscribed)|(record|profile|listing|information)s? (has |have |was |were )?(been )?(removed|deleted|suppressed)|e-?mail (address )?(has been |is )?(verified|confirmed)|you are all set|you're all set")
    }

    nonisolated static func saysNoRecordFound(_ text: String) -> Bool {
        let thing = "(matching )?(data|records?|results?|matches|listings?|profiles?|information|people|persons?|entries)"
        let says = "\\bno \(thing)( (was|were|has been|have been|could be))? found\\b|\\b(could ?n.?t|could not|did ?n.?t|did not|were unable to|was unable to|unable to) (find|locate) (any|a|your) \(thing)|\\bwe found no \(thing)|\\b0 (results|records|matches)( were)? found|\\bno \(thing) (match|matched) your (search|criteria|information)"
        return text.split(whereSeparator: \.isNewline).contains { line in
            let s = String(line)
            return !matches(s, "^\\s*(if|when|in case)\\b|\\bif (no|we|you)\\b") && matches(s, says)
        }
    }

    nonisolated static func saysSending(_ text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).contains { matches(String($0), "^\\s*(submitting|sending|processing)(\\.{3}|…)?\\s*$") }
    }

    nonisolated static func sentButUnanswered(_ newText: String) -> Bool {
        guard saysSending(newText), !rejectsCode(newText), !asksForCode(newText) else { return false }
        switch classify(newText) {
        case .rejected, .challenged: return false
        case .failed(let why): return why == "no success message was shown"
        default: return true
        }
    }

    nonisolated static func saysStillWorking(_ text: String) -> Bool {
        matches(text, "processing your (request|submission)|being processed|please wait|do not (close|leave|refresh) (this|the) (page|window)|still (working|processing)") && !looksFinished(text)
    }

    nonisolated static func mentionsOptOutControl(_ text: String) -> Bool {
        matches(text, "opt.?(me.?)?out|remove (me|my|this)|do not sell")
    }

    nonisolated static func mentionsEmailFollowUp(_ text: String) -> Bool {
        matches(text, "check your (e-?mail|inbox|spam)|(emailed|e-?mailed|sent) (you |the address[^.]{0,30})?an? (confirmation|verification) (link|e-?mail|message)|confirm your (e-?mail|request)|(sent|sending|emailed|e-?mailed) (you )?an? (e-?mail|message|link)|(we|you)('ll| will| are going to)? (send|email|receive) (you )?(an? )?[^.]{0,40}(confirmation|verification|follow-?up) (e-?mail|link|message)|verif(y|ication)[^.]{0,30}(e-?mail|link)|follow-?up e-?mail|link (in|from) (the|that|our|this) e-?mail|click (on )?the (confirmation )?link|e-?mail (with|containing) (a |the )?(link|instructions|next steps)|additional (information|steps) (will be|is|are) (sent|required)")
    }

    nonisolated static func finishIsCertain(_ text: String) -> Bool { looksFinished(text) && !mentionsEmailFollowUp(text) }

    nonisolated static func requiredBoxLeftEmpty(_ text: String) -> String? {
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let i = lines.firstIndex(where: { matches($0, "^(this (field|question) is (mandatory|required)|(this )?field (is )?(mandatory|required)|required field|(this )?(field )?cannot be (empty|blank)|please (fill in|complete) this field)\\.?$") }) else { return nil }
        let name = lines[..<i].reversed().prefix(3).first { $0.count <= 40 && !matches($0, "^(choose|select|pick|please (choose|select)|enter|type)\\b|^-+") }
            .map { $0.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces) }
        return (name?.isEmpty == false) ? "the site says a required box was left empty: \(name!)" : "the site says a required box was left empty"
    }

    nonisolated static func classify(_ text: String) -> SubmitOutcome {
        let t = text.lowercased().replacingOccurrences(of: "no (further|other|additional|more) (action|steps?)[^.\\n]{0,20} (is|are) (required|needed)|nothing (else|more|further) is (required|needed)", with: " ", options: .regularExpression)
        if matches(t, "(does not|doesn.t|do not|cannot|can.t) accept (submissions|requests|entries) from your (country|region|location)|not available (in|from) your (country|region|location)") { return .rejected(wrongCountry) }
        if matches(t, "too many requests|rate.?limit(ed)?|error 429|429 too many") { return .failed(AutoOptOut.rateLimited) }
        if let missing = requiredBoxLeftEmpty(text) { return .rejected(missing) }
        if matches(t, "problem with your submission|review the fields|fields? (have|has) an error|error occurred|something went wrong|please (try again|correct)|is required|invalid|could not be (processed|verified)") { return .rejected("the site showed an error after sending") }
        let success = matches(t, "follow-?up e-?mail|(we|you)('ll| will) (send|email|receive)[^.]{0,40}(e-?mail|link)|thank you|thanks for|success(ful(ly)?)?\\b|request (has been |was )?(received|submitted|processed|sent|logged|recorded)|(profile|listing|record)s? (has |have |was |were |is |are )?(now |been |successfully )*blocked|(successfully|been) blocked|we (will|'ll) (process|review|be in touch|contact)|your (request|submission) (is|has been)|we (have )?received (your|the)|thank you[.,!]? we|we have received|has been (received|submitted|processed)|check your (e-?mail|inbox)|confirm your (e-?mail|request)|sent you an? e-?mail|verification (e-?mail|link)|allow up to [0-9]+ days|will be (removed|processed|deleted)|opt-?out (has been |was |is )?(received|processed|successful|recorded)|submit+ed to be (opted.?out|removed|deleted)|please allow [0-9]+ (business )?days")
        if success { return .submitted(awaitingEmail: mentionsEmailFollowUp(t)) }
        if matches(t, "please enter|please provide") { return .rejected("the site flagged a field or asked to try again") }
        return .failed("no success message was shown")
    }
}
