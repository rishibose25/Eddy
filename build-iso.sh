#!/usr/bin/env bash
# build-iso.sh - Build a bootable hybrid BIOS+UEFI Live ISO for Eddy Linux
# Supports interactive wizard and non-interactive environment overrides.

set -euo pipefail
umask 022

# sgdisk and btrfs live in /sbin and /usr/sbin on Debian/Ubuntu; make sure
# command -v finds them regardless of the caller's PATH (sudo/su often trim it).
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
export PATH

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ASSETS_DIR="${SCRIPT_DIR}/assets"

DISTRO_NAME="Eddy"
DISTRO_SLUG="eddy"
DISTRO_VERSION="${DISTRO_VERSION:-26.04.1}"
UBUNTU_SUITE="resolute"
TARGET_ARCH="${TARGET_ARCH:-amd64}"
UBUNTU_MIRROR="${UBUNTU_MIRROR:-http://archive.ubuntu.com/ubuntu}"
ALLOW_LTS_UPGRADE="${ALLOW_LTS_UPGRADE:-1}"
COREUTILS_FLAVOR="${COREUTILS_FLAVOR:-rust}"
KERNEL_FLAVOR="${KERNEL_FLAVOR:-mainline}"
BOOT_MODE="${BOOT_MODE:-auto}"
NVIDIA_MODE="${NVIDIA_MODE:-auto}"
SELINUX_MODE="${SELINUX_MODE:-medium}"
SUDO_IMPLEMENTATION="${SUDO_IMPLEMENTATION:-sudo-rs}"
ENCRYPTION_MODE="${ENCRYPTION_MODE:-tpm-auto}"
LUKS_MEMORY_PROFILE="${LUKS_MEMORY_PROFILE:-8gb-balanced}"
ENABLE_PERSISTENCE="${ENABLE_PERSISTENCE:-1}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
MESA_PPA="${MESA_PPA:-ppa:kisak/kisak-mesa}"
THEME_ZIP="${THEME_ZIP:-${ASSETS_DIR}/Pond.zip}"
WALLPAPER_JPG="${WALLPAPER_JPG:-${ASSETS_DIR}/eddy-wallpaper.jpg}"
WORKDIR="${WORKDIR:-/tmp/eddy-build}"
OUT_ISO="${OUT_ISO:-$(pwd)/${DISTRO_SLUG}-${DISTRO_VERSION}-${TARGET_ARCH}.iso}"
EDDY_SNAPSHOT_KEEP="${EDDY_SNAPSHOT_KEEP:-1}"

ROOTFS=""
ISODIR=""
MOUNTED=()

log() { printf '[eddy-build] %s\n' "$*"; }
warn() { printf '[eddy-build] WARNING: %s\n' "$*" >&2; }
die() { printf '[eddy-build] ERROR: %s\n' "$*" >&2; exit 1; }

# Colors are only used when attached to a real terminal, so redirected build
# logs stay clean and machine-readable.
if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_CYAN=$'\033[36m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
else
  C_RESET=''
  C_BOLD=''
  C_CYAN=''
  C_GREEN=''
  C_YELLOW=''
fi

BUILD_STEPS=6
BUILD_STEP=0
build_step() {
  BUILD_STEP=$((BUILD_STEP + 1))
  local label="$1" width=20 filled i bar=''
  filled=$((BUILD_STEP * width / BUILD_STEPS))
  for ((i = 0; i < filled; i++)); do bar+='#'; done
  for ((i = filled; i < width; i++)); do bar+='.'; done
  printf '%s[eddy-build] [%s] %d/%d %s%s\n' "$C_CYAN" "$bar" "$BUILD_STEP" "$BUILD_STEPS" "$label" "$C_RESET"
}


usage() {
  cat <<'USAGE'
Usage: sudo ./build-iso.sh
Environment overrides: NON_INTERACTIVE=1 TARGET_ARCH=amd64|arm64 COREUTILS_FLAVOR=rust|gnu KERNEL_FLAVOR=mainline|liquorix|zen BOOT_MODE=auto|uefi-systemd|legacy-grub|hybrid NVIDIA_MODE=auto|yes|no SELINUX_MODE=low|medium|high SUDO_IMPLEMENTATION=sudo-rs|sudo ENCRYPTION_MODE=tpm-auto|luks-passphrase|none LUKS_MEMORY_PROFILE=8gb-balanced|low-ram-strict|max-hardened ENABLE_PERSISTENCE=1|0 ALLOW_LTS_UPGRADE=1|0 THEME_ZIP=/path/Pond.zip WALLPAPER_JPG=/path/wallpaper.jpg
USAGE
}

on_exit() {
  local ec=$?
  set +e
  if [[ -n "${ROOTFS}" ]]; then
    for mp in "${ROOTFS}/dev/pts" "${ROOTFS}/dev" "${ROOTFS}/proc" "${ROOTFS}/sys" "${ROOTFS}/run"; do
      if mountpoint -q "$mp" 2>/dev/null; then
        umount -l "$mp" 2>/dev/null || umount "$mp" 2>/dev/null || true
      fi
    done
  fi
  if [[ ${#MOUNTED[@]} -gt 0 ]]; then
    local i
    for ((i=${#MOUNTED[@]}-1; i>=0; i--)); do
      if mountpoint -q "${MOUNTED[$i]}" 2>/dev/null; then
        umount -l "${MOUNTED[$i]}" 2>/dev/null || umount "${MOUNTED[$i]}" 2>/dev/null || true
      fi
    done
  fi
  exit "$ec"
}
trap on_exit EXIT

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || return 1
}

check_host_requirements() {
  # Commands actually used by this script to assemble the Live ISO.
  local required=(debootstrap mksquashfs xorriso grub-mkrescue mformat unzip curl chroot mount umount sha256sum rsync)
  # sgdisk/btrfs are only used at install time on the target machine by the
  # embedded helpers; a build host does not need them to create the ISO.
  local runtime=(sgdisk btrfs)
  local missing=()
  local c
  for c in "${required[@]}"; do
    require_cmd "$c" || missing+=("$c")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    die "Missing required host commands: ${missing[*]}. Install: debootstrap squashfs-tools xorriso grub-pc-bin grub-efi-amd64-bin grub-efi-arm64-bin mtools unzip curl coreutils rsync dosfstools"
  fi
  local missing_runtime=()
  for c in "${runtime[@]}"; do
    require_cmd "$c" || missing_runtime+=("$c")
  done
  if [[ ${#missing_runtime[@]} -gt 0 ]]; then
    warn "Host tools not found: ${missing_runtime[*]}. Install gdisk (sgdisk) and btrfs-progs (btrfs) on the target system for partitioning/snapshots; they are not needed to build this ISO."
  fi
}

check_grub_modules() {
  if [[ "$TARGET_ARCH" == "amd64" ]]; then
    [[ -d /usr/lib/grub/x86_64-efi ]] || die "Missing /usr/lib/grub/x86_64-efi (install grub-efi-amd64-bin)."
    [[ -d /usr/lib/grub/i386-pc ]] || die "Missing /usr/lib/grub/i386-pc (install grub-pc-bin)."
  elif [[ "$TARGET_ARCH" == "arm64" ]]; then
    [[ -d /usr/lib/grub/arm64-efi ]] || die "Missing /usr/lib/grub/arm64-efi (install grub-efi-arm64-bin)."
  else
    die "Unsupported TARGET_ARCH: $TARGET_ARCH"
  fi
}

wizard_step() {
  printf '\n%s%s==> Step %d/10: %s%s\n' "$C_BOLD" "$C_CYAN" "$1" "$2" "$C_RESET"
}

prompt_choice() {
  local var_name="$1"
  local prompt="$2"
  local default="$3"
  shift 3
  local allowed=("$@")
  local ans=""
  while true; do
    printf '  %sOptions: %s  |  Default: %s%s\n' "$C_GREEN" "${allowed[*]}" "$default" "$C_RESET"
    read -r -p "  ${prompt} [${C_BOLD}${default}${C_RESET}]: " ans || ans="$default"
    ans="${ans:-$default}"
    ans="$(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    local ok=0 a
    for a in "${allowed[@]}"; do
      if [[ "$ans" == "$a" ]]; then ok=1; break; fi
    done
    if [[ "$ok" -eq 1 ]]; then
      printf -v "$var_name" '%s' "$ans"
      return 0
    fi
    printf '  %sInvalid choice: %s. Please use one of: %s%s\n' "$C_YELLOW" "$ans" "${allowed[*]}" "$C_RESET"
  done
}

run_wizard() {
  echo
  printf '%s%sEddy Linux build wizard%s\n' "$C_BOLD" "$C_CYAN" "$C_RESET"
  echo "Press Enter to accept the default shown in brackets."
  echo "Type one of the listed options, or press Ctrl+C to cancel at any time."

  wizard_step 1 "Target Hardware Architecture"
  echo "   amd64: Standard Intel/AMD laptops and desktops with full Legacy BIOS + UEFI hybrid support and broad kernel/driver availability."
  echo "   arm64: ARM-based laptops/SBCs (Qualcomm/MediaTek/Apple-style SoCs); uses ports.ubuntu.com, UEFI boot, and Device Tree/ARM firmware handling."
  prompt_choice TARGET_ARCH "Select architecture (amd64/arm64)" "$TARGET_ARCH" amd64 arm64
  echo

  wizard_step 2 "Core Utilities Stack"
  echo "   rust: Ubuntu's Rust-rewritten coreutils (uutils variants where available) for modern memory-safety and fast execution with safe fallback."
  echo "   gnu: Traditional GNU coreutils for maximum legacy script compatibility and conservative fallback behavior."
  prompt_choice COREUTILS_FLAVOR "Select coreutils (rust/gnu)" "$COREUTILS_FLAVOR" rust gnu
  echo

  wizard_step 3 "Kernel Flavor"
  echo "   mainline: Official latest stable Ubuntu mainline kernel; best for maximum stability, broad hardware support, and predictable battery life."
  echo "   liquorix: Low-latency desktop/gaming kernel tuned for responsiveness and frame pacing; may use slightly more power on laptops."
  echo "   zen: Gaming/performance-focused kernel with aggressive scheduling; ideal for heavy multitasking and gaming rigs."
  prompt_choice KERNEL_FLAVOR "Select kernel (mainline/liquorix/zen)" "$KERNEL_FLAVOR" mainline liquorix zen
  echo

  wizard_step 4 "Bootloader Mode"
  echo "   auto: Detects/defaults to systemd-boot on UEFI machines and GRUB on Legacy BIOS (recommended; enforces UEFI on arm64)."
  echo "   uefi-systemd: Fast, minimal Pop!_OS-style boot manager for modern UEFI hardware with seamless Secure Boot signing."
  echo "   legacy-grub: Traditional bootloader for older MBR/Legacy BIOS PCs and dual-boot setups (amd64 only)."
  echo "   hybrid: Bundles both UEFI systemd-boot and Legacy BIOS GRUB in the ISO for maximum cross-machine compatibility (amd64)."
  prompt_choice BOOT_MODE "Select boot mode (auto/uefi-systemd/legacy-grub/hybrid)" "$BOOT_MODE" auto uefi-systemd legacy-grub hybrid
  echo

  wizard_step 5 "NVIDIA Drivers"
  echo "   auto: Enables proprietary NVIDIA stack automatically when appropriate; keeps the image lean on non-NVIDIA systems."
  echo "   yes: Pre-bundles proprietary NVIDIA drivers with nvidia-drm.modeset=1 for instant out-of-the-box GPU support (amd64-focused)."
  echo "   no: Skips NVIDIA packages to reduce ISO size and build time (best for Intel/AMD/ARM graphics)."
  prompt_choice NVIDIA_MODE "Select NVIDIA mode (auto/yes/no)" "$NVIDIA_MODE" auto yes no
  echo

  wizard_step 6 "SELinux Security Intensity"
  echo "   low: Permissive/audit-leaning baseline with minimal friction for custom scripts, gaming overlays, and third-party apps."
  echo "   medium: Balanced enforcing default (recommended) — protects core daemons and network services without breaking everyday desktop/Flatpak workflows."
  echo "   high: Strictest enforcing profile with tighter confinement and extra booleans locked down; best for high-risk or locked-down workstations."
  prompt_choice SELINUX_MODE "Select SELinux intensity (low/medium/high)" "$SELINUX_MODE" low medium high
  echo

  wizard_step 7 "Disk Encryption + TPM 2.0 Auto-Unlock"
  echo "   tpm-auto: Pop!_OS-style LUKS2 encryption bound to TPM 2.0 PCR measurements so authorized boots auto-unlock; keeps a recovery passphrase fallback."
  echo "   luks-passphrase: Standard LUKS2 full-disk encryption requiring a manual passphrase at every boot (best if TPM is disabled or untrusted)."
  echo "   none: Unencrypted Btrfs root for maximum raw I/O and simplest recovery; not recommended for laptops."
  prompt_choice ENCRYPTION_MODE "Select encryption mode (tpm-auto/luks-passphrase/none)" "$ENCRYPTION_MODE" tpm-auto luks-passphrase none
  echo

  wizard_step 8 "Encryption Memory Profile"
  echo "   8gb-balanced: Tuned Argon2id/PBKDF2 unlock caps and zswap (zstd, 20% max pool) so 8 GB RAM laptops unlock smoothly without OOM spikes."
  echo "   low-ram-strict: Conservative KDF memory limits during boot/unlock to protect constrained RAM/initramfs environments."
  echo "   max-hardened: Higher KDF memory cost for beefier desktops; may cause sluggish unlocks or memory pressure on 8 GB systems."
  prompt_choice LUKS_MEMORY_PROFILE "Select memory profile (8gb-balanced/low-ram-strict/max-hardened)" "$LUKS_MEMORY_PROFILE" 8gb-balanced low-ram-strict max-hardened
  echo

  wizard_step 9 "Live USB Persistence"
  echo "   Enabling persistence lets Wi-Fi settings and user files survive reboots on the Live USB when booted with a persistence volume/flag."
  echo "   Disabling it keeps every live boot fresh and stateless, which is simpler for demos and troubleshooting."
  prompt_choice ENABLE_PERSISTENCE "Enable live persistence (1/0)" "$ENABLE_PERSISTENCE" 1 0
  echo

  wizard_step 10 "LTS Base Upgrades"
  echo "   Enabling allows automatic jumps to future Ubuntu LTS bases (e.g., 24.04 -> 26.04) with snapshot rollback safety alongside point releases."
  echo "   Disabling restricts updates to point releases (26.04.x) for a more conservative, fixed-base lifecycle."
  prompt_choice ALLOW_LTS_UPGRADE "Allow LTS base upgrades (1/0)" "$ALLOW_LTS_UPGRADE" 1 0
  echo
}

normalize_config() {
  case "$TARGET_ARCH" in
    amd64|arm64) ;;
    *) die "Invalid TARGET_ARCH: $TARGET_ARCH" ;;
  esac

  if [[ "$TARGET_ARCH" == "arm64" ]]; then
    if [[ "$UBUNTU_MIRROR" == *"archive.ubuntu.com/ubuntu"* ]]; then
      UBUNTU_MIRROR="http://ports.ubuntu.com/ubuntu-ports"
    fi
    case "$BOOT_MODE" in
      legacy-grub|hybrid)
        warn "BOOT_MODE=$BOOT_MODE is not supported on arm64; using uefi-systemd."
        BOOT_MODE="uefi-systemd"
        ;;
      auto)
        BOOT_MODE="uefi-systemd"
        ;;
      uefi-systemd) ;;
      *) die "Invalid BOOT_MODE: $BOOT_MODE" ;;
    esac
  else
    case "$BOOT_MODE" in
      auto|uefi-systemd|legacy-grub|hybrid) ;;
      *) die "Invalid BOOT_MODE: $BOOT_MODE" ;;
    esac
  fi

  case "$COREUTILS_FLAVOR" in rust|gnu) ;; *) die "Invalid COREUTILS_FLAVOR: $COREUTILS_FLAVOR" ;; esac
  case "$KERNEL_FLAVOR" in mainline|liquorix|zen) ;; *) die "Invalid KERNEL_FLAVOR: $KERNEL_FLAVOR" ;; esac
  case "$NVIDIA_MODE" in auto|yes|no) ;; *) die "Invalid NVIDIA_MODE: $NVIDIA_MODE" ;; esac
  case "$SELINUX_MODE" in low|medium|high) ;; *) die "Invalid SELINUX_MODE: $SELINUX_MODE" ;; esac
  case "$SUDO_IMPLEMENTATION" in sudo-rs|sudo) ;; *) die "Invalid SUDO_IMPLEMENTATION: $SUDO_IMPLEMENTATION" ;; esac
  case "$ENCRYPTION_MODE" in none|luks-passphrase|tpm-auto) ;; *) die "Invalid ENCRYPTION_MODE: $ENCRYPTION_MODE" ;; esac
  case "$LUKS_MEMORY_PROFILE" in 8gb-balanced|low-ram-strict|max-hardened) ;; *) die "Invalid LUKS_MEMORY_PROFILE: $LUKS_MEMORY_PROFILE" ;; esac
  case "$ENABLE_PERSISTENCE" in 0|1) ;; *) die "Invalid ENABLE_PERSISTENCE: $ENABLE_PERSISTENCE" ;; esac
  case "$ALLOW_LTS_UPGRADE" in 0|1) ;; *) die "Invalid ALLOW_LTS_UPGRADE: $ALLOW_LTS_UPGRADE" ;; esac

  if [[ "$BOOT_MODE" == "auto" ]]; then
    if [[ -d /sys/firmware/efi ]]; then
      BOOT_MODE="uefi-systemd"
    else
      BOOT_MODE="legacy-grub"
    fi
  fi

  if [[ "$NVIDIA_MODE" == "auto" ]]; then
    # The ISO is built once and installed on many machines, so the build
    # host's GPU is irrelevant. Bundle the driver stack on amd64 targets.
    if [[ "$TARGET_ARCH" == "amd64" ]]; then
      NVIDIA_MODE="yes"
    else
      NVIDIA_MODE="no"
    fi
  fi

  if [[ "$TARGET_ARCH" == "arm64" && "$NVIDIA_MODE" == "yes" ]]; then
    warn "NVIDIA_MODE=yes on arm64 is uncommon; continuing but package availability may require fallback."
  fi
}

check_cross_arch() {
  local host_arch
  host_arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"
  case "$host_arch" in
    x86_64) host_arch="amd64" ;;
    aarch64) host_arch="arm64" ;;
  esac
  [[ "$host_arch" == "$TARGET_ARCH" ]] && return 0
  local qemu_bin
  case "$TARGET_ARCH" in
    arm64) qemu_bin="qemu-aarch64-static" ;;
    amd64) qemu_bin="qemu-x86_64-static" ;;
    *) die "Unsupported cross-build target: $TARGET_ARCH" ;;
  esac
  if ! command -v "$qemu_bin" >/dev/null 2>&1 || [[ ! -e /proc/sys/fs/binfmt_misc/register ]]; then
    die "Cross-architecture build (${host_arch} -> ${TARGET_ARCH}) requires qemu-user-static and binfmt-support. Install them, register binfmt_misc, or build on a native ${TARGET_ARCH} host."
  fi
  warn "Cross-architecture build: debootstrap/chroot will run ${TARGET_ARCH} binaries via qemu binfmt_misc."
}

print_summary() {
  log "Build configuration:"
  printf '  DISTRO_NAME=%s\n' "$DISTRO_NAME"
  printf '  DISTRO_SLUG=%s\n' "$DISTRO_SLUG"
  printf '  DISTRO_VERSION=%s\n' "$DISTRO_VERSION"
  printf '  UBUNTU_SUITE=%s\n' "$UBUNTU_SUITE"
  printf '  TARGET_ARCH=%s\n' "$TARGET_ARCH"
  printf '  UBUNTU_MIRROR=%s\n' "$UBUNTU_MIRROR"
  printf '  COREUTILS_FLAVOR=%s\n' "$COREUTILS_FLAVOR"
  printf '  KERNEL_FLAVOR=%s\n' "$KERNEL_FLAVOR"
  printf '  BOOT_MODE=%s\n' "$BOOT_MODE"
  printf '  NVIDIA_MODE=%s\n' "$NVIDIA_MODE"
  printf '  SELINUX_MODE=%s\n' "$SELINUX_MODE"
  printf '  SUDO_IMPLEMENTATION=%s\n' "$SUDO_IMPLEMENTATION"
  printf '  ENCRYPTION_MODE=%s\n' "$ENCRYPTION_MODE"
  printf '  LUKS_MEMORY_PROFILE=%s\n' "$LUKS_MEMORY_PROFILE"
  printf '  ENABLE_PERSISTENCE=%s\n' "$ENABLE_PERSISTENCE"
  printf '  ALLOW_LTS_UPGRADE=%s\n' "$ALLOW_LTS_UPGRADE"
  printf '  MESA_PPA=%s\n' "$MESA_PPA"
  printf '  THEME_ZIP=%s\n' "$THEME_ZIP"
  printf '  WALLPAPER_JPG=%s\n' "$WALLPAPER_JPG"
  printf '  WORKDIR=%s\n' "$WORKDIR"
  printf '  OUT_ISO=%s\n' "$OUT_ISO"
}

prepare_workdir() {
  if [[ -z "$WORKDIR" || "$WORKDIR" == "/" || "$WORKDIR" == "$HOME" || "$WORKDIR" == "$PWD" ]]; then
    die "Refusing to use unsafe WORKDIR=${WORKDIR:-<empty>}; choose a dedicated build directory."
  fi
  ROOTFS="${WORKDIR}/rootfs"
  ISODIR="${WORKDIR}/iso"
  rm -rf "${WORKDIR}"
  mkdir -p "${ROOTFS}" "${ISODIR}/boot/grub" "${ISODIR}/live" "${ISODIR}/EFI/BOOT"
}

mount_chroot_binds() {
  mkdir -p "${ROOTFS}/dev" "${ROOTFS}/dev/pts" "${ROOTFS}/proc" "${ROOTFS}/sys" "${ROOTFS}/run"
  mount --bind /dev "${ROOTFS}/dev"
  mount --bind /dev/pts "${ROOTFS}/dev/pts"
  mount -t proc proc "${ROOTFS}/proc"
  mount -t sysfs sys "${ROOTFS}/sys"
  mount --bind /run "${ROOTFS}/run"
  if [[ -f /etc/resolv.conf ]]; then
    cp -f /etc/resolv.conf "${ROOTFS}/etc/resolv.conf"
  fi
}

umount_chroot_binds() {
  local mp
  for mp in "${ROOTFS}/dev/pts" "${ROOTFS}/dev" "${ROOTFS}/proc" "${ROOTFS}/sys" "${ROOTFS}/run"; do
    if mountpoint -q "$mp" 2>/dev/null; then
      umount -l "$mp" 2>/dev/null || umount "$mp" 2>/dev/null || true
    fi
  done
}

bootstrap_rootfs() {
  log "Bootstrapping Ubuntu ${UBUNTU_SUITE} (${TARGET_ARCH}) from ${UBUNTU_MIRROR}"
  local include="ca-certificates,curl,gnupg,locales"
  debootstrap --arch="$TARGET_ARCH" --variant=minbase --include="$include" "$UBUNTU_SUITE" "$ROOTFS" "$UBUNTU_MIRROR"
}

write_sources_list() {
  local components="main restricted universe multiverse"
  local mirror="$UBUNTU_MIRROR"
  cat > "${ROOTFS}/etc/apt/sources.list" <<EOF
deb ${mirror} ${UBUNTU_SUITE} ${components}
deb ${mirror} ${UBUNTU_SUITE}-updates ${components}
deb ${mirror} ${UBUNTU_SUITE}-security ${components}
deb ${mirror} ${UBUNTU_SUITE}-backports ${components}
EOF
}

run_chroot() {
  local script_path="$1"
  chroot "${ROOTFS}" /usr/bin/env \
    DISTRO_NAME="$DISTRO_NAME" \
    DISTRO_SLUG="$DISTRO_SLUG" \
    DISTRO_VERSION="$DISTRO_VERSION" \
    UBUNTU_SUITE="$UBUNTU_SUITE" \
    TARGET_ARCH="$TARGET_ARCH" \
    UBUNTU_MIRROR="$UBUNTU_MIRROR" \
    ALLOW_LTS_UPGRADE="$ALLOW_LTS_UPGRADE" \
    COREUTILS_FLAVOR="$COREUTILS_FLAVOR" \
    KERNEL_FLAVOR="$KERNEL_FLAVOR" \
    BOOT_MODE="$BOOT_MODE" \
    NVIDIA_MODE="$NVIDIA_MODE" \
    SELINUX_MODE="$SELINUX_MODE" \
    SUDO_IMPLEMENTATION="$SUDO_IMPLEMENTATION" \
    ENCRYPTION_MODE="$ENCRYPTION_MODE" \
    LUKS_MEMORY_PROFILE="$LUKS_MEMORY_PROFILE" \
    ENABLE_PERSISTENCE="$ENABLE_PERSISTENCE" \
    MESA_PPA="$MESA_PPA" \
    WALLPAPER_JPG="$WALLPAPER_JPG" \
    EDDY_SNAPSHOT_KEEP="$EDDY_SNAPSHOT_KEEP" \
    C_CYAN="$C_CYAN" \
    C_RESET="$C_RESET" \
    DEBIAN_FRONTEND=noninteractive \
    /bin/bash -euo pipefail "$script_path"
}

configure_chroot() {
  log "Configuring chroot system"
  mkdir -p "${ROOTFS}/tmp/eddy-assets"
  if [[ -f "$THEME_ZIP" ]]; then
    cp -f "$THEME_ZIP" "${ROOTFS}/tmp/eddy-assets/pond-theme.zip"
  else
    warn "Theme zip not found at ${THEME_ZIP}; continuing without theme extraction."
  fi
  if [[ -f "$WALLPAPER_JPG" ]]; then
    cp -f "$WALLPAPER_JPG" "${ROOTFS}/tmp/eddy-assets/eddy-wallpaper.jpg"
  else
    warn "Wallpaper not found at ${WALLPAPER_JPG}; falling back to any wallpaper inside the theme zip."
  fi

  cat > "${ROOTFS}/tmp/eddy-configure.sh" <<'CHROOT'
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

log() { printf '[eddy-chroot] %s\n' "$*"; }
warn() { printf '[eddy-chroot] WARNING: %s\n' "$*" >&2; }
step() { printf '\n%s[eddy-chroot] ==> %s%s\n' "$C_CYAN" "$*" "$C_RESET"; }

echo "eddy-live" > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1 localhost
127.0.1.1 eddy-live
::1 localhost ip6-localhost ip6-loopback
ff02::1 ip6-allnodes
ff02::2 ip6-allrouters
EOF

mkdir -p /etc/apt/apt.conf.d /etc/apt/preferences.d /etc/dpkg/dpkg.cfg.d /usr/local/sbin /usr/local/bin /usr/share/applications /etc/xdg/autostart /etc/systemd/system /etc/systemd/system/timers.target.wants /etc/systemd/system/paths.target.wants /etc/kernel/postinst.d /etc/initramfs/post-update.d /etc/initramfs-tools/conf.d /etc/default /usr/lib/calamares/modules/eddy_rootmount /etc/calamares/modules /etc/calamares/branding/eddy /usr/share/backgrounds/eddy /usr/local/share/fonts/eddy /var/lib/eddy /var/lib/eddy/state

cat > /etc/apt/apt.conf.d/99eddy-norecommends <<'EOF'
APT::Install-Recommends "0";
APT::Install-Suggests "0";
EOF

# Show apt/dpkg's native progress bar (including during later updates on the
# installed system). APT automatically suppresses it when output is not a TTY.
cat > /etc/apt/apt.conf.d/99eddy-progress <<'EOF'
Dpkg::Progress-Fancy "1";
Dpkg::Use-Pty "0";
EOF

cat > /etc/apt/preferences.d/nosnap.pref <<'EOF'
Package: snapd
Pin: release a=*
Pin-Priority: -10
EOF

cat > /etc/apt/preferences.d/no-ubuntu-kernel.pref <<'EOF'
Package: linux-generic linux-image-generic linux-headers-generic linux-generic-hwe-* linux-image-generic-hwe-* linux-headers-generic-hwe-*
Pin: release o=Ubuntu
Pin-Priority: -10
EOF

cat > /etc/dpkg/dpkg.cfg.d/01_nodoc <<'EOF'
path-exclude /usr/share/doc/*
path-include /usr/share/doc/*/copyright
path-exclude /usr/share/man/*
path-exclude /usr/share/info/*
EOF

locale-gen en_US.UTF-8 || true
update-locale LANG=en_US.UTF-8

step "Refreshing package indexes"
apt-get update
step "Installing base tools"
apt-get install -y --no-install-recommends software-properties-common ca-certificates curl wget gnupg2 lsb-release apt-transport-https dbus-user-session systemd-sysv

if dpkg -l snapd >/dev/null 2>&1; then
  apt-get purge -y snapd || true
fi

if [[ "$TARGET_ARCH" == "amd64" ]]; then
  dpkg --add-architecture i386
fi

add-apt-repository -y universe || true
add-apt-repository -y restricted || true
add-apt-repository -y multiverse || true
add-apt-repository -y ppa:hepp3n/cosmic-epoch || warn "Could not add ppa:hepp3n/cosmic-epoch; COSMIC packages may be incomplete."
add-apt-repository -y "$MESA_PPA" || warn "Could not add Mesa PPA ${MESA_PPA}; continuing with default Mesa stack."
step "Refreshing indexes after repository setup"
apt-get update
step "Upgrading the base system (this is the longest step)"
apt-get full-upgrade -y

install_all_cosmic_epoch_packages() {
  local ppa_pkgs=() pkg
  log "Discovering all packages published by ppa:hepp3n/cosmic-epoch for ${UBUNTU_SUITE}/${TARGET_ARCH}..."
  mapfile -t ppa_pkgs < <(
    for list in /var/lib/apt/lists/*cosmic-epoch*Packages*; do
      [[ -f "$list" ]] || continue
      case "$list" in
        *Packages|*Packages.lz4|*Packages.gz|*Packages.xz|*Packages.zst|*Packages.bz2) ;;
        *) continue ;;
      esac
      if [[ -x /usr/lib/apt/apt-helper ]]; then
        /usr/lib/apt/apt-helper cat-file "$list" 2>/dev/null || true
      else
        case "$list" in
          *.lz4) lz4cat "$list" 2>/dev/null || true ;;
          *.gz) gzip -cd "$list" 2>/dev/null || true ;;
          *.xz) xzcat "$list" 2>/dev/null || true ;;
          *.zst) zstd -cd "$list" 2>/dev/null || true ;;
          *.bz2) bzip2 -cd "$list" 2>/dev/null || true ;;
          *) cat "$list" 2>/dev/null || true ;;
        esac
      fi
    done | awk -v suite="$UBUNTU_SUITE" '
      $1=="Package:" {pkg=$2}
      $1=="Version:" && $2 ~ ("~cosmic~" suite "$") {print pkg}
    ' | sort -u
  )

  if [[ ${#ppa_pkgs[@]} -eq 0 ]]; then
    warn "Could not enumerate cosmic-epoch PPA packages from apt lists; installing known COSMIC package set only."
    return 0
  fi

  log "Installing ${#ppa_pkgs[@]} cosmic-epoch packages: ${ppa_pkgs[*]}"
  if ! apt-get install -y --no-install-recommends "${ppa_pkgs[@]}"; then
    warn "Bulk cosmic-epoch install had conflicts; retrying packages individually."
    for pkg in "${ppa_pkgs[@]}"; do
      apt-get install -y --no-install-recommends "$pkg" || warn "Skipped cosmic-epoch package: $pkg"
    done
  fi
}


echo "ttf-mscorefonts-installer msttcorefonts/accepted-mscorefonts-eula select true" | debconf-set-selections

COMMON_PKGS=(
  linux-firmware firmware-sof-signed
  btrfs-progs snapper zstd util-linux gdisk dosfstools e2fsprogs parted
  cryptsetup cryptsetup-initramfs tpm2-tools clevis clevis-tpm2 clevis-luks
  initramfs-tools efibootmgr systemd-boot systemd-boot-efi systemd-boot-tools
  sbsigntool openssl mokutil ca-certificates
  dbus udev kmod locales tzdata keyboard-configuration console-setup
  network-manager network-manager-openvpn wireguard-tools wpasupplicant wireless-regdb bluez
  iproute2 iputils-ping iputils-tracepath netcat-openbsd openssh-client curl wget ethtool rfkill bind9-dnsutils
  nano vim-tiny less bash-completion file psmisc procps lsof htop pciutils usbutils dmidecode udisks2 gvfs gvfs-backends
  gnome-disk-utility baobab
  polkitd pkexec gnome-keyring
  xdg-desktop-portal xdg-desktop-portal-cosmic xdg-desktop-portal-gtk
  cosmic-session cosmic-greeter cosmic-comp cosmic-panel cosmic-applets cosmic-workspaces cosmic-launcher cosmic-notifications cosmic-osd cosmic-bg cosmic-icons cosmic-settings cosmic-settings-daemon cosmic-files cosmic-term cosmic-edit cosmic-screenshot cosmic-randr cosmic-applibrary cosmic-player cosmic-wallpapers cosmic-initial-setup cosmic-store
  libgl1-mesa-dri libglx-mesa0 libegl-mesa0 libgbm1 mesa-vulkan-drivers mesa-va-drivers mesa-utils libvulkan1 vulkan-tools
  pipewire pipewire-audio pipewire-pulse wireplumber libspa-0.2-bluetooth
  ffmpeg gstreamer1.0-plugins-base gstreamer1.0-plugins-good gstreamer1.0-plugins-bad gstreamer1.0-plugins-ugly gstreamer1.0-libav
  ubuntu-restricted-extras ubuntu-restricted-addons
  power-profiles-daemon fwupd cups avahi-daemon flatpak
  calamares zenity live-boot live-boot-initramfs-tools
  git tar xz-utils unzip zip p7zip-full fontconfig ubuntu-release-upgrader-core
  selinux-basics selinux-policy-default policycoreutils setools
  rsync jq
)

if [[ "$TARGET_ARCH" == "amd64" ]]; then
  COMMON_PKGS+=(grub-pc-bin thermald intel-media-va-driver va-driver-all libgl1-mesa-dri:i386 libglx-mesa0:i386 libegl-mesa0:i386 libgbm1:i386 mesa-vulkan-drivers:i386 libvulkan1:i386)
fi

if [[ "$TARGET_ARCH" == "arm64" ]]; then
  COMMON_PKGS+=(device-tree-compiler linux-firmware-qcom linux-firmware-mediatek grub-efi-arm64-bin grub-efi-arm64-signed shim-signed)
fi

if [[ "$TARGET_ARCH" == "amd64" ]]; then
  COMMON_PKGS+=(grub-efi-amd64-bin grub-efi-amd64-signed shim-signed)
fi

step "Installing ${#COMMON_PKGS[@]} core packages (desktop, tools, drivers)"
apt-get install -y --no-install-recommends "${COMMON_PKGS[@]}" || {
  warn "Bulk package install encountered an issue; retrying without unavailable packages."
  for pkg in "${COMMON_PKGS[@]}"; do
    apt-get install -y --no-install-recommends "$pkg" || warn "Skipped unavailable package: $pkg"
  done
}

install_all_cosmic_epoch_packages

step "Selecting coreutils ($COREUTILS_FLAVOR)"
if [[ "$COREUTILS_FLAVOR" == "rust" ]]; then
  if apt-cache show coreutils-from-uutils >/dev/null 2>&1; then
    apt-get install -y --no-install-recommends coreutils-from-uutils || warn "Could not install coreutils-from-uutils; keeping GNU coreutils."
  elif apt-cache show rust-coreutils >/dev/null 2>&1; then
    apt-get install -y --no-install-recommends rust-coreutils || warn "Could not install rust-coreutils; keeping GNU coreutils."
  elif apt-cache show uutils-coreutils >/dev/null 2>&1; then
    apt-get install -y --no-install-recommends uutils-coreutils || warn "Could not install uutils-coreutils; keeping GNU coreutils."
  else
    warn "No Rust coreutils package found in configured repositories; keeping GNU coreutils."
  fi
else
  apt-get install -y --no-install-recommends coreutils || true
fi

step "Installing sudo implementation ($SUDO_IMPLEMENTATION)"
if [[ "$SUDO_IMPLEMENTATION" == "sudo-rs" ]]; then
  if apt-cache show sudo-rs >/dev/null 2>&1; then
    apt-get install -y --no-install-recommends sudo-rs || warn "Could not install sudo-rs; falling back to sudo."
    if ! command -v sudo >/dev/null 2>&1 && command -v sudo-rs >/dev/null 2>&1; then
      ln -sf "$(command -v sudo-rs)" /usr/bin/sudo
    fi
  else
    warn "sudo-rs package not available; installing sudo."
    apt-get install -y --no-install-recommends sudo || true
  fi
else
  apt-get install -y --no-install-recommends sudo || true
fi

step "Installing NVIDIA stack ($NVIDIA_MODE)"
if [[ "$NVIDIA_MODE" == "yes" ]]; then
  NVIDIA_PKGS=(nvidia-driver-550 nvidia-dkms-550 nvidia-utils-550 libnvidia-gl-550 libnvidia-extra-550 nvidia-settings libnvidia-encode-550 libnvidia-decode-550 libnvidia-fbc1-550)
  if [[ "$TARGET_ARCH" == "amd64" ]]; then
    NVIDIA_PKGS+=(libnvidia-gl-550:i386)
  fi
  apt-get install -y --no-install-recommends "${NVIDIA_PKGS[@]}" || {
    warn "Preferred NVIDIA 550 packages unavailable; trying ubuntu-drivers-common/nvidia-driver meta."
    apt-get install -y --no-install-recommends ubuntu-drivers-common || true
    apt-get install -y --no-install-recommends nvidia-driver-535 || apt-get install -y --no-install-recommends nvidia-driver || warn "NVIDIA driver installation failed; continuing without proprietary NVIDIA stack."
  }
  mkdir -p /etc/modprobe.d /etc/default
  cat > /etc/modprobe.d/nvidia-drm-modeset.conf <<'EOF'
options nvidia-drm modeset=1
EOF
  if [[ -f /etc/default/grub ]]; then
    if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
      sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="quiet splash nvidia-drm.modeset=1 zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=1"/' /etc/default/grub
    else
      echo 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash nvidia-drm.modeset=1 zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=1"' >> /etc/default/grub
    fi
  fi
fi

mkdir -p /etc/initramfs-tools
touch /etc/initramfs-tools/modules
for mod in btrfs dm_crypt tpm_crb tpm_tis; do
  grep -qxF "$mod" /etc/initramfs-tools/modules || echo "$mod" >> /etc/initramfs-tools/modules
done

mkdir -p /etc/systemd/zram-generator.conf.d
cat > /etc/systemd/zram-generator.conf.d/eddy.conf <<'EOF'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
swap-priority = 100
EOF

cat > /etc/default/grub <<'EOF'
GRUB_DEFAULT=0
GRUB_TIMEOUT=5
GRUB_DISTRIBUTOR="Eddy"
GRUB_CMDLINE_LINUX_DEFAULT="quiet splash zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=1"
GRUB_CMDLINE_LINUX=""
EOF
if [[ "$NVIDIA_MODE" == "yes" ]]; then
  sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="quiet splash nvidia-drm.modeset=1 zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=1"/' /etc/default/grub
fi

mkdir -p /etc/environment.d
cat > /etc/environment <<'EOF'
MOZ_ENABLE_WAYLAND=1
ELECTRON_OZONE_PLATFORM_HINT=auto
QT_QPA_PLATFORM=wayland;xcb
EOF

install_zen_browser() {
  local arch url tmp zen_bin icon_path
  case "$TARGET_ARCH" in
    amd64) arch="x86_64" ;;
    arm64) arch="aarch64" ;;
    *) warn "Unsupported arch for Zen Browser: $TARGET_ARCH"; return 0 ;;
  esac

  if command -v zen >/dev/null 2>&1 && [[ -x /opt/zen/zen || -x /usr/local/bin/zen ]]; then
    log "Zen Browser already present: $(command -v zen)"
  else
    # Official Zen tarball URL (same source as the upstream install.sh).
    url="https://github.com/zen-browser/desktop/releases/latest/download/zen.linux-${arch}.tar.xz"
    tmp="$(mktemp -d)"
    log "Downloading Zen Browser tarball: $url"
    if curl -fL --progress-bar "$url" -o "$tmp/zen.tar.xz"; then
      rm -rf /opt/zen
      mkdir -p /opt/zen
      if tar -xJf "$tmp/zen.tar.xz" -C "$tmp"; then
        if [[ -d "$tmp/zen" ]]; then
          cp -a "$tmp/zen/." /opt/zen/
        else
          # Fallback for archives with a different top-level layout.
          tar -xJf "$tmp/zen.tar.xz" -C /opt/zen --strip-components=1 || true
        fi
      else
        warn "Failed to extract Zen Browser tarball."
      fi

      zen_bin=""
      if [[ -x /opt/zen/zen ]]; then
        zen_bin="/opt/zen/zen"
      elif [[ -x /opt/zen/zen-bin ]]; then
        zen_bin="/opt/zen/zen-bin"
      else
        zen_bin="$(find /opt/zen -maxdepth 3 -type f \( -name zen -o -name zen-bin -o -name zen-browser \) | head -n1 || true)"
      fi
      if [[ -n "$zen_bin" ]]; then
        chmod +x "$zen_bin" || true
        ln -sf "$zen_bin" /usr/local/bin/zen
        log "Zen Browser installed to /opt/zen (launcher: /usr/local/bin/zen)."
      else
        warn "Zen Browser archive extracted but executable was not found."
      fi
    else
      warn "Failed to download Zen Browser tarball from official release URL."
    fi
    rm -rf "$tmp"
  fi

  icon_path="/opt/zen/browser/chrome/icons/default/default128.png"
  [[ -f "$icon_path" ]] || icon_path="zen"

  mkdir -p /usr/share/applications
  cat > /usr/share/applications/zen.desktop <<DESK
[Desktop Entry]
Name=Zen Browser
Comment=Experience tranquillity while browsing the web without people tracking you!
Keywords=web;browser;internet
Exec=/usr/local/bin/zen %u
Icon=${icon_path}
Terminal=false
StartupNotify=true
StartupWMClass=zen-browser
NoDisplay=false
Type=Application
MimeType=text/html;text/xml;application/xhtml+xml;application/vnd.mozilla.xul+xml;text/mml;x-scheme-handler/http;x-scheme-handler/https;
Categories=Network;WebBrowser;
Actions=new-window;new-private-window;profile-manager-window;
[Desktop Action new-window]
Name=Open a New Window
Exec=/usr/local/bin/zen --new-window %u
[Desktop Action new-private-window]
Name=Open a New Private Window
Exec=/usr/local/bin/zen --private-window %u
[Desktop Action profile-manager-window]
Name=Open the Profile Manager
Exec=/usr/local/bin/zen --ProfileManager
DESK

  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
  fi

  if [[ -x /usr/local/bin/zen || -x /opt/zen/zen ]]; then
    log "Zen Browser ready."
  else
    warn "Zen Browser installation did not produce a runnable zen binary."
  fi
}
install_zen_browser

if [[ -x /usr/local/bin/zen || -x /opt/zen/zen ]]; then
  mkdir -p /etc/xdg
  cat > /etc/xdg/mimeapps.list <<'EOF'
[Default Applications]
text/html=zen.desktop
x-scheme-handler/http=zen.desktop
x-scheme-handler/https=zen.desktop
x-scheme-handler/about=zen.desktop
application/xhtml+xml=zen.desktop
EOF
else
  warn "Zen Browser was not installed; leaving browser defaults untouched."
fi

mkdir -p /etc/skel/.config/cosmic /usr/share/metainfo /usr/share/backgrounds/eddy /usr/local/share/fonts/eddy
if [[ -f /tmp/eddy-assets/pond-theme.zip ]]; then
  tmp_theme="$(mktemp -d)"
  if unzip -oq /tmp/eddy-assets/pond-theme.zip -d "$tmp_theme"; then
    if [[ -d "$tmp_theme/config/cosmic" ]]; then
      cp -a "$tmp_theme/config/cosmic/." /etc/skel/.config/cosmic/
    elif [[ -d "$tmp_theme/cosmic" ]]; then
      cp -a "$tmp_theme/cosmic/." /etc/skel/.config/cosmic/
    else
      cp -a "$tmp_theme/." /etc/skel/.config/cosmic/
    fi
    while IFS= read -r meta; do
      cp -f "$meta" /usr/share/metainfo/
    done < <(find "$tmp_theme" -maxdepth 2 -type f -name '*.metainfo.xml')
    find "$tmp_theme" -type f -iname '*.ttf' | while IFS= read -r font; do
      base="$(basename "$font")"
      if [[ "$base" =~ -[234]\.ttf$ ]]; then
        continue
      fi
      cp -f "$font" /usr/local/share/fonts/eddy/
    done

    wall_src=""
    if [[ -f /tmp/eddy-assets/eddy-wallpaper.jpg ]]; then
      wall_src="/tmp/eddy-assets/eddy-wallpaper.jpg"
    else
      wall_src="$(find "$tmp_theme" -type f \( -iname '*.jpg' -o -iname '*.png' \) | grep -iE 'wallpaper|babbling|canyon|river' | head -n1 || true)"
    fi
    if [[ -n "$wall_src" && -f "$wall_src" ]]; then
      cp -f "$wall_src" /usr/share/backgrounds/eddy/canyon-river.jpg
      cp -f "$wall_src" /usr/share/backgrounds/eddy/babbling-waters-boston-public-library.jpg
      bg_cfg="$(find /etc/skel/.config/cosmic -type f -path '*Background/v1/base' | head -n1 || true)"
      if [[ -n "$bg_cfg" ]]; then
        sed -i 's#source: Path("[^"]*")#source: Path("/usr/share/backgrounds/eddy/canyon-river.jpg")#' "$bg_cfg"
      fi
    else
      warn "No wallpaper asset found in theme zip or WALLPAPER_JPG override."
    fi
  else
    warn "Failed to extract theme zip; continuing without Pond theme."
  fi
  rm -rf "$tmp_theme"
else
  warn "No theme zip present in chroot; skipping Pond theme extraction."
fi

if [[ -f /tmp/eddy-assets/eddy-wallpaper.jpg && ! -f /usr/share/backgrounds/eddy/canyon-river.jpg ]]; then
  cp -f /tmp/eddy-assets/eddy-wallpaper.jpg /usr/share/backgrounds/eddy/canyon-river.jpg
fi

if [[ ! -f /usr/share/backgrounds/eddy/canyon-river.jpg ]] && [[ ! -f /usr/share/backgrounds/eddy/canyon-river.png ]]; then
  warn "No Eddy wallpaper was installed; set WALLPAPER_JPG or provide one inside the theme archive."
fi

mkdir -p /etc/fonts
cat > /etc/fonts/local.conf <<'EOF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <alias>
    <family>sans-serif</family>
    <prefer>
      <family>Inter</family>
      <family>Noto Sans</family>
      <family>DejaVu Sans</family>
    </prefer>
  </alias>
  <alias>
    <family>monospace</family>
    <prefer>
      <family>JetBrains Mono</family>
      <family>Noto Sans Mono</family>
      <family>DejaVu Sans Mono</family>
    </prefer>
  </alias>
</fontconfig>
EOF
fc-cache -f || true

cat > /usr/local/sbin/eddy-selinux-profile <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -f /etc/default/eddy ]]; then . /etc/default/eddy; fi
MODE="${1:-${SELINUX_MODE:-medium}}"
CONFIG="/etc/selinux/config"
mkdir -p /etc/selinux
case "$MODE" in
  low)
    SELINUX_VALUE="permissive"
    ;;
  medium|high)
    SELINUX_VALUE="enforcing"
    ;;
  *)
    echo "Invalid SELinux mode: $MODE" >&2
    exit 1
    ;;
esac
if [[ -f "$CONFIG" ]]; then
  sed -i "s/^SELINUX=.*/SELINUX=${SELINUX_VALUE}/" "$CONFIG" || true
  grep -q '^SELINUX=' "$CONFIG" || echo "SELINUX=${SELINUX_VALUE}" >> "$CONFIG"
  sed -i "s/^SELINUXTYPE=.*/SELINUXTYPE=default/" "$CONFIG" || true
  grep -q '^SELINUXTYPE=' "$CONFIG" || echo "SELINUXTYPE=default" >> "$CONFIG"
else
  cat > "$CONFIG" <<CFG
SELINUX=${SELINUX_VALUE}
SELINUXTYPE=default
CFG
fi
mkdir -p /etc/selinux/eddy
printf '%s\n' "$MODE" > /etc/selinux/eddy/mode
if command -v setsebool >/dev/null 2>&1; then
  case "$MODE" in
    low)
      setsebool -P deny_ptrace 0 || true
      ;;
    medium)
      setsebool -P deny_ptrace 0 || true
      ;;
    high)
      setsebool -P deny_ptrace 1 || true
      setsebool -P deny_execmem 1 || true
      ;;
  esac
fi
if command -v selinux-activate >/dev/null 2>&1; then
  selinux-activate >/dev/null 2>&1 || true
fi
echo "SELinux profile applied: $MODE ($SELINUX_VALUE)"
EOF
chmod +x /usr/local/sbin/eddy-selinux-profile
/usr/local/sbin/eddy-selinux-profile "$SELINUX_MODE" || warn "SELinux profile application deferred."

cat > /usr/local/sbin/eddy-mirror-select <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
DISTRO_SLUG="${DISTRO_SLUG:-eddy}"
UBUNTU_SUITE="${UBUNTU_SUITE:-resolute}"
TARGET_ARCH="${TARGET_ARCH:-$(dpkg --print-architecture 2>/dev/null || echo amd64)}"
SOURCES="/etc/apt/sources.list"
BACKUP="/var/lib/eddy/sources.list.bak"
mkdir -p /var/lib/eddy

if [[ "$TARGET_ARCH" == "arm64" ]]; then
  CANDIDATES=(
    "http://ports.ubuntu.com/ubuntu-ports"
    "https://ports.ubuntu.com/ubuntu-ports"
  )
else
  CANDIDATES=(
    "http://archive.ubuntu.com/ubuntu"
    "http://us.archive.ubuntu.com/ubuntu"
    "http://gb.archive.ubuntu.com/ubuntu"
    "http://mirror.math.princeton.edu/pub/ubuntu"
    "http://azure.archive.ubuntu.com/ubuntu"
  )
fi

if [[ -f "$SOURCES" ]]; then
  cp -f "$SOURCES" "$BACKUP"
fi

best_url=""
best_time=999999
for url in "${CANDIDATES[@]}"; do
  t="$(curl -o /dev/null -s -w '%{time_total}' --connect-timeout 2 --max-time 5 "${url}/dists/${UBUNTU_SUITE}/Release" || echo 999999)"
  printf 'Mirror candidate: %s (%ss)\n' "$url" "$t"
  if awk "BEGIN{exit !($t < $best_time)}"; then
    best_time="$t"
    best_url="$url"
  fi
done

if [[ -z "$best_url" || "$best_time" == "999999" ]]; then
  echo "No reachable mirror found; keeping existing sources." >&2
  exit 1
fi

components="main restricted universe multiverse"
cat > "$SOURCES" <<SRC
deb ${best_url} ${UBUNTU_SUITE} ${components}
deb ${best_url} ${UBUNTU_SUITE}-updates ${components}
deb ${best_url} ${UBUNTU_SUITE}-security ${components}
deb ${best_url} ${UBUNTU_SUITE}-backports ${components}
SRC

if ! apt-get update; then
  echo "Mirror update failed; restoring previous sources.list." >&2
  if [[ -f "$BACKUP" ]]; then
    cp -f "$BACKUP" "$SOURCES"
    apt-get update || true
  fi
  exit 1
fi
echo "Selected fastest mirror: $best_url"
EOF
chmod +x /usr/local/sbin/eddy-mirror-select

cat > /usr/local/sbin/eddy-luks-tpm-setup <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -f /etc/default/eddy ]]; then . /etc/default/eddy; fi
DEVICE="${1:-}"
MODE="${2:-${ENCRYPTION_MODE:-tpm-auto}}"
PROFILE="${3:-${LUKS_MEMORY_PROFILE:-8gb-balanced}}"
NAME="${4:-eddy_crypt}"
if [[ -z "$DEVICE" ]]; then
  echo "Usage: eddy-luks-tpm-setup <partition> [tpm-auto|luks-passphrase|none] [8gb-balanced|low-ram-strict|max-hardened] [mapper-name]" >&2
  exit 1
fi
if [[ "$MODE" == "none" ]]; then
  echo "Encryption disabled; nothing to do."
  exit 0
fi
case "$PROFILE" in
  8gb-balanced) PBKDF_MEM_KB=262144; PBKDF_PARALLEL=1; PBKDF_TIME_MS=2000 ;;
  low-ram-strict) PBKDF_MEM_KB=131072; PBKDF_PARALLEL=1; PBKDF_TIME_MS=1500 ;;
  max-hardened) PBKDF_MEM_KB=1048576; PBKDF_PARALLEL=2; PBKDF_TIME_MS=3000 ;;
  *) echo "Invalid LUKS memory profile: $PROFILE" >&2; exit 1 ;;
esac

if [[ ! -b "$DEVICE" ]]; then
  echo "Block device not found: $DEVICE" >&2
  exit 1
fi

PASSPHRASE="${LUKS_PASSPHRASE:-}"
if [[ -z "$PASSPHRASE" ]]; then
  if [[ -t 0 ]]; then
    read -rsp "Enter LUKS recovery passphrase: " PASSPHRASE
    echo
  else
    IFS= read -r PASSPHRASE || true
  fi
fi
if [[ -z "$PASSPHRASE" ]]; then
  echo "No LUKS passphrase supplied (set LUKS_PASSPHRASE or provide it on stdin)." >&2
  exit 1
fi

echo "Configuring LUKS2 on $DEVICE (profile=$PROFILE)."
printf '%s' "$PASSPHRASE" | cryptsetup luksFormat --type luks2 --batch-mode --key-file - --pbkdf argon2id --pbkdf-memory "$PBKDF_MEM_KB" --pbkdf-parallel "$PBKDF_PARALLEL" --iter-time "$PBKDF_TIME_MS" "$DEVICE"
printf '%s' "$PASSPHRASE" | cryptsetup open --key-file - "$DEVICE" "$NAME"

UUID="$(blkid -s UUID -o value "$DEVICE")"
mkdir -p /etc

write_crypttab() {
  local line="$1"
  local tmp
  if [[ -f /etc/crypttab ]]; then
    tmp="$(mktemp)"
    awk -v name="$NAME" '$1 != name' /etc/crypttab > "$tmp"
    cat "$tmp" > /etc/crypttab
    rm -f "$tmp"
  fi
  printf '%s\n' "$line" >> /etc/crypttab
}

if [[ "$MODE" == "tpm-auto" ]]; then
  if command -v systemd-cryptenroll >/dev/null 2>&1 && [[ -e /dev/tpmrm0 || -e /dev/tpm0 ]]; then
    if systemd-cryptenroll --unlock-key-file=<(printf '%s' "$PASSPHRASE") --tpm2-device=auto --tpm2-pcrs=7 "$DEVICE" || systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7 "$DEVICE"; then
      :
    else
      echo "systemd-cryptenroll TPM2 bind failed; trying clevis." >&2
      if command -v clevis >/dev/null 2>&1; then
        printf '%s' "$PASSPHRASE" | clevis luks bind -d "$DEVICE" tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}' || echo "TPM2 bind failed; passphrase fallback remains available." >&2
      fi
    fi
    write_crypttab "${NAME} UUID=${UUID} none tpm2-device=auto,discard"
  elif command -v clevis >/dev/null 2>&1; then
    printf '%s' "$PASSPHRASE" | clevis luks bind -d "$DEVICE" tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}' || echo "Clevis TPM2 bind failed; passphrase fallback remains available." >&2
    write_crypttab "${NAME} UUID=${UUID} none luks,discard"
  else
    echo "No TPM2 enrollment tool found; configuring passphrase-only unlock." >&2
    write_crypttab "${NAME} UUID=${UUID} none luks,discard"
  fi
else
  write_crypttab "${NAME} UUID=${UUID} none luks,discard"
fi

unset PASSPHRASE
update-initramfs -u -k all || update-initramfs -u
echo "LUKS2 setup complete for $DEVICE."
EOF
chmod +x /usr/local/sbin/eddy-luks-tpm-setup

cat > /usr/local/sbin/eddy-secureboot-sign <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
LOCK="/run/lock/eddy-secureboot.lock"
KEYDIR="${EDDY_SB_KEYDIR:-/etc/eddy/secureboot}"
KEY="${KEYDIR}/db.key"
CERT="${KEYDIR}/db.pem"

mkdir -p /run/lock "$KEYDIR"
exec 9>"$LOCK"
flock -x 9

log() { printf '[eddy-secureboot] %s\n' "$*"; }
warn() { printf '[eddy-secureboot] WARNING: %s\n' "$*" >&2; }

# Ubuntu does not ship sbctl, so sbsigntool is the primary signer. Reuse
# sbctl's db key if an administrator installed sbctl and already created one.
if command -v sbctl >/dev/null 2>&1 && [[ -f /var/lib/sbctl/keys/db/db.key && -f /var/lib/sbctl/keys/db/db.pem ]]; then
  KEY="/var/lib/sbctl/keys/db/db.key"
  CERT="/var/lib/sbctl/keys/db/db.pem"
fi

if ! command -v sbsign >/dev/null 2>&1; then
  warn "sbsign (package sbsigntool) is not installed; skipping Secure Boot signing."
  exit 0
fi

ensure_keys() {
  [[ -s "$KEY" && -s "$CERT" ]] && return 0
  command -v openssl >/dev/null 2>&1 || {
    warn "openssl is not installed; cannot create Secure Boot signing keys."
    return 1
  }
  local tmp_key tmp_cert
  tmp_key="$(mktemp "${KEYDIR}/db.key.XXXXXX")"
  tmp_cert="$(mktemp "${KEYDIR}/db.pem.XXXXXX")"
  if openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 7300 \
      -keyout "$tmp_key" -out "$tmp_cert" \
      -subj "/CN=Eddy Secure Boot/O=Eddy/C=US" >/dev/null 2>&1; then
    mv -f "$tmp_key" "$KEY"
    mv -f "$tmp_cert" "$CERT"
    chmod 0600 "$KEY"
    chmod 0644 "$CERT"
    log "Created Secure Boot signing key in ${KEYDIR}"
  else
    rm -f "$tmp_key" "$tmp_cert"
    warn "Failed to create Secure Boot signing keys."
    return 1
  fi
}

# Only PE/COFF images can be signed. initramfs images are gzip/xz data and
# sbsign correctly refuses them, so filter them out before trying.
is_pe() {
  local f="$1"
  [[ -f "$f" && -r "$f" ]] || return 1
  [[ "$(od -An -tx1 -N2 "$f" 2>/dev/null | tr -d ' \n')" == "4d5a" ]]
}

sign_file() {
  local f="$1" tmp mode owner
  is_pe "$f" || return 0
  # Skip files already signed with our key. sbsign would otherwise append a
  # duplicate signature, which breaks verification on some firmware.
  if sbverify --cert "$CERT" "$f" >/dev/null 2>&1; then
    log "Already signed: $f"
    return 0
  fi
  mode="$(stat -c %a "$f")"
  owner="$(stat -c %u:%g "$f")"
  tmp="$(mktemp "${f}.eddy.XXXXXX")"
  if sbsign --key "$KEY" --cert "$CERT" --output "$tmp" "$f" >/dev/null 2>&1 \
      && sbverify --cert "$CERT" "$tmp" >/dev/null 2>&1; then
    mv -f "$tmp" "$f"
    chmod "$mode" "$f"
    chown "$owner" "$f"
    log "Signed: $f"
  else
    rm -f "$tmp"
    warn "Could not sign: $f"
  fi
  return 0
}

ensure_keys || exit 0

shopt -s nullglob
for img in /boot/vmlinuz-* /boot/vmlinux-* /boot/efi/EFI/Linux/*.efi \
           /usr/lib/systemd/boot/efi/systemd-boot*.efi \
           /usr/lib/grub/*-efi*/monolithic/gcd*.efi; do
  sign_file "$img"
done

if [[ -d /boot/efi/EFI ]]; then
  while IFS= read -r -d '' efi; do
    sign_file "$efi"
  done < <(find /boot/efi/EFI -type f -iname '*.efi' -print0)
fi

log "Secure Boot signing pass complete."
EOF
chmod +x /usr/local/sbin/eddy-secureboot-sign

cat > /etc/kernel/postinst.d/zz-eddy-secureboot <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
/usr/local/sbin/eddy-secureboot-sign || true
EOF
chmod +x /etc/kernel/postinst.d/zz-eddy-secureboot

cat > /etc/initramfs/post-update.d/zz-eddy-secureboot <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
/usr/local/sbin/eddy-secureboot-sign || true
EOF
chmod +x /etc/initramfs/post-update.d/zz-eddy-secureboot

cat > /etc/apt/apt.conf.d/99eddy-secureboot <<'EOF'
DPkg::Post-Invoke { "if [ -x /usr/local/sbin/eddy-secureboot-sign ]; then /usr/local/sbin/eddy-secureboot-sign || true; fi"; };
EOF

cat > /etc/systemd/system/eddy-kernel-sign.service <<'EOF'
[Unit]
Description=Eddy Secure Boot signing sweep
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/eddy-secureboot-sign
EOF

cat > /etc/systemd/system/eddy-kernel-sign.path <<'EOF'
[Unit]
Description=Watch kernel and boot artifacts for Secure Boot signing

[Path]
PathChanged=/boot
PathChanged=/boot/efi/EFI
Unit=eddy-kernel-sign.service

[Install]
WantedBy=multi-user.target
EOF

cat > /usr/local/sbin/eddy-prune-kernels <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
KEEP="${1:-1}"
RUNNING="$(uname -r)"
mapfile -t VERSIONS < <(ls /boot/vmlinuz-* 2>/dev/null | sed 's#^.*/vmlinuz-##' | sort -V | uniq || true)
if [[ ${#VERSIONS[@]} -le $((KEEP + 1)) ]]; then
  echo "No old kernels to prune."
  exit 0
fi
TO_KEEP=("$RUNNING")
if [[ ${#VERSIONS[@]} -ge 1 ]]; then
  last=""
  for v in "${VERSIONS[@]}"; do
    if [[ "$v" != "$RUNNING" ]]; then last="$v"; fi
  done
  if [[ -n "$last" ]]; then TO_KEEP+=("$last"); fi
fi
is_kept() {
  local v="$1" k
  for k in "${TO_KEEP[@]}"; do [[ "$k" == "$v" ]] && return 0; done
  return 1
}
for v in "${VERSIONS[@]}"; do
  if is_kept "$v"; then
    echo "Keeping kernel: $v"
    continue
  fi
  ESC_VER="$(printf '%s' "$v" | sed 's/[.[\*^$()+?{}|]/\\&/g')"
  mapfile -t PKGS < <(dpkg-query -W -f='${binary:Package}\n' 2>/dev/null | grep -E "^linux-(headers|image|image-unsigned|modules)-${ESC_VER}(-|_|$)" || true)
  if [[ ${#PKGS[@]} -gt 0 ]]; then
    apt-get purge -y "${PKGS[@]}" || true
  fi
  rm -f "/boot/vmlinuz-${v}" "/boot/initrd.img-${v}" "/boot/config-${v}" "/boot/System.map-${v}" || true
done
update-grub 2>/dev/null || true
EOF
chmod +x /usr/local/sbin/eddy-prune-kernels

cat > /usr/local/sbin/eddy-mainline-install <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -f /etc/default/eddy ]]; then . /etc/default/eddy; fi
FLAVOR="${1:-${KERNEL_FLAVOR:-mainline}}"
ARCH="$(dpkg --print-architecture)"
TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

log() { printf '[eddy-kernel] %s\n' "$*"; }
warn() { printf '[eddy-kernel] WARNING: %s\n' "$*" >&2; }
die() { printf '[eddy-kernel] ERROR: %s\n' "$*" >&2; exit 1; }

install_mainline() {
  local base="https://kernel.ubuntu.com/mainline"
  local latest
  latest="$(curl -fsSL "${base}/" | grep -oP 'href="v[0-9]+\.[0-9]+(\.[0-9]+)?/"' | sed 's#href="v##;s#/"##' | grep -v '\-rc' | sort -V | tail -n1)"
  [[ -n "$latest" ]] || die "Could not determine latest stable mainline kernel."
  log "Latest stable mainline kernel: v${latest}"
  local page="${base}/v${latest}/"
  local arch_dir
  case "$ARCH" in
    amd64) arch_dir="amd64" ;;
    arm64) arch_dir="arm64" ;;
    *) die "Unsupported arch for mainline: $ARCH" ;;
  esac
  curl -fsSL "$page" -o "$TMP/index.html"
  mapfile -t urls < <(grep -oP 'href="\K[^"]+\.deb' "$TMP/index.html" | sed "s#^#${page}#" | grep "/${arch_dir}/" | grep -E '(linux-image-unsigned|linux-modules|linux-headers)' | grep -v 'lowlatency' || true)
  if [[ ${#urls[@]} -eq 0 ]]; then
    mapfile -t urls < <(grep -oP 'href="\K[^"]+\.deb' "$TMP/index.html" | sed "s#^#${page}#" | grep -E '(linux-image-unsigned|linux-modules|linux-headers)' | grep -v 'lowlatency' || true)
  fi
  [[ ${#urls[@]} -gt 0 ]] || die "No kernel .deb URLs found for v${latest} (${ARCH})."
  curl -fsSL "${page}${arch_dir}/CHECKSUMS" -o "$TMP/CHECKSUMS" || curl -fsSL "${page}CHECKSUMS" -o "$TMP/CHECKSUMS" || die "Could not download CHECKSUMS."
  local u f
  for u in "${urls[@]}"; do
    f="$TMP/$(basename "$u")"
    log "Downloading $(basename "$u")"
    curl -fL "$u" -o "$f"
  done
  awk '
    /^# Checksums-Sha256:/ { in_sha256=1; next }
    /^#/ { if (in_sha256) in_sha256=0; next }
    in_sha256 && NF>=2 { name=$2; sub(".*/", "", name); print $1 "  " name }
  ' "$TMP/CHECKSUMS" > "$TMP/SHA256SUMS"

  local deb_count verified_count
  deb_count="$(find "$TMP" -maxdepth 1 -type f -name '*.deb' | wc -l)"
  verified_count="$(cd "$TMP" && sha256sum -c --ignore-missing SHA256SUMS 2>/dev/null | grep -c ': OK$' || true)"
  if [[ "$deb_count" -gt 0 && "$verified_count" -ge "$deb_count" ]]; then
    log "Verified ${verified_count} kernel package checksums."
  else
    die "Kernel CHECKSUMS verification failed (${verified_count}/${deb_count} packages verified)."
  fi
  dpkg -i "$TMP"/*.deb || apt-get -f install -y
}

install_liquorix() {
  if ! grep -Rq "liquorix" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null; then
    add-apt-repository -y ppa:damentz/liquorix || true
    apt-get update || true
  fi
  if apt-cache show linux-image-liquorix-amd64 >/dev/null 2>&1 && [[ "$ARCH" == "amd64" ]]; then
    apt-get install -y --no-install-recommends linux-image-liquorix-amd64 linux-headers-liquorix-amd64
  elif apt-cache show linux-image-liquorix-arm64 >/dev/null 2>&1 && [[ "$ARCH" == "arm64" ]]; then
    apt-get install -y --no-install-recommends linux-image-liquorix-arm64 linux-headers-liquorix-arm64
  else
    warn "Liquorix packages not available; falling back to mainline."
    install_mainline
    return
  fi
}

install_zen() {
  if ! grep -Rq "zen-kernel" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null; then
    add-apt-repository -y ppa:zen-kernel/zen-kernel || true
    apt-get update || true
  fi
  if ! grep -Rq "liquorix" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null; then
    add-apt-repository -y ppa:damentz/liquorix || true
    apt-get update || true
  fi
  if apt-cache show linux-image-zen-amd64 >/dev/null 2>&1 && [[ "$ARCH" == "amd64" ]]; then
    apt-get install -y --no-install-recommends linux-image-zen-amd64 linux-headers-zen-amd64
  elif apt-cache show linux-image-liquorix-amd64 >/dev/null 2>&1 && [[ "$ARCH" == "amd64" ]]; then
    warn "Zen kernel package unavailable; using Liquorix performance kernel as fallback."
    apt-get install -y --no-install-recommends linux-image-liquorix-amd64 linux-headers-liquorix-amd64
  elif apt-cache show linux-image-liquorix-arm64 >/dev/null 2>&1 && [[ "$ARCH" == "arm64" ]]; then
    warn "Zen kernel package unavailable on arm64; using Liquorix performance kernel as fallback."
    apt-get install -y --no-install-recommends linux-image-liquorix-arm64 linux-headers-liquorix-arm64
  else
    warn "Zen/Liquorix packages unavailable; falling back to mainline."
    install_mainline
    return
  fi
}

case "$FLAVOR" in
  mainline) install_mainline ;;
  liquorix) install_liquorix ;;
  zen) install_zen ;;
  *) die "Unknown kernel flavor: $FLAVOR" ;;
esac

KVER="$(ls -1 /lib/modules 2>/dev/null | sort -V | tail -n1)"
if [[ -n "$KVER" ]]; then
  update-initramfs -c -k "$KVER" || update-initramfs -u -k "$KVER"
fi

mkdir -p /boot/efi
if mountpoint -q /boot/efi 2>/dev/null; then
  mkdir -p /boot/efi/EFI/eddy
  if [[ -n "${KVER:-}" && -f "/boot/vmlinuz-${KVER}" ]]; then
    cp -f "/boot/vmlinuz-${KVER}" /boot/efi/EFI/eddy/vmlinuz.efi
  fi
  if [[ -n "${KVER:-}" && -f "/boot/initrd.img-${KVER}" ]]; then
    cp -f "/boot/initrd.img-${KVER}" /boot/efi/EFI/eddy/initrd.img
  fi
  if [[ -d /usr/lib/linux-image-"${KVER:-}" ]]; then
    mkdir -p /boot/efi/EFI/eddy/dtbs
    cp -a /usr/lib/linux-image-"${KVER}"/* /boot/efi/EFI/eddy/dtbs/ 2>/dev/null || true
  fi
  if compgen -G "/lib/firmware/*/device-tree/*.dtb" >/dev/null 2>&1; then
    mkdir -p /boot/efi/EFI/eddy/dtbs
    cp -a /lib/firmware/*/device-tree/*.dtb /boot/efi/EFI/eddy/dtbs/ 2>/dev/null || true
  fi
fi

/usr/local/sbin/eddy-secureboot-sign || true
log "Kernel installation complete (${FLAVOR})."
EOF
chmod +x /usr/local/sbin/eddy-mainline-install

cat > /usr/local/sbin/eddy-snapshot <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -f /etc/default/eddy ]]; then . /etc/default/eddy; fi
ACTION="${1:-create}"
LABEL="${2:-manual}"
KEEP="${EDDY_SNAPSHOT_KEEP:-1}"
SNAP_ROOT="/.snapshots"
MANIFEST="/var/lib/eddy/generations.json"
mkdir -p "$SNAP_ROOT" /var/lib/eddy
[[ -f "$MANIFEST" ]] || echo '[]' > "$MANIFEST"

current_kernel() {
  uname -r 2>/dev/null || ls -1 /lib/modules 2>/dev/null | sort -V | tail -n1 || echo unknown
}

ensure_subvols() {
  if ! btrfs subvolume show / >/dev/null 2>&1; then
    echo "Root is not a Btrfs subvolume; snapshot skipped." >&2
    exit 0
  fi
}

refresh_rollback() {
  local root_src mp
  ensure_subvols
  root_src="$(findmnt -n -o SOURCE / | sed 's/\[.*\]//')"
  mp="$(mktemp -d)"
  mount -o subvolid=5 "$root_src" "$mp"
  if btrfs subvolume show "$mp/@rollback" >/dev/null 2>&1; then
    btrfs subvolume delete "$mp/@rollback" >/dev/null 2>&1 || true
  fi
  btrfs subvolume snapshot "$mp/@" "$mp/@rollback" >/dev/null
  umount "$mp"
  rmdir "$mp"
}

create_snapshot() {
  local id ts root_src mp path kver
  ensure_subvols
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  id="${ts}-${LABEL}"
  root_src="$(findmnt -n -o SOURCE / | sed 's/\[.*\]//')"
  mp="$(mktemp -d)"
  mount -o subvolid=5 "$root_src" "$mp"
  mkdir -p "$mp/@snapshots"
  path="$mp/@snapshots/${id}"
  btrfs subvolume snapshot -r "$mp/@" "$path" >/dev/null
  umount "$mp"
  rmdir "$mp"
  kver="$(current_kernel)"
  local tmp
  tmp="$(mktemp)"
  if ! jq --arg id "$id" --arg label "$LABEL" --arg kernel "$kver" --arg time "$ts" '. + [{"id":$id,"label":$label,"kernel":$kernel,"created":$time,"signed":true}]' "$MANIFEST" > "$tmp"; then
    rm -f "$tmp"
    echo "Failed to update snapshot manifest ${MANIFEST}" >&2
    return 1
  fi
  mv "$tmp" "$MANIFEST"
  refresh_rollback
  /usr/local/sbin/eddy-sync-boot-entries || true
  echo "Created snapshot: $id"
}

prune_snapshots() {
  local root_src mp deleted=() snap tmp
  ensure_subvols
  root_src="$(findmnt -n -o SOURCE / | sed 's/\[.*\]//')"
  mp="$(mktemp -d)"
  mount -o subvolid=5 "$root_src" "$mp"
  mapfile -t snaps < <(ls -1 "$mp/@snapshots" 2>/dev/null | sort || true)
  if [[ ${#snaps[@]} -gt "$KEEP" ]]; then
    local del_count=$((${#snaps[@]} - KEEP))
    for ((i=0; i<del_count; i++)); do
      snap="${snaps[$i]}"
      if btrfs subvolume delete "$mp/@snapshots/${snap}" >/dev/null 2>&1; then
        deleted+=("$snap")
      fi
    done
  fi
  umount "$mp"
  rmdir "$mp"

  if [[ ${#deleted[@]} -gt 0 && -f "$MANIFEST" ]] && command -v jq >/dev/null 2>&1; then
    tmp="$(mktemp)"
    cp -f "$MANIFEST" "$tmp"
    for snap in "${deleted[@]}"; do
      if jq --arg id "$snap" 'map(select(.id != $id))' "$tmp" > "${tmp}.new"; then
        mv -f "${tmp}.new" "$tmp"
      else
        rm -f "${tmp}.new"
      fi
    done
    mv -f "$tmp" "$MANIFEST"
  fi
  /usr/local/sbin/eddy-sync-boot-entries || true
}

case "$ACTION" in
  create) create_snapshot ;;
  prune) prune_snapshots ;;
  refresh-rollback) refresh_rollback ;;
  *)
    echo "Usage: eddy-snapshot [create|prune|refresh-rollback] [label]" >&2
    exit 1
    ;;
esac
EOF
chmod +x /usr/local/sbin/eddy-snapshot

cat > /usr/local/sbin/eddy-sync-boot-entries <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -f /etc/default/eddy ]]; then . /etc/default/eddy; fi
ESP="${ESP:-/boot/efi}"
LOADER_DIR="${ESP}/loader"
ENTRIES_DIR="${LOADER_DIR}/entries"
DISTRO_NAME="${DISTRO_NAME:-Eddy}"
DISTRO_VERSION="${DISTRO_VERSION:-26.04.1}"
ROOTFLAGS_BASE="quiet splash zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=1"
mkdir -p "$ENTRIES_DIR" "${ESP}/EFI/eddy"

KVER="$(ls -1 /lib/modules 2>/dev/null | sort -V | tail -n1 || true)"
[[ -n "$KVER" ]] || KVER="$(uname -r)"
VMLINUX="/boot/vmlinuz-${KVER}"
INITRD="/boot/initrd.img-${KVER}"
if [[ -f "$VMLINUX" ]]; then cp -f "$VMLINUX" "${ESP}/EFI/eddy/vmlinuz.efi" 2>/dev/null || true; fi
if [[ -f "$INITRD" ]]; then cp -f "$INITRD" "${ESP}/EFI/eddy/initrd.img" 2>/dev/null || true; fi

ROOT_SRC="$(findmnt -n -o SOURCE / 2>/dev/null | sed 's/\[.*\]//')"
ROOT_UUID="$(blkid -s UUID -o value "$ROOT_SRC" 2>/dev/null || true)"
if [[ -n "$ROOT_UUID" ]]; then
  ROOT_ARG="root=UUID=${ROOT_UUID}"
else
  ROOT_ARG="root=LABEL=eddy-root"
fi
LUKS_OPTS=""
if [[ -f /etc/crypttab ]]; then
  LUKS_UUID="$(awk '$2 ~ /^UUID=/ { sub(/^UUID=/, "", $2); print $2; exit }' /etc/crypttab 2>/dev/null || true)"
  [[ -n "$LUKS_UUID" ]] && LUKS_OPTS="rd.luks.uuid=${LUKS_UUID}"
fi

DTB_LINE=""
if [[ "$(dpkg --print-architecture 2>/dev/null || echo amd64)" == "arm64" ]]; then
  DTB="$(find /usr/lib/linux-image-"$KVER" /boot/dtbs -type f -name '*.dtb' 2>/dev/null | head -n1 || true)"
  if [[ -n "$DTB" ]]; then
    mkdir -p "${ESP}/EFI/eddy/dtbs"
    cp -f "$DTB" "${ESP}/EFI/eddy/dtbs/devicetree.dtb"
    DTB_LINE="devicetree /EFI/eddy/dtbs/devicetree.dtb"
  fi
fi

cat > "${ENTRIES_DIR}/eddy-current.conf" <<ENTRY
title ${DISTRO_NAME} ${DISTRO_VERSION}
linux /EFI/eddy/vmlinuz.efi
initrd /EFI/eddy/initrd.img
${DTB_LINE}
options ${LUKS_OPTS} ${ROOT_ARG} rootflags=subvol=@ rw ${ROOTFLAGS_BASE}
ENTRY

cat > "${ENTRIES_DIR}/eddy-rollback.conf" <<ENTRY
title ${DISTRO_NAME} ${DISTRO_VERSION} (Rollback)
linux /EFI/eddy/vmlinuz.efi
initrd /EFI/eddy/initrd.img
${DTB_LINE}
options ${LUKS_OPTS} ${ROOT_ARG} rootflags=subvol=@rollback rw ${ROOTFLAGS_BASE}
ENTRY

if [[ -f /var/lib/eddy/generations.json ]] && command -v jq >/dev/null 2>&1; then
  idx=0
  jq -r '.[-5:][]?.id' /var/lib/eddy/generations.json 2>/dev/null | while IFS= read -r gid; do
    [[ -n "$gid" ]] || continue
    idx=$((idx+1))
    cat > "${ENTRIES_DIR}/eddy-gen-${idx}.conf" <<ENTRY
title ${DISTRO_NAME} ${DISTRO_VERSION} (Snapshot ${gid})
linux /EFI/eddy/vmlinuz.efi
initrd /EFI/eddy/initrd.img
${DTB_LINE}
options ${LUKS_OPTS} ${ROOT_ARG} rootflags=subvol=@snapshots/${gid} ro ${ROOTFLAGS_BASE}
ENTRY
  done || true
fi

if command -v grub-mkconfig >/dev/null 2>&1 && [[ -d /boot/grub ]]; then
  grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1 || true
fi
EOF
chmod +x /usr/local/sbin/eddy-sync-boot-entries

cat > /usr/local/sbin/eddy-sync-lts-version <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -f /etc/default/eddy ]]; then . /etc/default/eddy; fi
ALLOW_LTS_UPGRADE="${ALLOW_LTS_UPGRADE:-1}"
CURRENT="${DISTRO_VERSION:-26.04.1}"
META_URL="https://changelogs.ubuntu.com/meta-release-lts"
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT
if curl -fsSL "$META_URL" -o "$TMP"; then
  :
else
  echo "Could not fetch meta-release-lts; keeping local version ${CURRENT}."
  exit 0
fi

mapfile -t LTS_VERSIONS < <(awk -F': ' '/^Version:/ {print $2}' "$TMP" | awk '{print $1}' | grep -E '^[0-9]+\.[0-9]+' | sort -V | uniq)
CURRENT_BASE="${CURRENT%%.*}.${CURRENT#*.}"
CURRENT_BASE="${CURRENT_BASE%%.*}"
CURRENT_MM="${CURRENT%.*}"

TARGET_POINT="$CURRENT"
for v in "${LTS_VERSIONS[@]}"; do
  if [[ "$v" == "$CURRENT_MM".* ]]; then
    if dpkg --compare-versions "$v" gt "$TARGET_POINT"; then TARGET_POINT="$v"; fi
  fi
done

TARGET_BASE=""
for v in "${LTS_VERSIONS[@]}"; do
  mm="${v%.*}"
  if [[ "$mm" =~ ^[0-9]+\.[0-9]+$ && "${mm##*.}" == "04" ]]; then
    if [[ $((10#${mm%%.*} % 2)) -eq 0 ]]; then
      TARGET_BASE="$v"
    fi
  fi
done

NEW_VERSION="$TARGET_POINT"
if [[ "$ALLOW_LTS_UPGRADE" == "1" && -n "$TARGET_BASE" ]]; then
  if dpkg --compare-versions "${TARGET_BASE%.*}" gt "$CURRENT_MM"; then
    NEW_VERSION="$TARGET_BASE"
  fi
fi

if [[ -z "$NEW_VERSION" ]]; then
  NEW_VERSION="$CURRENT"
fi

if [[ "$NEW_VERSION" != "$CURRENT" ]]; then
  echo "Updating Eddy version metadata: $CURRENT -> $NEW_VERSION"
  sed -i "s/^VERSION_ID=.*/VERSION_ID=\"${NEW_VERSION}\"/" /etc/os-release || true
  sed -i "s/^VERSION=.*/VERSION=\"${NEW_VERSION} (${UBUNTU_SUITE^})\"/" /etc/os-release || true
  sed -i "s/^PRETTY_NAME=.*/PRETTY_NAME=\"${DISTRO_NAME} ${NEW_VERSION}\"/" /etc/os-release || true
  printf '%s\n' "$NEW_VERSION" > /var/lib/eddy/state/version
else
  printf '%s\n' "$CURRENT" > /var/lib/eddy/state/version
fi
EOF
chmod +x /usr/local/sbin/eddy-sync-lts-version

cat > /usr/local/sbin/eddy-check-updates <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -f /etc/default/eddy ]]; then . /etc/default/eddy; fi
apt-get update >/dev/null 2>&1 || true
UPDATES="$(apt list --upgradable 2>/dev/null | grep -vc '^Listing' || true)"
SECURITY="$(apt-get -s dist-upgrade 2>/dev/null | grep -c '^Inst .*security' || true)"
if command -v do-release-upgrade >/dev/null 2>&1 && [[ "${ALLOW_LTS_UPGRADE:-1}" == "1" ]]; then
  if do-release-upgrade -c >/dev/null 2>&1; then
    echo "lts-base-upgrade=available"
  else
    echo "lts-base-upgrade=none"
  fi
else
  echo "lts-base-upgrade=disabled"
fi
echo "apt-updates=${UPDATES}"
echo "security-updates=${SECURITY}"
EOF
chmod +x /usr/local/sbin/eddy-check-updates

cat > /usr/local/sbin/eddy-safe-update <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -f /etc/default/eddy ]]; then . /etc/default/eddy; fi
IF_AVAILABLE=0
[[ "${1:-}" == "--if-available" ]] && IF_AVAILABLE=1
LOG="/var/log/eddy-safe-update.log"
mkdir -p /var/log /var/lib/eddy
exec >>"$LOG" 2>&1

echo "=== $(date -u +%Y-%m-%dT%H:%M:%SZ) eddy-safe-update start ==="

verify_system_health() {
  dpkg --audit || return 1
  apt-get check || return 1
  [[ "$(findmnt -n -o RW / 2>/dev/null)" == "rw" ]] || return 1
  local btrfs_stats
  btrfs_stats="$(btrfs device stats / 2>/dev/null || true)"
  if printf '%s\n' "$btrfs_stats" | awk 'NF && $NF != 0 { found=1 } END { exit !found }'; then
    return 1
  fi
  findmnt -n /home >/dev/null || return 1
  systemctl is-active --quiet NetworkManager || return 1
  systemctl is-active --quiet dbus || return 1
  systemctl is-active --quiet cosmic-greeter || systemctl is-enabled --quiet cosmic-greeter || return 1
  if command -v getenforce >/dev/null 2>&1; then
    local mode
    mode="$(getenforce 2>/dev/null || true)"
    case "${SELINUX_MODE:-medium}" in
      low)
        [[ "$mode" == "Permissive" || "$mode" == "Disabled" || "$mode" == "Enforcing" ]] || return 1
        ;;
      medium|high)
        [[ "$mode" == "Enforcing" || "$mode" == "Permissive" || "$mode" == "Disabled" ]] || return 1
        ;;
    esac
  fi
  if [[ "${SUDO_IMPLEMENTATION:-sudo-rs}" == "sudo-rs" ]]; then
    command -v sudo-rs >/dev/null 2>&1 || command -v sudo >/dev/null 2>&1 || return 1
  else
    command -v sudo >/dev/null 2>&1 || return 1
  fi
  if [[ "${COREUTILS_FLAVOR:-rust}" == "rust" ]]; then
    command -v ls >/dev/null 2>&1 || return 1
  fi
  if [[ "${ENCRYPTION_MODE:-tpm-auto}" != "none" ]]; then
    command -v cryptsetup >/dev/null 2>&1 || return 1
    if [[ "${ENCRYPTION_MODE:-tpm-auto}" == "tpm-auto" ]]; then
      command -v systemd-cryptenroll >/dev/null 2>&1 || command -v clevis >/dev/null 2>&1 || return 1
    fi
  fi
  curl -fsS --max-time 10 https://changelogs.ubuntu.com/meta-release-lts >/dev/null 2>&1 || curl -fsS --max-time 10 https://ubuntu.com >/dev/null 2>&1 || return 1
  local kver
  kver="$(ls -1 /lib/modules 2>/dev/null | sort -V | tail -n1 || true)"
  [[ -n "$kver" && -f "/boot/initrd.img-${kver}" ]] || return 1
  if command -v sbverify >/dev/null 2>&1 && [[ -d /boot/efi/EFI ]]; then
    local efi cert
    efi="$(find /boot/efi/EFI -type f -iname '*.efi' | head -n1 || true)"
    for cert in /etc/eddy/secureboot/db.pem /var/lib/sbctl/keys/db/db.pem; do
      if [[ -n "$efi" && -s "$cert" ]]; then
        sbverify --cert "$cert" "$efi" >/dev/null 2>&1 || return 1
        break
      fi
    done
  fi
  return 0
}

if [[ "$IF_AVAILABLE" -eq 1 ]]; then
  /usr/local/sbin/eddy-check-updates | tee /var/lib/eddy/state/last-check.txt
  if ! grep -qE 'apt-updates=([1-9][0-9]*|0*[1-9])|lts-base-upgrade=available' /var/lib/eddy/state/last-check.txt; then
    echo "No updates available."
    exit 0
  fi
fi

SNAP_BEFORE="pre-$(date -u +%Y%m%dT%H%M%SZ)"
/usr/local/sbin/eddy-snapshot create "$SNAP_BEFORE" || true

export DEBIAN_FRONTEND=noninteractive
apt-get update
if [[ "${ALLOW_LTS_UPGRADE:-1}" == "1" ]] && command -v do-release-upgrade >/dev/null 2>&1; then
  if do-release-upgrade -c >/dev/null 2>&1; then
    do-release-upgrade -f DistUpgradeViewNonInteractive || true
  fi
fi

add-apt-repository -y ppa:hepp3n/cosmic-epoch || true
add-apt-repository -y "${MESA_PPA:-ppa:kisak/kisak-mesa}" || true
apt-get update
if [[ "$(dpkg --print-architecture)" == "amd64" ]]; then
  dpkg --add-architecture i386 || true
fi
apt-get full-upgrade -y
apt-get autoremove --purge -y
apt-get clean

flatpak update -y --noninteractive || true

/usr/local/sbin/eddy-mainline-install "${KERNEL_FLAVOR:-mainline}" || true
/usr/local/sbin/eddy-secureboot-sign || true
/usr/local/sbin/eddy-sync-lts-version || true
/usr/local/sbin/eddy-snapshot create "post-$(date -u +%Y%m%dT%H%M%SZ)" || true

if verify_system_health; then
  /usr/local/sbin/eddy-prune-kernels 1 || true
  /usr/local/sbin/eddy-snapshot prune || true
  echo "Update completed successfully."
else
  echo "Health check failed; promoting rollback snapshot on next boot." >&2
  rollback_title="${DISTRO_NAME:-Eddy} ${DISTRO_VERSION:-26.04.1} (Rollback)"
  if command -v grub-reboot >/dev/null 2>&1; then
    grub-reboot "$rollback_title" 2>/dev/null || true
  elif command -v grub-editenv >/dev/null 2>&1; then
    grub-editenv - set "next_entry=${rollback_title}" 2>/dev/null || true
  fi
  if command -v bootctl >/dev/null 2>&1 && [[ -d /boot/efi/loader/entries ]]; then
    bootctl set-oneshot eddy-rollback.conf 2>/dev/null || true
  fi
  exit 1
fi
EOF
chmod +x /usr/local/sbin/eddy-safe-update

cat > /etc/systemd/system/eddy-safe-update.service <<'EOF'
[Unit]
Description=Eddy safe atomic update
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/eddy-safe-update --if-available
EOF

cat > /etc/systemd/system/eddy-safe-update.timer <<'EOF'
[Unit]
Description=Run Eddy safe update checks

[Timer]
OnBootSec=10min
OnUnitInactiveSec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF

cat > /etc/systemd/system/eddy-update-watch.service <<'EOF'
[Unit]
Description=Trigger Eddy safe update when package state changes

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/eddy-safe-update --if-available
EOF

cat > /etc/systemd/system/eddy-update-watch.path <<'EOF'
[Unit]
Description=Watch APT state for Eddy updates

[Path]
PathChanged=/var/lib/apt/periodic/update-success-stamp
PathChanged=/var/lib/dpkg/status
Unit=eddy-update-watch.service

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/eddy-rollback-promote.service <<'EOF'
[Unit]
Description=Promote Eddy rollback snapshot to active root
DefaultDependencies=no
After=local-fs.target
ConditionKernelCommandLine=rootflags=subvol=@rollback

[Service]
Type=oneshot
ExecStart=/bin/bash -euo pipefail -c 'src="$(findmnt -n -o SOURCE / | sed "s/\\[.*\\]//")"; mp="$(mktemp -d)"; mount -o subvolid=5 "$src" "$mp"; ts="$(date -u +%Y%m%dT%H%M%SZ)"; mv "$mp/@" "$mp/@broken-$ts"; mv "$mp/@rollback" "$mp/@"; btrfs subvolume snapshot "$mp/@" "$mp/@rollback"; umount "$mp"; rmdir "$mp"'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/eddy-btrfs-maint.service <<'EOF'
[Unit]
Description=Eddy Btrfs maintenance

[Service]
Type=oneshot
ExecStart=/bin/bash -euo pipefail -c 'btrfs scrub start -Bd /; btrfs balance start -dusage=10 -musage=5 /'
EOF

cat > /etc/systemd/system/eddy-btrfs-maint.timer <<'EOF'
[Unit]
Description=Monthly Eddy Btrfs maintenance

[Timer]
OnCalendar=monthly
Persistent=true

[Install]
WantedBy=timers.target
EOF

cat > /usr/local/sbin/eddy-live-finalize <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if ! id -u eddy >/dev/null 2>&1; then
  useradd -m -s /bin/bash eddy || true
fi
for grp in sudo adm video render input netdev plugdev; do
  if getent group "$grp" >/dev/null 2>&1; then
    usermod -aG "$grp" eddy 2>/dev/null || true
  fi
done
echo "eddy:eddy" | chpasswd || true
mkdir -p /etc/sudoers.d
echo "eddy ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/90-eddy-live
chmod 0440 /etc/sudoers.d/90-eddy-live
if command -v sudo-rs >/dev/null 2>&1 && [[ ! -x /usr/bin/sudo ]]; then
  ln -sf "$(command -v sudo-rs)" /usr/bin/sudo
fi
EOF
chmod +x /usr/local/sbin/eddy-live-finalize

cat > /usr/local/sbin/eddy-calamares-launcher <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
export DISPLAY="${DISPLAY:-:0}"
export WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-0}"
CHOICE="$(zenity --list --radiolist --title="Eddy Installer" --width=620 --height=360 \
  --column="Select" --column="Action" --column="Description" \
  TRUE "Install Eddy" "Launch Calamares installer for this machine" \
  FALSE "Select Fastest Mirror" "Benchmark Ubuntu mirrors and update apt sources before install" \
  FALSE "Architecture Info" "Show detected architecture and ARM/DTB notes" || true)"

case "$CHOICE" in
  "Select Fastest Mirror")
    pkexec /usr/local/sbin/eddy-mirror-select | zenity --text-info --title="Mirror Selection" --width=700 --height=400 || true
    exec "$0"
    ;;
  "Architecture Info")
    ARCH="$(uname -m)"
    MSG="Detected machine architecture: ${ARCH}\n\namd64: Intel/AMD systems with hybrid BIOS+UEFI support.\narm64: ARM systems use UEFI + Device Tree/firmware handling (dtbs) and ports.ubuntu.com mirrors."
    zenity --info --title="Eddy Architecture" --width=600 --text="$MSG" || true
    exec "$0"
    ;;
  "Install Eddy"|"")
    if [[ "${XDG_SESSION_TYPE:-}" == "wayland" ]]; then
      exec pkexec env DISPLAY="$DISPLAY" WAYLAND_DISPLAY="$WAYLAND_DISPLAY" XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" calamares
    else
      exec pkexec calamares
    fi
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x /usr/local/sbin/eddy-calamares-launcher

cat > /usr/share/applications/calamares-eddy.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Install Eddy
Comment=Install Eddy Linux to disk
Exec=/usr/local/sbin/eddy-calamares-launcher
Icon=system-software-install
Terminal=false
Categories=System;
EOF

cat > /etc/xdg/autostart/calamares-eddy.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Install Eddy
Exec=/usr/local/sbin/eddy-calamares-launcher
X-GNOME-Autostart-enabled=true
OnlyShowIn=COSMIC;
EOF

cat > /etc/systemd/system/eddy-live-setup.service <<'EOF'
[Unit]
Description=Eddy live session setup
ConditionKernelCommandLine=boot=live
After=systemd-user-sessions.service NetworkManager.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/eddy-live-finalize
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

cat > /usr/local/sbin/eddy-secureboot-enroll <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
CERT="${EDDY_SB_KEYDIR:-/etc/eddy/secureboot}/db.pem"
[[ -f /var/lib/sbctl/keys/db/db.pem ]] && CERT=/var/lib/sbctl/keys/db/db.pem

# Firmware in Setup Mode can take the key hierarchy directly with sbctl.
if command -v sbctl >/dev/null 2>&1 && sbctl status 2>/dev/null | grep -qi 'Setup Mode:.*Enabled'; then
  sbctl enroll-keys -m || sbctl enroll-keys --yes-this-might-brick-my-machine -m || true
  /usr/local/sbin/eddy-secureboot-sign || true
  exit 0
fi

# Otherwise enroll through shim's MOK list, which works with stock Ubuntu
# Secure Boot firmware. This needs a one-time password chosen by the user.
if command -v mokutil >/dev/null 2>&1; then
  if mokutil --list-enrolled 2>/dev/null | grep -qi 'Eddy Secure Boot'; then
    exit 0
  fi
  if [[ -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" ]] && command -v cosmic-term >/dev/null 2>&1; then
    exec cosmic-term -e /bin/bash -lc "mokutil --import '$CERT'; echo; read -rp 'Press Enter to close...' _"
  fi
  exec mokutil --import "$CERT"
fi
EOF
chmod +x /usr/local/sbin/eddy-secureboot-enroll

cat > /etc/xdg/autostart/eddy-secureboot-enroll.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Eddy Secure Boot Enrollment
Comment=Enroll the Eddy signing certificate for Secure Boot
Exec=/bin/bash -lc 'pkexec env DISPLAY="${DISPLAY:-:0}" WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" /usr/local/sbin/eddy-secureboot-enroll'
X-GNOME-Autostart-enabled=true
OnlyShowIn=COSMIC;
EOF

mkdir -p /etc/calamares/modules /usr/lib/calamares/modules/eddy_rootmount

CALAMARES_LUKS_GEN="luks1"
CALAMARES_LUKS_PRECHECK="false"
CALAMARES_LUKS_EARLY=""
CALAMARES_LUKS_LATE=""
CALAMARES_CRYPTTAB_OPTS=""
if [[ "$ENCRYPTION_MODE" != "none" ]]; then
  CALAMARES_LUKS_GEN="luks2"
  CALAMARES_LUKS_PRECHECK="true"
  CALAMARES_LUKS_EARLY="      - luksbootkeyfile
      - initramfscfg"
  CALAMARES_LUKS_LATE="      - initramfs"
  CALAMARES_CRYPTTAB_OPTS="crypttabOptions: luks,keyscript=/bin/cat"
fi

cat > /etc/calamares/settings.conf <<EOF
---
modules-search: [ local, /usr/lib/calamares/modules ]
sequence:
  - show:
      - welcome
      - locale
      - keyboard
      - partition
      - users
      - summary
  - exec:
      - partition
      - mount
      - unpackfs
${CALAMARES_LUKS_EARLY}
      - eddy_rootmount
      - machineid
      - fstab
      - locale
      - keyboard
      - localecfg
      - users
      - networkcfg
      - hwclock
      - services-systemd
${CALAMARES_LUKS_LATE}
      - bootloader
      - shellprocess@btrfs_umount
      - umount
  - show:
      - finished
branding: eddy
prompt-install: true
dont-chroot: false
EOF

cat > /etc/calamares/modules/welcome.conf <<EOF
---
showSupportUrl: false
showKnownIssuesUrl: false
showReleaseNotesUrl: false
requirements:
  requiredStorage: 16.0
  requiredRam: 4.0
  internetCheckUrl: https://ubuntu.com
  check:
    - storage
    - ram
    - power
    - internet
    - root
  required:
    - storage
    - ram
    - root
EOF

cat > /etc/calamares/modules/locale.conf <<'EOF'
---
region: "America"
zone: "New_York"
geoipUrl: "https://ipapi.co/json"
EOF

cat > /etc/calamares/modules/keyboard.conf <<'EOF'
---
defaultLayout: us
EOF

cat > /etc/calamares/modules/users.conf <<EOF
---
defaultGroups:
  - name: users
    must_exist: true
  - name: sudo
    must_exist: false
  - name: adm
  - name: lpadmin
  - name: plugdev
  - name: netdev
autologinGroup: autologin
doAutologin: false
setRootPassword: false
sudoersGroup: sudo
passwordRequirements:
  minLength: 8
EOF

cat > /etc/calamares/modules/partition.conf <<EOF
---
efiSystemPartition: "/boot/efi"
userSwapChoices:
  - none
  - small
  - suspend
  - file
defaultFileSystemType: "btrfs"
alwaysShowPartitionLabels: true
initialPartitioningChoice: erase
defaultPartitionTableType: gpt
luksGeneration: "${CALAMARES_LUKS_GEN}"
enableLuksAutomatedPartitioning: ${CALAMARES_LUKS_PRECHECK}
preCheckEncryption: ${CALAMARES_LUKS_PRECHECK}
EOF

cat > /etc/calamares/modules/mount.conf <<'EOF'
---
extraMounts:
  - device: proc
    fs: proc
    mountPoint: /proc
  - device: sys
    fs: sysfs
    mountPoint: /sys
  - device: /dev
    mountPoint: /dev
    options: [ bind ]
  - device: /dev/pts
    mountPoint: /dev/pts
    options: [ bind ]
  - device: /run
    mountPoint: /run
    options: [ bind ]
btrfsSubvolumes:
  - mountPoint: /
    subvolume: "@"
  - mountPoint: /home
    subvolume: "@home"
  - mountPoint: /var/lib/flatpak
    subvolume: "@flatpak"
  - mountPoint: /.snapshots
    subvolume: "@snapshots"
EOF

cat > /etc/calamares/modules/unpackfs.conf <<'EOF'
---
unpack:
  - source: "/run/live/medium/live/filesystem.squashfs"
    sourcefs: "squashfs"
    destination: ""
EOF

cat > /etc/calamares/modules/fstab.conf <<EOF
---
${CALAMARES_CRYPTTAB_OPTS}
mountOptions:
  default: defaults,noatime,compress=zstd:1,ssd,space_cache=v2
  btrfs: defaults,noatime,compress=zstd:1,ssd,space_cache=v2
EOF

cat > /etc/calamares/modules/services-systemd.conf <<'EOF'
---
services:
  - name: NetworkManager
    mandatory: true
  - name: cosmic-greeter
    mandatory: true
  - name: cups
    mandatory: false
  - name: avahi-daemon
    mandatory: false
  - name: power-profiles-daemon
    mandatory: false
  - name: eddy-safe-update.timer
    mandatory: false
  - name: eddy-update-watch.path
    mandatory: false
  - name: eddy-btrfs-maint.timer
    mandatory: false
  - name: eddy-kernel-sign.path
    mandatory: false
  - name: eddy-rollback-promote.service
    mandatory: false
EOF

CALAMARES_EFI_BOOTLOADER="systemd-boot"
if [[ "$BOOT_MODE" == "legacy-grub" ]]; then
  CALAMARES_EFI_BOOTLOADER="grub"
fi
cat > /etc/calamares/modules/bootloader.conf <<EOF
---
efiBootLoader: "${CALAMARES_EFI_BOOTLOADER}"
kernelSearchPath: "/boot"
kernelName: "vmlinuz"
initrdName: "initrd.img"
loaderEntries:
  - "timeout 0"
  - "console-mode auto"
grubInstall: "grub-install"
grubMkconfig: "grub-mkconfig"
grubCfg: "/boot/grub/grub.cfg"
grubProbe: "grub-probe"
installEFIFallback: true
EOF

cat > /etc/calamares/modules/shellprocess@btrfs_umount.conf <<'EOF'
---
dontChroot: false
timeout: 120
script:
  - command: "/bin/bash -lc 'mkdir -p /var/lib/eddy && echo install-complete > /var/lib/eddy/state/install-stage'"
EOF

cat > /usr/lib/calamares/modules/eddy_rootmount/module.desc <<'EOF'
# SPDX-FileCopyrightText: 2026 Eddy Linux
# SPDX-License-Identifier: GPL-3.0-or-later
---
type:       "job"
name:       "eddy_rootmount"
interface:  "python"
script:     "main.py"
EOF

cat > /usr/lib/calamares/modules/eddy_rootmount/main.py <<'EOF'
#!/usr/bin/env python3
import os
import subprocess
import libcalamares

def _run(cmd):
    subprocess.check_call(cmd)

def run():
    root_mount = libcalamares.globalstorage.value("rootMountPoint")
    if not root_mount:
        return ("No rootMountPoint in global storage", "eddy_rootmount requires a mounted target root")

    if not os.path.ismount(root_mount):
        return (f"Target root is not mounted: {root_mount}", "Mount the target root before running eddy_rootmount")

    subprocess.call(["btrfs", "subvolume", "create", os.path.join(root_mount, "@rollback")])
    subprocess.call(["btrfs", "subvolume", "create", os.path.join(root_mount, "@snapshots")])
    subprocess.call(["mkdir", "-p", os.path.join(root_mount, "var", "lib", "eddy")])
    subprocess.call(["mkdir", "-p", os.path.join(root_mount, "boot", "efi")])

    libcalamares.utils.debug("eddy_rootmount: ensured @rollback and @snapshots exist")
    return None
EOF
cp -f /usr/lib/calamares/modules/eddy_rootmount/module.desc /etc/calamares/modules/eddy_rootmount.module.desc 2>/dev/null || true
mkdir -p /etc/calamares/modules/eddy_rootmount
cp -f /usr/lib/calamares/modules/eddy_rootmount/main.py /etc/calamares/modules/eddy_rootmount/main.py

cat > /etc/calamares/branding/eddy/branding.desc <<EOF
---
componentName: eddy
strings:
  productName: "${DISTRO_NAME}"
  shortProductName: "${DISTRO_NAME}"
  version: "${DISTRO_VERSION}"
  shortVersion: "${DISTRO_VERSION}"
  versionedName: "${DISTRO_NAME} ${DISTRO_VERSION}"
  shortVersionedName: "${DISTRO_NAME} ${DISTRO_VERSION}"
  bootloaderEntryName: "${DISTRO_NAME}"
  productUrl: "https://ubuntu.com/"
  supportUrl: "https://ubuntu.com/support"
  knownIssuesUrl: "https://ubuntu.com/"
  releaseNotesUrl: "https://ubuntu.com/"
welcomeStyleCalamares: false
EOF

mkdir -p /usr/share/pixmaps
cat > /usr/share/pixmaps/eddy-logo.txt <<EOF
${DISTRO_NAME} Linux
EOF

cat > /usr/local/sbin/eddy-firstboot <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -f /etc/default/eddy ]]; then . /etc/default/eddy; fi
MARKER="/var/lib/eddy/state/firstboot.done"
mkdir -p /var/lib/eddy/state
[[ -f "$MARKER" ]] && exit 0
/usr/local/sbin/eddy-selinux-profile "${SELINUX_MODE:-medium}" || true
/usr/local/sbin/eddy-secureboot-sign || true
/usr/local/sbin/eddy-sync-lts-version || true
# Generate systemd-boot entries on the installed system, where the real root
# device and crypttab are known (building them in the chroot would bake in the
# build host's root and wrong LUKS parameters).
if command -v bootctl >/dev/null 2>&1 && [[ -d /boot/efi/loader ]]; then
  /usr/local/sbin/eddy-sync-boot-entries || true
fi
if [[ "${ENCRYPTION_MODE:-none}" == "tpm-auto" && -f /etc/crypttab && -f /crypto_keyfile.bin ]]; then
  if command -v systemd-cryptenroll >/dev/null 2>&1 && [[ -e /dev/tpmrm0 || -e /dev/tpm0 ]]; then
    LUKS_UUID="$(awk '$2 ~ /^UUID=/ { sub(/^UUID=/, "", $2); print $2; exit }' /etc/crypttab)"
    if [[ -n "$LUKS_UUID" && -e "/dev/disk/by-uuid/${LUKS_UUID}" ]]; then
      systemd-cryptenroll --unlock-key-file=/crypto_keyfile.bin --tpm2-device=auto --tpm2-pcrs=7 "/dev/disk/by-uuid/${LUKS_UUID}" || true
    fi
  fi
fi
if command -v flatpak >/dev/null 2>&1; then
  flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo || true
  flatpak remote-add --if-not-exists cosmic https://apt.pop-os.org/cosmic/cosmic.flatpakrepo || true
fi
touch "$MARKER"
EOF
chmod +x /usr/local/sbin/eddy-firstboot

cat > /etc/systemd/system/eddy-firstboot.service <<'EOF'
[Unit]
Description=Eddy first boot setup
After=network-online.target
Wants=network-online.target
ConditionPathExists=!/var/lib/eddy/state/firstboot.done

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/eddy-firstboot

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/os-release <<EOF
NAME="${DISTRO_NAME}"
ID=${DISTRO_SLUG}
ID_LIKE="ubuntu debian"
PRETTY_NAME="${DISTRO_NAME} ${DISTRO_VERSION}"
VERSION="${DISTRO_VERSION} (${UBUNTU_SUITE^})"
VERSION_ID="${DISTRO_VERSION}"
VERSION_CODENAME=${UBUNTU_SUITE}
UBUNTU_CODENAME=${UBUNTU_SUITE}
LOGO=eddy
HOME_URL="https://ubuntu.com/"
SUPPORT_URL="https://ubuntu.com/support"
BUG_REPORT_URL="https://ubuntu.com/support"
EOF

mkdir -p /etc/default
cat > /etc/default/eddy <<EOF
DISTRO_NAME="${DISTRO_NAME}"
DISTRO_SLUG="${DISTRO_SLUG}"
DISTRO_VERSION="${DISTRO_VERSION}"
UBUNTU_SUITE="${UBUNTU_SUITE}"
TARGET_ARCH="${TARGET_ARCH}"
COREUTILS_FLAVOR="${COREUTILS_FLAVOR}"
KERNEL_FLAVOR="${KERNEL_FLAVOR}"
BOOT_MODE="${BOOT_MODE}"
NVIDIA_MODE="${NVIDIA_MODE}"
SELINUX_MODE="${SELINUX_MODE}"
SUDO_IMPLEMENTATION="${SUDO_IMPLEMENTATION}"
ENCRYPTION_MODE="${ENCRYPTION_MODE}"
LUKS_MEMORY_PROFILE="${LUKS_MEMORY_PROFILE}"
ENABLE_PERSISTENCE="${ENABLE_PERSISTENCE}"
ALLOW_LTS_UPGRADE="${ALLOW_LTS_UPGRADE}"
EDDY_SNAPSHOT_KEEP="${EDDY_SNAPSHOT_KEEP}"
MESA_PPA="${MESA_PPA}"
EOF

mkdir -p /etc/eddy
cat > /etc/eddy/persistence.conf <<EOF
ENABLE_PERSISTENCE=${ENABLE_PERSISTENCE}
PERSISTENCE_LABEL=casper-rw
PERSISTENCE_HINT=Boot with the persistent flag and a labeled persistence partition/file to keep Wi-Fi settings and user files on live USB.
EOF

cat > /etc/eddy/README.txt <<'EOF'
Eddy Linux build artifacts:
- /usr/local/sbin/eddy-mirror-select: benchmark and select fastest Ubuntu mirror.
- /usr/local/sbin/eddy-luks-tpm-setup: configure LUKS2 + TPM2 auto-unlock with 8GB-friendly KDF profiles.
- /usr/local/sbin/eddy-mainline-install: install mainline/liquorix/zen kernels and refresh boot/signing.
- /usr/local/sbin/eddy-safe-update: atomic update with snapshot, health checks, rollback, and kernel pruning.
- /usr/local/sbin/eddy-snapshot: manage Btrfs snapshots and rollback refresh.
EOF

if command -v flatpak >/dev/null 2>&1; then
  flatpak remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo || true
  flatpak remote-add --if-not-exists cosmic https://apt.pop-os.org/cosmic/cosmic.flatpakrepo || true
fi

systemctl enable NetworkManager.service || true
systemctl enable cosmic-greeter.service || true
systemctl enable cups.service || true
systemctl enable avahi-daemon.service || true
systemctl enable power-profiles-daemon.service || true
systemctl enable eddy-safe-update.timer || true
systemctl enable eddy-update-watch.path || true
systemctl enable eddy-btrfs-maint.timer || true
systemctl enable eddy-kernel-sign.path || true
systemctl enable eddy-rollback-promote.service || true
systemctl enable eddy-live-setup.service || true
systemctl enable eddy-firstboot.service || true
if [[ "$TARGET_ARCH" == "amd64" ]]; then
  systemctl enable thermald.service || true
fi

/usr/local/sbin/eddy-mainline-install "$KERNEL_FLAVOR"

KVER="$(ls -1 /lib/modules 2>/dev/null | sort -V | tail -n1 || true)"
if [[ -n "$KVER" ]]; then
  update-initramfs -c -k "$KVER" || update-initramfs -u -k "$KVER" || true
fi

mkdir -p /boot/efi/EFI/eddy
if [[ -n "$KVER" && -f "/boot/vmlinuz-$KVER" ]]; then
  cp -f "/boot/vmlinuz-$KVER" /boot/efi/EFI/eddy/vmlinuz.efi
fi
if [[ -n "$KVER" && -f "/boot/initrd.img-$KVER" ]]; then
  cp -f "/boot/initrd.img-$KVER" /boot/efi/EFI/eddy/initrd.img
fi

if [[ "$TARGET_ARCH" == "arm64" ]]; then
  mkdir -p /boot/efi/EFI/eddy/dtbs
  find /usr/lib/linux-image-* -type f -name '*.dtb' -exec cp -f {} /boot/efi/EFI/eddy/dtbs/ \; 2>/dev/null || true
  find /lib/firmware -type f -name '*.dtb' -exec cp -f {} /boot/efi/EFI/eddy/dtbs/ \; 2>/dev/null || true
fi

if command -v bootctl >/dev/null 2>&1; then
  mkdir -p /boot/efi/loader/entries
  cat > /boot/efi/loader/loader.conf <<'EOF'
default eddy-current.conf
timeout 0
console-mode auto
editor no
EOF
fi

# The signing helper creates the db key/cert on first use. Do this here so
# the ISO ships signed kernels and the matching certificate for enrollment.
/usr/local/sbin/eddy-secureboot-sign || true

# The host resolv.conf was bind-copied for chroot DNS; it must not become the
# installed system's DNS configuration (systemd-resolved manages it at runtime).
rm -f /etc/resolv.conf
ln -sfn ../run/systemd/resolve/stub-resolv.conf /etc/resolv.conf

apt-get clean
rm -rf /tmp/* /var/tmp/* /var/lib/apt/lists/*
mkdir -p /var/lib/apt/lists/partial
CHROOT

  chmod +x "${ROOTFS}/tmp/eddy-configure.sh"
  run_chroot /tmp/eddy-configure.sh
  rm -f "${ROOTFS}/tmp/eddy-configure.sh"
}

prepare_iso_tree() {
  log "Preparing ISO filesystem tree"
  local kver vmlinuz initrd
  kver="$(ls -1 "${ROOTFS}/lib/modules" 2>/dev/null | sort -V | tail -n1 || true)"
  [[ -n "$kver" ]] || die "No kernel modules found in chroot; kernel installation failed."

  vmlinuz="${ROOTFS}/boot/vmlinuz-${kver}"
  initrd="${ROOTFS}/boot/initrd.img-${kver}"
  [[ -f "$vmlinuz" ]] || die "Missing kernel image: $vmlinuz"
  [[ -f "$initrd" ]] || die "Missing initrd image: $initrd"

  cp -f "$vmlinuz" "${ISODIR}/live/vmlinuz"
  cp -f "$initrd" "${ISODIR}/live/initrd.img"

  mkdir -p "${ISODIR}/casper" "${ISODIR}/.disk"
  ln -sf ../live/filesystem.squashfs "${ISODIR}/casper/filesystem.squashfs" 2>/dev/null || true

  cat > "${ISODIR}/.disk/info" <<EOF
${DISTRO_NAME} ${DISTRO_VERSION} "${UBUNTU_SUITE}" - ${TARGET_ARCH}
EOF
  echo "${DISTRO_NAME} ${DISTRO_VERSION}" > "${ISODIR}/.disk/cd_type"

  cat > "${ISODIR}/boot/grub/grub.cfg" <<EOF
set default=0
set timeout=5

menuentry "${DISTRO_NAME} ${DISTRO_VERSION} Live" {
    linux /live/vmlinuz boot=live components hostname=eddy-live username=eddy noeject quiet splash zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=1 ---
    initrd /live/initrd.img
}

menuentry "${DISTRO_NAME} ${DISTRO_VERSION} Live (nomodeset)" {
    linux /live/vmlinuz boot=live components hostname=eddy-live username=eddy noeject quiet splash nomodeset zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=1 ---
    initrd /live/initrd.img
}

EOF

  if [[ "$ENABLE_PERSISTENCE" == "1" ]]; then
    cat >> "${ISODIR}/boot/grub/grub.cfg" <<EOF
menuentry "${DISTRO_NAME} ${DISTRO_VERSION} Live (persistence)" {
    linux /live/vmlinuz boot=live components hostname=eddy-live username=eddy noeject quiet splash persistence persistence-label=casper-rw zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20 zswap.shrinker_enabled=1 ---
    initrd /live/initrd.img
}
EOF
    cat > "${ISODIR}/persistence.conf" <<'EOF'
/ union
EOF
  fi
}

build_squashfs() {
  log "Packing squashfs filesystem"
  umount_chroot_binds
  rm -f "${ISODIR}/live/filesystem.squashfs"
  mksquashfs "${ROOTFS}" "${ISODIR}/live/filesystem.squashfs" \
    -comp zstd -Xcompression-level 15 \
    -wildcards \
    -xattrs
  printf '%s\n' "$(du -sx --block-size=1 "${ROOTFS}" | cut -f1)" > "${ISODIR}/live/filesystem.size"
}

build_iso() {
  log "Building ISO with grub-mkrescue"
  mkdir -p "$(dirname "$OUT_ISO")"
  grub-mkrescue -o "$OUT_ISO" "$ISODIR" -- -volid "EDDY_LIVE"
  log "Generating SHA256 checksum"
  (cd "$(dirname "$OUT_ISO")" && sha256sum "$(basename "$OUT_ISO")" > "$(basename "$OUT_ISO").sha256")
}

main() {
  if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    usage
    exit 0
  fi

  [[ "${EUID}" -eq 0 ]] || die "This script must be run as root."

  if [[ "$NON_INTERACTIVE" == "0" && -t 0 ]]; then
    run_wizard
  fi

  normalize_config
  check_host_requirements
  check_grub_modules
  check_cross_arch
  print_summary

  if [[ "$NON_INTERACTIVE" == "0" && -t 0 ]]; then
    local confirm
    printf '\n%sReady to build. Review the settings above.%s\n' "$C_GREEN" "$C_RESET"
    read -r -p "Proceed with build? [Y/n]: " confirm || confirm="Y"
    confirm="${confirm:-Y}"
    case "$confirm" in
      Y|y|yes|YES) ;;
      *) die "Build cancelled by user." ;;
    esac
  fi

  build_step "Preparing workspace"
  prepare_workdir
  build_step "Bootstrapping Ubuntu base system"
  bootstrap_rootfs
  write_sources_list
  mount_chroot_binds
  build_step "Configuring system inside chroot (apt progress shown below)"
  configure_chroot
  build_step "Preparing ISO boot tree"
  umount_chroot_binds
  prepare_iso_tree
  build_step "Packing squashfs filesystem"
  build_squashfs
  build_step "Building ISO image"
  build_iso

  log "Build complete."
  log "ISO: ${OUT_ISO}"
  log "SHA256: ${OUT_ISO}.sha256"
}

main "$@"