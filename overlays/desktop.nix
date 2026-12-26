{ inputs }:

[
  inputs.nix-meltype.overlays.default

  (final: prev: {
    # MediaPipe opens background models with O_RDWR, which fails in the Nix store.
    # https://github.com/NixOS/nixpkgs/issues/543857
    discord = prev.discord.override {
      buildFHSEnv =
        args:
        final.buildFHSEnv (
          args
          // {
            extraPreBwrapCmds = (args.extraPreBwrapCmds or "") + ''
              discord_models="''${XDG_CACHE_HOME:-$HOME/.cache}/discord/mediapipe/${args.version}"
              ${final.coreutils}/bin/mkdir -p "$discord_models" || exit 1
              discord_model_mounts=()
              for model in ${args.passthru.unwrappedDiscord}/opt/Discord/modules/discord_voice/*.tflite; do
                writable_model="$discord_models/''${model##*/}"
                ${final.coreutils}/bin/install -m 600 "$model" "$writable_model" || exit 1
                discord_model_mounts+=(--bind "$writable_model" "$model")
              done
            '';
            # Keep module realpaths intact for Discord's native module boundary check.
            extraBwrapArgs = (args.extraBwrapArgs or [ ]) ++ [ ''"''${discord_model_mounts[@]}"'' ];
          }
        );
    };
  })
]
