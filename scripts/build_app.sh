#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="PureSnip"
BUNDLE_ID="io.github.LongQIByte.PureSnip"
VERSION="1.1.0"
BUILD_NUM="2"
MAX_BUNDLE_BYTES=3000000

DO_INSTALL=false
ARCH_MODE="native"
INSTALL_PATH="/Applications/${APP_NAME}.app"
SIGN_IDENTITY="-"

usage() {
    cat <<'EOF'
Usage: ./scripts/build_app.sh [options]

Builds dist/PureSnip.app locally without modifying /Applications or terminating running apps.

Options:
  --arch <native|arm64|x86_64|universal>  Target architecture (default: native)
  --install                               Safely install built .app to /Applications/PureSnip.app
  --install-path <path>                   Custom install destination (requires --install)
  --sign-identity <identity>              Codesign identity (default: "-" ad-hoc)
  -h, --help                              Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --install)
            DO_INSTALL=true
            shift
            ;;
        --install-path)
            [[ $# -ge 2 ]] || { echo "ERROR: --install-path requires a path" >&2; exit 1; }
            INSTALL_PATH="$2"
            shift 2
            ;;
        --arch)
            [[ $# -ge 2 ]] || { echo "ERROR: --arch requires a value" >&2; exit 1; }
            ARCH_MODE="$2"
            shift 2
            ;;
        --sign-identity)
            [[ $# -ge 2 ]] || { echo "ERROR: --sign-identity requires a value" >&2; exit 1; }
            SIGN_IDENTITY="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

case "${ARCH_MODE}" in
    native)
        HOST_ARCH="$(uname -m)"
        BUILD_ARCHS=("${HOST_ARCH}")
        ;;
    arm64|x86_64)
        BUILD_ARCHS=("${ARCH_MODE}")
        ;;
    universal)
        BUILD_ARCHS=("arm64" "x86_64")
        ;;
    *)
        echo "ERROR: Unsupported --arch '${ARCH_MODE}' (expected native|arm64|x86_64|universal)" >&2
        exit 1
        ;;
esac

# Guard against symlink escape on dist/
DIST_DIR="${ROOT_DIR}/dist"
if [[ -L "${DIST_DIR}" ]]; then
    echo "ERROR: ${DIST_DIR} is a symlink; refusing to write." >&2
    exit 1
fi
mkdir -p "${DIST_DIR}"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/puresnip-build.XXXXXX")"
cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

ICONSET_DIR="${WORK_DIR}/${APP_NAME}.iconset"
ICNS_PATH="${WORK_DIR}/AppIcon.icns"
STAGE_APP="${WORK_DIR}/${APP_NAME}.app"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"

echo "==> [1/6] Generating optical-tuned vector AppIcon.icns..."
swift "${ROOT_DIR}/scripts/generate_icon.swift" "${ICONSET_DIR}"
iconutil -c icns "${ICONSET_DIR}" -o "${ICNS_PATH}"
ICON_BYTES="$(stat -f '%z' "${ICNS_PATH}")"
echo "    AppIcon.icns: ${ICON_BYTES} bytes"

echo "==> [2/6] Building Release binary (${ARCH_MODE}: ${BUILD_ARCHS[*]})..."
BUILT_BINS=()
for arch in "${BUILD_ARCHS[@]}"; do
    SCRATCH_DIR="${WORK_DIR}/scratch-${arch}"
    swift build \
        --package-path "${ROOT_DIR}" \
        --scratch-path "${SCRATCH_DIR}" \
        -c release \
        --arch "${arch}" \
        --product "${APP_NAME}"
    BIN_DIR="$(swift build \
        --package-path "${ROOT_DIR}" \
        --scratch-path "${SCRATCH_DIR}" \
        -c release \
        --arch "${arch}" \
        --show-bin-path)"
    BIN_PATH="${BIN_DIR}/${APP_NAME}"
    if [[ ! -f "${BIN_PATH}" ]]; then
        echo "ERROR: Expected release binary not found at ${BIN_PATH}" >&2
        exit 1
    fi
    BUILT_BINS+=("${BIN_PATH}")
done

FINAL_BIN="${WORK_DIR}/${APP_NAME}"
if [[ "${#BUILT_BINS[@]}" -eq 1 ]]; then
    cp "${BUILT_BINS[0]}" "${FINAL_BIN}"
else
    lipo -create "${BUILT_BINS[@]}" -output "${FINAL_BIN}"
    lipo -archs "${FINAL_BIN}"
fi
strip -x "${FINAL_BIN}"
chmod +x "${FINAL_BIN}"

echo "==> [3/6] Assembling staged ${APP_NAME}.app (${VERSION} / ${BUILD_NUM})..."
mkdir -p "${STAGE_APP}/Contents/MacOS" "${STAGE_APP}/Contents/Resources"
cp "${FINAL_BIN}" "${STAGE_APP}/Contents/MacOS/${APP_NAME}"
cp "${ICNS_PATH}" "${STAGE_APP}/Contents/Resources/AppIcon.icns"

cat > "${STAGE_APP}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh-Hans</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUM}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>PureSnip 需要「屏幕录制」权限以在本地捕获窗口、区域与滚动长图。</string>
</dict>
</plist>
EOF

printf 'APPL????' > "${STAGE_APP}/Contents/PkgInfo"
plutil -lint "${STAGE_APP}/Contents/Info.plist"

echo "==> [4/6] Codesigning (${SIGN_IDENTITY})..."
if [[ "${SIGN_IDENTITY}" == "-" ]]; then
    codesign --force --sign - --identifier "${BUNDLE_ID}" "${STAGE_APP}"
else
    codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${STAGE_APP}"
fi
codesign --verify --deep --strict --verbose=2 "${STAGE_APP}"

echo "==> [5/6] Checking uncompressed regular-file byte budget (< ${MAX_BUNDLE_BYTES} bytes)..."
TOTAL_BYTES="$(find "${STAGE_APP}" -type f -exec stat -f '%z' {} + | awk '{s+=$1} END{print s+0}')"
DISK_HUMAN="$(du -sh "${STAGE_APP}" | awk '{print $1}')"
echo "    Regular file bytes: ${TOTAL_BYTES} B (disk allocation: ${DISK_HUMAN})"
if (( TOTAL_BYTES <= 0 || TOTAL_BYTES >= MAX_BUNDLE_BYTES )); then
    echo "ERROR: Uncompressed bundle bytes (${TOTAL_BYTES}) violate strict < ${MAX_BUNDLE_BYTES} budget!" >&2
    exit 1
fi

# Atomically publish into dist/PureSnip.app
if [[ -L "${APP_BUNDLE}" ]]; then
    echo "ERROR: ${APP_BUNDLE} is a symlink; refusing to overwrite." >&2
    exit 1
fi
rm -rf "${APP_BUNDLE}"
ditto "${STAGE_APP}" "${APP_BUNDLE}"
codesign --verify --deep --strict "${APP_BUNDLE}"
echo "==> Built artifact: ${APP_BUNDLE} (${TOTAL_BYTES} B)"

if [[ "${DO_INSTALL}" != "true" ]]; then
    echo "==> [6/6] Build-only mode complete (pass --install to install to /Applications)."
    exit 0
fi

echo "==> [6/6] Safely installing to ${INSTALL_PATH}..."
# Never kill processes or invoke osascript/pkill. Refuse cleanly if PureSnip is running.
if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
    echo "ERROR: ${APP_NAME} is currently running. Please quit ${APP_NAME} first before running --install." >&2
    exit 1
fi

INSTALL_PARENT="$(dirname "${INSTALL_PATH}")"
if [[ ! -d "${INSTALL_PARENT}" || ! -w "${INSTALL_PARENT}" ]]; then
    echo "ERROR: Install parent directory '${INSTALL_PARENT}' is missing or not writable." >&2
    exit 1
fi

if [[ -L "${INSTALL_PATH}" ]]; then
    echo "ERROR: Refusing to replace symlink at ${INSTALL_PATH}." >&2
    exit 1
fi

if [[ -e "${INSTALL_PATH}" ]]; then
    if [[ ! -d "${INSTALL_PATH}" || ! -f "${INSTALL_PATH}/Contents/Info.plist" ]]; then
        echo "ERROR: Existing path ${INSTALL_PATH} is not a valid app bundle; refusing to overwrite." >&2
        exit 1
    fi
    EXISTING_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${INSTALL_PATH}/Contents/Info.plist" 2>/dev/null || true)"
    if [[ "${EXISTING_ID}" != "${BUNDLE_ID}" ]]; then
        echo "ERROR: Existing bundle ID '${EXISTING_ID}' does not match '${BUNDLE_ID}'; refusing to overwrite." >&2
        exit 1
    fi
fi

# Stage on the same volume as INSTALL_PATH, verify, then swap atomically with rollback on failure.
SAME_VOL_STAGE="$(mktemp -d "${INSTALL_PARENT}/.${APP_NAME}-install.XXXXXX")"
BACKUP_PATH="${SAME_VOL_STAGE}/backup.app"
NEW_STAGE_APP="${SAME_VOL_STAGE}/${APP_NAME}.app"
install_cleanup() {
    rm -rf "${SAME_VOL_STAGE}"
    rm -rf "${WORK_DIR}"
}
trap install_cleanup EXIT

ditto "${APP_BUNDLE}" "${NEW_STAGE_APP}"
codesign --verify --deep --strict "${NEW_STAGE_APP}"

if [[ -e "${INSTALL_PATH}" ]]; then
    mv "${INSTALL_PATH}" "${BACKUP_PATH}"
fi

if mv "${NEW_STAGE_APP}" "${INSTALL_PATH}"; then
    if codesign --verify --deep --strict "${INSTALL_PATH}"; then
        echo "==> Installed cleanly to ${INSTALL_PATH} (${TOTAL_BYTES} B)"
    else
        echo "ERROR: Post-install codesign verification failed; rolling back." >&2
        rm -rf "${INSTALL_PATH}"
        if [[ -e "${BACKUP_PATH}" ]]; then
            mv "${BACKUP_PATH}" "${INSTALL_PATH}"
        fi
        exit 1
    fi
else
    echo "ERROR: Failed to move staged bundle into place; rolling back." >&2
    if [[ -e "${BACKUP_PATH}" ]]; then
        mv "${BACKUP_PATH}" "${INSTALL_PATH}"
    fi
    exit 1
fi
