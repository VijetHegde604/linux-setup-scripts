#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LOGFILE="$HOME/setup.log"
exec > >(tee -a "$LOGFILE") 2>&1

log() {
    printf '[INFO] %s\n' "$*"
}

warn() {
    printf '[WARN] %s\n' "$*"
}

fail() {
    printf '[ERROR] %s\n' "$*" >&2
    exit 1
}

confirm() {
    local answer
    read -r -p "$1 [y/N] " answer
    [[ "$answer" =~ ^[Yy]$ ]]
}

require_arch() {
    if [[ ! -r /etc/os-release ]]; then
        fail "Cannot identify the operating system (/etc/os-release is missing)."
    fi

    # shellcheck disable=SC1091
    source /etc/os-release
    if [[ "${ID:-}" != arch && "${ID:-}" != cachyos && \
        " ${ID_LIKE:-} " != *" arch "* ]]; then
        fail "This script supports Arch Linux and Arch-based distributions such as CachyOS."
    fi

    command -v pacman >/dev/null || fail "pacman is required."
    command -v systemctl >/dev/null || fail "systemd is required."
}

require_sudo() {
    sudo -v
}

update_system() {
    log "Updating the complete system with pacman"
    sudo pacman -Syu --noconfirm
}

install_base_packages() {
    local packages=(
        adw-gtk-theme
        alsa-sof-firmware
        base-devel
        bat
        bluez
        bluez-utils
        btop
        cava
        chezmoi
        cups-pk-helper
        curl
        duf
        fd
        fastfetch
        flatpak
        fzf
        git
        gnome-keyring
        greetd
        kimageformats
        lazygit
        libpulse
        linux-firmware-intel
        lsd
        nautilus
        noto-fonts
        noto-fonts-cjk
        noto-fonts-emoji
        niri
        pacman-contrib
        power-profiles-daemon
        plymouth
        python
        ripgrep
        seahorse
        starship
        tailscale
        vlc
        wget
        wtype
        xdg-user-dirs
        zed
        zoxide
    )

    log "Installing Arch/CachyOS repository packages"
    sudo pacman -S --needed --noconfirm "${packages[@]}"
}

enable_services() {
    log "Enabling Bluetooth, package-cache, power-profile, and Tailscale services"
    sudo systemctl enable --now \
        bluetooth.service \
        paccache.timer \
        power-profiles-daemon.service \
        tailscaled.service
}

install_paru() {
    if command -v paru >/dev/null 2>&1; then
        log "paru is already installed"
        return
    fi

    log "Building paru from the AUR"
    local build_dir
    build_dir="$(mktemp -d)"

    if ! git clone https://aur.archlinux.org/paru.git "$build_dir/paru"; then
        rm -rf -- "$build_dir"
        fail "Could not clone the paru AUR repository."
    fi

    if ! (cd "$build_dir/paru" && makepkg -si); then
        rm -rf -- "$build_dir"
        fail "paru build or installation failed."
    fi

    rm -rf -- "$build_dir"
}

install_aur_packages() {
    log "Installing Fedora-script applications that are distributed through the AUR"
    paru -S --needed vicinae-bin helium-browser-bin git-credential-libsecret
}

install_optional_arch_aur_packages() {
    if confirm "Install the previous Arch-only snapshot/Bruno packages (Snapper, Limine hooks, Bruno)?"; then
        paru -S --needed \
            snap-pac \
            snapper \
            snapper-support \
            limine-snapper-sync \
            limine-mkinitcpio-hook \
            bruno-bin
    else
        log "Skipping optional snapshot and Bruno packages"
    fi
}

setup_flatpaks() {
    log "Configuring system Flatpak and installing Jellyfin Desktop"
    sudo flatpak remote-add --system --if-not-exists \
        flathub \
        https://dl.flathub.org/repo/flathub.flatpakrepo

    local installed_apps
    installed_apps="$(sudo flatpak list --system --app --columns=application)"
    if ! grep -Fxq org.jellyfin.JellyfinDesktop <<<"$installed_apps"; then
        sudo flatpak install --system -y flathub org.jellyfin.JellyfinDesktop
    else
        log "Jellyfin Desktop is already installed"
    fi
}

setup_chezmoi() {
    local config_dir="$HOME/.config/chezmoi"
    local config_file="$config_dir/chezmoi.toml"

    log "Setting up Chezmoi"
    if [[ ! -f "$config_file" ]]; then
        local git_user git_email
        mkdir -p "$config_dir"
        read -r -p "Git username for Chezmoi: " git_user
        read -r -p "Git email for Chezmoi: " git_email

        python3 - "$config_file" "$git_user" "$git_email" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
path.write_text(
    "[data]\n"
    f"gitUser = {json.dumps(sys.argv[2])}\n"
    f"gitEmail = {json.dumps(sys.argv[3])}\n",
    encoding="utf-8",
)
PY
        log "Created $config_file"
    else
        log "Chezmoi configuration already exists; keeping it"
    fi

    if [[ ! -d "$HOME/.local/share/chezmoi" ]]; then
        chezmoi init --apply https://github.com/VijetHegde604/dots.git
    else
        chezmoi apply
    fi
}

install_nix() {
    if ! command -v nix >/dev/null 2>&1; then
        log "Installing Nix from the Arch repositories"
        sudo pacman -S --needed --noconfirm nix
    else
        log "Nix is already installed"
    fi

    if systemctl list-unit-files nix-daemon.socket --no-legend |
        grep -Fq nix-daemon.socket; then
        sudo systemctl enable --now nix-daemon.socket
    else
        warn "No nix-daemon.socket is installed; leaving the existing Nix setup unchanged."
    fi
}

install_mise() {
    if command -v mise >/dev/null 2>&1 || [[ -x "$HOME/.local/bin/mise" ]]; then
        log "mise is already installed"
        return
    fi

    log "Installing mise using its upstream installer"
    curl --proto '=https' --tlsv1.2 -fsSL https://mise.run | sh
}

install_danklinux() {
    if [[ ! -d "$HOME/.danklinux" ]] && ! command -v danklinux >/dev/null 2>&1; then
        log "Installing DankLinux using its upstream installer"
        curl --proto '=https' --tlsv1.2 -fsSL https://install.danklinux.com | sh
    else
        log "DankLinux appears to be installed or configured"
    fi
}

setup_battery_limit() {
    local threshold found=false
    for threshold in /sys/class/power_supply/*/charge_control_end_threshold; do
        if [[ -f "$threshold" ]]; then
            found=true
            break
        fi
    done

    if [[ "$found" != true ]]; then
        warn "No battery charge threshold interface is available; skipping battery limit."
        return
    fi

    log "Installing an 80% charge limit for batteries that expose a threshold control"
    sudo tee /etc/systemd/system/battery-threshold.service >/dev/null <<'EOF'
[Unit]
Description=Set battery charge threshold to 80 percent
After=sysinit.target

[Service]
Type=oneshot
ExecStart=/usr/bin/bash -c 'for threshold in /sys/class/power_supply/*/charge_control_end_threshold; do [[ -f "$threshold" ]] && printf 80 > "$threshold"; done'

[Install]
WantedBy=multi-user.target
EOF

    sudo systemctl daemon-reload
    sudo systemctl enable --now battery-threshold.service
}

setup_greetd_niri() {
    if ! confirm "Replace the current display manager with greetd autologin to Niri?"; then
        log "Keeping the current display manager"
        return
    fi

    local config="/etc/greetd/config.toml"
    log "Configuring greetd to start the current user's Niri session"

    if [[ ! -f "$config" ]]; then
        sudo install -D -m 0644 /dev/null "$config"
        sudo tee "$config" >/dev/null <<EOF
[terminal]
vt = 1

[default_session]
command = "agreety --cmd /bin/sh"
user = "greetd"

[initial_session]
command = "/usr/bin/niri-session"
user = "$USER"
EOF
    elif sudo grep -q '^\[initial_session\]' "$config"; then
        if sudo grep -Fq 'command = "/usr/bin/niri-session"' "$config" &&
            sudo grep -Fq "user = \"$USER\"" "$config"; then
            log "greetd already has a Niri initial_session for this user"
        else
            warn "greetd has a different initial_session; leaving its configuration and service unchanged."
            return
        fi
    else
        sudo cp -a "$config" "${config}.bak"
        sudo tee -a "$config" >/dev/null <<EOF

[initial_session]
command = "/usr/bin/niri-session"
user = "$USER"
EOF
    fi

    sudo systemctl set-default graphical.target
    sudo systemctl enable --force greetd.service
    log "greetd is enabled. Review $config before rebooting."
}

setup_plymouth() {
    log "Configuring the Plymouth spinner theme"
    sudo mkdir -p /etc/plymouth
    if sudo test -f /etc/plymouth/plymouthd.conf; then
        sudo cp -a /etc/plymouth/plymouthd.conf /etc/plymouth/plymouthd.conf.bak
    fi

    sudo python3 - /etc/plymouth/plymouthd.conf <<'PY'
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8") if path.exists() else ""
section = re.search(r"(?ms)^\[Daemon\][ \t]*\n(.*?)(?=^\[|\Z)", text)
if section:
    body = section.group(1)
    if re.search(r"(?m)^Theme[ \t]*=", body):
        body = re.sub(r"(?m)^Theme[ \t]*=.*$", "Theme=spinner", body, count=1)
    else:
        body = "Theme=spinner\n" + body
    text = text[:section.start(1)] + body + text[section.end(1):]
else:
    text = text.rstrip() + ("\n\n" if text.strip() else "") + "[Daemon]\nTheme=spinner\n"
path.write_text(text, encoding="utf-8")
PY

    if [[ -f /etc/mkinitcpio.conf ]] && command -v mkinitcpio >/dev/null 2>&1; then
        sudo cp -a /etc/mkinitcpio.conf /etc/mkinitcpio.conf.bak
        sudo python3 - /etc/mkinitcpio.conf <<'PY'
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
match = re.search(r"(?m)^(\s*HOOKS=\()([^)]*)(\)\s*)$", text)
if not match:
    raise SystemExit("Could not find an active HOOKS array in /etc/mkinitcpio.conf")
hooks = match.group(2).split()
if "plymouth" not in hooks:
    if "filesystems" not in hooks:
        raise SystemExit("Could not find the filesystems hook in HOOKS")
    hooks.insert(hooks.index("filesystems"), "plymouth")
text = text[:match.start(2)] + " ".join(hooks) + text[match.end(2):]
path.write_text(text, encoding="utf-8")
PY
        sudo mkinitcpio -P
    elif command -v dracut >/dev/null 2>&1; then
        sudo install -D -m 0644 /dev/null /etc/dracut.conf.d/10-plymouth.conf
        printf '%s\n' 'add_dracutmodules+=" plymouth "' |
            sudo tee /etc/dracut.conf.d/10-plymouth.conf >/dev/null
        sudo dracut --regenerate-all --force
    else
        warn "Could not find an active mkinitcpio or dracut configuration; initramfs was not rebuilt."
    fi

    if [[ -f /etc/default/grub ]] && command -v grub-mkconfig >/dev/null 2>&1; then
        sudo cp -a /etc/default/grub /etc/default/grub.bak
        sudo python3 - /etc/default/grub <<'PY'
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
pattern = re.compile(r'(?m)^(GRUB_CMDLINE_LINUX_DEFAULT=)(["\'])(.*)\2$')
match = pattern.search(text)
if not match:
    raise SystemExit("Could not find GRUB_CMDLINE_LINUX_DEFAULT in /etc/default/grub")
args = match.group(3).split()
for arg in ("quiet", "splash"):
    if arg not in args:
        args.append(arg)
text = text[:match.start(3)] + " ".join(args) + text[match.end(3):]
path.write_text(text, encoding="utf-8")
PY
        sudo grub-mkconfig -o /boot/grub/grub.cfg
    else
        warn "Add 'quiet splash' to your bootloader kernel command line to show Plymouth (CachyOS Limine users: edit the active Limine entry)."
    fi
}

configure_starship() {
    local destination="$HOME/.config/starship.toml"
    mkdir -p "$HOME/.config"
    if [[ -f "$destination" ]] && ! cmp -s "$SCRIPT_DIR/starship.toml" "$destination"; then
        cp -a "$destination" "${destination}.bak"
    fi
    cp "$SCRIPT_DIR/starship.toml" "$destination"
}

configure_bash() {
    local destination="$HOME/.bashrc"
    if [[ -f "$destination" ]] && ! cmp -s "$SCRIPT_DIR/bashrc" "$destination"; then
        cp -a "$destination" "${destination}.bak"
    fi
    cp "$SCRIPT_DIR/bashrc" "$destination"
}

install_custom_scripts() {
    local source="$SCRIPT_DIR/create-webapp.sh"
    local destination="$HOME/.local/bin/create-webapp"

    mkdir -p "$HOME/.local/bin"
    if [[ -f "$source" ]]; then
        install -m 0755 "$source" "$destination"
        log "Installed the web-app helper at $destination"
    else
        warn "create-webapp.sh was not found; skipping the web-app helper."
    fi
}

main() {
    require_arch
    require_sudo
    update_system
    install_base_packages
    enable_services
    install_paru
    install_aur_packages
    install_optional_arch_aur_packages
    setup_flatpaks
    install_nix
    install_mise
    install_danklinux
    setup_battery_limit
    setup_greetd_niri
    setup_plymouth
    configure_starship
    configure_bash
    install_custom_scripts
    setup_chezmoi

    printf '\n========================================\n'
    printf ' Arch/CachyOS setup complete.\n'
    printf ' Review any warnings above; reboot when ready.\n'
    printf '========================================\n'
}

main "$@"
