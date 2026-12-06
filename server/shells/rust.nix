let
  pkgs = import <nixpkgs> {};
in
pkgs.mkShell {
  name = "revue-rust";
  packages = [
    pkgs.cargo
    pkgs.rustc
    pkgs.rust-analyzer
    pkgs.pkg-config
    pkgs.openssl
  ];
}
