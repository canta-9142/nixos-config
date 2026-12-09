_:
let
  siteRoot = "/srv/www/floating-gate";
  origin = "127.0.0.1:8080";
  anubis = "127.0.0.1:8083";
in
{
  users.groups.site-deploy = { };
  users.users.site-deploy = {
    isSystemUser = true;
    group = "site-deploy";
    home = siteRoot;
    createHome = false;
  };

  systemd.tmpfiles.rules = [
    "d ${siteRoot} 2775 site-deploy site-deploy -"
    "d ${siteRoot}/releases 2775 site-deploy site-deploy -"
    "d ${siteRoot}/.staging 2770 site-deploy site-deploy -"
  ];

  services = {
    caddy = {
      enable = true;
      globalConfig = ''
        servers 127.0.0.1:8082 {
          trusted_proxies static 127.0.0.1/32
          client_ip_headers CF-Connecting-IP
        }
      '';
      virtualHosts = {
        "http://:8080" = {
          listenAddresses = [ "127.0.0.1" ];
          logFormat = "output stderr";
          extraConfig = ''
            root * ${siteRoot}/current
            handle /healthz {
              @ready file /index.html
              respond @ready "ok${"\n"}" 200
              respond 503
            }
            file_server
          '';
        };
        "http://:8082" = {
          listenAddresses = [ "127.0.0.1" ];
          logFormat = "output stderr";
          extraConfig = ''
            @bypass path /healthz /rss.xml
            handle @bypass {
              reverse_proxy ${origin}
            }
            handle {
              reverse_proxy ${anubis} {
                header_up X-Real-IP {client_ip}
                header_up X-Forwarded-For {client_ip}
              }
            }
          '';
        };
      };
    };

    anubis.instances.floating-gate.settings = {
      BIND_NETWORK = "tcp";
      BIND = anubis;
      TARGET = "http://${origin}";
    };

    cloudflared.tunnels."aa088497-b776-4cb2-989e-935dc02ed6b3".ingress."floating-gate.com" =
      "http://127.0.0.1:8082";
  };
}
