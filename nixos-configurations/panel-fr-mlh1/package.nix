{
  buildNpmPackage,
  fetchFromGitHub,
  fetchurl,
  makeWrapper,
  nodejs_24,
}:
let
  xterm = fetchurl {
    url = "https://registry.npmjs.org/@xterm/xterm/-/xterm-6.0.0.tgz";
    hash = "sha512-TQwDdQGtwwDt+2cgKDLn0IRaSxYu1tSUjgKarSDkUM0ZNiSRXFpjxEsvc/Zgc5kq5omJ+V0a8/kIM2WD3sMOYg==";
  };
in
buildNpmPackage rec {
  pname = "pve-panel";
  version = "1.17.0";

  src = fetchFromGitHub {
    owner = "sebastianflint";
    repo = "pve-panel";
    rev = "2fbbeb305e3f9370b8ad017554652043ce16377d"; # v1.17.0
    hash = "sha256-/3PbySI4tSyI8YjeXU3gO/Sp4ijMWP1LbT+tmvDoIxQ=";
  };
  # Check them again at each update of the panel.
  patches = [
    ./choose-system.patch # a student chooses the system of their VM and sees its addresses
    ./text-console.patch # a real terminal, for the VMs whose screen is a serial port
  ];
  npmDepsHash = "sha256-cZolbyq0PhzTRInQsaH6ox076eIrvIgkzeB82YHLmTU=";

  nodejs = nodejs_24;
  nativeBuildInputs = [ makeWrapper ];
  dontNpmBuild = true;

  postInstall = ''
    mkdir $out/lib/node_modules/pve-panel/web/customer/xterm
    tar xzf ${xterm} -C $out/lib/node_modules/pve-panel/web/customer/xterm --strip-components=2 \
      package/lib/xterm.mjs package/css/xterm.css
    makeWrapper ${nodejs}/bin/node $out/bin/pve-panel \
      --add-flags "--disable-warning=ExperimentalWarning $out/lib/node_modules/pve-panel/src/server.js"
  '';
}
