#!/bin/bash
# Builds what a release carries, both with Crosspoint.app inside:
#
#   build/Crosspoint-<version>.dmg   for people: open it, drag the app to Applications
#   build/Crosspoint-<version>.zip   for the app's own updater
#
#   VERSION=1.2.3 Scripts/release.sh
#
# What it does depends on what it is given. Each line is optional; with none of them the app gets
# an ad-hoc signature, which runs but which macOS warns about after a download.
#
#   DEVELOPER_ID_P12            a "Developer ID Application" certificate with its private key,
#                               exported as .p12 and base64-encoded
#   DEVELOPER_ID_P12_PASSWORD   the password the .p12 was exported with
#   NOTARY_APPLE_ID             the Apple ID of the developer account
#   NOTARY_PASSWORD             an app-specific password for that Apple ID
#   NOTARY_TEAM_ID              the developer team's ID
#
# With the certificate the app is signed for distribution. With the three NOTARY values as well,
# Apple notarises it, so it opens without a warning. The updater inside the app installs a release
# by itself only if it is signed by the same team as the copy that is running.
#
# The last two lines printed are the paths of the two files.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

VERSION="${VERSION:?Set VERSION, for example VERSION=1.2.3}"
if [[ ! "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
    echo "VERSION must look like 1.2 or 1.2.3, not '$VERSION'." >&2
    exit 2
fi

KEYCHAIN=""
SEARCH_LIST=()
cleanup() {
    if [[ -n "$KEYCHAIN" ]]; then
        # Back to the keychains that were searched before, without ours.
        security list-keychains -d user -s ${SEARCH_LIST[@]+"${SEARCH_LIST[@]}"} >/dev/null 2>&1 || true
        security delete-keychain "$KEYCHAIN" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

SIGNED=0
if [[ -n "${DEVELOPER_ID_P12:-}" ]]; then
    echo "==> Importing the signing certificate"
    WORK="$(mktemp -d)"
    KEYCHAIN="$WORK/crosspoint-release.keychain-db"
    KEYCHAIN_PASSWORD="$(uuidgen)"
    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line#\"}"
        SEARCH_LIST+=("${line%\"}")
    done < <(security list-keychains -d user)

    security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
    security set-keychain-settings -lut 3600 "$KEYCHAIN"
    security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
    printf '%s' "$DEVELOPER_ID_P12" | base64 --decode > "$WORK/certificate.p12"
    security import "$WORK/certificate.p12" -k "$KEYCHAIN" -P "${DEVELOPER_ID_P12_PASSWORD:-}" \
        -T /usr/bin/codesign >/dev/null
    rm -f "$WORK/certificate.p12"
    security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >/dev/null
    security list-keychains -d user -s "$KEYCHAIN" ${SEARCH_LIST[@]+"${SEARCH_LIST[@]}"}

    CODESIGN_IDENTITY="$(security find-identity -v -p codesigning "$KEYCHAIN" \
        | awk '/Developer ID Application/ { print $2; exit }' || true)"
    if [[ -z "$CODESIGN_IDENTITY" ]]; then
        echo "DEVELOPER_ID_P12 holds no \"Developer ID Application\" certificate with its key." >&2
        exit 1
    fi
    export CODESIGN_IDENTITY
    export CODESIGN_TIMESTAMP=1
    SIGNED=1
else
    echo "==> No signing certificate given: ad-hoc signature"
    export CODESIGN_IDENTITY=-
fi

export VERSION
Scripts/build-app.sh

ARCHIVE="build/Crosspoint-$VERSION.zip"
IMAGE="build/Crosspoint-$VERSION.dmg"

NOTARISE=0
if [[ "$SIGNED" -eq 1 && -n "${NOTARY_APPLE_ID:-}" && -n "${NOTARY_PASSWORD:-}" && -n "${NOTARY_TEAM_ID:-}" ]]; then
    NOTARISE=1
elif [[ "$SIGNED" -eq 1 ]]; then
    echo "==> Signed but not notarised: NOTARY_APPLE_ID, NOTARY_PASSWORD and NOTARY_TEAM_ID are not all set"
fi

notarise() {
    xcrun notarytool submit "$1" --apple-id "$NOTARY_APPLE_ID" --password "$NOTARY_PASSWORD" \
        --team-id "$NOTARY_TEAM_ID" --wait
}

rm -f "$ARCHIVE"
ditto -c -k --keepParent build/Crosspoint.app "$ARCHIVE"
if [[ "$NOTARISE" -eq 1 ]]; then
    echo "==> Notarising the app (this waits for Apple, usually a few minutes)"
    notarise "$ARCHIVE"
    # The ticket goes into the app, so it opens without asking Apple; the archive is made again
    # from the app that carries it.
    xcrun stapler staple build/Crosspoint.app
    rm -f "$ARCHIVE"
    ditto -c -k --keepParent build/Crosspoint.app "$ARCHIVE"
fi

# The disk image: the app next to a shortcut to Applications, which is all the instruction a
# drag-to-install app needs. Made from the app as it is now, ticket included.
echo "==> Making the disk image"
STAGE="$(mktemp -d)"
ditto build/Crosspoint.app "$STAGE/Crosspoint.app"
ln -s /Applications "$STAGE/Applications"
rm -f "$IMAGE"
diskutil image create from --format UDZO --volumeName "Crosspoint" "$STAGE" "$IMAGE" >/dev/null
rm -rf "$STAGE"
if [[ "$SIGNED" -eq 1 ]]; then
    codesign --force --sign "$CODESIGN_IDENTITY" --timestamp "$IMAGE"
fi
if [[ "$NOTARISE" -eq 1 ]]; then
    echo "==> Notarising the disk image"
    notarise "$IMAGE"
    xcrun stapler staple "$IMAGE"
fi

echo "==> Done"
echo "$IMAGE"
echo "$ARCHIVE"
