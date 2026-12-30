# The Fail2ban action of every machine: https://github.com/tekitup-net/fail2ban-nftables-prefix.
# After a push there, put the new commit and its hash here.
{ fetchFromGitHub }:
fetchFromGitHub {
  owner = "tekitup-net";
  repo = "fail2ban-nftables-prefix";
  rev = "f2783561c7f1086a361db28e5c3f61d529e2202e";
  hash = "sha256-HlYbSX6Eiqzo8Agw+kSRhZJre5lwnlndkj5/MIO0GfY=";
}
