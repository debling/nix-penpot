# nix-penpot

Run [Penpot](https://penpot.app), the open-source design and prototyping
platform on NixOS. This flake builds every Penpot component from the
upstream source (pinned to a release tag) and ships one NixOS module that
wires the whole stack together: Clojure API backend, static frontend behind
nginx, headless-Chromium exporter, MCP server, PostgreSQL and Valkey,
either provisioned for you or pointed at infrastructure you already run.

## Deploying on NixOS

Add the flake to your configuration:

```nix
# flake.nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nix-penpot.url = "github:debling/nix-penpot";
  };

  outputs = { self, nixpkgs, nix-penpot }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        # Required: the module's package defaults resolve through the overlay
        { nixpkgs.overlays = [ nix-penpot.overlays.default ]; }
        nix-penpot.nixosModules.default
      ];
    };
  };
}
```

Then enable it:

```nix
# configuration.nix
{
  services.penpot = {
    enable = true;
    publicUri = "https://penpot.example.com";
    secretKeyFile = "/etc/penpot-secret-key";
  };

  networking.firewall.allowedTCPPorts = [ 80 443 ];
}
```

That is a complete deployment: PostgreSQL and Valkey are provisioned
locally, the nginx vhost is generated, and the exporter + MCP services
run behind it. Secrets are passed as files through systemd credentials.
Generate the master key once with:

```bash
openssl rand -base64 64 | tr -d '\n' > /run/secrets/penpot-secret-key
```

That gets you running, but don't hand-place secrets on a real machine.
Use [agenix](https://github.com/ryantm/agenix) or
[sops-nix](https://github.com/Mic92/sops-nix) to manage the key (and the
other `*File` passwords) properly, then just point `secretKeyFile` at the
path they decrypt to.

Commonly tuned options (all documented inline in
[`modules/penpot.nix`](modules/penpot.nix)):

|Option                          |Default                    |What it does                                               |
|--------------------------------|---------------------------|-----------------------------------------------------------|
|`publicUri`                     |- (required)               |Public URL of the instance                                 |
|`secretKeyFile`                 |- (required)               |Master secret key file                                     |
|`flags`                         |`[ "enable-prepl-server" ]`|Upstream feature flags                                     |
|`database.createLocally`        |`true`                     |Local PostgreSQL, or set `database.uri` for an external one|
|`redis.createLocally`           |`true`                     |Local Valkey, or set `redis.uri`                           |
|`storage.backend`               |`"fs"`                     |`"fs"` or `"s3"` (+ endpoint/bucket/keys)                  |
|`smtp.*` / `mailpit.enable`     |off                        |Outgoing email, or a local throwaway SMTP sink             |
|`exporter.enable` / `mcp.enable`|`true`                     |Toggle the auxiliary services                              |
|`adminConsole.enable`           |`true`                     |Admin console (official container image, see below)        |
|`nginx.forceHttps`              |`false`                    |Force HTTPS (configure TLS yourself)                       |

Packages are exposed through an overlay (`pkgs.penpot-backend`,
`pkgs.penpot-frontend`, `pkgs.penpot-exporter`, `pkgs.penpot-mcp`). The
overlay is **required** for the module, its package defaults resolve
through it (see the snippet above); it also lets you override the packages
(per-component `services.penpot.package.*` options exist for that).

## Admin console

Since 2.19 the admin console is enabled by default and the backend calls
that depend on it fail without it. It is closed source and only
distributed as a container image, so the module runs the official
`penpotapp/admin-console` image through podman, listening on the loopback
at `services.penpot.adminConsole.port` (default 3000; set a free port if
something else on the host already uses it), and the frontend vhost
proxies it under `/admin-console`. It is on by
default; set `services.penpot.adminConsole.enable = false` to run
without it (this adds the upstream `disable-admin-console` flag), which
is also what hosts without Docker Hub access need. The image tag
follows the Penpot version and can be overridden with
`services.penpot.adminConsole.image`. Note the image is the one
component the headless test VM never exercises (it runs with the console
disabled, since it cannot pull from Docker Hub); the demo VM below does
run it.

## Users and admins

**Through the UI:** open the app, hit *Register*, fill in email and
password. If email verification is on (default), confirm through your
mail provider, or set `mailpit.enable` for a local sink to read those
emails.

**Through the CLI:** the machine running the backend has `penpot-manage`
on PATH (needs the default `enable-prepl-server` flag). It creates active
accounts directly, no email involved:

```bash
penpot-manage create-profile -n "Jane Doe" -e jane@example.org -p 'secret'
```

**Making a user admin:** registration always creates non-admin users.
List the email in `services.penpot.admins` and rebuild, the right applies
at the next login and is re-checked on every request:

```nix
services.penpot.admins = [ "jane@example.org" ];
```

## Trying it in a VM

Builds a minimal headless NixOS VM with the full stack, without touching
your system:

```bash
nix build .#nixosConfigurations.penpot-vm.config.system.build.vm
./result/bin/run-penpot-vm-vm
```

The VM boots on a serial console and forwards host port 8080 to the
guest's nginx vhost (the public URI's port) and host port 8025 to the
mailpit UI, where emails the instance sends land. Once the backend has
finished booting (a minute or two, it is running from source), check from
the host:

```bash
curl http://127.0.0.1:8080/readyz     # backend health
curl http://127.0.0.1:8080/          # the UI
```

Register a user through the UI to log in (see [Users and
admins](#users-and-admins)). The VM provisions the stack locally except
the closed-source admin-console image, which it pulls from Docker Hub on
first boot; it is a sandbox, safe to throw away. (Needs ~3 GB RAM; KVM
speeds it up if available.)

## Tests and development

```bash
nix flake check --no-build                        # eval everything
nix build .#checks.x86_64-linux.penpot-vm-test    # full end-to-end VM test
nix develop                                       # devshell
```

## Updating Penpot

Bump the `penpot` input (e.g. `nix flake lock --update-input penpot` or pin
a new tag in `flake.nix`). Then regenerate the Clojure dependency lock:

```bash
# 1. copy the penpot source somewhere writable and re-apply the RELEASE
#    pins from packages/frontend.nix (the postPatch substituteInPlace
#    calls) so the lock matches exactly what the builds resolve
# 2. from that copy, run the clj-nix lock generator over the built modules:
nix run github:jlesquembre/clj-nix/<pinned-rev>#deps-lock -- \
  --deps-include backend/deps.edn --deps-include common/deps.edn \
  --deps-include frontend/deps.edn --deps-include exporter/deps.edn \
  --alias-exclude outdated --alias-exclude jvm-repl
# 3. if the offline resolution then misses an artifact the lock generator
#    did not record (e.g. a transitive git pin like potok's beicon v2.0, or
#    a parent pom like slf4j-api 1.7.36), add its full rev/tree hash or
#    artifact hash to the lock (see the existing entries)
# 4. copy the resulting deps-lock.json over the repo-root one and rebuild
```

`deps-lock.json` pins every Maven artifact (content hash) and git dep
(full rev + tree hash), so builds resolve fully offline from the eval-time
cache — no network fetches, no hash drift. pnpm stores under
[`packages/`](packages/) are still hash-pinned fixed-output derivations;
on a bump, set their `hash` to `lib.fakeHash`, build, and copy the `got:`
hash.

Upgrade notes carried over from upstream:

- **2.20.0 database migrations & snapshot API.** Partitions `file_change`,
  adds `file_data.storage_object_id` FK, and moves audit-log consumers to
  per-consumer cursors. Small/medium instances migrate automatically on
  boot; large instances (hundreds of GB) must follow the
  [unified 2.20.0 upgrade runbook](https://github.com/penpot/penpot/blob/staging/operations/2.20.0-unified.md)
  beforehand. Instances using `:audit-log-archive` or `:audit-log-gc` in
  2.19 must perform the consumer handover (runbook §1.4) regardless of
  size. Snapshot RPC methods now require `file-id`.
- **2.20.0 `legacy-db` backend read-only.**
  `PENPOT_FILE_DATA_BACKEND=legacy-db` is read-only (mapped to `db` with a
  warning at startup); remove the variable if set.
- **2.19.2/.3 file migration repair.** The 2.19.0 file migration could
  insert nil shape entries for dangling child references, which blocked
  opening the affected files. 2.19.3 no longer inserts them and cleans up
  existing ones automatically on load; no operator action needed.
- **2.19.0 database migration.** File payloads moved from `file_change`
  to `file_data`; small and medium instances migrate automatically on
  first boot, but large ones (millions of snapshots, hundreds of GB in
  TOAST) must run the migration by hand *before* upgrading, following the
  [runbook](https://github.com/penpot/penpot/blob/staging/operations/2.19.0-migrate-legacy-file-data.md).
- **2.19 admin console.** On by default; see [Admin
  console](#admin-console).

## License

The Nix code in this repository (flake, module, packages, tests) is
MIT licensed, see [LICENSE](LICENSE). It is provided "AS IS", without
warranty of any kind: if it breaks your instance, eats your data, or
otherwise misbehaves, that is on you. Penpot itself is
[MPL-2.0](https://www.mozilla.org/en-US/MPL/2.0/) (which each package
also records in its `meta.license`), and the rest of the stack
(PostgreSQL, Valkey, Chromium, etc.) ships under its own
licenses. Deploying or redistributing a built instance means complying
with those upstream licenses too.
