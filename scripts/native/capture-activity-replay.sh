#!/bin/bash
# Capture the pre-incremental Core with the same develop changes as the branch.
set -euo pipefail
cd "$(dirname "$0")/../.."
base=849fa5002059ba322afbd11dda8c01c6a9ff287b
develop=fd369996ef7650b6f93d68a5938568cfc46c03ca
fixture="activity-${base:0:8}-${develop:0:8}"
work=$(mktemp -d /private/tmp/pacer-activity-replay.XXXXXX)
trap 'rm -rf -- "$work"' EXIT

# Only the event drivers and serializer come from the working tree. In
# particular, never use an existing build, package manifest or Core sources.
tree=$(git merge-tree --write-tree "$base" "$develop")
git archive "$tree" Package.swift native | tar -xf - -C "$work"
tests=native/Tests/PacerCoreTests
cp "$tests"/{ActivityApplicationStateTests,IncrementalActivityTests,ActivityReplayTrace}.swift "$work/$tests/"
flags=(--package-path "$work" -Xswiftc -DCAPTURE_ACTIVITY_REPLAY)
swift build "${flags[@]}" --build-tests
bin=$(swift build "${flags[@]}" --show-bin-path)
bundle="$bin/PacerCoreTests.xctest"
if [[ ! -d "$bundle" ]]; then bundle="$bin/CodexPacerPortablePackageTests.xctest"; fi

suite=PacerCoreTests.ActivityApplicationStateTests
filter="PacerCoreTests.IncrementalActivityTests,$suite/testRepeatedRemotePublicationsMatchFullReconciliationEventByEvent,$suite/testRemoteReplayRejectsOrderAmbiguityAndChangedDependencies"
export SWIFT_DETERMINISTIC_HASHING=1
for language in en zh-Hans; do
    xcrun xctest -appLanguage "$language" -XCTest "$filter" "$bundle" > "$work/trace"
    output="$work/$fixture-$language.txt"
    sed -n "s/^REPLAY $language //p" "$work/trace" > "$output"
    for stream in repeated ambiguity aliases hidden mixed writer release ledger; do
        grep -q "^$stream " "$output" || { echo "Missing $language $stream replay" >&2; exit 1; }
    done
done
cp "$work/$fixture"-*.txt native/Tests/PresentationTables/
