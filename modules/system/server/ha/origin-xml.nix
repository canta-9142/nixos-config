{
  lib,
  name,
  vip,
  healthUnit,
  originNodes,
  interfaces,
  preferred,
  excluded ? null,
}:
let
  vipInterfaces = lib.concatMapStrings (node: ''
    <instance_attributes id="${name}-vip-${node.name}">
      <rule id="${name}-vip-rule-${node.name}" score="INFINITY">
        <expression id="${name}-vip-node-${node.name}" attribute="#uname" operation="eq" value="${node.name}"/>
      </rule>
      <nvpair id="${name}-vip-nic-${node.name}" name="nic" value="${interfaces.${node.name}}"/>
    </instance_attributes>
  '') originNodes;
in
''
  <configuration>
    <resources>
      <group id="${name}-origin">
        <meta_attributes id="${name}-origin-meta">
          <nvpair id="${name}-origin-target" name="target-role" value="Stopped"/>
          <nvpair id="${name}-origin-stickiness" name="resource-stickiness" value="200"/>
        </meta_attributes>
        <primitive id="${name}-origin-health" class="systemd" type="${healthUnit}">
          <meta_attributes id="${name}-health-meta">
            <nvpair id="${name}-health-migration-threshold" name="migration-threshold" value="1"/>
            <nvpair id="${name}-health-failure-timeout" name="failure-timeout" value="60s"/>
          </meta_attributes>
          <operations>
            <op id="${name}-health-monitor" name="monitor" interval="5s" timeout="10s"/>
          </operations>
        </primitive>
        <primitive id="${name}-vip" class="ocf" provider="heartbeat" type="IPaddr2">
          <instance_attributes id="${name}-vip-address">
            <nvpair id="${name}-ip" name="ip" value="${vip}"/>
            <nvpair id="${name}-netmask" name="cidr_netmask" value="24"/>
          </instance_attributes>
          ${vipInterfaces}
          <operations>
            <op id="${name}-vip-monitor" name="monitor" interval="5s" timeout="10s"/>
          </operations>
        </primitive>
      </group>
    </resources>
    <constraints>
      <rsc_location id="${name}-${preferred.idSuffix}" rsc="${name}-origin" node="${preferred.node}" score="100"/>${
        lib.optionalString (excluded != null)
          "\n    <rsc_location id=\"${name}-${excluded.idSuffix}\" rsc=\"${name}-origin\" node=\"${excluded.node}\" score=\"-INFINITY\"/>"
      }
    </constraints>
  </configuration>
''
