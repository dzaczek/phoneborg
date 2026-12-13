#!/bin/sh
# Loads the Android binder driver so redroid can boot: into the colima VM on
# macOS, or into the host kernel on Linux (Docker runs there directly). Also
# registers the module to load at boot, before dockerd starts the phone
# containers (otherwise Android hangs early in boot without binder).
set -eu
load='
  set -e
  if ! lsmod | grep -q binder_linux; then
    if ! modinfo binder_linux >/dev/null 2>&1; then
      if grep -q "^ID=ubuntu" /etc/os-release 2>/dev/null; then
        sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "linux-modules-extra-$(uname -r)"
      else
        echo "binder_linux is not in this kernel ($(uname -r)). Debian: the cloud kernel lacks it;" >&2
        echo "sudo apt install linux-image-amd64 (or -arm64), reboot into it, run this again." >&2
        echo "Other distributions: install a kernel or module package with binder_linux." >&2
        exit 1
      fi
    fi
    sudo modprobe binder_linux devices=binder,hwbinder,vndbinder
  fi
  echo binder_linux | sudo tee /etc/modules-load.d/binder.conf >/dev/null
  echo "options binder_linux devices=binder,hwbinder,vndbinder" | sudo tee /etc/modprobe.d/binder.conf >/dev/null
  lsmod | grep binder_linux
'
if command -v colima >/dev/null 2>&1; then
  colima ssh -- sh -c "$load"
elif [ "$(uname -s)" = Linux ]; then
  # Only Ubuntu gets the module installed for it (linux-modules-extra);
  # elsewhere the script says what to install.
  sh -c "$load"
else
  echo "colima-binder.sh: needs colima (macOS) or a Linux host" >&2
  exit 1
fi
