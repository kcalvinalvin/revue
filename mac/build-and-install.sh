#!/usr/bin/env bash
# Stage 1 MacBook Pro M1 build, sign, install, and timing script (Experiment A1).
# Runs on macOS Tahoe 26.6+ with Xcode 27 and xcodegen installed.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/ios/RevueApp"
CORE_DIR="$ROOT/ios/Packages/RevueCore"
DERIVED="$ROOT/ios/DerivedData"

DEVICE_UDID=""
TEAM_ID="${REVUE_TEAM_ID:-}"
RUN_UITEST=0
MODE="simulator"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --device)
      DEVICE_UDID="$2"
      MODE="device"
      shift 2
      ;;
    --team)
      TEAM_ID="$2"
      shift 2
      ;;
    --ui-test)
      RUN_UITEST=1
      shift
      ;;
    --simulator)
      MODE="simulator"
      shift
      ;;
    *)
      echo "usage: $0 [--simulator | --device <UDID> --team <TEAM_ID>] [--ui-test]" >&2
      exit 2
      ;;
  esac
done

T_START=$(date +%s)

echo "==> 1. Running pure-Swift RevueCore tests on macOS..."
(cd "$CORE_DIR" && swift test)

echo "==> 2. Generating Xcode project with XcodeGen..."
(cd "$APP_DIR" && xcodegen generate)

T_BUILD_START=$(date +%s)
if [[ "$MODE" == "device" ]]; then
  if [[ -z "$DEVICE_UDID" || -z "$TEAM_ID" ]]; then
    echo "error: --device <UDID> and --team <TEAM_ID> (or REVUE_TEAM_ID) are required for physical iPad builds" >&2
    exit 1
  fi
  echo "==> 3. Building RevueApp for physical iPad ($DEVICE_UDID)..."
  xcodebuild \
    -project "$APP_DIR/Revue.xcodeproj" \
    -scheme RevueApp \
    -configuration Debug \
    -destination "id=$DEVICE_UDID" \
    -derivedDataPath "$DERIVED" \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    -allowProvisioningUpdates \
    build

  APP_BUNDLE="$DERIVED/Build/Products/Debug-iphoneos/Revue.app"
  echo "==> 4. Installing over Wi-Fi/USB via devicectl..."
  xcrun devicectl device install app --device "$DEVICE_UDID" "$APP_BUNDLE"
  echo "==> 5. Launching on iPad..."
  xcrun devicectl device process launch --device "$DEVICE_UDID" info.kcalvinalvin.revue.bench

  if [[ "$RUN_UITEST" -eq 1 ]]; then
    echo "==> 6. Running Experiment A1 XCUITest (tap + screenshot)..."
    RESULT_BUNDLE="$DERIVED/A1-UITest-$(date +%Y%m%d-%H%M%S).xcresult"
    xcodebuild \
      -project "$APP_DIR/Revue.xcodeproj" \
      -scheme RevueApp \
      -destination "id=$DEVICE_UDID" \
      -derivedDataPath "$DERIVED" \
      -resultBundlePath "$RESULT_BUNDLE" \
      DEVELOPMENT_TEAM="$TEAM_ID" \
      -allowProvisioningUpdates \
      -only-testing:RevueUITests/RevueUITests/testStage1TapAndScreenshot \
      test
    echo "UI test result bundle: $RESULT_BUNDLE"
  fi
else
  SIM_NAME="${REVUE_SIM_NAME:-iPad mini (A20 Pro)}"
  echo "==> 3. Building RevueApp for Simulator ($SIM_NAME)..."
  xcodebuild \
    -project "$APP_DIR/Revue.xcodeproj" \
    -scheme RevueApp \
    -configuration Debug \
    -destination "platform=iOS Simulator,name=$SIM_NAME" \
    -derivedDataPath "$DERIVED" \
    build

  if [[ "$RUN_UITEST" -eq 1 ]]; then
    echo "==> 4. Running RevueUITests on Simulator..."
    xcodebuild \
      -project "$APP_DIR/Revue.xcodeproj" \
      -scheme RevueApp \
      -destination "platform=iOS Simulator,name=$SIM_NAME" \
      -derivedDataPath "$DERIVED" \
      -only-testing:RevueUITests/RevueUITests/testStage1TapAndScreenshot \
      test
  fi
fi

T_END=$(date +%s)
echo "========================================"
echo "A1 Timing ($MODE): total=$((T_END - T_START))s, build+install=$((T_END - T_BUILD_START))s"
echo "========================================"
