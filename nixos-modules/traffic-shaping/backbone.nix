let
  commonPeerClasses = [
    {
      classMinor = "10";
      ratePermille = 250;
      priority = 0;
      quantumBytes = 3028;
    }
    {
      classMinor = "20";
      ratePermille = 125;
      priority = 1;
      quantumBytes = 1514;
    }
    {
      classMinor = "30";
      ratePermille = 125;
      priority = 1;
      quantumBytes = 1514;
    }
    {
      classMinor = "40";
      ratePermille = 125;
      priority = 1;
      quantumBytes = 1514;
    }
  ];

  frMlh1PeerClasses = [
    {
      interface = "peer_tekitup";
      vlanId = 110;
      vlanFilterPriority = 10;
    }
    {
      interface = "peer_bentgnu";
      vlanId = 100;
      vlanFilterPriority = 20;
    }
    {
      interface = "peer_chrydel";
      vlanId = 101;
      vlanFilterPriority = 30;
    }
    {
      interface = "peer_vmbr0";
      vlanId = 102;
      vlanFilterPriority = 40;
    }
  ];

  zipPeerClasses =
    common:
    let
      go =
        index:
        if index >= builtins.length commonPeerClasses then
          [ ]
        else
          [
            ((builtins.elemAt commonPeerClasses index) // (builtins.elemAt common index))
          ]
          ++ go (index + 1);
    in
    go 0;
in
{
  common = {
    defaultRate = "1kbit";
    encapsulationOverheadBytes = 64;
    peerTrunkAggregateRateMbit = 10000;
    absolutePriorityPrefixes = [
      {
        family = "ipv4";
        prefix = "191.96.88.0/28";
      }
      {
        family = "ipv6";
        prefix = "2a0c:b641:890:ffff::/64";
      }
      {
        family = "ipv6";
        prefix = "fe80::/10";
      }
    ];

    peers = commonPeerClasses;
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
  };

  hosts = {
    de-dus1 = {
      tunnels = [
        {
          interface = "gre_fr_mlh1";
          aggregateRateMbit = 700;
        }
        {
          interface = "gre_fr_par1";
          aggregateRateMbit = 700;
        }
      ];
    };

    fr-mlh1 = {
      internetInterface = "ens19";
      internetRate = "850mbit";
      peerTrunkInterface = "ens20";
      peers = zipPeerClasses frMlh1PeerClasses;
      tunnels = [
        {
          interface = "gre_de_dus1";
          aggregateRateMbit = 700;
        }
        {
          interface = "gre_fr_par1";
          aggregateRateMbit = 700;
        }
        {
          interface = "gre_fr_par1_v4";
          aggregateRateMbit = 700;
        }
      ];
    };

    fr-par1 = {
      tunnels = [
        {
          interface = "gre_fr_mlh1";
          aggregateRateMbit = 700;
        }
        {
          interface = "gre_fr_mlh1_v4";
          aggregateRateMbit = 700;
        }
        {
          interface = "gre_de_dus1";
          aggregateRateMbit = 700;
        }
      ];
    };
  };
}
