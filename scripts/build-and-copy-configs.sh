#!/usr/bin/env nix
#! nix shell nixpkgs#bash nixpkgs#nix-output-monitor --command bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
cd -- "${script_dir}/.."

hosts=(
  de-dus1
  fr-mlh1
  fr-mrs1
  fr-par1
  router-fr-mlh1
  noc-fr-mlh1
  web-fr-mlh1
  panel-fr-mlh1
  provision-fr-mlh1
  gateway-fr-mlh1
)

ips=(
  191.96.88.1
  191.96.88.2
  191.96.88.4
  191.96.88.3
  191.96.88.64
  191.96.88.67
  191.96.88.68
  191.96.88.69
  10.30.70.215
  191.96.88.70
)

installables=()
result_links=()

for i in "${!hosts[@]}"; do
  host="${hosts[$i]}"
  installables+=(".#nixosConfigurations.${host}.config.system.build.toplevel")

  if ((i == 0)); then
    result_links+=("./result")
  else
    result_links+=("./result-${i}")
  fi
done

nom build --keep-going --always-allow-substitutes -L "${installables[@]}"

for i in "${!hosts[@]}"; do
  host="${hosts[$i]}"
  ip="${ips[$i]}"
  result_link="${result_links[$i]}"

  if [[ ! -e "$result_link" ]]; then
    echo "Missing build result ${result_link} for ${host}" >&2
    exit 1
  fi

  store_path="$(readlink "$result_link")"
  if [[ "$store_path" != *"nixos-system-${host}-"* ]]; then
    echo "Unexpected build result ${result_link} -> ${store_path}; expected ${host}" >&2
    exit 1
  fi

  echo "Copying ${host} (${result_link}) to ${ip}"
  nix copy -L \
    --no-check-sigs \
    --to "ssh-ng://${ip}" \
    "$result_link"
done
