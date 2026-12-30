# Exnay: Opt Out Kit

An iPhone app that gets your personal data out of data brokers. It knows about 830 of them, does as much of each opt-out as it can, and walks you through the rest.

Part of [Useful AI Lab](https://usefulailab.org/projects/exnay).

Free, open source, no account, no server, no analytics, no ads. What you enter stays encrypted on your phone and goes only to the broker you opt out of.

## What it does

- **A daily queue:** pick one kind of broker each day and work through a short batch.
- **Fills the forms:** sends what it can by itself; you clear human checks and press the last button.
- **Email:** one opt-out email to the day's sites, from your own mail app.
- **Automatic protection (optional):** sends again every 3 months, re-tests every 6.
- **California's DROP** and **Global Privacy Control.**
- English, French, Spanish and German.

It never solves a human check, never gives legal advice, and never sends your details anywhere but the broker.

The advertising ID, and why Apple calls this tracking: [docs/ADVERTISING-ID.md](docs/ADVERTISING-ID.md). Privacy policy: [PRIVACY.md](PRIVACY.md).

## Build

```bash
xcodegen generate
xcodebuild build-for-testing -scheme OptOutKit -destination 'generic/platform=iOS Simulator'
swift test --package-path Packages/OptOutKitCore
```

Contributing: [AGENTS.md](AGENTS.md), [docs/PRINCIPLES.md](docs/PRINCIPLES.md), [docs/TESTING.md](docs/TESTING.md).

## Credits and license

[MIT](LICENSE). ZIP code places: GeoNames (geonames.org, CC BY 4.0). Broker data is compiled from public pages and registries; each site's name and marks belong to it.

For a volunteer-maintained manual opt-out guide, see the [Big Ass Data Broker Opt-Out List](https://github.com/yaelwrites/Big-Ass-Data-Broker-Opt-Out-List) by [Yael Grauer](https://yaelwrites.com/) ([CC BY-NC-SA 4.0](https://creativecommons.org/licenses/by-nc-sa/4.0/)). Exnay's broker directory is compiled separately from public registries and live opt-out pages.
