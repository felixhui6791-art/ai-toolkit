#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
BUILD=$(mktemp -d /tmp/aoao-capture-tests.XXXXXX)
trap 'rm -rf "$BUILD"' EXIT
python3 -c 'from lupa.lua54 import LuaRuntime; [LuaRuntime().execute("dofile(%r)" % p) for p in ["tests/test_long_capture.lua", "tests/test_selection.lua", "tests/test_menu_panel.lua"]]'
swiftc -O screenshot/stitch.swift -o "$BUILD/stitch" -framework Cocoa
swift tests/StitchRegression.swift "$BUILD/stitch"
swiftc -O -D SHOT_CORE_TEST screenshot/main.swift screenshot/AnnotationEditing.swift screenshot/TranslationModel.swift \
  screenshot/TranslationPanel.swift tests/ShotCoreTests.swift tests/AnnotationEditingTests.swift -o "$BUILD/shot-tests" \
  -framework Cocoa -framework Vision -framework NaturalLanguage -framework WebKit
"$BUILD/shot-tests"
