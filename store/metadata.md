# App Store listing (version 1.0)

Fields as entered in App Store Connect. Limits: name 30, subtitle 30, promotional text 170, keywords 100, description 4000.

- **Name:** Exnay: Opt Out Kit
- **Subtitle:** Guided data broker removal
- **Category:** Utilities (secondary: Productivity)
- **Price:** Free. No in-app purchases.
- **Availability:** every country and region except mainland China (174 of 175; China needs filings the app does not have yet). New ones Apple adds are included.
- **Support URL:** https://github.com/dcreey/opt-out-kit/issues
- **Marketing URL:** https://usefulailab.org/projects/exnay (the only website link a person can tap; web addresses in the description are plain text)
- **Privacy policy URL:** https://github.com/dcreey/opt-out-kit/blob/main/PRIVACY.md
- **Copyright:** 2026 Dylan Yurgionas
- **Age rating:** 4+ answered honestly (no objectionable content of its own; it opens broker websites the person chooses, in the app's built-in web view)

## Header and search results

What a person sees before reading anything else: an App Store search result, and the top of the product page. Apple searches only the name, the subtitle and
the keywords (not the description), counts each word once across all three, and handles plurals itself, so the keywords repeat no word of the name or subtitle.

- **Header and Search Results images** (App Store Connect's "Header and Search Results" tab, iOS 27): `header.png`, 3840 x 1646, the sun with the app's screens
  fanned out on either side; `search.png`, 3840 x 2560, the sun, "Get your data back from 830 data brokers" and "Open source. No account." inside
  Apple's art safe area, two screens to the right. Made by `swift tools/store_header.swift <folder of c-*.png> <out>`; uploaded through the Asset Library API
  (`appAssetLibraryImages`, then `appAssetLibraryPlacements` with `PRODUCT_PAGE_HEADER_ASSET` and `APP_STORE_SEARCH_RESULTS_ASSET` on the en-US localization).
  Without them the App Store shows the preview and screenshots in those places.
- **Search result (without that image):** icon, name, subtitle, rating, then the app preview and the first two screenshots (the first three screenshots without a preview). The preview
  plays without sound, so its first seconds must say what the app does.
- **Product page header:** icon, name, subtitle, Get, the rating and age rating, then the screenshots. The promotional text is the first lines of the description,
  shown before "more".
- **Name:** Exnay: Opt Out Kit
- **Subtitle:** Guided data broker removal (was "Free data broker removal": App Review rejected it in December 2026 under guideline 2.3.7, since "free" is a price reference).
- **No price words** ("free", "no cost") in the name, subtitle, keywords, promotional text, screenshots or the header and search images. Apple allows them only in the description.
- **Keywords:** see below (97 of 100); none repeats a word of the name or subtitle.
- **First screenshots:** 1 and 2 of the captioned set below ("Get your data back from 830 data brokers", "It sends the opt-outs for you").

**Promotional text**
Open source and private: no account, no server, no ads. Pick a kind of data broker each day and the app fills in the opt-out for you.

**Keywords**
privacy,people search,delete me,remove,personal info,CCPA,GDPR,identity,address,phone number,spam

**Description**
Hundreds of companies collect and sell your name, address, phone number and more. Exnay helps you take your information back, a little each day.

It keeps a directory of about 830 data brokers, works out the best way to opt out of each one, does as much as it can on your phone, and walks you through the rest.

HOW IT WORKS
• A daily queue. Each day you pick one kind of broker, such as people search, ad tech or recruiting data, and work through a short batch.
• It fills the form for you. Exnay opens the broker's own opt-out page and fills in your details. The app never solves a human check: those, and anything it cannot finish, are left to you. If the page says something is wrong, or nothing happens when you press its button, Exnay tells you what it found and what to try next.
• Email when that is the way. One opt-out email to the day's sites, sent from your own mail app, with your other names and past addresses so a record under any of them is found. When a page shows a privacy address instead of a form, Exnay writes that email too.
• Email links. When a broker sends a link to confirm, share it to Exnay from your mail app and it opens the form for you.
• Automatic protection (optional). Exnay tries every site it can without you, sends again every 3 months to the ones that went through, and re-tests every site every 6. Whatever does not go through comes to you, with the reason.
• Reminders. Some opt-outs do not last. Exnay brings sites back when it is time to repeat.
• California's DROP. One request that reaches every registered California broker.
• Global Privacy Control. Every page the app opens sends the signal.

KNOW YOUR RIGHTS
Each request cites the privacy law that applies to you (CCPA, GDPR, UK GDPR, PIPEDA and more), and each kind of broker has a plain-language briefing, so you learn what the data is used for and what you are entitled to ask for.

PRIVATE BY DESIGN
• No Exnay server, no account, no analytics, no ads.
• Everything you enter is stored encrypted on your phone.
• Your details go only to the broker you are opting out of.
• Always free. No ads, no subscription.
• Open source: github.com/dcreey/opt-out-kit

WHY APPLE SAYS THIS APP TRACKS YOU
Your phone has an advertising ID: a number that apps and ad companies use to recognize it. Some data brokers keep a profile of your phone under that number, and they will delete it only if you give them the number.

Apple lets an app read the advertising ID only after asking you with its "Allow tracking" prompt, whatever the app wants it for. So when a broker's opt-out form asks for the ID, and only then, Exnay shows that prompt. If you agree, the ID goes into that one form, so the broker can find your phone's profile and delete it. If you say no, the form is filled without it and everything else works.

For the same reason, this app's App Privacy details list a Device ID under "Data Used to Track You". Apple counts giving a device ID to a data broker as tracking, even when the point is to make the broker delete what it holds. That is the only "tracking" here: Exnay does not store the ID, never sends it to us (there is no "us" to send it to), and never uses it to follow you across apps or show you ads.

The details, and the code that handles it, are public: github.com/dcreey/opt-out-kit/blob/main/docs/ADVERTISING-ID.md and the privacy policy at github.com/dcreey/opt-out-kit/blob/main/PRIVACY.md

IN YOUR LANGUAGE
English, French, Spanish and German.

FROM THE USEFUL AI LAB
Exnay is a project of the Useful AI Lab (usefulailab.org), which makes open-source tools that put AI to use for as many people as possible. How Exnay was made, and what comes next: usefulailab.org/projects/exnay

Exnay does not give legal advice. Broker pages change often; the app records when each was last checked.

**What's new (1.0)**
First release.

**App Review notes** (also the reply to App Review's request for more information, 2026-12-08; the screen recording is attached to the reply)
1. SCREEN RECORDING: attached, recorded on an iPhone running the latest iOS. It starts at launch and shows the typical flow on a phone already in use: home with the person's progress, the profile in Settings (first use asks for the same details), choosing a kind of broker in the Queue, a broker's opt-out page opened and filled in by the app, the person finishing it, the email opt-out, the Email links tab and Settings. There is no account, login, user-generated content or paid content.

2. PURPOSE AND AUDIENCE: Data brokers collect and sell people's names, addresses, phone numbers and relatives. Each has its own opt-out page or email, and doing them by hand takes hours. Exnay is a free, open-source app for anyone who wants their personal data removed from these companies. It keeps a directory of about 830 brokers, opens each broker's own opt-out page, fills in the person's details, and walks them through what is left (human checks, phone or ID steps), so a few minutes a day replaces hours of forms.

3. HOW TO USE IT: No login or sample files are needed. Open the app, add a profile (any name and a US address work), open the Queue tab, pick a kind of broker and tap a site: the broker's page opens with the details filled in. Pressing the page's own button sends it; the app never solves a human check. Other features: the email opt-out (Queue, "Email"), the Email links tab (paste or share a confirmation link from Mail), the Sites tab (every broker and its status) and Settings (profile, automatic protection, privacy). Automatic protection is off until the person turns it on; once on, it fills and sends opt-out forms itself (a full pass first, a repeat every 3 months and a re-test every 6) and leaves anything with a human check to the person.

4. EXTERNAL SERVICES: None of our own. There is no Exnay server, account, analytics, ads, AI service or payment processor. The app contacts only the data broker websites the person opts out of (in its built-in web view), California's DROP site when the person uses it, and the person's own mail app for email opt-outs. The broker directory and ZIP code places (GeoNames, CC BY 4.0) are bundled in the app. Everything the person enters is stored encrypted on the phone.

5. REGIONAL DIFFERENCES: The app works the same everywhere. The directory comes from US state broker registries, so its main audience is the US. Outside the US it shows first the brokers that collect data in the person's country, and each request cites the privacy law that applies (CCPA, GDPR, UK GDPR, PIPEDA and others). California's DROP is offered to California residents. The app is in English, French, Spanish and German, and is not offered in mainland China.

6. REGULATED INDUSTRY: Not applicable. The app gives no legal advice and acts for no one but the person using it; it fills in the broker's own public opt-out form in the person's own name, as anyone may do in a browser. It includes no protected third-party material.

7. IN-APP PURCHASE: None. The app is free, with no purchases or subscriptions.

ADVERTISING ID: requested (App Tracking Transparency prompt) only when a broker's form asks for it, and passed only to that form, solely to remove the person's phone from that broker's advertising profile. It is never stored, never sent to us (there is no server) and never used to track the person or show ads. Declared as Device ID, app functionality. Details: docs/ADVERTISING-ID.md in the public repository, github.com/dcreey/opt-out-kit

## Screenshots and app preview

Made from the app itself, on a 6.9-inch iPhone simulator, by `tools/store_media.sh <udid> <folder>` (`AppUITests/StoreMediaUITests.swift`, skipped unless the script
gives it a folder). Every screen is a debug build's demo: a made-up profile (Pat Example), the real catalog, sending faked, so no broker is contacted. The script sets
the status bar to 9:41 and full, light mode.

- Screenshots, 1320 x 2868: each of the app's screens on a black page under a gold headline and a white line that say what it does (`tools/store_frames.swift`,
  from the table below), so a person who reads only the screenshots knows what the app does. A search result shows the preview and the first two, so those say
  the most.

**Screenshot captions**

| 1 | `c-first` | Get your data back from 830 data brokers | They sell your address, phone number and relatives to anyone who asks. Exnay asks each one to delete you. |
| 2 | `c-run-report` | It sends the opt-outs for you | The first run fills in and sends every form it can, while you do something else. |
| 3 | `c-batch` | You only do what needs a person | Exnay fills in each form. You tick "I am human" and send: one tap per site. |
| 4 | `c-summary` | See what you have taken back | Every request sent, by kind of broker, and what it stops them doing. |
| 5 | `c-activity` | Protection that keeps going | It sends again every 3 months and re-tests every site every 6. |
| 6 | `c-email-links` | Confirmation emails, handled | Share a broker's link from your mail app. Exnay opens it and fills in the form. |
| 7 | `c-sites` | Every broker in one place | Search any site and see when it was sent and what is left. |
| 8 | `c-home` | Private by design | No account, no server, no ads. Your details stay encrypted on your phone and go only to the broker. |
| 9 | `c-open-source` | Open source, fully auditable | The app, every broker's opt-out and the tests are public at github.com/dcreey/opt-out-kit. MIT licence. |

- App preview, `preview.mp4`: Run now with its counts climbing, the run's report, home, today's batch and the Sites list. 886 x 1920, 30 fps, H.264 High 4.0,
  a silent stereo AAC track (256 kbps, 44.1 kHz), played faster if needed to stay within 15 to 30 seconds.

Uploaded to the en-US localization of the version through `tools/asc_api.py`. French, Spanish and German store pages do not exist yet.
