---
name: foxhound-playwright-update
description: Update/rebase/merge Foxhound onto the Firefox release used by a given Playwright version (e.g. "update Foxhound to Playwright 1.63", "merge the next Firefox release"). Covers finding the upstream commit, the merge and conflict rules, .PLAYWRIGHT_VERSION (Playwright, Rust, upstream commit), building, the Playwright patch check and the test/WPT runs.
---

# Updating Foxhound to a new Playwright / Firefox release

Foxhound tracks the Firefox commit that a Playwright release pins, so Playwright's
Juggler patches apply on top of it. One update = merge that upstream commit into
Foxhound `main`, keep the taint instrumentation working, and bump `.PLAYWRIGHT_VERSION`.

Throughout, `1.X` is the requested Playwright minor version and `<sha>` the upstream
commit it pins. Helper scripts live in `taint/scripts/` (`--help` on each).

## Ground rules

- **Long-running work runs detached.** Builds, WPT, full test runs: anything over a
  few minutes goes through a script's `--detach` (or
  `setsid nohup bash -c '...' > artifacts/<name>.log 2>&1 < /dev/null &`) with a status
  file, so the user can close their SSH session. Harness background tasks are not
  enough. On resume, read the status file first.
- **Never pipe slow commands through `tail`/`grep`.** Logs go to `artifacts/`, read
  them selectively.
- **Nothing outward-facing without approval**: no pushes, PRs, tags or releases.
- **Test triage is human-in-the-loop.** Present failures with a classification; fix
  only what the user agrees is a Foxhound issue.
- Conflict and fix rules from `AGENTS.md` apply: keep taint propagation, take upstream
  for everything else, keep the diff against Firefox minimal.

## 1. Preflight

```sh
git status --porcelain            # must be empty
git fetch origin
cat .PLAYWRIGHT_VERSION           # current PLAYWRIGHT_VERSION / RUST_VERSION / FIREFOX_UPSTREAM_COMMIT
df -h .                           # a worktree build needs ~30 GB, the WPT stock tree another ~25 GB
```

Ensure the upstream remote exists (Firefox moved off `gecko-dev`):

```sh
git remote get-url upstream || git remote add upstream https://github.com/mozilla-firefox/firefox.git
```

If `upstream` exists but points elsewhere, stop and ask.

## 2. Resolve the target

```sh
curl -sSf https://raw.githubusercontent.com/microsoft/playwright/release-1.X/browser_patches/firefox/UPSTREAM_CONFIG.sh
git ls-remote --tags https://github.com/microsoft/playwright 'refs/tags/v1.X.*'   # take the highest patch tag
```

- `REMOTE_URL` must be `https://github.com/mozilla-firefox/firefox`, otherwise ask.
- `BASE_REVISION` is `<sha>`. Fetch it without pulling whole branches:
  `git fetch upstream <sha>`.
- Firefox version: `git show <sha>:browser/config/version.txt`. Playwright sometimes
  skips a Firefox version (1.62 = 153, 1.63 = 155).

## 3. Rust version

Use the **"Uses" column** (the toolchain Mozilla ships that release with), not the MSRV,
for the Firefox version from step 2:

```sh
git show <sha>:docs/writing-rust-code/update-policy.md
```

Cross-check with https://source.firefox.dev/docs/writing-rust-code/update-policy.html.
CI reads `RUST_VERSION` from `.PLAYWRIGHT_VERSION`, so no workflow edits are needed.

## 4. Merge (in a separate worktree)

A worktree keeps the current build in the main checkout usable as the pre-merge
baseline.

```sh
git worktree add -b playwright-1.X ../foxhound-pw1X origin/main
git branch upstream-pw1X <sha>
cp .mozconfig ../foxhound-pw1X/.mozconfig
cd ../foxhound-pw1X
git -c merge.conflictStyle=zdiff3 merge --no-ff upstream-pw1X \
  -m "Foxhound: merge firefox/release <sha> (Firefox N) into playwright-1.X"
git diff --name-only --diff-filter=U
```

For each conflict, compare the old upstream, new upstream and Foxhound versions to
isolate what Foxhound added:

```sh
OLD=$(grep FIREFOX_UPSTREAM_COMMIT= .PLAYWRIGHT_VERSION | cut -d= -f2)
git diff $OLD <sha> -- <path>      # what upstream changed
git diff $OLD origin/main -- <path> # what Foxhound changed (taint instrumentation)
```

Re-apply the Foxhound delta onto the new upstream code. Upstream-only files that
Foxhound never touched should not conflict. If one does, take theirs. Commit the
merge once every conflict is resolved, and list the conflicted files with a one-line
resolution note in the merge commit message.

Conflict kinds seen so far, and how to handle them:
- **Include reordering** (upstream sorts includes): take upstream's block, then add
  the Foxhound includes (`nsTaintingUtils.h`, `Taint.h`, `nsITaintawareInputStream.h`, ...).
- **Signature or code changes next to a taint hook**: keep upstream's code verbatim
  and put the Foxhound lines back around it.
- **An instrumented function refactored upstream**, such as `T_EscapeURL` becoming
  `EscapeURLLoop` in 1.63 or `SplitHelper` being rewritten: start from upstream's new
  code and re-apply each Foxhound edit as an asserted string replacement. Keep the
  semantics of `main`. Don't fix taint bugs inside the merge; list them for later.
- **modify/delete**, where upstream deleted a file Foxhound touched: if the Foxhound
  delta is trivial (includes, comments), take the deletion. If it holds taint logic,
  find where upstream moved the code with `git log $OLD..<sha> --stat -- <path>`.
- **Moved code that git cannot follow.** If upstream moves a function to another
  file, the old copy shows as a conflict or a deletion, and the new copy arrives
  *without* the Foxhound edits. Search for the symbol with `git log $OLD..<sha> -S<symbol>`.
  In 1.63, `GetURIAttr` moved from `nsGenericHTMLElement.cpp` to `Element.cpp`.

Use a small splice helper (replace lines a..b with a file) rather than hand-editing
large conflict regions. Handle hunks bottom-up so line numbers stay valid, and
`grep -c '^<<<<<<<'` each file before `git add`.

After committing, look for instrumentation that a *clean* merge dropped:

```sh
taint/scripts/check-dropped-instrumentation.sh $OLD origin/main HEAD
```

It lists files whose foxhound/taint line count went down. Review every line it
prints. Expect false positives, for example upstream identifiers containing "Taint"
or a superseded Foxhound tweak.

## 5. `.PLAYWRIGHT_VERSION`

Separate commit `Foxhound: Update .PLAYWRIGHT_VERSION to v1.X.Y`:

- `PLAYWRIGHT_VERSION="v1.X.Y"` (highest patch tag)
- `RUST_VERSION="<Uses column>"`
- `FIREFOX_UPSTREAM_COMMIT=<sha>`

Then install the toolchain for this checkout only:

```sh
rustup toolchain install <ver> && rustup override set <ver>
```

## 6. Build, patch check and tests: the pipeline

From the merge worktree, launch everything detached in one go:

```sh
taint/scripts/playwright-update-pipeline.sh --clobber --detach --out artifacts/pw1X
cat artifacts/pw1X/status
```

The stages are `build`, `build-js`, `playwright`, `quick`, `wpt-ab` and `full`. Build
stages stop the pipeline and tell you which `--from` to restart with. Test stages
record their results and continue. Logs:

- `artifacts/pw1X/build.log` and `build-js.log`
- `artifacts/pw1X/tests/<suite>.log`, `tests/summary.txt`
- `artifacts/pw1X/wpt-ab/status`, `main-diff.txt`, `rerun-diff.txt`, `repeat-tally.txt`

Save a memory entry pointing at the status file while it runs.

Do not edit `taint/scripts/*` in a tree whose pipeline is running. The scripts run
from `main()` so an edit won't derail a run, but the run still uses the old code.
The `playwright` stage extracts patches with `git archive`, so parallel runs don't
fight over the shared `../playwright` clone.

**Build failures.** Fix each one in its own commit,
`Foxhound: Fix <what> after upstream <change>`. Typical causes from past updates:
- upstream changed the signature of an instrumented function: `OnTransportAndData`,
  `newStringFromBuffer`, `GetURL`;
- upstream inlined or moved something Foxhound also defines: `Finalize` in
  `nsTSubstring.h`, `NonVoidStringToJsval`;
- DOM node size `static_assert`s shifted because Foxhound adds taint fields;
- upstream removed an API Foxhound still uses (`Unused <<`);
- an upstream refactor broke Foxhound-only code that merged cleanly. In 1.63,
  `ScriptSource::md5Checksum` (in `JSScript.cpp`) had to move to the `DataReader` API
  after Bug 2053670 removed `PinnedUnits`. Grep Foxhound-only code for the removed
  APIs before the first build.

To find the upstream change, run `git log $OLD..<sha> -- <file>`. Then restart with
`--from build` without `--clobber`.

**Playwright stage.** It checks that Playwright's `BASE_REVISION` matches
`FIREFOX_UPSTREAM_COMMIT` and runs `git apply --check` on the Juggler patches. If a
patch fails, the merge resolution probably altered upstream code in a file Juggler
patches, so re-check that file.

## 7. Triage

Compare the merge results with a pre-merge baseline from the main checkout. Start
it before resolving conflicts so it overlaps with that work:
`taint/scripts/playwright-update-pipeline.sh --detach --to quick --out artifacts/pw1X-baseline`.
If the main objdir needs a clobber (for example a `Merge day clobber` notice in
`build.log`), add `--clobber`. Present a table to the user:

| suite | test | before | after | guess: Foxhound regression / upstream or intermittent / not fixable |

Known failures, not regressions:
- jsapi-tests: `testStringBuffersLatin1`, `testExternalStringsUTF8`. Foxhound inline
  strings are larger. These are filtered automatically.
- WPT: `third_party/test262/test/staging/sm/RegExp/match-trace`. `addTaintToArray`
  reads the user-returned result observably.
- jit-test: `heap-analysis/byteSize-of-string.js` fails 115 size assertions, because
  Foxhound strings are larger. It fails on `main` too.
- jstests: `shell/os.js` can time out (60 s) under the load of a full parallel run.
  Rerun it alone before counting it.
- WPT: `html/semantics/embedded-content/the-object-element/object-param-url.html`
  (a PDF in `<object>`) times out on Foxhound since at least Firefox 153, but passes on
  stock Firefox.
- WPT intermittents seen on both builds: `bfcache/embedded-*`,
  `html/cross-origin-opener-policy/coop-noopener-allow-popups.https.html`,
  `html/canvas/.../fill_alpha_false.html`, `customizable-select/picker-icon-animation.html`,
  `update-rendering/child-document-raf-order.html`.

For the suites the baseline skipped (jstests, jit-test), check whether a failure is
new by running that single test on the main checkout's build before calling it a
regression.

A WPT difference only counts once it survives `rerun` and diverges in
`repeat-tally.txt`. Load-induced ERROR/TIMEOUT clusters at `--processes 16` are noise.

## 8. Hand-off (needs explicit approval)

- Push `upstream-pw1X` and `playwright-1.X` and open the PR against `main`.
- After merging, the release follows the wiki "Release Scheduling" steps: tag a GitHub
  release named after the Firefox version, list the Playwright version and the upstream
  commit, add the taint-related changes and update the wiki release table.
- Fold anything new learned during the update into this skill.
