let
  pkgs = import <nixpkgs> {};
in
pkgs.mkShell {
  name = "revue-go";
  packages = [
    pkgs.go
    pkgs.gopls
  ];
}
