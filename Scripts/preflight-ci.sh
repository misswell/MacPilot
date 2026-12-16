#!/bin/bash
# preflight-ci.sh — run every locally reproducible CI gate before pushing or tagging.
#
# Mirrors the checks from .github/workflows/regression-gate.yml,
# .github/workflows/build.yml (non-signed build job),
# .github/workflows/pilotnest.yml and the release-gate script tests.
#
# What cannot be proven locally:
#   * GitHub runner allocation / outage (e.g. macos-15 cancelled before starting)
#   * the exact macos-15 / macos-26 runner images and CI Xcode 26.3
#   * importing release secrets and Apple notarization in release-common.yml
# Those still run on GitHub; this script removes every code failure it can.
#
# Usage:
#   bash Scripts/preflight-ci.sh                  # all local CI gates
#   bash Scripts/preflight-ci.sh --skip-ios       # skip PilotNest simulator/archive
#   bash Scripts/preflight-ci.sh --skip-build     # skip packaging the app bundle
#   bash Scripts/preflight-ci.sh --skip-full      # skip the full safe regression suite
#   bash Scripts/preflight-ci.sh --list           # show stages

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SKIP_REGRESSION=0
SKIP_BUILD=0
SKIP_IOS=0
LIST_ONLY=0

# Keep in sync with the "Run tests" step in .github/workflows/build.yml.
MACOS_BUILD_TEST_FILTER='AppLifecycleTests|MonitorMenu|UpdateChannelTests|SoftwareUpdateTests|UpdateArchiveDownloaderTests|ReleaseCatalogServiceTests|CarbonHotKeyRoutingTests|SigningRequirementTests|ScreenRecordingTests|Awake|ClosedLid|SleepDisabledPlannerTests|BLEIdentity|ConfigurationSchemaContractTests|BLEUnlockPerformanceTests|BLEManualLockSuppressionTests|BLEAdvertisementLivenessTests|BLERediscoveryTests|BLEMonitoringRestorationTests|RemoteBLEBackoffTests|LocalNetworkSessionDiagnosisTests|RemoteBonjourPublisherTests|ScreenControlSafetyTests|RemoteNavigationControlTests|Clipboard|SecondarySelectionRegressionTests|RemoteControlAppStoreInfoTests|ProximityGATTLocalizationTests|UUControllerRowParserTests|UUSessionUncertaintyTests|DisplayControl|DisplayTopology|DisplayRemoteLease|DisplayRecoveryJournal|DisplayRecoveryClientTests|DisplayRecoveryPreparationTests|DisplayRecoveryEventHandlerTests|DisplayPowerTests|DisplayBlankRecoveryTests|MenuBarStatusItemVisibilityTests|MenuBarMenuSessionTests|MenuBarOwnedMenuTests|DisplayControlMenuTests|DisplayOperationStoreTests|KeyboardBacklightTests|BLEReversePresenceTests|LocalPortCloseServiceTests|LocalPortsModelTests|MainWindowOpenerTests|MainWindowContentStateTests|AppPresenceTests'

for arg in "$@"; do
  case "$arg" in
    --skip-full|--skip-regression) SKIP_REGRESSION=1 ;;
    --skip-build) SKIP_BUILD=1 ;;
    --skip-ios) SKIP_IOS=1 ;;
    --list) LIST_ONLY=1 ;;
    -h|--help)
      grep '^#' "$0" | sed 's/^# \{0,1\}//' | head -22
      exit 0
      ;;
    *)
      echo "unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

if [[ $LIST_ONLY -eq 1 ]]; then
  cat <<'EOF'
Stages:
  1. Release gate scripts (Tests/Release/*.py)
  2. Regression Gate full safe suite (Scripts/run-regressions.sh --force-full)
  3. Build macOS app job tests (build.yml filters + protocol package + Quick Search)
  4. Package MacPilot.app, verify signature and designated requirement
  5. Build PilotNest: xcodegen, simulator unit tests, unsigned release archive
EOF
  exit 0
fi

step() {
  local name="$1"
  shift
  echo
  echo "==> $name"
  echo "    $ $(printf '%q ' "$@")"
  "$@"
}

echo "MacPilot CI preflight"
echo "workspace: $ROOT"
echo "host:      $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(xcodebuild -version | head -1)"
echo "commit:    $(git rev-parse --short HEAD) $(git status --porcelain | wc -l | tr -d ' ') dirty file(s)"

step "Release gate script tests" python3 Tests/Release/release-gate-tests.py
step "Stapler retry script tests" python3 Tests/Release/stapler-retry-tests.py

if [[ $SKIP_REGRESSION -eq 0 ]]; then
  step "Regression Gate (full safe suite)" bash Scripts/run-regressions.sh --force-full
else
  echo "==> Skipping full regression suite (--skip-full)"
fi

step "Build macOS app job: main test filter" swift test --no-parallel --filter "$MACOS_BUILD_TEST_FILTER"
step "Build macOS app job: menu-bar lifecycle tests" swift test --no-parallel --filter 'MenuBarDisplayControllerTests'
step "Build macOS app job: remote protocol package" swift test --no-parallel --package-path Packages/MacPilotRemoteProtocol --filter 'ProximityGATT|ReversePresence'
step "Build macOS app job: Quick Search" swift test --no-parallel --filter 'QuickSearch|ConfigStoreTests'

if [[ $SKIP_BUILD -eq 0 ]]; then
  PREFLIGHT_OUT="$(mktemp -d "${TMPDIR:-/tmp}/macpilot-preflight.XXXXXX")"
  trap 'rm -rf "$PREFLIGHT_OUT"' EXIT
  step "Package app bundle (ad-hoc/development signing allowed)" \
    env MACPILOT_ALLOW_UNSTABLE_SIGNING=1 MACPILOT_OUTPUT_DIR="$PREFLIGHT_OUT" ./Scripts/build-app.sh
  step "Verify app signature" codesign --verify --deep --strict "$PREFLIGHT_OUT/MacPilot.app"
  step "Verify designated requirement" ./Scripts/verify-signing-requirement.sh "$PREFLIGHT_OUT/MacPilot.app" com.misswell.macpilot
else
  echo "==> Skipping app packaging (--skip-build)"
fi

if [[ $SKIP_IOS -eq 0 ]]; then
  if ! command -v xcodegen >/dev/null; then
    echo "FAIL: xcodegen is required for the PilotNest CI job (brew install xcodegen)." >&2
    exit 3
  fi
  step "PilotNest: generate Xcode project" bash -c 'cd iOS/MacPilotRemote && xcodegen generate'

  # Prefer the runtime matching this Xcode's simulator SDK (e.g. iOS 26.5 for
  # Xcode 26.6). A newer beta runtime installed separately can hang the test
  # runner before it connects. Override with PILOTNEST_IOS_RUNTIME if needed.
  IOS_SDK_VERSION="$(xcrun --sdk iphonesimulator --show-sdk-version)"
  IOS_RUNTIME="${PILOTNEST_IOS_RUNTIME:-$(xcrun simctl list runtimes -j | python3 -c '
import json, sys
rows = [r for r in json.load(sys.stdin)["runtimes"]
        if r.get("isAvailable") and ".iOS-" in r["identifier"]]
if not rows:
    raise SystemExit("No installed iOS runtime is available")
sdk = sys.argv[1]
for r in rows:
    if r.get("version") == sdk:
        print(r["identifier"])
        raise SystemExit
print(max(rows, key=lambda r: tuple(map(int, r["version"].split("."))))["identifier"])
' "$IOS_SDK_VERSION")}"
  SIM_NAME="PilotNest Preflight $$"
  PILOTNEST_SIM="$(xcrun simctl create "$SIM_NAME" "iPhone 16 Pro" "$IOS_RUNTIME")"
  PILOTNEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/pilotnest-preflight.XXXXXX")"
  cleanup_pilotnest() {
    xcrun simctl shutdown "$PILOTNEST_SIM" >/dev/null 2>&1 || true
    xcrun simctl delete "$PILOTNEST_SIM" >/dev/null 2>&1 || true
    rm -rf "$PILOTNEST_TMP"
  }
  trap 'cleanup_pilotnest; rm -rf "${PREFLIGHT_OUT:-}"' EXIT

  # Boot explicitly and wait for boot completion. Starting xcodebuild on a
  # brand-new device while it is still in the creation state can leave the
  # test runner waiting forever for the simulator connection.
  step "PilotNest: boot simulator" bash -c 'xcrun simctl boot "$0" || true; xcrun simctl bootstatus "$0" -b' "$PILOTNEST_SIM"
  step "PilotNest: simulator unit tests" \
    bash -c 'cd iOS/MacPilotRemote && xcodebuild test -project MacPilotRemote.xcodeproj -scheme MacPilotRemote -destination "platform=iOS Simulator,id=$0" -parallel-testing-enabled NO -derivedDataPath "$1/DerivedData" -resultBundlePath "$1/PilotNestTests.xcresult" -quiet' \
    "$PILOTNEST_SIM" "$PILOTNEST_TMP"
  step "PilotNest: unsigned release archive with warnings as errors" \
    bash -c 'cd iOS/MacPilotRemote && xcodebuild archive -project MacPilotRemote.xcodeproj -scheme MacPilotRemote -configuration Release -destination "generic/platform=iOS" -archivePath "$0/PilotNest.xcarchive" -derivedDataPath "$0/DerivedData" CODE_SIGNING_ALLOWED=NO OTHER_SWIFT_FLAGS="\$(inherited) -warnings-as-errors" -quiet' \
    "$PILOTNEST_TMP"
else
  echo "==> Skipping PilotNest CI job (--skip-ios)"
fi

echo
echo "==> ALL LOCAL CI PREFLIGHT GATES PASSED"
