{
  disklessSbd ? false,
  bootstrapOnly ? false,
}:
{ pkgs, lib, ... }:
let
  members = [
    {
      name = "rock3b";
      address = "192.168.50.11";
    }
    {
      name = "cubiea5e";
      address = "192.168.50.12";
    }
  ];
  witness = "192.168.50.21";
  vip = "192.168.50.30";
  member = node: {
    imports = [
      ../modules/system/server/ha/member.nix
      ../modules/system/server/ha/probe.nix
      ../modules/system/server/ha/sbd.nix
    ];
    boot.kernelModules = lib.optionals disklessSbd [ "softdog" ];
    system.switch.enable = true;
    specialisation.updated.configuration.systemd.services.ha-probe.description =
      pkgs.lib.mkForce "Updated Pacemaker stateless HTTP probe";
    networking.interfaces.eth1.ipv4.addresses = [
      {
        inherit (node) address;
        prefixLength = 24;
      }
    ];
    homelab.ha = {
      sbd.enable = disklessSbd;
      member = {
        inherit witness;
        enable = true;
        interface = "eth1";
        nodes = members;
      };
      probe = {
        address = vip;
        interfaces = {
          rock3b = "eth1";
          cubiea5e = "eth1";
        };
      };
    };
  };
in
{
  name = if disklessSbd then "sbc-ha-sbd" else "sbc-ha";
  globalTimeout = if disklessSbd then 420 else 300;
  defaults.networking.nftables.enable = true;
  nodes = {
    rock3b = member (builtins.elemAt members 0);
    cubiea5e = member (builtins.elemAt members 1);
    ryzen = {
      imports = [ ../modules/system/server/ha/witness.nix ];
      networking.interfaces.eth1.ipv4.addresses = [
        {
          address = witness;
          prefixLength = 24;
        }
      ];
      homelab.ha.witness = {
        enable = true;
        address = witness;
        clients = map (node: node.address) members;
        interface = "eth1";
      };
    };
  };

  testScript = ''
    client = "curl --noproxy '*' -fsS --max-time 2 http://${vip}:18080/"
    inactive = "! systemctl is-active --quiet ha-probe"
    no_vip = "! ip -4 addr show dev eth1 | grep -Fq '${vip}/'"
    db = "/etc/corosync/qnetd/nssdb"
    net = "/etc/corosync/qdevice/net"

    start_all()
    for node in (rock3b, cubiea5e):
        node.wait_for_unit("multi-user.target")
        node.succeed(inactive, no_vip)
        node.fail("systemctl start pacemaker")
    ryzen.wait_for_unit("multi-user.target")

    # Only these disposable VMs share /tmp/shared.
    ryzen.succeed(
        "corosync-qnetd-certutil -i",
        f"cp {db}/qnetd-cacert.crt /tmp/shared/ca.crt",
        "systemctl restart corosync-qnetd",
    )
    rock3b.succeed("corosync-keygen -l", "install -m 0400 /etc/corosync/authkey /tmp/shared/authkey")
    cubiea5e.succeed("install -m 0400 /tmp/shared/authkey /etc/corosync/authkey")
    for node in (rock3b, cubiea5e):
        node.succeed("corosync-qdevice-net-certutil -i -c /tmp/shared/ca.crt")
    rock3b.succeed(
        "corosync-qdevice-net-certutil -r -n sbc-ha",
        f"cp {net}/nssdb/qdevice-net-node.crq /tmp/shared/request.crq",
    )
    ryzen.succeed(
        "corosync-qnetd-certutil -s -n sbc-ha -c /tmp/shared/request.crq",
        f"cp {db}/cluster-sbc-ha.crt /tmp/shared/client.crt",
    )
    rock3b.succeed(
        "corosync-qdevice-net-certutil -M -c /tmp/shared/client.crt",
        f"install -m 0400 {net}/nssdb/qdevice-net-node.p12 /tmp/shared/client.p12",
    )
    cubiea5e.succeed("corosync-qdevice-net-certutil -m -c /tmp/shared/client.p12")
    ryzen.succeed("rm /tmp/shared/{authkey,ca.crt,request.crq,client.crt,client.p12}")

    for node in (rock3b, cubiea5e):
        node.succeed("systemctl reset-failed", "systemctl start ${lib.optionalString disklessSbd "--no-block "}pacemaker")
    for node in (rock3b, cubiea5e):
        node.wait_until_succeeds("corosync-quorumtool -s | grep -Eq 'Total votes:[[:space:]]+3'")
        node.wait_until_succeeds("corosync-qdevice-tool -sv | grep -Eiq 'TLS active:[[:space:]]+Yes.*client certificate sent'")

  ''
  + lib.optionalString (!bootstrapOnly && !disklessSbd) ''
    with subtest("Default fencing prevents the probe from starting without STONITH"):
        rock3b.succeed("crm_mon -1", "cibadmin --modify --scope configuration --xml-file /etc/pacemaker/ha-probe.xml")
        cubiea5e.wait_until_succeeds("cibadmin -Q | grep -q prefer-rock3b")
        rock3b.succeed("crm_resource --resource probe --meta --set-parameter target-role --parameter-value Started")
        rock3b.fail("crm_verify -L")
        for node in (rock3b, cubiea5e):
            node.succeed(inactive, no_vip)

    with subtest("VM-only stateless failover with fencing disabled"):
        rock3b.succeed("crm_attribute --type crm_config --name stonith-enabled --update false", "crm_verify -L")
        ryzen.wait_until_succeeds(f"test \"$({client})\" = rock3b")
        cubiea5e.succeed(inactive, no_vip)

        original_pid = rock3b.succeed("systemctl show --value -p MainPID ha-probe").strip()
        rock3b.succeed("systemctl kill --signal=SIGKILL ha-probe")
        rock3b.wait_until_succeeds(
            f"pid=$(systemctl show --value -p MainPID ha-probe); test \"$pid\" -gt 0 && test \"$pid\" != {original_pid}"
        )
        ryzen.wait_until_succeeds(f"test \"$({client})\" = rock3b")

        probe_pid = rock3b.succeed("systemctl show --value -p MainPID ha-probe").strip()
        rock3b.succeed("/run/current-system/specialisation/updated/bin/switch-to-configuration test")
        rock3b.succeed(
            f"test \"$(systemctl show --value -p MainPID ha-probe)\" = {probe_pid}",
            "cibadmin -Q | grep -q prefer-rock3b",
        )
        ryzen.succeed(f"test \"$({client})\" = rock3b")

        cubiea5e.succeed(
            "nft add table inet ha_partition",
            "nft 'add chain inet ha_partition output { type filter hook output priority -10; }'",
            "nft add rule inet ha_partition output ip daddr 192.168.50.11 udp dport 5405 drop",
        )
        # The witness remains reachable on both sides of the Corosync split.
        cubiea5e.wait_until_fails("corosync-quorumtool -s >/dev/null")
        rock3b.wait_until_succeeds("corosync-quorumtool -s | grep -Eq 'Total votes:[[:space:]]+2'")
        rock3b.succeed("corosync-quorumtool -s >/dev/null")
        cubiea5e.succeed(inactive, no_vip)
        ryzen.succeed(f"test \"$({client})\" = rock3b")
        cubiea5e.succeed("nft delete table inet ha_partition")
        rock3b.wait_until_succeeds("corosync-quorumtool -s | grep -Eq 'Total votes:[[:space:]]+3'")

        ryzen.succeed("systemctl stop corosync-qnetd")
        rock3b.wait_until_succeeds("corosync-quorumtool -s | grep -Eq 'Total votes:[[:space:]]+2'")
        rock3b.succeed("corosync-quorumtool -s >/dev/null")
        ryzen.succeed(f"test \"$({client})\" = rock3b", "systemctl start corosync-qnetd")
        rock3b.wait_until_succeeds("corosync-quorumtool -s | grep -Eq 'Total votes:[[:space:]]+3'")

        rock3b.crash()
        ryzen.wait_until_succeeds(f"test \"$({client})\" = cubiea5e")
        rock3b.start()
        rock3b.wait_until_succeeds("corosync-quorumtool -s | grep -Eq 'Total votes:[[:space:]]+3'")
        rock3b.wait_until_succeeds("crm_mon --output-as=xml | grep -Eq 'name=\"rock3b\"[^>]*online=\"true\"'")
        rock3b.succeed(inactive, no_vip)
        ryzen.succeed(f"test \"$({client})\" = cubiea5e")

        cubiea5e.crash()
        ryzen.wait_until_succeeds(f"test \"$({client})\" = rock3b")
        ryzen.succeed("systemctl stop corosync-qnetd")
        rock3b.wait_until_fails("corosync-quorumtool -s >/dev/null")
        rock3b.wait_until_succeeds(inactive)
        rock3b.wait_until_succeeds(no_vip)
        ryzen.fail(client)
  ''
  + lib.optionalString (!bootstrapOnly && disklessSbd) ''
    with subtest("The VIP moves only after the isolated owner self-fences"):
        for node in (rock3b, cubiea5e):
            node.wait_for_unit("sbd.service")
            node.succeed("test \"$(cat /sys/class/watchdog/watchdog0/timeout)\" = 16")

        rock3b.wait_until_succeeds("crmadmin --dc_lookup")
        rock3b.succeed(
            "crm_attribute --type crm_config --name stonith-timeout --update 65s",
            "crm_attribute --type crm_config --name stonith-watchdog-timeout --update 50s",
            "cibadmin --modify --scope configuration --xml-file /etc/pacemaker/ha-probe.xml",
            "crm_resource --resource probe --meta --set-parameter target-role --parameter-value Started",
            "crm_verify -L",
        )
        ryzen.wait_until_succeeds(f"test \"$({client})\" = rock3b")
        rock3b.succeed("crm_resource --resource probe --move --node cubiea5e")
        ryzen.wait_until_succeeds(f"test \"$({client})\" = cubiea5e")
        rock3b.succeed("crm_resource --resource probe --clear")
        boot_id = cubiea5e.succeed("cat /proc/sys/kernel/random/boot_id").strip()

        cubiea5e.succeed(
            "nft add table inet ha_partition",
            "nft 'add chain inet ha_partition output { type filter hook output priority -10; }'",
            "nft add rule inet ha_partition output ip daddr 192.168.50.11 udp dport 5405 drop",
        )
        rock3b.wait_until_succeeds("corosync-quorumtool -s | grep -Eq 'Nodes:[[:space:]]+1'")
        rock3b.succeed(inactive, no_vip)
        cubiea5e.wait_for_shutdown()
        # Allow the guest to start immediately so the SBD startup delay, not
        # the test driver, protects it from rejoining before the fence result.
        cubiea5e.start()
        cubiea5e.wait_until_succeeds(f"test \"$(cat /proc/sys/kernel/random/boot_id)\" != {boot_id}")
        ryzen.wait_until_succeeds(f"test \"$({client})\" = rock3b")
        cubiea5e.wait_until_succeeds("crm_mon --output-as=xml | grep -Eq 'name=\"cubiea5e\"[^>]*online=\"true\"'")
        cubiea5e.succeed(inactive, no_vip)
        ryzen.succeed(f"test \"$({client})\" = rock3b")
  '';
}
