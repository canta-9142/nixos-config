{
  boot.kernelModules = [ "nct6775" ];

  systemd.services.ryzen-fan3-fixed = {
    description = "Set fixed PWM output for the SBC cooling fan";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-modules-load.service" ];
    serviceConfig.Type = "oneshot";

    script = ''
      for hwmon in /sys/class/hwmon/hwmon*; do
        [[ -r "$hwmon/name" && "$(< "$hwmon/name")" == nct6797 ]] || continue

        previous_mode=$(cat "$hwmon/pwm3_enable")
        printf '1\n' > "$hwmon/pwm3_enable"
        if ! printf '80\n' > "$hwmon/pwm3"; then
          printf '%s\n' "$previous_mode" > "$hwmon/pwm3_enable"
          echo "Failed to set fan3 PWM output" >&2
          exit 1
        fi
        exit 0
      done

      echo "nct6797 hwmon device not found" >&2
      exit 1
    '';
  };
}
