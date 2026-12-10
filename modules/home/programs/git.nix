_:

{
  programs.git = {
    enable = true;

    lfs.enable = true;

    settings = {
      user = {
        name = "canta-9142";
        email = "work@floating-gate.com";
      };

      init.defaultBranch = "main";

      push.autoSetupRemote = true;

      pull.rebase = true;
    };
  };
}
