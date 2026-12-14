{ pkgs }:
pkgs.stdenv.mkDerivation {
  pname = "sbd";
  version = "1.5.2";

  src = pkgs.fetchFromGitHub {
    owner = "ClusterLabs";
    repo = "sbd";
    tag = "v1.5.2";
    hash = "sha256-pkvzFGoeQvIq7RePNmQm4ydmn0vspmK6LNNEGpUsZIk=";
  };

  preAutoreconf = ''
    echo 'm4_define([TESTS_OPTION], [serial-tests])' > tests-opt.m4
  '';

  nativeBuildInputs = with pkgs; [
    autoreconfHook
    perl
    pkg-config
  ];
  buildInputs = with pkgs; [
    corosync
    glib
    libaio
    libqb
    libuuid
    libxml2
    pacemaker
  ];
  enableParallelBuilding = true;
}
