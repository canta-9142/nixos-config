{
  config,
  lib,
  pkgs,
  ...
}:
let
  member = config.homelab.ha.member;
  probe = config.homelab.ha.probe;
  ipv4Octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]|[0-9])";
  ipv4 = lib.types.strMatching "${ipv4Octet}[.]${ipv4Octet}[.]${ipv4Octet}[.]${ipv4Octet}";
  subnet = address: lib.take 3 (lib.splitString "." address);
  clusterAddresses =
    map (node: node.address) member.nodes ++ lib.optional (member.witness != null) member.witness;
  probeSources = if member.witness != null then [ member.witness ] else clusterAddresses;
  port = "18080";
  escape = lib.strings.escapeXML;
  interfaces = lib.concatMapStringsSep "\n" (node: ''
    <instance_attributes id="probe-interface-${escape node.name}">
      <rule id="probe-interface-rule-${escape node.name}" score="INFINITY">
        <expression id="probe-interface-node-${escape node.name}" attribute="#uname" operation="eq" value="${escape node.name}"/>
      </rule>
      <nvpair id="probe-nic-${escape node.name}" name="nic" value="${
        escape probe.interfaces.${node.name}
      }"/>
    </instance_attributes>
  '') member.nodes;
in
{
  options.homelab.ha.probe = {
    address = lib.mkOption {
      type = lib.types.nullOr ipv4;
      default = null;
      description = "Reserved Phase 2 HTTP probe address on the cluster LAN.";
    };
    interfaces = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "LAN interface names by cluster node for the probe VIP.";
    };
  };

  config = lib.mkIf (probe.address != null) {
    assertions = [
      {
        assertion = member.enable;
        message = "The HA probe requires a cluster member.";
      }
      {
        assertion =
          builtins.attrNames probe.interfaces
          == lib.sort builtins.lessThan (map (node: node.name) member.nodes)
          && probe.interfaces.${config.networking.hostName} == member.interface;
        message = "The HA probe requires the LAN interface names for all members.";
      }
      {
        assertion =
          lib.all (address: subnet probe.address == subnet address) clusterAddresses
          && !(lib.elem probe.address clusterAddresses)
          && !(lib.elem (lib.last (lib.splitString "." probe.address)) [
            "0"
            "255"
          ]);
        message = "The HA probe needs a distinct host address on the cluster /24 LAN.";
      }
    ];

    networking.firewall.extraInputRules = ''
      iifname "${member.interface}" ip saddr { ${lib.concatStringsSep ", " probeSources} } ip daddr ${probe.address} tcp dport ${port} accept
    '';

    systemd.services.ha-probe = {
      description = "Pacemaker stateless HTTP probe";
      restartIfChanged = false;
      serviceConfig = {
        DynamicUser = true;
        Restart = "no";
        ExecStart = "${pkgs.python3}/bin/python3 -m http.server ${port} --bind ${probe.address} --directory ${pkgs.writeTextDir "index.html" config.networking.hostName}";
      };
    };

    # Apply this fragment deliberately through the CIB, after the fence test.
    environment.etc."pacemaker/ha-probe.xml".text = ''
      <configuration>
        <resources>
          <group id="probe">
            <meta_attributes id="probe-meta">
              <nvpair id="probe-role" name="target-role" value="Stopped"/>
            </meta_attributes>
            <primitive id="probe-vip" class="ocf" provider="heartbeat" type="IPaddr2">
              <instance_attributes id="probe-address">
                <nvpair id="probe-ip" name="ip" value="${probe.address}"/>
                <nvpair id="probe-netmask" name="cidr_netmask" value="24"/>
              </instance_attributes>
              ${interfaces}
              <operations>
                <op id="probe-vip-monitor" name="monitor" interval="2s" timeout="10s"/>
              </operations>
            </primitive>
            <primitive id="probe-web" class="systemd" type="ha-probe">
              <meta_attributes id="probe-web-meta">
                <nvpair id="probe-web-stickiness" name="resource-stickiness" value="200"/>
              </meta_attributes>
              <operations>
                <op id="probe-web-monitor" name="monitor" interval="2s" timeout="10s"/>
              </operations>
            </primitive>
          </group>
        </resources>
        <constraints>
          <rsc_location id="prefer-rock3b" rsc="probe" node="rock3b" score="100"/>
        </constraints>
      </configuration>
    '';
  };
}
