# App Store listing (version 1.0)

Fields as entered in App Store Connect. Limits: name 30, subtitle 30, promotional text 170, keywords 100, description 4000.

- **Name:** Exnay: Opt Out Kit
- **Subtitle:** Opt out of data brokers
- **Category:** Utilities (secondary: Productivity)
- **Price:** Free. No in-app purchases.
- **Support URL:** https://github.com/dcreey/opt-out-kit/issues
- **Marketing URL:** https://github.com/dcreey/opt-out-kit
- **Privacy policy URL:** https://github.com/dcreey/opt-out-kit/blob/main/PRIVACY.md
- **Copyright:** 2026 Dylan Yurgionas
- **Age rating:** 4+ answered honestly (no objectionable content of its own; it opens broker websites the person chooses, in the app's built-in web view)

**Promotional text**
Free, open source, and private: no account, no server, no ads. Pick a kind of data broker each day and the app fills in the opt-out for you.

**Keywords**
privacy,data broker,opt out,people search,delete my data,CCPA,GDPR,remove my info,personal data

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

Exnay does not give legal advice. Broker pages change often; the app records when each was last checked.

**What's new (1.0)**
First release.

**App Review notes**
Exnay has no account or login. Open the app, add a profile (any name and a US address work), then open the Queue tab, pick a kind of broker and tap a site to see the page filled in. Automatic protection is off until the person turns it on at first use; once on, it fills and sends opt-out forms to broker sites itself (a full pass first, a repeat every 3 months and a full re-test every 6) and leaves anything with a human check to the person. The app contacts only the data-broker websites the person opens. The advertising ID is requested (App Tracking Transparency prompt) only when a broker's form asks for it, and is passed only to that form, solely to remove the person's phone from that broker's advertising profile (an advertising-related use). It is never stored, never sent to us (there is no server) and never used to track the person or show ads. Declared as Device ID, app functionality. Details: docs/ADVERTISING-ID.md in the public repository.

## Screenshots and app preview

Made from the app itself, on a 6.9-inch iPhone simulator, by `tools/store_media.sh <udid> <folder>` (`AppUITests/StoreMediaUITests.swift`, skipped unless the script
gives it a folder). Every screen is a debug build's demo: a made-up profile (Pat Example), the real catalog, sending faked, so no broker is contacted. The script sets
the status bar to 9:41 and full, light mode.

- Screenshots, 1320 x 2868, in this order: 1 the first screen (step 1 automatic, step 2 semi-automatic), 2 home after the automatic run, 3 the automatic opt-out
  page with its counts, 4 today's batch ("Tap to verify": only a person ticks a human check), 5 the Sites list, 6 Email links waiting on an email.
- App preview, `preview.mp4`: Run now with its counts climbing, the run's report, home, today's batch and the Sites list. 886 x 1920, 30 fps, H.264 High 4.0,
  a silent stereo AAC track (256 kbps, 44.1 kHz), played faster if needed to stay within 15 to 30 seconds.

Uploaded to the en-US localization of the version through `tools/asc_api.py`. French, Spanish and German store pages do not exist yet.
