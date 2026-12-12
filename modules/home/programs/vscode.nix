{
  lib,
  pkgs,
  ...
}:

let
  # Keep the Nixpkgs binary patches when updating the Marketplace version.
  cppTools =
    let
      version = "1.35.6";
    in
    pkgs.vscode-extensions.ms-vscode.cpptools.overrideAttrs {
      inherit version;
      src = pkgs.vscode-utils.fetchVsixFromVscodeMarketplace {
        inherit version;
        publisher = "ms-vscode";
        name = "cpptools";
        arch = "linux-x64";
        hash = "sha256-hYBS0ckg+USN6+szaVK18to9HGhMRBfegZIW0AmUL94=";
      };
    };

  marketplaceExtensions = pkgs.vscode-utils.extensionsFromVscodeMarketplace [
    {
      name = "mermaid-to-pdf";
      publisher = "apaya";
      version = "1.0.0";
      hash = "sha256-7m8tJdgLYZkESy/jJpUTw6NwSD4FbKMcYFfzkPK6mhM=";
    }
    {
      name = "astro-vscode";
      publisher = "astro-build";
      version = "2.17.5";
      hash = "sha256-Et49KN7ZWg3RXaqcMJTrfx3kqTZbnsVa8QFhc5FQjnQ=";
    }
    {
      name = "sqlite-db-viewer";
      publisher = "keyshout";
      version = "0.1.6";
      hash = "sha256-NJ0sQFbzawjxqyfc3MFZycZnrhBRurNvjWv4yOmAadA=";
    }
    {
      name = "marp-vscode";
      publisher = "marp-team";
      version = "3.6.1";
      hash = "sha256-+MGi8j/4PsmURnRTRi0Q4ogLsjEtiPm+FyuLlK3uK44=";
    }
    {
      name = "vscode-mermaid-chart";
      publisher = "mermaidchart";
      version = "2.8.4";
      hash = "sha256-XXI54r5Dj0qcG6lrgWqPHzDqPVlYzjEQgbavQ+BvHuI=";
    }
    {
      name = "markdown-pdf";
      publisher = "yzane";
      version = "2.2.0";
      hash = "sha256-rhOSb2wmVdSEFErsgze/+EvKHhgBGRlt2L9AccxWCkE=";
    }
    {
      name = "chatgpt";
      publisher = "openai";
      version = "26.1123.101703";
      arch = "linux-x64";
      hash = "sha256-7NhP4W5b347xALpnAokIAqwLsZblwx4GHMv7NbGqmtI=";
    }
    {
      name = "codex-audio";
      publisher = "openai";
      version = "26.1123.101703";
      hash = "sha256-zS8KI6yzH3DxYtOfUUhQwn0xGlw8gDeWWxEXSRKV2G8=";
    }
    {
      name = "vscode-github-actions";
      publisher = "github";
      version = "0.32.3";
      hash = "sha256-BYRiFiyynU0iNB2RLBXc+iGUd0sekvww/LoabKPJGr0=";
    }
    {
      name = "everforest-complete";
      publisher = "overengineered-org";
      version = "1.7.0";
      hash = "sha256-AsLE4D/6kmd9igWwaCtL6Sq9nTKsrltATBAkDUEfFxs=";
    }
  ];
in
{
  programs.vscode = {
    enable = true;
    mutableExtensionsDir = true;

    profiles.default = {
      mutableUserSettings = true;

      extensions =
        with pkgs.vscode-extensions;
        [
          codezombiech.gitignore
          fortran-lang.linter-gfortran
          golang.go
          humao.rest-client
          jnoortheen.nix-ide
          mkhl.direnv
          ms-python.python
          ms-python.vscode-pylance
          cppTools
          myriad-dreamin.tinymist
          pkief.material-icon-theme
          tomoki1207.pdf
        ]
        ++ marketplaceExtensions;

      userSettings = {
        "python.languageServer" = "Pylance";
        "github.copilot.enable" = {
          markdown = true;
          go = false;
          python = false;
        };
        "explorer.confirmDelete" = false;
        "explorer.confirmDragAndDrop" = false;
        "markdown-pdf.executablePath" = "/run/current-system/sw/bin/chromium";
        "security.workspace.trust.untrustedFiles" = "open";
        "workbench.startupEditor" = "none";
        "workbench.iconTheme" = "material-icon-theme";
        "workbench.colorTheme" = "Everforest Complete Dark Hard";
        "editor.fontFamily" = lib.mkForce "'Cascadia Code NF', 'Noto Sans Mono CJK JP', monospace";
        "editor.cursorBlinking" = "phase";
        "editor.fontLigatures" = true;
      };
    };
  };

}
