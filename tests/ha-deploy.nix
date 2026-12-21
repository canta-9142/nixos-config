{ pkgs, ... }:
let
  agent = pkgs.writeShellApplication {
    name = "ha-deploy-agent";
    runtimeInputs = [
      pkgs.python3
      pkgs.systemd
      pkgs.nix
      (pkgs.writeShellScriptBin "crm_mon" ''
        cat <<'XML'
        <pacemaker-result>
          <summary><current_dc with_quorum="true"/></summary>
          <nodes><node name="machine" online="true" standby="true"/></nodes>
        </pacemaker-result>
        XML
      '')
      (pkgs.writeShellScriptBin "cibadmin" ''
        printf '%s\n' '<configuration><nodes><node uname="machine"/></nodes></configuration>'
      '')
    ];
    text = ''
      exec python3 ${../scripts/ha-deploy-agent.py} "$@"
    '';
  };
in
{
  name = "ha-deploy";
  nodes.machine =
    { lib, ... }:
    {
      environment.systemPackages = [
        agent
        pkgs.jq
        pkgs.openssh
      ];
      environment.etc."ha-deploy.json".text = builtins.toJSON {
        nodes = [
          {
            name = "machine";
            address = "127.0.0.1";
          }
        ];
        health = { };
        forgejoVip = "127.0.0.1";
        forgejoVersion = "test";
        sbd = { };
      };
      services.openssh = {
        enable = true;
        settings.PermitRootLogin = "prohibit-password";
      };
      virtualisation.writableStore = true;
      system.build.installBootLoader = lib.mkForce "${pkgs.coreutils}/bin/true";
      specialisation.candidate.configuration = {
        environment.etc."ha-deploy-candidate".text = "candidate";
        system.activationScripts.haDeployTestDelay.text = ''
          ${pkgs.coreutils}/bin/sleep 12
        '';
      };
    };

  testScript = ''
    import shlex

    start_all()
    machine.wait_for_unit("sshd.service")
    old = machine.succeed("readlink -f /run/current-system").strip()
    new = machine.succeed("readlink -f /run/current-system/specialisation/candidate").strip()
    quoted_old, quoted_new = shlex.quote(old), shlex.quote(new)
    fixture = shlex.quote(
        '{"node":"machine","revision":"fixture","system":"' + new + '"}'
    )
    machine.succeed(
        f"nix-env --profile /nix/var/nix/profiles/system --set {quoted_old}",
        "mkdir -p /nix/var/nix/profiles/ha-stage /root/.ssh",
        f"echo {fixture} >/nix/var/nix/profiles/ha-stage/manifest.json",
        'ssh-keygen -q -t ed25519 -N "" -f /root/.ssh/id_ed25519',
        "cat /root/.ssh/id_ed25519.pub >/root/.ssh/authorized_keys",
        "ssh-keyscan -t ed25519 localhost >/root/.ssh/known_hosts",
        "ha-deploy-agent inspect | jq -e '.stage.review_reasons == [] and .stage.reboot_reasons == []'",
    )

    def phase(update_id, expected):
        expr = shlex.quote(f'.update.id == "{update_id}" and .update.phase == "{expected}"')
        machine.wait_until_succeeds(f"ha-deploy-agent inspect | jq -e {expr}", timeout=90)

    with subtest("The trial survives the SSH connection being closed"):
        update_id = "a" * 32
        remote = shlex.quote(f"ha-deploy-agent start {update_id} live {new} {old}; sleep 60")
        code, _ = machine.execute(f"timeout 5 ssh -n -o BatchMode=yes localhost {remote}")
        assert code == 124
        phase(update_id, "awaiting-confirmation")
        machine.succeed(
            "test -f /etc/ha-deploy-candidate",
            f'test "$(readlink -f /nix/var/nix/profiles/system)" = {quoted_old}',
            f"systemctl is-active ha-deploy-{update_id}-expire.timer",
            f"timeout 15 ssh -n -o BatchMode=yes localhost ha-deploy-agent confirm {update_id}",
        )
        phase(update_id, "committed")
        machine.succeed(f'test "$(readlink -f /nix/var/nix/profiles/system)" = {quoted_new}')

    with subtest("The rollback timer service restores an unconfirmed trial"):
        machine.succeed(
            f"{quoted_old}/bin/switch-to-configuration test",
            f"nix-env --profile /nix/var/nix/profiles/system --set {quoted_old}",
        )
        update_id = "b" * 32
        machine.succeed(f"ha-deploy-agent start {update_id} live {quoted_new} {quoted_old}")
        phase(update_id, "awaiting-confirmation")
        machine.succeed(f"systemctl start ha-deploy-{update_id}-expire.service")
        phase(update_id, "rolled-back")
        machine.succeed(
            f'test "$(readlink -f /run/current-system)" = {quoted_old}',
            f'test "$(readlink -f /nix/var/nix/profiles/system)" = {quoted_old}',
        )
        machine.fail(f"ha-deploy-agent commit {update_id}")
  '';
}
