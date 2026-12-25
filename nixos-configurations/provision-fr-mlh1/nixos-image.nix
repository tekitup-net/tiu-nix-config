# The NixOS that students can choose: nix-build nixos-image.nix, then see README.md.
# To refresh it, take the last commit of the branch nixos-26.11 of nixpkgs.
let
  nixpkgs = fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/a70507a5bf7d2cf17e49402ec3da4471a4d2867d.tar.gz";
    sha256 = "sha256-87L3IbZXHiTMm++tTFFuX8MmiGxnsxYRj16TOZ4z6iw=";
  };
  nixos = import "${nixpkgs}/nixos" {
    system = "x86_64-linux";
    configuration = ./student-nixos.nix;
  };
in
import "${nixpkgs}/nixos/lib/make-disk-image.nix" {
  inherit (nixos) config pkgs;
  inherit (nixos.pkgs) lib;
  format = "qcow2-compressed";
  # The student finds the file that made their system, and changes it.
  contents = [
    {
      source = ./student-nixos.nix;
      target = "/etc/nixos/configuration.nix";
      mode = "0644";
    }
  ];
}
