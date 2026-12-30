#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
export MACOSX_DEPLOYMENT_TARGET=13.0
mkdir -p Build/HomeSelection
# Link the production model without launching the menu bar application.
sed '/^@main$/d' Sources/Glade.swift > Build/HomeSelection/Model.swift
sources=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/Glade.swift ]]; then sources+=("$file"); fi
done
swiftc -j 3 -parse-as-library -module-cache-path Build/ModuleCache "${sources[@]}" \
    Build/HomeSelection/Model.swift Checks/HomeSelection/Check.swift -o Build/HomeSelection/check
Build/HomeSelection/check
