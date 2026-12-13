#!/bin/bash
# macOS. Pass a revision to run this same driver against an older Core.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d /private/tmp/pacer-local-read.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
if [[ -n "${1:-}" ]]; then
    git archive "$1" Package.swift native | tar -xf - -C "$work"
else
    cp Package.swift "$work"
    rsync -a --exclude=.build --exclude=.swiftpm native/ "$work/native/"
fi
mkdir "$work/Bench"
cp scripts/native/LocalReadBenchmark.swift "$work/Bench/"
cat >> "$work/Package.swift" <<'SWIFT'

package.targets.append(.executableTarget(name: "LocalReadBenchmark", dependencies: ["PacerCore", "PacerMacSupport"], path: "Bench"))
SWIFT
flags=(--package-path "$work" -c release --cache-path "$work/cache"
       --config-path "$work/config" --security-path "$work/security")
if grep -q 'MacFileSystem.codexMetadata' "$work/native/Sources/PacerIsland/IslandModel.swift"; then
    flags+=(-Xswiftc -DCODEX_MAC_METADATA)
fi
swift build "${flags[@]}" --product LocalReadBenchmark
bin=$(swift build "${flags[@]}" --show-bin-path)
SWIFT_DETERMINISTIC_HASHING=1 "$bin/LocalReadBenchmark"
