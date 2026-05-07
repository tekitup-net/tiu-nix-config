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
    inputs.self.diskoConfigurations.fr-par1
    inputs.self.nixosModules."common-host"
    inputs.self.nixosModules."local-resolver"
    inputs.self.nixosModules."network-fabric"
    inputs.self.nixosModules."traffic-shaping"
    inputs.self.nixosModules.bird
  ];

  tiu.commonHost = {
    hostName = "fr-par1";
    facterReportPath = ./facter.json;
    secretFile = ../../secrets/fr-par1/secrets.yaml;
  };

  tiu.networkFabric = {
    enable = true;
    interfaces = {
      ens18.useDHCP = false;
    };

    dummyInterfaces.loopback = {
      name = "dummy";
      networkName = "30-loopback";
      netdevName = "30-loopback";
      description = "Store the global IP addresses";
      addresses = [
        "2a0c:b641:890:ffff::3/128"
        "191.96.88.3/32"
      ];
    };

    networks."30-upstream" = {
      matchConfig.PermanentMACAddress = "2a:b6:87:0a:47:fd";
      addresses = [
        { Address = "94.176.160.189/29"; }
        { Address = "2a0c:b641:14f:ffff:176:160:190:11/122"; }
      ];
      routes = [
        {
          Gateway = "94.176.160.190";
          Metric = 2147483646;
        }
        {
          Gateway = "2a0c:b641:14f:ffff:176:160:190:3";
          Metric = 2147483646;
        }
        {
          Gateway = "2a0c:b641:14f:ffff:176:160:190:3";
          PreferredSource = "2a0c:b641:14f:ffff:176:160:190:11";
          Metric = 5;
          Destination = "2001:861:4f46:24b0::17/128";
        }
        {
          Gateway = "2a0c:b641:14f:ffff:176:160:190:3";
          PreferredSource = "2a0c:b641:14f:ffff:176:160:190:11";
          Metric = 5;
          Destination = "2a0c:b640:10::203/128";
        }
      ];
      networkConfig.Tunnel = [
        "ip6tnl_fr_mlh1"
        "ip6tnl_de_dus1"
      ];
    };

    tunnels = {
      "fr-mlh1" = {
        gre = {
          name = "gre_fr_mlh1";
          local = "169.254.2.1";
          remote = "169.254.2.2";
          addresses = [ "fe80::2:1/64" ];
        };
        ip6tnl = {
          name = "ip6tnl_fr_mlh1";
          local = "2a0c:b641:14f:ffff:176:160:190:11";
          remote = "2001:861:4f46:24b0::17";
          addresses = [ "169.254.2.1/30" ];
          fouDestinationPort = 29574;
        };
      };

      "de-dus1" = {
        gre = {
          name = "gre_de_dus1";
          local = "169.254.3.1";
          remote = "169.254.3.2";
          addresses = [ "fe80::3:1/64" ];
        };
        ip6tnl = {
          name = "ip6tnl_de_dus1";
          local = "2a0c:b641:14f:ffff:176:160:190:11";
          remote = "2a0c:b640:10::203";
          addresses = [ "169.254.3.1/30" ];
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
      routerId = "191.96.88.3";
      myAs = 208674;
      myIPv6 = "2a0c:b641:890:ffff::3";
      myIPv4 = "191.96.88.3";
      includeLocixFilters = false;
      kernelScanTime = 200;
      kernelPersistLearn = true;
      staticRouteAction = "reject";
      defaultBlackholeRoutes = false;
      directInterface = "dummy";
      babelInterfaces = [
        "gre_fr_mlh1"
        "gre_de_dus1"
      ];
      iBgpPeers = [
        {
          protocolName = "iBGP_fr_mul1";
          neighbor = "2a0c:b641:890:ffff::2";
        }
        {
          protocolName = "iBGP_de_dus1";
          neighbor = "2a0c:b641:890:ffff::1";
        }
      ];
      externalPeers = [
        {
          protocolName = "BGP_Webconex_V4";
          local = "94.176.160.189";
          neighbor = "94.176.160.190";
          external = true;
          remoteAs = 211448;
          family = "ipv4";
        }
        {
          protocolName = "BGP_Webconex_V6";
          local = "2a0c:b641:14f:ffff:176:160:190:11";
          neighbor = "2a0c:b641:14f:ffff:176:160:190:3";
          external = true;
          remoteAs = 211448;
          family = "ipv6";
        }
      ];
      routeCollectors = [ ];
      locix = {
        ipv4Peers = [ ];
        ipv6Peers = [ ];
      };
      clients = [ ];
    };
  };
}
