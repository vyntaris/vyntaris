#!/bin/bash
exec >/dev/ttyS1 2>&1
user="${1:-tester}"
dual="${2:-}"
fail=0
say() { echo "CI: $*"; }
bad() { echo "CI: FAIL $*"; fail=1; }
wait_for() {
    local secs="$1"; shift
    for ((i = 0; i < secs; i += 2)); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done
    return 1
}

say "booted $(uname -r)"
say "ENTRY=$(tail -c +5 /sys/firmware/efi/efivars/LoaderEntrySelected-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f 2>/dev/null | tr -d '\000')"

modprobe qemu_fw_cfg 2>/dev/null
action="$(cat /sys/firmware/qemu_fw_cfg/by_name/opt/vyntaris/action/raw 2>/dev/null)"
if [ "$action" = bad-update ]; then
    timeout 300 systemctl is-system-running --wait >/dev/null 2>&1
    /usr/lib/vyntaris/update-guard pre | sed 's/^/CI:    /'
    mv /usr/bin/Hyprland /usr/bin/Hyprland.off
    /usr/lib/vyntaris/update-guard post | sed 's/^/CI:    /'
    say "update-guard: $(cat /var/lib/vyntaris/update-guard.json)"
    ls /boot/EFI/Linux /boot/loader/entries | sed 's/^/CI:    /'
    say "BAD-UPDATE-DONE"
    sync; systemctl reboot
    exit 0
fi
dp=/usr/lib/vyntaris/disk-password
case "$action" in
    protect)
        timeout 300 systemctl is-system-running --wait >/dev/null 2>&1
        say "before: $($dp status)"
        # Something to encrypt, and to look at afterwards
        head -c 3G /dev/urandom > /home/filler; md5sum /home/filler > /home/filler.md5
        echo wrong | $dp prepare "$user" && bad "it took a wrong password"
        cancel="$(echo test | $dp prepare "$user" && $dp status && $dp cancel && $dp status)"; say "ready, then cancelled: $(tr '\n' ' ' <<<"$cancel")"
        grep -q rd.luks /etc/kernel/cmdline && bad "cancelling left the kernel's line"
        timeshift --create --scripted --comments "before the password" >/dev/null 2>&1
        echo test | $dp prepare "$user" > /home/recovery || bad "prepare failed"
        say "recovery key: $(cat /home/recovery)"
        say "after: $($dp status)"; grep ^HOOKS /etc/mkinitcpio.conf | sed 's/^/CI:    /'; sed 's/^/CI:    /' /etc/kernel/cmdline
        [ "$fail" = 0 ] && say "PROTECT-READY"
        sync; systemctl poweroff; exit 0 ;;
    later)
        # Enter without a password: starts as it was, and without waiting for a disk that isn't there
        say "$($dp status), up after $(cut -d. -f1 /proc/uptime) s"
        journalctl -b -u vyntaris-encrypt --no-pager -o cat | sed 's/^/CI:    /'
        [ "$(findmnt -no SOURCE / | cut -c1-8)" = /dev/vda ] && say "LATER"
        sync; systemctl poweroff; exit 0 ;;
    encrypt)
        for ((i = 0; i < 100; i++)); do
            s="$($dp status)"; say "$s"
            case "$s" in *working*'"percent": 0,'*) ;; *working*) say "ENCRYPTING"; exit 0 ;; esac
            sleep 1
        done
        journalctl -b -u vyntaris-disk-password -u vyntaris-encrypt --no-pager -o cat | sed 's/^/CI:    /'; exit 0 ;;
    encrypt-on)
        for ((i = 0; i < 600; i++)); do case "$($dp status)" in *'"on"'*) break ;; esac; sleep 2; done
        journalctl -b -u vyntaris-disk-password -u vyntaris-encrypt --no-pager -o cat | sed 's/^/CI:    /'
        say "now: $($dp status)"
        md5sum --quiet -c /home/filler.md5 && say "the files are as they were" || bad "the files changed"
        btrfs scrub start -B / | sed 's/^/CI:    /'
        rm -f /home/filler
        grep -h "rd.luks" /etc/kernel/cmdline >/dev/null || bad "the kernel's line doesn't open the disk"
        dev="$(lsblk -lnpo NAME,FSTYPE | awk '$2 == "crypto_LUKS" {print $1; exit}')"
        tr -d '\n' < /home/recovery | cryptsetup open --test-passphrase --key-file - "$dev" && say "the recovery key opens it" || bad "the recovery key doesn't open it"
        opens() { printf '%s' "$1" | cryptsetup open --test-passphrase --key-file - "$dev" 2>/dev/null; }
        printf 'test\nother one\n' | $dp change
        opens "other one" && ! opens test && say "its password changed" || bad "its password didn't change"
        printf 'not it\nx\n' | $dp change && ! opens x && say "… not with a wrong one" || bad "a wrong password changed it"
        key="$(echo "other one" | $dp recovery)"
        opens "$key" && ! opens "$(cat /home/recovery)" && say "a new recovery key, the old one gone" || bad "the new recovery key: $key"
        printf 'other one\ntest\n' | $dp change; opens test || bad "its password didn't change back"
        cryptsetup luksDump "$dev" | grep -iE 'require|^  [0-9]|size' | sed 's/^/CI:    /'
        mkdir -p /mnt/top; mount -o subvolid=5 /dev/mapper/root /mnt/top
        for f in /mnt/top/timeshift-btrfs/snapshots/*/@/etc/kernel/cmdline; do grep -q rd.luks "$f" && say "snapshot: opens the disk" || bad "a snapshot that couldn't: $f"; done
        umount /mnt/top
        [ "$fail" = 0 ] && say "PROTECTED"
        sync; systemctl poweroff; exit 0 ;;
esac
sb="$(od -An -tu1 -j4 -N1 /sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c 2>/dev/null | tr -d ' ')"
say "SECURE-BOOT=$([ "$sb" = 1 ] && echo on || echo off)"
command -v sbctl >/dev/null && sbctl verify 2>&1 | sed 's/^/CI:    /'
say "system: $(timeout 300 systemctl is-system-running --wait 2>/dev/null)"
failed="$(systemctl --failed --no-legend --plain | awk '{print $1}')"
for u in $failed; do bad "unit $u"; journalctl -b -u "$u" -n 6 --no-pager -o cat | sed 's/^/CI:    /'; done

grep -q '^NAME="Vyntaris"' /etc/os-release && say "os-release: $(. /etc/os-release; echo "$PRETTY_NAME $VERSION_ID")" || bad "os-release isn't Vyntaris"
pacman -Q vyntaris >/dev/null && say "$(pacman -Q vyntaris)" || bad "the vyntaris package isn't installed"
grep -q '^\[vyntaris\]' /etc/pacman.conf && say "the [vyntaris] repository is set" || bad "no [vyntaris] repository in pacman.conf"
sed -n '/^\[vyntaris\]/,/^\[/p' /etc/pacman.conf | grep -q '^SigLevel = Required' && say "it takes only signed packages" || bad "the [vyntaris] repository doesn't require signatures"
pacman-key --list-keys "$(cut -d: -f1 /usr/share/pacman/keyrings/vyntaris-trusted)" >/dev/null 2>&1 && say "pacman has Vyntaris's key" || bad "Vyntaris's signing key isn't in pacman's keyring"
[ -f /boot/EFI/Linux/vyntaris.efi ] && say "boot image vyntaris.efi" || bad "no /boot/EFI/Linux/vyntaris.efi"
[ "$(plymouth-set-default-theme 2>/dev/null)" = island ] && say "boot splash: island" || bad "the boot splash isn't set"
drv="$(/usr/lib/vyntaris/drivers 2>&1)"
if python3 -c 'import json,sys; d={x["id"]: x for x in json.load(sys.stdin)["devices"]}; sys.exit(0 if "vm-guest" in d and not d["vm-guest"]["missing"] else 1)' <<<"$drv"; then
    say "drivers: the virtual machine's guest tools are installed"
else bad "drivers: $drv"; fi
systemctl is-enabled -q vyntaris-drivers.timer && say "drivers: checked after every start" || bad "vyntaris-drivers.timer isn't enabled"

st="$(cat /var/lib/vyntaris/update-guard.json 2>/dev/null)"
grep -qE '"protected": ?true' <<<"$st" && say "safe updates: on" || bad "safe updates are off: $st"
if [ -f /var/lib/vyntaris/last-rollback ]; then
    say "ROLLED-BACK $(tr '\n' ' ' < /var/lib/vyntaris/last-rollback)"
    [ -x /usr/bin/Hyprland ] && say "the undone update's damage is gone" || bad "Hyprland is still missing after the rollback"
    compgen -G "/boot/EFI/Linux/vyntaris+*.efi" >/dev/null && bad "the failed update's boot image is still there" || say "the boot image is the one from before the update"
    [ -e /boot/loader/entries/vyntaris-rollback.conf ] && bad "the entry to undo it is still on the menu" || say "the boot menu's entry to undo it is gone"
fi
[ -f "/home/$user/.local/state/vyntaris/user-setup" ] && say "user setup done" || bad "vyntaris-user-setup never ran for $user"

if [ "$dual" = dual ]; then
    other="$(lsblk -lnpo NAME,LABEL | awk '$2 == "other" {print $1}')"
    if [ -n "$other" ] && mount -o ro "$other" /mnt 2>/dev/null; then
        [ "$(cat /mnt/marker 2>/dev/null)" = "the other system's" ] && say "the other system's partition is untouched" || bad "the other system's partition lost its contents"
        umount /mnt
    else bad "the other system's partition is gone"; fi
    findmnt -n /efi >/dev/null && say "the shared EFI partition is on /efi" || bad "no /efi"
    [ -f /efi/EFI/Microsoft/Boot/bootmgfw.efi ] && say "the other system's boot manager is still there" || bad "the other system's boot manager is gone"
    entries="$(bootctl list --no-pager 2>/dev/null)"
    grep -q "auto-windows\|Windows Boot Manager" <<<"$entries" && say "the boot menu lists the other system" || bad "the boot menu doesn't list the other system"
    grep -q "vyntaris.efi" <<<"$entries" && say "the boot menu lists Vyntaris" || bad "the boot menu doesn't list Vyntaris"
    t="$(sed -n 's/^timeout *//p' /efi/loader/loader.conf 2>/dev/null)"
    [ "${t:-0}" -gt 0 ] 2>/dev/null && say "the boot menu shows for $t s" || bad "the boot menu is hidden (timeout ${t:-not set})"
fi

if grep -q "rd.luks.name=" /proc/cmdline; then
    say "disk: $($dp status), $(lsblk -no NAME,TYPE,FSTYPE | tr -s ' \n' ' ')"
    wait_for 60 pgrep -u "$user" -x Hyprland && say "ONE-PASSWORD: the disk's logged in too" || bad "the disk's password didn't log in"
    [ "$(stat -c %a /run/vyntaris/disk-login)" = 644 ] || bad "/run/vyntaris/disk-login: $(stat -c %a /run/vyntaris/disk-login)"
    say "failed logins: $(faillock --user "$user" | grep -c V)"
elif wait_for 180 pgrep -u greeter -f "qs -p /etc/greetd/greeter"; then say "login screen up"; else
    bad "no login screen"; journalctl -b -u greetd -n 15 --no-pager -o cat | sed 's/^/CI:    /'
fi
sleep 8
say "READY-FOR-LOGIN"

uid="$(id -u "$user")"
wait_for 240 pgrep -u "$user" -f "qs -c vyntaris" || true
pgrep -u "$user" -x Hyprland >/dev/null && say "Hyprland running" || bad "no Hyprland session for $user"
sleep 30
for u in vyntaris-shell.service vyntaris-wallpaper.service; do
    systemctl --user -M "$user@" is-active -q "$u" && say "$u active" || bad "$u isn't active"
done
for u in $(systemctl --user -M "$user@" --failed --no-legend --plain 2>/dev/null | awk '{print $1}'); do bad "user unit $u"; done
log="$(journalctl -b _SYSTEMD_USER_UNIT=vyntaris-shell.service _SYSTEMD_USER_UNIT=vyntaris-wallpaper.service --no-pager -o cat | sed 's/\x1b\[[0-9;]*m//g')"
errs="$(grep -E "^ ERROR( scene| qml)?:|Failed to load configuration|is not a type|non-existent property|Invalid property|Expected token|is not installed|ReferenceError|SyntaxError|TypeError|Cannot assign" <<<"$log")"
if [ -n "$errs" ]; then bad "the shell logged errors:"; sed 's/^/CI:    /' <<<"$errs" | head -20; else say "the shell logged no errors"; fi
say "the shell logged $(grep -c " WARN " <<<"$log") warnings"
grep " WARN " <<<"$log" | sort | uniq -c | sort -rn | head -8 | sed 's/^/CI:    /'
sig="$(ls "/run/user/$uid/hypr" 2>/dev/null | head -n1)"
cfg="$(runuser -u "$user" -- env XDG_RUNTIME_DIR="/run/user/$uid" HYPRLAND_INSTANCE_SIGNATURE="$sig" hyprctl configerrors 2>&1)"
if [ -z "$(tr -d '[:space:]' <<<"$cfg")" ] || grep -qi "no errors" <<<"$cfg"; then say "Hyprland's config: no errors"; else
    bad "Hyprland's config:"; sed 's/^/CI:    /' <<<"$cfg" | head -10
fi

say "CHECK-RESULT=$([ "$fail" = 0 ] && echo ok || echo fail)"
