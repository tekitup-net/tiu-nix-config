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
    rev = "9506bf3cd18be80d692f091c88be65d72511b488";
    hash = "sha256-NZ4Id6ztTtkfYAo/iWd2FkRduDK1VsyhX/huPf7kcyo=";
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
