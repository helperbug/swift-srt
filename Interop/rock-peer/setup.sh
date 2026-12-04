#!/bin/bash
# Installs only user-owned reference tools. Uses existing SSH authentication.
set -euo pipefail
peer_dir=$(cd -- "$(dirname -- "$0")" && pwd)
host=${ROCK_HOST:-zetta@192.168.1.94}
ssh_options=(-o HostKeyAlias=sentinel-rock5t -o StrictHostKeyChecking=yes
  -o "UserKnownHostsFile=$peer_dir/known_hosts" -o GlobalKnownHostsFile=/dev/null)
if [ -n "${SSH_CONTROL_PATH:-}" ]; then ssh_options+=(-S "$SSH_CONTROL_PATH"); fi
ssh "${ssh_options[@]}" "$host" 'set -e
  mkdir -p "$HOME/.local/share/swift-srt-peer/packages"
  cd "$HOME/.local/share/swift-srt-peer/packages"
  apt-get download srt-tools libsrt1.5-gnutls
  for package in ./*.deb; do dpkg-deb -x "$package" ../root; done
  LD_LIBRARY_PATH=../root/usr/lib/aarch64-linux-gnu ../root/usr/bin/srt-live-transmit -version
'
