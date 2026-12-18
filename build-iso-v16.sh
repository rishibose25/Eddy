#!/usr/bin/env bash
set -euo pipefail

# ---------------------------------------------------------------------------
# Eddy ISO Builder (v16)
# Latest supported Ubuntu LTS + Ubuntu Mainline Kernel (default, skips -rc builds,
# keeps current + 1 fallback kernel after health checks pass, exact purge match)
# + Btrfs (@ root, separate @home, @flatpak, @snapshots, writable @rollback)
# + automatic promotion of @rollback -> @ on boot (with refreshed @rollback)
# + explicit btrfs preload in /etc/initramfs-tools/modules
# + EDDY_SNAPSHOT_KEEP=1 + monthly Btrfs scrub & light balance timer
# + update-triggered eddy-safe-update (runs only when pending updates exist
#   in APT/Mesa/COSMIC, Flatpak, or stable Mainline kernel) + post-update
#   health checks & automatic Btrfs rollback on failure
# + systemd-boot (Pop!_OS-style Space-key boot menu with writable @rollback entry)
# + Secure Boot (sbctl auto-sign on kernel install + single-prompt Setup Mode enroll)
# + live user + Calamares disk-picker launcher (by-id, nvme, mmcblk, sda/vda)
# + eddy_rootmount Python job mirrored in /etc & /usr/lib/calamares/modules/,
#   explicit shellprocess@btrfs_umount (sync && (umount -R /mnt || umount -lf -R /mnt)),
#   mount.conf, unpackfs.conf, users.conf (password-required sudo), offline welcome/locale/keyboard
# + upfront host preflight checks (mformat + GRUB UEFI/BIOS module directories)
# + GRUB live ISO entry + safe-graphics (nomodeset) fallback entry
# + Wayland portals + gnome-keyring + COSMIC + kisak-mesa + git + wget
# ---------------------------------------------------------------------------
DISTRO_NAME="Eddy"
DISTRO_SLUG="eddy"
UBUNTU_LTS_METADATA_URL="https://changelogs.ubuntu.com/meta-release-lts"
UBUNTU_RELEASES_URL="https://releases.ubuntu.com"
UBUNTU_MIRROR="http://archive.ubuntu.com/ubuntu"
MESA_PPA="${MESA_PPA:-ppa:kisak/kisak-mesa}" # Override with ppa:kisak/turtle for slower updates
MAINLINE_KVER="${MAINLINE_KVER:-latest}"     # Override with e.g. v7.3.5 to pin a specific release
EDDY_SNAPSHOT_KEEP="${EDDY_SNAPSHOT_KEEP:-1}"

resolve_ubuntu_lts_base() {
  local metadata releases series
  metadata="$(curl -fsSL "${UBUNTU_LTS_METADATA_URL}")" || {
    echo "Failed to fetch Ubuntu LTS release metadata." >&2
    return 1
  }

  read -r DISTRO_VERSION UBUNTU_SUITE < <(
    printf '%s\n' "${metadata}" |
      awk -F': ' '
        function emit() {
          if (supported == "1" && version ~ /^[0-9][0-9][.]04([.][0-9]+)?$/)
            print version, dist
        }
        /^$/ { emit(); version = ""; dist = ""; supported = ""; next }
        $1 == "Version" { version = $2 }
        $1 == "Dist" { dist = $2 }
        $1 == "Supported" { supported = $2 }
        END { emit() }
      ' |
      sort -k1,1V |
      tail -n 1
  )

  if [[ -z "${DISTRO_VERSION:-}" || -z "${UBUNTU_SUITE:-}" ]]; then
    echo "Could not determine the latest supported Ubuntu LTS release." >&2
    return 1
  fi

  if [[ "${DISTRO_VERSION}" == *.*.* ]]; then
    series="${DISTRO_VERSION%.*}"
  else
    series="${DISTRO_VERSION}"
  fi

  releases="$(curl -fsSL "${UBUNTU_RELEASES_URL}/${series}/")" || {
    echo "Failed to fetch published Ubuntu ${series} release versions." >&2
    return 1
  }
  DISTRO_VERSION="$(
    printf '%s\n' "${releases}" |
      grep -Eo "ubuntu-${series}([.][0-9]+)?-[[:alnum:]-]+\\.iso" |
      sed -E 's/^ubuntu-//; s/-.*$//' |
      sort -V |
      tail -n 1
  )"
  if [[ -z "${DISTRO_VERSION}" ]]; then
    echo "Could not determine the latest published Ubuntu ${series} point release." >&2
    return 1
  fi

  echo "==> Using Ubuntu ${DISTRO_VERSION} LTS (${UBUNTU_SUITE})..."
}

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: sudo bash $0" >&2
  exit 1
fi

for cmd in debootstrap mksquashfs xorriso grub-mkrescue mformat unzip curl chroot mount umount; do
  command -v "${cmd}" >/dev/null 2>&1 || {
    echo "Missing required host tool: ${cmd}" >&2
    exit 1
  }
done

if [[ ! -d /usr/lib/grub/x86_64-efi ]]; then
  echo "Missing UEFI GRUB modules (/usr/lib/grub/x86_64-efi). Install grub-efi-amd64-bin." >&2
  exit 1
fi

if [[ ! -d /usr/lib/grub/i386-pc ]]; then
  echo "Missing BIOS GRUB modules (/usr/lib/grub/i386-pc). Install grub-pc-bin." >&2
  exit 1
fi

resolve_ubuntu_lts_base

WORKDIR="${WORKDIR:-$(pwd)/work-${DISTRO_SLUG}}"
ROOTFS="${WORKDIR}/rootfs"
ISODIR="${WORKDIR}/iso"
OUT_ISO="${OUT_ISO:-$(pwd)/${DISTRO_SLUG}-${DISTRO_VERSION}-amd64.iso}"
THEME_ZIP="${THEME_ZIP:-$(pwd)/pond-theme.zip}"

cleanup_mounts() {
  set +e
  for mp in dev/pts dev proc sys run; do
    mountpoint -q "${ROOTFS}/${mp}" && umount -lf "${ROOTFS}/${mp}"
  done
}
trap cleanup_mounts EXIT

rm -rf "${WORKDIR}"
mkdir -p "${ROOTFS}" "${ISODIR}/live" "${ISODIR}/boot/grub"

echo "==> [1/7] Bootstrapping Ubuntu (${UBUNTU_SUITE}) minimal rootfs..."
# Keep --include minimal so debootstrap never trips over python3-cryptography
# pulled in by software-properties-common; apt installs it cleanly in step [4/7].
debootstrap --arch=amd64 --variant=minbase \
  --include=ca-certificates,curl,gnupg,locales,sudo \
  "${UBUNTU_SUITE}" "${ROOTFS}" "${UBUNTU_MIRROR}"

cat > "${ROOTFS}/etc/apt/sources.list" <<EOF
deb ${UBUNTU_MIRROR} ${UBUNTU_SUITE} main restricted universe multiverse
deb ${UBUNTU_MIRROR} ${UBUNTU_SUITE}-updates main restricted universe multiverse
deb ${UBUNTU_MIRROR} ${UBUNTU_SUITE}-security main restricted universe multiverse
deb ${UBUNTU_MIRROR} ${UBUNTU_SUITE}-backports main restricted universe multiverse
EOF

echo "==> [2/7] Blocking snapd, pinning out stock kernels, preloading btrfs, and writing Eddy configs..."
mkdir -p \
  "${ROOTFS}/etc/apt/preferences.d" \
  "${ROOTFS}/etc/apt/apt.conf.d" \
  "${ROOTFS}/etc/kernel/postinst.d" \
  "${ROOTFS}/etc/initramfs/post-update.d" \
  "${ROOTFS}/etc/initramfs-tools" \
  "${ROOTFS}/etc/systemd/system" \
  "${ROOTFS}/etc/fonts" \
  "${ROOTFS}/etc/xdg/autostart" \
  "${ROOTFS}/etc/skel/.config/cosmic" \
  "${ROOTFS}/usr/local/share/fonts/eddy" \
  "${ROOTFS}/usr/share/backgrounds/eddy" \
  "${ROOTFS}/usr/share/applications" \
  "${ROOTFS}/etc/calamares/modules/eddy_rootmount" \
  "${ROOTFS}/usr/lib/calamares/modules/eddy_rootmount" \
  "${ROOTFS}/usr/local/sbin" \
  "${ROOTFS}/usr/local/bin" \
  "${ROOTFS}/var/lib/eddy" \
  "${ROOTFS}/.snapshots"

# Explicitly preload btrfs in early initramfs
touch "${ROOTFS}/etc/initramfs-tools/modules"
grep -qx 'btrfs' "${ROOTFS}/etc/initramfs-tools/modules" || echo 'btrfs' >> "${ROOTFS}/etc/initramfs-tools/modules"

cat > "${ROOTFS}/etc/apt/preferences.d/nosnap.pref" <<'EOF'
Package: snapd
Pin: release a=*
Pin-Priority: -10
EOF

# Keep Ubuntu Mainline kernels as the default instead of Ubuntu meta-kernels
cat > "${ROOTFS}/etc/apt/preferences.d/eddy-mainline-kernel.pref" <<'EOF'
Package: linux-generic linux-image-generic linux-headers-generic linux-generic-hwe-* linux-image-generic-hwe-* linux-headers-generic-hwe-*
Pin: release o=Ubuntu
Pin-Priority: -10
EOF

cat > "${ROOTFS}/etc/os-release" <<EOF
NAME="${DISTRO_NAME}"
PRETTY_NAME="${DISTRO_NAME} ${DISTRO_VERSION} LTS"
ID=${DISTRO_SLUG}
ID_LIKE="ubuntu debian"
VERSION_ID="${DISTRO_VERSION}"
VERSION="${DISTRO_VERSION} LTS"
VERSION_CODENAME="${UBUNTU_SUITE}"
UBUNTU_CODENAME="${UBUNTU_SUITE}"
HOME_URL="https://example.org/${DISTRO_SLUG}"
EOF

cat > "${ROOTFS}/etc/environment" <<'EOF'
MOZ_ENABLE_WAYLAND=1
ELECTRON_OZONE_PLATFORM_HINT=auto
QT_QPA_PLATFORM=wayland;xcb
EOF

cat > "${ROOTFS}/etc/fonts/local.conf" <<'EOF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <alias>
    <family>sans-serif</family>
    <prefer><family>Inter</family></prefer>
  </alias>
  <alias>
    <family>system-ui</family>
    <prefer><family>Inter</family></prefer>
  </alias>
  <alias>
    <family>monospace</family>
    <prefer><family>JetBrains Mono</family></prefer>
  </alias>
</fontconfig>
EOF

cat > "${ROOTFS}/etc/xdg/mimeapps.list" <<'EOF'
[Default Applications]
x-scheme-handler/http=zen.desktop
x-scheme-handler/https=zen.desktop
text/html=zen.desktop
application/xhtml+xml=zen.desktop
EOF

# Live-only user setup (runs only when booted from the live ISO via boot=live)
cat > "${ROOTFS}/usr/local/sbin/eddy-live-setup" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

grep -qw 'boot=live' /proc/cmdline || exit 0

if ! id -u eddy >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G sudo,video,audio,render,netdev,plugdev eddy
  echo "eddy:eddy" | chpasswd
  echo "eddy ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/90-eddy-live
  chmod 0440 /etc/sudoers.d/90-eddy-live
fi
EOF
chmod +x "${ROOTFS}/usr/local/sbin/eddy-live-setup"

cat > "${ROOTFS}/etc/systemd/system/eddy-live-setup.service" <<'EOF'
[Unit]
Description=Create temporary Eddy live session user when booted from live media
ConditionKernelCommandLine=boot=live
Before=display-manager.service cosmic-greeter.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/eddy-live-setup
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

# Automatic promotion when the user boots into the Space-menu @rollback subvolume:
# replaces the broken @ subvolume with a fresh clone of the running @rollback root,
# refreshes @rollback as a clean recovery clone of @, re-syncs systemd-boot entries
# and Secure Boot signatures, and leaves @home untouched.
cat > "${ROOTFS}/usr/local/sbin/eddy-rollback-promote" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

grep -q 'rootflags=subvol=@rollback' /proc/cmdline || exit 0
[[ "$(findmnt -n -o FSTYPE / 2>/dev/null || true)" == "btrfs" ]] || exit 0

LOG_FILE="/var/log/eddy-update.log"
log() {
  printf '[%s] %s\n' "$(date -Iseconds)" "$*" | tee -a "${LOG_FILE}" >/dev/null
}

ROOT_DEV="$(findmnt -n -o SOURCE / | sed 's/\[.*\]$//')"
TOP_MNT="$(mktemp -d /run/eddy-btrfs-promote.XXXXXX)"
mount -o subvolid=5 "${ROOT_DEV}" "${TOP_MNT}"
trap 'umount -lf "${TOP_MNT}" >/dev/null 2>&1 || true; rmdir "${TOP_MNT}" >/dev/null 2>&1 || true' EXIT

if [[ -d "${TOP_MNT}/@rollback" ]]; then
  log "Booted from @rollback; promoting @rollback to primary @ subvolume (@home untouched)..."
  if [[ -d "${TOP_MNT}/@.failed" ]]; then
    btrfs subvolume delete "${TOP_MNT}/@.failed" >/dev/null 2>&1 || true
  fi
  if [[ -d "${TOP_MNT}/@" ]]; then
    mv "${TOP_MNT}/@" "${TOP_MNT}/@.failed"
  fi
  btrfs subvolume snapshot "${TOP_MNT}/@rollback" "${TOP_MNT}/@" >/dev/null
  btrfs subvolume delete "${TOP_MNT}/@.failed" >/dev/null 2>&1 || true

  if [[ -d "${TOP_MNT}/@rollback" ]]; then
    btrfs subvolume delete "${TOP_MNT}/@rollback" >/dev/null 2>&1 || true
  fi
  btrfs subvolume snapshot "${TOP_MNT}/@" "${TOP_MNT}/@rollback" >/dev/null

  if [[ -x /usr/local/sbin/eddy-boot-entries ]]; then
    /usr/local/sbin/eddy-boot-entries || true
  fi
  if [[ -x /usr/local/sbin/eddy-secureboot-sign ]]; then
    /usr/local/sbin/eddy-secureboot-sign || true
  fi
  log "Promotion complete: @ restored, @rollback refreshed, next reboot enters @."
fi
EOF
chmod +x "${ROOTFS}/usr/local/sbin/eddy-rollback-promote"

cat > "${ROOTFS}/etc/systemd/system/eddy-rollback-promote.service" <<'EOF'
[Unit]
Description=Automatically promote @rollback to @ when booted from the systemd-boot rollback entry
ConditionKernelCommandLine=rootflags=subvol=@rollback
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/eddy-rollback-promote

[Install]
WantedBy=multi-user.target
EOF

# Calamares disk-picker wrapper so users never have to export EDDY_TARGET_DISK manually
cat > "${ROOTFS}/usr/local/bin/eddy-install-launcher" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

mapfile -t DISKS < <(lsblk -dpno NAME,SIZE,MODEL,TYPE | awk '$4 == "disk" {print $1 " (" $2 " " $3 ")"}')
if [[ "${#DISKS[@]}" -eq 0 ]]; then
  zenity --error --title="Install Eddy" --text="No target disks were detected."
  exit 1
fi

CHOICE="$(zenity --list \
  --title="Install Eddy — Select Target Disk" \
  --text="WARNING: The selected disk will be erased and formatted with Btrfs (@ and separate @home)." \
  --column="Disk" \
  "${DISKS[@]}" \
  --width=560 --height=320)" || exit 0

DEV_PATH="${CHOICE%% *}"
BY_ID=""
for candidate in /dev/disk/by-id/*; do
  [[ -e "${candidate}" ]] || continue
  [[ "${candidate}" == *"-part"* ]] && continue
  if [[ "$(readlink -f "${candidate}")" == "$(readlink -f "${DEV_PATH}")" ]]; then
    BY_ID="${candidate}"
    break
  fi
done
TARGET_DISK="${BY_ID:-${DEV_PATH}}"

zenity --question \
  --title="Confirm Disk Erase" \
  --text="Erase all data on:\n${TARGET_DISK}\n\nand install Eddy 26.04 LTS?" || exit 0

exec pkexec env EDDY_TARGET_DISK="${TARGET_DISK}" DISPLAY="${DISPLAY:-}" WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-}" calamares
EOF
chmod +x "${ROOTFS}/usr/local/bin/eddy-install-launcher"

cat > "${ROOTFS}/usr/share/applications/calamares-eddy.desktop" <<'EOF'
[Desktop Entry]
Version=1.0
Type=Application
Name=Install Eddy
Comment=Install Eddy 26.04 LTS onto a disk with Btrfs and systemd-boot
Exec=/usr/local/bin/eddy-install-launcher
Icon=system-software-install
Terminal=false
Categories=System;
EOF

# First-boot Secure Boot Setup Mode enrollment helper:
# runs in any desktop session and uses a single pkexec elevation for both enroll and sign.
cat > "${ROOTFS}/usr/local/bin/eddy-secureboot-enroll-prompt" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

grep -qw 'boot=live' /proc/cmdline && exit 0
MARKER="${HOME}/.config/eddy-sb-enroll-dismissed"
[[ -f "${MARKER}" ]] && exit 0
command -v sbctl >/dev/null 2>&1 || exit 0

STATUS="$(sbctl status 2>/dev/null || true)"
if echo "${STATUS}" | grep -qiE 'Setup Mode:\s*.*Enabled'; then
  if zenity --question \
    --title="Enroll UEFI Secure Boot Keys" \
    --text="UEFI Setup Mode is active.\n\nEnroll Eddy's local signing keys (keeping Microsoft third-party keys via -m) so Mainline kernels boot with Secure Boot enabled?"; then
    pkexec /bin/bash -c 'sbctl enroll-keys -m && /usr/local/sbin/eddy-secureboot-sign' || true
  fi
  mkdir -p "$(dirname "${MARKER}")"
  touch "${MARKER}"
fi
EOF
chmod +x "${ROOTFS}/usr/local/bin/eddy-secureboot-enroll-prompt"

cat > "${ROOTFS}/etc/xdg/autostart/eddy-secureboot-enroll.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Eddy Secure Boot Key Enrollment
Exec=/usr/local/bin/eddy-secureboot-enroll-prompt
NoDisplay=true
EOF

# Btrfs snapshot & rollback manager for root subvolume (@) only.
cat > "${ROOTFS}/usr/local/sbin/eddy-snapshot" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

SNAP_DIR="/.snapshots"
STATE_FILE="/var/lib/eddy/last-update-snapshot"
KEEP_COUNT="${EDDY_SNAPSHOT_KEEP:-1}"
LOG_FILE="/var/log/eddy-update.log"

log() {
  printf '[%s] %s\n' "$(date -Iseconds)" "$*" | tee -a "${LOG_FILE}" >/dev/null
}

btrfs_root_ready() {
  command -v btrfs >/dev/null 2>&1 \
    && [[ "$(findmnt -n -o FSTYPE / 2>/dev/null || true)" == "btrfs" ]]
}

refresh_writable_rollback() {
  local snap_name="$1"
  local root_dev top_mnt
  root_dev="$(findmnt -n -o SOURCE / | sed 's/\[.*\]$//')"
  top_mnt="$(mktemp -d /run/eddy-btrfs-top.XXXXXX)"
  mount -o subvolid=5 "${root_dev}" "${top_mnt}"
  trap 'umount -lf "${top_mnt}" >/dev/null 2>&1 || true; rmdir "${top_mnt}" >/dev/null 2>&1 || true' RETURN

  if [[ -d "${top_mnt}/@snapshots/${snap_name}" ]]; then
    if [[ -d "${top_mnt}/@rollback" ]]; then
      btrfs subvolume delete "${top_mnt}/@rollback" >/dev/null 2>&1 || true
    fi
    btrfs subvolume snapshot "${top_mnt}/@snapshots/${snap_name}" "${top_mnt}/@rollback" >/dev/null
  fi
}

prune_snapshots() {
  local prefix="$1"
  find "${SNAP_DIR}" -mindepth 1 -maxdepth 1 -type d -name "${prefix}-*" -printf '%f\n' 2>/dev/null \
    | sort \
    | head -n "-${KEEP_COUNT}" \
    | while IFS= read -r old_name; do
        btrfs subvolume delete "${SNAP_DIR}/${old_name}" >/dev/null 2>&1 || true
      done
}

cmd="${1:-}"
shift || true

case "${cmd}" in
  create)
    label="${1:-manual}"
    if ! btrfs_root_ready; then
      exit 0
    fi
    mkdir -p "${SNAP_DIR}"
    snap_name="${label}-$(date +%Y%m%d-%H%M%S)"
    snap_path="${SNAP_DIR}/${snap_name}"
    btrfs subvolume snapshot -r / "${snap_path}" >/dev/null
    mkdir -p "$(dirname "${STATE_FILE}")"
    printf '%s\n' "${snap_name}" > "${STATE_FILE}"
    prune_snapshots "${label}"
    refresh_writable_rollback "${snap_name}" || true
    if [[ -x /usr/local/sbin/eddy-boot-entries ]]; then
      /usr/local/sbin/eddy-boot-entries || true
    fi
    log "Created read-only Btrfs root snapshot + writable @rollback (keep=${KEEP_COUNT}, /home untouched): ${snap_name}"
    printf '%s\n' "${snap_name}"
    ;;
  rollback)
    target="${1:-}"
    if [[ -z "${target}" && -f "${STATE_FILE}" ]]; then
      target="$(cat "${STATE_FILE}")"
    fi
    target="${target##*/}"
    if ! btrfs_root_ready || [[ -z "${target}" ]]; then
      echo "No valid Btrfs snapshot available to restore." >&2
      exit 1
    fi
    if [[ ! -d "${SNAP_DIR}/${target}" ]]; then
      echo "Btrfs snapshot not found: ${SNAP_DIR}/${target}" >&2
      exit 1
    fi
    log "Rolling back Btrfs subvolume @ to ${target} (@home stays intact)..."
    ROOT_DEV="$(findmnt -n -o SOURCE / | sed 's/\[.*\]$//')"
    TOP_MNT="$(mktemp -d /run/eddy-btrfs-top.XXXXXX)"
    mount -o subvolid=5 "${ROOT_DEV}" "${TOP_MNT}"
    trap 'umount -lf "${TOP_MNT}" >/dev/null 2>&1 || true; rmdir "${TOP_MNT}" >/dev/null 2>&1 || true' RETURN

    if [[ -d "${TOP_MNT}/@.failed" ]]; then
      btrfs subvolume delete "${TOP_MNT}/@.failed" >/dev/null 2>&1 || true
    fi
    mv "${TOP_MNT}/@" "${TOP_MNT}/@.failed"
    btrfs subvolume snapshot "${TOP_MNT}/@snapshots/${target}" "${TOP_MNT}/@" >/dev/null
    btrfs subvolume delete "${TOP_MNT}/@.failed" >/dev/null 2>&1 || true

    if [[ -x /usr/local/sbin/eddy-boot-entries ]]; then
      /usr/local/sbin/eddy-boot-entries || true
    fi
    if [[ -x /usr/local/sbin/eddy-secureboot-sign ]]; then
      /usr/local/sbin/eddy-secureboot-sign || true
    fi
    log "Rollback complete: @ restored to ${target} (reboot to enter restored root)"
    ;;
  list)
    if [[ -d "${SNAP_DIR}" ]]; then
      find "${SNAP_DIR}" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort
    fi
    ;;
  *)
    echo "Usage: eddy-snapshot {create [label]|rollback [snapshot]|list}" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${ROOTFS}/usr/local/sbin/eddy-snapshot"

# Keep systemd-boot kernel/initrd copies, default Mainline entry, AND a writable
# @rollback snapshot entry (visible when holding Space at boot) in sync.
cat > "${ROOTFS}/usr/local/sbin/eddy-boot-entries" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

mountpoint -q /boot/efi || exit 0
mapfile -t KERNELS < <(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V)
[[ "${#KERNELS[@]}" -gt 0 ]] || exit 0

LATEST_VMLINUZ="${KERNELS[-1]}"
LATEST_KVER="${LATEST_VMLINUZ#/boot/vmlinuz-}"
LATEST_INITRD="/boot/initrd.img-${LATEST_KVER}"
[[ -f "${LATEST_INITRD}" ]] || exit 0

mkdir -p /boot/efi/EFI/eddy /boot/efi/loader/entries
cp -f "${LATEST_VMLINUZ}" /boot/efi/EFI/eddy/vmlinuz
cp -f "${LATEST_INITRD}" /boot/efi/EFI/eddy/initrd.img

cat > /boot/efi/loader/loader.conf <<'LOADER'
default eddy-current.conf
timeout 0
console-mode max
editor yes
LOADER

cat > /boot/efi/loader/entries/eddy-current.conf <<ENTRY
title   Eddy 26.04 LTS (Mainline ${LATEST_KVER})
linux   /EFI/eddy/vmlinuz
initrd  /EFI/eddy/initrd.img
options root=LABEL=eddy-root rootflags=subvol=@ rw quiet splash zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=1
ENTRY

if [[ "${#KERNELS[@]}" -ge 2 ]]; then
  PREV_VMLINUZ="${KERNELS[-2]}"
  PREV_KVER="${PREV_VMLINUZ#/boot/vmlinuz-}"
  PREV_INITRD="/boot/initrd.img-${PREV_KVER}"
  if [[ -f "${PREV_INITRD}" ]]; then
    cp -f "${PREV_VMLINUZ}" /boot/efi/EFI/eddy/vmlinuz-prev
    cp -f "${PREV_INITRD}" /boot/efi/EFI/eddy/initrd-prev.img
  fi
else
  cp -f "${LATEST_VMLINUZ}" /boot/efi/EFI/eddy/vmlinuz-prev
  cp -f "${LATEST_INITRD}" /boot/efi/EFI/eddy/initrd-prev.img
fi

STATE_FILE="/var/lib/eddy/last-update-snapshot"
if [[ -f "${STATE_FILE}" ]]; then
  SNAP_NAME="$(cat "${STATE_FILE}")"
  if [[ -n "${SNAP_NAME}" && -d "/.snapshots/${SNAP_NAME}" ]]; then
    cat > /boot/efi/loader/entries/eddy-rollback.conf <<ROLLBACK
title   Eddy 26.04 LTS (Writable Rollback: ${SNAP_NAME})
linux   /EFI/eddy/vmlinuz-prev
initrd  /EFI/eddy/initrd-prev.img
options root=LABEL=eddy-root rootflags=subvol=@rollback rw quiet splash zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=1
ROLLBACK
  fi
fi
EOF
chmod +x "${ROOTFS}/usr/local/sbin/eddy-boot-entries"

# Prune older Mainline kernels with strict version boundaries (no 6.12.1 -> 6.12.10 prefix collisions)
cat > "${ROOTFS}/usr/local/sbin/eddy-prune-kernels" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

RUNNING_KVER="$(uname -r)"
mapfile -t ALL_KVERS < <(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V | sed 's|^/boot/vmlinuz-||')
[[ "${#ALL_KVERS[@]}" -gt 2 ]] || exit 0

KEEP_NEWEST_TWO=("${ALL_KVERS[-1]}" "${ALL_KVERS[-2]}")
for kver in "${ALL_KVERS[@]}"; do
  if [[ "${kver}" == "${RUNNING_KVER}" || "${kver}" == "${KEEP_NEWEST_TWO[0]}" || "${kver}" == "${KEEP_NEWEST_TWO[1]}" ]]; then
    continue
  fi
  BASE_VER="${kver%-generic}"
  ESC_VER="$(printf '%s' "${BASE_VER}" | sed 's/[.[\*^$()+?{|]/\\&/g')"
  PKGS="$(dpkg-query -W -f='${Package}\n' \
    | grep -E "^linux-(headers|image|image-unsigned|modules)-${ESC_VER}(-|_|$)" || true)"
  if [[ -n "${PKGS}" ]]; then
    # shellcheck disable=SC2086
    apt-get purge -y ${PKGS} >/dev/null 2>&1 || true
  fi
done
EOF
chmod +x "${ROOTFS}/usr/local/sbin/eddy-prune-kernels"

# Monthly Btrfs scrub + light balance to catch bit-rot and reclaim metadata chunks
cat > "${ROOTFS}/etc/systemd/system/eddy-btrfs-maint.service" <<'EOF'
[Unit]
Description=Monthly Btrfs scrub and light chunk balance on Eddy root pool
ConditionPathExists=/usr/bin/btrfs

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'if [ "$(findmnt -n -o FSTYPE /)" = "btrfs" ]; then btrfs scrub start -Bd / && btrfs balance start -dusage=10 -musage=5 /; fi'
EOF

cat > "${ROOTFS}/etc/systemd/system/eddy-btrfs-maint.timer" <<'EOF'
[Unit]
Description=Run monthly Btrfs scrub and metadata/data chunk balance

[Timer]
OnCalendar=monthly
RandomizedDelaySec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF

# Lightweight detector: exits 0 ONLY when at least one real system update exists
# across APT (base + COSMIC + kisak-mesa), Flatpak, or stable Mainline kernels.
cat > "${ROOTFS}/usr/local/sbin/eddy-check-updates" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

apt-get update -qq

if apt-get -s full-upgrade | grep -qE '^Inst '; then
  exit 0
fi

if command -v flatpak >/dev/null 2>&1; then
  if flatpak remote-ls --system --updates 2>/dev/null | grep -q .; then
    exit 0
  fi
fi

LATEST_KVER="$(curl -fsSL "https://kernel.ubuntu.com/mainline/" 2>/dev/null \
  | grep -oE 'href="v[0-9]+\.[0-9]+(\.[0-9]+)?/"' \
  | sed -E 's/^href="(v[^"]+)\/"$/\1/' \
  | sort -V \
  | tail -n1 || true)"
if [[ -n "${LATEST_KVER}" ]]; then
  CLEAN_VER="${LATEST_KVER#v}"
  if ! compgen -G "/boot/vmlinuz-${CLEAN_VER}-*" >/dev/null 2>&1; then
    exit 0
  fi
fi

exit 1
EOF
chmod +x "${ROOTFS}/usr/local/sbin/eddy-check-updates"

# Safe full system updater & extended stability verifier
cat > "${ROOTFS}/usr/local/sbin/eddy-safe-update" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

export EDDY_SNAPSHOT_KEEP="${EDDY_SNAPSHOT_KEEP:-1}"
LOCK_FILE="/run/eddy-safe-update.lock"
LOG_FILE="/var/log/eddy-update.log"
ONLY_IF_AVAILABLE=0

if [[ "${1:-}" == "--if-available" ]]; then
  ONLY_IF_AVAILABLE=1
fi

if command -v flock >/dev/null 2>&1; then
  exec 8>"${LOCK_FILE}"
  flock -n 8 || exit 0
fi

log() {
  printf '[%s] %s\n' "$(date -Iseconds)" "$*" | tee -a "${LOG_FILE}"
}

if [[ "${ONLY_IF_AVAILABLE}" -eq 1 ]]; then
  if ! /usr/local/sbin/eddy-check-updates; then
    exit 0
  fi
  log "Pending system update detected; starting eddy-safe-update..."
fi

SNAP=""
rollback_on_error() {
  local rc=$?
  if [[ "${rc}" -ne 0 && -n "${SNAP}" ]]; then
    log "Update or health check failed (exit ${rc}). Restoring Btrfs snapshot ${SNAP} (/home is untouched)..."
    /usr/local/sbin/eddy-snapshot rollback "${SNAP}" || true
  fi
  exit "${rc}"
}
trap rollback_on_error EXIT

verify_system_health() {
  log "Running post-update health checks (packages, Btrfs, systemd, network, kernel, Secure Boot)..."

  if dpkg --audit | grep -q .; then
    log "dpkg --audit reported broken packages."
    return 1
  fi
  apt-get check >/dev/null

  if [[ "$(findmnt -n -o FSTYPE / 2>/dev/null || true)" == "btrfs" ]]; then
    findmnt -n -o OPTIONS / | tr ',' '\n' | grep -qx 'rw' || {
      log "Btrfs root filesystem is not mounted read-write."
      return 1
    }
    if btrfs device stats / 2>/dev/null | grep -vE ' 0$' | grep -q .; then
      log "Btrfs device stats reported non-zero I/O or corruption errors."
      return 1
    }
    mountpoint -q /home || {
      log "Separate /home subvolume (@home) is not mounted."
      return 1
    }
  fi

  local unit
  for unit in NetworkManager dbus cosmic-greeter ufw; do
    if systemctl list-unit-files "${unit}.service" >/dev/null 2>&1; then
      systemctl is-active --quiet "${unit}.service" || {
        log "Critical systemd service is not active: ${unit}.service"
        return 1
      }
    fi
  done
  if systemctl --failed --no-legend --plain | grep -qE '^(NetworkManager|dbus|cosmic-greeter|ufw)'; then
    log "One or more core systemd units entered failed state."
    return 1
  fi

  local net_ok=0
  for _ in 1 2 3; do
    if curl -fsSIL --max-time 8 "https://archive.ubuntu.com/ubuntu/dists/resolute/Release" >/dev/null 2>&1; then
      net_ok=1
      break
    fi
    sleep 2
  done
  if [[ "${net_ok}" -ne 1 ]]; then
    log "Network reachability check failed after update."
    return 1
  fi

  local latest_kver
  latest_kver="$(ls -1 /boot/vmlinuz-* | sort -V | tail -n1 | sed 's|^/boot/vmlinuz-||')"
  [[ -n "${latest_kver}" && -s "/boot/initrd.img-${latest_kver}" ]] || {
    log "Missing initrd.img for kernel ${latest_kver}."
    return 1
  }

  if mountpoint -q /boot/efi; then
    [[ -s /boot/efi/EFI/eddy/vmlinuz && -s /boot/efi/EFI/eddy/initrd.img ]] || {
      log "Missing /boot/efi/EFI/eddy/vmlinuz or initrd.img."
      return 1
    }
    if command -v sbverify >/dev/null 2>&1 && [[ -f /var/lib/sbctl/keys/db/db.pem ]]; then
      sbverify --cert /var/lib/sbctl/keys/db/db.pem "/boot/vmlinuz-${latest_kver}" >/dev/null || {
        log "Kernel /boot/vmlinuz-${latest_kver} failed Secure Boot verification."
        return 1
      }
      sbverify --cert /var/lib/sbctl/keys/db/db.pem /boot/efi/EFI/eddy/vmlinuz >/dev/null || {
        log "ESP kernel /boot/efi/EFI/eddy/vmlinuz failed Secure Boot verification."
        return 1
      }
    fi
  fi
}

SNAP="$(/usr/local/sbin/eddy-snapshot create update || true)"

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y
dpkg --configure -a

if command -v flatpak >/dev/null 2>&1; then
  flatpak update --system -y
fi

if [[ -x /usr/local/sbin/eddy-mainline-install ]]; then
  EDDY_SKIP_SNAPSHOT=1 /usr/local/sbin/eddy-mainline-install latest
fi

verify_system_health

if [[ -x /usr/local/sbin/eddy-prune-kernels ]]; then
  /usr/local/sbin/eddy-prune-kernels || true
fi
if [[ -x /usr/local/sbin/eddy-boot-entries ]]; then
  /usr/local/sbin/eddy-boot-entries || true
fi

trap - EXIT
log "Eddy safe update and all health checks passed."
EOF
chmod +x "${ROOTFS}/usr/local/sbin/eddy-safe-update"

# Automatic pre-APT Btrfs snapshot hook for direct apt / apt-get transactions
cat > "${ROOTFS}/etc/apt/apt.conf.d/80btrfs-snapshot" <<'EOF'
DPkg::Pre-Invoke { "if [ -x /usr/local/sbin/eddy-snapshot ] && ! [ -e /run/eddy-safe-update.lock ]; then EDDY_SNAPSHOT_KEEP=1 /usr/local/sbin/eddy-snapshot create apt >/dev/null || true; fi"; };
EOF

# Mainline kernel installer/updater helper
cat > "${ROOTFS}/usr/local/sbin/eddy-mainline-install" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

export EDDY_SNAPSHOT_KEEP="${EDDY_SNAPSHOT_KEEP:-1}"
REQ_VER="${1:-latest}"
INDEX_URL="https://kernel.ubuntu.com/mainline/"

if [[ "${REQ_VER}" == "latest" ]]; then
  KVER="$(curl -fsSL "${INDEX_URL}" \
    | grep -oE 'href="v[0-9]+\.[0-9]+(\.[0-9]+)?/"' \
    | sed -E 's/^href="(v[^"]+)\/"$/\1/' \
    | sort -V \
    | tail -n1)"
else
  if [[ "${REQ_VER}" == *-rc* ]]; then
    echo "Refusing release candidate (-rc) Mainline build: ${REQ_VER}" >&2
    exit 1
  fi
  KVER="v${REQ_VER#v}"
fi

[[ -n "${KVER}" ]] || {
  echo "Failed to resolve stable Ubuntu Mainline kernel version." >&2
  exit 1
}

CLEAN_VER="${KVER#v}"
if compgen -G "/boot/vmlinuz-${CLEAN_VER}-*" >/dev/null 2>&1; then
  echo "Stable Mainline kernel ${KVER} is already installed."
  exit 0
fi

SNAP=""
TMPDIR="$(mktemp -d /tmp/eddy-mainline.XXXXXX)"
cleanup_and_recover() {
  local rc=$?
  rm -rf "${TMPDIR}"
  if [[ "${rc}" -ne 0 && -n "${SNAP}" && -x /usr/local/sbin/eddy-snapshot ]]; then
    echo "==> Mainline kernel ${KVER} failed (exit ${rc}). Restoring ${SNAP} (/home is untouched)..." >&2
    /usr/local/sbin/eddy-snapshot rollback "${SNAP}" || true
  fi
  exit "${rc}"
}
trap cleanup_and_recover EXIT

BASE_URL="${INDEX_URL}${KVER}/amd64"
echo "==> Fetching stable Ubuntu Mainline kernel ${KVER} from ${BASE_URL}..."
curl -fsSL "${BASE_URL}/" \
  | grep -oE 'linux-(headers|image-unsigned|modules)-[^"]*(generic_[^"]*_amd64|_all)\.deb' \
  | sort -u > "${TMPDIR}/debs.txt"

[[ -s "${TMPDIR}/debs.txt" ]] || {
  echo "No amd64 generic .deb packages found at ${BASE_URL}." >&2
  exit 1
}

while IFS= read -r deb; do
  curl -fL "${BASE_URL}/${deb}" -o "${TMPDIR}/${deb}"
done < "${TMPDIR}/debs.txt"

if curl -fsSL "${BASE_URL}/CHECKSUMS" -o "${TMPDIR}/CHECKSUMS"; then
  (
    cd "${TMPDIR}"
    grep -F -f "${TMPDIR}/debs.txt" CHECKSUMS > CHECKSUMS.filtered || true
    if [[ -s CHECKSUMS.filtered ]]; then
      sha256sum -c CHECKSUMS.filtered
    fi
  )
fi

if [[ "${EDDY_SKIP_SNAPSHOT:-0}" != "1" && -x /usr/local/sbin/eddy-snapshot ]]; then
  SNAP="$(/usr/local/sbin/eddy-snapshot create mainline || true)"
fi

dpkg -i "${TMPDIR}"/*.deb || apt-get install -f -y

INSTALLED_REL="$(ls -1 "/boot/vmlinuz-${CLEAN_VER}-"* | sort -V | tail -n1 | sed 's|^/boot/vmlinuz-||')"
update-initramfs -c -k "${INSTALLED_REL}" || update-initramfs -u -k "${INSTALLED_REL}"

if [[ -x /usr/local/sbin/eddy-boot-entries ]]; then
  /usr/local/sbin/eddy-boot-entries || true
fi

if [[ -x /usr/local/sbin/eddy-secureboot-sign ]]; then
  /usr/local/sbin/eddy-secureboot-sign || true
fi

SNAP=""
EOF
chmod +x "${ROOTFS}/usr/local/sbin/eddy-mainline-install"

# Event-gated updater service + timer + APT list path watcher
cat > "${ROOTFS}/etc/systemd/system/eddy-safe-update.service" <<'EOF'
[Unit]
Description=Run Eddy safe system update when updates are available (with health checks and Btrfs rollback)
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
Environment=EDDY_SNAPSHOT_KEEP=1
ExecStart=/usr/local/sbin/eddy-safe-update --if-available
EOF

cat > "${ROOTFS}/etc/systemd/system/eddy-safe-update.timer" <<'EOF'
[Unit]
Description=Poll for available Eddy updates and trigger eddy-safe-update only when updates exist

[Timer]
OnBootSec=10min
OnUnitInactiveSec=6h
RandomizedDelaySec=15min
Persistent=true

[Install]
WantedBy=timers.target
EOF

cat > "${ROOTFS}/etc/systemd/system/eddy-update-watch.path" <<'EOF'
[Unit]
Description=Trigger eddy-safe-update when APT package lists update with new system packages

[Path]
PathChanged=/var/lib/apt/lists
Unit=eddy-safe-update.service

[Install]
WantedBy=multi-user.target
EOF

# Secure Boot signing helper for newly installed mainline kernels and systemd-boot
cat > "${ROOTFS}/usr/local/sbin/eddy-secureboot-sign" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

LOCK_FILE="/run/eddy-secureboot-sign.lock"
if command -v flock >/dev/null 2>&1; then
  exec 9>"${LOCK_FILE}"
  flock -n 9 || exit 0
fi

KEY_DIR="/var/lib/sbctl/keys/db"
PRIV_KEY="${KEY_DIR}/db.key"
CERT_PEM="${KEY_DIR}/db.pem"
LOG_FILE="/var/log/eddy-secureboot.log"

log() {
  printf '[%s] %s\n' "$(date -Iseconds)" "$*" | tee -a "${LOG_FILE}" >/dev/null
}

sign_pe_binary() {
  local target="$1"
  [[ -f "${target}" ]] || return 0

  if command -v sbverify >/dev/null 2>&1 && [[ -f "${CERT_PEM}" ]]; then
    if sbverify --cert "${CERT_PEM}" "${target}" >/dev/null 2>&1; then
      return 0
    fi
  fi

  if command -v sbctl >/dev/null 2>&1; then
    sbctl sign -s "${target}" >>"${LOG_FILE}" 2>&1 && log "Signed PE via sbctl: ${target}" && return 0
  fi

  if command -v sbsign >/dev/null 2>&1 && [[ -f "${PRIV_KEY}" && -f "${CERT_PEM}" ]]; then
    local tmp="${target}.signed.tmp"
    if sbsign --key "${PRIV_KEY}" --cert "${CERT_PEM}" --output "${tmp}" "${target}" >>"${LOG_FILE}" 2>&1; then
      mv -f "${tmp}" "${target}"
      log "Signed PE via sbsign: ${target}"
    else
      rm -f "${tmp}"
    fi
  fi
}

if ! command -v sbctl >/dev/null 2>&1; then
  log "sbctl is not installed; skipping Secure Boot signing."
  exit 0
fi

if [[ ! -f "${PRIV_KEY}" || ! -f "${CERT_PEM}" ]]; then
  sbctl create-keys >>"${LOG_FILE}" 2>&1
  log "Created new Secure Boot key pair under /var/lib/sbctl/keys"
fi

if [[ -n "${1:-}" && -f "${1}" ]]; then
  sign_pe_binary "${1}"
fi

for kimg in /boot/vmlinuz-*; do
  [[ -f "${kimg}" ]] || continue
  sign_pe_binary "${kimg}"
done

for efi in \
  /boot/efi/EFI/systemd/systemd-bootx64.efi \
  /boot/efi/EFI/BOOT/BOOTX64.EFI \
  /boot/efi/EFI/eddy/vmlinuz \
  /boot/efi/EFI/eddy/vmlinuz-prev; do
  [[ -f "${efi}" ]] || continue
  sign_pe_binary "${efi}"
done

sbctl sign-all >>"${LOG_FILE}" 2>&1 || true
EOF
chmod +x "${ROOTFS}/usr/local/sbin/eddy-secureboot-sign"

# 1) Kernel post-install hook
cat > "${ROOTFS}/etc/kernel/postinst.d/zz-eddy-secureboot" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

KVER="${1:-}"
KIMG="${2:-}"

if [[ -x /usr/local/sbin/eddy-boot-entries ]]; then
  /usr/local/sbin/eddy-boot-entries || true
fi

/usr/local/sbin/eddy-secureboot-sign "${KIMG}" "${KVER}"
EOF
chmod +x "${ROOTFS}/etc/kernel/postinst.d/zz-eddy-secureboot"

# 2) Initramfs post-update hook
cat > "${ROOTFS}/etc/initramfs/post-update.d/zz-eddy-secureboot" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

KVER="${1:-}"
if [[ -x /usr/local/sbin/eddy-boot-entries ]]; then
  /usr/local/sbin/eddy-boot-entries || true
fi

/usr/local/sbin/eddy-secureboot-sign "" "${KVER}"
EOF
chmod +x "${ROOTFS}/etc/initramfs/post-update.d/zz-eddy-secureboot"

# 3) APT Post-Invoke hook
cat > "${ROOTFS}/etc/apt/apt.conf.d/99eddy-secureboot" <<'EOF'
DPkg::Post-Invoke { "if [ -x /usr/local/sbin/eddy-secureboot-sign ] && [ -d /var/lib/sbctl/keys/db ]; then /usr/local/sbin/eddy-secureboot-sign || true; fi"; };
EOF

# 4) systemd path watcher on /boot
cat > "${ROOTFS}/etc/systemd/system/eddy-kernel-sign.path" <<'EOF'
[Unit]
Description=Watch /boot for newly installed mainline or custom Linux kernels

[Path]
PathChanged=/boot
Unit=eddy-kernel-sign.service

[Install]
WantedBy=multi-user.target
EOF

cat > "${ROOTFS}/etc/systemd/system/eddy-kernel-sign.service" <<'EOF'
[Unit]
Description=Sign newly installed Linux kernels for UEFI Secure Boot
ConditionPathExists=/var/lib/sbctl/keys/db/db.key

[Service]
Type=oneshot
ExecStart=/bin/bash -c '/usr/local/sbin/eddy-boot-entries || true; /usr/local/sbin/eddy-secureboot-sign'
EOF

echo "==> [3/7] Unpacking theme bundle, deduplicated fonts, and wallpaper..."
if [[ -f "${THEME_ZIP}" ]]; then
  THEME_TMP="${WORKDIR}/theme"
  mkdir -p "${THEME_TMP}"
  unzip -q "${THEME_ZIP}" -d "${THEME_TMP}"

  cp -a "${THEME_TMP}/config/cosmic/." "${ROOTFS}/etc/skel/.config/cosmic/"

  find "${THEME_TMP}/data/fonts" -type f -name '*.ttf' \
    ! -regex '.*-[234]\.ttf$' \
    -exec cp -f {} "${ROOTFS}/usr/local/share/fonts/eddy/" \;

  THEME_WALLPAPER="$(find "${THEME_TMP}/data/cosmic/pond/wallpapers" -type f \
    -iname '*.jpg' -print -quit 2>/dev/null || true)"
  if [[ -n "${THEME_WALLPAPER}" ]]; then
    cp -f "${THEME_WALLPAPER}" "${ROOTFS}/usr/share/backgrounds/eddy/canyon-river.jpg"
  else
    echo "WARNING: No JPG wallpaper found in theme bundle; using the system default." >&2
  fi
else
  echo "WARNING: THEME_ZIP not found at ${THEME_ZIP}; skipping theme extraction." >&2
fi

echo "==> [4/7] Installing Mainline kernel (default), Btrfs, systemd-boot, Secure Boot, COSMIC, portals, PPA Mesa, codecs, PipeWire, Zen, git, wget, and ufw..."
mount --bind /dev "${ROOTFS}/dev"
mount --bind /dev/pts "${ROOTFS}/dev/pts"
mount -t proc proc "${ROOTFS}/proc"
mount -t sysfs sysfs "${ROOTFS}/sys"
mount -t tmpfs tmpfs "${ROOTFS}/run"
cp -f /etc/resolv.conf "${ROOTFS}/etc/resolv.conf"

chroot "${ROOTFS}" env MESA_PPA="${MESA_PPA}" MAINLINE_KVER="${MAINLINE_KVER}" EDDY_SNAPSHOT_KEEP="${EDDY_SNAPSHOT_KEEP}" /bin/bash -euxo pipefail -c '
  export DEBIAN_FRONTEND=noninteractive
  locale-gen en_US.UTF-8
  update-locale LANG=en_US.UTF-8

  dpkg --add-architecture i386
  apt-get update
  apt-get install -y software-properties-common

  add-apt-repository -y -n ppa:hepp3n/cosmic-epoch
  add-apt-repository -y -n "${MESA_PPA}"
  apt-get update
  apt-get full-upgrade -y
  apt-get purge -y snapd || true

  # Pre-accept Microsoft Core Fonts EULA pulled in by ubuntu-restricted-extras
  echo "ttf-mscorefonts-installer msttcorefonts/accepted-mscorefonts-eula select true" | debconf-set-selections

  # Install Ubuntu Mainline kernel first so it is the sole default kernel
  /usr/local/sbin/eddy-mainline-install "${MAINLINE_KVER}"

  apt-get install -y --no-install-recommends \
    linux-firmware btrfs-progs initramfs-tools efibootmgr gdisk dosfstools \
    systemd-boot systemd-boot-efi systemd-boot-tools \
    sbctl sbsigntool openssl zstd util-linux \
    systemd-sysv dbus-user-session network-manager polkitd pkexec gnome-keyring \
    cosmic-session cosmic-greeter cosmic-store \
    xdg-desktop-portal xdg-desktop-portal-cosmic xdg-desktop-portal-gtk \
    libgl1-mesa-dri libglx-mesa0 libegl-mesa0 libgbm1 \
    mesa-vulkan-drivers mesa-va-drivers mesa-utils \
    libvulkan1 vulkan-tools intel-media-va-driver va-driver-all \
    libgl1-mesa-dri:i386 mesa-vulkan-drivers:i386 libvulkan1:i386 \
    ppa-purge \
    pipewire pipewire-pulse pipewire-alsa wireplumber libspa-0.2-bluetooth \
    ffmpeg gstreamer1.0-plugins-good gstreamer1.0-plugins-bad gstreamer1.0-libav \
    ubuntu-restricted-extras ubuntu-restricted-addons \
    power-profiles-daemon thermald fwupd \
    cups avahi-daemon ufw flatpak calamares zenity \
    live-boot curl wget git tar xz-utils fontconfig

  # Ensure no Ubuntu meta-kernel remains installed
  apt-get purge -y linux-generic linux-image-generic linux-headers-generic || true

  MAINLINE_REL="$(ls -1 /boot/vmlinuz-* | sort -V | tail -n1 | sed "s|^/boot/vmlinuz-||")"
  update-initramfs -c -k "${MAINLINE_REL}" || update-initramfs -u -k "${MAINLINE_REL}"

  fc-cache -fv

  # Register Flathub and COSMIC Flatpak remotes system-wide
  flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
  flatpak remote-add --system --if-not-exists cosmic https://apt.pop-os.org/cosmic/cosmic.flatpakrepo

  # Install Zen Browser from official tarball into /opt/zen
  curl -fL "https://github.com/zen-browser/desktop/releases/latest/download/zen.linux-x86_64.tar.xz" -o /tmp/zen.tar.xz
  mkdir -p /opt/zen
  tar -xJf /tmp/zen.tar.xz --strip-components=1 -C /opt/zen
  ln -sf /opt/zen/zen /usr/local/bin/zen
  rm -f /tmp/zen.tar.xz

  # Default firewall posture: deny incoming, allow outgoing + mDNS/CUPS
  ufw default deny incoming
  ufw default allow outgoing
  ufw allow in proto udp to 224.0.0.251 port 5353 comment "Avahi mDNS IPv4"
  ufw allow in proto udp to ff02::fb port 5353 comment "Avahi mDNS IPv6"
  ufw allow in proto udp from 192.168.0.0/16 to any port 631 comment "CUPS printer browse LAN"
  ufw --force enable

  systemctl --global enable pipewire pipewire-pulse wireplumber || true
  systemctl enable NetworkManager cosmic-greeter cups avahi-daemon \
    power-profiles-daemon thermald fwupd ufw eddy-live-setup.service \
    eddy-rollback-promote.service eddy-kernel-sign.path \
    eddy-update-watch.path eddy-safe-update.timer eddy-btrfs-maint.timer
  apt-get clean
'

cat > "${ROOTFS}/usr/share/applications/zen.desktop" <<'EOF'
[Desktop Entry]
Version=1.0
Name=Zen Browser
Comment=Calm, fast web browser
Exec=/opt/zen/zen %u
Terminal=false
Type=Application
Icon=/opt/zen/browser/chrome/icons/default/default128.png
Categories=Network;WebBrowser;
MimeType=text/html;text/xml;application/xhtml+xml;x-scheme-handler/http;x-scheme-handler/https;
StartupWMClass=zen
EOF

echo "==> [5/7] Writing Calamares Btrfs (separate @, @home, @rollback) + zswap + systemd-boot + Secure Boot hooks..."
cat > "${ROOTFS}/usr/local/sbin/eddy-btrfs-prepare.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# Set EDDY_TARGET_DISK (for example /dev/disk/by-id/nvme-..., /dev/nvme0n1, or /dev/sda) before running Calamares
TARGET_DISK="${EDDY_TARGET_DISK:?Set EDDY_TARGET_DISK to the target whole-disk path}"

# Resolve partition naming across /dev/disk/by-id/* (-partN), nvme/mmcblk/loop (pN), and sd*/vd* (N)
if [[ "${TARGET_DISK}" == /dev/disk/by-* ]]; then
  PART_SEP="-part"
elif [[ "${TARGET_DISK}" =~ [0-9]$ ]]; then
  PART_SEP="p"
else
  PART_SEP=""
fi

sgdisk --zap-all "${TARGET_DISK}"
sgdisk -n1:1M:+1G -t1:EF00 -c1:"EFI" "${TARGET_DISK}"
sgdisk -n2:0:+4G  -t2:8200 -c2:"zswap-backing" "${TARGET_DISK}"
sgdisk -n3:0:0    -t3:8300 -c3:"eddy-btrfs" "${TARGET_DISK}"
partprobe "${TARGET_DISK}"
udevadm settle

PART_EFI="${TARGET_DISK}${PART_SEP}1"
PART_SWAP="${TARGET_DISK}${PART_SEP}2"
PART_BTRFS="${TARGET_DISK}${PART_SEP}3"

mkfs.vfat -F32 -n EFI "${PART_EFI}"
mkswap -L zswap-backing "${PART_SWAP}"
mkfs.btrfs -f -L eddy-root "${PART_BTRFS}"

# Create isolated Btrfs subvolumes: @ (/), @home (/home), @flatpak, @snapshots, @rollback
mount "${PART_BTRFS}" /mnt
btrfs subvolume create /mnt/@
btrfs subvolume create /mnt/@home
btrfs subvolume create /mnt/@flatpak
btrfs subvolume create /mnt/@snapshots
btrfs subvolume create /mnt/@rollback
umount /mnt

BTRFS_OPTS="noatime,compress=zstd:3,ssd,discard=async,space_cache=v2"
mount -o "subvol=@,${BTRFS_OPTS}" "${PART_BTRFS}" /mnt
mkdir -p /mnt/home /mnt/var/lib/flatpak /mnt/.snapshots /mnt/boot/efi /mnt/etc
mount -o "subvol=@home,${BTRFS_OPTS}" "${PART_BTRFS}" /mnt/home
mount -o "subvol=@flatpak,${BTRFS_OPTS}" "${PART_BTRFS}" /mnt/var/lib/flatpak
mount -o "subvol=@snapshots,${BTRFS_OPTS}" "${PART_BTRFS}" /mnt/.snapshots
mount "${PART_EFI}" /mnt/boot/efi

cat > /mnt/etc/fstab <<FSTAB
LABEL=eddy-root     /                btrfs subvol=@,${BTRFS_OPTS}          0 0
LABEL=eddy-root     /home            btrfs subvol=@home,${BTRFS_OPTS}      0 0
LABEL=eddy-root     /var/lib/flatpak btrfs subvol=@flatpak,${BTRFS_OPTS}   0 0
LABEL=eddy-root     /.snapshots      btrfs subvol=@snapshots,${BTRFS_OPTS} 0 0
LABEL=EFI           /boot/efi        vfat  defaults,umask=0077             0 1
LABEL=zswap-backing none             swap  defaults                        0 0
FSTAB
EOF
chmod +x "${ROOTFS}/usr/local/sbin/eddy-btrfs-prepare.sh"

cat > "${ROOTFS}/usr/local/sbin/eddy-btrfs-boot.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# Remove temporary live-session user, NOPASSWD sudoers rules, and installer shortcut
if id -u eddy >/dev/null 2>&1; then
  userdel -r eddy || true
fi
rm -f /etc/sudoers.d/90-eddy-live /etc/sudoers.d/10-installer /usr/share/applications/calamares-eddy.desktop

update-initramfs -u -k all

# Install systemd-boot on the ESP (Pop!_OS-style Space-key boot menu)
bootctl --esp-path=/boot/efi install

# Seed initial clean read-only root snapshot + writable @rollback (EDDY_SNAPSHOT_KEEP=1)
EDDY_SNAPSHOT_KEEP=1 /usr/local/sbin/eddy-snapshot create install || true
/usr/local/sbin/eddy-boot-entries

# Create machine-specific Secure Boot keys and sign Mainline kernels and systemd-boot
/usr/local/sbin/eddy-secureboot-sign
EOF
chmod +x "${ROOTFS}/usr/local/sbin/eddy-btrfs-boot.sh"

cat > "${ROOTFS}/etc/calamares/settings.conf" <<'EOF'
modules-search: [ local ]

sequence:
  - show:
      - welcome
      - locale
      - keyboard
      - users
      - summary
  - exec:
      - shellprocess@btrfs_prepare
      - eddy_rootmount
      - unpackfs
      - machineid
      - locale
      - keyboard
      - localecfg
      - users
      - networkcfg
      - shellprocess@btrfs_boot
      - shellprocess@btrfs_umount
  - show:
      - finished
EOF

cat > "${ROOTFS}/etc/calamares/modules/mount.conf" <<'EOF'
extraMounts: []
rootMountPoint: /mnt
EOF

cat > "${ROOTFS}/etc/calamares/modules/eddy_rootmount/module.desc" <<'EOF'
---
type:       "job"
name:       "eddy_rootmount"
interface:  "python"
script:     "main.py"
EOF

cat > "${ROOTFS}/etc/calamares/modules/eddy_rootmount/main.py" <<'EOF'
import libcalamares


def run():
    libcalamares.globalstorage.insert("rootMountPoint", "/mnt")
    return None
EOF

# Mirror custom local module into /usr/lib/calamares/modules/ for Calamares builds
# that only scan /usr/lib/calamares/modules under `modules-search: [ local ]`.
cp -f "${ROOTFS}/etc/calamares/modules/eddy_rootmount/module.desc" \
  "${ROOTFS}/usr/lib/calamares/modules/eddy_rootmount/module.desc"
cp -f "${ROOTFS}/etc/calamares/modules/eddy_rootmount/main.py" \
  "${ROOTFS}/usr/lib/calamares/modules/eddy_rootmount/main.py"

cat > "${ROOTFS}/etc/calamares/modules/welcome.conf" <<'EOF'
showSupportUrl: false
showKnownIssuesUrl: false
showReleaseNotesUrl: false
showDonateUrl: false
requirements:
  requiredStorage: 20
  requiredRam: 2.0
  check:
    - storage
    - ram
    - power
  required:
    - storage
    - ram
geoip:
  style: "none"
EOF

cat > "${ROOTFS}/etc/calamares/modules/locale.conf" <<'EOF'
region: "Etc"
zone: "UTC"
localeGenPath: "/etc/locale.gen"
geoip:
  style: "none"
EOF

cat > "${ROOTFS}/etc/calamares/modules/keyboard.conf" <<'EOF'
xOrgConfFileName: "/etc/X11/xorg.conf.d/00-keyboard.conf"
convertedKeymapPath: "/lib/kbd/keymaps/xkb"
writeEtcDefaultKeyboard: true
EOF

cat > "${ROOTFS}/etc/calamares/modules/unpackfs.conf" <<'EOF'
unpack:
  - source: /run/live/medium/live/filesystem.squashfs
    sourcefs: squashfs
    destination: ""
EOF

cat > "${ROOTFS}/etc/calamares/modules/users.conf" <<'EOF'
defaultGroups:
  - name: users
    must_exist: true
    system: true
  - name: sudo
    must_exist: true
    system: true
  - video
  - audio
  - render
  - netdev
  - plugdev
autologinGroup: autologin
doAutologin: false
sudoersGroup: sudo
sudoersConfigureWithGroup: true
setRootPassword: false
doReusePassword: false
allowWeakPasswords: false
allowWeakPasswordsDefault: false
EOF

cat > "${ROOTFS}/etc/calamares/modules/shellprocess@btrfs_prepare.conf" <<'EOF'
dontChroot: true
timeout: 300
script:
  - /usr/local/sbin/eddy-btrfs-prepare.sh
EOF

cat > "${ROOTFS}/etc/calamares/modules/shellprocess@btrfs_boot.conf" <<'EOF'
dontChroot: false
timeout: 300
script:
  - /usr/local/sbin/eddy-btrfs-boot.sh
EOF

cat > "${ROOTFS}/etc/calamares/modules/shellprocess@btrfs_umount.conf" <<'EOF'
dontChroot: true
timeout: 60
script:
  - sync && (umount -R /mnt || umount -lf -R /mnt)
EOF

echo "==> [6/7] Packing SquashFS and copying live Mainline kernel/initrd..."
cleanup_mounts
rm -f "${ROOTFS}/etc/resolv.conf"
mksquashfs "${ROOTFS}" "${ISODIR}/live/filesystem.squashfs" -comp zstd -Xcompression-level 15 -e boot

LATEST_VMLINUZ="$(ls -1 "${ROOTFS}"/boot/vmlinuz-* | sort -V | tail -n1)"
LATEST_INITRD="$(ls -1 "${ROOTFS}"/boot/initrd.img-* | sort -V | tail -n1)"
cp -f "${LATEST_VMLINUZ}" "${ISODIR}/live/vmlinuz"
cp -f "${LATEST_INITRD}" "${ISODIR}/live/initrd"

cat > "${ISODIR}/boot/grub/grub.cfg" <<EOF
set default=0
set timeout=5

menuentry "${DISTRO_NAME} ${DISTRO_VERSION} Live (Mainline)" {
    linux /live/vmlinuz boot=live components quiet splash zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=1
    initrd /live/initrd
}

menuentry "${DISTRO_NAME} ${DISTRO_VERSION} Live (Safe Graphics / nomodeset)" {
    linux /live/vmlinuz boot=live components nomodeset zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=1
    initrd /live/initrd
}
EOF

echo "==> [7/7] Building hybrid ISO at ${OUT_ISO}..."
grub-mkrescue -o "${OUT_ISO}" "${ISODIR}" -- -volid "EDDY_LIVE"
echo "Done: ${OUT_ISO}"
