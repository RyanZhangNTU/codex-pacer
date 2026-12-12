#!/bin/bash
# Capture synthetic activity publications with the original Core on macOS.
set -euo pipefail
cd "$(dirname "$0")/../.."
base=849fa5002059ba322afbd11dda8c01c6a9ff287b
work=$(mktemp -d /private/tmp/pacer-activity-replay.XXXXXX)
trap 'rm -rf -- "$work"' EXIT

# Only the event drivers and serializer come from the working tree. In
# particular, never use an existing build, package manifest or Core sources.
git archive "$base" Package.swift native | tar -xf - -C "$work"
tests=native/Tests/PacerCoreTests
cp "$tests"/{ActivityApplicationStateTests,IncrementalActivityTests,ActivityReplayTrace}.swift "$work/$tests/"
flags=(--package-path "$work" -Xswiftc -DCAPTURE_ACTIVITY_849FA500)
swift build "${flags[@]}" --build-tests
bin=$(swift build "${flags[@]}" --show-bin-path)
bundle="$bin/PacerCoreTests.xctest"
if [[ ! -d "$bundle" ]]; then bundle="$bin/CodexPacerPortablePackageTests.xctest"; fi

suite=PacerCoreTests.ActivityApplicationStateTests
filter="PacerCoreTests.IncrementalActivityTests,$suite/testRepeatedRemotePublicationsMatchFullReconciliationEventByEvent,$suite/testRemoteReplayRejectsOrderAmbiguityAndChangedDependencies"
export SWIFT_DETERMINISTIC_HASHING=1
for language in en zh-Hans; do
    xcrun xctest -appLanguage "$language" -XCTest "$filter" "$bundle" > "$work/trace"
    output="$work/activity-849fa500-$language.txt"
    sed -n "s/^REPLAY $language //p" "$work/trace" > "$output"
    for stream in repeated ambiguity aliases hidden mixed writer release ledger; do
        grep -q "^$stream " "$output" || { echo "Missing $language $stream replay" >&2; exit 1; }
    done
done
cp "$work"/activity-849fa500-*.txt native/Tests/PresentationTables/
