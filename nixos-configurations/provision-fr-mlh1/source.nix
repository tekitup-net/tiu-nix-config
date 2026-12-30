# The service itself: https://github.com/tekitup-net/provision. After a push there, put the new commit and its hash here.
{ fetchFromGitHub }:
fetchFromGitHub {
  owner = "tekitup-net";
  repo = "provision";
  rev = "80ff8eb9c5f2b631e7aeaa75a91120263be3b807";
  hash = "sha256-n0zw0L+hyVIxO6hMPVx+atud4lfAzuFFZphkBj0qqu0=";
}
