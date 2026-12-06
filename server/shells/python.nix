let
  pkgs = import <nixpkgs> {};
in
pkgs.mkShell {
  name = "revue-python";
  packages = [
    pkgs.python313
    pkgs.python313Packages.python-lsp-server
  ];
}
