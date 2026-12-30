{ pkgs, ... }:
let
  # A mistake in geofeed.txt fails the build: the machine keeps serving the old file.
  geofeed = pkgs.runCommand "geofeed" { nativeBuildInputs = [ pkgs.python3Minimal ]; } ''
    python3 ${pkgs.callPackage ../noc-fr-mlh1/source.nix { }}/check-geofeed.py ${./geofeed.txt}
    install -D ${./geofeed.txt} $out/geofeed.txt
  '';
in
{
  services.nginx = {
    enable = true;
    recommendedTlsSettings = true;
    recommendedGzipSettings = true;
    virtualHosts = {
      website = {
        serverName = "tekitup.net";
        enableACME = true;
        forceSSL = true;
        root = "${pkgs.callPackage ./source.nix { }}/site";
      };
      # The RIPE objects of our prefixes point to https://geofeed.tekitup.net/geofeed.txt.
      geofeed = {
        serverName = "geofeed.tekitup.net";
        enableACME = true;
        forceSSL = true;
        root = geofeed;
      };
    };
  };

  security.acme = {
    acceptTerms = true;
    defaults.email = "noc@tekitup.net";
  };

  networking.firewall.allowedTCPPorts = [
    80
    443
  ];

  environment.persistence."/persist".directories = [ "/var/lib/acme" ];
}
