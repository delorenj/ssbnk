#!/usr/bin/env bash
# Isolated command shims exercise the shortcut contract; this is not a desktop test.
set -euo pipefail
root=$(mktemp -d "${TMPDIR:?}/ssbnk-paste-test.XXXXXX")
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/bin" "$root/state" "$root/hosted"
script="$(cd "$(dirname "$0")" && pwd)/paste-image.sh"
export SSBNK_STATE_DIR="$root/state" SSBNK_HOSTED_DIR="$root/hosted"
export SSBNK_TEST_ROOT="$root" PATH="$root/bin:$PATH" SSBNK_SKIP_MODIFIER_WAIT=1
printf 'original URL' > "$root/original"
cp "$root/original" "$root/clipboard"
printf 'image bytes' > "$root/hosted/shot.png"
printf 'shot.png\n' > "$root/state/last-screenshot"

for command in wl-copy wl-paste ydotool notify-send sleep curl file; do
    ln -s "$root/bin/shim" "$root/bin/$command"
done
cat > "$root/bin/shim" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
root=$SSBNK_TEST_ROOT
case "${0##*/}" in
    wl-paste)
        printf 'wl-paste %s %s\n' "${WAYLAND_DISPLAY:-unset}" "${XDG_RUNTIME_DIR:-unset}" >> "$root/calls"
        if [ -f "$root/fail-read" ]; then exit 1; fi
        cat "$root/clipboard" ;;
    wl-copy)
        printf 'wl-copy %s\n' "$*" >> "$root/calls"
        if [[ "$*" == *'text/plain;charset=utf-8'* ]] && [ -f "$root/fail-restore" ]; then
            printf 'simulated restore failure\n' >&2
            exit 7
        fi
        cat > "$root/clipboard" ;;
    ydotool)
        printf 'ydotool %s\n' "$*" >> "$root/calls"
        if [ -f "$root/fail-key" ]; then exit 1; fi ;;
    notify-send) printf 'notify %s\n' "$*" >> "$root/calls" ;;
    sleep) : ;;
    curl)
        printf 'curl %s\n' "$*" >> "$root/calls"
        if [ -f "$root/fail-curl" ]; then exit 22; fi
        out=""; prev=""
        for a in "$@"; do [ "$prev" = "-o" ] && out=$a; prev=$a; done
        cat "$root/remote-body" > "$out" ;;
    file) cat "$root/remote-mime" ;;
esac
SHIM
chmod +x "$root/bin/shim"

assert_failure() {
    local expected=$1
    : > "$root/calls"
    if env -u WAYLAND_DISPLAY -u XDG_RUNTIME_DIR bash "$script"; then
        printf 'expected failure: %s\n' "$expected" >&2; exit 1
    fi
    cmp -s "$root/original" "$root/clipboard" || {
        printf 'clipboard changed on failure: %s\n' "$expected" >&2; exit 1
    }
    grep -q "notify ssbnk $expected" "$root/calls"
    if grep -q '^wl-copy' "$root/calls"; then
        printf 'unexpected clipboard mutation\n' >&2; exit 1
    fi
}

rm "$root/state/last-screenshot"
assert_failure 'No recent screenshot'
printf 'missing.png\n' > "$root/state/last-screenshot"
assert_failure 'Screenshot file not found:'
printf '../shot.png\n' > "$root/state/last-screenshot"
assert_failure 'Invalid screenshot marker'
printf 'shot.png\n' > "$root/state/last-screenshot"
touch "$root/fail-read"
assert_failure 'Could not read text clipboard'
rm "$root/fail-read"
: > "$root/calls"
env -u WAYLAND_DISPLAY -u XDG_RUNTIME_DIR bash "$script"
cmp "$root/original" "$root/clipboard"
grep -q '^wl-paste wayland-0 /run/user/' "$root/calls"
grep -q '^wl-copy --type image/png$' "$root/calls"
grep -q '^ydotool key 29:1 47:1 47:0 29:0$' "$root/calls"
grep -q '^wl-copy --type text/plain;charset=utf-8$' "$root/calls" || {
    printf 'restore call missing; calls:\n' >&2
    while IFS= read -r line; do printf '%s\n' "$line" >&2; done < "$root/calls"
    exit 1
}
# Even a failed key injection restores the clipboard instead of leaving image data.
touch "$root/fail-key"
if bash "$script"; then
    printf 'expected key injection failure\n' >&2; exit 1
fi
cmp "$root/original" "$root/clipboard"
rm "$root/fail-key"

# Preserve exact bytes including multiple terminal newlines (and an empty body).
for content in multiline empty; do
    if [ "$content" = multiline ]; then
        printf 'line1\nline2\n\n' > "$root/original"
    else
        : > "$root/original"
    fi
    cp "$root/original" "$root/clipboard"
    : > "$root/calls"
    bash "$script"
    cmp "$root/original" "$root/clipboard" || {
        printf 'lost clipboard bytes: %s\n' "$content" >&2; exit 1
    }
done

# Image write succeeds, text restore fails: the script must report failure and
# leave the image offered rather than claiming restoration.
printf 'original URL\n\n' > "$root/original"
cp "$root/original" "$root/clipboard"
: > "$root/calls"
touch "$root/fail-restore"
if bash "$script" > "$root/stdout" 2> "$root/stderr"; then
    printf 'expected text restoration failure\n' >&2; exit 1
fi
cmp "$root/hosted/shot.png" "$root/clipboard"
grep -q '^notify ssbnk Could not restore text clipboard$' "$root/calls"
grep -q '^ssbnk: Could not restore text clipboard$' "$root/stderr"
rm "$root/fail-restore"

# Clipboard holds an ssbnk URL for a hosted file: paste THAT file, not the marker.
printf 'other bytes' > "$root/hosted/other.png"
printf '  https://ss.delo.sh/other.png\n' > "$root/original"
cp "$root/original" "$root/clipboard"
: > "$root/calls"
bash "$script"
cmp "$root/original" "$root/clipboard"
grep -q '^wl-copy --type image/png$' "$root/calls"
if grep -q '^curl' "$root/calls"; then printf 'hosted URL must not download\n' >&2; exit 1; fi

# Any other image URL is downloaded and pasted with its sniffed type.
printf 'remote jpeg' > "$root/remote-body"
printf 'image/jpeg\n' > "$root/remote-mime"
printf 'https://example.com/a/pic?x=1' > "$root/original"
cp "$root/original" "$root/clipboard"
: > "$root/calls"
bash "$script"
cmp "$root/original" "$root/clipboard"
grep -q '^curl .*https://example.com/a/pic?x=1$' "$root/calls"
grep -q '^wl-copy --type image/jpeg$' "$root/calls"

# A URL that is not an image, or will not download, fails without touching the clipboard.
printf 'text/html\n' > "$root/remote-mime"
assert_failure 'Clipboard URL is not an image (text/html)'
touch "$root/fail-curl"
assert_failure 'Could not download https://example.com/a/pic?x=1'
rm "$root/fail-curl"
if ls "${TMPDIR:?}"/ssbnk-fetch.* >/dev/null 2>&1; then printf 'leaked download temp file\n' >&2; exit 1; fi
printf 'paste-image shell contract passed\n'
