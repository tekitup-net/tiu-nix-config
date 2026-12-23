#!/usr/bin/env nix
#! nix shell nixpkgs#bash nixpkgs#sops --command bash
# Make one more iPhone ring on the worst alerts. Its key is in the Bark app, and is a secret.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

read -rsp "Bark key (hidden): " key
echo
key=${key#https://api.day.app/}
key=${key%%/*}
[[ $key =~ ^[A-Za-z0-9]{16,}$ ]] || {
  echo "This does not look like a Bark key." >&2
  exit 1
}
# The NOC rings for most things, de-dus1 when Mulhouse is cut off.
for file in secrets/{noc-fr-mlh1,de-dus1}/alerts.yaml; do
  keys=$(sops decrypt --extract '["bark_keys"]' "$file")
  [[ " $keys " == *" $key "* ]] && continue
  printf '"%s"' "${keys:+$keys }$key" | sops set --value-stdin "$file" '["bark_keys"]'
done
echo "Added. Commit and push secrets/ to put it online."
