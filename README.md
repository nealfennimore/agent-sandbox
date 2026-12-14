# agent-sandbox flake

Sandboxed [Claude Code](https://docs.claude.com/en/docs/claude-code),
[OpenCode](https://github.com/numtide/llm-agents.nix),
[Codex](https://github.com/openai/codex), and
[Antigravity CLI](https://antigravity.google/product/antigravity-cli), wrapped
with [`agent-sandbox.nix`](https://github.com/archie-judd/agent-sandbox.nix).

Network egress is restricted to an explicit per-domain / per-method allowlist,
enforced by a private netns (pasta) + nftables + a MITM filtering proxy.
Everything not in the allowlist is dropped.

## Layout

| File | Contents |
| --- | --- |
| `flake.nix` | Inputs and output wiring only |
| `nix/domains.nix` | Domain allowlists |
| `nix/agents.nix` | Per-agent descriptors (package, dirs, env, domains) |
| `nix/sandbox.nix` | Sandbox interface (module) and builders |
| `nix/vm.nix` | MicroVM interface (module) and builder |
| `nix/guest.nix` | NixOS configuration for the VM guest |
| `nix/tests.nix` | The flake checks |
| `overlays/` | Vendored agent packages, and the overlay that puts them in `pkgs` |
| `.github/workflows/checks.yml` | The flake checks, on every push and pull request |
| `.github/workflows/update-overlays.yml` | Daily manifest update, checks, and pull request |

## Standalone use

```sh
nix develop .#claude      # dev shell with `claude` on PATH
nix develop .#opencode    # dev shell with `opencode` on PATH
nix develop .#codex       # dev shell with `codex` on PATH
nix develop .#antigravity # dev shell with `agy` on PATH
nix develop               # all four

# or run the package directly
nix run .#claude
```

## Agent packages

The agents come from `overlays/`, not from the nixpkgs pin in
`flake.lock`. Each agent has a directory with three files:

| File | Contents |
| --- | --- |
| `manifest.json` | The pinned release: version, and the asset and checksum of each platform |
| `package.nix` | The package that installs that release |
| `update.sh` | The script that rewrites `manifest.json` to a newer release |

The packages install upstream release binaries. A new agent version
needs a new manifest and no new hash. `overlays/default.nix` puts the
four packages in `pkgs` as `claude-code`, `opencode`, `codex` and
`antigravity-cli`. The flake applies that overlay to its own nixpkgs, so
`nix/agents.nix` gets the vendored packages.

`claude-code` and `antigravity-cli` are unfree, so the flake sets
`config.allowUnfree = true`. The `antigravity-cli` package installs the
GitHub release assets, because that release API reports a checksum for
each asset. nixpkgs installs the storage.googleapis.com archives, whose
hashes need a download.

### Update one agent

Run the script next to the manifest, then rebuild:

```sh
./overlays/claude-code/update.sh        # the latest release
./overlays/codex/update.sh 0.171.0      # a given release
nix flake check -L                      # verify the new manifest
```

The download hosts are not reachable from inside the sandbox. Run the
scripts outside it. A daily GitHub Actions workflow runs the same
scripts. See "Checks" below.

### Override an agent version from another flake

The vendored package is a default, not a fixed choice. Three overrides
are available, from the smallest to the largest.

Replace the package for one sandbox. Pass `package` to a builder or to
`extend`:

```nix
agentbox.packages.${system}.claude.extend {
  package = pkgs.claude-code;   # from your own nixpkgs
}
```

Keep the packaging of this flake and track another release. Override the
`manifest` argument:

```nix
agentbox.packages.${system}.claude.extend {
  package = agentbox.lib.${system}.agentPackages.claude-code.override {
    manifest = nixpkgs.lib.importJSON ./claude-code-manifest.json;
  };
}
```

Replace the packages everywhere. Apply `overlays.default` to your own
nixpkgs, and add your own overlay after it:

```nix
pkgs = import nixpkgs {
  inherit system;
  config.allowUnfree = true;
  overlays = [
    agentbox.overlays.default
    (final: prev: {
      claude-code = prev.claude-code.override {
        manifest = final.lib.importJSON ./claude-code-manifest.json;
      };
    })
  ];
};
```

The builders in `agentbox.lib.${system}` use the nixpkgs of this flake.
Your own overlay does not reach them. To change what a builder wraps,
pass the package as `package`.

`package` is a scalar option. Define it in one module only, or the
module system reports a conflict. See "Extending a built sandbox".

## MicroVM variants

Each sandboxed agent is also available as a qemu microVM, built with
[microvm.nix](https://github.com/microvm-nix/microvm.nix). The sandbox wrapper
runs inside the guest, so the egress allowlist still applies. The VM adds a
hardware isolation boundary on top of the namespace sandbox.

```sh
cd ~/my-project
nix run /path/to/this-flake#claude-vm      # or #opencode-vm, #codex-vm,
                                           # #antigravity-vm
```

The dev shells also put a launcher for each VM on the PATH:

```sh
nix develop .#claude      # provides `claude` and `claude-vm`
cd ~/my-project
claude-vm                 # boots the VM from the current directory
```

The default shell (`nix develop`) provides all four launchers: `claude-vm`,
`opencode-vm`, `codex-vm`, and `antigravity-vm`. The launchers exist only on
Linux systems.

The runner boots a minimal NixOS guest and attaches your terminal to its
serial console. The guest logs in automatically as `root`, prints any
share warnings, and launches the agent directly in `/workspace`. When
the agent exits, the VM powers off and you are back on the host. To stop
a wedged VM, press `Ctrl-a x` on the serial console, or kill the
`microvm` process. There is no host control socket (see below).

- The launch directory is shared read-write at `/workspace` in the guest.
- Every directory and file that the sandbox declares (the agent defaults
  plus the `extra*` options) is also shared from the host. See
  "Sandbox paths inside the VM" below. An agent login on the host (for
  example `$HOME/.claude`) is therefore visible inside the guest, and a
  login made inside the guest persists back to the host.
- The guest home is ephemeral. Durable state lives in the shared
  sandbox directories on the host.
- Host environment variables do not cross the VM boundary. The shared
  sandbox directories carry the login state instead.

### Sandbox paths inside the VM

The sandbox inside the guest binds the same paths as a sandbox on the
host, so those paths must exist in the guest. The VM builders collect
them at build time — agent defaults plus `extraRwDirs`, `extraRoDirs`,
`extraRwFiles`, `extraRoFiles` — and share them from the host:

- A directory mounts at its translated guest path (`$HOME/...` maps to
  `/root/...`), read-write for the rw set and read-only for the ro
  set. Missing host directories are created before the VM starts.
- A file cannot be shared over 9p individually. Its parent directory is
  staged read-only under `/run/agent-sandbox` and the file is copied
  into place at boot. The VM version therefore has no read/write
  files: an `rwFiles` entry degrades to a read-only snapshot, guest
  writes to it are lost at shutdown, and evaluation prints a warning
  when a VM declares one. Do not declare a file directly under
  `$HOME`: that stages your whole home directory read-only in the guest.
- Only absolute paths and `$HOME`-prefixed paths are supported. Other
  shell variables in a path fail the build.
- The guest agent runs as `root`. With an unprivileged qemu, 9p
  presents the launching user's files as root inside the guest, and
  only guest root passes the client-side permission checks on them.
  The inverse mapping holds for writes: guest writes execute host-side
  as the user that launched the VM, so host files keep your ownership.
  Expect `ls` inside the guest to show `root` for your files — that is
  the mapping, not a real ownership change on the host.
- The agent command in the guest is a shim that starts the sandbox in
  a user namespace with root mapped to an unprivileged uid. The
  network sandbox (pasta) refuses to run as root. File access still
  uses the real root credentials, so the shares stay accessible.
- A `$HOME` that contains spaces is not supported by the runtime share
  attachment.
- If a share fails to attach, the guest boots anyway (`nofail`) and
  prints a warning at login instead. A missing declared path degrades
  to "no data", never to "wrong data".

Recorded tradeoffs:

- The 9p shares use `security_model=none` and are policy plumbing, not
  the isolation boundary. A compromised guest writes to the shared
  paths as the launching user — that set of paths is the accepted
  blast radius. The qemu boundary provides the isolation.
- The VM alone does not protect `.git` in the workspace: the full
  directory mounts read-write. The inner sandbox re-binds git metadata
  read-only, so the guest must always run the sandboxed wrapper, never
  the raw agent. The guest config only installs the wrapped shim.
- The guest runs with no QMP control socket (`microvm.socket = null`).
  The default socket is a relative path that would land in the
  agent-writable workspace. The kiosk powers off from inside, so the
  host-side `microvm-shutdown` command is unused. Removing the socket
  keeps a control channel out of the workspace and off the host.

Requirements: a Linux host with `/dev/kvm`. Without KVM, qemu falls back to
slow software emulation. The VM outputs exist only on Linux systems.

The `modules/microvm` submodule is a local reference copy of microvm.nix.
The flake consumes the `microvm` flake input, not the submodule.

### Published ports inside the VM

`publishedPorts` works in the VM too. The VM adds the qemu half of the
path:

- qemu forwards the host port into the guest with SLiRP. `bindAddr` is
  the host address that qemu listens on. The default is `127.0.0.1`.
- Inside the guest, the sandbox publishes the same port on `0.0.0.0`.
  qemu delivers a forwarded connection to the guest SLiRP address, never
  to guest `127.0.0.1`.
- The guest firewall opens every published port.
- The service that the agent runs must also listen on `0.0.0.0`. pasta
  delivers a non-local peer with its real source address, so a server
  bound to `127.0.0.1` stays unreachable.

`allowedHostPorts` means something different in the VM. The ports are
the guest's own ports, not the host's. Host-local services stay
unreachable, because the only path out of the guest is the egress
allowlist.

### Security comparison

| Property | Sandbox (`nix run .#claude`) | MicroVM (`nix run .#claude-vm`) |
| --- | --- | --- |
| Isolation boundary | Unprivileged namespaces: bubblewrap mount/user namespace, pasta network namespace | qemu/KVM hardware boundary, with the same namespace sandbox inside the guest |
| Egress control | MITM proxy allowlist, enforced in the sandbox network namespace | The same allowlist, enforced by the inner sandbox inside the guest |
| Kernel attack surface | Host kernel, reachable from sandboxed code | Guest kernel. The host kernel is reachable only through a VM escape |
| Filesystem visible to the agent | Host filesystem per the sandbox bind configuration | Only the workspace, the declared sandbox paths, and the nix store. The rest of the host does not exist in the guest |
| Write blast radius | The declared read/write dirs and files on the host | The same declared paths, written through 9p as the launching user |
| Git metadata (`.git`, config, hooks) | Re-bound read-only by the sandbox | Re-bound read-only by the inner sandbox — this protection comes from the sandbox layer, not the VM |
| Host environment variables | Passed through as `"$VAR"` runtime references | Do not cross the VM boundary. Login state travels through the shared directories |
| Consequence of a sandbox escape | Code runs as your user on the host | Code runs as guest root inside a disposable VM. Host reach is limited to the shared paths, as your user |

### Threat model

The threat is a compromised agent that runs attacker-chosen commands,
for example after a prompt injection. The stack stops these attacks:

- Exfiltration to arbitrary endpoints. Egress only reaches the
  allowlisted domains, with per-method rules.
- Credential harvesting. Paths outside the declared set (`~/.ssh`,
  `~/.aws`, browser profiles) do not exist in the guest. Host
  environment variables do not cross the VM boundary.
- Code execution on the host through git metadata. The sandbox binds
  `.git`, `.git/config`, and `.git/hooks` read-only.
- Persistence. Shell rc files, crontabs, and service units are not
  reachable. The guest is ephemeral and powers off after the session.
- Escalation to the host through a kernel exploit. A namespace escape
  lands in a disposable guest. The attacker still needs a separate
  qemu/KVM escape to reach the host.
- Reaching the LAN or host-local services. Traffic exits only through
  the proxy, to allowlisted hosts. An empty `allowedHostPorts` keeps
  this true.
- Supply-chain payloads, for example a malicious `npm postinstall`.
  They run inside the same confinement as the agent.

These attacks stay possible:

- Damage to the shared paths: the workspace and the declared
  read/write directories.
- Exfiltration through allowed channels, including the agent's own
  credentials in its shared config directory.
- Malicious code planted in the repository and later executed on the
  host or in CI. Review changes before you run them outside the VM.
- Access to host-local services, and inbound connections into the
  sandbox, when you open them with `allowedHostPorts` or
  `publishedPorts`. Both options default to the empty list.
- A qemu/KVM zero-day.

### VM builders

On Linux systems, `lib.${system}` also exports `mkAgentVm` and the per-agent
builders `mkClaudeVm`, `mkOpencodeVm`, `mkCodexVm`, and `mkAntigravityVm`. Like
the sandbox builders, the VM builders evaluate their argument with the NixOS
module system, so every option is typed and checked. The options are:

| Option | Default | Semantics |
| --- | --- | --- |
| `sandbox` | `{ }` | Submodule with the sandbox options above. Configures the agent that runs inside the guest. |
| `vcpu` | `2` | Number of virtual CPU cores. |
| `mem` | `4096` | Guest RAM in MiB. |
| `workspace` | `"."` | Host path shared at `/workspace`. A relative path resolves against the runtime working directory. |
| `extraModules` | `[ ]` | Extra NixOS modules merged into the guest. |

`mkAgentVm` is the generic form. It takes the same agent descriptor as
`mkAgentSandbox`, then the VM options: `mkAgentVm descriptor config`.

`mkVmLauncher name runner` wraps a VM runner in a launcher binary named
`name`. The name is used verbatim. Every runner exposes the same
`bin/microvm-run`, so the wrapper is what puts a VM on a PATH under its
own command name:

```nix
devShells.${system}.default = pkgs.mkShell {
  packages = [
    (agentbox.lib.${system}.mkVmLauncher "claude-vm" claude-vm)
  ];
};
```

See "Example downstream flake with a VM" below for a complete consumer
flake, with launcher wrapping and kiosk override included.

Example with a customized sandbox and a forwarded port:

```nix
agentbox.lib.${system}.mkClaudeVm {
  sandbox = {
    extraPackages = [ pkgs.ripgrep ];
  };
  mem = 8192;
  extraModules = [
    {
      microvm.forwardPorts = [
        { from = "host"; host.port = 2222; guest.port = 22; }
      ];
    }
  ];
}
```

## Using this flake from another flake

This flake exposes reusable builders under `lib.${system}` so a downstream
flake can extend the sandbox without forking it:

| Output | Description |
| --- | --- |
| `lib.${system}.mkClaudeSandbox` | Builder for the Claude sandbox |
| `lib.${system}.mkOpencodeSandbox` | Builder for the OpenCode sandbox |
| `lib.${system}.mkCodexSandbox` | Builder for the Codex sandbox |
| `lib.${system}.mkAntigravitySandbox` | Builder for the Antigravity CLI sandbox |
| `lib.${system}.mkAgentSandbox` | Generic builder. Takes an agent descriptor and a sandbox config. |
| `lib.${system}.agentDomains` | The default host-origin allowlist (an attrset), exported so you can merge onto it |
| `lib.${system}.mkClaudeVm` | Builder for the Claude microVM (Linux systems only) |
| `lib.${system}.mkOpencodeVm` | Builder for the OpenCode microVM (Linux systems only) |
| `lib.${system}.mkCodexVm` | Builder for the Codex microVM (Linux systems only) |
| `lib.${system}.mkAntigravityVm` | Builder for the Antigravity CLI microVM (Linux systems only) |
| `lib.${system}.mkAgentVm` | Generic VM builder. Takes an agent descriptor and a VM config (Linux systems only) |
| `lib.${system}.mkVmLauncher` | Wraps a VM runner in a launcher binary with the given name, to put the VM on a dev shell or system PATH (Linux systems only) |
| `lib.${system}.agentPackages` | The vendored agent packages: `claude-code`, `opencode`, `codex` and `antigravity-cli`. See "Agent packages". |
| `overlays.default` | The overlay that puts the vendored agent packages in `pkgs`. Not per system. |

A downstream flake does not need a builder for a small addition. Every
sandbox package under `packages.${system}` carries an `extend`
attribute. See "Extending a built sandbox" below.

The builders evaluate their argument with the NixOS module system. Each
argument is a typed option with a default. An unknown or mistyped argument
fails evaluation with the offending option path.

Each builder accepts these options:

| Option | Default | Semantics |
| --- | --- | --- |
| `package` | the agent package from nixpkgs | **Replace.** The agent package to wrap. `pkg` is an accepted alias. |
| `allowedDomains` | `agentDomains` | **Replace.** The host-origin allowlist. Pass a new attrset, or `//`-merge onto `agentDomains`. |
| `includeBaseDomains` | `true` | **Replace.** Merge the base domains of the agent (for example `anthropic.com` and `claude.com` for Claude) on top of `allowedDomains`. The base domains win over a key in `allowedDomains`. Set to `false` to supply the complete allowlist yourself. See "Remove the base domains of an agent". |
| `allowNix` | `false` | **Replace.** Expose the host nix daemon socket and the whole nix store, and add `pkgs.nix` to the agent PATH. Requires `allowUnixSockets = true`. |
| `allowUnixSockets` | `false` | **Replace.** Permit AF_UNIX sockets. The agent connects in directories it can read, and binds in directories it can write. |
| `allowHeadlessBrowsers` | `[ ]` | **Replace.** Headless browser engines the sandbox accommodates: `"chromium"`, `"firefox"`. Requires `allowUnixSockets = true` on Linux. |
| `allowedHostPorts` | `[ ]` | **Replace.** Host-local TCP ports the sandbox can reach. `null` allows every host-local TCP port. |
| `publishedPorts` | `[ ]` | **Replace.** TCP ports forwarded into the sandbox, so a service the agent runs is reachable from outside. An entry is a port number or `{ port = <int>; bindAddr = "<ipv4>"; }`. |
| `certValidityDays` | `30` | **Replace.** Days that the proxy CA and its leaf certificates stay valid, from 1 to 36500. The proxy makes a new CA for each session, so this value limits the length of one session. |
| `extraPackages` | `[ ]` | **Append.** Extra packages added onto the built-in tool set (`agent-sandbox`'s `commonTools`). |
| `extraRwDirs` | `[ ]` | **Append.** Extra read/write directories added onto the defaults. |
| `extraRoDirs` | `[ ]` | **Append.** Extra read-only directories added onto the defaults. |
| `extraRwFiles` | `[ ]` | **Append.** Extra read/write files added onto the defaults. |
| `extraRoFiles` | `[ ]` | **Append.** Extra read-only files added onto the defaults. |
| `extraEnv` | `{ }` | **Merge.** Attrset `//`-merged onto the default env. Keys here win, so it can also override a default. |

`mkAgentSandbox` builds a sandbox for an agent this flake does not know
about. The descriptor holds what differs between agents:

```nix
agentbox.lib.${system}.mkAgentSandbox {
  binName = "aider";
  package = pkgs.aider-chat;
  baseDomains = { "openai.com" = "*"; };
  rwDirs = [ "$HOME/.aider" ];
  env = { OPENAI_API_KEY = "$OPENAI_API_KEY"; };
} {
  extraPackages = [ pkgs.ripgrep ];
}
```

`allowedDomains` and `extraEnv` are attrsets: `allowedDomains` **replaces** the
whole allowlist (merge with `//` to keep the defaults), while `extraEnv`
**merges** onto the default env. The three `extra*` lists are **appended** onto
the built-in defaults.

### Extending a built sandbox

Every sandbox package carries two extra attributes. `extend` takes one
more module and returns a new sandbox. `sandboxConfig` holds the module
that the package was built from.

```nix
agentbox.packages.${system}.claude.extend {
  extraPackages = [ pkgs.cargo ];
  extraRwDirs = [ "$HOME/.cargo" ];
}
```

`extend` evaluates the configuration again with both modules, so the
module system does the merging. Lists concatenate and attrsets merge per
key. You do not write `old.x ++` or `//` yourself. The result carries
`extend` again, so the calls chain:

```nix
(agentbox.packages.${system}.claude.extend {
  extraPackages = [ pkgs.cargo ];
}).extend { extraPackages = [ pkgs.nodejs ]; }
```

Two rules of the module system apply:

- A default is never merged with a definition. `allowedDomains` replaces
  the default allowlist as soon as one module in the chain defines it.
  To keep the defaults, write `allowedDomains = agentDomains // { ... };`
  in the first module that defines the option. Later modules merge their
  own keys onto that definition.
- Two modules that define the same scalar option, for example `package`
  or `allowNix`, conflict. Evaluation fails and names the option path.
  Define a scalar option in one module only.

`sandboxConfig` is a module as well, so it also configures a VM:

```nix
agentbox.lib.${system}.mkClaudeVm {
  sandbox = agentbox.packages.${system}.claude.sandboxConfig;
  mem = 8192;
}
```

### `allowedDomains` format

An attrset mapping each host origin to the HTTP methods allowed for it. Use
`"*"` for all methods, or a list to restrict. Domains suffix-match, so
`"anthropic.com"` also covers `*.anthropic.com`. To allow only some paths on a
domain, see "Path rules" below.

```nix
allowedDomains = {
  "anthropic.com" = "*";
  "github.com" = [ "GET" "HEAD" ];
};
```

#### Ports

A key without a port covers port 443 (HTTPS) and port 80 (plaintext HTTP). To
reach a different port, put the port in the key:

```nix
allowedDomains = {
  "internal.example.com:8443" = "*";        # HTTPS on 8443 only
  "metrics.example.com:9090" = [ "GET" ];   # read-only on 9090
};
```

Rules for a key with a port:

- The key covers that port only. `"example.com:8443"` does not allow port 443.
- The port applies to the suffix match too, so `"example.com:8443"` also covers
  `api.example.com:8443`.
- To allow both the default ports and an extra port, write two keys.
- Write an IPv6 literal in brackets: `"[::1]:8443"`.

The port support comes from `patches/proxy-ports.patch`, which this flake
applies to the `agent-sandbox.nix` input. Upstream allows port 443 for `CONNECT`
and port 80 for plaintext only.

#### Remove the base domains of an agent

Each agent has base domains that the builder merges on top of
`allowedDomains`. For example, Claude has `anthropic.com` and `claude.com`,
and Codex has `openai.com` and `chatgpt.com`. The base domains win over a key
with the same name in `allowedDomains`.

To supply the complete allowlist yourself, set `includeBaseDomains = false`.
The proxy then allows only the keys in `allowedDomains`. Use this option to
send the agent through a gateway, or to narrow an API host with a path rule:

```nix
agentbox.packages.${system}.claude.extend {
  includeBaseDomains = false;
  allowedDomains = {
    "anthropic.com" = {
      methods = [ "POST" ];
      paths = [ "/v1/messages" ];
    };
  };
}
```

If you set `includeBaseDomains = false`, add the API host of the agent to
`allowedDomains`. Without the API host, the agent cannot reach its backend.

### Path rules

A path rule limits a domain to the paths that you list. Write the value as an
object with `methods` and `paths`. If you omit `methods`, the value is `"*"`.

```nix
allowedDomains."buzz.example.internal" = {
  methods = "*";
  paths = [
    "/buzz/agent/mcp/fable"
    "/buzz/agent/mcp/fable/*"
  ];
};
```

This rule has these effects:

- The sandbox can request the exact path `/buzz/agent/mcp/fable`.
- The sandbox can request a path below `/buzz/agent/mcp/fable/` at any depth,
  for example `/buzz/agent/mcp/fable/sse`.
- The proxy blocks each other path on the domain with HTTP 403, for example
  `/buzz/agent/mcp/claude/sse` and `/`.

Each sandbox has its own allowlist. To give one agent a path, put the rule in
the configuration of that sandbox only. The other sandboxes cannot reach the
path, because their allowlists do not contain the rule.

The `"*"` and method-list forms allow every path on the domain.

Rules for a pattern:

- A pattern starts with `/`.
- `*` is allowed only as the whole last segment. It matches one or more
  segments.
- `/` matches the root path only.
- The `paths` list must contain at least one pattern.

Rules for a request on a domain with a path rule:

- The proxy reads the path with the Go `net/url` parser.
- A segment can contain only `A-Z`, `a-z`, `0-9`, and `- . _ ~ ! $ & ' ( ) * + , = : @`.
- The proxy blocks a `%` escape, an empty segment (`//` or a trailing `/`), a
  `.` segment, and a `..` segment.
- The proxy blocks `;`. Some servers remove path parameters, so `/a/..;/b`
  reaches them as `/b`.
- A query string must parse with `url.ParseQuery`. It can contain the segment
  characters, `/`, `?`, and valid `%XX` escapes.
- Matches are case-sensitive.

The path rules come from `patches/proxy-paths.patch`, which applies after
`patches/proxy-ports.patch`.

### Ports and UNIX sockets

Three options control the rest of the network surface. Each one is passed
to `agent-sandbox.nix` unchanged.

`allowedHostPorts` lists the host-local TCP ports the sandbox can reach.
The default is the empty list, so host databases, dev servers and agent
sockets are unreachable. Set `null` to allow every host-local TCP port.

```nix
allowedHostPorts = [ 3000 5432 ];
```

`publishedPorts` lists the TCP ports forwarded into the sandbox. Use it
when something outside must call in, for example a test callback or a
dev server you open in the host browser. An entry is a port number,
which binds `127.0.0.1`, or the long form with an explicit address. The
port number is the same on both sides.

```nix
publishedPorts = [
  3000
  {
    port = 8080;
    bindAddr = "0.0.0.0";
  }
];
```

`allowUnixSockets` permits AF_UNIX sockets, which the sandbox denies by
default. Build tools that talk over a domain socket need it, and so do
`allowNix` and `allowHeadlessBrowsers`.

### Nix inside the sandbox

Set `allowNix = true` to let the agent run `nix` commands. The sandbox
exposes the host nix daemon socket and the whole nix store, and adds
`pkgs.nix` to the agent PATH. The option requires
`allowUnixSockets = true` and a running `nix-daemon`.

```nix
allowNix = true;
allowUnixSockets = true;
```

`allowNix = true` weakens the sandbox. The agent can execute every
binary in the store, so `extraPackages` then limits the PATH and not
what the agent can run. The daemon runs outside the sandbox, so its own
downloads do not obey `allowedDomains`.

The sandbox refuses to launch when your user is one of the nix daemon's
`trusted-users`, and asks for confirmation when the daemon does not
sandbox its builds. A trusted user can reconfigure the daemon, which
defeats the confinement.

The microVM variants do not support `allowNix`. The guest nix store is a
read-only share from the host, and the guest runs no nix daemon. The VM
builders drop the option for the guest sandbox and print a warning at
evaluation. Run nix work in the host sandbox instead.

### Headless browsers

Set `allowHeadlessBrowsers` to run browser tests inside the sandbox. The
engines are `"chromium"` (Google Chrome and Chromium) and `"firefox"`.
This option needs `agent-sandbox.nix` v5.5.0 or later.

Put the browser and its driver in `extraPackages`, both from the same
nixpkgs: `chromedriver` only drives a browser of the same major version.

```nix
allowHeadlessBrowsers = [ "chromium" ];
allowUnixSockets = true;
extraPackages = [
  pkgs.chromium
  pkgs.chromedriver
];
```

On Linux the option requires `allowUnixSockets = true`, because a
browser locks its profile with a UNIX-domain socket. Read the browser
path from an environment variable, such as `CHROME_BIN` in `extraEnv`.
The store path changes when nixpkgs updates. For the driver settings of
each platform, see the
[upstream documentation](https://github.com/archie-judd/agent-sandbox.nix#using-headless-browsers-inside-the-sandbox).

### Example downstream flake

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    agentbox.url = "github:nealfennimore/agent-sandbox";
  };

  outputs =
    { nixpkgs, agentbox, ... }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; config.allowUnfree = true; };
      box = agentbox.lib.${system};
    in
    {
      packages.${system}.claude = box.mkClaudeSandbox {
        # Merge onto the default allowlist (or replace it wholesale).
        allowedDomains = box.agentDomains // {
          "internal.example.com" = "*";
          "pypi.org" = [ "GET" "HEAD" ];
        };

        # Append to the built-in defaults.
        extraPackages = [ pkgs.ripgrep pkgs.jq ];
        extraRwDirs = [ "$HOME/.cache/agent" "$HOME/project/scratch" ];
        extraRwFiles = [ "$HOME/.netrc" ];

        # Merge onto the default env (runtime shell-var refs keep secrets
        # out of the /nix/store).
        extraEnv = {
          ANTHROPIC_API_KEY = "$ANTHROPIC_API_KEY";
          HTTPS_PROXY = "$HTTPS_PROXY";
        };
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = [ (box.mkClaudeSandbox { }) ];  # defaults, unchanged
      };
    };
}
```

Notes:

- `$HOME` (and other shell vars) in `extraRwDirs` / `extraRwFiles` are expanded
  at runtime by the sandbox launcher, so they resolve to the invoking user's
  paths rather than being baked into the `/nix/store`.
- `extraPackages` takes derivations — reference them from your own `pkgs`
  (matching `system`).
- `extraEnv` values are passed verbatim to the launcher; use `"$VAR"` shell-var
  references for secrets so they expand at runtime and stay out of the
  `/nix/store`. A key matching a default (e.g. `GITHUB_TOKEN`) overrides it.
- Replacing `allowedDomains` entirely (without `// agentDomains`) drops the
  default GitHub origins. The base domains of the agent stay, unless
  `includeBaseDomains = false`.
  Pass `[ ]` to block all egress.

### Example downstream flake with a VM

The VM builders take the VM options table above. The `sandbox` option
nests the full sandbox interface, so one call configures both layers.
The result is a runner package: `nix run` boots the VM from the current
directory.

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    agentbox.url = "github:nealfennimore/agent-sandbox";
  };

  outputs =
    { nixpkgs, agentbox, ... }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; config.allowUnfree = true; };
      box = agentbox.lib.${system};

      claude-vm = box.mkClaudeVm {
        # Same options as mkClaudeSandbox. Directories declared here
        # are shared from the host into the guest automatically.
        sandbox = {
          allowedDomains = box.agentDomains // {
            "internal.example.com" = "*";
          };
          extraPackages = [ pkgs.ripgrep ];
          extraRwDirs = [ "$HOME/.cache/agent" ];
          # Git identity for commits made inside the guest:
          extraEnv = {
            GIT_AUTHOR_NAME = "Agent";
            GIT_AUTHOR_EMAIL = "agent@example.com";
            GIT_COMMITTER_NAME = "Agent";
            GIT_COMMITTER_EMAIL = "agent@example.com";
          };
        };

        # VM options.
        vcpu = 4;
        mem = 8192;
        extraModules = [
          {
            microvm.forwardPorts = [
              { from = "host"; host.port = 2222; guest.port = 22; }
            ];
          }
        ];
      };
    in
    {
      # `nix run .#claude-vm` from a project directory boots the VM,
      # shares that directory at /workspace, and launches the agent.
      packages.${system}.claude-vm = claude-vm;

      # Every VM runner exposes the same bin/microvm-run, so wrap each
      # runner with mkVmLauncher to put it on the PATH under its own
      # name. The name is used verbatim: this launcher is `claude-vm`.
      devShells.${system}.default = pkgs.mkShell {
        packages = [ (box.mkVmLauncher "claude-vm" claude-vm) ];
      };
    };
}
```

Notes:

- The VM builders and `mkVmLauncher` exist only on Linux systems. A
  Darwin `lib.${system}` does not contain them.
- The host needs `/dev/kvm`. Without it, qemu falls back to slow
  software emulation.
- Host environment variables do not cross the VM boundary. `"$VAR"`
  references in `extraEnv` expand to empty inside the guest. Login
  state travels through the shared sandbox directories instead — see
  "Sandbox paths inside the VM".
- The guest boots as a kiosk: it prints share warnings, launches the
  agent in `/workspace`, and powers off when the agent exits. To get a
  shell instead, override the kiosk from `extraModules`:
  `{ environment.loginShellInit = nixpkgs.lib.mkForce "cd /workspace"; }`.
- For an agent this flake does not know, pass a descriptor to
  `mkAgentVm` (same descriptor as `mkAgentSandbox`):

```nix
box.mkAgentVm {
  binName = "aider";
  package = pkgs.aider-chat;
  baseDomains = { "openai.com" = "*"; };
  rwDirs = [ "$HOME/.aider" ];
  env = { };
} {
  mem = 8192;
  sandbox.extraPackages = [ pkgs.ripgrep ];
}
```

### Secrets

Secrets are passed as runtime shell-var references (e.g.
`CLAUDE_CODE_OAUTH_TOKEN = "$CLAUDE_CODE_OAUTH_TOKEN"`) so they expand in the
calling shell and never land in the `/nix/store`. Export them before launching:

```sh
export CLAUDE_CODE_OAUTH_TOKEN=...
export GITHUB_TOKEN=...
nix run .#claude

export OPENAI_API_KEY=...
nix run .#codex

export GEMINI_API_KEY=...
nix run .#antigravity
```

Codex can also use a ChatGPT login instead of `OPENAI_API_KEY`. The login
credentials live in `$HOME/.codex`, which the sandbox mounts read/write. If the
browser login flow does not work inside the sandbox, run `codex login` outside
the sandbox first.

Antigravity CLI needs no `GEMINI_API_KEY`. The client signs in with a Google
account, and a Gemini subscription plan works. An API key and Application
Default Credentials (`AGY_ADC_AUTH`) are the other two paths.

The credentials live in `$HOME/.gemini`, which the sandbox mounts read/write.
The client prefers the system keyring, and the sandbox exposes no D-Bus
session. If the host keyring holds the token, the sandbox does not see it. In
that case, run the first sign-in inside the sandbox. The client then falls
back to its own file storage under `$HOME/.gemini`.

The sign-in needs a browser. On a session without one, the client prints an
authorization URL. Open that URL on the host.

## Checks

`nix flake check -L` runs every check. Run the checks outside the
sandbox. The sandbox has no `nix` binary, unless `allowNix` is set.

| Tier | Cost | Contents |
| --- | --- | --- |
| `eval-*` | Evaluation only | Module semantics, manifest shape, and VM path mapping |
| `sandbox-*` | One sandbox closure per check | The launcher spec of a built wrapper |
| `vm-*` | Evaluation only | Instantiation of each microVM guest |

Run one check alone:

```sh
nix build -L .#checks.x86_64-linux.eval-sandbox
```

What each check covers:

- `eval-overlays` ties the overlay to the manifests. It compares the
  version of each package with the manifest. It compares each `pkgs`
  attribute with the package in `overlays/`. It also asserts that every
  agent descriptor takes its package from `pkgs`.
- `eval-sandbox` covers the sandbox module: the closed defaults, the
  append and replace semantics of each option, and the rejection of an
  unknown option.
- `eval-vm` covers the mapping from a host path to a guest path, and the
  share specs that `nix/vm.nix` computes.
- `sandbox-override` builds a wrapper over a stub agent. It proves that
  `package` overrides the vendored default, and that `extend` adds to a
  built sandbox. It downloads no agent release.
- `sandbox-claude`, `sandbox-opencode`, `sandbox-codex` and
  `sandbox-antigravity` build the real wrappers. Each check asserts on
  the launcher spec and on the proxy allowlist. Each check downloads an
  agent release, so these are the slowest checks.
- `vm-claude`, `vm-opencode`, `vm-codex` and `vm-antigravity` evaluate
  the guest derivation and discard it. The NixOS closure is never built.

The `sandbox-*` checks read `buildSpec`, the JSON file that the wrapper
carries. That spec is the contract between this flake and
`agent-sandbox.nix`. The spec also names the proxy allowlist file, which
holds the egress policy.

The checks never launch an agent. A launch needs a user namespace, a
network namespace and a running proxy. The nix build sandbox denies all
three.


### Checks workflow

`.github/workflows/checks.yml` runs on every push to `main`, on every
pull request, and on demand from the Actions tab. It has two jobs:

1. `eval` runs the `eval-*` checks and the `vm-*` checks. These build
   nothing and they download no agent release.
2. `check` runs `nix flake check -L`. Each sandbox check downloads the
   agent release that its manifest pins.

The second job needs the first, so a broken module or manifest stops the
expensive job. The runner image leaves little disk space, so the second
job first deletes the preinstalled dotnet, android and ghc trees.

### Daily update workflow

`.github/workflows/update-overlays.yml` runs every day at 06:20 UTC, and
on demand from the Actions tab. The job does four things:

1. It runs the update script of each agent.
2. It writes the version changes to the job summary.
3. It runs `nix flake check -L`.
4. It opens a pull request on branch `overlays/auto-update`, when a
   manifest changed.

The checks run on every job, so the workflow also reports a flake that
breaks without a manifest change. A failed check stops the pull request.

The pull request comes from `GITHUB_TOKEN`. Turn on "Allow GitHub
Actions to create and approve pull requests" in the repository settings,
or the last step fails with HTTP 403.
