#!/bin/sh
# Download the systems the students can choose, or refresh them. As root on a node of Proxmox.
# Nothing is replaced when a download is not the file its publisher announces.
set -eu
dir=${1:-$(dirname "$(pvesm path proxmox-storage:import/x.qcow2)")}

get() { # name, folder, file, list of checksums, tool
  new="$dir/.$1.new"
  curl -fsSL --retry 3 -o "$new" "$2/$3"
  sum=$(curl -fsSL "$2/$4" | awk -v file="$3" '$2 == file || $2 == "*" file { print $1; exit }')
  if [ -n "$sum" ] && echo "$sum  $new" | "$5" -c --quiet; then
    mv "$new" "$dir/$1.qcow2"
    echo "$1: ok"
  else
    rm -f "$new"
    echo "$1: wrong checksum, not installed" >&2
    exit 1
  fi
}

get ubuntu-26.04 https://cloud-images.ubuntu.com/releases/26.04/release ubuntu-26.04-server-cloudimg-amd64.img SHA256SUMS sha256sum
get debian-13 https://cloud.debian.org/images/cloud/trixie/latest debian-13-genericcloud-amd64.qcow2 SHA512SUMS sha512sum
# x86_64_v2: also for the processors without AVX2.
get almalinux-10 https://repo.almalinux.org/almalinux/10/cloud/x86_64_v2/images AlmaLinux-10-GenericCloud-latest.x86_64_v2.qcow2 CHECKSUM sha256sum
# NixOS gives no image for cloud-init: nixos-26.11.qcow2 is ours, built by nixos-image.nix. See README.md.
