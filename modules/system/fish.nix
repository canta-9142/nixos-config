{ config, lib, ... }:

let
  promptHosts = {
    ryzen = {
      label = "RYZEN";
      background = "red";
      foreground = "black";
    };
    rock3b = {
      label = "ROCK 3B";
      background = "green";
      foreground = "black";
    };
    cubiea5e = {
      label = "CUBIE A5E";
      background = "yellow";
      foreground = "black";
    };
  };
  promptHost = promptHosts.${config.networking.hostName} or null;
in
{
  programs.fish = {
    enable = true;

    shellFunctions = {
      "..".body = ''
        cd "../$argv[1]"
      '';
      "...".body = ''
        cd "../../$argv[1]"
      '';
      "....".body = ''
        cd "../../../$argv[1]"
      '';
    }
    // lib.optionalAttrs (promptHost != null) {
      fish_prompt.body = ''
        set -l last_status $status
        set -l label '━━━  ${promptHost.label}  '
        set_color --bold --background ${promptHost.background} ${promptHost.foreground}
        printf '%s' "$label"
        set -l remaining (math "$COLUMNS - 1 - "(string length --visible -- "$label"))
        if test "$remaining" -gt 0
          string repeat --count "$remaining" --no-newline -- '━'
        end
        set_color normal
        printf '\n'

        if test "$last_status" -ne 0
          set_color red
          printf '[%s] ' "$last_status"
          set_color normal
        end
        printf '%s@%s %s' "$USER" (prompt_hostname) (prompt_pwd)
        if fish_is_root_user
          printf ' # '
        else
          printf ' ❯ '
        end
      '';
      fish_title.body = ''
        printf '%s' '${promptHost.label}'
      '';
    };

    shellAbbrs = {
      nb = "nh os boot";
      nt = "nh os test";
      ns = "nh os switch";
      nsu = "nh os switch --update";
      nid = "nix develop";
      nif = "nix flake";
      nifu = "nix flake update";
      nis = "nix shell";
      nisn = "nix shell nixpkgs#";
      nir = "nix run";
      nirn = "nix run nixpkgs#";
      mi = "micro";
      g = "git";
      ga = "git add";
      gaa = "git add .";
      gb = "git branch --all";
      gbd = "git branch -d";
      gc = "git commit";
      gca = "git commit -a";
      gcm = "git commit -m";
      gcam = "git commit -a -m";
      gco = "git checkout";
      gd = "git diff";
      gds = "git diff --staged";
      gf = "git fetch";
      gl = "git log --graph --all --pretty=format:'%Cred%h%Creset %Cgreen(%cI) -%C(yellow)%d%Creset %s %C(bold blue)<%an>%Creset' --abbrev-commit --date=rfc2822";
      gpl = "git pull";
      gp = "git push";
      gr = "git restore --staged .";
      grs = "git reset --soft HEAD^";
      grm = "git reset --mixed HEAD^";
      grh = "git reset --hard HEAD^";
      gs = "git status";
      gst = "git stash";
      gstp = "git stash pop";
      gstd = "git stash drop";
      gsw = "git switch -c";
    };
  };
}
