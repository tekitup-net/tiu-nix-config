# The service itself: https://github.com/tekitup-net/provision. After a push there, put the new commit and its hash here.
{ fetchFromGitHub }:
fetchFromGitHub {
  owner = "tekitup-net";
  repo = "provision";
  rev = "7f43eeb43cf0c77b1c131ede2bac706af359c0ed";
  hash = "sha256-UmkhBKImJ8ayBYQ8PWZE7AN68kT+UiElkMrdJBIPl/s=";
}
