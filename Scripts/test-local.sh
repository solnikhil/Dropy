#!/bin/zsh
# Local checks for machines where `swift build`/`swift test` cannot run.
#   1. Tests/DropyCoreTests (the XCTest suite CI runs) against a minimal XCTest shim.
#   2. The precondition checks in Tests/Local*.swift, including the app-side journal.
set -euo pipefail

repo_dir="${0:A:h:h}"
build_dir="$repo_dir/.build/local"
# Rebuild whenever any source is newer than the built library: testing a stale
# library passed three deliberate regressions on 2026-09-30.
# (A loop, not a glob qualifier: a false test inside a qualifier trips set -e.)
rebuild=0
[[ -f "$build_dir/libDropyCore.dylib" ]] || rebuild=1
for source in "$repo_dir"/Sources/**/*.swift "$repo_dir"/Resources/**/*(N.); do
  if [[ "$source" -nt "$build_dir/libDropyCore.dylib" ]]; then rebuild=1; break; fi
done
if (( rebuild )); then "$repo_dir/Scripts/build-local.sh" >/dev/null; fi

# XCTest suite through the shim. The runner calls every `func test…()` it finds.
shim_dir="$build_dir/xctest-shim"
mkdir -p "$shim_dir"
swiftc -swift-version 6 -parse-as-library -emit-library -emit-module -module-name XCTest \
  -Xlinker -install_name -Xlinker '@rpath/libXCTest.dylib' \
  -o "$shim_dir/libXCTest.dylib" -emit-module-path "$shim_dir/XCTest.swiftmodule" \
  "$repo_dir/Tests/LocalXCTest/XCTest.swift"
runner="$shim_dir/main.swift"
{
  print -r -- "import Foundation"
  print -r -- "import XCTest"
  for file in "$repo_dir"/Tests/DropyCoreTests/*.swift; do
    class_name="$(grep -oE 'class [A-Za-z0-9_]+: XCTestCase' "$file" | head -1 | awk '{print $2}' | tr -d ':')"
    [[ -n "$class_name" ]] || continue
    print -r -- "do { let suite = $class_name()"
    grep -oE 'func test[A-Za-z0-9_]+\(\)( throws)?' "$file" | while read -r signature; do
      method="${${signature#func }%%\(*}"
      if [[ "$signature" == *throws ]]; then
        print -r -- "  xctestRun(\"$class_name.$method\") { try suite.$method() }"
      else
        print -r -- "  xctestRun(\"$class_name.$method\") { suite.$method() }"
      fi
    done
    print -r -- "}"
  done
  print -r -- 'if !xctestFailures.isEmpty { print("\(xctestFailures.count) XCTest assertion(s) failed"); exit(1) }'
  print -r -- 'print("DropyCoreTests passed (local XCTest shim)")'
} > "$runner"
swiftc -swift-version 6 -I "$build_dir" -L "$build_dir" -lDropyCore -I "$shim_dir" -L "$shim_dir" -lXCTest \
  -Xlinker -rpath -Xlinker "$build_dir" -Xlinker -rpath -Xlinker "$shim_dir" \
  -o "$shim_dir/DropyCoreTests" "$runner" "$repo_dir"/Tests/DropyCoreTests/*.swift
"$shim_dir/DropyCoreTests"

swiftc -swift-version 6 -I "$build_dir" -L "$build_dir" -lDropyCore \
  -Xlinker -rpath -Xlinker "$build_dir" \
  -o "$build_dir/DropyCoreTests" \
  "$repo_dir/Tests/LocalGeometryCheck.swift"
"$build_dir/DropyCoreTests"

swiftc -swift-version 6 -I "$build_dir" -L "$build_dir" -lDropyCore \
  -Xlinker -rpath -Xlinker "$build_dir" \
  -o "$build_dir/PlacementJournalTests" \
  "$repo_dir/Tests/LocalPlacementJournalCheck.swift" \
  "$repo_dir/Sources/Dropy/PlacementJournal.swift" \
  "$repo_dir/Sources/Dropy/PlacementRecovery.swift" \
  "$repo_dir/Sources/Dropy/NotificationObservation.swift" \
  "$repo_dir/Sources/Dropy/WindowPlacer.swift" \
  "$repo_dir/Sources/Dropy/WindowCatalog.swift"
"$build_dir/PlacementJournalTests"

# AppKit-level regression checks for the overlay panel (no window is shown).
swiftc -swift-version 6 -I "$build_dir" -L "$build_dir" -lDropyCore \
  -Xlinker -rpath -Xlinker "$build_dir" -o "$build_dir/UpdateChecks" \
  "$repo_dir/Tests/LocalUpdateCheck.swift" "$repo_dir/Sources/Dropy/UpdateChecker.swift"
"$build_dir/UpdateChecks"

# Registration ownership and teardown, without installing input hooks or showing UI.
swiftc -swift-version 6 -o "$build_dir/ResourceLifetimeChecks" \
  "$repo_dir/Tests/LocalResourceLifetimeCheck.swift" \
  "$repo_dir/Sources/Dropy/NotificationObservation.swift" "$repo_dir/Sources/Dropy/MainThreadCleanup.swift" \
  "$repo_dir/Sources/Dropy/RepeatingTimer.swift"
"$build_dir/ResourceLifetimeChecks"

swiftc -swift-version 6 -o "$build_dir/HotKeyLifetimeChecks" \
  "$repo_dir/Tests/LocalHotKeyLifetimeCheck.swift" \
  "$repo_dir/Sources/Dropy/GlobalHotKey.swift" "$repo_dir/Sources/Dropy/MainThreadCleanup.swift"
"$build_dir/HotKeyLifetimeChecks"

swiftc -swift-version 6 -o "$build_dir/NativeRegistrationChecks" \
  "$repo_dir/Tests/LocalNativeRegistrationCheck.swift" \
  "$repo_dir/Sources/Dropy/EventTapRegistration.swift" "$repo_dir/Sources/Dropy/AccessibilityObservation.swift" \
  "$repo_dir/Sources/Dropy/MainThreadCleanup.swift"
"$build_dir/NativeRegistrationChecks"

swiftc -swift-version 6 -o "$build_dir/OnboardingChecks" \
  "$repo_dir/Tests/LocalOnboardingCheck.swift" "$repo_dir/Sources/Dropy/OnboardingProgress.swift"
"$build_dir/OnboardingChecks"

swiftc -swift-version 6 -o "$build_dir/OverlayPanelChecks" \
  "$repo_dir/Tests/LocalOverlayPanelCheck.swift" "$repo_dir/Sources/Dropy/OverlayPanel.swift"
"$build_dir/OverlayPanelChecks"

swiftc -swift-version 6 -I "$build_dir" -L "$build_dir" -lDropyCore \
  -Xlinker -rpath -Xlinker "$build_dir" -o "$build_dir/WorkspaceChecks" \
  "$repo_dir/Tests/LocalWorkspaceCheck.swift" "$repo_dir/Sources/Dropy/OverlayWorkspaceView.swift" \
  "$repo_dir/Sources/Dropy/DropyAppearance.swift"
"$build_dir/WorkspaceChecks"

# Deterministic close/reopen, interrupted adoption and Live-to-preview ownership.
swiftc -swift-version 6 -o "$build_dir/WindowSessionChecks" \
  "$repo_dir/Tests/LocalWindowSessionCheck.swift" "$repo_dir/Sources/Dropy/WindowSessionQueue.swift"
"$build_dir/WindowSessionChecks"

# The production Live caster with controlled IO (no recording request).
swiftc -swift-version 6 -I "$build_dir" -L "$build_dir" -lDropyCore \
  -Xlinker -rpath -Xlinker "$build_dir" -o "$build_dir/LiveCasterChecks" \
  "$repo_dir/Tests/LocalLiveCasterCheck.swift" "$repo_dir/Sources/Dropy/LiveCaster.swift"
"$build_dir/LiveCasterChecks"


# The animation command line, in a throwaway animations folder: every built-in style and
# example checks clean, a new file round-trips, a broken one fails, and the repository's
# format guide matches the one Dropy writes (regenerate with `bun run animation:docs`).
swiftc -swift-version 6 -I "$build_dir" -L "$build_dir" -lDropyCore \
  -Xlinker -rpath -Xlinker "$build_dir" -o "$build_dir/AnimationLibraryChecks" \
  "$repo_dir/Tests/LocalAnimationLibraryCheck.swift" "$repo_dir/Sources/Dropy/AnimationLibrary.swift" \
  "$repo_dir/Sources/Dropy/AnimationFolderWatcher.swift" "$repo_dir/Sources/Dropy/MainThreadCleanup.swift"
"$build_dir/AnimationLibraryChecks"

# The editing model is independent of its window and can exercise autosave and
# external-file changes without showing UI or starting a folder watcher.
swiftc -swift-version 6 -I "$build_dir" -L "$build_dir" -lDropyCore \
  -Xlinker -rpath -Xlinker "$build_dir" -o "$build_dir/AnimationStudioChecks" \
  "$repo_dir/Tests/LocalAnimationStudioCheck.swift" "$repo_dir/Sources/Dropy/AnimationStudio.swift" \
  "$repo_dir/Sources/Dropy/AnimationLibrary.swift" "$repo_dir/Sources/Dropy/AnimationFolderWatcher.swift" \
  "$repo_dir/Sources/Dropy/MainThreadCleanup.swift"
"$build_dir/AnimationStudioChecks"

app_binary="$build_dir/Dropy.app/Contents/MacOS/Dropy"
animations_dir="$(mktemp -d)"
export DROPY_ANIMATIONS_FOLDER="$animations_dir"
for name in rapid balanced smooth springy elastic-drop snap float pop jelly curtain; do
  "$app_binary" animation check "$name" >/dev/null || { print -u2 "animation check $name failed"; exit 1; }
done
"$app_binary" animation new "Check Drop" --from springy >/dev/null
"$app_binary" animation check check-drop >/dev/null
# Blank names must fail before saving, whether supplied to new or import.
share_code=$("$app_binary" animation code check-drop)
if "$app_binary" animation new '   ' >"$animations_dir/name-check.txt" 2>&1; then
  print -u2 "a blank name created an animation"; exit 1
fi
if "$app_binary" animation import "$share_code" --name '   ' >"$animations_dir/name-check.txt" 2>&1; then
  print -u2 "a blank import name created an animation"; exit 1
fi
[[ ! -e "$animations_dir/animation.json" ]] || { print -u2 "a blank name wrote a file"; exit 1; }
"$app_binary" animation import "$share_code" --name '  Imported Draft  ' >/dev/null
"$app_binary" animation check imported-draft >/dev/null
"$app_binary" animation render check-drop --out "$animations_dir/check.png" >/dev/null
[[ -s "$animations_dir/check.png" ]] || { print -u2 "animation render wrote nothing"; exit 1; }
# Option values are never animation targets, and malformed creation arguments
# must fail rather than writing an animation from an unintended default style.
"$app_binary" animation render --out "$animations_dir/options-first.png" check-drop >/dev/null
[[ -s "$animations_dir/options-first.png" ]] || { print -u2 "options-first render failed"; exit 1; }
if "$app_binary" animation new "Missing Source" --from >"$animations_dir/argument-check.txt" 2>&1; then
  print -u2 "a missing --from value created an animation"; exit 1
fi
[[ ! -e "$animations_dir/missing-source.json" ]] || { print -u2 "malformed arguments wrote a file"; exit 1; }
if "$app_binary" animation new "Unknown Option" --typo >"$animations_dir/argument-check.txt" 2>&1; then
  print -u2 "an unknown option created an animation"; exit 1
fi
[[ ! -e "$animations_dir/unknown-option.json" ]] || { print -u2 "an unknown option wrote a file"; exit 1; }
# An explicit missing path cannot silently select a same-named built-in or
# library file. These failures happen before playback IPC or preference writes.
for verb in check code render watch use; do
  for target in "$animations_dir/missing/balanced.json" "$animations_dir/missing/check-drop.json"; do
    if "$app_binary" animation "$verb" "$target" >"$animations_dir/path-check.txt" 2>&1; then
      print -u2 "animation $verb substituted a missing explicit path"; exit 1
    fi
  done
done
if "$app_binary" animation check balanced.json >"$animations_dir/path-check.txt" 2>&1; then
  print -u2 "a missing JSON filename selected a built-in style"; exit 1
fi
if "$app_binary" animation new "Missing Path Source" --from "$animations_dir/missing/balanced.json" >"$animations_dir/path-check.txt" 2>&1; then
  print -u2 "a missing --from path selected a built-in style"; exit 1
fi
[[ ! -e "$animations_dir/missing-path-source.json" ]] || { print -u2 "a missing source path created a file"; exit 1; }
"$app_binary" animation check "$animations_dir/check-drop.json" >/dev/null
"$app_binary" animation check check-drop.json >/dev/null
cp "$animations_dir/check-drop.json" "$animations_dir/balanced.v2.json"
"$app_binary" animation check balanced.v2 | grep -q '^balanced.v2.json: valid'
"$app_binary" animation check balanced.v2.JSON | grep -q '^balanced.v2.json: valid'
if "$app_binary" animation check balanced.missing >"$animations_dir/path-check.txt" 2>&1; then
  print -u2 "an unknown dotted ID selected a built-in style"; exit 1
fi
if "$app_binary" animation watch balanced.v2 --slow nan >"$animations_dir/path-check.txt" 2>&1; then
  print -u2 "watch accepted an invalid slowdown"; exit 1
fi
grep -q 'finite number' "$animations_dir/path-check.txt" || { print -u2 "watch did not find the dotted ID"; exit 1; }
print '{ "open": 1 }' > "$animations_dir/broken.json"
if "$app_binary" animation check broken >/dev/null 2>&1; then print -u2 "a broken animation passed its check"; exit 1; fi
print '{ "dropyAnimation": 1e100 }' > "$animations_dir/oversized-version.json"
if "$app_binary" animation check oversized-version >"$animations_dir/version-check.txt" 2>&1; then
  print -u2 "an oversized format version passed its check"; exit 1
fi
grep -q 'newer Dropy' "$animations_dir/version-check.txt" || { print -u2 "an oversized version was not diagnosed"; exit 1; }
for verb in play watch; do
  for slow in nan inf -inf nope; do
    if "$app_binary" animation "$verb" check-drop --slow "$slow" >"$animations_dir/slow-check.txt" 2>&1; then
      print -u2 "animation $verb accepted --slow $slow"; exit 1
    fi
    grep -q 'finite number' "$animations_dir/slow-check.txt" || { print -u2 "--slow $slow was not diagnosed"; exit 1; }
  done
done
[[ -f "$animations_dir/README.md" && -f "$animations_dir/AGENTS.md" && -f "$animations_dir/Examples/pop.json" ]] \
  || { print -u2 "the animations folder was not prepared"; exit 1; }
"$app_binary" animation docs --generic | diff -q - "$repo_dir/docs/ANIMATIONS.md" >/dev/null \
  || { print -u2 "docs/ANIMATIONS.md is out of date: run bun run animation:docs"; exit 1; }
unset DROPY_ANIMATIONS_FOLDER
rm -rf "$animations_dir"
print "Animation command checks passed"

# Desktop-session lock and preference recovery (throwaway lock and preferences domain).
"$repo_dir/Tests/LocalDeviceSessionCheck.zsh"

# Drawable retries and racing callbacks must produce one final frame outcome.
swiftc -swift-version 6 -I "$build_dir" -L "$build_dir" -lDropyCore \
  -Xlinker -rpath -Xlinker "$build_dir" -o "$build_dir/FrameStampChecks" \
  "$repo_dir/Tests/LocalFrameStampCheck.swift" "$repo_dir/Sources/Dropy/CaptureMetricsRecorder.swift"
"$build_dir/FrameStampChecks"

# Isolation of third-party apps under test (throwaway tree; no app is launched).
"$repo_dir/Tests/LocalAppIsolationCheck.zsh"

# Opt-in benchmark IPC: real notification/reply and malformed command rejection, no UI.
swiftc -swift-version 6 -o "$build_dir/BenchmarkControlChecks" \
  "$repo_dir/Tests/LocalBenchmarkControlCheck.swift" "$repo_dir/Sources/Dropy/BenchmarkControl.swift" \
  "$repo_dir/Sources/Dropy/NotificationObservation.swift"
"$build_dir/BenchmarkControlChecks"
