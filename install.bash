#!/usr/bin/env bash
# Install, update or uninstall the EFI Libre `efi` command.
#
#   curl -fsSL https://github.com/rj-xy/efi-libre/releases/latest/download/install.bash | bash
#   curl -fsSL https://github.com/rj-xy/efi-libre/releases/latest/download/install.bash | bash -s -- uninstall
#
# Commands: install (default, also updates), uninstall.
# Options:  --version X.Y.Z  install that release instead of the latest
#           --no-udev        skip the Linux udev rule (no sudo)
#
# EFI Libre is for educational purposes only. Use it at your own risk: see the README and LICENSE.
set -euo pipefail

repo="rj-xy/efi-libre"
package="efi-cli"
rule_name="70-autocal-v2.rules"
rule_path="/etc/udev/rules.d/$rule_name"

main() {
  local command="install" version="" udev=1
  while (($#)); do
    case "$1" in
      install | update) command="install" ;;
      uninstall | remove) command="uninstall" ;;
      --version) version="${2#v}"; shift ;;
      --no-udev) udev=0 ;;
      -h | --help) echo "usage: install.bash [install | uninstall] [--version X.Y.Z] [--no-udev]"; exit 0 ;;
      *) fail "unknown argument: $1 (use install, uninstall, --version X.Y.Z or --no-udev)" ;;
    esac
    shift
  done

  local log_dir="${XDG_STATE_HOME:-$HOME/.local/state}/efilibre"
  mkdir -p "$log_dir"
  log="$log_dir/install-$(date +%Y%m%d-%H%M%S).log"
  exec > >(tee -a "$log") 2> >(tee -a "$log" >&2)
  echo "🪵 log: $log"

  case "$(uname -s)" in
    Linux) ;;
    Darwin) echo "🟠 macOS is not tested or supported. Continuing; the udev step is skipped."; udev=0 ;;
    *) fail "unsupported system: $(uname -s) (Linux only)" ;;
  esac

  "do_$command"
}

do_install() {
  echo "🌱 installing the EFI Libre efi command"
  command -v curl >/dev/null || fail "curl is missing: install it with your package manager"
  command -v uv >/dev/null || fail "uv is missing: install it first with
    curl -LsSf https://astral.sh/uv/install.sh | sh
then open a new terminal and run this installer again"

  if [[ -z "$version" ]]; then
    local latest_url
    latest_url="$(curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest")" \
      || fail "could not reach GitHub to find the latest release"
    version="${latest_url##*/v}"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "no release found at https://github.com/$repo/releases"
  fi
  local base="https://github.com/$repo/releases/download/v$version"
  local wheel="${package//-/_}-$version-py3-none-any.whl"
  echo "🟢 release v$version"

  uv tool install --force --python '>=3.11' "$package @ $base/$wheel" || fail "uv could not install $base/$wheel"
  echo "🟢 installed: $(uv tool dir --bin)/efi"

  # Save the list first: under pipefail, `ldconfig -p | grep -q` can fail when grep exits early.
  local libs
  libs="$(PATH="$PATH:/sbin:/usr/sbin" ldconfig -p 2>/dev/null || true)"
  if [[ "$(uname -s)" == Linux && "$libs" != *libusb-1.0* ]]; then
    echo "🟠 libusb-1.0 not found. Install it: sudo apt install libusb-1.0-0 (Debian/Ubuntu) or sudo dnf install libusb1 (Fedora)"
  fi

  if ((udev)); then
    install_udev_rule "$base/$rule_name"
  fi

  if ! command -v efi >/dev/null; then
    echo "🟠 efi is not on your PATH yet. Run: uv tool update-shell, then open a new terminal"
  fi

  echo
  echo "🟢 SUCCESS: efi v$version installed. Try: efi --version, then efi info"
  echo "🪵 log: $log"
}

install_udev_rule() {
  local url="$1" tmp
  tmp="$(mktemp)"
  curl -fsSL -o "$tmp" "$url" || { rm -f "$tmp"; fail "could not download $url"; }
  if [[ -f "$rule_path" ]] && cmp -s "$tmp" "$rule_path"; then
    echo "🟢 udev rule already up to date: $rule_path"
  else
    echo "🌱 installing the udev rule so your account can open the AutoCal without sudo (sudo may ask for your password)"
    sudo install -m 0644 "$tmp" "$rule_path" || { rm -f "$tmp"; fail "could not install $rule_path"; }
    sudo udevadm control --reload-rules && sudo udevadm trigger
    echo "🟢 udev rule installed: $rule_path. Unplug and replug the AutoCal"
  fi
  rm -f "$tmp"
}

do_uninstall() {
  echo "🌱 uninstalling the EFI Libre efi command"
  if command -v uv >/dev/null && uv tool list 2>/dev/null | grep -q "^$package "; then
    uv tool uninstall "$package"
    echo "🟢 removed the efi command"
  else
    echo "🟢 the efi command is not installed"
  fi

  if [[ -f "$rule_path" ]]; then
    echo "🌱 removing the udev rule (sudo may ask for your password)"
    sudo rm -f "$rule_path" && sudo udevadm control --reload-rules
    echo "🟢 removed $rule_path"
  fi

  echo
  echo "🟢 SUCCESS: efi uninstalled. Files you downloaded from the device are left where you saved them"
  echo "🪵 log: $log"
}

fail() {
  echo "🔴 $*" >&2
  echo "🔴 FAILED${log:+ (log: $log)}" >&2
  exit 1
}

log=""
main "$@"
