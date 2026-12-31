import SwiftUI
import OptOutKitCore

struct RunReportSheet: View {
    let report: RunReport
    let done: () -> Void

    @EnvironmentObject var model: AppModel
    @State private var explainEmail = false

    var body: some View {
        NavigationStack { content.navigationBarHidden(true) }
            .onAppear {
                if model.shouldExplainEmailLinks, report.rows.contains(where: { if case .submitted(true) = $0.result { return true } else { return false } }) {
                    model.markEmailLinksExplained(); explainEmail = true
                }
            }
            .sheet(isPresented: $explainEmail) { EmailCheckExplainer(openTab: { explainEmail = false; done(); model.requestedTab = 2 }) { explainEmail = false } }
            .presentationDetents([.medium, .large])
    }

    private var content: some View {
        VStack(spacing: 12) {
            Image(systemName: report.allSucceeded ? "checkmark.seal.fill" : "hand.point.up.left.fill")
                .font(.system(size: 40)).foregroundStyle(report.allSucceeded ? .green : .blue).padding(.top, 20)
            Text(report.attempted == 0 ? Loc.t("No site needed sending this time")
                 : report.allSucceeded ? Loc.f("All %lld sites went through", report.sent)
                 : Loc.f("%lld of %lld sites went through", report.sent, report.attempted))
                .font(.title2.bold()).multilineTextAlignment(.center).accessibilityIdentifier("run-report-title")
            if report.attempted == 0 || report.allSucceeded {
                if report.allSucceeded {
                    Text("Nothing more to do for these. Some sites email a link to confirm; that tap is yours.").font(.callout).multilineTextAlignment(.center)
                }
                Button("Done", action: done).buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("run-report-done")
            } else {
                Text(Loc.f("%lld moved to semi-automatic. Each needs a person for one step, usually a check: we fill in the form, you clear the check and send.", report.needYou.count))
                    .font(.callout).multilineTextAlignment(.center).accessibilityIdentifier("run-report-moved")
                Button { done(); model.requestedTab = 0 } label: { Text("Start the semi-automated sites").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("run-report-start-semi")
                Button("Later", action: done).accessibilityIdentifier("run-report-done")
            }
            if report.skippedCount > 0 {
                VStack(spacing: 4) {
                    Text(Loc.f("%lld more were not tried this time:", report.skippedCount)).font(.subheadline.bold())
                    ForEach(report.topSkipReasons, id: \.0) { why, n in
                        Text(verbatim: "\(n) · \(why)").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                .accessibilityElement(children: .combine).accessibilityIdentifier("run-report-skipped")
            }
            if let person = model.people.first(where: { $0.id == report.personID }) {
                NavigationLink { RunReviewView(person: person) } label: {
                    Label("Review every site and its screenshot", systemImage: "photo.on.rectangle.angled")
                }
                .font(.footnote).accessibilityIdentifier("run-report-review")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
    }
}
