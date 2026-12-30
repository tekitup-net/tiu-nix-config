{ lib, ... }:
let
  routers = {
    fr-par1 = "191.96.88.3";
    de-dus1 = "191.96.88.1";
    fr-mlh1 = "191.96.88.2";
    fr-mrs1 = "191.96.88.4";
  };
  names = lib.attrNames routers;

  router = "(${lib.concatStringsSep "|" names})";
  servers = "${router}(\\+${router})*";
  address = "[0-9A-Fa-f.:]+(/[0-9]{1,3})?";
  # Only lookups that BIRD answers from its index. The others walk the full tables,
  # or show our customers' sessions. \z and not $, which lets a final newline through.
  allowed = lib.concatStringsSep "|" [
    "summary/${servers}/?"
    "detail/${servers}/(iBGP|BGP|HE)_[A-Za-z0-9_]+"
    "(route|route_all|route_bgpmap|traceroute)/${servers}/${address}"
    # What the pages link to: a network number, an address or a prefix. Not any word, or this is an open
    # relay to the whois of the RIPE, which stops answering an address that asks too much.
    "whois/([Aa][Ss][0-9]{1,10}|${address})"
  ];

  # Menu entries of bird-lg that the rule above refuses.
  hiddenActions = [
    "route_from_protocol"
    "route_from_protocol_all"
    "route_from_protocol_all_primary"
    "route_filtered_from_protocol"
    "route_filtered_from_protocol_all"
    "route_from_origin"
    "route_from_origin_all"
    "route_from_origin_all_primary"
    "route_where"
    "route_where_all"
    "route_where_bgpmap"
    "route_generic"
    "generic"
  ];
in
{
  services.bird-lg.frontend = {
    enable = true;
    domain = "";
    servers = names;
    whois = "whois.ripe.net";
    titleBrand = "AS208674 looking glass";
    navbar.brand = "AS208674 looking glass";
    protocolFilter = [ "BGP" ];
    extraArgs = [
      "--name-filter '^CLIENT_'"
      "--time-out 40"
    ];
  };
  networking.hosts = lib.mapAttrs' (name: address: lib.nameValuePair address [ name ]) routers;

  services.nginx = {
    commonHttpConfig = ''
      limit_req_zone $binary_remote_addr zone=lg_client:1m rate=30r/m;
      limit_conn_zone $server_name zone=lg_total:1m;
    '';
    virtualHosts.looking-glass = {
      serverName = "lg.tekitup.net";
      enableACME = true;
      forceSSL = true;
      extraConfig = ''
        error_page 403 = @refused;
        error_page 429 503 = @busy;
      '';
      locations = {
        "/".extraConfig = "return 403;";
        "= /".return = "302 /summary/${lib.concatStringsSep "+" names}";
        "~ ^/(static/|robots\\.txt\\z|favicon\\.ico\\z)".proxyPass = "http://127.0.0.1:5000";
        "~ \"^/(${allowed})\\z\"" = {
          proxyPass = "http://127.0.0.1:5000";
          extraConfig = ''
            limit_req zone=lg_client burst=10 nodelay;
            limit_conn lg_total 10;
            limit_req_status 429;
            proxy_set_header Accept-Encoding "";
            sub_filter_once off;
            ${lib.concatMapStrings (a: ''
              sub_filter '<option value="${a}"' '<option hidden disabled value="${a}"';
            '') hiddenActions}
          '';
        };
        "@refused".extraConfig = ''
          default_type text/plain;
          return 403 "Not available here. Enter an IP address or a prefix, such as 1.1.1.1 or 2001:db8::/32.\n";
        '';
        "@busy".extraConfig = ''
          default_type text/plain;
          return 429 "Too many requests. Try again in a minute.\n";
        '';
      };
    };
  };
}
