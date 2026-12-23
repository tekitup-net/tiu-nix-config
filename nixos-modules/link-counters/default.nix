# Interface traffic counters, which only the NOC VM can read, for its weathermap.
{
  services.prometheus.exporters.node = {
    enable = true;
    extraFlags = [
      "--collector.disable-defaults"
      "--collector.netdev"
      "--web.disable-exporter-metrics"
    ];
  };
  networking.firewall.extraInputRules = "ip saddr 191.96.88.67 tcp dport 9100 accept";
}
