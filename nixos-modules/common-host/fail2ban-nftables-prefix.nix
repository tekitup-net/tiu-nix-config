# The Fail2ban action of every machine: https://github.com/tekitup-net/fail2ban-nftables-prefix.
# After a push there, put the new commit and its hash here.
{ fetchFromGitHub }:
fetchFromGitHub {
  owner = "tekitup-net";
  repo = "fail2ban-nftables-prefix";
  rev = "7570ed9ccbf914dc71e2219c21bbf9ec61a332bc";
  hash = "sha256-uA6rXmY2PQq3ULGzoA9Z2x9pmNxlPZBOkDdhQkP7wZ0=";
}
