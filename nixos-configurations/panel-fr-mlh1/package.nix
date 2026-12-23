{
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  nodejs_24,
}:
buildNpmPackage rec {
  pname = "pve-panel";
  version = "1.17.0";

  src = fetchFromGitHub {
    owner = "sebastianflint";
    repo = "pve-panel";
    rev = "2fbbeb305e3f9370b8ad017554652043ce16377d"; # v1.17.0
    hash = "sha256-/3PbySI4tSyI8YjeXU3gO/Sp4ijMWP1LbT+tmvDoIxQ=";
  };
  # Lets a student choose the system of their VM. Check it again at each update of the panel.
  patches = [ ./choose-system.patch ];
  npmDepsHash = "sha256-cZolbyq0PhzTRInQsaH6ox076eIrvIgkzeB82YHLmTU=";

  nodejs = nodejs_24;
  nativeBuildInputs = [ makeWrapper ];
  dontNpmBuild = true;

  postInstall = ''
    makeWrapper ${nodejs}/bin/node $out/bin/pve-panel \
      --add-flags "--disable-warning=ExperimentalWarning $out/lib/node_modules/pve-panel/src/server.js"
  '';
}
