#!/usr/bin/bash
# The start after the disk's password was turned on. Nothing is touched until the same password was given here too,
# with this keyboard: then the header goes in, and the system starts from the encrypted disk. The rest is done with
# the computer in use (disk-password finish), which needs the password again after a power cut: so it's left in /run.
set -u
CONF=/etc/vyntaris-disk-password
RUN=/run/vyntaris
part="" luks=""
while IFS='=' read -r k v; do
    case "$k" in partuuid) part="$v" ;; luks) luks="$v" ;; esac
done < "$CONF"
dev="/dev/disk/by-partuuid/$part"
SPARE=$((32 * 1024 * 1024))

log() { echo "vyntaris-encrypt: $*"; }
# As it was: the system starts without encryption, and Settings still offers it
leave() { log "$*"; rm -rf "$RUN/disk"; exit 0; }
# From the splash itself: through systemd, Enter without a password never comes back
prompt() {
    if plymouth --ping 2>/dev/null; then plymouth ask-for-password --prompt="Disk password"
    else systemd-ask-password --timeout=0 --id=vyntaris-disk "Disk password"; fi
}
ask() { prompt | tr -d '\n' > "$RUN/disk/pass"; [ -s "$RUN/disk/pass" ]; }
# This start's login asks as usual: the password isn't where PAM looks for it (disk-password login-once)
keep() { cp "$RUN/disk/pass" "$RUN/disk-pass"; echo 1 > "$RUN/disk-login"; chmod 644 "$RUN/disk-login"; chmod 755 "$RUN"; rm -rf "$RUN/disk"; udevadm settle; }

umask 077
mkdir -p "$RUN/disk"
udevadm wait --timeout=60 "$dev" || leave "no $dev"
type="$(blkid -p -s TYPE -o value "$dev")"

if [ "$type" = crypto_LUKS ]; then
    # Begun already
    while :; do
        ask || { sleep 0.3; continue; }
        cryptsetup open --batch-mode --allow-discards --key-file "$RUN/disk/pass" "$dev" root && break
    done
    keep
    exit 0
fi
[ "$type" = btrfs ] || leave "$dev is ${type:-unknown}"

mkdir -p "$RUN/disk/top"
mount -t btrfs -o ro,subvolid=5 "$dev" "$RUN/disk/top" || leave "couldn't read $dev"
cp "$RUN/disk/top/@/var/lib/vyntaris/disk-password/check" "$RUN/disk/check"
umount "$RUN/disk/top"
[ -s "$RUN/disk/check" ] || leave "not wanted any more"
size="$(blockdev --getsize64 "$dev")"
used="$(btrfs inspect-internal dump-super "$dev" | sed -n 's/^dev_item\.total_bytes[[:space:]]*//p')"
[ "${used:-0}" -gt 0 ] && [ "$used" -le $((size - SPARE)) ] || leave "no room for the header"

tries=0
until ask && cryptsetup open --test-passphrase --batch-mode --key-file "$RUN/disk/pass" "$RUN/disk/check"; do
    # Enter without a password: not now
    [ -s "$RUN/disk/pass" ] || leave "not now"
    tries=$((tries + 1))
    [ "$tries" -lt 5 ] || leave "five wrong passwords"
done
cryptsetup reencrypt --batch-mode --encrypt --init-only --type luks2 --uuid "$luks" --reduce-device-size 32M \
    --key-file "$RUN/disk/pass" "$dev" || log "couldn't begin"
udevadm settle
[ "$(blkid -p -s TYPE -o value "$dev")" = crypto_LUKS ] || leave "it stays as it was"
cryptsetup open --batch-mode --allow-discards --key-file "$RUN/disk/pass" "$dev" root || log "begun, but it doesn't open"
keep
log "begun"
