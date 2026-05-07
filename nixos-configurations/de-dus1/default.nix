{ inputs, ... }:
let
  trafficPeers = [
    {
      classMinor = "10";
      rate = "100mbit";
      priority = 0;
      quantumBytes = 3028;
    }
    {
      classMinor = "20";
      rate = "50mbit";
      priority = 1;
      quantumBytes = 1514;
    }
    {
      classMinor = "30";
      rate = "50mbit";
      priority = 1;
      quantumBytes = 1514;
    }
    {
      classMinor = "40";
      rate = "50mbit";
      priority = 1;
      quantumBytes = 1514;
    }
  ];

  tunnelPrefixFilters = [
    {
      family = "ipv4";
      prefix = "191.96.88.16/32";
      classMinor = "20";
      priority = 10;
    }
    {
      family = "ipv6";
      prefix = "2a0c:b641:89b::/48";
      classMinor = "20";
      priority = 20;
    }
    {
      family = "ipv4";
      prefix = "191.96.88.17/32";
      classMinor = "20";
      priority = 30;
    }
    {
      family = "ipv6";
      prefix = "2a0c:b641:899::/48";
      classMinor = "20";
      priority = 40;
    }
    {
      family = "ipv4";
      prefix = "191.96.88.128/25";
      classMinor = "30";
      priority = 50;
    }
    {
      family = "ipv4";
      prefix = "191.96.88.0/25";
      classMinor = "10";
      priority = 60;
    }
    {
      family = "ipv6";
      prefix = "2a0c:b641:891::/48";
      classMinor = "10";
      priority = 70;
    }
  ];
in
{
  imports = [
    inputs.self.diskoConfigurations.de-dus1
    inputs.self.nixosModules."common-host"
    inputs.self.nixosModules."local-resolver"
    inputs.self.nixosModules."network-fabric"
    inputs.self.nixosModules."traffic-shaping"
    inputs.self.nixosModules.bird
  ];

  tiu.commonHost = {
    hostName = "de-dus1";
    facterReportPath = ./facter.json;
    secretFile = ../../secrets/de-dus1/secrets.yaml;
  };

  tiu.networkFabric = {
    enable = true;
    interfaces = {
      ens18.useDHCP = false;
      ens19.useDHCP = false;
      ens20.useDHCP = false;
      ens21.useDHCP = false;
    };

    dummyInterfaces.loopback = {
      name = "dummy";
      networkName = "30-loopback";
      netdevName = "30-loopback";
      description = "Store the global IP addresses";
      addresses = [
        "2a0c:b641:890:ffff::1/128"
        "191.96.88.1/32"
      ];
    };

    networks = {
      "30-main-upstream" = {
        matchConfig.PermanentMACAddress = "bc:24:11:42:f3:34";
        addresses = [
          { Address = "194.28.99.203/27"; }
          { Address = "2a0c:b640:10::203/112"; }
        ];
        routes = [
          {
            Gateway = "194.28.99.222";
            Metric = 2147483646;
          }
          {
            Gateway = "2a0c:b640:10::ffff";
            Metric = 2147483646;
          }
          {
            Gateway = "2a0c:b640:10::ffff";
            PreferredSource = "2a0c:b640:10::203";
            Metric = 5;
            Destination = "2001:861:4f46:24b0::17/128";
          }
          {
            Gateway = "2a0c:b640:10::ffff";
            PreferredSource = "2a0c:b640:10::203";
            Metric = 5;
            Destination = "2a0c:b641:14f:ffff:176:160:190:11/128";
          }
        ];
        networkConfig.Tunnel = [
          "ip6tnl_fr_mlh1"
          "ip6tnl_fr_par1"
        ];
      };

      "30-extra-upstream" = {
        matchConfig.PermanentMACAddress = "bc:24:11:76:c9:2d";
        addresses = [
          { Address = "10.192.72.31/24"; }
          { Address = "2a0c:b641:870::31/112"; }
        ];
        routes = [
          {
            Gateway = "2a0c:b641:870::ffff";
            Metric = 2147483647;
          }
        ];
      };

      "30-locix-dus" = {
        matchConfig.PermanentMACAddress = "bc:24:11:29:c6:a4";
        addresses = [
          { Address = "185.1.155.74/24"; }
          { Address = "2a0c:b641:701::a5:20:8674:1/64"; }
        ];
      };
    };

    tunnels = {
      "fr-mlh1" = {
        gre = {
          name = "gre_fr_mlh1";
          local = "169.254.1.1";
          remote = "169.254.1.2";
          addresses = [ "fe80::1:1/64" ];
        };
        ip6tnl = {
          name = "ip6tnl_fr_mlh1";
          local = "2a0c:b640:10::203";
          remote = "2001:861:4f46:24b0::17";
          addresses = [ "169.254.1.1/30" ];
          fouDestinationPort = 29035;
        };
      };

      "fr-par1" = {
        gre = {
          name = "gre_fr_par1";
          local = "169.254.3.2";
          remote = "169.254.3.1";
          addresses = [ "fe80::3:2/64" ];
        };
        ip6tnl = {
          name = "ip6tnl_fr_par1";
          local = "2a0c:b640:10::203";
          remote = "2a0c:b641:14f:ffff:176:160:190:11";
          addresses = [ "169.254.3.2/30" ];
          fouDestinationPort = 22587;
        };
      };
    };
  };

  tiu.trafficShaping = {
    enable = true;
    aggregateRate = "400mbit";
    defaultRate = "1kbit";
    tunnelInterface = "gre_fr_mlh1";
    tunnelIpKey = "dst_ip";
    localIPv4 = "191.96.88.2/32";
    localIPv6 = "2a0c:b641:890:ffff::2/128";
    peers = trafficPeers;
    inherit tunnelPrefixFilters;
  };

  tiu.bird = {
    enable = true;
    profile = "backbone";
    backbone = {
      routerId = "191.96.88.1";
      myAs = 208674;
      myIPv6 = "2a0c:b641:890:ffff::1";
      myIPv4 = "191.96.88.1";
      includeLocixFilters = true;
      kernelScanTime = 200;
      kernelPersistLearn = true;
      staticRouteAction = "reject";
      defaultBlackholeRoutes = false;
      directInterface = "dummy";
      babelInterfaces = [
        "gre_fr_mlh1"
        "gre_fr_par1"
      ];
      iBgpPeers = [
        {
          protocolName = "iBGP_fr_mul1";
          neighbor = "2a0c:b641:890:ffff::2";
        }
        {
          protocolName = "iBGP_fr_par1";
          neighbor = "2a0c:b641:890:ffff::3";
        }
      ];
      externalPeers = [
        {
          protocolName = "BGP_Servperso_V4";
          local = "194.28.99.203";
          neighbor = "194.28.99.222";
          external = true;
          remoteAs = 34872;
          family = "ipv4";
        }
        {
          protocolName = "BGP_Servperso_V6";
          local = "2a0c:b640:10::203";
          neighbor = "2a0c:b640:10::ffff";
          external = true;
          remoteAs = 34872;
          family = "ipv6";
        }
        {
          protocolName = "BGP_Pixinko_V4";
          local = "10.192.72.31";
          neighbor = "10.192.72.254";
          external = true;
          remoteAs = 210233;
          family = "ipv4";
        }
        {
          protocolName = "BGP_Pixinko_V6";
          local = "2a0c:b641:870::31";
          neighbor = "2a0c:b641:870::ffff";
          external = true;
          remoteAs = 210233;
          family = "ipv6";
        }
      ];
      routeCollectors = [
        {
          protocolName = "HE_route_collector_V6";
          local = "2a0c:b641:890:ffff::1";
          neighbor = "2600:7000:1000::12";
          external = true;
          remoteAs = 393338;
          family = "ipv6";
          multihop = true;
          addPathsTx = true;
          importLine = "import none;";
          exportLine = "export all;";
        }
      ];
      locix = {
        localIPv4 = "185.1.155.74";
        localIPv6 = "2a0c:b641:701::a5:20:8674:1";
        ipv6Peers = [
          {
            protocolName = "BGP_LOCIX_RS01_V6";
            neighbor = "2a0c:b641:701::a5:20:2409:1";
          }
          {
            protocolName = "BGP_LOCIX_RS02_V6";
            neighbor = "2a0c:b641:701::a5:20:2409:2";
          }
          {
            protocolName = "BGP_LOCIX_AS112_V6";
            neighbor = "2a0c:b641:701:0:a5:0:112:1";
            remoteAs = 112;
          }
        ];
        ipv4Peers = [
          {
            protocolName = "BGP_LOCIX_RS01_V4";
            neighbor = "185.1.155.254";
          }
          {
            protocolName = "BGP_LOCIX_RS02_V4";
            neighbor = "185.1.155.253";
          }
          {
            protocolName = "BGP_LOCIX_AS112_V4";
            neighbor = "185.1.155.112";
            remoteAs = 112;
          }
        ];
      };
      clients = [ ];
    };
  };
}
