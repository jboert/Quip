#!/usr/bin/env bash
# Fast invariants for the local Apple gate. These catch project-generation
# regressions before a simulator build spends tens of seconds rediscovering
# that Signing.xcconfig resolved outside QuipiOS/.
set -uo pipefail

cd "$(dirname "$0")/.."

checks=0
failures=0

expect_present() {
    local pattern="$1" file="$2" label="$3"
    checks=$((checks + 1))
    if ! grep -qE "$pattern" "$file"; then
        echo "FAIL: $label"
        failures=$((failures + 1))
    fi
}

expect_absent() {
    local pattern="$1" file="$2" label="$3"
    checks=$((checks + 1))
    if grep -qE "$pattern" "$file"; then
        echo "FAIL: $label"
        failures=$((failures + 1))
    fi
}

# Q-92 — neither Apple spec may take its own directory (`path: .`) as a source.
# With `.` plus ../Shared, XcodeGen lists the app's folders under two groups
# (2.46: Xcode 27.2 refuses to open the iOS project) or under a group nothing
# parents (2.49: the Mac build stops at "Build input files cannot be found").
# Each spec names its folders instead, and intermediate groups keep nested
# sources (QuipLiveActivity/Shared, Services/ClaudeHook/*.swift) under their
# parents. Signing.xcconfig still resolves beside QuipiOS/project.yml.
for spec in QuipiOS/project.yml QuipMac/project.yml; do
    expect_absent '^ *- (path: )?"?\."? *$' "$spec" \
        "$spec must name its source folders, not take \`.\` as a source"
    expect_present '^  createIntermediateGroups: true$' "$spec" \
        "$spec must keep intermediate groups so nested sources stay under their parents"
    # The app's Info.plist is gitignored: XcodeGen writes it from `info:`, after
    # it has checked that every source exists. Listed as a source, it passes in
    # a checkout that has generated before and stops a fresh clone (and CI) at
    # "missing source directory …/Info.plist".
    expect_absent '^      - (path: )?Info\.plist$' "$spec" \
        "$spec must not list its generated Info.plist as a source"
done

# In a probe, AppleScript kept failing to compile a `tell` by application NAME
# (-2741) for the rest of the process once the name had failed to resolve;
# `application id` compiled as soon as the app was known. Whether that caused
# the iTerm2 outage of 2026-12-07/08 is not proven (073d1ec), but by id is the
# form that cannot get stuck that way, so every script addresses iTerm2 as
# `application id "com.googlecode.iterm2"`.
#
# What this grep cannot see: a name built at run time. A script that
# interpolates `TerminalApp.rawValue` into `tell application "\(…)"` would be by
# name. The Mac sidebar's New terminal used to; it now uses
# `TerminalApp.bundleIdentifier` (Q-93), and a test asserts the text.
# PasteTextScriptTests names the by-name form on purpose, to assert it is gone.
checks=$((checks + 1))
by_name="$(grep -rniE 'app(lication)? +\\?"iTerm' QuipMac Shared --include='*.swift' \
    --exclude=PasteTextScriptTests.swift || true)"
if [ -n "$by_name" ]; then
    echo "FAIL: AppleScript must address iTerm2 by bundle id, not by name:"
    echo "$by_name" | cut -c1-160 | head -5
    failures=$((failures + 1))
fi

# Under `set -o pipefail`, grep -q exits early after matching watchOS and can
# SIGPIPE simctl, making a machine with Watch runtimes take the no-Watch path.
expect_absent 'simctl list runtimes.*\|.*grep -q' tools/check.sh \
    "watch runtime detection must not use a grep -q pipeline under pipefail"

expect_present 'cd "\$ROOT/QuipiOS".*xcodebuild -project QuipiOS\.xcodeproj' tools/check.sh \
    "the iOS gate must invoke Xcode from the generated project's directory"

# Q-31 — a suite must not be able to hang the gate. Exercise the real
# `run_bounded` from check.sh (extracted, not re-implemented here).
expect_status() {
    local want="$1" got="$2" label="$3"
    checks=$((checks + 1))
    if [ "$got" != "$want" ]; then
        echo "FAIL: $label (want status $want, got $got)"
        failures=$((failures + 1))
    fi
}

bounded_src="$(sed -n '/^run_bounded()/,/^}/p' tools/check.sh)"
if [ -z "$bounded_src" ]; then
    checks=$((checks + 1)); failures=$((failures + 1))
    echo "FAIL: check.sh must define run_bounded (per-suite timeout)"
else
    eval "$bounded_src"
    tlog="$(mktemp "${TMPDIR:-/tmp}/quip-bounded-test.XXXXXX")"

    started=$SECONDS
    run_bounded 1 "$tlog" sleep 30; st=$?
    expect_status 124 "$st" "a command that outlives its limit reports 124 (timed out)"
    checks=$((checks + 1))
    if [ $((SECONDS - started)) -gt 10 ]; then
        echo "FAIL: run_bounded waited $((SECONDS - started))s on a 1s limit — the hung command was not killed"
        failures=$((failures + 1))
    fi

    run_bounded 5 "$tlog" false; st=$?
    expect_status 1 "$st" "a command that fails in time keeps its own exit status"

    run_bounded 5 "$tlog" sh -c 'echo captured; exit 0'; st=$?
    expect_status 0 "$st" "a command that passes in time returns 0"
    expect_present '^captured$' "$tlog" "run_bounded captures the command's output into the log"

    rm -f "$tlog"
fi

# Q-37 — a simulator that refuses to launch the test host must not read as a
# bare TEST FAILED. Fixtures are trimmed from the real 2026-10-01 log.
summarize_src="$(sed -n '/^summarize_suite_log()/,/^}/p' tools/check.sh)"
if [ -z "$summarize_src" ]; then
    checks=$((checks + 1)); failures=$((failures + 1))
    echo "FAIL: check.sh must define summarize_suite_log"
else
    eval "$summarize_src"
    slog="$(mktemp "${TMPDIR:-/tmp}/quip-summary-test.XXXXXX")"
    sout="$(mktemp "${TMPDIR:-/tmp}/quip-summary-out.XXXXXX")"
    cat >"$slog" <<'LOG'
The request to open "com.fintechadventures.quip" failed.
Failure Reason: The request was denied by service delegate (SBMainWorkspace) for reason: Busy ("Application failed preflight checks").
2026-10-01 21:09:13.991 xcodebuild[44887:25594757] [MT] IDELaunchReport: Finished with error: Simulator device failed to launch com.fintechadventures.quip.
Failure Reason: The request was denied by service delegate (SBMainWorkspace) for reason: Busy ("Application failed preflight checks").
** TEST FAILED **
LOG
    summarize_suite_log "$slog" SIM-UDID >"$sout"
    expect_present 'test host never launched' "$sout" "a launch failure is named as the simulator, not a test"
    expect_present '^   Failure Reason: .*preflight checks' "$sout" "a launch failure quotes the simulator's reason"
    checks=$((checks + 1))
    if [ "$(grep -c 'Failure Reason' "$sout")" -ne 1 ]; then
        echo "FAIL: a repeated Failure Reason must print once"
        failures=$((failures + 1))
    fi
    expect_present 'simctl shutdown SIM-UDID && xcrun simctl boot SIM-UDID' "$sout" "a launch failure gives the reboot command"

    # A launch hiccup that xcodebuild retried past is not a failure.
    printf '%s\n' 'Simulator device failed to launch com.x.' \
        '	 Executed 3 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds' \
        '** TEST SUCCEEDED **' >"$slog"
    summarize_suite_log "$slog" SIM-UDID >"$sout"
    expect_absent 'never launched' "$sout" "a green suite never reports a launch failure"
    rm -f "$slog" "$sout"
fi

expect_present 'run_bounded .*xcodebuild -project QuipMac/QuipMac\.xcodeproj' tools/check.sh \
    "the QuipMac suite must run under run_bounded"
expect_present 'run_bounded .*ios_suite' tools/check.sh \
    "the QuipiOS suite must run under run_bounded"

# Q-90 — the watchdog tests run in the harness and count toward its failures,
# and an edit to the bundled script alone still triggers the harness.
checks=$((checks + 1))
if ! grep -A1 '^    bash tools/run-watchdog-tests.sh$' tools/check.sh | grep -q 'failures=\$((failures + 1))'; then
    echo "FAIL: the harness must run tools/run-watchdog-tests.sh and count its failure"
    failures=$((failures + 1))
fi
expect_present "touched '\^QuipMac/Resources/quip-watchdog.*run_harness=true" tools/check.sh \
    "a change to QuipMac/Resources/quip-watchdog.sh must trigger the harness"

# The assertions above read QuipMac/ sources and both project.yml files. Until
# 2026-12-08 the harness ran only for Shared/ and tools/ changes, so the change
# each one guards against would not have run it: the Q-92 assertion sat failing
# from b473ade to 53be01d and no commit saw it.
expect_present "touched '\^\(Shared/\|tools/\|QuipMac/\|QuipiOS/\)' +&& run_harness=true" tools/check.sh \
    "a QuipMac/ or QuipiOS/ change must trigger the harness (its guards read those trees)"

if [ "$failures" -ne 0 ]; then
    echo "$checks check-script assertions, $failures failures"
    exit 1
fi

echo "$checks check-script assertions passed"
