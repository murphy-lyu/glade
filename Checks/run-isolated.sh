#!/bin/bash
set -euo pipefail
if [[ $0 != glade-driver ]]; then
    cd "$(dirname "$0")/.."
    exec /usr/bin/python3 Checks/build_gate.py quality "$@"
fi
export MACOSX_DEPLOYMENT_TARGET=13.0
unset GIT_CONFIG_COUNT
d="$PWD/Build/Quality/current"
logs=$(mktemp -d "$PWD/Build/Quality/log.XXXXXX")
echo "Logs in $logs"
if [[ $GLADE_REUSE == 1 ]]; then
    echo "Reused verified test binaries"
else
    sed '/^@main$/d' Sources/Glade.swift > "$d/GladeModel.swift"
    sources=()
    for f in Sources/*.swift; do
        if [[ "$f" != Sources/Glade.swift ]]; then sources+=("$f"); fi
    done
    swiftc -j 3 -enable-testing -emit-library -emit-module -module-name GladeAudit \
        -emit-module-path "$d/GladeAudit.swiftmodule" -module-cache-path "$PWD/Build/ModuleCache" \
        "${sources[@]}" "$d/GladeModel.swift" -o "$d/libGladeAudit.dylib" >"$logs/module.log" 2>&1 || {
        cat "$logs/module.log"
        exit 1
    }
fi
failed=0
check() {
    if "$d/$suite" "$@" >>"$logs/$suite.log" 2>&1; then
        echo "PASS $suite $*"
    else
        echo "FAIL $suite $*"
        failed=1
    fi
}
for suite in Cleanup HomeScan HomeSelection ScheduledCheck ScheduledRuntime ProjectProducts ProjectRetirement WorkspaceDiscovery Downloads SpecialtyCleanup AndroidSystemImages AppleSimulatorRuntimes XcodeBuildArtifacts Scanner Quality; do
    if [[ $GLADE_REUSE != 1 ]]; then
        src=(Checks/"$suite"/*.swift)
        if [[ "$suite" == Scanner ]]; then src=(Checks/main.swift); fi
        { echo '@testable import GladeAudit'; cat "${src[@]}"; } > "$d/test.swift"
        options=(-j 2)
        if grep -q '^@main' "$d/test.swift"; then options+=(-parse-as-library); fi
        if ! swiftc -module-cache-path "$PWD/Build/ModuleCache" "${options[@]}" -I "$d" -L "$d" -lGladeAudit "$d/test.swift" -o "$d/$suite" >"$logs/$suite.log" 2>&1; then
            echo "COMPILE FAIL $suite"
            failed=1
            continue
        fi
    fi
    check
    if [[ "$suite" == Cleanup ]]; then check --staging; check --xcode; fi
    if [[ "$suite" == AndroidSystemImages ]]; then check --restore-missing-parents; fi
done
exit "$failed"
