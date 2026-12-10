#!/bin/bash
set -euo pipefail

if [[ $# != 2 ]]; then
    echo "Usage: $0 SOURCE_PACKAGES_DIR BUILT_RIMEDATA_DIR" >&2
    exit 2
fi
repo=$(cd "$(dirname "$0")/../.." && pwd)
packages=$(cd "$1" && pwd)
data=$(cd "$2" && pwd)
work="$repo/.mac-composition-test"
if [[ -e "$work" ]]; then
    echo "Refusing to overwrite $work" >&2
    exit 1
fi
mkdir "$work"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Check.app/Contents/MacOS" "$work/Check.app/Contents/Resources" "$work/User" "$work/Temp"
ln -s "$data" "$work/Check.app/Contents/Resources/RimeData"
export TMPDIR="$work/Temp"
export SWIFT_MODULECACHE_PATH="$work/Temp/ModuleCache"

# Compile the production controller without its application entry point. Redirect
# only the test copy of Rime's user data so no installed input source is touched.
python3 - "$repo" "$work" <<'PY'
from pathlib import Path
import sys
repo, work = map(Path, sys.argv[1:])
controller = (repo / "Mac/main.swift").read_text()
controller = controller[controller.index("@objc(YahController)"):controller.index("\nlet app = NSApplication.shared")]
test = (repo / "Tests/MacComposition/ControllerCheck.swift").read_text()
(work / "main.swift").write_text(test[:test.index("final class MockClient")] + controller + "\n" +
                                 test[test.index("final class MockClient"):])
rime = (repo / "Shared/RimeSession.swift").read_text()
old = "let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first"
assert rime.count(old) == 1
new = 'let support = Optional(URL(fileURLWithPath: "' + str(work / "User") + '"))'
(work / "RimeSession.swift").write_text(rime.replace(old, new))
PY

rime="$packages/artifacts/librime-xcframework/RimeStatic/librime-static.xcframework/macos-arm64_x86_64/librime.a"
xcrun swiftc -I "$packages/checkouts/librime-xcframework/Sources/RimeHeaders/include" \
    "$work/RimeSession.swift" "$repo/Shared/RimeDictionary.swift" "$repo/Shared/Composition.swift" "$repo/Shared/Localization.swift" "$work/main.swift" \
    "$rime" -lc++ -o "$work/Check.app/Contents/MacOS/Check"
"$work/Check.app/Contents/MacOS/Check"
