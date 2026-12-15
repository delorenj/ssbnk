#!/usr/bin/env bash
# Paste an image into the focused Wayland app, then restore the text clipboard.
#
# Which image:
#   1. The clipboard holds an http(s) image URL (what an ssbnk capture leaves
#      there): paste that image. An ssbnk URL resolves to the hosted file on
#      disk; any other image URL is downloaded.
#   2. Otherwise: the last screenshot ssbnk hosted.
#
# Bound to Ctrl+Shift+V (GNOME custom0 -> ~/.local/bin/ssbnk-paste-image).
set -euo pipefail

# GNOME custom shortcuts may omit both variables.
export WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-0}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

STATE_DIR="${SSBNK_STATE_DIR:-/home/delorenj/data/ssbnk/state}"
HOSTED_DIR="${SSBNK_HOSTED_DIR:-/home/delorenj/data/ssbnk/hosted}"

saved_clip=""
fetched=""
cleanup_tmp() { rm -f ${saved_clip:+"$saved_clip"} ${fetched:+"$fetched"}; }

fail() {
    cleanup_tmp
    notify-send "ssbnk" "$1" 2>/dev/null || true
    printf 'ssbnk: %s\n' "$1" >&2
    exit 1
}

mime_for() {
    case "${1,,}" in
        *.png) echo image/png ;;
        *.jpg|*.jpeg) echo image/jpeg ;;
        *.gif) echo image/gif ;;
        *.webp) echo image/webp ;;
        *) return 1 ;;
    esac
}

# Never destroy a clipboard we cannot read. Save to a file because command
# substitution strips trailing newlines from text clipboard contents.
saved_clip=$(mktemp "${TMPDIR:-${XDG_RUNTIME_DIR}}/ssbnk-clipboard.XXXXXX") || fail "Could not save text clipboard"
if ! wl-paste --no-newline > "$saved_clip"; then
    fail "Could not read text clipboard"
fi

image="" mime=""
clip_text=$(head -c 4096 "$saved_clip" | tr -d '\r')
clip_text="${clip_text#"${clip_text%%[![:space:]]*}"}"
clip_text="${clip_text%"${clip_text##*[![:space:]]}"}"
if [[ "$clip_text" =~ ^https?://[^[:space:]]+$ ]]; then
    name="${clip_text%%[?#]*}"
    name="${name##*/}"
    case "$name" in '.'|'..'|*\\*) name="" ;; esac
    if [ -n "$name" ] && [ -f "$HOSTED_DIR/$name" ] && mime=$(mime_for "$name"); then
        image="$HOSTED_DIR/$name"
    else
        fetched=$(mktemp "${TMPDIR:-${XDG_RUNTIME_DIR}}/ssbnk-fetch.XXXXXX") || fail "Could not create download file"
        curl -fsSL --max-time 15 --max-filesize 52428800 -o "$fetched" -- "$clip_text" \
            || fail "Could not download $clip_text"
        mime=$(file --brief --mime-type -- "$fetched")
        case "$mime" in
            image/png|image/jpeg|image/gif|image/webp) image="$fetched" ;;
            *) fail "Clipboard URL is not an image ($mime)" ;;
        esac
    fi
fi

if [ -z "$image" ]; then
    [ -f "$STATE_DIR/last-screenshot" ] || fail "No recent screenshot"
    IFS= read -r filename < "$STATE_DIR/last-screenshot" || [ -n "${filename:-}" ] || fail "Empty screenshot marker"
    # State is written by the server, but do not allow a malformed marker to escape the host root.
    case "$filename" in
        ''|'.'|'..'|*/*|*\\*) fail "Invalid screenshot marker" ;;
    esac
    image="$HOSTED_DIR/$filename"
    [ -f "$image" ] || fail "Screenshot file not found: $image"
    mime=$(mime_for "$filename") || fail "Unsupported screenshot format: $filename"
fi

# The shortcut fires on key-down, so Ctrl+Shift are still physically held.
# Injected Ctrl+V would reach the app as Ctrl+Shift+V, which browsers and
# Electron treat as "paste as plain text" and drop the image. Wait (max 2s)
# until no physical keyboard holds Shift, Ctrl, Alt or Super.
wait_for_modifiers_up() {
    [ -n "${SSBNK_SKIP_MODIFIER_WAIT:-}" ] && return 0
    python3 -I - <<'PY' 2>/dev/null || true
import array, fcntl, glob, os, time
N = 0x2ff // 8 + 1
REQ = (2 << 30) | (N << 16) | (ord("E") << 8) | 0x18
MODS = (29, 42, 54, 56, 97, 100, 125, 126)
fds = []
for dev in glob.glob("/dev/input/event*"):
    if "/devices/virtual/" in os.path.realpath(f"/sys/class/input/{os.path.basename(dev)}/device"):
        continue
    try:
        fds.append(os.open(dev, os.O_RDONLY | os.O_NONBLOCK))
    except OSError:
        pass
deadline = time.monotonic() + 2.0
while time.monotonic() < deadline:
    down = False
    for fd in fds:
        buf = array.array("B", [0] * N)
        try:
            fcntl.ioctl(fd, REQ, buf, True)
        except OSError:
            continue
        if any(buf[m // 8] >> (m % 8) & 1 for m in MODS):
            down = True
            break
    if not down:
        break
    time.sleep(0.02)
PY
}

restore=false
restore_clipboard() {
    status=$?
    trap - EXIT
    if [ "$restore" = true ]; then
        if ! wl-copy --type 'text/plain;charset=utf-8' < "$saved_clip"; then
            notify-send "ssbnk" "Could not restore text clipboard" 2>/dev/null || true
            printf 'ssbnk: Could not restore text clipboard\n' >&2
            status=1
        fi
    fi
    cleanup_tmp
    exit "$status"
}
trap restore_clipboard EXIT
restore=true
wl-copy --type "$mime" < "$image"
wait_for_modifiers_up
sleep 0.2
# ydotool key codes: 29=Ctrl, 47=V. Requires a working ydotoold.
ydotool key 29:1 47:1 47:0 29:0
# Let the focused app request the image while it is still offered.
sleep 0.5
