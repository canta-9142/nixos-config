_:

{
  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;

    settings = {
      "github.com" = {
        Hostname = "github.com";
        User = "git";
      };

      "*.home.arpa" = {
        User = "jinji";
      };

      "ssh.floating-gate.com" = {
        User = "jinji";
        ProxyCommand = "cloudflared access ssh --hostname %h";
      };

      "git.floating-gate.com" = {
        User = "git";
        ProxyCommand = "cloudflared access ssh --hostname https://git.floating-gate.com/ssh";
      };

      "*" = {
        IdentityFile = "/run/secrets/ssh_private_key";
        IdentitiesOnly = true;
        SetEnv = {
          TERM = "xterm-256color";
        };
        ServerAliveInterval = 60;
        ServerAliveCountMax = 3;
      };
    };
  };
}
