# systemd starts one sshd for each connection, so the limits of sshd itself (MaxStartups) each see one connection
# and do nothing. Without the ones here, 64 connections that say nothing, from one address, are all that systemd
# lets in, and nobody reaches the machine by SSH any more.
{
  systemd.sockets.sshd.socketConfig = {
    MaxConnections = 256;
    MaxConnectionsPerSource = 8;
  };
  # A connection that has not signed in after this many seconds is closed: 120 without it.
  services.openssh.settings.LoginGraceTime = 30;
}
