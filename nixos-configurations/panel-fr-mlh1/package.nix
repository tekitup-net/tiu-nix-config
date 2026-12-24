{
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  nodejs_24,
}:
buildNpmPackage rec {
  pname = "pve-panel";
  version = "1.17.0";

  # Our fork: the branch tekitup is the release above and our commits.
  src = fetchFromGitHub {
    owner = "tekitup-net";
    repo = "pve-panel";
    rev = "c3edeeb2b4293081db0d20248a8d21c1dff3a724";
    hash = "sha256-FfapjXOK8geYmLnbSRhW9irEdqyyXkshk6N1juwvbHQ=";
  };
  npmDepsHash = "sha256-Tv5Nc3jME4QK+XZQMLAQ3TOz3hS+lEF+cxWSValZVC4=";

  nodejs = nodejs_24;
  nativeBuildInputs = [ makeWrapper ];
  dontNpmBuild = true;

  postInstall = ''
    makeWrapper ${nodejs}/bin/node $out/bin/pve-panel \
      --add-flags "--disable-warning=ExperimentalWarning $out/lib/node_modules/pve-panel/src/server.js"
  '';
}
