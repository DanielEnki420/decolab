# Decolab

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/DanielEnki420/decolab/badge)](https://scorecard.dev/viewer/?uri=github.com/DanielEnki420/decolab)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/16500/badge)](https://www.bestpractices.dev/projects/16500)

*Esse quam videri* (to be, rather than to seem).

Decolab turns a Raspberry Pi 5 into a self-hosted home server that **checks**
that it works instead of just looking healthy. Every night it restores
selected service backups on trial and checks them ([what exactly](#what-is-read-back)).
Monitors check that each service does its job, not only that the container is
up. Defaults are hardened. The dashboard has an Art Deco look.

> **Status: early (v0.3.0).** The project is extracted
> from a private homelab that runs in daily use. Until version 1.0,
> expect breaking changes, and test it on a spare Pi. **arm64 only**
> (Raspberry Pi 5).

[Deutsche Kurzfassung](README.de.md)

![The Decolab dashboard: apps, CPU, RAM, disk, temperatures, monitoring, network and fan of a Raspberry Pi 5](docs/images/dashboard.png)

<details>
<summary>More: the container list</summary>

![The container list: every container with its image, pinned by digest, how long it has been running and its state](docs/images/containers.png)

</details>

*Made-up values, from `tools/demo-panel.sh`.*

## What it will set up

| Area | Services |
|---|---|
| DNS | Pi-hole with Unbound (recursive, DNSSEC-validating) |
| Monitoring | Prometheus, node_exporter, cAdvisor, Perses dashboards, Uptime Kuma |
| Management | Portainer and Watchtower, both behind a Docker socket proxy |
| Storage | Samba NAS share |
| Optional modules | Immich (photos), Vaultwarden (passwords) |
| Pi 5 hardware | Fan control, OLED status display, NVMe health, UPS via NUT (detected automatically) |

The software above is pulled as container images from each publisher. Decolab
does not ship it and is not affiliated with any of these projects (see [NOTICE](NOTICE)).

## What is read back

A backup counts only once something has been read back from it. This is what
Decolab reads back, and what it does not:

| What | From | How often | How |
|---|---|---|---|
| Pi-hole, Vaultwarden, Uptime Kuma | local backup | nightly | restored into a throwaway container, which has to answer from the restored data |
| Immich database | local backup | nightly | dump loaded into a throwaway Postgres, photo count compared |
| Immich photo files | USB copy (without USB: the live library) | nightly | 20 random paths of the restored database must exist and not be empty |
| Vaultwarden | off-site (restic) | weekly | restored from the newest snapshot like the local probe |
| `config.tar.gz` | off-site (restic) | nightly | read back after each off-site run, byte for byte |
| off-site repository | off-site (restic) | weekly | `restic check` reads back 5 % of the data |

**Not** restored on trial: the photo originals and the Samba share from the
off-site copy. The off-site run checks that they were part of the snapshot
(missing folders turn it red), and the weekly `restic check` reads a random
part of them, but no probe brings a given photo back. Practise that once by
hand ([RESTORE.md](RESTORE.md)).

The panel shows the age of the newest backup and the last result of each
restore probe separately: a fresh backup says nothing about whether it can be
restored.

## Setup in short

`bin/decolab-config init` writes the configuration. It finds what it can and
asks for the rest; Enter accepts the suggestion. Then `install.sh` does the rest
([INSTALL.md](INSTALL.md) has every step).

```text
$ bin/decolab-config init
Decolab setup: Enter accepts the suggestion in [brackets].

== Network ==
LAN network interface [eth0]:
Fixed LAN address of this Pi [192.0.2.15]:
LAN network [192.0.2.0/24]:
SSH port [22]:

== Remote access ==
Use Tailscale for the web interfaces (HTTPS) [yes]:
Tailnet name (the part before .ts.net) [tail1234]:

== Modules ==
Immich (photos) [yes]:
Vaultwarden (passwords; needs Tailscale) [yes]: no
...
Wrote /opt/decolab/decolab.conf (29 settings).
Before you install:
  - 192.0.2.15 came from DHCP: reserve it for this Pi in your router.
Next: read it once, then run ./install.sh --dry-run --fresh
```

*Shortened; made-up addresses. Every answer is checked at once, the whole file
again before it is written.*

## Documentation

| | |
|---|---|
| [INSTALL.md](INSTALL.md) | from an empty Pi to a running system |
| [RESTORE.md](RESTORE.md) | rebuilding from a backup, and going back after an update |
| [docs/security.md](docs/security.md) | what Decolab protects against, and what it does not |
| [docs/schedule.md](docs/schedule.md) | what runs when |
| [docs/panel.md](docs/panel.md) | the read-only dashboard and its API |
| [docs/metrics.md](docs/metrics.md) | Decolab's own Prometheus metrics |
| [SECURITY.md](SECURITY.md) | reporting a vulnerability |
| [docs/architecture.md](docs/architecture.md) | how the pieces fit together |
| [CONTRIBUTING.md](CONTRIBUTING.md) · [GOVERNANCE.md](GOVERNANCE.md) · [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) | working on Decolab |

## Principles

1. **Correctness over reachability.** A check counts only if it would fail
   when the service stops doing its job.
2. **Backups are tested.** Every night restore probes restore the newest
   service backups in isolation and check that they give a usable service
   (see [What is read back](#what-is-read-back)).
3. **Allow lists, not deny lists.** Firewall rules, copied files and network
   access are listed positively.
4. **Nothing hidden in the configuration.** One plain `KEY=VALUE` file
   ([decolab.conf.example](decolab.conf.example)), validated before use, never
   executed. Secrets are generated at install time and stay outside the repository.
5. **No change without a way back.** Hardening steps are opt-in and reversible.

## Roadmap

Decolab stays Shell and Python on purpose. The Python code uses only the
standard library and the dashboard is hand-written HTML, CSS and JavaScript
without a build step. A release is therefore nothing but signed source code:
no compiler, no package downloads, nothing that is not in the tag.

Planned for the next year, in this order:

1. `decolab update` with an automatic way back if the services do not come
   up healthy after an update.
2. Support for the Raspberry Pi 4.
3. Notifications by e-mail, next to Telegram and ntfy.

Not planned: a web installer, more services by default, or anything that
needs a port open to the internet.

## Development

```bash
tools/setup-dev.sh        # installs the git hooks (needs git, gitleaks)
tools/check.sh            # everything CI runs: shellcheck, guard, gitleaks, tests
tests/run.sh              # only the contract tests (need Docker)
bin/decolab-config check decolab.conf.example
tools/demo-panel.sh       # the dashboard with made-up values, on http://127.0.0.1:8099/
```

Every commit passes through `tools/guard.sh` and gitleaks. The guard rejects
private and public IP addresses, MAC addresses, UUIDs, personal paths, e-mail
addresses and a personal word list, in files and in commit messages. The
tests are contract tests: they check what a script promises (its output, its
files, its HTTP API), not how it is written, so they stay valid when a script
is rewritten. Examples
use the documentation ranges `192.0.2.0/24` and `2001:db8::/32`.

## Support

Decolab is provided as is, without support or warranty.

- Questions, ideas, your setup: [Discussions](https://github.com/DanielEnki420/decolab/discussions)
  (a hobby project: answers come when time allows)
- Bugs: [Issues](https://github.com/DanielEnki420/decolab/issues)
- Security issues: privately, see [SECURITY.md](SECURITY.md)
- Contributing: [CONTRIBUTING.md](CONTRIBUTING.md)

## License

Licensed under either of [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE),
at your option.
