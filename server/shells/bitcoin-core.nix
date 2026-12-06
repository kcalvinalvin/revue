let
  pkgs = import <nixpkgs> {};
in
pkgs.mkShell {
  name = "revue-bitcoin-core";
  packages = [
    pkgs.llvmPackages_18.clang-tools
    pkgs.llvmPackages_18.stdenv
    pkgs.cmake
    pkgs.pkg-config
    pkgs.boost
    pkgs.libevent
    pkgs.sqlite
    pkgs.python3
  ];
}
