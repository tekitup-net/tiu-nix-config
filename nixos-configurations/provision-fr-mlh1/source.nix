# The service itself: https://github.com/tekitup-net/provision. After a push there, put the new commit and its hash here.
{ fetchFromGitHub }:
fetchFromGitHub {
  owner = "tekitup-net";
  repo = "provision";
  rev = "1e23880f96e66e5d2a97aae079eeb7ca3fb2af64";
  hash = "sha256-UmkhBKImJ8ayBYQ8PWZE7AN68kT+UiElkMrdJBIPl/s=";
}
