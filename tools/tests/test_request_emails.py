import os, sys, unittest
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import request_emails as R

# cinqdi.com's policy (2026-12-03), shortened: the unsubscribe sentence comes first and must not count.
CINQDI = ("You may unsubscribe from receiving marketing or other commercial emails from us by emailing us to CinqDI Support at support@cinqdi.com. "
          "To Exercise Rights In order to exercise your Right to Opt Out, please visit our page. In order to exercise your other rights described above, "
          "please send an email to support@cinqdi.com or submit a request through the linked form.")


class AskedForRequests(unittest.TestCase):
    def test_a_general_address_the_policy_names_for_requests_counts(self):
        self.assertEqual(R.asked_for_requests("cinqdi.com", CINQDI), "support@cinqdi.com")

    def test_an_address_for_unsubscribing_or_questions_does_not(self):
        self.assertIsNone(R.asked_for_requests("cinqdi.com", CINQDI.split(" To Exercise")[0]))
        self.assertIsNone(R.asked_for_requests("cinqdi.com", "Questions about our Privacy Policy may be directed to support@cinqdi.com."))

    def test_only_the_sites_own_domain_and_never_a_sales_or_no_reply_address(self):
        self.assertIsNone(R.asked_for_requests("cinqdi.com", "To exercise your rights, email help@zendesk.com."))
        self.assertIsNone(R.asked_for_requests("cinqdi.com", "To submit a request, write to sales@cinqdi.com."))
        self.assertEqual(R.asked_for_requests("acme.co.uk", "To make a request, email info@acme.co.uk."), "info@acme.co.uk")


if __name__ == "__main__":
    unittest.main()
