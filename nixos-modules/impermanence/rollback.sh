#!/bin/sh

mkdir /btrfs_tmp
mount -t btrfs -o subvol=/ /dev/pool/root /btrfs_tmp
if [[ -e /btrfs_tmp/root ]]; then
  mkdir -p /btrfs_tmp/old_roots
  timestamp=$(date --date="@$(stat -c %Y /btrfs_tmp/root)" "+%Y-%m-%-d_%H:%M:%S")
  mv /btrfs_tmp/root "/btrfs_tmp/old_roots/$timestamp"
fi

delete_subvolume_recursively() {
  IFS=$'\n'
  for i in $(btrfs subvolume list -o "$1" | cut -f 9- -d ' '); do
    delete_subvolume_recursively "/btrfs_tmp/$i"
  done
  btrfs subvolume delete "$1"
}

find /btrfs_tmp/old_roots/ -maxdepth 1 -mtime +1 -print0 |
  while IFS= read -r -d '' i; do
    delete_subvolume_recursively "$i"
  done

btrfs subvolume create /btrfs_tmp/root
umount /btrfs_tmp
