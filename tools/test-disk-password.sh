#!/usr/bin/env bash
# The disk's password, the parts that need no disk: the kernel's line and the hooks (also again, also taken back),
# the keyboard at the prompt, the recovery key and how it's typed without Latin letters, one login per start.
# Encrypting itself: VM_ENCRYPT=1 and VM_PROTECT=1 tools/vm-test.sh.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
ok() { echo "   ok    $*"; }
no() { echo "   FAIL  $*"; fails=$((fails + 1)); }
same() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1: wanted [$3], got [$2]"; fi; }

export DISK_PASSWORD_ROOT="$T" DISK_PASSWORD_LIB=1
export VYNTARIS_JSON="${VYNTARIS_JSON:-$REPO/rust/target/release/vyntaris-json}"
[ -x "$VYNTARIS_JSON" ] || (cd "$REPO/rust" && cargo build -q --release -p vyntaris-json) || exit 1
mkdir -p "$T"/{etc/kernel,etc/pam.d,run/vyntaris,home/ana/.config/quickshell}
# shellcheck source=system/disk-password/disk-password.sh
. "$REPO/system/disk-password/disk-password.sh"
U=11111111-2222-4333-8444-555555555555

echo ":: the kernel's line"
plain="root=UUID=abcd rw rootfstype=btrfs rootflags=subvol=@ quiet splash resume=UUID=abcd resume_offset=5"
full="root=UUID=abcd rw rootfstype=btrfs rootflags=subvol=@,x-systemd.device-timeout=infinity quiet splash resume=UUID=abcd resume_offset=5 rd.luks.name=$U=root rd.luks.options=$U=discard,tries=0"
echo "$plain" > "$CMDLINE"
wire_cmdline "$CMDLINE" "$U"; same "opens the disk, and waits for the password" "$(cat "$CMDLINE")" "$full"
wire_cmdline "$CMDLINE" "$U"; same "again: the same" "$(cat "$CMDLINE")" "$full"
wire_cmdline "$CMDLINE" "$U" nofail; same "before it's encrypted: not waited for" "$(cat "$CMDLINE")" "$full,nofail"
same "its UUID read back" "$(luks_uuid)" "$U"
same "taken back: as it was" "$(unwired "$CMDLINE")" "$plain"
inst="$(sed -n 's/^\[ -z "$crypt_part" \] || cmdline+="\(.*\)"$/\1/p' "$REPO/iso/airootfs/usr/local/bin/install-desktop")"
same "the installer writes the same" "rootflags=subvol=@${inst//\$crypt_uuid/$U}" \
    "rootflags=subvol=@,x-systemd.device-timeout=infinity rd.luks.name=$U=root rd.luks.options=$U=discard,tries=0"

echo ":: the boot image's hooks"
echo 'HOOKS=(base systemd plymouth autodetect microcode modconf kms keyboard sd-vconsole block filesystems fsck vyntaris-rollback)' > "$HOOKS"
want='HOOKS=(base systemd plymouth keyboard autodetect microcode modconf kms sd-vconsole block sd-encrypt filesystems fsck vyntaris-rollback)'
wire_hooks "$HOOKS"; same "sd-encrypt after the disks, every keyboard" "$(cat "$HOOKS")" "$want"
wire_hooks "$HOOKS"; same "again: the same" "$(cat "$HOOKS")" "$want"

echo ":: the keyboard at the prompt"
echo 'ana:x:1000:1000::/home/ana:/bin/zsh' > "$T/etc/passwd"
echo '{"input": {"kbLayout": "rs,us", "kbVariant": "latin,"}}' > "$T/home/ana/.config/quickshell/settings.json"
echo KEYMAP=us > "$T/etc/vconsole.conf"
wire_keyboard; same "the desktop's first layout" "$(paste -sd' ' "$T/etc/vconsole.conf")" "KEYMAP=us XKBLAYOUT=rs XKBVARIANT=latin"
wire_keyboard; same "again: the same" "$(grep -c . "$T/etc/vconsole.conf")" 3
printf 'KEYMAP=de-latin1\n' > "$T/etc/vconsole.conf"; rm "$T/home/ana/.config/quickshell/settings.json"
wire_keyboard; same "no settings: the console's" "$(value "$T/etc/vconsole.conf" XKBLAYOUT)" de

echo ":: the recovery key"
printf '\x01\x23\x45\x67\x89\xab\xcd\xef\x01\x23\x45\x67\x89\xab\xcd\xef' > "$T/bytes"
same "written in letters every Latin keyboard has in one place" "$(modhex "$T/bytes")" cbde-fghi-jkln-rtuv-cbde-fghi-jkln-rtuv
k="$(new_key)"; if [[ "$k" =~ ^([cbdefghijklnrtuv]{4}-){7}[cbdefghijklnrtuv]{4}$ ]]; then ok "a new one: $k"; else no "a new one: $k"; fi
[ "$k" != "$(new_key)" ] && ok "… another each time" || no "the same key twice"
same "typed on a Russian keyboard" "$(as_typed ru <<<cbde-rtuv)" "сиву-кегм"
same "typed on a Serbian Cyrillic one" "$(LC_ALL=C as_typed rs <<<cbde-rtuv)" "цбде-ртув"
same "Latin keyboards need no second one" "$(as_typed de <<<cbde-rtuv)" ""

echo ":: the login right after the disk's password"
pamline() { sed -n 's/.*\(auth .*login-once\).*/\1/p' "$REPO/system/bin/vyntaris-setup" | head -1; }
[ -n "$(pamline)" ] && ok "PAM asks login-once first" || no "login-once isn't in PAM's file"
# greetd starts the greeter without a login: PAM must let it, whatever login-once says
greeter_starts() {
    mkdir -p "$1"
    printf 'auth requisite pam_nologin.so\n%s pam_exec.so quiet %s\nauth optional pam_permit.so\nauth required pam_permit.so\n' \
        "$(sed -n 's/.*\(auth  *\[[^]]*\]\) pam_exec.so quiet .*login-once.*/\1/p' "$REPO/system/bin/vyntaris-setup" | head -1)" "$2" > "$1/greetd"
    python3 - "$1" <<'PY'
import ctypes, getpass, sys
pam = ctypes.CDLL("libpam.so.0")
Conv = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p)
class Conversation(ctypes.Structure):
    _fields_ = [("ask", Conv), ("data", ctypes.c_void_p)]
talk, h = Conversation(Conv(lambda *a: 19), None), ctypes.c_void_p()
if pam.pam_start_confdir(b"greetd", getpass.getuser().encode(), ctypes.byref(talk), sys.argv[1].encode(), ctypes.byref(h)):
    sys.exit(2)
sys.exit(pam.pam_setcred(h, 2))
PY
}
for said in true false; do
    greeter_starts "$T/pam-$said" "/bin/$said" && ok "the login screen starts (login-once: $said)" || no "PAM stops the login screen (login-once: $said)"
done
once() { (set -C; echo 1 > "$RUN/disk-login") 2>/dev/null; }
once && ok "once" || no "not even once"
once && no "twice" || ok "not twice"

echo
[ "$fails" = 0 ] && echo "disk password: all checks passed" || echo "disk password: $fails failed"
exit $((fails > 0))
