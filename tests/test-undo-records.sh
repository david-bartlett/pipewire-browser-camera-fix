#!/usr/bin/env bash
# Regression tests for pipewire-browser-camera-fix.sh --undo, and for the record
# it keeps of what it changed. The same test is in galaxybook-intel-camera
# (galaxybook-camera/relay/tests/test-browser-fix-undo.sh), where the findings
# below were made; keep the two the same.
#
# Codex relay review, finding 11: --undo kept only the records it skipped
# because a browser was running. A restore that failed (the portal not
# reachable, a write that didn't work) was dropped from the record anyway, so a
# second --undo couldn't retry it, and --undo still exited 0.
# Finding 10 (this script's half): running the fix again after the user changed
# a setting back added a second record, and --undo then put back the
# in-between state instead of the original.
#
# Everything runs against a fake HOME and XDG_STATE_HOME, with busctl (the
# portal's permission store, kept in a file), pgrep and flatpak stubbed.
#
# Usage: ./test-browser-fix-undo.sh
# No browser, portal or camera needed; touches no real state.

set -uo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/pipewire-browser-camera-fix.sh"
FLAG="enable-webrtc-pipewire-camera"
PASS=0
FAIL=0

ok()   { echo "  ✓ $*"; PASS=$((PASS + 1)); }
bad()  { echo "  ✗ $*"; FAIL=$((FAIL + 1)); }
skip() { echo "  – skipped: $*"; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "test-browser-fix-undo ($SCRIPT)"

if ! command -v python3 >/dev/null 2>&1; then
    skip "python3 not available"
    echo
    echo "  $PASS passed, $FAIL failed"
    exit 0
fi
if [[ $EUID -eq 0 ]]; then
    skip "the browser fix refuses to run as root (run as a normal user)"
    echo
    echo "  $PASS passed, $FAIL failed"
    exit 0
fi

# ── Harness ───────────────────────────────────────────────────────────────────
# $E/portal.db: one "app-id state" line per stored camera decision.
# $E/portal.down: the store isn't reachable. $E/portal.readonly: changes fail.
# $E/firefox.running: pgrep finds Firefox.
new_env() {
    E="$TMP/env-$RANDOM$RANDOM"
    mkdir -p "$E/home" "$E/bin" "$E/state"
    : > "$E/portal.db"
    cat > "$E/bin/busctl" << EOF
#!/usr/bin/env bash
db="$E/portal.db"
[[ -e "$E/portal.down" ]] && { echo "Failed to connect to bus" >&2; exit 1; }
# busctl --user --timeout=5 call DEST PATH IFACE METHOD SIG ARGS...
method=\$7
shift 8
case "\$method" in
    Lookup)
        [[ -s "\$db" ]] || { echo "No entry for camera" >&2; exit 1; }
        printf 'a{sas}v %d' "\$(wc -l < "\$db")"
        while read -r id st; do printf ' "%s" 1 "%s"' "\$id" "\$st"; done < "\$db"
        echo ' s ""' ;;
    DeletePermission)  # devices camera ID
        [[ -e "$E/portal.readonly" ]] && exit 1
        grep -v "^\$3 " "\$db" > "\$db.new"; mv "\$db.new" "\$db" ;;
    SetPermission)     # devices true camera ID 1 STATE
        [[ -e "$E/portal.readonly" ]] && exit 1
        grep -v "^\$4 " "\$db" > "\$db.new"; echo "\$4 \$6" >> "\$db.new"; mv "\$db.new" "\$db" ;;
esac
EOF
    cat > "$E/bin/pgrep" << EOF
#!/bin/sh
[ -e "$E/firefox.running" ]
EOF
    printf '#!/bin/sh\nexit 0\n' > "$E/bin/flatpak"
    printf '#!/bin/sh\nexit 1\n' > "$E/bin/journalctl"
    chmod +x "$E/bin/"*
    STATE="$E/state/pipewire-browser-camera-fix/changes"
}

run_fix() {
    HOME="$E/home" XDG_STATE_HOME="$E/state" XDG_CONFIG_HOME="$E/home/.config" FF_SYSTEM_ROOT="$E/sys" \
        PATH="$E/bin:$PATH" bash "$SCRIPT" "$@" < /dev/null 2>&1
}

chrome_profile() {  # JSON -> profile folder
    local d="$E/home/.config/google-chrome"
    mkdir -p "$d"
    printf '%s' "$1" > "$d/Local State"
    printf '%s\n' "$d"
}
labs_of() {
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(d.get("browser",{}).get("enabled_labs_experiments"), separators=(",",":")))' \
        "$1/Local State"
}
firefox_profile() {  # prefs.js content -> prefs.js path
    local d="$E/home/.mozilla/firefox/abc.default"
    mkdir -p "$d"
    printf '%s' "$1" > "$d/prefs.js"
    printf 'Default=abc.default\n' > "$E/home/.mozilla/firefox/installs.ini"
    printf '%s\n' "$d/prefs.js"
}
records() { cat "$STATE" 2>/dev/null; }
# Just the browser records: a --yes run may also allow portal IDs, depending on
# which browsers this machine has.
browser_records() { grep -E '^(firefox|chrome) ' "$STATE" 2>/dev/null; }

# ── 1. Failures are kept, successes dropped, and --undo says so ───────────────
echo
echo "--undo with some changes that can't be put back"

new_env
dir=$(chrome_profile "{\"browser\":{\"enabled_labs_experiments\":[\"$FLAG@1\"]}}")
prefs=$(firefox_profile 'user_pref("media.webrtc.camera.allow-pipewire", true);
')
echo "com.google.Chrome yes" > "$E/portal.db"
mkdir -p "${STATE%/*}"
printf '%s\n' "portal com.google.Chrome" "firefox $prefs unset" "chrome not-set $dir" > "$STATE"
touch "$E/firefox.running"
ln -s "host-$$" "$dir/SingletonLock"           # Chrome running (this shell's pid)
out=$(run_fix --undo) && rc=0 || rc=$?
[[ $rc -ne 0 ]] && ok "exit 1 when something couldn't be put back" || bad "exit 0 with changes left: $out"
[[ ! -s "$E/portal.db" ]] && ok "the portal permission was removed" || bad "portal permission still there"
want=$(printf '%s\n' "firefox $prefs unset" "chrome not-set $dir")
[[ "$(records)" == "$want" ]] && ok "only the two skipped ones are still recorded" \
    || bad "record wrong: $(records)"
grep -q "couldn't be put back" <<< "$out" && ok "says how many weren't put back" || bad "no summary: $out"

rm -f "$E/firefox.running" "$dir/SingletonLock"
out=$(run_fix --undo) && rc=0 || rc=$?
[[ $rc -eq 0 ]] && ok "second --undo, browsers closed: exit 0" || bad "second --undo failed: $out"
[[ ! -e "$STATE" ]] && ok "record removed once everything is back" || bad "record left: $(records)"
grep -q 'allow-pipewire' "$prefs" && bad "Firefox pref still set" || ok "Firefox pref back to unset"
[[ "$(labs_of "$dir")" == null ]] && ok "Chrome flag back to Default" || bad "Chrome flag: $(labs_of "$dir")"

# ── 2. Portal failures ────────────────────────────────────────────────────────
echo
echo "portal"

new_env
echo "snap.firefox yes" > "$E/portal.db"
mkdir -p "${STATE%/*}"
echo "portal snap.firefox" > "$STATE"
touch "$E/portal.down"
out=$(run_fix --undo) && rc=0 || rc=$?
[[ $rc -ne 0 && "$(records)" == "portal snap.firefox" ]] \
    && ok "store not reachable: kept, exit 1" || bad "store not reachable: rc=$rc, record: $(records)"
grep -q "not reachable" <<< "$out" && ok "store not reachable: reported" || bad "not reported: $out"
rm -f "$E/portal.down"
touch "$E/portal.readonly"
run_fix --undo > /dev/null && rc=0 || rc=$?
[[ $rc -ne 0 && "$(records)" == "portal snap.firefox" ]] \
    && ok "removal fails: kept, exit 1" || bad "removal fails: rc=$rc, record: $(records)"
rm -f "$E/portal.readonly"
run_fix --undo > /dev/null && [[ ! -s "$E/portal.db" && ! -e "$STATE" ]] \
    && ok "retried and done" || bad "retry didn't finish: $(records)"

# portal-was-no: put back the "no".
new_env
echo "snap.chromium yes" > "$E/portal.db"
mkdir -p "${STATE%/*}"
echo "portal-was-no snap.chromium" > "$STATE"
touch "$E/portal.readonly"
run_fix --undo > /dev/null && bad "setting \"no\" fails: exit 0" || ok "setting \"no\" fails: exit 1"
[[ "$(records)" == "portal-was-no snap.chromium" ]] && ok "setting \"no\" fails: kept" || bad "dropped: $(records)"
rm -f "$E/portal.readonly"
run_fix --undo > /dev/null
[[ "$(cat "$E/portal.db")" == "snap.chromium no" && ! -e "$STATE" ]] \
    && ok "back to \"no\"" || bad "portal now: $(cat "$E/portal.db")"

# Changed since (the user said no in the meantime): nothing of ours to undo.
new_env
echo "com.google.Chrome no" > "$E/portal.db"
mkdir -p "${STATE%/*}"
echo "portal com.google.Chrome" > "$STATE"
run_fix --undo > /dev/null && rc=0 || rc=$?
[[ $rc -eq 0 && ! -e "$STATE" && "$(cat "$E/portal.db")" == "com.google.Chrome no" ]] \
    && ok "changed since: left as it is, record dropped" || bad "changed since: rc=$rc, $(cat "$E/portal.db")"

# ── 3. Chrome write failures and other records ────────────────────────────────
echo
echo "Chrome and other records"

new_env
dir=$(chrome_profile '{"browser":{"enabled_labs')            # unreadable now
mkdir -p "${STATE%/*}"
echo "chrome DISABLED $dir" > "$STATE"
run_fix --undo > /dev/null && rc=0 || rc=$?
[[ $rc -ne 0 && "$(records)" == "chrome DISABLED $dir" ]] \
    && ok "Local State can't be written: kept, exit 1" || bad "rc=$rc, record: $(records)"
[[ "$(cat "$dir/Local State")" == '{"browser":{"enabled_labs' ]] && ok "the damaged file left as it was" \
    || bad "damaged file changed"

new_env
mkdir -p "${STATE%/*}"
printf '%s\n' "firefox $E/home/gone/prefs.js unset" "chrome not-set $E/home/gone" "frobnicate x y" > "$STATE"
run_fix --undo > /dev/null && rc=0 || rc=$?
[[ $rc -ne 0 && "$(records)" == "frobnicate x y" ]] \
    && ok "gone profiles dropped, an unknown record kept" || bad "rc=$rc, record: $(records)"

# A profile path with spaces survives the round trip.
new_env
d="$E/home/.config/google chrome test"
mkdir -p "$d"
printf '%s' "{\"browser\":{\"enabled_labs_experiments\":[\"$FLAG@1\"]}}" > "$d/Local State"
mkdir -p "${STATE%/*}"
echo "chrome not-set $d" > "$STATE"
ln -s "host-$$" "$d/SingletonLock"
run_fix --undo > /dev/null
[[ "$(records)" == "chrome not-set $d" ]] && ok "path with spaces kept intact" || bad "record: $(records)"

# ── 4. Only the first record per profile ──────────────────────────────────────
# The fix turns the Firefox pref on (recording "unset"); the user turns it off;
# the fix is run again. --undo must put back "unset", the state before the
# first change, not "false".
echo
echo "first record kept"

new_env
prefs=$(firefox_profile '')
run_fix --yes > /dev/null
[[ "$(browser_records)" == "firefox $prefs unset:true" ]] && ok "first run recorded the original and what it set" || bad "record: $(browser_records)"
sed -i 's/true);/false);/' "$prefs"
run_fix --yes > /dev/null
grep -q 'allow-pipewire", true' "$prefs" && ok "second run turned it on again" || bad "second run didn't change it"
[[ "$(browser_records)" == "firefox $prefs unset:true" ]] && ok "no second record" || bad "record now: $(browser_records)"
run_fix --undo > /dev/null
grep -q 'allow-pipewire' "$prefs" && bad "--undo put back an in-between value: $(grep allow-pipewire "$prefs")" \
    || ok "--undo put back the original (unset)"

# Same for Chrome: first run records "not set".
new_env
dir=$(chrome_profile '{"browser":{}}')
run_fix --yes > /dev/null
run_fix --yes > /dev/null
[[ "$(browser_records)" == "chrome not-set $dir" ]] && ok "Chrome: one record" || bad "Chrome record: $(browser_records)"

# ── 5. Recorded before the change (Codex review 24D, finding 7) ──────────────
echo
echo "recorded before the change"

new_env
dir=$(chrome_profile '{"browser":{}}')
mkdir -p "$E/state"; chmod 555 "$E/state"                  # the record can't be written
out=$(run_fix --enable "$dir") && rc=0 || rc=$?
chmod 755 "$E/state"
[[ $rc -ne 0 ]] && ok "record can't be written: exit 1" || bad "record can't be written: exit 0: $out"
[[ "$(labs_of "$dir")" == null ]] && ok "  and the flag wasn't changed" || bad "  flag changed with no record: $(labs_of "$dir")"
grep -q "couldn't save the record --undo needs" <<< "$out" && ok "  and it says why" || bad "  no reason given: $out"
run_fix --enable "$dir" > /dev/null
[[ "$(labs_of "$dir")" == "[\"$FLAG@1\"]" && "$(browser_records)" == "chrome not-set $dir" ]] \
    && ok "record writable again: changed and recorded" || bad "record: $(browser_records), flag: $(labs_of "$dir")"

new_env
prefs=$(firefox_profile '')
mkdir -p "$E/state"; chmod 555 "$E/state"
out=$(run_fix --enable "$prefs") && rc=0 || rc=$?
chmod 755 "$E/state"
[[ $rc -ne 0 ]] && ! grep -q allow-pipewire "$prefs" \
    && ok "Firefox: record can't be written: pref not changed, exit 1" || bad "Firefox: rc=$rc, prefs: $(cat "$prefs")"

# The change fails after the record was written: the new record goes again.
new_env
dir=$(chrome_profile '{"browser":{}}')
chmod 555 "$dir"                                           # Local State can be read, not replaced
out=$(run_fix --enable "$dir") && rc=0 || rc=$?
chmod 755 "$dir"
[[ $rc -ne 0 && -z "$(browser_records)" ]] && ok "change fails: its record is taken back" \
    || bad "change fails: rc=$rc, record: $(browser_records)"
# ... but an older record for the profile stays (it holds the original).
mkdir -p "${STATE%/*}"; echo "chrome DISABLED $dir" > "$STATE"
chmod 555 "$dir"
run_fix --enable "$dir" > /dev/null
chmod 755 "$dir"
[[ "$(browser_records)" == "chrome DISABLED $dir" ]] && ok "  an older record for it stays" || bad "  older record: $(browser_records)"

# flatpak ps fails: it says nothing, so a flatpak browser counts as running
# and its profile is left alone (Codex review 24D, finding 8).
new_env
fdir="$E/home/.var/app/com.google.Chrome/config/google-chrome"
mkdir -p "$fdir"; printf '%s' '{"browser":{}}' > "$fdir/Local State"
printf '#!/bin/sh\nexit 1\n' > "$E/bin/flatpak"
out=$(run_fix --enable "$fdir") && rc=0 || rc=$?
[[ $rc -ne 0 && "$(labs_of "$fdir")" == null ]] && ok "flatpak ps fails: flatpak profile left alone, exit 1" \
    || bad "flatpak ps fails: rc=$rc, flag: $(labs_of "$fdir"): $out"
grep -q "couldn't ask flatpak" <<< "$out" && ok "  and it says it couldn't ask" || bad "  not said: $out"
printf '#!/bin/sh\nexit 0\n' > "$E/bin/flatpak"
run_fix --enable "$fdir" > /dev/null
[[ "$(labs_of "$fdir")" == "[\"$FLAG@1\"]" ]] && ok "flatpak ps works, not running: changed" || bad "flag: $(labs_of "$fdir")"

# Firefox: a line only where it differs from the default. Firefox drops a line
# that matches the default when it quits, so on Fedora (whose package turns the
# pref on) a "true" didn't last (David, 1 Dec 2026). Off writes false there and
# On takes it out; with no distro default, On writes true and Off takes it out.
new_env
mkdir -p "$E/sys/usr/lib64/firefox/browser/defaults/preferences"
echo 'pref("media.webrtc.camera.allow-pipewire", true);' > "$E/sys/usr/lib64/firefox/browser/defaults/preferences/firefox-redhat-default-prefs.js"
prefs=$(firefox_profile '')
st=$(run_fix --status)       # not piped into grep -q: under pipefail that's SIGPIPE
grep -q $'pref=on\tfrom=distro' <<< "$st" && ok "Fedora-style default: on, from the distro" || bad "status: $(grep ^firefox <<< "$st")"
out=$(run_fix --enable "$prefs")
! grep -q 'allow-pipewire' "$prefs" && grep -q "already on" <<< "$out" \
    && ok "  --enable when it's on by default: no line written (Firefox would drop it)" || bad "  --enable: $(cat "$prefs"): $out"
run_fix --disable "$prefs" > /dev/null
st=$(run_fix --status)
grep -q 'allow-pipewire", false' "$prefs" && grep -q $'pref=off\tfrom=prefs.js' <<< "$st" \
    && ok "  --disable: false in the profile, which Firefox keeps" || bad "  --disable: $(cat "$prefs"); $(grep ^firefox <<< "$st")"
run_fix --enable "$prefs" > /dev/null
st=$(run_fix --status)
! grep -q 'allow-pipewire' "$prefs" && grep -q $'pref=on\tfrom=distro' <<< "$st" \
    && ok "  --enable: the false taken out, on through the default" || bad "  --enable: $(cat "$prefs"); $(grep ^firefox <<< "$st")"
run_fix --disable "$prefs" > /dev/null
run_fix --undo > /dev/null
! grep -q 'allow-pipewire' "$prefs" && ok "  --undo: back to the original (nothing in the profile)" || bad "  --undo: $(cat "$prefs")"
# The install's --yes on a profile with a false: the line goes, so the default's on applies.
prefs=$(firefox_profile 'user_pref("media.webrtc.camera.allow-pipewire", false);
')
run_fix --yes > /dev/null
! grep -q 'allow-pipewire' "$prefs" && ok "  --yes over a false: the line taken out, not a true written" || bad "  --yes: $(cat "$prefs")"

new_env                                                     # no distro default: Firefox's own, off
prefs=$(firefox_profile '')
run_fix --enable "$prefs" > /dev/null
grep -q 'allow-pipewire", true' "$prefs" && ok "no distro default: --enable writes true" || bad "no distro default, --enable: $(cat "$prefs")"
run_fix --disable "$prefs" > /dev/null
! grep -q 'allow-pipewire' "$prefs" && ok "  --disable takes the line out (off by default)" || bad "  --disable: $(cat "$prefs")"

# ── 6. --undo takes back only what's still ours (Codex review 24D, finding 2) ─
echo
echo "--undo: only what's still ours"

new_env
dir=$(chrome_profile "{\"browser\":{\"enabled_labs_experiments\":[\"$FLAG@2\"]}}")   # Disabled by the user since
mkdir -p "${STATE%/*}"; echo "chrome not-set $dir" > "$STATE"
out=$(run_fix --undo) && rc=0 || rc=$?
[[ $rc -eq 0 && "$(labs_of "$dir")" == "[\"$FLAG@2\"]" && ! -e "$STATE" ]] \
    && ok "Chrome flag set to Disabled since: left Disabled, record dropped" || bad "rc=$rc, flag: $(labs_of "$dir"), record: $(records)"
grep -q "changed since (now Disabled)" <<< "$out" && ok "  and it says so" || bad "  not said: $out"

new_env
dir=$(chrome_profile '{"browser":{}}')                     # back to Default by hand
mkdir -p "${STATE%/*}"; echo "chrome not-set $dir" > "$STATE"
out=$(run_fix --undo) && rc=0 || rc=$?
[[ $rc -eq 0 && ! -e "$STATE" ]] && grep -q "already back to Default" <<< "$out" \
    && ok "Chrome flag already back: nothing done, record dropped" || bad "rc=$rc: $out"

new_env
dir=$(chrome_profile "{\"browser\":{\"enabled_labs_experiments\":[\"$FLAG@2\"]}}")
mkdir -p "${STATE%/*}"; echo "chrome ENABLED $dir" > "$STATE"           # a --disable of an Enabled flag
run_fix --undo > /dev/null
[[ "$(labs_of "$dir")" == "[\"$FLAG@2\"]" ]] && ok "after --disable, set to Disabled since: left as it is" \
    || bad "flag: $(labs_of "$dir")"
dir=$(chrome_profile '{"browser":{}}')
mkdir -p "${STATE%/*}"; echo "chrome ENABLED $dir" > "$STATE"
run_fix --undo > /dev/null
[[ "$(labs_of "$dir")" == "[\"$FLAG@1\"]" ]] && ok "after --disable, still Default: back to Enabled" \
    || bad "flag: $(labs_of "$dir")"

# Edge: our copy of its menu entry. Removed when it's still the system's
# entry plus our switch and mark; edited since, only those come out.
edge_env() {
    new_env
    mkdir -p "$E/sys/applications" "$E/home/.local/share/applications"
    SYS_DESKTOP="$E/sys/applications/microsoft-edge.desktop"
    USER_DESKTOP="$E/home/.local/share/applications/microsoft-edge.desktop"
    printf '[Desktop Entry]\nName=Microsoft Edge\nExec=/usr/bin/microsoft-edge-stable %%U\n' > "$SYS_DESKTOP"
    printf '[Desktop Entry]\nName=Microsoft Edge\nExec=/usr/bin/microsoft-edge-stable --enable-features=WebRtcPipeWireCamera %%U\nX-PipeWire-Browser-Camera-Fix=true\n' > "$USER_DESKTOP"
    mkdir -p "${STATE%/*}"; echo "edge-desktop $USER_DESKTOP" > "$STATE"
}
export EDGE_DATA_DIRS
edge_env; EDGE_DATA_DIRS="$E/sys"
out=$(run_fix --undo) && rc=0 || rc=$?
[[ $rc -eq 0 && ! -e "$USER_DESKTOP" && ! -e "$STATE" ]] && ok "Edge: our unedited copy removed" \
    || bad "Edge unedited: rc=$rc, copy left: $(cat "$USER_DESKTOP" 2>/dev/null)"

edge_env; EDGE_DATA_DIRS="$E/sys"
printf 'Keywords=work;\n' >> "$USER_DESKTOP"                     # the user's own line
out=$(run_fix --undo) && rc=0 || rc=$?
if [[ $rc -eq 0 && -f "$USER_DESKTOP" && ! -e "$STATE" ]] && grep -qx 'Keywords=work;' "$USER_DESKTOP" \
   && ! grep -q 'WebRtcPipeWireCamera\|X-PipeWire-Browser-Camera-Fix' "$USER_DESKTOP" \
   && grep -qx 'Exec=/usr/bin/microsoft-edge-stable %U' "$USER_DESKTOP"; then
    ok "Edge: an edited copy keeps the user's line; only our switch and mark come out"
else
    bad "Edge edited: rc=$rc, copy: $(cat "$USER_DESKTOP" 2>/dev/null)"
fi
grep -q "kept" <<< "$out" && ok "  and it says it was kept" || bad "  not said: $out"
EDGE_DATA_DIRS=""

# ── Firefox --undo puts back only what the fix set ───────────────────────────
echo
echo "Firefox --undo: only while the pref is still what the fix set"

new_env
prefs=$(firefox_profile '')
run_fix --yes > /dev/null
sed -i 's/allow-pipewire", true/allow-pipewire", false/' "$prefs"   # the user's own change since
run_fix --undo > /dev/null; rc=$?
grep -q 'allow-pipewire", false' "$prefs" && ok "a pref the user changed since is left alone" || bad "undo changed it: $(grep allow-pipewire "$prefs")"
[[ -z "$(browser_records)" ]] && ok "  and its record is dropped" || bad "  record kept: $(browser_records)"

new_env
prefs=$(firefox_profile '')
run_fix --yes > /dev/null
run_fix --undo > /dev/null
grep -q 'allow-pipewire' "$prefs" && bad "--undo left the pref the fix set" || ok "a pref still as the fix set it goes back"

new_env
prefs=$(firefox_profile '')
run_fix --yes > /dev/null
run_fix --disable "$prefs" > /dev/null 2>&1   # a later change by the fix: it now says what that one left
[[ "$(browser_records)" == "firefox $prefs unset:unset" ]] && ok "a later change updates what the record says it set" || bad "record: $(browser_records)"
run_fix --undo > /dev/null
grep -q 'allow-pipewire' "$prefs" && bad "--undo changed an untouched pref" || ok "  --undo still has nothing to change"

new_env
prefs=$(firefox_profile 'user_pref("media.webrtc.camera.allow-pipewire", true);
')
mkdir -p "${STATE%/*}"; mkdir -p "${STATE%/*}"
printf '%s\n' "firefox $prefs unset" > "$STATE"   # a record from before this change: no ":SET"
run_fix --undo > /dev/null
grep -q 'allow-pipewire' "$prefs" && bad "an older record wasn't put back" || ok "an older record (no :SET) is still put back"

echo
echo "  $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
