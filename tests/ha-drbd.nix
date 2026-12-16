{ pkgs, lib, ... }:
let
  ha =
    (import ./ha.nix {
      disklessSbd = true;
      bootstrapOnly = true;
    })
      { inherit pkgs lib; };
  port = "7789";
  backingDisk = "/dev/disk/by-id/phase3-test-0:0";
  probe = import ../modules/system/server/ha/drbd-probe.nix {
    interface = "eth1";
    size = "128M";
    nodes = {
      rock3b = {
        id = 0;
        address = "192.168.50.11";
        disk = backingDisk;
      };
      cubiea5e = {
        id = 1;
        address = "192.168.50.12";
        disk = backingDisk;
      };
      ryzen = {
        id = 2;
        address = "192.168.50.21";
        disk = "none";
      };
    };
  };
in
ha
// {
  name = "sbc-ha-drbd";
  globalTimeout = 480;
  defaults = {
    imports = [
      ha.defaults
      probe
    ];
    boot.kernelModules = [ "drbd" ];
    environment.systemPackages = [ pkgs.jq ];
    services.udev.extraRules = ''
      SUBSYSTEM=="block", KERNEL=="vdb", SYMLINK+="disk/by-id/${builtins.baseNameOf backingDisk}"
    '';
  };
  nodes = {
    rock3b = {
      imports = [ ha.nodes.rock3b ];
      virtualisation.emptyDiskImages = [ 160 ];
    };
    cubiea5e = {
      imports = [ ha.nodes.cubiea5e ];
      virtualisation.emptyDiskImages = [ 160 ];
    };
    inherit (ha.nodes) ryzen;
  };

  testScript = ha.testScript + ''
    status = "drbdsetup status phase3 --verbose --json | jq -e"
    quorate = f"{status} '.[0].devices[0].quorum'"
    uptodate = f"{status} '.[0].devices[0].\"disk-state\" == \"UpToDate\"'"
    connected = f"{status} '.[0].connections | length == 2 and all(.[]; .\"connection-state\" == \"Connected\")'"
    replicated = f"{status} '.[0].connections | any(.[]; .\"peer_devices\"[0].\"peer-disk-state\" == \"UpToDate\" and .\"peer_devices\"[0].\"replication-state\" == \"Established\")'"

    def isolate_replication(node):
        node.succeed(
            "nft add table inet drbd_partition",
            "nft 'add chain inet drbd_partition input { type filter hook input priority -10; }'",
            "nft 'add chain inet drbd_partition output { type filter hook output priority -10; }'",
            "nft add rule inet drbd_partition input tcp sport ${port} drop",
            "nft add rule inet drbd_partition input tcp dport ${port} drop",
            "nft add rule inet drbd_partition output tcp sport ${port} drop",
            "nft add rule inet drbd_partition output tcp dport ${port} drop",
        )

    for node in (rock3b, cubiea5e, ryzen):
        node.wait_for_unit("multi-user.target")
        node.succeed("modinfo -F version drbd | grep -Fx '${pkgs.linuxPackages.drbd.version}'", "drbdadm dump phase3 >/dev/null")

    # These VMs have disposable backing disks, with /dev/vdb absent on the witness.
    for node in (rock3b, cubiea5e):
        node.wait_until_succeeds("test -b '${backingDisk}'")
        node.succeed("drbdadm create-md phase3", "drbdadm up phase3", "mkdir -p /mnt/phase3")
    ryzen.succeed("test ! -e /dev/vdb", "drbdadm up phase3")
    for node in (rock3b, cubiea5e, ryzen):
        node.wait_until_succeeds(connected)

    with subtest("Synchronize a new replica and move the only writable mount"):
        rock3b.succeed("drbdadm primary --force phase3")
        cubiea5e.wait_until_succeeds(uptodate)
        rock3b.wait_until_succeeds(replicated)
        ryzen.succeed(f"{status} '.[0].devices[0].\"disk-state\" == \"Diskless\"'")
        rock3b.succeed(
            "mkfs.ext4 -q /dev/drbd0",
            "mount /dev/drbd0 /mnt/phase3",
            "echo first-write > /mnt/phase3/marker",
            "sync -f /mnt/phase3",
        )
        cubiea5e.fail("drbdadm primary phase3", "mount /dev/drbd0 /mnt/phase3")
        rock3b.succeed("umount /mnt/phase3", "drbdadm secondary phase3")
        cubiea5e.succeed(
            "drbdadm primary phase3",
            "mount /dev/drbd0 /mnt/phase3",
            "grep -Fx first-write /mnt/phase3/marker",
        )

    with subtest("The two diskful nodes retain quorum when the witness is unreachable"):
        isolate_replication(ryzen)
        for node in (rock3b, cubiea5e):
            node.wait_until_fails(connected)
        cubiea5e.succeed(quorate, "echo witness-offline >> /mnt/phase3/marker", "sync -f /mnt/phase3")
        ryzen.succeed("nft delete table inet drbd_partition")
        for node in (rock3b, cubiea5e, ryzen):
            node.wait_until_succeeds(connected)

    with subtest("A partition without quorum rejects writes and a stale replica cannot promote"):
        cubiea5e.succeed("umount /mnt/phase3", "LC_ALL=C dd if=/dev/drbd0 of=/dev/null iflag=direct bs=512 count=1")
        isolate_replication(cubiea5e)
        cubiea5e.wait_until_fails(quorate)
        cubiea5e.succeed("corosync-quorumtool -s")
        # The test writes only to the reserved boot sector of a disposable ext4 volume.
        cubiea5e.succeed(
            "set +e; LC_ALL=C dd if=/dev/zero of=/dev/drbd0 oflag=direct bs=512 count=1 >/run/drbd-write.log 2>&1; "
            "rc=$?; test \"$rc\" -ne 0 && grep -F 'Input/output error' /run/drbd-write.log"
        )
        cubiea5e.succeed("drbdadm secondary phase3")
        rock3b.wait_until_succeeds(quorate)
        rock3b.wait_until_succeeds(uptodate)
        rock3b.succeed(
            "drbdadm primary phase3",
            "mount /dev/drbd0 /mnt/phase3",
            "echo after-partition >> /mnt/phase3/marker",
            "sync -f /mnt/phase3",
        )
        cubiea5e.fail("drbdadm primary phase3")
        cubiea5e.succeed("nft delete table inet drbd_partition")
        cubiea5e.wait_until_succeeds(uptodate)
        cubiea5e.wait_until_succeeds(replicated)
        rock3b.succeed(
            "grep -Fx first-write /mnt/phase3/marker",
            "grep -Fx witness-offline /mnt/phase3/marker",
            "umount /mnt/phase3",
            "drbdadm secondary phase3",
        )

    with subtest("Pacemaker orders DRBD promotion, mount and service start"):
        for node in (rock3b, cubiea5e):
            node.wait_for_unit("pacemaker.service")
            node.succeed("systemctl is-active sbd", "! systemctl is-active --quiet ha-drbd-test")
        rock3b.wait_until_succeeds("crmadmin --dc_lookup")
        rock3b.succeed(
            "crm_attribute --type crm_config --name stonith-timeout --update 65s",
            "crm_attribute --type crm_config --name stonith-watchdog-timeout --update 50s",
            "cibadmin --modify --scope configuration --xml-file /etc/pacemaker/ha-drbd-test.xml",
            "crm_verify -L",
        )
        primary = f"{status} '.[0].role == \"Primary\"'"
        active = "systemctl is-active --quiet ha-drbd-test"
        mounted = "findmnt -rn -S /dev/drbd0 -M /mnt/phase3"
        rock3b.wait_until_succeeds(active)
        rock3b.succeed(primary, mounted, "grep -Fx witness-offline /mnt/phase3/marker")
        cubiea5e.fail(primary, mounted, active)
        rock3b.succeed("crm_standby --node rock3b --update on")
        cubiea5e.wait_until_succeeds(active)
        cubiea5e.succeed(primary, mounted, "grep -Fx after-partition /mnt/phase3/marker")
        rock3b.fail(mounted, active)
        cubiea5e.succeed("crm_resource --resource phase3-app --meta --set-parameter target-role --parameter-value Stopped")
        cubiea5e.wait_until_fails(active)
        cubiea5e.wait_until_fails(mounted)
  '';
}
