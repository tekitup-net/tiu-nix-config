# The service itself: https://github.com/tekitup-net/provision. After a push there, put the new commit and its hash here.
{ fetchFromGitHub }:
fetchFromGitHub {
  owner = "tekitup-net";
  repo = "provision";
  rev = "b57db0122a2010c5b968c3e63221778ed9928d77";
  hash = "sha256-cNiKQdIDle9V0JWdQTslbqfNTbHKKdwoDFb3wmEjZng=";
}
