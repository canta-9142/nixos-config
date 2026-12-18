{
  imports = [
    ../../modules/system/server/floating-gate-web.nix
    ../../modules/system/server/floating-gate-replication.nix
  ];

  services.floating-gate-replication.export.enable = true;

  services.cloudflared.tunnels."aa088497-b776-4cb2-989e-935dc02ed6b3".ingress."floating-gate.com" =
    "http://127.0.0.1:8082";
}
