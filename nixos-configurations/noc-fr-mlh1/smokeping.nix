{ config, lib, ... }:
let
  dual = name: menu: v4: v6: [
    {
      name = "${name}-v4";
      menu = "${menu} IPv4";
      host = v4;
    }
    {
      name = "${name}-v6";
      menu = "${menu} IPv6";
      host = v6;
    }
  ];
  single = name: menu: host: [ { inherit name menu host; } ];

  # Carriers: only addresses inside their own AS that answer every ping. Most of
  # their websites sit on a CDN, which would measure the CDN instead.
  groups = [
    {
      name = "Backbone";
      title = "Backbone";
      targets =
        dual "fr-par1" "Paris (fr-par1)" "191.96.88.3" "2a0c:b641:890:ffff::3"
        ++ dual "de-dus1" "Düsseldorf (de-dus1)" "191.96.88.1" "2a0c:b641:890:ffff::1"
        ++ dual "fr-mlh1" "Mulhouse (fr-mlh1)" "191.96.88.2" "2a0c:b641:890:ffff::2"
        ++ dual "fr-mrs1" "Marseille (fr-mrs1)" "191.96.88.4" "2a0c:b641:890:ffff::4"
        ++ dual "router-fr-mlh1" "Mulhouse edge (router-fr-mlh1)" "191.96.88.64" "2a0c:b641:891:ffff::1";
    }
    {
      name = "IPv4Providers";
      title = "IPv4 content providers";
      targets =
        single "cloudflare" "Cloudflare" "1.1.1.1"
        ++ single "google" "Google DNS" "8.8.8.8"
        ++ single "quad9" "Quad9" "9.9.9.9"
        ++ single "ovh-sbg" "OVH Strasbourg" "51.91.75.40"
        ++ single "ovh-rbx" "OVH Roubaix" "141.95.207.211"
        ++ single "online" "Scaleway / Online.net" "51.158.1.21"
        ++ single "hetzner" "Hetzner Falkenstein" "78.46.170.2";
    }
    {
      name = "IPv6Providers";
      title = "IPv6 content providers";
      targets =
        single "cloudflare" "Cloudflare" "2606:4700:4700::1111"
        ++ single "google" "Google DNS" "2001:4860:4860::8888"
        ++ single "quad9" "Quad9" "2620:fe::fe"
        ++ single "ovh-sbg" "OVH Strasbourg" "2001:41d0:403:3328::"
        ++ single "ovh-rbx" "OVH Roubaix" "2001:41d0:242:d300::"
        ++ single "online" "Scaleway / Online.net" "2001:bc8:0:1::49"
        ++ single "hetzner" "Hetzner Falkenstein" "2a01:4f8:0:a232::2";
    }
    {
      name = "France";
      title = "France";
      targets =
        single "orange" "Orange" "80.12.24.15"
        ++ single "sfr" "SFR" "80.118.192.100"
        ++ single "bouygues" "Bouygues Telecom" "194.158.122.212"
        ++ dual "free" "Free" "212.27.48.10" "2a01:e0c:1::1";
    }
    {
      name = "Germany";
      title = "Germany";
      targets =
        single "telekom" "Deutsche Telekom" "217.237.148.70"
        ++ single "vodafone" "Vodafone" "178.15.69.206";
    }
    {
      name = "Switzerland";
      title = "Switzerland";
      targets =
        single "swisscom" "Swisscom" "195.186.1.110"
        ++ single "sunrise" "Sunrise" "195.141.56.5"
        ++ single "salt" "Salt" "213.55.192.11"
        ++ single "init7" "Init7" "77.109.128.2";
    }
    {
      name = "Benelux";
      title = "Benelux";
      targets =
        single "proximus" "Proximus (BE)" "195.238.2.21"
        ++ single "telenet" "Telenet (BE)" "195.130.130.1"
        ++ single "kpn" "KPN (NL)" "195.121.1.34";
    }
  ];

  target = t: ''
    ++ ${t.name}
    menu = ${t.menu}
    title = ${t.menu} - ${t.host}
    ${lib.optionalString (lib.hasInfix ":" t.host) "probe = FPing6"}
    host = ${t.host}
  '';
  group = g: ''
    + ${g.name}
    menu = ${g.title}
    title = ${g.title}
    ${lib.concatMapStrings target g.targets}
  '';
in
{
  services.smokeping = {
    enable = true;
    hostName = "smokeping.tekitup.net";
    cgiUrl = "https://smokeping.tekitup.net/smokeping.fcgi";
    owner = "TekitUp";
    ownerEmail = "noc@tekitup.net";
    # One round a minute: the cuts seen so far last 10 to 40 seconds.
    # Changing step or pings later means deleting the recorded data.
    databaseConfig = ''
      step     = 60
      pings    = 20
      AVERAGE  0.5   1  20160
      AVERAGE  0.5  60   8760
          MIN  0.5  60   8760
          MAX  0.5  60   8760
    '';
    probeConfig = ''
      + FPing
      binary = ${config.security.wrapperDir}/fping
      + FPing6
      binary = ${config.security.wrapperDir}/fping
      protocol = 6
    '';
    targetConfig = ''
      probe = FPing
      menu = Top
      title = AS208674 backbone
      remark = TekitUp network latency, measured from Mulhouse, France: 20 pings per target every minute.
      ${lib.concatMapStrings group groups}
    '';
  };

  services.nginx = {
    recommendedTlsSettings = true;
    virtualHosts.smokeping = {
      serverName = "smokeping.tekitup.net";
      enableACME = true;
      forceSSL = true;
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

  environment.persistence."/persist".directories = [
    "/var/lib/acme"
    "/var/lib/smokeping"
  ];
}
