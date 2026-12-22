{
  config,
  options,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.age;
  verbosityLevel =
    {
      quiet = 0;
      summary = 1;
      progress = 2;
      detailed = 3;
    }
    .${cfg.verbosity};

  isDarwin = lib.attrsets.hasAttrByPath [ "environment" "darwinConfig" ] options;

  mapListOrAttrs = f: x: if builtins.isList x then map f x else lib.mapAttrs (_: f) x;
  mapListOrAttrsToList = f: x: if builtins.isList x then map f x else lib.mapAttrsToList (_: f) x;

  # Subdirectory NAMES inside a generation, not paths. `age.ageMountPoint` is the
  # path; secrets and templates each get their own directory under a generation
  # so `age.secretsDir` and `age.templateDir` can be two independent symlinks
  # into the same atomically-created generation.
  secretsSubdir = "secrets";
  templatesSubdir = "templates";

  ageBin = config.age.ageBin;

  users = config.users.users;

  sysusersEnabled =
    if isDarwin then
      false
    else
      options.systemd ? sysusers
      && (
        config.systemd.sysusers.enable || (options.services ? userborn && config.services.userborn.enable)
      );

  mountCommand =
    if isDarwin then
      ''
        if ! diskutil info "${cfg.ageMountPoint}" &> /dev/null; then
            num_sectors=1048576
            dev=$(hdiutil attach -nomount ram://"$num_sectors" | sed 's/[[:space:]]*$//')
            newfs_hfs -v agenix "$dev"
            mount -t hfs -o nobrowse,nodev,nosuid,-m=0751 "$dev" "${cfg.ageMountPoint}"
        fi
      ''
    else if
      # tmpfs in containers may not support turning off swap: "Turning off swap in unprivileged
      # tmpfs mounts unsupported"
      # https://github.com/ryantm/agenix/issues/455
      !(config ? boot && config.boot ? isContainer && config.boot.isContainer)
      # tmpfs supports noswap from kernel 6.4
      && lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.4.0"
    then
      ''
        grep -q "${cfg.ageMountPoint} tmpfs" /proc/mounts ||
          mount -t tmpfs none "${cfg.ageMountPoint}" -o nodev,nosuid,mode=0751,noswap
      ''
    else
      ''
        grep -q "${cfg.ageMountPoint} ramfs" /proc/mounts ||
          mount -t ramfs none "${cfg.ageMountPoint}" -o nodev,nosuid,mode=0751
      '';

  # `secretsDir` points at <gen>/secrets, so the generation number is one level
  # further up than upstream's layout. The numeric guard matters: on a first
  # activation the symlink does not exist, `readlink` fails, and `basename
  # "$(dirname "")"` yields "." rather than a number -- which would then be used
  # in arithmetic.
  currentGeneration = ''
    _agenix_generation="$(basename "$(dirname "$(readlink "${cfg.secretsDir}")")" || echo 0)"
    if ! [[ "$_agenix_generation" =~ ^[0-9]+$ ]]; then
      _agenix_generation=0
    fi
  '';

  newGeneration = ''
    ${currentGeneration}
    (( ++_agenix_generation ))
    ${optionalString (
      verbosityLevel >= 2
    ) ''echo "[agenix] creating new generation in ${cfg.ageMountPoint}/$_agenix_generation"''}
    mkdir -p "${cfg.ageMountPoint}"
    chmod 0751 "${cfg.ageMountPoint}"
    ${mountCommand}
    mkdir -p "${cfg.ageMountPoint}/$_agenix_generation"
    chmod 0751 "${cfg.ageMountPoint}/$_agenix_generation"
    mkdir -p "${cfg.ageMountPoint}/$_agenix_generation/${secretsSubdir}"
    mkdir -p "${cfg.ageMountPoint}/$_agenix_generation/${templatesSubdir}"
    mkdir -p "$(dirname "${cfg.secretsDir}")"
    mkdir -p "$(dirname "${cfg.templateDir}")"
  '';

  chownGroup = if isDarwin then "admin" else "keys";
  # chown the mountpoint and the current generation to the keys group
  # instead of leaving it root:root.
  chownMountPoint = ''
    chown :${chownGroup} "${cfg.ageMountPoint}" "${cfg.ageMountPoint}/$_agenix_generation"
  '';

  # The agenix managed directory a secret or template is exposed through, and
  # the subdirectory of that directory inside a generation.
  targetDir =
    secretType: toString (if secretType.type == "template" then cfg.templateDir else cfg.secretsDir);
  subdirOf = secretType: if secretType.type == "template" then templatesSubdir else secretsSubdir;

  # Whether path points inside the agenix managed directory. That directory is
  # itself a symlink which only points at the new generation once everything is
  # installed, so such files cannot be written to path directly: they would land
  # in the previous generation and be removed together with it. They are created
  # in the new generation instead, keeping any nested folders of path.
  inTargetDir = secretType: hasPrefix "${targetDir secretType}/" secretType.path;

  # Location of the file inside a generation, relative to its subdirectory.
  generationPath =
    secretType:
    if inTargetDir secretType then
      removePrefix "${targetDir secretType}/" secretType.path
    else
      secretType.name;

  setTruePath = secretType: ''
    ${
      if secretType.symlink || inTargetDir secretType then
        ''
          _truePath="${cfg.ageMountPoint}/$_agenix_generation/${subdirOf secretType}/${
            generationPath secretType
          }"
          _livePath="${targetDir secretType}/${generationPath secretType}"
        ''
      else
        ''
          _truePath="${secretType.path}"
          _livePath="$_truePath"
        ''
    }
  '';

  # Files outside of the managed directory are symlinked into place. Files
  # inside it are already reachable through the directory symlink itself.
  linkToPath =
    secretType:
    optionalString (secretType.symlink && !inTargetDir secretType) ''
      mkdir -p "$(dirname "${secretType.path}")"
      ln -sfT "${targetDir secretType}/${secretType.name}" "${secretType.path}"
    '';

  # The prologue both secrets and templates need: where the file goes, a temp
  # file beside it, and the readable identities.
  setupStart = secretType: ''
    ${setTruePath secretType}
    ${optionalString (
      verbosityLevel >= 3
    ) ''echo "setting up ${secretType.type} '${secretType.name}' at '$_truePath'..."''}
    TMP_FILE="$_truePath.tmp"
    IDENTITIES=()
    for identity in ${toString cfg.identityPaths}; do
      test -r "$identity" || continue
      test -s "$identity" || continue
      IDENTITIES+=(-i)
      IDENTITIES+=("$identity")
    done

    test "''${#IDENTITIES[@]}" -eq 0 && echo "[agenix] WARNING: no readable identities found!" >&2

    mkdir -p "$(dirname "$_truePath")"
  '';

  # Units to restart when a file's contents changed. Recorded into shell arrays
  # during install and acted on by `restartUnits` after chowning, so a unit is
  # not restarted before its secret is readable by the right user.
  recordRestarts = secretType: ''
    ${concatStringsSep "\n" (map (unit: "UNITS_TO_RESTART+=('${unit}')") secretType.restartUnits)}
    ${concatStringsSep "\n" (
      map (unit: "USER_UNITS_TO_RESTART+=('${secretType.owner}:${unit}')") secretType.restartUserUnits
    )}
  '';

  # `cmp` against the live file (the managed directory still points at the
  # previous generation), so an unchanged secret restarts nothing.
  ifChanged = secretType: ''
    if [ -f "$_livePath" ]; then
      if ${pkgs.diffutils}/bin/cmp -s "$_livePath" "$TMP_FILE"; then
        :
      else
        ${optionalString (verbosityLevel >= 3) ''echo "${secretType.type} ${secretType.name} changed."''}
        ${recordRestarts secretType}
      fi
    else
      ${optionalString (verbosityLevel >= 3) ''echo "${secretType.type} ${secretType.name} is new."''}
      ${recordRestarts secretType}
    fi
  '';

  installSecret = secretType: ''
    ${setupStart secretType}
    ${optionalString (
      verbosityLevel >= 3
    ) ''echo "decrypting '${secretType.file}' to '$_truePath'..."''}
    (
      umask u=r,g=,o=
      test -f "${secretType.file}" || echo '[agenix] WARNING: encrypted file ${secretType.file} does not exist!' >&2
      test -d "$(dirname "$TMP_FILE")" || echo "[agenix] WARNING: $(dirname "$TMP_FILE") does not exist!" >&2
      LANG=${
        config.i18n.defaultLocale or "C"
      } ${ageBin} --decrypt "''${IDENTITIES[@]}" -o "$TMP_FILE" "${secretType.file}"
    )

    ${ifChanged secretType}

    chmod ${secretType.mode} "$TMP_FILE"
    mv -f "$TMP_FILE" "$_truePath"

    ${linkToPath secretType}
  '';

  installTemplate = templateType: ''
    ${setupStart templateType}
    ${optionalString (
      verbosityLevel >= 3
    ) ''echo "generating template '${templateType.name}' to '$_truePath'..."''}
    cp ${templateType.file} "$TMP_FILE"

    ${builtins.concatStringsSep "\n" (
      lib.flip mapListOrAttrsToList templateType.placeholderMap (dep: ''
        ${optionalString (
          verbosityLevel >= 3
        ) ''echo "replacing placeholder ${dep.placeholder} in ${templateType.name}..."''}
        test -f "${dep.file}" || echo "[agenix] WARNING: dependency file ${dep.file} does not exist!" >&2

        _secret=$(${ageBin} --decrypt "''${IDENTITIES[@]}" ${lib.escapeShellArg dep.file})
        _secret="''${_secret//\\/\\\\}"
        _secret="''${_secret//|/\\|}"
        _secret="''${_secret//&/\\&}"
        _secret="''${_secret//$'\n'/\\n}"
        ${pkgs.gnused}/bin/sed -i.bak "s|${dep.placeholder}|''${_secret}|g" "$TMP_FILE"
        rm -f "$TMP_FILE.bak"
      '')
    )}

    ${ifChanged templateType}

    chmod ${templateType.mode} "$TMP_FILE"
    mv -f "$TMP_FILE" "$_truePath"

    ${linkToPath templateType}
  '';

  testIdentities = map (path: ''
    test -f ${path} || echo '[agenix] WARNING: config.age.identityPaths entry ${path} not present!' >&2
  '') cfg.identityPaths;

  cleanupAndLink = ''
    ${currentGeneration}
    (( ++_agenix_generation ))
    ${optionalString (verbosityLevel >= 2)
      ''echo "[agenix] symlinking new secrets to ${cfg.secretsDir} (generation $_agenix_generation)..."''
    }
    ln -sfT "${cfg.ageMountPoint}/$_agenix_generation/${secretsSubdir}" "${cfg.secretsDir}"
    ${optionalString (verbosityLevel >= 2)
      ''echo "[agenix] symlinking new templates to ${cfg.templateDir} (generation $_agenix_generation)..."''
    }
    ln -sfT "${cfg.ageMountPoint}/$_agenix_generation/${templatesSubdir}" "${cfg.templateDir}"

    (( _agenix_generation > 1 )) && {
    ${optionalString (
      verbosityLevel >= 2
    ) ''echo "[agenix] removing old secrets (generation $(( _agenix_generation - 1 )))..."''}
    rm -rf "${cfg.ageMountPoint}/$(( _agenix_generation - 1 ))"
    }
  '';

  enabledSecrets = lib.filter (secret: secret.enable) (builtins.attrValues cfg.secrets);
  enabledTemplates = lib.filter (template: template.enable) (builtins.attrValues cfg.templates);

  restartUnitsFile = "/run/agenix-restart-units";
  restartUserUnitsFile = "/run/agenix-restart-user-units";

  installSecrets = builtins.concatStringsSep "\n" (
    (optional (verbosityLevel >= 1) "echo '[agenix] decrypting secrets...'")
    ++ [
      "UNITS_TO_RESTART=()"
      "USER_UNITS_TO_RESTART=()"
    ]
    ++ testIdentities
    ++ (map installSecret enabledSecrets)
    ++ (map installTemplate enabledTemplates)
    ++ [
      cleanupAndLink
      # Recorded here, acted on by `restartUnits` once chowning has run. A file
      # rather than a shell variable because install and chown are separate
      # units under sysusers, so the two scripts share no environment.
      ''
        rm -f ${restartUnitsFile} ${restartUserUnitsFile}
        if [ "''${#UNITS_TO_RESTART[@]}" -ne 0 ]; then
          printf "%s\n" "''${UNITS_TO_RESTART[@]}" | sort -u > ${restartUnitsFile}
        fi
        if [ "''${#USER_UNITS_TO_RESTART[@]}" -ne 0 ]; then
          printf "%s\n" "''${USER_UNITS_TO_RESTART[@]}" | sort -u > ${restartUserUnitsFile}
        fi
      ''
    ]
  );

  chownSecret = secretType: ''
    ${setTruePath secretType}
    chown ${secretType.owner}:${secretType.group} "$_truePath"
  '';

  chownSecrets = builtins.concatStringsSep "\n" (
    (optional (verbosityLevel >= 2) "echo '[agenix] chowning...'")
    ++ [ chownMountPoint ]
    ++ (map chownSecret enabledSecrets)
    ++ (map chownSecret enabledTemplates)
  );

  # On the activation path the units go to switch-to-configuration, which
  # restarts them after daemon-reload alongside its own; at boot nothing runs yet.
  restartUnits = viaSwitch: ''
    if [ -s ${restartUnitsFile} ]; then
      mapfile -t UNITS < ${restartUnitsFile}
      rm -f ${restartUnitsFile}
      ${optionalString (verbosityLevel >= 1) ''echo "[agenix] restarting units: ''${UNITS[*]}"''}
      ${
        if isDarwin then
          ''
            for unit in "''${UNITS[@]}"; do
              launchctl kickstart -k "system/$unit"
            done
          ''
        else
          if viaSwitch then
            ''
              case "''${NIXOS_ACTION:-}" in
                switch | test)
                  mkdir -p /run/nixos
                  for unit in "''${UNITS[@]}"; do
                    ${pkgs.systemd}/bin/systemctl is-active --quiet "$unit" \
                      && echo "$unit" >> /run/nixos/activation-restart-list
                  done
                  ;;
              esac
            ''
          else
            ''
              ${pkgs.systemd}/bin/systemctl try-restart "''${UNITS[@]}"
            ''
      }
    fi
    if [ -s ${restartUserUnitsFile} ]; then
      mapfile -t USER_UNITS < ${restartUserUnitsFile}
      rm -f ${restartUserUnitsFile}
      ${optionalString (verbosityLevel >= 1) ''echo "[agenix] restarting user units: ''${USER_UNITS[*]}"''}
      for entry in "''${USER_UNITS[@]}"; do
        user="''${entry%%:*}"
        unit="''${entry#*:}"
        ${
          if isDarwin then
            ''
              launchctl kickstart -k "gui/$(id -u "$user")/$unit"
            ''
          else
            ''
              ${pkgs.systemd}/bin/systemctl --user -M "$user@" try-restart "$unit"
            ''
        }
      done
    fi
  '';

  # Options shared by a secret and a template: everything about WHERE the file
  # lands and WHO may read it, which is identical for both.
  commonOptions = config: {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = "Whether to install this file.";
    };
    name = mkOption {
      type = types.str;
      default = config._module.args.name;
      defaultText = literalExpression "config._module.args.name";
      description = ''
        Name of the file used in {option}`age.secretsDir` or {option}`age.templateDir`
      '';
    };
    mode = mkOption {
      type = types.str;
      default = "0400";
      description = ''
        Permissions mode of the installed file in a format understood by chmod.
      '';
    };
    owner = mkOption {
      type = types.str;
      default = "0";
      description = ''
        User of the installed file.
      '';
    };
    group = mkOption {
      type = types.str;
      default = (findFirst (u: u.name == config.owner) { } (attrValues users)).group or "0";
      defaultText = literalExpression ''
        (findFirst (u: u.name == config.owner) { } (attrValues users)).group or "0"
      '';
      description = ''
        Group of the installed file.
      '';
    };
    restartUnits = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = ''
        List of units to restart when this file's contents change. Compared with
        `cmp` against the previous generation, so an unchanged file restarts
        nothing.
      '';
    };
    restartUserUnits = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = ''
        List of user units of `owner` to restart when this file's contents change.
      '';
    };
  };

  secretType = types.submodule (
    { config, ... }:
    {
      options = commonOptions config // {
        type = mkOption {
          type = types.enum [ "secret" ];
          readOnly = true;
          internal = true;
          default = "secret";
        };
        file = mkOption {
          type = types.path;
          description = ''
            Age file the secret is loaded from.
          '';
        };
        path = mkOption {
          type = types.str;
          default = "${cfg.secretsDir}/${config.name}";
          defaultText = literalExpression ''
            "''${cfg.secretsDir}/''${config.name}"
          '';
          description = ''
            Path where the decrypted secret is installed.
          '';
        };
        symlink = mkEnableOption "symlinking secrets to their destination" // {
          default = true;
        };
      };
    }
  );

  templateType = types.submodule (
    { config, ... }:
    {
      options = commonOptions config // {
        type = mkOption {
          type = types.enum [ "template" ];
          readOnly = true;
          internal = true;
          default = "template";
        };
        dependencies = mkOption {
          type =
            with types;
            oneOf [
              (listOf unspecified)
              (attrsOf unspecified)
            ];
          example = literalExpression "[ config.age.secrets.basicAuthPw1 nixosConfigurations.machine2.config.age.secrets.basicAuthPw ]";
          default = [ ];
          description = ''
            Other secrets on which this template depends. This guarantees that in the final
            `agenix generate` script, all dependencies will be generated before
            this secret is generated, allowing you use their outputs via the passed `decrypt` function.

            The given dependencies will be passed to the defined `script` via the `deps` parameter,
            which will be a list or attrset of their true source locations (`rekeyFile`).

            This should refer only to secret definitions from `config.age.secrets` that
            have a generator. This is useful if you want to create derived secrets,
            such as generating a .htpasswd file from several basic auth passwords.

            You may refer to age secrets of other nixos hosts as long as all hosts
            are rekeyed via the same flake.
          '';
        };
        content = mkOption {
          type = types.functionTo (types.str);
          description = ''
            Function producing the template's text. Called with `pkgs`, `lib` and
            `placeholders` -- the last being a list or attrset, matching the shape
            of `dependencies`, of opaque markers replaced at activation time by
            each dependency's decrypted plaintext.
          '';
        };
        path = mkOption {
          type = types.str;
          default = "${cfg.templateDir}/${config.name}";
          description = "The path where the generated file will be written to.";
        };
        placeholderMap = mkOption {
          type = types.attrsOf types.attrs;
          default = mapListOrAttrs (
            dep:
            dep
            // {
              placeholder = "<AGE_PLACEHOLDER:${builtins.hashString "sha256" dep.name}:${
                builtins.hashString "sha256" (toString dep.file)
              }:>";
            }
          ) config.dependencies;
          internal = true;
          readOnly = true;
          description = ''
            Placeholders to be used in the content script. Each placeholder key will be
            replaced by its corresponding value in the final generated secret content.
          '';
        };
        file = mkOption {
          type = types.path;
          readOnly = true;
          internal = true;
          default = "${pkgs.writeTextFile {
            name = "agenix-template-${config.name}-content";
            text = config.content {
              pkgs = pkgs;
              lib = lib;
              placeholders = mapListOrAttrs (dep: dep.placeholder) config.placeholderMap;
            };
          }}";
          defaultText = literalExpression ''
            pkgs.writeTextFile {
              name = "agenix-template-''${config.name}-content";
              text = config.content { inherit pkgs lib; placeholders = ...; };
            }
          '';
          description = "The rendered template, with placeholders still in it.";
        };
        symlink = mkEnableOption "symlinking templates to their destination" // {
          default = true;
        };
      };
    }
  );
in
{
  imports = [
    (mkRenamedOptionModule [ "age" "sshKeyPaths" ] [ "age" "identityPaths" ])
    # `secretsMountPoint` became `ageMountPoint` when generations gained
    # per-kind subdirectories: the path now holds secrets AND templates, so a
    # name saying "secrets" describes one of its two children. Renamed rather
    # than dropped, so a config still setting the old name is pointed at the new
    # one instead of silently having no effect.
    (mkRenamedOptionModule [ "age" "secretsMountPoint" ] [ "age" "ageMountPoint" ])
  ];

  options.age = {
    enable = mkEnableOption "agenix" // {
      default = enabledSecrets != [ ] || enabledTemplates != [ ];
      defaultText = literalExpression "enabledSecrets != [ ] || enabledTemplates != [ ]";
    };

    ageBin = mkOption {
      type = types.str;
      default = "${pkgs.age}/bin/age";
      defaultText = literalExpression ''
        "''${pkgs.age}/bin/age"
      '';
      description = ''
        The age executable to use.
      '';
    };
    verbosity = mkOption {
      type = types.enum [
        "quiet"
        "summary"
        "progress"
        "detailed"
      ];
      default = "detailed";
      description = ''
        Verbosity of agenix activation messages. "quiet" hides routine messages,
        "summary" prints a summary, "progress" also prints installation steps,
        and "detailed" also prints one line per secret. Warnings and errors are always shown.
        This does not affect the agenix command-line tool or other rebuild output.
      '';
    };
    secrets = mkOption {
      type = types.attrsOf secretType;
      default = { };
      description = ''
        Attrset of secrets.
      '';
    };
    templates = mkOption {
      type = types.attrsOf templateType;
      default = { };
      description = ''
        Attrset of age secret templates to be generated.
      '';
    };
    secretsDir = mkOption {
      type = types.path;
      default = "/run/agenix/secrets";
      description = ''
        Folder where secrets are symlinked to
      '';
    };
    templateDir = mkOption {
      type = types.path;
      default = "/run/agenix/templates";
      description = ''
        Folder where rendered templates are symlinked to
      '';
    };
    ageMountPoint = mkOption {
      type =
        types.addCheck types.str (
          s:
          (builtins.match "[ \t\n]*" s) == null # non-empty
          && (builtins.match ".+/" s) == null
        ) # without trailing slash
        // {
          description = "${types.str.description} (with check: non-empty without trailing slash)";
        };
      default = "/run/agenix.d";
      description = ''
        Where secrets and templates are created before they are symlinked to
        {option}`age.secretsDir` and {option}`age.templateDir`
      '';
    };
    identityPaths = mkOption {
      type = types.listOf types.path;
      default =
        if isDarwin then
          [
            "/etc/ssh/ssh_host_ed25519_key"
            "/etc/ssh/ssh_host_rsa_key"
          ]
        else if (config.services.openssh.enable or false) then
          map (e: e.path) (
            lib.filter (e: e.type == "rsa" || e.type == "ed25519") config.services.openssh.hostKeys
          )
        else
          [ ];
      defaultText = literalExpression ''
        if isDarwin
        then [
          "/etc/ssh/ssh_host_ed25519_key"
          "/etc/ssh/ssh_host_rsa_key"
        ]
        else if (config.services.openssh.enable or false)
        then map (e: e.path) (lib.filter (e: e.type == "rsa" || e.type == "ed25519") config.services.openssh.hostKeys)
        else [];
      '';
      description = ''
        Path to SSH keys to be used as identities in age decryption.
      '';
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      assertions = [
        {
          assertion = cfg.identityPaths != [ ];
          message = "age.identityPaths must be set, for example by enabling openssh.";
        }
      ];
    }
    (optionalAttrs (!isDarwin) {
      # When using sysusers we no longer be started as an activation script
      # because those are started in initrd while sysusers is started later.
      systemd.services.agenix-install-secrets = mkIf sysusersEnabled {
        wantedBy = [ "sysinit.target" ];
        # So user passwords can be encrypted.
        before = [ "systemd-sysusers.service" ];
        unitConfig.DefaultDependencies = "no";

        path = [
          pkgs.mount
          pkgs.diffutils
          pkgs.gnused
        ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "agenix-install" (concatLines [
            newGeneration
            installSecrets
            # Don't fail the systemd unit if our script ended with a failing test.
            "true"
          ]);
          RemainAfterExit = true;
        };
      };

      systemd.services.agenix-chown = mkIf sysusersEnabled {
        wantedBy = [ "sysinit.target" ];
        # Change ownership and group after users and groups are made.
        # (And after secrets are created, just in case systemd-sysusers.service is disabled.)
        after = [
          "systemd-sysusers.service"
          "agenix-install-secrets.service"
        ];
        # We should get restarted when agenix-install-secrets is (to chown the new secrets).
        requires = [ "agenix-install-secrets.service" ];
        unitConfig.DefaultDependencies = "no";

        path = [ pkgs.systemd ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "agenix-chown" (concatLines [
            currentGeneration
            chownSecrets
            # AFTER chowning, never before: a unit restarted while its secret is
            # still root-owned reads nothing and the restart is wasted.
            (restartUnits false)
            # Don't fail the systemd unit if our script ended with a failing test.
            "true"
          ]);
          RemainAfterExit = true;
        };
      };

      # Create a new directory full of secrets for symlinking (this helps
      # ensure removed secrets are actually removed, or at least become
      # invalid symlinks).
      system.activationScripts = mkIf (!sysusersEnabled) {
        agenixNewGeneration = {
          text = newGeneration;
          deps = [
            "specialfs"
          ];
        };

        agenixInstall = {
          text = installSecrets;
          deps = [
            "agenixNewGeneration"
            "specialfs"
          ];
        };

        # So user passwords can be encrypted.
        users.deps = [ "agenixInstall" ];

        # Change ownership and group after users and groups are made.
        agenixChown = {
          text = chownSecrets;
          deps = [
            "users"
            "groups"
          ];
        };

        agenixRestart = {
          text = restartUnits true;
          deps = [ "agenixChown" ];
        };

        # So other activation scripts can depend on agenix being done.
        agenix = {
          text = "";
          deps = [ "agenixRestart" ];
        };
      };
    })

    (optionalAttrs isDarwin {
      launchd.daemons.activate-agenix = {
        script = ''
          set -e
          set -o pipefail
          export PATH="${pkgs.gnused}/bin:${pkgs.gnugrep}/bin:${pkgs.coreutils}/bin:${pkgs.diffutils}/bin:@out@/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin"
          ${newGeneration}
          ${installSecrets}
          ${chownSecrets}
          ${restartUnits false}
          exit 0
        '';
        serviceConfig = {
          RunAtLoad = true;
          KeepAlive.SuccessfulExit = false;
        };
      };
    })
  ]);
}
