"""The address a site's own words say to write to for a privacy request, even a general one (support@, info@, contact@).

The address filters in find_more_emails.py and live_forms.py drop general addresses, which keeps sales and help desks out. But many small sites
name only such an address for requests: cinqdi.com's policy says "In order to exercise your other rights described above, please send an email to
support@cinqdi.com" (missed until 2026-12-03). Here an address counts when the sentence it sits in asks for requests, and it is on the site's own domain.
Standard library only, so the rule is tested in CI (tools/tests/test_request_emails.py).
"""
import re

EM = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
ASKED = re.compile(r"exercise (?:your |these |any |other |such |the )*(?:\w+ )?rights?|submit (?:a |your )?request|make (?:a |such )?request|"
                   r"(?:deletion|access|privacy|consumer|data subject) request|right to (?:delete|opt.?out|know|correct)|opt.?out of (?:the )?(?:sale|sharing)", re.I)
NOT_FOR_REQUESTS = re.compile(r"unsubscribe|marketing e-?mails|commercial e-?mails|newsletter|job|career|press|media inquir", re.I)
NEVER = re.compile(r"no.?reply|press@|careers?@|jobs@|billing@|abuse@|sales@|webmaster@|example\.|sentry|wixpress|cloudflare|\.(png|jpe?g|gif|svg|webp)$", re.I)


def registrable(host):
    labels = host.lower().removeprefix("www.").split(".")
    n = 3 if len(labels) > 2 and labels[-2] in ("co", "com", "org", "net", "gov", "ac") and len(labels[-1]) == 2 else 2
    return ".".join(labels[-n:])


def sentence_before(text, start):
    """The sentence an address sits in, up to the address: back to the last full stop, at most 300 characters."""
    window = text[max(0, start - 300):start]
    cut = max(window.rfind(". "), window.rfind("? "), window.rfind("! "), window.rfind("\n"))
    return window[cut + 1:] if cut >= 0 else window


def asked_for_requests(domain, text):
    """The first address on `domain` that the text asks requests to be sent to, or None."""
    own = registrable(domain)
    for m in EM.finditer(text):
        a = m.group(0).rstrip(".").lower()
        if NEVER.search(a) or registrable(a.split("@")[1]) != own: continue
        said = sentence_before(text, m.start())
        if ASKED.search(said) and not NOT_FOR_REQUESTS.search(said): return a
    return None
