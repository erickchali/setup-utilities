#!/usr/bin/env bash
#
# install-hyprland.sh
# Hyprland setup for EndeavourOS on a single-GPU Nvidia box
# (tested target: Ryzen 9 5950X — no iGPU — + RTX 4090, open kernel modules).
#
# What it does:
#   1. Sanity checks (Arch-based, not run as root, network)
#   2. Optionally enables the multilib repo (for 32-bit / Steam)
#   3. Installs the Nvidia driver (open DKMS modules) + the Hyprland stack
#   4. Enables DRM modeset + early KMS (mkinitcpio) and rebuilds the initramfs
#   5. Drops Nvidia env vars in the uwsm env file (correct place since Hypr 0.55)
#   6. Optionally installs + enables SDDM as the login manager
#
# Re-runnable: uses `pacman --needed` and skips steps already done.
# Read it before running. It touches /etc/modprobe.d and /etc/mkinitcpio.conf
# (both are backed up first).
 
set -euo pipefail
 
# ---- knobs you can flip -----------------------------------------------------
INSTALL_SDDM=1      # 1 = install + enable SDDM login manager, 0 = launch from TTY
ENABLE_MULTILIB=1   # 1 = enable [multilib] for lib32-nvidia-utils (gaming), 0 = skip
ENABLE_SUSPEND_FIX=1 # 1 = preserve VRAM across sleep + enable nvidia suspend services
# -----------------------------------------------------------------------------
 
info()  { printf '\033[1;34m::\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die()   { printf '\033[1;31mxx\033[0m %s\n' "$*" >&2; exit 1; }
 
# ---- sanity checks ----------------------------------------------------------
[[ $EUID -ne 0 ]] || die "Don't run this as root. Run as your normal user; it calls sudo where needed."
command -v pacman >/dev/null 2>&1 || die "pacman not found — this script is for Arch/EndeavourOS."
ping -c1 -W3 archlinux.org >/dev/null 2>&1 || warn "No network reply from archlinux.org — continuing, but pacman may fail."
 
info "Refreshing keyring + system (full upgrade first is the Arch way)..."
sudo pacman -Syu --noconfirm
 
# ---- multilib (optional) ----------------------------------------------------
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
NVIDIA_PKGS=(
  nvidia-open-dkms      # open kernel modules (recommended for Turing+ incl. Ada/4090)
  nvidia-utils
  egl-wayland
  linux-headers         # DKMS needs headers for every installed kernel
)
[[ $ENABLE_MULTILIB -eq 1 ]] && NVIDIA_PKGS+=(lib32-nvidia-utils)
 
HYPR_PKGS=(
  hyprland uwsm                      # compositor + session manager
  xdg-desktop-portal-hyprland        # screenshare / file pickers
  qt5-wayland qt6-wayland
  kitty                              # terminal
  wofi                               # launcher
  waybar                             # status bar
  dunst                              # notifications
  hyprpaper                          # wallpaper
  hyprlock hypridle                  # lock + idle
  polkit-kde-agent                   # auth prompts
  grim slurp wl-clipboard            # screenshots + clipboard
  brightnessctl pavucontrol          # brightness + audio
  network-manager-applet
  thunar gvfs                        # file manager
  ttf-jetbrains-mono-nerd noto-fonts noto-fonts-emoji
)
 
info "Installing Nvidia driver + Hyprland stack (this is the long part)..."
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
  info "Enabling Nvidia suspend/resume services (prevents post-sleep corruption)..."
  sudo systemctl enable nvidia-suspend.service nvidia-resume.service nvidia-hibernate.service 2>/dev/null || \
    warn "Could not enable one of the nvidia sleep services — non-fatal."
fi
 
# ---- early KMS: add nvidia modules to mkinitcpio ----------------------------
MKINIT=/etc/mkinitcpio.conf
if grep -qE '^MODULES=.*nvidia_drm' "$MKINIT"; then
  info "Nvidia modules already present in $MKINIT."
else
  info "Adding nvidia modules to $MKINIT for early KMS..."
  sudo cp "$MKINIT" "$MKINIT.bak.$(date +%s)"
  sudo sed -i -E 's/^(MODULES=\()(.*)(\))/\1\2 nvidia nvidia_modeset nvidia_uvm nvidia_drm\3/' "$MKINIT"
  if ! grep -qE '^MODULES=.*nvidia_drm' "$MKINIT"; then
    warn "Couldn't auto-edit the MODULES=() line. Add this manually to $MKINIT:"
    warn '  MODULES=(... nvidia nvidia_modeset nvidia_uvm nvidia_drm ...)'
  fi
fi
 
info "Rebuilding initramfs (mkinitcpio -P)..."
sudo mkinitcpio -P
 
# ---- uwsm env: Nvidia + Wayland vars ----------------------------------------
# Since Hyprland 0.55, env vars for uwsm sessions belong here, not hyprland.conf.
UWSM_ENV="$HOME/.config/uwsm/env"
info "Writing Nvidia/Wayland env vars to $UWSM_ENV ..."
mkdir -p "$(dirname "$UWSM_ENV")"
cat > "$UWSM_ENV" <<'EOF'
# --- Nvidia / Wayland environment (uwsm) ---
export LIBVA_DRIVER_NAME=nvidia
export __GLX_VENDOR_LIBRARY_NAME=nvidia
export NVD_BACKEND=direct
# Let Electron apps (VSCode, Discord, etc.) run natively on Wayland:
export ELECTRON_OZONE_PLATFORM_HINT=auto
# If your mouse cursor is invisible after first launch, uncomment:
# (newer drivers usually don't need this)
#export WLR_NO_HARDWARE_CURSORS=1
EOF
 
# ---- login manager (optional) -----------------------------------------------
if [[ $INSTALL_SDDM -eq 1 ]]; then
  info "Installing + enabling SDDM..."
  sudo pacman -S --needed --noconfirm sddm
  sudo systemctl enable sddm.service
fi
 
# ---- done -------------------------------------------------------------------
cat <<EOF
 
$(info "Done.")
Next steps:
  1. Reboot.
  2. After reboot, verify DRM modeset is on:
         cat /sys/module/nvidia_drm/parameters/modeset      # should print: Y
EOF
 
if [[ $INSTALL_SDDM -eq 1 ]]; then
  echo "  3. At the SDDM login screen pick the 'Hyprland (uwsm-managed)' session and log in."
else
  echo "  3. From a TTY, start the session with:  uwsm start hyprland"
fi
 
cat <<'EOF'
 
Notes:
  * Hyprland writes a default config to ~/.config/hypr/ on first launch — edit from there.
  * Keymap help: Super+Q (terminal), Super+R (launcher) are common defaults; check the
    generated config, bindings vary by version.
  * Backups of any system file this script edited sit next to the original as *.bak.<timestamp>.
EOF
