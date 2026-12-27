#!/usr/bin/env bash
set -euo pipefail

APP_PATH=""
OUT_DIR=""
MAKE_DMG=false
NOTARY_PROFILE=""
SIGN_IDENTITY=""

usage() {
    cat <<'EOF'
Usage: ./scripts/package_release.sh --app <path/to/PureSnip.app> [--out-dir <dir>] [--dmg] [--sign-identity <id>] [--notary-profile <profile>]

Packages a verified PureSnip.app bundle into a versioned ZIP (and optional compressed DMG) with SHA-256 checksums.
When --sign-identity and --notary-profile are supplied, signs with Developer ID, submits to Apple notarization, staples, and verifies.
Ad-hoc signed builds are never marked notarized.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --app)
            [[ $# -ge 2 ]] || { echo "ERROR: --app requires a path" >&2; exit 1; }
            APP_PATH="$2"
            shift 2
            ;;
        --out-dir)
            [[ $# -ge 2 ]] || { echo "ERROR: --out-dir requires a directory" >&2; exit 1; }
            OUT_DIR="$2"
            shift 2
            ;;
        --dmg)
            MAKE_DMG=true
            shift
            ;;
        --sign-identity)
            [[ $# -ge 2 ]] || { echo "ERROR: --sign-identity requires a value" >&2; exit 1; }
            SIGN_IDENTITY="$2"
            shift 2
            ;;
        --notary-profile)
            [[ $# -ge 2 ]] || { echo "ERROR: --notary-profile requires a keychain profile" >&2; exit 1; }
            NOTARY_PROFILE="$2"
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

if [[ -z "${APP_PATH}" || ! -d "${APP_PATH}" || ! -f "${APP_PATH}/Contents/Info.plist" ]]; then
    echo "ERROR: Valid --app bundle is required." >&2
    exit 1
fi

if [[ -z "${OUT_DIR}" ]]; then
    OUT_DIR="$(dirname "${APP_PATH}")"
fi
mkdir -p "${OUT_DIR}"

plutil -lint "${APP_PATH}/Contents/Info.plist"
codesign --verify --deep --strict "${APP_PATH}"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP_PATH}/Contents/Info.plist")"
APP_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "${APP_PATH}/Contents/Info.plist")"
EXEC_PATH="${APP_PATH}/Contents/MacOS/${APP_NAME}"
ARCHS="$(lipo -archs "${EXEC_PATH}" | tr ' ' '-')"
BASE_NAME="${APP_NAME}-${VERSION}-macos-${ARCHS}"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/puresnip-release.XXXXXX")"
cleanup() { rm -rf "${WORK_DIR}"; }
trap cleanup EXIT

STAGED_APP="${WORK_DIR}/${APP_NAME}.app"
ditto "${APP_PATH}" "${STAGED_APP}"

if [[ -n "${SIGN_IDENTITY}" ]]; then
    echo "==> Signing with Developer ID: ${SIGN_IDENTITY}"
    codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${STAGED_APP}"
    codesign --verify --deep --strict --verbose=2 "${STAGED_APP}"
fi

if [[ -n "${NOTARY_PROFILE}" ]]; then
    if [[ -z "${SIGN_IDENTITY}" ]]; then
        echo "ERROR: --notary-profile requires --sign-identity (ad-hoc builds cannot be notarized)." >&2
        exit 1
    fi
    SUBMIT_ZIP="${WORK_DIR}/submit.zip"
    ditto -c -k --keepParent "${STAGED_APP}" "${SUBMIT_ZIP}"
    echo "==> Submitting to Apple notarization (profile: ${NOTARY_PROFILE})..."
    xcrun notarytool submit "${SUBMIT_ZIP}" --keychain-profile "${NOTARY_PROFILE}" --wait
    xcrun stapler staple "${STAGED_APP}"
    xcrun stapler validate "${STAGED_APP}"
    spctl --assess --type execute --verbose "${STAGED_APP}"
fi

ZIP_PATH="${OUT_DIR}/${BASE_NAME}.zip"
rm -f "${ZIP_PATH}" "${ZIP_PATH}.sha256"
ditto -c -k --keepParent "${STAGED_APP}" "${ZIP_PATH}"
(cd "${OUT_DIR}" && shasum -a 256 "$(basename "${ZIP_PATH}")" > "$(basename "${ZIP_PATH}").sha256")
echo "==> Created ZIP: ${ZIP_PATH}"

if [[ "${MAKE_DMG}" == "true" ]]; then
    DMG_STAGE="${WORK_DIR}/dmg-root"
    mkdir -p "${DMG_STAGE}"
    ditto "${STAGED_APP}" "${DMG_STAGE}/${APP_NAME}.app"
    ln -s /Applications "${DMG_STAGE}/Applications"

    DMG_PATH="${OUT_DIR}/${BASE_NAME}.dmg"
    rm -f "${DMG_PATH}" "${DMG_PATH}.sha256"
    hdiutil create -volname "${APP_NAME} ${VERSION}" -srcfolder "${DMG_STAGE}" -ov -format UDZO "${DMG_PATH}"

    if [[ -n "${SIGN_IDENTITY}" ]]; then
        codesign --force --timestamp --sign "${SIGN_IDENTITY}" "${DMG_PATH}"
    fi
    if [[ -n "${NOTARY_PROFILE}" ]]; then
        xcrun notarytool submit "${DMG_PATH}" --keychain-profile "${NOTARY_PROFILE}" --wait
        xcrun stapler staple "${DMG_PATH}"
        xcrun stapler validate "${DMG_PATH}"
    fi
    (cd "${OUT_DIR}" && shasum -a 256 "$(basename "${DMG_PATH}")" > "$(basename "${DMG_PATH}").sha256")
    echo "==> Created DMG: ${DMG_PATH}"
fi
