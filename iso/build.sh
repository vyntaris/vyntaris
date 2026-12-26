#!/usr/bin/env bash
set -euo pipefail
SUDO=sudo; [ "$(id -u)" -eq 0 ] && SUDO=""
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ISO="$REPO/iso"
WORK="${WORK:-$HOME/.cache/vyntaris-iso}"
OUT="${OUT:-$ISO/out}"

command -v mkarchiso >/dev/null || $SUDO pacman -S --needed --noconfirm archiso

pkgfile="${VYNTARIS_PKG:-}"
if [ -z "$pkgfile" ]; then
    "$REPO/tools/package.sh"
    pkgfile="$(ls -t "$REPO"/pkg/vyntaris-*.pkg.tar.zst | head -n1)"
fi

$SUDO rm -rf "$WORK"
mkdir -p "$WORK" "$OUT"
profile="$WORK/profile"
releng=/usr/share/archiso/configs/releng
cp -R "$releng" "$profile"

# The live system is Vyntaris itself: of releng's root only what boots it from the ISO, not its rescue tools,
# networking or autologin as root. Every path added here that an install shouldn't get goes in iso/live-only.
rm -rf "$profile/airootfs"
mkdir -p "$profile/airootfs"
for f in etc/passwd etc/shadow etc/localtime etc/mkinitcpio.conf.d/archiso.conf root/.automated_script.sh \
         etc/pacman.d/hooks/uncomment-mirrors.hook etc/pacman.d/hooks/zzzz99-remove-custom-hooks-from-airootfs.hook \
         etc/systemd/system/pacman-init.service etc/systemd/system/etc-pacman.d-gnupg.mount \
         etc/systemd/system/multi-user.target.wants/pacman-init.service \
         etc/systemd/journald.conf.d/volatile-storage.conf etc/systemd/logind.conf.d/do-not-suspend.conf; do
    [ -e "$releng/airootfs/$f" ] || [ -L "$releng/airootfs/$f" ] || { echo "releng has no $f any more" >&2; exit 1; }
    mkdir -p "$profile/airootfs/${f%/*}"
    cp -a "$releng/airootfs/$f" "$profile/airootfs/$f"
done
echo vyntaris > "$profile/airootfs/etc/hostname"
echo LANG=C.UTF-8 > "$profile/airootfs/etc/locale.conf"
cp -RT "$ISO/airootfs" "$profile/airootfs"
sed -i 's/ kms / /' "$profile/airootfs/etc/mkinitcpio.conf.d/archiso.conf"
grep -q ' kms ' "$profile/airootfs/etc/mkinitcpio.conf.d/archiso.conf" && { echo "kms is still in the ISO's initramfs" >&2; exit 1; }
# No booting over the network: its hooks need nbd and mkinitcpio-nfs-utils, which the live system doesn't have
sed -i 's/ archiso_pxe_[a-z]*//g' "$profile/airootfs/etc/mkinitcpio.conf.d/archiso.conf"
grep -q 'archiso_pxe' "$profile/airootfs/etc/mkinitcpio.conf.d/archiso.conf" && { echo "PXE hooks are still in the ISO's initramfs" >&2; exit 1; }

# The package built from this tree, and yay beside it (a dependency), from a repository only the build sees
repo="$WORK/repo"
mkdir -p "$repo"
cp "$pkgfile" "$repo/"
for extra in "$(dirname "$pkgfile")"/yay-bin-[0-9]*.pkg.tar.zst; do
    [ -e "$extra" ] && cp "$extra" "$repo/"
done
repo-add -q "$repo/vyntaris.db.tar.gz" "$repo"/*.pkg.tar.zst
# Only the build's: the live system (and so an install) keeps the pacman package's own pacman.conf, as pacstrap gave
# it, and vyntaris-setup adds Vyntaris's repository when it installs
"$REPO/system/pacman-candy.sh" "$profile/pacman.conf"
printf '\n[vyntaris]\nSigLevel = Optional TrustAll\nServer = file://%s\n' "$repo" >> "$profile/pacman.conf"

# Everything an install gets, so that it's a copy of this, and what only the ISO needs
# shellcheck source=iso/base-packages
. "$ISO/base-packages"
{
    sed -e 's/#.*//' -e 's/[[:space:]]//g' "$ISO/live-packages" "$REPO/packages.txt"
    printf '%s\n' "${BASE[@]}" "${UCODE[@]}" "${FIRMWARE[@]}" "${FIRMWARE_NVIDIA[@]}" "${FIRMWARE_AMD[@]}"
} | grep -v '^$' | sort -u > "$profile/packages.x86_64"

inst="$profile/airootfs/usr/share/desktop-installer"
mkdir -p "$inst/config" "$inst/components"
cp "$REPO/config/installer/shell.qml" "$REPO/config/installer/hyprland.lua" "$inst/"
cp "$REPO/config/installer/config/Config.qml" "$REPO/config/quickshell/config/Theme.qml" \
    "$REPO/config/quickshell/config/Tr.qml" "$REPO/config/quickshell/config/Palettes.js" \
    "$REPO/config/quickshell/config/Motion.js" "$inst/config/"
cp "$REPO"/config/quickshell/components/* "$inst/components/"
cp -R "$REPO/config/quickshell/i18n" "$inst/"
cp "$REPO/config/quickshell/assets/wallpapers/default.jpg" "$inst/wallpaper.jpg"
cp "$REPO/packages.txt" "$ISO/base-packages" "$ISO/live-only" "$inst/"
# The cursor theme comes with the vyntaris package, which the live system has

install -Dm644 "$REPO/system/os-release" "$profile/airootfs/etc/os-release"
grep -rl "Arch Linux" "$profile/efiboot" "$profile/grub" "$profile/syslinux" 2>/dev/null |
    xargs -r sed -i 's/Arch Linux install medium/Vyntaris/g; s/Arch Linux/Vyntaris/g' || true

version="$(bsdtar -xOf "$pkgfile" .PKGINFO | sed -n 's/^pkgver = \(.*\)-[^-]*$/\1/p')"
[ -n "$version" ] || version="$(cat "$REPO/VERSION")"
# The installer says which Vyntaris it puts on, at the top.
echo "$version" > "$inst/version"
sed -i \
    -e 's/^iso_name=.*/iso_name="vyntaris"/' \
    -e "s/^iso_version=.*/iso_version=\"$version\"/" \
    -e 's/^iso_label=.*/iso_label="VYNTARIS_$(date --date="@${SOURCE_DATE_EPOCH:-$(date +%s)}" +%Y%m)"/' \
    -e 's/^iso_application=.*/iso_application="Vyntaris live and install medium"/' \
    -e '/^file_permissions=(/a\  ["/usr/local/bin/install-desktop"]="0:0:755"' \
    -e '/^file_permissions=(/a\  ["/usr/local/bin/fix-keyring"]="0:0:755"' \
    -e '/^file_permissions=(/a\  ["/usr/local/bin/installer"]="0:0:755"' \
    -e '/^file_permissions=(/a\  ["/usr/local/bin/installer-shell"]="0:0:755"' \
    -e '/^file_permissions=(/a\  ["/usr/local/bin/repair-desktop"]="0:0:755"' \
    -e '/^file_permissions=(/a\  ["/usr/local/bin/vyntaris-shrink"]="0:0:755"' \
    -e '/^file_permissions=(/a\  ["/usr/local/bin/vyntaris-shrink-info"]="0:0:755"' \
    -e '/^file_permissions=(/a\  ["/usr/local/lib/vyntaris-live/setup"]="0:0:755"' \
    -e '/choose-mirror\|Installation_guide\|livecd-sound\|\/root\/.gnupg/d' \
    "$profile/profiledef.sh"

echo 'kernel_params_x86_64="cow_spacesize=2G"' >> "$profile/profiledef.sh"
# zstd, not releng's xz: the whole desktop is in it now, and xz is slow to pack, to start apps from and to copy
# onto the disk at install
echo "airootfs_image_tool_options=('-comp' 'zstd' '-Xcompression-level' '15' '-b' '1M')" >> "$profile/profiledef.sh"
# The whole desktop is too big to copy into memory at every boot.
grep -rl 'archisobasedir=%INSTALL_DIR%' "$profile/efiboot" "$profile/grub" "$profile/syslinux" 2>/dev/null |
    xargs -r sed -i 's/archisobasedir=%INSTALL_DIR%/& copytoram=n/'

$SUDO mkarchiso -v -r -w "$WORK/work" -o "$OUT" "$profile"
$SUDO chown "$(id -u):$(id -g)" "$OUT"/*.iso
ls -l "$WORK"/work/efiboot.img "$WORK"/work/iso/arch/x86_64/airootfs.sfs "$WORK"/work/iso/arch/boot/x86_64/* 2>/dev/null || true
$SUDO rm -rf "$WORK"
ls -lh "$OUT"/*.iso
