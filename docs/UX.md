# UX by opt-out type

Draft, 2026-10-20. Goal: the most automation per screen. We build one flow per *type* of opt-out, not per broker; a
broker YAML picks the type and supplies the data. Nothing here is built yet.

## Research finding that shapes this: shared opt-outs

All 51 `*courtrecords.us` state sites in the EasyOptOuts list (checked 2026-10-20) link to the same central page,
`courtrecords.us/do-not-sell-share-my-personal-information/`, and the same contact address. That page's form posts to
`members.courtrecords.us/removeMyData/`. SearchQuarry uses the same `/removeMyData/` path on its own domain, so this
looks like one vendor platform behind several brands.

- One submission plausibly covers about 51 sites, with one challenge to solve (the page carries Turnstile and
  reCAPTCHA markers). Not yet confirmed by a real run, and the request is a "do not sell or share" request, so check
  whether it removes the listing or only stops sale.
- The registry already has `covers:`; add `family:` so the app shows "51 sites cleared" for one run.
- A CAPTCHA solve cannot be reused across sites (tokens are single-use and site-bound), so the saving comes from
  one request covering many sites, not from reusing a solve.

## Intake: one-time profile setup

Ask once, store only on the phone. Collect what brokers match on, because a missed alias is a missed listing.

| Field | Why | Notes |
|---|---|---|
| Names | Matching; brokers list "Bob" and "Robert" separately | An unlimited list, each tagged legal, previous legal, maiden, nickname or other |
| Relationship | Links the person to the owner | Dropdown of family relationships (parent, child, sibling, spouse, cousin, other family and so on); no friends; not shown for the owner |
| LinkedIn profile (optional) | Recruiting and workforce sites that ask for it to find a record | A single optional address on the profile editor, below Phones; filled only into a box that says LinkedIn, sent only to that site, never anywhere else |
| Current and previous addresses | Matching; most brokers key on address | City, state and years lived; full street only if the user adds it. A US state is chosen from a menu of the fifty states and DC (two-letter code stored); another country keeps a free-text region |
| Emails | Confirmation links | The household email (owner's profile) plus an "Other email addresses" list on every profile ("Add email"): forms with more than one email box take them in order, the rest go in the message box. Offer alias addresses for brokers that allow one opt-out per email |
| Phones | Some matching, phone-code steps | Optional; shown as (773) 633-1564 while typed (`PhoneFormat.display`), forms still get plain digits |
| Birthdate | Some forms require it | Optional; sent only to brokers whose YAML lists it |

**When edits are saved.** Nothing is written while the profile is being edited, not even on leaving a field. The edits (including the household email) stay in the
editor and are written once, in one save, when the person taps Done or Continue, closes the editor, or leaves or closes the app (home, the app switcher; the scene is no longer active) (`AppModel.saveProfile`). The write is wrapped in a background task so iOS lets it finish as the app closes. Leaving the app ends typing first, so the box hands over its last keystroke, and then saves (a name typed right before leaving was saved without its last letter on a slow simulator; `ProfileEditorUITests.testProfileSurvivesRelaunch`).

Relatives are not a field: add a relative as another person (with a relationship) and they get their own profile and
queue.

Rules: every field optional except a name; each broker receives only the fields its YAML lists; a "What this site
will receive" screen shows them before anything is sent.

## Family: many people, one app

**Switched off for now** (`Features.otherProfiles = false`): the person menu and "Add person…" are hidden, so the app has one profile, the owner's. What follows is how it works when they are switched back on; the code and its tests (`-uitest-seed-family`) are kept.

The app runs opt-outs for a family, not only for the owner (family only for now; no friends). Each person has their own profile (above) and their own
progress, queue position, re-check dates and rewards. A person menu on the main screen switches between them.

- **Adding someone:** name first; the rest can be filled in with them later. The app says plainly: family members only, someone who asked you to or a child you are the parent or guardian of.
- **Minors and public figures:** each profile has an "Under 18" and a "Public figure" switch (both off by default; a birthdate under 18 also counts). Several sites' terms forbid searching for minors, public officials and celebrities, so the app never scans, re-checks or accepts terms for these profiles. Opt-out requests still work.
- **Their emails, not yours:** confirmation links and "one opt-out per email" brokers need the person's own address
  (or an alias). The profile warns when two people share one.
- **Run order:** "Next best step" works down one person's queue; a "Run for everyone" view lists the next step per
  person, so a family can sit down and clear one broker for all of them at once.
- **Family requests:** a broker that covers many sites is run once per person. Brokers that need the person
  themselves (phone codes, ID checks) are marked "needs them present".
- **Their data is theirs:** removing a person deletes their profile and progress together. Export and import (later)
  can move one person at a time, so they can take their own data with them.
- **Minors and others who cannot consent:** parent or guardian only; each broker's terms for requests made on
  someone's behalf need a legal read before release (already a risk in the design).

Built so far: the data model, a **Profile** button (edit the selected person), an **account switcher** (choose a
person or add one) and the profile editor, with encrypted on-device storage.

## Lost phone means lost data

Accepted trade-off: there is no server, so nothing can be recovered from us. The data lives in one encrypted SQLite database (docs/STORAGE.md), and
its key is in the iOS Keychain. The key is not "this device only", so a normal encrypted iPhone backup carries both and
the profiles come back when the phone is restored. The editor says so: "If you lose your phone without a backup, this
data is gone. Back up your phone as usual and it comes with it."

Not yet verified on a real backup and restore. An explicit passphrase-protected export is a possible later addition.

**Profile editor, after the tester feedback (2026-11-09).** What is typed is also kept as a sealed **draft** (`ProfileDraftStore`, one row of the database) a second after typing stops, and comes
back when the editor reopens after a crash or a close; saving the profile removes it (nothing else is rewritten while typing, so there is no lag). The **first-run setup is remembered**: until the profile is
complete (or its setup screen is finished once) the profile screen reopens at every launch, after the walkthrough (`resumeSetupIfNeeded`; "Not now" skips it for that session only). Every other name,
previous address, phone and email has a visible red minus button, and one that was added and left empty is dropped when the profile is saved. A previous address asks only for city, state and ZIP code
(no street, no from/to years: the fields stay in the data, the screen no longer asks). The current address still needs a street, because most forms ask for it. The country list is built once per language.

**ZIP code fills the place.** Typing a five-digit US ZIP code in an address fills the city and state when they are empty, or are still what the previous ZIP filled in; it never overwrites what the person typed
(`ZipLookup`, a bundled table of 40,977 ZIP codes from GeoNames, CC BY 4.0, credited in Settings; nothing typed leaves the phone, so there is no street autocomplete, which would send it to Apple).

**The guided walkthrough's pages** each start with one bold line, the thing to take away ("A site is not finished until you tap the link in its email."), and the lines under it explain it: the … menu lists every
item in plain words (including Open in my browser and There is another email step), "human check" is explained as the "I am not a robot" box or puzzle, and the emails page says where to look, how to bring the
link into Exnay, and that some sites send more than one.

**Nothing is reported anywhere.** The app has no server and sends no reports, so no wording says or suggests otherwise. "Not working" in the … menu only marks the site on this phone and sets it aside to try again later
(the word is "marked", never "reported"; the walkthrough says "Nothing is sent anywhere"); "Look a site up yourself and mark what you see" is likewise kept on the phone.

**Roll the guide up.** A ^ beside the … button (Solve and send, the guided steps, Email links) folds the black guide to one row: the site's name (with its place in the list, such as 1/2) takes the place of
"Site 1 of 2" in the top bar, beside the buttons, and nothing else of the guide shows, so the site's page has the room; the progress bar, instruction, notes, "Send an email instead" and Auto-send come back when it is
unrolled. In Solve and send, rolled up, an envelope button before Mark as done does "Send an email instead" (it is in the … menu too), shown only for a site that has an address to write to. When the person presses the page's own button and nothing comes of it within 10 seconds, the guide says what the page's error message is (read from anywhere on the page) or that nothing happened, and opens if it was rolled up. The … menu also has **Email an address I found**, for every site: the person types an address the page shows (one we missed, or a better one) and gets the same prepared message, to that address alone; after they send it the site is done, as with any email. The guide's second buttons (Mark as done, the envelope, Back, Copy, Mark completed) are gold-outlined capsules (`GuideSecondaryStyle`) beside the solid gold primary one, and never cut short: the site's name shrinks first. The first time it is shown the ^ pulses with a small "Roll the guide up" bubble (once, then never again; `guide.collapseHintSeen`). A grabber bar at the bottom edge of the black guide does the same by swipe: up rolls it up, down opens it (the page behind is never touched by the swipe). One choice for every guide, kept between sites and after the app is closed. The "How a … works" sheets scroll, with "Got it" pinned below the text, so a long guide never hides the button. **My data** ends with **Applicable law**: the exact sentence
the app types into a box that asks which law gives the person this right (`FormFiller.legalBasis`), to paste where it could not reach. On forewarn.com that box is hidden until the person ticks the basis for
the request themselves (their claim, never ticked for them); it is then filled, and the box about a threat of harm never is (`testForewarnsLawBox...`).

The last tab is **Settings** (it was called About): the mail app, advertising ID, automatic protection, "Send forms for me by default", accepting site terms (with its Turn off), the walkthrough replays and the information about the app all live there.

## Two walkthroughs

- **First install** (`OnboardingView`): the promise, the email, the place and its rules, terms, the advertising ID (one button to share it with the app, which iOS
  asks once; afterwards only iOS Settings can change it), automatic protection, and a last page pointing to Settings. Its final button is plain "Start": the
  automatic-protection choice was made on the page before. There is no Skip: every page must be scrolled to its bottom before Next works (a short page counts at once), the next page does not exist to swipe to until the current one is read (a forward swipe just stops; going back is always allowed), and a hint says "Scroll to the bottom to continue." Start, on the last page, takes the person to the email or the place's rules if either is still missing.
- **New terms after an update** (`TermsApprovalView(afterUpdate: true)`): when an update ships a new reviewed terms list and the person answered an earlier one,
  the first opening after the update asks "New terms to accept" with Accept and Deny pinned under the summary; it cannot be swiped away. docs/TERMS.md, "The decision rule".
- **Held pages and guided sites** (`GuidedIntro`; every page-only directory site and every hand-written walkthrough is semi-automatic now; there is no "Guided" method): shown once before the first Solve and send or manual site, so nothing runs behind it. It shows an example page, the "..."
  options, what a site needs, why the wording is scary, and the emails that follow. Skip leaves it; neither walkthrough blocks the other.
- The first walkthrough's **Start** button is never disabled. When the email or the reading of the place's rules is still missing, Start takes the person to that page; a replayed walkthrough counts the saved email and an already chosen place as done from the first page.
- **The prompt is only raised on screen.** Apple's tracking prompt shows only while the app is in the foreground; asked from a background run, iOS answers "denied" without showing it and never offers the switch again. `AdvertisingID.current()` therefore asks only when the app is active and otherwise returns nil, leaving the choice open for the next time the app is on screen (a form that asks for the ID, the walkthrough page, or About).
- **Advertising ID refused:** iOS asks once. After a refusal the walkthrough page and Settings show the same text and an Open Settings button: Settings, Privacy & Security, Tracking, switch Exnay on (first switch on Allow Apps to Request to Track if Exnay is not listed), or Allow Tracking in the app's own Settings page when it is shown. Without it, forms that ask for the ID go without it.
- Both are replayed from Settings ("Replay the walkthrough", "Replay the guided sites walkthrough"), which also holds the advertising ID button.

## Privacy promise (shown at first launch, and in Settings)

> **Your information never leaves this phone, except to the sites you opt out of.**
> There is no Exnay server, no account, no analytics and no ads. What you enter is stored encrypted on
> this device. The app only talks to the data-broker websites themselves, to remove you from them.

Settings ends with **Open source and auditable**: every line of the app is public, the link github.com/dcreey/opt-out-kit, what the repository
holds (the app, a file for every broker with how its opt-out works, the scripts that fill in each form, the tests that check them; MIT licence), the GeoNames credit (CC BY 4.0), and a link to Yael Grauer's manual opt-out guide (BADBOOL, CC BY-NC-SA 4.0). Its
"How it works" says the app fills each broker's own page, sends only where the person lets it and never ticks a human check. The listing and the app say
"no ads", not "no tracking": Apple labels the advertising ID given to a broker as tracking ([ADVERTISING-ID.md](ADVERTISING-ID.md)).

Make it true in the build, not only in the copy: no analytics SDKs, no network calls except broker pages and the
optional registry fetch (off by default), a CI check that fails if a networking library or tracker is added, and a
reproducible-build note in the repo.

## Alignment

A rule for every page (decided 2026-11-24): **text lines up.** On a page, the words of every row start at the same place, whether the row has a symbol or
not; lines under a row's title start where the title's words start, never under its symbol; and text that shares a row is aligned on one line (numbers in a
row of counts on one line, their labels starting on one line, however many lines a label takes). In code: a row with a symbol and lines under its title is
`IconRow` (a Label whose title is a column, so it lines up with the list's other Labels), never a Label followed by Text in a VStack; a count is `CountTile`
(each label keeps room for two lines). A page's own title in a tab is the large title at the left, as Queue, Sites, Email links and Settings have it.

## The Sites tab

Short by default, with the whole list one tap away:

1. **A search field** at the top. It is a button that looks like one: tapping it opens the search screen with its field already focused (the filter button at the top right opens the same screen without the keyboard).
2. **Three groups**, ten sites each: **Done** (newest send first), **Skipped** (newest skip first, with "Skipped until" its return date or "Skipped for good") and **Up next** (in the order the home page takes them). A site is done while its send still holds (`DirectoryEntry.isCurrent`, as on the site page); once due again it is back in Up next marked "Due again". A site set aside is Skipped even if it was sent before (`SiteStatus.of`). A group with more than ten has **See all N**, which opens the search screen with that status already chosen.
3. Then the sites that unlock later and the ones that no longer respond, and, when the person's safety settings turn searching off, why (`search-blocked`).
   The points card ("Exposed", a level and points) and "Scan for … listings" were taken off on 2026-11-24, and quick checks (look a site up yourself and mark
   what you saw) on 2026-11-25: they did not work well. A scan for listings belongs with the automatic run, as future work; the scan itself is still what the
   scheduled check runs, and looks saved earlier are kept.

**The search screen** lists every site, in sections by status, and searches the web address, the company's name and the name of the walkthrough or official service that handles it ("peopleconnect" finds TruthFinder and the other PeopleConnect sites), and also what the company is, what it holds and who it sells to, in any of the app's languages, and its description ("phone numbers" or "numéros de téléphone", "court records"), through the catalog's full-text index (`Catalog.search`; docs/DIRECTORY.md). Every word typed must match, each as the start of a word ("spok" finds Spokeo), accents ignored. With text typed, sites whose name or address contains it come first in each section, then the others best match first. The field says "Search by name, web address or what they do". Under the field the filter chips, all in view at once (they wrap onto a second line rather than scroll sideways, `ChipFlow`), filter it: **Status** (Up next, Skipped, Done), **Region** (In your area or Not in your area, the same answer as the site page's region row), **Type** of company, what it **Tracks**, who it **Sells to**, and **Method** (Automatic, Semi-automatic, Email). A chosen chip turns blue and shows its value; an x before the chips clears them all (the search text stays). The footer says how many of all the sites are showing. The rules are `SiteFilter` in Core; the screen's choices are kept by the Sites tab, so they survive the screen being redrawn.

## The site page

Built to be read without tapping and, for most sites, without scrolling:

1. **Title header**: the site's name, and one line under it: its status (Done with its date, Not listed with its date, Not done yet, Due again, Skipped until a date). Top right: a link button that copies the opt-out page's address, and a circle that marks the site done by hand; it turns into a green check, and tapping that undoes a hand mark (a send the app made cannot be undone).
2. **The action on its own**: one button, "Opt out", or "Opt out again" when the opt-out is current, with no subtitle. Under it, the email link when the site takes one and a small note: "Did it yourself? Tap the circle at the top right to mark it done."
3. **Who they are**, shown in full (no category or priority line): one sentence about the company beside its kind's icon (one icon per kind, `BrokerCategory.symbol`), then on its own row between dividers whether the broker reaches this person and where it operates (`Regions.summary`): a tracking icon, red and broadcasting when it reaches them and grey and struck through when not, then in bold "In your state (CA)" when it is on the registry of a state they live or lived in, "In your area" when its region tags cover their country (or it works worldwide), else "Not in your area", followed by where it works and how we know ("In your area: Worldwide. How we know: registered as a data broker in California; on the UK ICO register…"). Then what it tracks (eye icon) and who it sells to (dollar icon), each on its own row with its icon in the same column. "More about them" folds the rest of the summary, the policy quote, what this kind of company does and the policy link.
4. **How long an opt-out lasts**: one line (lasts, or repeat every N months and why), and once done the done date and the repeat date on one line.
5. **More details**: everything else.

## Flow types

| Type | When | What the app automates | What the user does | Brokers it covers (from the probe) |
|---|---|---|---|---|
| **1. Family request** | One request covers many sites | Fills and tracks one request, then marks every site in `covers` done | One CAPTCHA, one email click | courtrecords.us family (51), PeopleConnect (4), BeenVerified family |
| **2. Form + challenge** | Short form, CAPTCHA or Cloudflare check | Step card with copy chips for each field; timed clipboard clear | Solves the challenge, submits, taps Done | FastPeopleSearch, SearchQuarry, SmartBackgroundChecks, Social Catfish, most "CAPTCHA widget" sites |
| **3. Find my listing** | Must locate a profile first | Opens the search, then asks "is this you?"; sends nothing until confirmed | Picks their listing, pastes its URL | Spokeo, Nuwber-style sites |
| **4. Email or letter** | No form; email or mail only | Drafts the message from the profile; opens the share sheet | Sends it | Covered-person and expungement requests, small brokers |
| **5. Hard steps** | Phone code, ID upload, account | Coaching card: what will happen, what to redact | Does the step | MyLife, WhitePages, PimEyes-style sites |
| **Blocked** | Cloudflare returns 403 to scripts | Nothing scripted; opens in real Safari View Controller | Passes the check like any visit | About 14% of probed sites, including BeenVerified, Intelius, WhitePages |

**After a guide is finished** (Finish on the last step) and the site page is back on screen, the app asks "Open <site> next?" with Open the next site / Not now. The site is the first one still in Up next that has a page of its own and has not been walked through from this site page already. Cancelling, Not working and Not now ask nothing and go back to the site page.

Every guide's … menu (Solve and send, the guided steps, Email links) has **Open in my browser**: the page goes to the phone's default browser, and "Did you complete it?" is already waiting when the person returns, as with another mail app. Yes finishes the site the way that flow finishes one (Mark as done, the guided Finish, Mark completed); No changes nothing. The page's items (Copy link, Open in my browser, Refresh the page, Fill the form again) are always in the menu and never greyed out, so the menu does not change while it is open (tapped before there is a page they do nothing): when they appeared as the page loaded, the rest moved down under the finger, and greyed out while a page reloaded, the open menu was redrawn under a tap.

**A new person: automatic first, then semi-automatic.** In California there is a step before both: **Step 1: DROP**, the one request that reaches every registered broker; the automatic pass becomes step 2 ("Starts when step 1 is done", no Start button) and semi-automatic step 3. Outside California, with automatic protection on, the Queue tab opens on "Getting started": **Step 1: automatic opt-out** (its progress while it works, or "Start" when it is not running; it carries on where it stopped whenever the app is open) and **Step 2: semi-automatic**, greyed, which "opens when step 1 finishes". Until the first pass has finished (`AutoSettings.firstPassPending`: on, and no run finished yet; `AppModel.waitingForFirstPass` also needs a complete profile) the daily kind choice and today's semi-automated batch are not offered, because only the pass shows which sites need a person. It applies to the very first pass only: later runs and a re-test by hand never hide the queue. When it finishes, the run report says how many went through and how many moved to semi-automatic, with "Start the semi-automated sites" (opens the Queue) above "Later". A person who said no to automatic protection gets the queue at once, as before.

**The Queue tab's automatic opt-out card** (`home-auto-status`, decided 2026-11-24, worded 2026-11-25) says only how many sites the run has looked at,
"Scanned 598 sites" (`home-auto-counts`; not those still to do), and "Next run Jan 26, 2027", from the automatic page's last count (`AppModel.activityCounts`,
worked out away from the main thread when the app comes to the front, when a run ends, when the page opens, and a second after a site is done in Solve and
send). What was done is not on the card: it said "358 done", then "Opted out of 344 · Not found on 14", which read as the run's own work when the person had
done most in Solve and send; the automatic page has the groups. The title is green "Automatic opt-out: complete", with a check, once the run has nothing left to
try (sites moved to semi-automatic are the person's, in the queue; build 64 waited for those too, so the check never showed), and also once a run ended on its
own with sites still to do, with a line under the count, "1 more site can run automatically" or "48 more sites can run automatically" (`home-auto-more`,
`AppModel.autoCardComplete` and `moreToRunLine`; decided 2026-11-26: a site a stuck run never reached kept the card plain until the next run, two months on).
It is "Automatic opt-out", with the bolt, while a run works, waits to carry on, is paused, or was stopped by the person. Below the day's work the streak row shows the streak and "427 sites done", the Sites tab's own "Done" count (`AppModel.doneSiteCount`, the
same `SiteStatus.of`: a send that still holds, a recent look that found no listing, or a shared task such as an official service), so the two screens always
agree; tapping it opens the Sites tab (`home-sites-done`). It said "405 requests sent so far" (forms ever sent, over every site), then "418 sites done in all" (sends ever, not only those still holding), and
neither matched the Sites tab. Earlier the card said "All 34 sites went through this period", counting
only the plan's automatic sites. While a run works it is "Opting you out in the background" with its progress.

**What automatic protection does (first run and Settings).** `AutoExplainer` says it in plain words, with the number of sites a pass tries: first it tries every site where the form is known and can be filled and sent without a person; every 3 months it sends again to the sites that went through; every 6 months it re-tests all of them from the start; on any pass a site that does not go through is never marked done and moves to the semi-automated queue with the reason. It never solves a CAPTCHA or accepts terms, and some sites email a link whose click is the person's. **The automatic opt-out page (`AutoActivityView`).** Built to be read without scrolling, like the site page. The top card is laid out in "The automatic opt-out page" below: one dates line, the two rows of counts, the slim lines for what Run now tries again and what is still to do, the run's progress while it
works, and two buttons side by side, "Run now" and "Re-test all" (while a run works, "Re-test all" becomes **Stop**, which starts no more sites, lets the site
in progress finish and keeps what was done; nothing then runs by itself until Run now). The counts show "–" for the moment it takes to work them out. **Run now** tries only what is left this period: the next pass's sites with no request sent in the current period (`AutoOptOut.notSent`), so sites due again and sites not reached are tried and a site already sent this period is not sent twice. After a full pass the next pass is a repeat, which also takes back the sites given up before anything was sent and, once, those sent and not confirmed in time (`AutoOptOut.inRepeatPass`). **Re-test all** tries every site again. Below come one folding section per group (`RunPeriods.activity` sorts them by this period's attempts; `AppModel.activityRows` picks the sites: the "done for you" ones, the sites the next pass would try, and any site the run tried this period that did not go through). All are folded at first; tapping a header or a count opens or folds it. Opened, the "Needs you, we'll help" group says those sites are in the semi-automated queue (we fill each form, the person clears the check and sends), with a link to it (`activity-open-semi`). Every group says what its sites are and what, if anything, to do about them (`AutoActivityView.explanation`, `activity-explain-<group>`; Sent: the run sent them, the next period sends again; Still to do: Run now tries them, except a site waiting for the next full re-test), only while it is open and above its sites, not under them (decided 2026-11-28: under a long list it was not seen). Each row is the site and one line: the date it was sent, why it stopped, or why it was not tried, worked out when the page opens (covered by a platform request such as DROP, sent recently, a detail missing, set aside by the person, "Waits for the next full re-test" in a repeat period, or not reached yet). The groups always cover every site a full pass covers, whatever the next run is. The run report says how many went through of the ones it tried and, under that, how many were not tried and the commonest reasons; with nothing tried its title is "No site needed sending this time". A search field ("Find a site") filters every group and opens them all while it has text. The screenshots of the last run and the earlier periods are folded into one section at the bottom. Tapping a site opens its site page, which shows, under the reason, **What the page said** (`site-page-said`): for a form the automatic try sent, the text that appeared after sending (the site's confirmation or its error, or the text on screen when nothing new appeared), kept with the attempt (`OptOutAttempt.pageSaid`, at most 400 characters, on the device only), and the screenshot of the page. "Re-test all" (`auto-retest-all`): after a confirmation it starts a full pass over every site that can be tried, whatever the schedule says (`AutoSettings.startFullRetest`); a full pass already under way just carries on, and the next scheduled full re-test is counted from when this one finishes.

**Is it completely done?** A site that looks sent may still email a link, sometimes several. So in every flow with a person on screen (Solve and send, the guided steps, Email links) a confirmation is believed on its own only when the page says the whole request is finished and mentions no email. Otherwise the person is asked: *Yes, completely done*; *An email is still to come*; *I am not sure* (kept on the waiting list); and *Not yet*, which leaves them on the page: nothing is recorded and nothing moves on (in Solve and send the guide waits for Next site, Skip or Mark as done and then asks again; in the guided steps it stops pressing anything and notices a confirmation later). The … menu of each of those flows also has **There is another email step**, and the Email links waiting list's Done button asks whether that was the last step or another is coming; steps finished so far are shown. The background run has nobody to ask, so it keeps the older rule: an email step only when the page says so.

Type 1 is the best ratio: it removes the most sites for the least effort, so it goes first in the queue and gets the
biggest reward ("51 sites cleared").

## Open questions

1. Does the courtrecords.us request remove records or only opt out of sale? Needs one real run.
2. Which of the 51 sites need a separate request anyway (the sites showing their own CAPTCHA at the search step)?
3. Can WKWebView ever fill forms on challenge-protected sites, or is Safari View Controller plus copy chips the ceiling?
   Decided by the simulator probe (milestone 2).


## A link shared in while a sheet is open

On the first open of a day the app can show the last run's report as a sheet (and the first launch shows its walkthrough, the profile gate and What's new the same way). A link shared to Exnay from a mail app at that moment is held, not dropped: the Email links tab opens it as soon as the sheet is closed (`AppModel.coveredByASheet`, `LinkFillerView.takeIncomingLink`). Before, the link was taken while the sheet covered the tab, so its page and questions could not show and the person had to close the sheet and share again.

## Which site is this link for?

Many sites send people to the same address: privacy-portal providers (OneTrust alone serves about 90 sites in the list), groups of sister sites. A link from an email therefore cannot always say which request it belongs to, so the app no longer guesses (`LinkCheck.check`, `OptOutKitCore`):

- **One site uses the address:** it is that site, as before.
- **A provider's tenant address** (`blackbaud-privacy.my.onetrust.com`: a name of its own before the provider) is that one site.
- **Anything else on a shared address** (`privacyportal.onetrust.com`, even if one site's page is recorded there) and **an address nobody uses** opens the **Which site is this for?** screen before the page loads: the sites that use the address (those waiting on an email first, the site recorded at that address next), the other sites waiting on an email, and a search box over every site in the list (names and web addresses, prefix matches first). "It is none of these: open the link anyway" loads the page with nothing filled in or marked.
- **A chosen site** gets the same fill-and-send as a matched link when the link's address is one that site is known by (its domain, an opt-out page's host, a subdomain). For a site picked by hand at an address it is not known by, the page is only loaded and the guide says so in orange ("You chose X, but this link's address is not one we know for that site"); nothing is filled or sent for the person.
- **A page already open with no site matched:** the guide line reads "We could not tell which site this link is for. Tap to choose it", and **Mark completed** opens the same screen, then finishes the site chosen.

**A site already marked finished:** the link no longer just says so. The app asks "*Site* is already marked finished. Does this link ask for more: a confirmation, another form or another step?" with **Yes, it needs more: open it** (the site goes back on the waiting list until that step is done, and the page opens as usual), **It is a different site** (the screen above) and **No, it is finished** (nothing opens).

## The automatic opt-out page

It shows **the current run only**, with every site in one of five groups (`AppModel.activityPage`, decided 2026-11-24: a second run in a period showed the
first run's sends among 323 "Not tried", with 1 sent): **Needs you, we'll help** (this run's failures, an earlier run's human check, code or field no profile
fills, and a missing profile detail: all in the semi-automated queue), **Sent** (by the automatic run only, a send the site did not confirm included), **No action needed** (not
listed, only holds data on other people, covered by a platform request, set aside), **Handled previously** (sent by the person themselves this period, in Solve
and send or marked done: "You sent it yourself on <date>"; or emailed; or sent just before the period: "Sent <date>, in an earlier run"). Decided 2026-11-28:
Sent counted the person's own sends as the run's (417 sent this period, most of them by hand). Each attempt says who made it (`OptOutAttempt.source`: the run,
the person, or an email follow-up step, which keeps the send's maker); one kept before build 68 is the run's only if it kept what the page said after sending,
which only the run keeps (`OptOutAttempt.wasSentByRun`), so the run is never credited with the person's work and **Still to do** (what Run now would try, and a site waiting for the next full re-test). The counts at the top are two short rows
(decided 2026-11-26), **This run** and **This period so far**, each with **Needs you, we'll help** (the group's heading too; it was "Moved to semi-automatic", and
"Semi-automatic" did not say the sites are the person's to do, with the app's guided flow), **Sent** and **No action needed**: a number and a one-line label
(`CountTile`). The second row is the same groups over every run of the current period, each site once and in one count only (`AppModel.periodPage`, the page's
own rules without the run's start, worked out with the page away from the main thread): a site sent in any run this period is Sent, even if a later run was
stopped by a check, so the three add up to the sites. Decided 2026-11-27: it counted every run there had been, but every site is sent again each period, so a
send from an earlier period does not count. The top row, This run, is only the sites tried since the run was last started or carried on
(`AutoSettings.thisRunStarted`, set by Run now, Re-test all, Carry on and the schedule; `activityPage`'s `runCounts`), by their latest result since then, so
it is all zeros when Run now is pressed, and each of its counts is part of the same count below it (decided 2026-11-28: a carried-on pass kept its earlier
counts, and old human checks and only-for-others sites were counted as the run's, so the top row said 183 needing you over the period's 168). A site the run
tries that was already sent this period (only Re-test all does that) is left out of the run's counts if the try fails: its earlier request stands, so it stays
Sent. The lists below and their headers are the period's, and the This period so far counts open them; the This run counts do not. The fourth count, "Handled previously", went; its group is still in the
list below, opened by its header. Under the counts, while Run now would try any site that needs you again, a slim line says how many and why (`activity-retry`,
`AppModel.retryLine`, decided 2026-11-27): "Run now tries 4 of these again, since a run may get through: the page did not load (2), the form did not finish (1),
a full pass tries checks again, as they change (1)". A page that did not load (gone, refused, timed out, no connection) and a form that did not finish may go
through next time, so any run tries them; a site stopped by a human check, a code or a field only the person can fill is tried again only when the next run
is a full pass (`AutoOptOut.lastAttemptNeedsPerson`, `AppModel.RetryCounts`). "Still to do" is a slim line under that ("489 still to do ›") while any is left. The dates line, the counts, those lines, a run's progress and the two buttons are one
block with no lines across it. Each count's label is one line, shrunk to fit rather than wrapped (`CountTile`, shared with "Every site, all runs"), so the numbers and the labels line up
across a row ("Sent" sat lower than the rest until 2026-11-24). Each opens its list; a group's explanation shows only while it is open. The groups are what the run under way, or
the last one, did since it started. Above the counts, one line gives the dates: "Last run Nov 24, 2026 · Next run Jan 26, 2027" (or the half that is
known). The lines that were under the counts (when this run started, the period, "Last run ...: sent 0 of 4", what the next run does, "It carried on after a
pause", "Stopped. Nothing runs by itself ...", "Run now tries the N sites ...") were taken out on 2026-11-24: the counts say it, and a stopped run asks
"Carry on with the opt-out run?" when the person comes back. While a run works, its progress bar and "Working in the background: N of the M sites this run tries" (a run tries only what is left, so M is not the page's total) show under
the counts. A new run (Run now after a run has finished, Re-test all, the scheduled run) starts them afresh; a run that was stopped or cut
off and is carried on is the same run. Before the first run of build 54, which records when a run starts, the page shows the period instead. At the bottom,
**Every site, all runs** opens every run combined: the same sites as the automatic page, so the two totals agree (`AppModel.automaticRunSiteIDs`: every site the
run takes on and every site any attempt has reached; decided 2026-11-24, when they showed 595 and 503), in the automatic page's words, colours and symbols (decided 2026-11-24; it said "Never went through", "Not listed" and "Never tried"):
**Needs you, we'll help** (tried, never sent: "Tried 3 times, never sent: ..."), **Sent** (at least once: "Sent once, on ..." or "Sent 4 times, last on ..."),
**No action needed** (not listed, only holds data on other people, set aside) and **Still to do** ("No run has tried it yet"). "Handled previously" is the
current run's word only. A site opens its page, with its latest screenshot. (It replaced "Screenshots of the last run";
the run report still has "Review every site and its screenshot".)

**Export this run, screenshots and all** (below it) gives the run to the system share sheet as one zip, `exnay-run.zip`: `run.json` lists every site of the page in its
order (semi-automatic, sent, no action needed, handled previously, still to do: `needsYou`, `sent`, `noAction`, `earlier`, `notTried`; `counts` per group, and
`countsThisPeriod`, the page's "This period so far" row, and `countsThisRun` from `thisRunStarted`, its "This run" row) with its group and the line the page shows, its opt-out page, its last ten attempts (outcome, detail, what
the page said), its latest search and the name of its screenshot; `README.txt` says the same in words; each site that kept a screenshot adds `NNN-domain.jpg`. It is
built only when the person picks where it goes, in memory (no file is written on the phone), and the footer says it holds their details as the sites showed them and
goes only where they share it. Made so a run can be handed to whoever is helping and stepped through site by site (`RunExport`, `StoredZip`). `run.json` also
carries the run log from the run's start (when it started, paused and why, left the screen and came back, and each site's result with whether the app was on
screen; docs/AUTOMATION.md, "The run log") and each screenshot's date: an attempt given up before sending keeps no picture, so a site can show an older one.

**Carry on with the opt-out run?** A run that stopped before finishing (iOS took back its background time, the app left the screen, or the app was closed) is
never carried on by itself. When the app next comes to the front, an alert asks "Carry on with the opt-out run?" and says why it stopped ("It stopped when iOS
took back its time to run in the background.", "... when you left the app.", "... when the app was closed."), then "Carry on with the sites it has not done yet?
Keep the app open while it runs, so iOS does not stop it again." **Carry on** (`resume-run`) runs it; **Not now** (`resume-not-now`) leaves it as if Stop had
been pressed: it is not asked again (decided 2026-11-24; it asked each time the app came back), and Run now on the automatic opt-out page carries it on. The notification that says a run paused still says to open Exnay to carry on.

**A VPN is on.** Opening the app with a VPN connected (first launch, or back from the background; not a glance at Control Center) shows an alert, "A VPN is
on": some brokers refuse visits through a VPN, and a VPN's ad or tracker blocking can stop opt-out pages from opening (many are on privacy portals such as
OneTrust), so if a site will not load, pause the VPN or its blocking and try again. **Got it** (`vpn-ok`) closes it until the app is next opened; **Don't warn
me again** (`vpn-never`) turns it off for good. It waits for the walkthrough, what's new, the terms question and "Carry on with the opt-out run?". Why: on
2026-12-08 a VPN's DNS blocking (Proton VPN's NetShield answers "no such domain" for `privacyportal.onetrust.com`) stopped Clearview's form from loading, and
the app only offered the email. The VPN is noticed on the phone (`VPNCheck`: a VPN interface, `utun`, `ipsec`, `ppp`, `tap`, `tun`, among the networks in use);
nothing is sent anywhere. It cannot see a DNS filter that is not a VPN (a DNS profile, a filtering router).

**A site only for some people.** A site whose `only_for` says it holds data only on one group (agile-ed.com: people who work in US schools) shows "Not for
you, unless you are in its group" in its header and a card at the top of its page: "Only holds data on ...", what that means, and the site's own words. On the
automatic opt-out page its line is "Only holds data on ...: nothing to do unless that is you". It counts as done.

**An oath gets plain words.** When Solve and send waits for the person to tick a confirmation sworn as an oath ("under penalty of perjury"), its instruction adds:
"The legal wording only means your details must be true. They are your own details, so ticking it puts you at no risk."

**A site blocked by a human check says so.** Its line on the automatic opt-out page and on its own page starts "Blocked by a human check" and names the check:
"Blocked by a human check (a reCAPTCHA checkbox): only you can clear it" (a reCAPTCHA, an hCaptcha, a Cloudflare check, a picture code, or a check the page asked
for after sending). It said "Stopped: a reCAPTCHA checkbox" in the sites that need the person and "Waits for the next full re-test" in the ones a run leaves to
them. In that second group, a site whose form asks for something no profile holds says "Needs you:" and what. A site sent without a confirmation is not in
either: it counts as sent (decided 2026-11-24) and says "Sent <date>; the site did not show a confirmation" in the Sent group.

## Reviewing what a site said and showed

A site's page (from the run report's review of every site, from "Every site, all runs" on the automatic opt-out page, or the Sites tab) shows, when its form was sent, "What the page said" and the screenshot taken then; a tap on the screenshot opens it full size on a page of its own (a row of the page's list with a button that presented a full-screen cover never opened it, and the screenshot itself never appeared on the site's page, because its loader sat on a view that was empty until the picture arrived: it now shows a spinner meanwhile). Covered end to end by `FixtureJourneyUITests` (docs/TESTING.md).

## The keyboard

One control for the keyboard, everywhere: a keyboard-down symbol above it (never the word "Done"), over every screen and over a site's page in the guide. A web page's own bar of
previous / next / done controls is hidden. Tests: `testEveryKeyboardHasOnlyTheKeyboardDownButtonThatPutsItAway`, and the check in every UI test (docs/TESTING.md, "The keyboard in every UI test").
