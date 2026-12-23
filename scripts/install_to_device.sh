#!/usr/bin/env bash
# Pull, sign, build, verify, and install GestaltX (+ embedded GestaltXShare)
# onto a paired iOS device (default: "iPhone Duo") using local Xcode signing.
#
# Designed to run on macOS (Bash 3.2 compatible) without modifying tracked
# files in the repository.
#
# Usage:
#   ./scripts/install_to_device.sh [options]
#
# Options:
#   --device <name|udid>         Target device name, marketing name, CoreDevice ID,
#                                or hardware UDID (env: DEVICE_NAME, default: "iPhone Duo")
#   --team <TEAM_ID>             10-character Apple Developer Team ID
#                                (env: DEVELOPMENT_TEAM, default: auto-detect)
#   --bundle-id <id>             Host app bundle identifier
#                                (env: BUNDLE_ID, default: com.<team_lower>.gestaltx)
#   --app-group <group>          Shared App Group identifier for app + ShareExtension
#                                (env: APP_GROUP, default: group.<bundle_id>)
#   --configuration <cfg>        Release or Debug (env: CONFIGURATION, default: Release)
#   --siri                       Require com.apple.developer.siri entitlement on host app
#   --no-siri                    Do not include com.apple.developer.siri entitlement
#                                (default: auto — try Siri, fall back on provisioning error)
#   --pull-upstream              Also fast-forward pull from huamidev/GestaltX main
#   --no-pull                    Skip git pull before building
#   --rebuild-native             Force rebuilding GXDeviceConsole.xcframework
#   --no-launch                  Install without launching the app
#   -h, --help                   Show this help text and exit
set -euo pipefail

# Prepend common toolchain locations for non-login shells on macOS.
for _dir in "$HOME/.cargo/bin" "/opt/homebrew/bin" "/usr/local/bin"; do
  if [[ -d "$_dir" ]]; then
    case ":$PATH:" in
      *":$_dir:"*) ;;
      *) PATH="$_dir:$PATH" ;;
    esac
  fi
done
export PATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

DEVICE_NAME="${DEVICE_NAME:-iPhone Duo}"
TEAM_ID="${DEVELOPMENT_TEAM:-}"
BUNDLE_ID="${BUNDLE_ID:-}"
APP_GROUP="${APP_GROUP:-}"
CONFIGURATION="${CONFIGURATION:-Release}"
SIRI_MODE="auto"
PULL_UPSTREAM=0
NO_PULL=0
REBUILD_NATIVE=0
NO_LAUNCH=0

usage() {
  cat <<'EOF'
Usage: ./scripts/install_to_device.sh [options]

Pull, sign, build, verify, and install GestaltX (+ GestaltXShare.appex) onto a
paired iOS device via Xcode Automatic Signing and devicectl.

Options:
  --device <name|udid>    Target device name or UDID (env: DEVICE_NAME, default: "iPhone Duo")
  --team <TEAM_ID>        10-character Apple Developer Team ID (env: DEVELOPMENT_TEAM)
  --bundle-id <id>        Host app bundle ID (env: BUNDLE_ID, default: com.<team_lower>.gestaltx)
  --app-group <group>     Shared App Group ID (env: APP_GROUP, default: group.<bundle_id>)
  --configuration <cfg>   Build configuration: Release or Debug (default: Release)
  --siri                  Require com.apple.developer.siri on the host app
  --no-siri               Skip com.apple.developer.siri (App Group only)
  --pull-upstream         Also pull https://github.com/huamidev/GestaltX.git main (--ff-only)
  --no-pull               Skip git pull
  --rebuild-native        Force rebuilding Native/DeviceConsole/build/GXDeviceConsole.xcframework
  --no-launch             Install without launching the app afterward
  -h, --help              Show this help message and exit

Environment overrides:
  DEVICE_NAME, DEVELOPMENT_TEAM, BUNDLE_ID, APP_GROUP, CONFIGURATION
EOF
}

die() {
  echo "error: $*" >&2
  exit 1
}

require_value() {
  local opt="$1"
  local remaining="$2"
  if [[ "$remaining" -lt 2 ]]; then
    die "option '$opt' requires a value"
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --device)
      require_value "$1" "$#"
      DEVICE_NAME="$2"
      shift 2
      ;;
    --team)
      require_value "$1" "$#"
      TEAM_ID="$2"
      shift 2
      ;;
    --bundle-id)
      require_value "$1" "$#"
      BUNDLE_ID="$2"
      shift 2
      ;;
    --app-group)
      require_value "$1" "$#"
      APP_GROUP="$2"
      shift 2
      ;;
    --configuration)
      require_value "$1" "$#"
      CONFIGURATION="$2"
      shift 2
      ;;
    --siri)
      SIRI_MODE="on"
      shift
      ;;
    --no-siri)
      SIRI_MODE="off"
      shift
      ;;
    --pull-upstream)
      PULL_UPSTREAM=1
      shift
      ;;
    --no-pull)
      NO_PULL=1
      shift
      ;;
    --rebuild-native)
      REBUILD_NATIVE=1
      shift
      ;;
    --no-launch)
      NO_LAUNCH=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1 (run with --help for usage)"
      ;;
  esac
done

case "$CONFIGURATION" in
  Release|Debug) ;;
  *) die "--configuration must be 'Release' or 'Debug', got: $CONFIGURATION" ;;
esac

# Cleanup state initialized before registering the EXIT trap (Bash 3.2 + set -u).
TMP_DIR=""
TMP_PROJ=""
BUILD_DATE_FILE="$ROOT/GestaltX/BuildDate.txt"
BUILD_DATE_BACKUP=""
BUILD_DATE_EXISTED=0

cleanup() {
  if [[ -n "$BUILD_DATE_BACKUP" ]]; then
    if [[ "$BUILD_DATE_EXISTED" -eq 1 && -f "$BUILD_DATE_BACKUP" ]]; then
      cp -p "$BUILD_DATE_BACKUP" "$BUILD_DATE_FILE" 2>/dev/null || true
    elif [[ "$BUILD_DATE_EXISTED" -eq 0 && -f "$BUILD_DATE_FILE" ]]; then
      rm -f "$BUILD_DATE_FILE" 2>/dev/null || true
    fi
  fi
  if [[ -n "$TMP_PROJ" && -d "$TMP_PROJ" ]]; then
    rm -rf "$TMP_PROJ" 2>/dev/null || true
  fi
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR" 2>/dev/null || true
  fi
  if [[ -d "$ROOT/.signing" ]]; then
    rmdir "$ROOT/.signing" 2>/dev/null || true
  fi
}
trap cleanup EXIT

cd "$ROOT"

# --- 1. macOS & toolchain preflight ---
if [[ "$(uname -s)" != "Darwin" ]]; then
  die "this script must be run on macOS with Xcode and your paired iOS device connected."
fi

if command -v xcode-select >/dev/null 2>&1; then
  _sel_dir="$(xcode-select -p 2>/dev/null || true)"
  if [[ "$_sel_dir" == "/Library/Developer/CommandLineTools" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
    echo "==> Using Xcode developer directory: $DEVELOPER_DIR"
  fi
fi

for _tool in xcodebuild xcrun codesign security python3; do
  if ! command -v "$_tool" >/dev/null 2>&1; then
    die "required tool '$_tool' not found. Install Xcode and Command Line Tools (xcode-select --install)."
  fi
done

if ! xcrun devicectl --help >/dev/null 2>&1; then
  die "'xcrun devicectl' is unavailable. Install Xcode 15+ and run 'sudo xcode-select -s /Applications/Xcode.app/Contents/Developer'."
fi

# --- 2. Pull latest source ---
if [[ "$NO_PULL" -eq 0 ]]; then
  if git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
    echo "==> Pulling latest changes from tracking branch (--ff-only)"
    git pull --ff-only
  else
    echo "==> No upstream tracking branch configured; skipping origin git pull"
  fi
  if [[ "$PULL_UPSTREAM" -eq 1 ]]; then
    echo "==> Pulling latest changes from https://github.com/huamidev/GestaltX.git main (--ff-only)"
    git pull --ff-only https://github.com/huamidev/GestaltX.git main
  fi
else
  echo "==> Skipping git pull (--no-pull)"
fi

# --- 3. Detect / validate Apple Developer Team ID & identifiers ---
if [[ -z "$TEAM_ID" ]]; then
  echo "==> Auto-detecting Apple Developer Team ID from Keychain / Xcode"
  _team_out="$(python3 - <<'PY_TEAM'
import re
import subprocess
import sys

def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True)

OU_RE = re.compile(r"(?:^|[,/\s])OU\s*=\s*([A-Z0-9]{10})(?=$|[,/\s])")
HASH_RE = re.compile(r"^\s*\d+\)\s+([0-9A-Fa-f]{40})\s+", re.M)
FP_RE = re.compile(r"Fingerprint=([0-9A-Fa-f:]+)", re.I)

def extract_ou(subject_text):
    m = OU_RE.search(subject_text)
    return m.group(1) if m else None

ident_res = run(["security", "find-identity", "-v", "-p", "codesigning"])
valid_hashes = set(h.upper() for h in HASH_RE.findall(ident_res.stdout or ""))

teams = set()
for label in ("Apple Development", "iPhone Developer"):
    cert_res = run(["security", "find-certificate", "-a", "-c", label, "-p"])
    pem_data = cert_res.stdout or ""
    blocks = re.findall(
        r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----",
        pem_data,
        re.S,
    )
    for block in blocks:
        x509 = subprocess.run(
            ["openssl", "x509", "-noout", "-fingerprint", "-sha1", "-subject"],
            input=block,
            capture_output=True,
            text=True,
        )
        if x509.returncode != 0:
            continue
        out = x509.stdout or ""
        fp_m = FP_RE.search(out)
        if not fp_m:
            continue
        fp = fp_m.group(1).replace(":", "").upper()
        if valid_hashes and fp not in valid_hashes:
            continue
        if not valid_hashes:
            continue
        ou = extract_ou(out)
        if ou:
            teams.add(ou)

pref_res = run(["defaults", "read", "com.apple.dt.Xcode", "IDEProvisioningTeamManagerLastSelectedTeamID"])
last_selected = (pref_res.stdout or "").strip().upper()
if not re.match(r"^[A-Z0-9]{10}$", last_selected):
    last_selected = ""

if len(teams) == 1:
    print(next(iter(teams)))
elif len(teams) > 1:
    if last_selected and last_selected in teams:
        print(last_selected)
    else:
        print(
            "AMBIGUOUS:" + ",".join(sorted(teams)),
            file=sys.stderr,
        )
        sys.exit(2)
elif last_selected:
    print(last_selected)
else:
    print("NOT_FOUND", file=sys.stderr)
    sys.exit(3)
PY_TEAM
  )" || _team_rc=$?
  _team_rc="${_team_rc:-0}"
  if [[ "$_team_rc" -ne 0 ]]; then
    if [[ "$_team_rc" -eq 2 ]]; then
      die "multiple Apple Developer Team IDs found in Keychain. Re-run with --team <10-CHAR-TEAM-ID>."
    else
      die "could not auto-detect an Apple Developer Team ID. Sign in via Xcode -> Settings -> Accounts, or pass --team <10-CHAR-TEAM-ID>."
    fi
  fi
  TEAM_ID="$_team_out"
fi

TEAM_ID="$(printf '%s' "$TEAM_ID" | tr '[:lower:]' '[:upper:]')"
if ! printf '%s\n' "$TEAM_ID" | grep -Eq '^[A-Z0-9]{10}$'; then
  die "invalid Team ID '$TEAM_ID' (expected 10 uppercase alphanumeric characters)."
fi

TEAM_LOWER="$(printf '%s' "$TEAM_ID" | tr '[:upper:]' '[:lower:]')"
if [[ -z "$BUNDLE_ID" ]]; then
  BUNDLE_ID="com.${TEAM_LOWER}.gestaltx"
fi
EXT_BUNDLE_ID="${BUNDLE_ID}.ShareExtension"
if [[ -z "$APP_GROUP" ]]; then
  APP_GROUP="group.${BUNDLE_ID}"
fi

echo "==> Team ID:        $TEAM_ID"
echo "==> Bundle ID:      $BUNDLE_ID"
echo "==> Extension ID:   $EXT_BUNDLE_ID"
echo "==> App Group:      $APP_GROUP"
echo "==> Configuration:  $CONFIGURATION"
echo "==> Target device:  $DEVICE_NAME"

# Create temporary workspace inside git-ignored .signing/
mkdir -p "$ROOT/.signing"
TMP_DIR="$ROOT/.signing/run-$$"
TMP_PROJ="$ROOT/.GestaltX-local.xcodeproj"
rm -rf "$TMP_DIR" "$TMP_PROJ"
mkdir -p "$TMP_DIR"

# --- 4. Discover target device via devicectl ---
echo "==> Looking up device '$DEVICE_NAME' via xcrun devicectl"
DEVICES_JSON="$TMP_DIR/devices.json"
xcrun devicectl list devices --json-output "$DEVICES_JSON" >/dev/null

_device_rc=0
_device_info="$(python3 - "$DEVICES_JSON" "$DEVICE_NAME" <<'PY_DEVICE'
import json
import sys

json_path, target = sys.argv[1], sys.argv[2].strip()
target_l = target.lower()

with open(json_path, "r", encoding="utf-8") as f:
    payload = json.load(f)

devices = payload.get("result", {}).get("devices", [])

EXCLUDED_PLATFORMS = {"macos", "watchos", "tvos", "visionos", "xros"}

def get_fields(dev):
    hw = dev.get("hardwareProperties") or {}
    props = dev.get("deviceProperties") or {}
    conn = dev.get("connectionProperties") or {}
    platform = str(hw.get("platform") or "").strip().lower()
    device_type = str(hw.get("deviceType") or "").strip().lower()
    identifier = str(dev.get("identifier") or "").strip()
    udid = str(hw.get("udid") or "").strip()
    name = str(props.get("name") or "").strip()
    marketing = str(hw.get("marketingName") or "").strip()
    os_ver = str(props.get("osVersionNumber") or "").strip()
    pairing = str(conn.get("pairingState") or "").strip().lower()
    transport = str(conn.get("transportType") or "").strip().lower()
    tunnel = str(conn.get("tunnelState") or "").strip().lower()
    return {
        "platform": platform,
        "device_type": device_type,
        "identifier": identifier,
        "udid": udid,
        "name": name,
        "marketing": marketing,
        "os_ver": os_ver,
        "pairing": pairing,
        "transport": transport,
        "tunnel": tunnel,
    }

def is_ios_device(info):
    if info["platform"] in EXCLUDED_PLATFORMS:
        return False
    if info["platform"] in ("ios", "ipados"):
        return True
    if "iphone" in info["device_type"] or "ipad" in info["device_type"]:
        return True
    if not info["platform"]:
        return True
    return False

def score(info):
    paired = 1 if info["pairing"] == "paired" else 0
    tunnel_connected = 1 if info["tunnel"] == "connected" else 0
    has_transport = 1 if info["transport"] else 0
    active_tunnel = 1 if info["tunnel"] and info["tunnel"] not in ("disconnected", "unavailable") else 0
    return (paired, tunnel_connected, has_transport, active_tunnel)

ios_devices = [info for info in (get_fields(d) for d in devices) if is_ios_device(info)]

exact = []
substr = []
for info in ios_devices:
    exact_keys = (info["identifier"], info["udid"], info["name"], info["marketing"])
    if any(k and k.lower() == target_l for k in exact_keys):
        exact.append(info)
    elif any(k and target_l in k.lower() for k in (info["name"], info["marketing"])):
        substr.append(info)

matches = exact if exact else substr
if not matches:
    print("Detected iOS/iPadOS devices:", file=sys.stderr)
    if not ios_devices:
        print("  (none)", file=sys.stderr)
    else:
        for info in ios_devices:
            label = info["name"] or info["marketing"] or "<unnamed>"
            model = f" ({info['marketing']})" if info["marketing"] and info["marketing"] != label else ""
            os_part = f" iOS {info['os_ver']}" if info["os_ver"] else ""
            state = info["pairing"] or "unknown"
            transport = info["transport"] or info["tunnel"] or "offline"
            print(f"  - {label}{model}{os_part} | id={info['identifier']} | udid={info['udid']} | {state}, {transport}", file=sys.stderr)
    sys.exit(1)

matches.sort(key=score, reverse=True)
best = matches[0]
if not best["identifier"] or not best["udid"]:
    print(f"Matched device '{best['name']}' is missing identifier or hardware UDID.", file=sys.stderr)
    sys.exit(2)

display = best["name"] or best["marketing"] or best["identifier"]
print(best["identifier"])
print(best["udid"])
print(display)
print(best["os_ver"])
PY_DEVICE
)" || _device_rc=$?

if [[ "$_device_rc" -ne 0 ]]; then
  echo "" >&2
  echo "Troubleshooting:" >&2
  echo "  1. Connect '$DEVICE_NAME' via USB (or ensure Wi-Fi sync/pairing is active)." >&2
  echo "  2. Unlock the device and tap 'Trust This Computer'." >&2
  echo "  3. Enable Developer Mode: Settings -> Privacy & Security -> Developer Mode." >&2
  echo "  4. Or pass --device <name|udid> using one of the devices listed above." >&2
  die "device '$DEVICE_NAME' not found."
fi

COREDEVICE_ID="$(printf '%s\n' "$_device_info" | sed -n '1p')"
HARDWARE_UDID="$(printf '%s\n' "$_device_info" | sed -n '2p')"
DISPLAY_NAME="$(printf '%s\n' "$_device_info" | sed -n '3p')"
OS_VERSION="$(printf '%s\n' "$_device_info" | sed -n '4p')"

echo "==> Found device:   $DISPLAY_NAME${OS_VERSION:+ (iOS $OS_VERSION)}"
echo "==> CoreDevice ID:  $COREDEVICE_ID"
echo "==> Hardware UDID:  $HARDWARE_UDID"

# --- 5. Build native GXDeviceConsole.xcframework (if needed) ---
XCFRAMEWORK="$ROOT/Native/DeviceConsole/build/GXDeviceConsole.xcframework"
if [[ "$REBUILD_NATIVE" -eq 1 || ! -d "$XCFRAMEWORK" ]]; then
  echo "==> Building native GXDeviceConsole.xcframework"
  if ! command -v cargo >/dev/null 2>&1 || ! command -v rustup >/dev/null 2>&1; then
    die "Rust (cargo/rustup) is required to build GXDeviceConsole.xcframework. Install via https://rustup.rs (or 'brew install rustup')."
  fi
  if ! command -v cmake >/dev/null 2>&1; then
    die "'cmake' is required by aws-lc. Install it with: brew install cmake"
  fi
  if [[ "$(uname -m)" == "x86_64" ]] && ! command -v nasm >/dev/null 2>&1; then
    die "'nasm' is required on x86_64 Macs. Install it with: brew install nasm"
  fi
  for _target in aarch64-apple-ios aarch64-apple-ios-sim; do
    if ! rustup target list --installed | grep -q "^${_target}$"; then
      echo "==> Installing Rust target: $_target"
      rustup target add "$_target"
    fi
  done
  "$ROOT/Native/DeviceConsole/build-xcframework.sh"
else
  echo "==> Using existing GXDeviceConsole.xcframework (pass --rebuild-native to rebuild)"
fi

# --- 6. Update BuildDate.txt (restored on exit) & generate localization catalog ---
BUILD_DATE_BACKUP="$TMP_DIR/BuildDate.txt.orig"
if [[ -f "$BUILD_DATE_FILE" ]]; then
  BUILD_DATE_EXISTED=1
  cp -p "$BUILD_DATE_FILE" "$BUILD_DATE_BACKUP"
fi
printf '%s' "$(date -u +%F)" > "$BUILD_DATE_FILE"

if [[ -f "$ROOT/scripts/generate_localization.py" ]]; then
  echo "==> Generating localization catalog"
  python3 "$ROOT/scripts/generate_localization.py"
fi

# --- 7. Generate per-target entitlements & temporary Xcode project copy ---
prepare_project() {
  local include_siri="$1"
  rm -rf "$TMP_PROJ"
  cp -R "$ROOT/GestaltX.xcodeproj" "$TMP_PROJ"

  python3 - "$TMP_PROJ/project.pbxproj" "$TMP_DIR" "$TEAM_ID" "$BUNDLE_ID" "$EXT_BUNDLE_ID" "$APP_GROUP" "$include_siri" <<'PY_PATCH'
import os
import plistlib
import re
import sys

pbxproj_path, tmp_dir, team_id, bundle_id, ext_bundle_id, app_group, include_siri_str = sys.argv[1:8]
include_siri = include_siri_str == "1"

def pbx_quote(value):
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'

app_ent_path = os.path.join(tmp_dir, "GestaltX.entitlements")
share_ent_path = os.path.join(tmp_dir, "GestaltXShare.entitlements")

app_ent = {
    "com.apple.security.application-groups": [app_group],
}
if include_siri:
    app_ent["com.apple.developer.siri"] = True

share_ent = {
    "com.apple.security.application-groups": [app_group],
}

with open(app_ent_path, "wb") as f:
    f.write(plistlib.dumps(app_ent, fmt=plistlib.FMT_XML))

with open(share_ent_path, "wb") as f:
    f.write(plistlib.dumps(share_ent, fmt=plistlib.FMT_XML))

with open(pbxproj_path, "r", encoding="utf-8") as f:
    text = f.read()

replacements = [
    ('DEVELOPMENT_TEAM = "";', f"DEVELOPMENT_TEAM = {team_id};", 6),
    ("PRODUCT_BUNDLE_IDENTIFIER = com.huami.gestultx;", f"PRODUCT_BUNDLE_IDENTIFIER = {pbx_quote(bundle_id)};", 2),
    ("PRODUCT_BUNDLE_IDENTIFIER = com.huami.gestultx.ShareExtension;", f"PRODUCT_BUNDLE_IDENTIFIER = {pbx_quote(ext_bundle_id)};", 2),
    ("CODE_SIGN_ENTITLEMENTS = GestaltX/GestaltX.entitlements;", f"CODE_SIGN_ENTITLEMENTS = {pbx_quote(app_ent_path)};", 2),
    ("CODE_SIGN_ENTITLEMENTS = ShareExtension/GestaltXShare.entitlements;", f"CODE_SIGN_ENTITLEMENTS = {pbx_quote(share_ent_path)};", 2),
]

for old, new, expected in replacements:
    count = text.count(old)
    if count != expected:
        raise SystemExit(
            f"Expected {expected} occurrence(s) of {old!r} in project.pbxproj, found {count}"
        )
    text = text.replace(old, new)

if include_siri:
    pattern = re.compile(
        r"(3657C2D8303730E800908AE2\s*=\s*\{.*?SystemCapabilities\s*=\s*\{\s*)(com\.apple\.ApplicationGroups\.iOS\s*=\s*\{\s*enabled\s*=\s*1;\s*\};)",
        re.S,
    )
    text, n = pattern.subn(
        r"\1\2\n\t\t\t\t\t\t\tcom.apple.Siri = {\n\t\t\t\t\t\t\t\tenabled = 1;\n\t\t\t\t\t\t\t};",
        text,
        count=1,
    )
    if n != 1:
        raise SystemExit(
            f"Expected 1 SystemCapabilities block for target 3657C2D8303730E800908AE2, found {n}"
        )

with open(pbxproj_path, "w", encoding="utf-8") as f:
    f.write(text)
PY_PATCH
}

run_xcodebuild() {
  local include_siri="$1"
  local build_log="$2"
  local label="App Group + Siri (hotd0g)"
  if [[ "$include_siri" -eq 0 ]]; then
    label="App Group only"
  fi
  echo "==> Building and signing GestaltX ($CONFIGURATION, $label)"
  prepare_project "$include_siri"
  if xcodebuild \
    -project "$TMP_PROJ" \
    -scheme GestaltX \
    -configuration "$CONFIGURATION" \
    -destination "platform=iOS,id=$HARDWARE_UDID" \
    -derivedDataPath "$ROOT/build/DerivedData" \
    -allowProvisioningUpdates \
    build 2>&1 | tee "$build_log"; then
    return 0
  else
    return $?
  fi
}

BUILD_LOG="$TMP_DIR/xcodebuild.log"
USE_SIRI=1
if [[ "$SIRI_MODE" == "off" ]]; then
  USE_SIRI=0
fi

_build_rc=0
if run_xcodebuild "$USE_SIRI" "$BUILD_LOG"; then
  _build_rc=0
else
  _build_rc=$?
fi

if [[ "$_build_rc" -ne 0 && "$SIRI_MODE" == "auto" && "$USE_SIRI" -eq 1 ]]; then
  if grep -Eiq 'com\.apple\.developer\.siri|Personal development teams do not support|Siri capability|does not support the Siri|requires a provisioning profile with the Siri|cannot create a .* provisioning profile.*Siri|Provisioning profile .* doesn.t include the com\.apple\.developer\.siri' "$BUILD_LOG"; then
    echo ""
    echo "==> Provisioning with Siri capability failed (common on Personal Teams)."
    echo "==> Falling back to App Group only (use --no-siri to skip this attempt next time)."
    USE_SIRI=0
    run_xcodebuild 0 "$TMP_DIR/xcodebuild-nosiri.log"
  else
    die "xcodebuild failed (see log output above)."
  fi
elif [[ "$_build_rc" -ne 0 ]]; then
  die "xcodebuild failed (see log output above)."
fi

# --- 8. Verify embedded signatures & shared App Group ---
APP_PATH="$ROOT/build/DerivedData/Build/Products/${CONFIGURATION}-iphoneos/GestaltX.app"
if [[ ! -d "$APP_PATH" ]]; then
  die "expected built app bundle not found at: $APP_PATH"
fi

echo "==> Verifying code signatures and shared App Group"
codesign --verify --deep --strict "$APP_PATH"

python3 - "$APP_PATH" "$TEAM_ID" "$APP_GROUP" <<'PY_VERIFY'
import os
import plistlib
import subprocess
import sys

app_path, team_id, app_group = sys.argv[1:4]
bundles = [app_path]
appex_path = os.path.join(app_path, "PlugIns", "GestaltXShare.appex")
if os.path.isdir(appex_path):
    bundles.append(appex_path)

for bundle in bundles:
    meta = subprocess.run(
        ["codesign", "-dvv", bundle],
        capture_output=True,
        text=True,
        check=True,
    ).stderr
    if "Signature=adhoc" in meta:
        raise SystemExit(f"Bundle is unexpectedly ad-hoc signed: {bundle}")
    if f"TeamIdentifier={team_id}" not in meta:
        raise SystemExit(f"Bundle TeamIdentifier does not match {team_id}: {bundle}\n{meta}")

    ent_bytes = subprocess.run(
        ["codesign", "-d", "--entitlements", "-", "--xml", bundle],
        capture_output=True,
        check=True,
    ).stdout
    ent = plistlib.loads(ent_bytes)
    groups = ent.get("com.apple.security.application-groups") or []
    if app_group not in groups:
        raise SystemExit(
            f"Bundle is missing expected App Group {app_group!r} (found {groups!r}): {bundle}"
        )
    print(f"Verified: {os.path.basename(bundle)} (Team={team_id}, AppGroup={app_group})")
PY_VERIFY

# --- 9. Install & optionally launch on target device ---
echo "==> Installing $APP_PATH onto $DISPLAY_NAME ($COREDEVICE_ID)"
xcrun devicectl device install app --device "$COREDEVICE_ID" "$APP_PATH"

if [[ "$NO_LAUNCH" -eq 0 ]]; then
  echo "==> Launching $BUNDLE_ID on $DISPLAY_NAME"
  if ! xcrun devicectl device process launch --device "$COREDEVICE_ID" "$BUNDLE_ID"; then
    echo ""
    echo "note: app installed, but automatic launch did not succeed."
    echo "      If the device is locked, unlock it and open GestaltX manually."
    echo "      If prompted about an Untrusted Developer, trust your profile in:"
    echo "      Settings -> General -> VPN & Device Management"
  fi
fi

echo "==> Done! GestaltX is installed on $DISPLAY_NAME."
