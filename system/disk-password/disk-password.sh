#!/usr/bin/env bash
set -uo pipefail
usage() {
    cat <<'USAGE'
The disk's password: the whole system encrypted (LUKS2), unlocked at the start with the user's own password.

  disk-password status           what's what, as JSON
  disk-password prepare USER     password on stdin: everything ready for the next start, which asks for it and begins;
                                 prints the recovery key
  disk-password cancel           not at the next start after all
  disk-password finish           after that start (a service): encrypts, with the computer in use
  disk-password change           old and new password on stdin, a line each
  disk-password recovery         password on stdin: a new recovery key instead of the old one, printed
  disk-password enroll DEVICE KEYFILE   a recovery key for DEVICE, printed (the installer)
  disk-password wire             the boot image's hooks and the keyboard at the prompt, for an encrypted system
  disk-password login-once       succeeds once after a start: the login right after the disk's password (PAM)
USAGE
}

R="${DISK_PASSWORD_ROOT:-}"
STATE="$R/var/lib/vyntaris/disk-password"
RUN="${DISK_PASSWORD_RUN:-$R/run/vyntaris}"
CMDLINE="$R/etc/kernel/cmdline"
HOOKS="$R/etc/mkinitcpio.conf"
NAME=root
# LUKS2 puts its header where the first 16 MB were, and needs as much again to move them
SPARE=$((32 * 1024 * 1024))

die() { echo "$*" >&2; exit 1; }
value() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n1; }

# --- the recovery key: systemd's own form, letters that sit on the same keys of every Latin keyboard
modhex() { od -An -v -tx1 -N16 "$1" | tr -d ' \n' | tr '0123456789abcdef' 'cbdefghijklnrtuv' | sed 's/..../&-/g; s/-$//'; }
new_key() { local f; f="$(mktemp -p "$RUN")"; head -c 16 /dev/urandom > "$f"; modhex "$f"; rm -f "$f"; }
# The same keys pressed on a keyboard without Latin letters
as_typed() {
    local LC_ALL=C.UTF-8
    case "$1" in
        ru|ua|by|bg) sed 'y/cbdefghijklnrtuv/сивуапршолдткегм/' ;;
        rs|mk) sed 'y/cbdefghijklnrtuv/цбдефгхијклнртув/' ;;
        gr) sed 'y/cbdefghijklnrtuv/ψβδεφγηιξκλνρτθω/' ;;
    esac
}

# --- the disk
root_dev() { findmnt -no SOURCE / | sed 's/\[.*//'; }
is_crypt() { grep -qs '^CRYPT-' "$R/sys/class/block/$(basename "$(readlink -f "$1")")/dm/uuid"; }
under() { local s; for s in "$R/sys/class/block/$(basename "$(readlink -f "$1")")"/slaves/*; do echo "/dev/${s##*/}"; return; done; }
opens() { cryptsetup open --test-passphrase --batch-mode --key-file "$2" "$1" >/dev/null 2>&1; }

unsupported() {
    local dev; dev="$(root_dev)"
    [ "$(findmnt -no FSTYPE /)" = btrfs ] || { echo "the system isn't on Btrfs"; return; }
    findmnt -no OPTIONS / | tr ',' '\n' | grep -qx 'subvol=/@' || { echo "the system isn't in the subvolume @"; return; }
    [ "$(lsblk -dno TYPE "$dev" 2>/dev/null)" = part ] || { echo "the system isn't on a partition of its own"; return; }
    [ -n "$(lsblk -dno PARTUUID "$dev" 2>/dev/null)" ] || { echo "its partition has no UUID"; return; }
    [ "$(btrfs filesystem show / 2>/dev/null | grep -c 'devid')" -le 1 ] || { echo "Btrfs is spread over several disks"; return; }
    [ -f "$CMDLINE" ] && grep -qs '^default_uki' "$R"/etc/mkinitcpio.d/*.preset || { echo "no unified kernel image (vyntaris.efi)"; return; }
    grep -qE '^HOOKS=.*\bsystemd\b' "$HOOKS" || { echo "the initramfs isn't systemd's"; return; }
}

status() {
    local state=off why="" percent=0 dev
    dev="$(root_dev)"
    if [ -f "$STATE/wanted" ] && is_crypt "$dev"; then
        state=working; percent="$(cat "$RUN/disk-percent" 2>/dev/null || echo 0)"
    elif [ -f "$STATE/wanted" ]; then state=waiting
    elif is_crypt "$dev"; then state=on
    elif [ "$(id -u)" -eq 0 ]; then why="$(unsupported)"
    elif [ "$(findmnt -no FSTYPE /)" != btrfs ]; then why="the system isn't on Btrfs"
    fi
    [ -z "$why" ] || state=unsupported
    printf '{"state": "%s", "percent": %s, "reason": "%s"}\n' "$state" "${percent:-0}" "$why"
}

# --- the boot image: what asks for the password, and with which keyboard
# keyboard before autodetect: any keyboard works at the prompt, not only the one plugged in when the image was made
wire_hooks() {
    grep -qE '^HOOKS=.*\bsd-encrypt\b' "$1" || sed -i '/^HOOKS=/ s/\bblock\b/block sd-encrypt/' "$1"
    if grep -qE '^HOOKS=.*\bautodetect\b.*\bkeyboard\b' "$1"; then
        sed -i -e '/^HOOKS=/ s/ keyboard\b//' -e '/^HOOKS=/ s/\bautodetect\b/keyboard autodetect/' "$1"
    fi
}
wire_cmdline() {   # FILE LUKS-UUID [more options]
    local c; c="$(unwired "$1")"
    # The question waits for as long as it takes; so must what comes after it
    c="$(sed 's/\brootflags=[^ ]*/&,x-systemd.device-timeout=infinity/' <<<"$c")"
    echo "$c rd.luks.name=$2=$NAME rd.luks.options=$2=discard,tries=0${3:+,$3}" > "$1.new" && mv -f "$1.new" "$1"
}
unwired() { tr -s ' \n' ' ' < "$1" | sed -E 's/ ?rd\.luks\.[^ ]+//g; s/,x-systemd\.device-timeout=[^ ,]+//; s/ *$//'; }
wire_keyboard() {
    local conf="$R/etc/vconsole.conf" layout variant user home
    grep -qs '^XKBLAYOUT=.' "$conf" && return 0
    user="$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' "$R/etc/passwd")"
    home="$(awk -F: -v u="$user" '$1 == u {print $6}' "$R/etc/passwd")"
    layout="$(setting "$home" kbLayout)"; variant="$(setting "$home" kbVariant)"
    [ -n "$layout" ] || { layout="$(value "$conf" KEYMAP)"; layout="${layout%%-*}"; }
    sed -i '/^XKBLAYOUT=/d; /^XKBVARIANT=/d' "$conf" 2>/dev/null
    printf 'XKBLAYOUT=%s\nXKBVARIANT=%s\n' "${layout:-us}" "$variant" >> "$conf"
}
setting() { "${VYNTARIS_JSON:-/usr/lib/vyntaris/json}" get "$R$1/.config/quickshell/settings.json" "input.$2" 2>/dev/null | cut -d, -f1 | tr -cd 'A-Za-z0-9_()-'; }
luks_uuid() { sed -n 's/.*\brd\.luks\.name=\([^= ]*\)=.*/\1/p' "$CMDLINE" 2>/dev/null; }
wire() {
    [ -n "$(luks_uuid)" ] || return 0
    wire_hooks "$HOOKS"
    wire_keyboard
}
rebuild() { "${VYNTARIS_SETUP:-/usr/bin/vyntaris-setup}" --splash >"$RUN/disk-boot.log" 2>&1; }

# --- on a system in use
is_password() {   # USER; the password on stdin
    python3 -I -c '
import ctypes, sys
name, given = sys.argv[1], sys.stdin.buffer.read()
hashed = next((l.split(":")[1] for l in open(sys.argv[2]) if l.split(":")[0] == name), "")
lib = ctypes.CDLL("libcrypt.so.2"); lib.crypt.restype = ctypes.c_char_p
sys.exit(0 if hashed.startswith("$") and lib.crypt(given, hashed.encode()) == hashed.encode() else 1)' "$1" "$R/etc/shadow"
}
line() { local l=""; IFS= read -r l || true; printf '%s' "$l"; }

# A swap file in use can't be moved out of the way; moved, hibernation has to know its new place
shrink() {
    local swap="" rc=0 at
    btrfs filesystem resize "$1" / >/dev/null 2>&1 && return 0
    swap="$(swapon --show=NAME --noheadings | grep -v '^/dev/' | head -n1)"
    [ -n "$swap" ] || return 1
    swapoff "$swap" || return 1
    btrfs filesystem resize "$1" / >/dev/null 2>&1 || rc=1
    swapon -p 1 "$swap"
    if at="$(btrfs inspect-internal map-swapfile -r "$swap" 2>/dev/null)" && [ -n "$at" ]; then
        sed -i -E "s/\\bresume_offset=[0-9]+/resume_offset=$at/" "$CMDLINE"
    fi
    return "$rc"
}

prepare() {
    local user="$1" pass key dev part size have devid luks why
    [ -f "$STATE/wanted" ] && die "it's ready already: restart the computer"
    why="$(unsupported)"; [ -z "$why" ] || die "not on this computer: $why"
    compgen -G "$R/boot/EFI/Linux/vyntaris+*.efi" >/dev/null && [ ! -f "$RUN/boot-ok" ] && die "an update waits for a restart: restart first"
    install -d -m700 "$RUN/disk"; pass="$RUN/disk/pass"; key="$RUN/disk/key"
    trap 'rm -rf "$RUN/disk"' EXIT
    (umask 077; line > "$pass")
    is_password "$user" < "$pass" || die "wrong password"
    dev="$(readlink -f "$(root_dev)")"; part="$(lsblk -dno PARTUUID "$dev")"
    install -d "$STATE"; chmod 755 "$STATE"
    # The recovery key, locked with the password: opening it is also how the next start knows the password is right
    (umask 077; head -c 32 /dev/urandom > "$key"; rm -f "$STATE/check"; truncate -s 2M "$STATE/check")
    cryptsetup luksFormat --batch-mode --type luks2 --cipher aes-xts-plain64 --key-size 256 --volume-key-file "$key" \
        --luks2-metadata-size 16k --luks2-keyslots-size 256k --key-file "$pass" "$STATE/check" >/dev/null 2>&1 ||
        { rm -rf "$STATE"; die "the password couldn't be prepared"; }
    size="$(blockdev --getsize64 "$dev")"
    read -r devid have < <(btrfs filesystem show --raw / | awk '$1 == "devid" {print $2, $4}')
    if [ "$have" -gt $((size - SPARE)) ]; then
        shrink "$devid:$(((size - SPARE) / 1048576 * 1048576))" ||
            { rm -rf "$STATE"; die "no room: free a little space on the disk, then try again"; }
    fi
    luks="$(cat /proc/sys/kernel/random/uuid)"
    cp -f "$HOOKS" "$STATE/mkinitcpio.conf"
    wire_cmdline "$CMDLINE" "$luks" nofail
    wire
    grep -qE '^HOOKS=.*\bvyntaris-encrypt\b' "$HOOKS" || sed -i '/^HOOKS=/ s/\bsd-encrypt\b/sd-encrypt vyntaris-encrypt/' "$HOOKS"
    printf 'partuuid=%s\nluks=%s\ndevid=%s\n' "$part" "$luks" "$devid" > "$STATE/wanted"
    if ! rebuild; then cancel; die "the boot image couldn't be made; nothing was changed"; fi
    # The way back from the last update starts a system that isn't encrypted
    [ -n "$R" ] || /usr/lib/vyntaris/update-guard forget
    systemctl enable vyntaris-disk-password.service >/dev/null 2>&1
    sync
    modhex "$key"
}

cancel() {
    [ -f "$STATE/wanted" ] || return 0
    is_crypt "$(root_dev)" && die "it has begun already"
    unwired "$CMDLINE" > "$CMDLINE.new" && mv -f "$CMDLINE.new" "$CMDLINE"
    [ ! -f "$STATE/mkinitcpio.conf" ] || cp -f "$STATE/mkinitcpio.conf" "$HOOKS"
    btrfs filesystem resize "$(value "$STATE/wanted" devid):max" / >/dev/null 2>&1
    rm -rf "$STATE"
    rebuild
}

percent_of() {
    local l done_ size
    while read -r l; do
        done_="$(sed -n 's/.*"device_bytes":"\([0-9]*\)".*/\1/p' <<<"$l")"; size="$(sed -n 's/.*"device_size":"\([0-9]*\)".*/\1/p' <<<"$l")"
        [ -n "$done_" ] && [ "${size:-0}" -gt 0 ] && echo $((done_ * 100 / size)) > "$RUN/disk-percent"
    done
}

# Every Timeshift snapshot is of a system that wasn't encrypted: restored, it would make a boot image that can't open the disk
wire_snapshots() {
    local top s
    top="$(mktemp -d -p "$RUN")"
    mount -t btrfs -o subvolid=5 "$(root_dev)" "$top" || { rmdir "$top"; return 0; }
    for s in "$top"/timeshift-btrfs/snapshots/*/@; do
        [ -f "$s/etc/kernel/cmdline" ] && [ -f "$s/etc/mkinitcpio.conf" ] || continue
        wire_cmdline "$s/etc/kernel/cmdline" "$1"
        wire_hooks "$s/etc/mkinitcpio.conf"
        sed -i '/^HOOKS=/ s/ vyntaris-encrypt\b//' "$s/etc/mkinitcpio.conf"
        cp -f "$R/etc/vconsole.conf" "$s/etc/vconsole.conf"
        rm -rf "$s/var/lib/vyntaris/disk-password"
    done
    umount "$top"; rmdir "$top"
}

finish() {
    local pass="$RUN/disk-pass" dev luks key rc
    [ -f "$STATE/wanted" ] || return 0
    dev="$(root_dev)"
    is_crypt "$dev" || { echo "not begun: the password wasn't given at the start"; return 0; }
    dev="$(under "$dev")"; luks="$(value "$STATE/wanted" luks)"
    [ -s "$pass" ] || die "no password from the start: it goes on after the next one"
    opens "$dev" "$pass" || die "the disk doesn't open with that password"
    if cryptsetup luksDump "$dev" | grep -q '^Requirements:.*online-reencrypt'; then
        echo "encrypting $dev"
        # Asleep or hibernated in the middle of moving a piece, the disk would wait for a program that is frozen
        systemd-inhibit --what=sleep:handle-lid-switch --who=Vyntaris --why="Encrypting the disk" \
            cryptsetup reencrypt --batch-mode --resume-only --active-name "$NAME" --key-file "$pass" \
            --progress-json --progress-frequency 2 "$dev" | percent_of
        rc="${PIPESTATUS[0]}"
        [ "$rc" = 0 ] || die "stopped ($rc): it goes on after the next start"
    fi
    install -d -m700 "$RUN/disk"; trap 'rm -rf "$RUN/disk"' EXIT
    key="$RUN/disk/key"; rm -f "$key"
    cryptsetup luksDump --batch-mode --dump-volume-key --volume-key-file "$key" --key-file "$pass" "$STATE/check" >/dev/null 2>&1 ||
        die "the recovery key couldn't be read"
    add_recovery "$dev" "$pass" "$(modhex "$key")" || die "the recovery key couldn't be added"
    btrfs filesystem resize "$(value "$STATE/wanted" devid):max" / >/dev/null 2>&1
    wire_cmdline "$CMDLINE" "$luks"
    sed -i '/^HOOKS=/ s/ vyntaris-encrypt\b//' "$HOOKS"
    wire_snapshots "$luks"
    rebuild || die "the boot image couldn't be made: tried again after the next start"
    sync
    rm -rf "$STATE" "$pass" "$RUN/disk-percent"
    systemctl disable vyntaris-disk-password.service >/dev/null 2>&1
    echo "done: $dev is encrypted"
}

# --- keys
recovery_slots() { cryptsetup luksDump --dump-json-metadata "$1" 2>/dev/null | python3 -I -c '
import json, sys
for n, t in json.load(sys.stdin).get("tokens", {}).items():
    if t.get("type") == "systemd-recovery": print(n, *t["keyslots"])'; }
slots() { cryptsetup luksDump --dump-json-metadata "$1" | python3 -I -c 'import json, sys; print(*json.load(sys.stdin)["keyslots"], sep="\n")' | sort; }

# The key goes in as systemd's own would (a "systemd-recovery" token), so its tools know it too
add_recovery() {   # DEVICE KEYFILE RECOVERY-KEY
    local f before typed added=() k layout
    f="$(mktemp -p "$RUN")"; before="$(slots "$1")"
    layout="$(value "$R/etc/vconsole.conf" XKBLAYOUT)"
    [ "$(value "$R/etc/vconsole.conf" XKBVARIANT | grep -c '^latin')" = 0 ] || layout=""
    typed="$(as_typed "${layout%%,*}" <<<"$3")"
    for k in "$3" "$typed"; do
        [ -n "$k" ] || continue
        printf '%s' "$k" > "$f"
        opens "$1" "$f" || cryptsetup luksAddKey --batch-mode --key-file "$2" "$1" "$f" >/dev/null 2>&1 || { rm -f "$f"; return 1; }
    done
    rm -f "$f"
    mapfile -t added < <(comm -13 <(echo "$before") <(slots "$1"))
    [ "${#added[@]}" -gt 0 ] || return 0
    printf '{"type": "systemd-recovery", "keyslots": [%s]}' "$(printf '"%s",' "${added[@]}" | sed 's/,$//')" |
        cryptsetup token import --json-file - "$1" >/dev/null 2>&1 || true
}

disk() {
    local dev; dev="$(root_dev)"
    is_crypt "$dev" || die "the disk has no password"
    [ ! -f "$STATE/wanted" ] || die "the disk is still being encrypted: when that's done"
    under "$dev"
}

change() {
    local dev; dev="$(disk)" || exit 1
    install -d -m700 "$RUN/disk"; trap 'rm -rf "$RUN/disk"' EXIT
    (umask 077; line > "$RUN/disk/old"; line > "$RUN/disk/new")
    [ -s "$RUN/disk/new" ] || die "no new password"
    # Another person's password isn't the disk's: nothing to change
    opens "$dev" "$RUN/disk/old" || return 0
    cryptsetup luksChangeKey --batch-mode --key-file "$RUN/disk/old" "$dev" "$RUN/disk/new" >/dev/null 2>&1 ||
        die "the disk still has the old password"
}

recovery() {
    local dev key old token rest s; dev="$(disk)" || exit 1
    install -d -m700 "$RUN/disk"; trap 'rm -rf "$RUN/disk"' EXIT
    (umask 077; line > "$RUN/disk/pass")
    opens "$dev" "$RUN/disk/pass" || die "wrong password"
    old="$(recovery_slots "$dev")"
    key="$(new_key)"
    add_recovery "$dev" "$RUN/disk/pass" "$key" || die "the new key couldn't be added"
    while read -r token rest; do
        [ -n "$token" ] || continue
        for s in $rest; do cryptsetup luksKillSlot --batch-mode --key-file "$RUN/disk/pass" "$dev" "$s" >/dev/null 2>&1; done
        cryptsetup token remove --token-id "$token" "$dev" >/dev/null 2>&1
    done <<<"$old"
    echo "$key"
}

enroll() {
    local key; key="$(new_key)"
    add_recovery "$1" "$2" "$key" || die "the recovery key couldn't be added"
    echo "$key"
}

[ "${DISK_PASSWORD_LIB:-}" = 1 ] && return 0
case "${1:-}" in
    status) status; exit 0 ;;
    prepare|cancel|finish|change|recovery|enroll|wire|login-once) ;;
    *) usage >&2; exit 2 ;;
esac
[ "$(id -u)" -eq 0 ] || die "run this as root"
install -d "$RUN"
case "$1" in
    prepare) prepare "${2:?whose password}" ;;
    cancel) cancel ;;
    finish) finish ;;
    change) change ;;
    recovery) recovery ;;
    enroll) enroll "${2:?device}" "${3:?key file}" ;;
    wire) wire ;;
    login-once) [ -n "$(luks_uuid)" ] && (set -C; echo 1 > "$RUN/disk-login") 2>/dev/null ;;
esac
