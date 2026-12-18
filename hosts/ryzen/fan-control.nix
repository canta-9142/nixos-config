{
  boot.kernelModules = [ "nct6775" ];

  systemd.services.ryzen-fan3-curve = {
    description = "Set low-temperature fan curve for the SBC cooling fan";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-modules-load.service" ];
    serviceConfig.Type = "oneshot";

    script = ''
      for hwmon in /sys/class/hwmon/hwmon*; do
        [[ -r "$hwmon/name" && "$(< "$hwmon/name")" == nct6797 ]] || continue

        if [[ "$(< "$hwmon/pwm3_enable")" != 5 ||
              "$(< "$hwmon/pwm3_auto_point1_temp")" != 25000 ||
              "$(< "$hwmon/pwm3_auto_point2_temp")" != 35000 ]]; then
          echo "Unexpected fan3 mode or temperature points" >&2
          exit 1
        fi

        printf '80\n' > "$hwmon/pwm3_auto_point1_pwm"
        printf '80\n' > "$hwmon/pwm3_auto_point2_pwm"
        exit 0
      done

      echo "nct6797 hwmon device not found" >&2
      exit 1
    '';
  };
}
