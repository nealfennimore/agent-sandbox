# The sandbox interface and builders.
#
# agent-sandbox.nix builds its MITM proxy from its own source tree and
# exposes no override for it. The patch teaches that proxy to accept a
# port in an allowlist key ("host:port"). Upstream accepts port 443 for
# CONNECT and port 80 for plaintext only. See patches/proxy-ports.patch.
# A second patch adds path rules. An allowlist value can be an object
# with "methods" and "paths", and then the proxy allows only those
# paths on the domain. See patches/proxy-paths.patch.
# The patched tree keeps the same interface, so `default.nix` gives the
# same `mkSandbox` and `commonTools` as `agent-sandbox.lib.${system}`.
{
  lib,
  pkgs,
  agent-sandbox,
  domains,
}:
rec {
  sbxSrc = pkgs.applyPatches {
    name = "agent-sandbox-patched";
    src = agent-sandbox;
    patches = [
      ../patches/proxy-ports.patch
      # Path rules per domain. The patch applies on top of
      # proxy-ports.patch, so it must come after it in this list.
      ../patches/proxy-paths.patch
      # Upstream (v3 through v5.6.3) refuses to launch when a declared env expression
      # references an unset variable. This patch downgrades that to a
      # warning: the variable is skipped and the agent falls back to its
      # own stored credentials. See patches/unresolved-env-warn.patch.
      ../patches/unresolved-env-warn.patch
      # Upstream makes the proxy CA and its leaf certificates valid for
      # 24 hours, so a longer session gets TLS errors. This patch adds a
      # certValidityDays argument to mkSandbox, with a default of 30.
      # The patch applies on top of proxy-ports.patch and
      # proxy-paths.patch. See patches/proxy-cert-validity.patch.
      ../patches/proxy-cert-validity.patch
    ];
  };
  sbx = import sbxSrc { inherit pkgs; };

  # One entry of publishedPorts in its long form. A bare port number is
  # also accepted; bindAddr defaults here instead.
  publishedPortModule = {
    options = {
      port = lib.mkOption {
        type = lib.types.ints.between 1 65535;
        description = "TCP port forwarded into the sandbox. The number is the same on both sides.";
      };
      bindAddr = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1";
        description = "IPv4 address the forward listens on, outside the sandbox.";
      };
    };
  };

  # The object form of an allowedDomains value: a path rule. The proxy
  # allows only the listed paths on the domain. A final "*" segment
  # matches one or more further segments.
  pathPolicyModule = {
    options = {
      methods = lib.mkOption {
        type = with lib.types; either str (listOf str);
        default = "*";
        description = "\"*\" for all HTTP methods, or a list of HTTP methods.";
      };
      paths = lib.mkOption {
        type = with lib.types; nonEmptyListOf str;
        description = "Paths the proxy allows on the domain, for example \"/api/v1\" or \"/api/v1/*\".";
      };
    };
  };

  # Write an allowedDomains value for the proxy JSON. A submodule value
  # carries `_module`, which toJSON cannot convert, so keep only the two
  # options.
  allowlistValue =
    value: if builtins.isAttrs value then { inherit (value) methods paths; } else value;

  # Reduce either entry form to the long form, so a caller that acts on
  # the port and the address reads one shape. nix/vm.nix uses this to
  # build the qemu forwards.
  normalizePublishedPort =
    entry:
    if builtins.isInt entry then
      {
        port = entry;
        bindAddr = "127.0.0.1";
      }
    else
      {
        inherit (entry) port bindAddr;
      };

  # The user-facing sandbox interface, defined as a module so every
  # knob is a typed option with a default. An unknown or mistyped
  # attribute fails evaluation with the offending option path.
  # Semantics per option:
  #   - allowedDomains: replace wholesale, or `//`-merge onto the
  #     exported `agentDomains` default. The agent base domains are
  #     merged on top, unless includeBaseDomains = false.
  #   - extraPackages / extraR{w,o}{Dirs,Files}: lists appended
  #     onto the built-in defaults.
  #   - allowNix / allowUnixSockets / allowHeadlessBrowsers /
  #     allowedHostPorts / publishedPorts: passed to agent-sandbox.nix
  #     unchanged. See its README for the semantics of each.
  #   - certValidityDays: days the proxy certificates stay valid.
  #     See patches/proxy-cert-validity.patch.
  #   - extraEnv: attrset `//`-merged onto the default env (later
  #     keys win, so it can also override defaults).
  sandboxModule = agent: {
    # `pkg` is an accepted alias for `package`. The alias applies to
    # every user of this module: the host sandboxes and the VM
    # `sandbox` submodule.
    imports = [ (lib.mkAliasOptionModule [ "pkg" ] [ "package" ]) ];
    options = {
      package = lib.mkOption {
        type = lib.types.package;
        default = agent.package;
        description = "Agent package to wrap.";
      };
      allowedDomains = lib.mkOption {
        type =
          with lib.types;
          attrsOf (oneOf [
            str
            (listOf str)
            (submodule pathPolicyModule)
          ]);
        default = domains.agentDomains;
        description = "Host-origin allowlist. Per key: \"*\", a list of HTTP methods, or { methods; paths; } to allow only the listed paths.";
      };
      includeBaseDomains = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Merge the agent base domains (for example anthropic.com for Claude) on top of allowedDomains. The base domains win over a key in allowedDomains. Set to false to supply the complete allowlist in allowedDomains. If you set false, add the API host of the agent to allowedDomains, or the agent cannot reach its backend.";
      };
      allowNix = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Expose the host nix daemon socket and the whole nix store, and add pkgs.nix to PATH. Requires allowUnixSockets = true and a running nix-daemon. The microVM builders drop this option: the guest runs no nix daemon.";
      };
      allowUnixSockets = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Permit AF_UNIX sockets. The agent connects in directories it can read, and binds in directories it can write.";
      };
      allowHeadlessBrowsers = lib.mkOption {
        type =
          with lib.types;
          listOf (enum [
            "chromium"
            "firefox"
          ]);
        default = [ ];
        description = "Headless browser engines the sandbox accommodates. On Linux this requires allowUnixSockets = true. Put the browser and its driver in extraPackages.";
      };
      allowedHostPorts = lib.mkOption {
        type = with lib.types; nullOr (listOf (ints.between 1 65535));
        default = [ ];
        description = "Host-local TCP ports the sandbox can reach. null allows every host-local TCP port. In the microVM these are the guest's own ports, not the host's.";
      };
      publishedPorts = lib.mkOption {
        type = with lib.types; listOf (either (ints.between 1 65535) (submodule publishedPortModule));
        default = [ ];
        description = "TCP ports forwarded into the sandbox, so a service the agent runs is reachable from outside. An entry is a port number, which binds 127.0.0.1, or { port, bindAddr }.";
      };
      extraPackages = lib.mkOption {
        type = with lib.types; listOf package;
        default = [ ];
        description = "Packages appended onto agent-sandbox commonTools.";
      };
      extraRwDirs = lib.mkOption {
        type = with lib.types; listOf str;
        default = [ ];
        description = "Read/write directories appended onto the defaults.";
      };
      extraRoDirs = lib.mkOption {
        type = with lib.types; listOf str;
        default = [ ];
        description = "Read-only directories appended onto the defaults.";
      };
      extraRwFiles = lib.mkOption {
        type = with lib.types; listOf str;
        default = [ ];
        description = "Read/write files appended onto the defaults. Read/write applies to the sandbox binds on a host. The microVM version has no read/write file support: the file is copied into the guest at boot, and guest writes are lost at shutdown.";
      };
      extraRoFiles = lib.mkOption {
        type = with lib.types; listOf str;
        default = [ ];
        description = "Read-only files appended onto the defaults.";
      };
      certValidityDays = lib.mkOption {
        type = lib.types.ints.between 1 36500;
        default = 30;
        description = "Days that the proxy CA and its leaf certificates stay valid. The proxy makes a new CA for each session, so this value limits the length of one session.";
      };
      extraEnv = lib.mkOption {
        type = with lib.types; attrsOf str;
        default = { };
        description = "Environment merged onto the agent default env. Keys here win.";
      };
    };
  };

  # Build the wrapper from an agent descriptor and an evaluated
  # sandbox config (the submodule output, or evalSandbox below).
  buildSandbox =
    agent: cfg:
    sbx.mkSandbox {
      pkg = cfg.package;
      binName = agent.binName;
      outName = agent.binName;
      allowedPackages = sbx.commonTools ++ cfg.extraPackages;
      rwDirs = agent.rwDirs ++ cfg.extraRwDirs;
      rwFiles = (agent.rwFiles or [ ]) ++ cfg.extraRwFiles;
      roDirs = (agent.roDirs or [ ]) ++ cfg.extraRoDirs;
      roFiles = (agent.roFiles or [ ]) ++ cfg.extraRoFiles;
      env = agent.env // cfg.extraEnv;
      allowedDomains = lib.mapAttrs (_: allowlistValue) (
        cfg.allowedDomains // lib.optionalAttrs cfg.includeBaseDomains agent.baseDomains
      );
      inherit (cfg)
        allowNix
        allowUnixSockets
        allowHeadlessBrowsers
        allowedHostPorts
        publishedPorts
        certValidityDays
        ;
    };

  evalSandbox =
    agent: config:
    (lib.evalModules {
      modules = [
        (sandboxModule agent)
        config
      ];
    }).config;

  # The builder attaches `extend` and `sandboxConfig` to the wrapper, so
  # a downstream flake can add to a built sandbox without calling a
  # builder itself:
  #
  #   agentbox.packages.${system}.claude.extend {
  #     extraPackages = [ pkgs.cargo ];
  #     allowedDomains."crates.io" = "*";
  #   }
  #
  # `extend` evaluates everything again, with the extra module imported
  # next to the base module, so the module system does the merging:
  # lists concatenate and attrsets merge per key. The result carries
  # `extend` again, so the calls chain.
  #
  # The attributes live in `passthru`, which a later `overrideAttrs`
  # keeps. `buildSpec` travels with them: agent-sandbox.nix attaches it
  # with `//` after `runCommand`, and `overrideAttrs` rebuilds the
  # derivation from its own arguments, which drops it.
  mkAgentSandbox =
    agent: config:
    let
      drv = buildSandbox agent (evalSandbox agent config);
    in
    drv.overrideAttrs (prev: {
      passthru = (prev.passthru or { }) // {
        inherit (drv) buildSpec;
        sandboxConfig = config;
        extend =
          extra:
          mkAgentSandbox agent {
            imports = [
              config
              extra
            ];
          };
      };
    });
}
