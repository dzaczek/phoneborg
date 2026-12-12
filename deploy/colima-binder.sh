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
      sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
      sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "linux-modules-extra-$(uname -r)"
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
  # apt-get is only used when the module is missing (Debian/Ubuntu package
  # name); elsewhere install your distribution's binder module first.
  sh -c "$load"
else
  echo "colima-binder.sh: needs colima (macOS) or a Linux host" >&2
  exit 1
fi
