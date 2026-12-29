# Visual checks (`tools/visual/`)

## 1. Overview

Two tools, run in this order for a GUI block:

| tool | what it covers | Mac usable meanwhile |
|---|---|---|
| `snapshots.sh` | every screen part that renders offscreen, dark and light, inside `swift test` | yes |
| `smoke.sh` | the three things only a real window shows: Home with the glass looks, the Report, the Settings window | no (about 2 min) |

`tools/harness/` stays the ad-hoc scenario tool; it is not a verification stage.

## 2. Offscreen snapshots (`tools/visual/snapshots.sh`)

Run `tools/visual/snapshots.sh [--out DIR] [--only PATTERN ...]` on a logged-in, unlocked Mac with an awake 2× main display, Screen Recording permission, Xcode and system Python 3.9 or later. Either AC or battery power and either Low Power Mode setting are supported. Use the Mac normally during the offscreen run.

The command builds the debug tests, exports the catalog and runs the frozen dark and light schedule. Every group has a fresh worker, a private home and its own temporary and output directories. Each frame must pass two exact readiness reads. A plain `swift test` does not capture frames.

Quote each `--only` pattern. The case-sensitive union matches complete names including their theme suffix, for example `'content-memory-*'`, `'*-light'` or `'*-ru-*'`. Only `*` and `?` act as wildcards. Complete matching groups keep their original order. Selected members of incomplete groups run as fresh singletons in that same order. Filtered runs record each pattern and check reference and manifest orphans only within the filter. For a release baseline, run without `--only`. The verification option `--process-name MoonportTests.NAME` uses that isolated process and defaults domain for draws.

The launcher stops on ownership, preflight, capture, teardown, deadline or resource failure. Each range has a 300-second operating limit. Processing uses independent watchdogs, and the operating process tree must stay within 1,500,000,000 bytes of sampled physical footprint. Logs link the run to its private evidence, including the actual group order and the first failure. A stopped run has no complete results to bless.

The run directory contains `build-info.txt`, build and test logs, `current/`, `diff/`, `rendered.tsv`, `results.tsv`, `timing.txt` and `manifest-orphans.txt`. Public rows follow catalog order, dark then light. A changed state row gets a contact sheet with before, after and difference tiles. The comparison tolerates an individual channel difference of up to 24 and allows zero changed pixels. Exit codes are 0 for an entirely same run, 2 for comparison or orphan differences, 64 for usage, an occupied output or no matches, 65 for the main display scale, and 70 for a failed run. Retention keeps the five newest default `out/snap-<stamp>` runs.

Review the contact sheet before updating `Tests/Snapshots`. Use `tools/visual/snapshots.sh --bless RUN_DIR [STATE ...]` to copy selected results into the references and update the manifest. Without state names, blessing takes the changed, size-changed, missing-reference and orphan-reference rows. Blessing an orphan removes its reference and manifest entry. Filtered runs leave other references alone. A dirty source run requires explicit `--allow-dirty` when the block specifies the change as intended.

## 3. Real-window smoke run (`tools/visual/smoke.sh`)

```
tools/visual/smoke.sh [--app PATH] [--out DIR] [--reference DIR] [--allow-old-sdk]
tools/visual/smoke.sh --bless RUN_DIR [STATE ...]
tools/visual/smoke.sh --selftest
tools/visual/smoke.sh -h | --help
```

Typical run: `./build_app.sh && tools/visual/smoke.sh`, about 2 minutes. It moves the real cursor and sends AX actions (no synthetic keystrokes): **do not use the Mac while it runs.**

**Bench copy.** `tools/bench-app.sh` copies the build to `<run dir>/app/MoonportBench.app` under the bundle id `app.moonport.bench` (ad-hoc re-signed with the app's entitlements). The copy runs with `CFFIXED_USER_HOME=<run dir>/home` (empty), `-ApplePersistenceIgnoreState YES`, `-appLanguage en`, `-AppleShowScrollBars WhenScrolling` and `-visualFixture 1`. The run never reads or writes the real defaults domain, its saved state, the system appearance or the App Support folder. The only state it creates is the bench defaults domain and the bench saved-state folder, both removed at exit (a killed run leaves them; the next run deletes them at launch). At exit the copy is deleted and `tools/ls-prune.sh` removes its LaunchServices record; the file name differs from `Moonport.app` so opening the app by name never finds a test copy.

**Dark / light** is switched inside the app: under `-visualFixture` the app follows the fixture-only key `visualAppearance` (`dark` / `light`) in its own defaults domain, observed by KVO (`FixtureAppearance.swift`). The system setting is never touched.

**States (14, `STATE_ORDER` in the script):** `main`, `main-glass-clear`, `main-glass-tinted`, `main-glass-rt`, `main-report`, `settings-general`, `settings-glass-rt`, each `-dark` and `-light`. Window id via `vbtool windows --pid P`; the Settings window must be 680 +/- 2 pt wide. The script aborts if the number of captured states differs from `STATE_ORDER`.

**Glass looks.** `main-glass-clear` / `main-glass-tinted` set the fixture-only key `visualGlassTintAmount` (0 / 1) and `main-glass-rt` / `settings-glass-rt` set `visualReduceTransparency` in the bench domain before the capture; the app follows them live by KVO (`Engine/GlassTint.swift`) and the keys are deleted after each group. The cards, the header bar and the Settings cards follow these keys; the system Liquid Glass slider and Reduce Transparency are never touched.

**Routes.** All by accessibility identifier, never a coordinate click: `press_main_tab main-report` (the header Report button), `press_main_tab report-done` (the sheet's Done button), `open_settings` (app-menu item whose name starts with "Settings"), `close_settings` (the `AXCloseButton`).

**Report open / close.** The Report is a sheet, opened with one press of `main-report`; the run waits up to 5 s for the identifier `report-sheet` and for a second window of the pid. It is captured as the main window's screen region (the sheet is a separate window, so a window-id capture would miss it) and closed with one press of `report-done`; the run waits up to 5 s for `report-sheet` to be gone. On a timeout the run stops with a runtime error naming the state; it never presses a second time.

**Window size.** The main window is placed at a fixed 1150x682 pt on the menu-bar display (the main display in System Settings), whatever displays are connected, because the references are point-normalised captures of that size. The run stops with a runtime error when that display's visible frame is narrower than 1260 pt or lower than 722 pt.

**Alpha check.** No pixel inside a window's own shape may be fully transparent (parameters `corner_pt=32`, `edge_inset_px=0`).

**Comparison.** `vbtool diff`: a pixel differs when the max over R/G/B/A of `|ref - cur|` exceeds `pixel_tolerance` (`thresholds.txt`); a state is `CHANGED` when `diff_pct` exceeds its threshold. The visible text of each state is read from the captured window's Accessibility tree right after its capture (`ax <pid> text`, `tools/perf/ax.swift`) into `<run dir>/axtext/<state>.txt` and compared with `reference/<state>.txt` by `vbtool text-compare` as an exact, order-insensitive multiset of strings; any difference makes a pixel-`same` state `TEXT-CHANGED`, and a missing reference text reads `no-ref` (exit 2). An element counts as visible when it has a non-empty frame that intersects the window and every scroll-area ancestor, is not hidden, and is not covered by the Report sheet; text the app does not expose to Accessibility is not checked. Two guards abort the run: `main-dark` vs `main-light` must differ by more than 5 % (proves the in-app appearance switch), and `main-report-dark` vs `main-dark` by more than 1 %.

**Exit codes**: 0 all alpha ok, every diff within its threshold and no text change; 1 at least one alpha FAIL; 2 no alpha FAIL but a state is `CHANGED`, `SIZE-CHANGED`, `TEXT-CHANGED`, `NO-REF` or `ORPHAN-REF`, or a state's text column reads `no-ref`. Precondition refusals, usage errors and runtime errors have their own codes (see `-h`). Preconditions: screen unlocked, no Moonport process running that the run did not start (`tools/perf/foreign-copies.sh list`, as the perf gate; a window behind the bench window would change the glass backdrop; `SMOKE_TEST_ALLOW_FOREIGN=1` runs beside them for tool verification only, records `foreign_copies: TEST ONLY` in build-info.txt, and `--bless` refuses such a run), SDK not older than the macOS major, Screen Recording, Accessibility, `cliclick`, a 2x menu-bar display (the references are 2x captures).

**References** live in `tools/visual/reference/<state>.png` (1x) and `<state>.txt` (Accessibility text) with `manifest.txt` (columns `state blessed macos sdk commit display profile`). They change only through `smoke.sh --bless <run dir> [states]` after a person has looked at the contact sheet. A bare `--bless <run dir>` (no states) takes every state of `STATE_ORDER` as candidates, so pass the state names when only some should change. `--bless` copies the PNG and the text file of the same run, and refuses an overridden SDK gate, any state whose `alpha` is not `ok`, and a run without `axtext/<state>.txt`. A reference file whose state is not in `STATE_ORDER` is reported as ORPHAN-REF (exit 2); `--bless` of it deletes both files. The report's provenance section compares each state's manifest macOS/SDK and display/colour profile with the current run; the report prints the capture display and profile, and a warning (never an exit-code change) when they differ from the references'.

**Permissions.** The terminal running the tool needs Screen Recording and Accessibility. Every AX action goes through the perf gate's helper `tools/perf/ax.swift` (compiled fresh into the run's `.bin/`), addressed by the bench app's pid; nothing goes through System Events. A freshly built app's first launch can raise TCC prompts; `assert_key` waits up to 30 s before every capture and names the failing condition on timeout.
