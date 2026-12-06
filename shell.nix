let
  pkgs = import <nixpkgs> {};
in
pkgs.mkShell {
  name = "revue-dev";
  packages = [
    pkgs.go
    pkgs.gopls
    pkgs.git
    pkgs.gh
    pkgs.zstd
    pkgs.sqlite
    pkgs.swift
    pkgs.swiftpm
    pkgs.swiftPackages.Dispatch
    pkgs.swiftPackages.Foundation
    pkgs.swiftPackages.XCTest
  ];
  shellHook = ''
    export LD_LIBRARY_PATH="${pkgs.lib.makeLibraryPath [
      pkgs.swiftPackages.Dispatch
      pkgs.swiftPackages.Foundation
      pkgs.swiftPackages.XCTest
    ]}:${pkgs.swiftPackages.Foundation}/lib/swift/linux:${pkgs.swiftPackages.Dispatch}/lib/swift/linux:${pkgs.swiftPackages.XCTest}/lib/swift/linux''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  '';
}
