{ ... }:
{
  programs.bash.interactiveShellInit = ''
    HISTCONTROL=ignoredups:erasedups
  '';
  programs.htop.enable = true;
  programs.htop.settings = {
    fields = "0 48 17 18 38 39 40 2 46 47 49 1";
    column_meters_0 = "Hostname LeftCPUs2 CPU Memory Swap Zram HugePages DiskIO";
    column_meter_modes_0 = "2 1 1 2 2 2 2 2";
    column_meters_1 = "DateTime RightCPUs2 MemorySwap Tasks LoadAverage Uptime Battery NetworkIO";
    column_meter_modes_1 = "2 1 1 2 2 2 2 2";
    detailed_cpu_time = true;
    show_cpu_usage = true;
    show_cpu_frequency = true;
    show_cpu_temperature = true;
    tree_view_always_by_pid = true;
    tree_view = true;
    show_thread_names = true;
  };
}
