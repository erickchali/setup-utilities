#!/usr/bin/env bash
#
# install-hyprland.sh  (v2)
# Hyprland setup for EndeavourOS on a single-GPU Nvidia box
# (target: Ryzen 9 5950X + RTX 4090, open kernel modules).
#
# v2 changes:
#   - Uses nvidia-open (prebuilt open modules), not nvidia-open-dkms, to match
#     a stock EndeavourOS install. Adds nvidia-open-lts if the LTS kernel exists.
#   - Detects the initramfs generator: dracut (EndeavourOS default) OR mkinitcpio,
#     and configures early KMS the correct way for whichever is present.
#
# Safe to re-run: pacman --needed skips installed packages; config steps are
# idempotent. Run as your normal user (it calls sudo itself).

set -euo pipefail

INSTALL_SDDM=1
ENABLE_MULTILIB=1
ENABLE_SUSPEND_FIX=1

info()  { printf '\033[1;34m::\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die()   { printf '\033[1;31mxx\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -ne 0 ]] || die "Don't run this as root. Run as your normal user; it calls sudo where needed."
command -v pacman >/dev/null 2>&1 || die "pacman not found — this script is for Arch/EndeavourOS."

info "Refreshing + full system upgrade..."
sudo pacman -Syu --noconfirm

if [[ $ENABLE_MULTILIB -eq 1 ]]; then
  if pacman -Sl multilib >/dev/null 2>&1; then
    info "multilib already enabled."
  else
    info "Enabling [multilib] repo..."
    sudo cp /etc/pacman.conf "/etc/pacman.conf.bak.$(date +%s)"
    sudo sed -i '/^#\[multilib\]/,/^#Include/ s/^#//' /etc/pacman.conf
    sudo pacman -Sy
  fi
fi

# ---- packages ---------------------------------------------------------------
# Open modules (prebuilt, not DKMS). Add the LTS variant only if linux-lts is present.
NVIDIA_PKGS=( nvidia-open nvidia-utils egl-wayland )
if pacman -Q linux-lts >/dev/null 2>&1; then
  NVIDIA_PKGS+=( nvidia-open-lts )
  info "linux-lts detected — including nvidia-open-lts."
fi
[[ $ENABLE_MULTILIB -eq 1 ]] && NVIDIA_PKGS+=( lib32-nvidia-utils )

HYPR_PKGS=(
  hyprland uwsm
  xdg-desktop-portal-hyprland
  qt5-wayland qt6-wayland
  kitty wofi waybar dunst hyprpaper hyprlock hypridle
  polkit-kde-agent
  grim slurp wl-clipboard
  brightnessctl pavucontrol network-manager-applet
  thunar gvfs
  ttf-jetbrains-mono-nerd noto-fonts noto-fonts-emoji
)

info "Installing Nvidia driver + Hyprland stack..."
sudo pacman -S --needed --noconfirm "${NVIDIA_PKGS[@]}" "${HYPR_PKGS[@]}"

# ---- DRM modeset + suspend fix ----------------------------------------------
NV_CONF=/etc/modprobe.d/nvidia.conf
info "Configuring $NV_CONF (DRM modeset)..."
[[ -f $NV_CONF ]] && sudo cp "$NV_CONF" "$NV_CONF.bak.$(date +%s)"
{
  echo "options nvidia_drm modeset=1"
  [[ $ENABLE_SUSPEND_FIX -eq 1 ]] && echo "options nvidia NVreg_PreserveVideoMemoryAllocations=1"
} | sudo tee "$NV_CONF" >/dev/null

if [[ $ENABLE_SUSPEND_FIX -eq 1 ]]; then
  info "Enabling Nvidia suspend/resume services..."
  sudo systemctl enable nvidia-suspend.service nvidia-resume.service nvidia-hibernate.service 2>/dev/null || \
    warn "Could not enable one of the nvidia sleep services — non-fatal."
fi

# ---- early KMS: depends on the initramfs generator --------------------------
NV_MODULES="nvidia nvidia_modeset nvidia_uvm nvidia_drm"
if [[ -f /etc/mkinitcpio.conf ]]; then
  info "mkinitcpio detected — adding nvidia modules for early KMS..."
  if ! grep -qE '^MODULES=.*nvidia_drm' /etc/mkinitcpio.conf; then
    sudo cp /etc/mkinitcpio.conf "/etc/mkinitcpio.conf.bak.$(date +%s)"
    sudo sed -i -E "s/^(MODULES=\()(.*)(\))/\1\2 ${NV_MODULES}\3/" /etc/mkinitcpio.conf
  fi
  sudo mkinitcpio -P
elif command -v dracut >/dev/null 2>&1; then
  info "dracut detected (EndeavourOS default) — configuring early KMS..."
  echo "force_drivers+=\" ${NV_MODULES} \"" | sudo tee /etc/dracut.conf.d/nvidia.conf >/dev/null
  if command -v dracut-rebuild >/dev/null 2>&1; then
    sudo dracut-rebuild
  else
    sudo dracut --force --regenerate-all
  fi
else
  warn "Neither mkinitcpio nor dracut found — skipping early KMS. modeset=1 is still set."
fi

# ---- uwsm env: Nvidia + Wayland vars ----------------------------------------
UWSM_ENV="$HOME/.config/uwsm/env"
info "Writing Nvidia/Wayland env vars to $UWSM_ENV ..."
mkdir -p "$(dirname "$UWSM_ENV")"
cat > "$UWSM_ENV" <<'ENVEOF'
# --- Nvidia / Wayland environment (uwsm) ---
export LIBVA_DRIVER_NAME=nvidia
export __GLX_VENDOR_LIBRARY_NAME=nvidia
export NVD_BACKEND=direct
export ELECTRON_OZONE_PLATFORM_HINT=auto
#export WLR_NO_HARDWARE_CURSORS=1   # uncomment if the cursor is invisible
ENVEOF

# ---- login manager ----------------------------------------------------------
if [[ $INSTALL_SDDM -eq 1 ]]; then
  info "Installing + enabling SDDM..."
  sudo pacman -S --needed --noconfirm sddm
  sudo systemctl enable sddm.service
fi

cat <<'DONEEOF'

:: Done.
Next steps:
  1. Reboot.
  2. Verify modeset:  cat /sys/module/nvidia_drm/parameters/modeset   (want: Y)
  3. At SDDM, pick the "Hyprland (uwsm-managed)" session and log in.

Backups of edited system files sit next to the originals as *.bak.<timestamp>.
DONEEOF
