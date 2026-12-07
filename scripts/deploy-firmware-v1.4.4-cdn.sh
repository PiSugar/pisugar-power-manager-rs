#!/usr/bin/env bash
set -euo pipefail

if [[ "${GITHUB_REPOSITORY:-}" != PiSugar/pisugar-power-manager-rs ||
      "${GITHUB_EVENT_NAME:-}" != workflow_dispatch ||
      "${GITHUB_REF:-}" != refs/heads/codex/firmware-v1.4.4-cdn ]]; then
    echo 'This deployment requires a manual run on the v1.4.4 CDN branch.' >&2
    exit 1
fi

readonly CDN=https://cdn.pisugar.com
readonly OTA_SHA=4cb2759cedde8961126444d9b74ee9f235a68ba2eee8deb0b19a6ce6921b7c7c
readonly UPDATER_SHA=c14f83a82b15debde6585c2ca4c74f1f50bb5d6f3a494e9f7c8c59691efa2c90
readonly PREVIOUS_UPDATER_SHA=47d59b03065729d11257626650a31b89fa5d6c034691c52d2061bffba12d7a44
readonly VERSION_DIR=release/PiSugar3Firmware/combine/v1.4.4
readonly OTA_KEY="$VERSION_DIR/pisugar-3-ota.zip"
readonly FM_KEY="$VERSION_DIR/pisugar-3-fm33lc0x-application.bin"
readonly CH32_KEY="$VERSION_DIR/pisugar-3-ch32l103-application.bin"
readonly VERSION_UPDATER="$VERSION_DIR/PiSugarUpdate.sh"
readonly STABLE_UPDATER=release/PiSugarUpdate.sh

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
objects="$work/objects"
mkdir -p "$objects/$VERSION_DIR"
archive="$objects/$OTA_KEY"
updater="$objects/$VERSION_UPDATER"
qshell="$work/qshell"

check_sha() {
    local expected=$1 file=$2
    if ! printf '%s  %s\n' "$expected" "$file" | sha256sum --check --status; then
        echo "Unexpected SHA-256 for ${file##*/}." >&2
        return 1
    fi
}

download() {
    local url=$1 destination=$2
    shift 2
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 15 --max-time 45 --retry 2 --output "$destination" "$@" "$url"
}

setup_qshell() {
    : "${QINIU_BUCKET:?Qiniu bucket is required}" "${QINIU_AK:?Qiniu access key is required}" \
      "${QINIU_SK:?Qiniu secret key is required}"
    download 'https://github.com/qiniu/qshell/releases/download/v2.16.1/qshell-v2.16.1-linux-amd64.tar.gz' \
        "$work/qshell.tar.gz"
    tar -xzf "$work/qshell.tar.gz" -C "$work"
    chmod +x "$qshell"
    "$qshell" account -w "$QINIU_AK" "$QINIU_SK" deploy-account
}

stage_object() {
    local key=$1 mime=$2 status
    status=$(download "$CDN/$key" "$work/existing" --no-fail --write-out '%{http_code}')
    case "$status" in
        200)
            if ! cmp -s "$objects/$key" "$work/existing"; then
                echo "Refusing to replace an existing versioned object: $key" >&2
                return 1
            fi
            ;;
        404)
            "$qshell" rput --mimetype "$mime" "$QINIU_BUCKET" "$key" "$objects/$key"
            ;;
        *)
            echo "Could not establish whether a versioned object exists: $key (HTTP $status)" >&2
            return 1
            ;;
    esac
}

matches() {
    local key=$1
    download "$CDN/$key" "$work/cdn-download" && cmp -s "$objects/$key" "$work/cdn-download"
}

refresh_and_verify() {
    local attempt key remaining
    for key in "$@"; do
        printf '%s/%s\n' "$CDN" "$key"
    done > "$work/urls"
    "$qshell" cdnrefresh -i "$work/urls"
    for attempt in {1..12}; do
        remaining=0
        for key in "$@"; do
            if ! matches "$key"; then
                printf 'Awaiting %s\n' "$key" >&2
                remaining=1
            fi
        done
        if [[ "$remaining" == 0 ]]; then
            printf 'Verified %s\n' "$@"
            return 0
        fi
        sleep 15
    done
    echo 'CDN verification timed out.' >&2
    return 1
}

# Reading the event file keeps this payload out of the workflow step environment log.
OTA_BASE64=$(jq -er '.inputs.ota_base64 // ""' "$GITHUB_EVENT_PATH")
export OTA_BASE64
case "$DEPLOY_PHASE" in
    stage)
        if [[ "${#OTA_BASE64}" != 40896 ]]; then
            echo 'Stage requires the single-line base64 v1.4.4 Release ZIP.' >&2
            exit 1
        fi
        printf '%s' "$OTA_BASE64" | base64 --decode > "$archive"
        ;;
    promote)
        if [[ -n "$OTA_BASE64" ]]; then
            echo 'Promote expects an empty ota_base64 input.' >&2
            exit 1
        fi
        download "$CDN/$OTA_KEY" "$archive"
        ;;
    *)
        echo 'Unknown deployment phase.' >&2
        exit 1
        ;;
esac
unset OTA_BASE64
check_sha "$OTA_SHA" "$archive"
cp scripts/PiSugarUpdate.sh "$updater"
check_sha "$UPDATER_SHA" "$updater"
bash -n "$updater"
unzip -p "$archive" "${FM_KEY##*/}" > "$objects/$FM_KEY"
unzip -p "$archive" "${CH32_KEY##*/}" > "$objects/$CH32_KEY"
test -s "$objects/$FM_KEY"
test -s "$objects/$CH32_KEY"

if [[ "$DEPLOY_PHASE" == stage ]]; then
    setup_qshell
    for key in "$OTA_KEY" "$FM_KEY" "$CH32_KEY"; do
        stage_object "$key" application/octet-stream
    done
    refresh_and_verify "$OTA_KEY" "$FM_KEY" "$CH32_KEY"
    stage_object "$VERSION_UPDATER" text/plain
    refresh_and_verify "$VERSION_UPDATER"
    exit 0
fi

for key in "$OTA_KEY" "$FM_KEY" "$CH32_KEY" "$VERSION_UPDATER"; do
    if ! matches "$key"; then
        echo "Unverified v1.4.4 CDN object: $key" >&2
        exit 1
    fi
    printf 'Verified %s\n' "$key"
done

setup_qshell
download "$CDN/$STABLE_UPDATER" "$work/previous-updater" \
    -H 'Cache-Control: no-cache, no-store' -H 'Pragma: no-cache'
if cmp -s "$updater" "$work/previous-updater"; then
    echo 'The public updater already matches v1.4.4.'
    exit 0
fi
check_sha "$PREVIOUS_UPDATER_SHA" "$work/previous-updater"
cp "$updater" "$objects/$STABLE_UPDATER"
"$qshell" rput --overwrite --mimetype text/plain "$QINIU_BUCKET" \
    "$STABLE_UPDATER" "$objects/$STABLE_UPDATER"
refresh_and_verify "$STABLE_UPDATER"
