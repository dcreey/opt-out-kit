# Exnay (opt-out-kit)

## Context

`AGENTS.md` holds the developer context (how each flow works in detail, layout, tools, tests, status). `README.md` is for people: keep it to the minimum a
person needs, and put anything about how the code or the flows work in `AGENTS.md` or `docs/`.

## Principles

Read `docs/PRINCIPLES.md`. Never add a server, account, analytics, telemetry, paywall or anything that sends a person's data anywhere but the broker; if a task seems to need one, stop and ask.

## Layout

Text lines up on every page: the words of every row start at the same place, lines under a row's title start under its words (not its symbol), and text
sharing a row is aligned on one line. Use `IconRow` and `CountTile`; see `docs/UX.md`, "Alignment".

## Keep the docs current

Every change to behavior updates the docs in the same piece of work, before it is committed:

- Check the docs that cover the area you touched and edit them: `AGENTS.md`, `README.md` and `docs/` (`FORM-FILLING.md` for finding and filling forms and sending,
  `UX.md` for screens and walkthroughs, `TESTING.md` for how each flow is tested, `REMINDERS.md`, `DIRECTORY.md`, `LOCALIZATION.md` and the rest as they apply).
- A new rule, flow or screen gets its text, and its test goes in the "protected by" table or the flow table in `docs/TESTING.md`.
- A fix that changes what an older line says is edited in place, so no doc contradicts the app.
- Before saying a task is done, list which docs you checked and which you changed. "None needed" is allowed only when you looked.

## Tests

- Every behavior gets a Mac test where it can (`swift test --package-path Packages/OptOutKitCore`, `Packages/AssistedRunLogic`: the model, `Shared/Model`, runs there on `HeadlessPlatform`); a page script's rule gets a `tools/pagescripts` test; what only a real web view, the Keychain or the phone can show is an end-to-end journey in `AppUITests` (against a fixture broker in `fixtures/` where a page is involved), which runs for a release, never on a push. There are no simulator unit tests (`AppTests` holds only the by-hand live probes).
- Work done on every redraw or after every site of a run gets a work count or goes into `PerformanceBudgetTests` (a phone's history, five sites sent); see
  `docs/TESTING.md`, "Performance".
- The semi-automated "Solve and send" flow is the most trusted: do not break it. Share logic and UI across flows instead of copying it.
- Unit tests (the two Swift packages, on the Mac) run on every push (`ci.yml`, which also builds the app and every test target); integration tests (the UI tests in `AppUITests`, on a simulator) run for a GitHub release
  (`integration.yml`). Every rule a UI test checks also has a unit test, listed in `docs/TESTING.md` ("Unit and integration tests"); add both together.
- A GitHub release (and Integration) is for releasing the app on the App Store, not for TestFlight. A TestFlight upload needs only CI to pass for its
  commit (`tools/release_gate.py --for testflight`, run by `tools/release_testflight.sh`); App Store review needs CI and Integration (`release_gate.py`).
- CI lints Swift, the workflows, YAML, JSON, Python and shell scripts (`lint-*` jobs in `ci.yml`; commands in `docs/TESTING.md`, "Lint"). Run them before pushing a change to those files.
- The app does no file-system work while it runs (docs/STORAGE.md): what it ships is compiled into `Catalog.sqlite` at build time (`Catalog`, `CatalogPlugin`)
  and read through SQLite; what the person keeps is rows of `UserDatabase`. New bundled data goes into the catalog, new user data into a `kind` of the database.
  `tools/tests/test_runtime_file_io.py` fails on any other file API in the runtime sources.
- All YAML follows `.yamllint.yml`: single-quoted string values, block mappings. Tools read and write YAML only through `tools/yamlio.py` (never as text
  with patterns); `pip install -r tools/requirements.txt` first.
- JavaScript the app runs in web pages lives in `App/PageScripts/*.js` (never a Swift string; compiled into the catalog). Every script and every rule in it has a unit test in
  `tools/pagescripts` (`npm test`); `coverage.test.js` fails for a script without one.

## Translations

- Run `python3 tools/l10n.py build` and `check` after adding strings. Never `extract`.

<!-- lab-rules:start -->
## Useful AI Lab rules

This repository is part of the Useful AI Lab (usefulailab.org). The full rules, and the script that checks them, are in the lab's site repo: `docs/lab-rules.md` and `tools/audit-repos.js` in github.com/dcreey/useful-ai-lab. In short:

- No running cost: no paid servers or paid/metered APIs, AI included. No tracking, ads or third-party scripts.
- No secrets in the repo, ever. No private tooling blocks (such as `rtk-instructions`) in committed files.
- Pin everything: actions by commit SHA with the version as a comment, containers by digest, dependencies in a lock file or `==`, tools a workflow installs by version, downloaded binaries by sha256.
- Workflows: top-level `permissions:`, `persist-credentials: false` on checkout, values reach `run:` scripts through `env:`. Keep the Security workflow, CI and Dependabot green.
- Every search, filter, selection and other user action is kept in the URL's query parameters (a site's pages, and an app's web pages and deep links), so reload, back/forward and shared links restore it. Never anything personal (income, usage, copays, names, addresses, health details).
- Where it makes sense, every search result, record or page view has a "Copy for AI" button and Ask Claude / ChatGPT / Grok / Perplexity links, so a person can take what's on screen to their own AI. The site sends nothing itself; personal inputs only by the person's choice, never in a link.
- Every site keeps `sitemap.xml`, `llms.txt` and `robots.txt` current and consistent with the other lab sites, and updates them in the same change as its pages, data files or description. robots.txt allows everyone, AI crawlers included.
- Commit freely; push to main only when the owner says so (main is live).
<!-- lab-rules:end -->
