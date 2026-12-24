# ansible-server-baseline

Turns a fresh Ubuntu 24.04 server into a hardened, monitored web host. Changes that could lock you out are checked first, and firewall changes undo themselves.

| Role | What it does |
|---|---|
| `common` | Packages, timezone, unattended security updates, swap, admin user with SSH keys |
| `ssh` | Key-only login, no root, in one drop-in file validated before the reload |
| `firewall` | nftables: inbound traffic is dropped except SSH from your networks, 80/443 from Cloudflare, metrics from the monitoring server |
| `fail2ban` | Bans addresses that keep failing to log in over SSH |
| `monitoring` | node_exporter, pinned by version and SHA-256 for amd64 and arm64, in a systemd sandbox |

## Try it

Needs only Docker and make.

```bash
make test
```

This builds a systemd container that imitates a fresh server, configures it over SSH and attacks it from other containers. It takes about 9 minutes.

## Use it

Needs Python 3.13 or newer.

```bash
python3 -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
ansible-galaxy collection install -r requirements.yml

cp -r inventory/example inventory/production   # set addresses, keys and networks; ignored by git
ssh root@<server>                              # once, to verify and save the host key

ansible-playbook bootstrap.yml -u root         # or the user your provider created
ansible-playbook site.yml --check --diff
ansible-playbook site.yml
```

`bootstrap.yml` creates the admin user. `site.yml` always connects as that user, because it turns root login off. If the first user needs a password for sudo, add `-K`.

All settings are in `roles/*/defaults/main.yml`. The important ones:

| Variable | Default | Meaning |
|---|---|---|
| `common_admin_ssh_keys` | none, required | Keys not in this list are removed |
| `firewall_ssh_networks` | none, required | Must include the address you connect from |
| `firewall_web_access` | `cloudflare` | `cloudflare`, `any` or `none` |
| `firewall_metrics_networks` | none | Who may read port 9100 |
| `firewall_rollback_seconds` | `60` | How long new rules wait for a fresh login |
| `fail2ban_ignore_ips` | none | Addresses never banned. Add your own fixed address |
| `common_auto_reboot_time` | never | For example `"04:00"`, to finish kernel updates |

## How you do not get locked out

**Firewall.** New rules are on trial until a new login succeeds:

1. Validate the candidate with `nft -c`.
2. Start a systemd timer on the server that restores the rules that are active now.
3. Load the candidate, drop the current SSH connection and log in again. The old connection is already established, so it would prove nothing.
4. On success, stop the timer and save the rules to `/etc/nftables.conf`. Otherwise the play fails and the timer restores access. A reboot during the trial also brings back the old rules.

**SSH keys.** Every key in `common_admin_ssh_keys` must be readable by `ssh-keygen` before the list replaces the keys on the server. A truncated key or a forgotten placeholder stops the play.

**SSH configuration.** The role stops before changing anything if it is connected as root, if the current user has no valid key, or if the existing configuration is broken. The new file is validated alone, then installed and checked with the complete configuration. `sshd -T` must report that passwords and root logins are off, for the admin user and for root, from an address outside the server. If any of this fails, the previous file is put back and sshd is not reloaded, so a later reboot is safe too.

## Design decisions

- **nftables, not ufw.** A whole ruleset loads in one transaction, so there is no moment with half of the rules, and rollback is a single command. The trade-off: ufw is more familiar and has simpler syntax.
- **Only our own table is replaced.** The usual `flush ruleset` would also delete the rules of Docker and fail2ban.
- **The active rules are compared too, not only the file.** The saved file is loaded into an empty network namespace and printed by `nft`, so rules changed by hand are found, reported by `--check` and replaced.
- **Restarts do not wait for the end of the play.** If a later role failed, Ansible would forget the restart, and the next run would see nothing to change. sshd is reloaded on every run, which does not disturb open sessions.
- **The SSH drop-in is called `00-baseline.conf`.** sshd keeps the first value it reads, and cloud images ship `50-cloud-init.conf`, which can allow passwords. A file called `99-` would be ignored.
- **SSH socket activation stays on.** Ubuntu 24.04 starts sshd on the first connection. Until then `/run/sshd` is missing and `sshd -t` fails, so the role creates it. The port stays 22: it is set in the socket unit, not in `sshd_config`, and moving it adds little when only known networks can connect.
- **OpenSSH's default ciphers are kept.** They are good in this version, and a fixed list ages badly.
- **Cloudflare ranges are downloaded on every run and checked.** An error page, an empty list or a very wide range such as `0.0.0.0/0` stops the play with the old rules in place.
- **sudo needs no password.** The admin user has none, so the SSH key is the only secret. Protect it with a passphrase or a hardware key.
- **A blocked system call in the node_exporter sandbox returns an error instead of killing the process.** One metric is lost, not the monitoring.

### Why there is no fail2ban jail for the web server

Behind a CDN, every packet comes from the CDN. The visitor's address exists only in an HTTP header such as `CF-Connecting-IP`. A jail that bans the visitor's address in the firewall has no effect, because no packet has that source. A jail that bans the packet source blocks a CDN server and everyone behind it. Web attacks have to be stopped where the visitor is visible: in the CDN's WAF and rate limits, or in the web server, after it restores the real address and only for requests from the CDN's ranges.

The sshd jail works because SSH does not go through the CDN. With passwords off and SSH limited to known networks it is a second line of defence, most useful when those networks are large.

## Tests

`make test` runs yamllint, ansible-lint with the `production` profile and a syntax check. Then it runs the playbooks over real SSH, with host key checking on, and checks behaviour:

| Area | Checked |
|---|---|
| Ansible | Check mode changes nothing, second run reports `changed=0` |
| SSH | Password and root logins work before and are refused after; key login works |
| Firewall | CDN, monitoring server and strangers each reach only what they should, over IPv4 and IPv6 |
| Bad CDN list | Too wide, HTML instead of JSON, missing: rejected, rules unchanged |
| Lockout | Rules without our own address: SSH is really cut off, then the timer restores it |
| Invalid admin keys | Placeholder, empty line or comment: rejected, the working keys stay |
| Broken sshd config | Invalid value, someone else's broken file, a conflict between two files, a `Match` override: rejected, the previous file is back |
| Interrupted run | A lost sshd reload is repeated; fail2ban restarts even if a later role fails |
| Manual firewall changes | An added rule or a deleted table is reported by `--check` and repaired |
| fail2ban | Failed logins lead to a ban; an ignored address is not banned |
| Restart | Rules and services come back |

`KEEP=1 make test` leaves the containers running. CI runs the same command on amd64.

I used a shell script, not Molecule. The tests need several machines, a lockout and a restart, which would be shell commands inside Molecule anyway.

### What containers cannot prove

Containers share the host's kernel and do not really boot. So these tests do not cover swap (it is turned off in the test inventory), a real reboot with a new kernel, the kernel modules nftables loads on a server, the provider's network setup, or the hardware metrics of node_exporter.

I checked most of that once by hand, on the official Ubuntu 24.04 arm64 cloud image in an emulated QEMU machine: swap, a reboot (rules, services and swap came back, and the next run reported `changed=0`), a lockout with rollback, and the real Cloudflare list. CI does not repeat this.

## Known limits

- Cloudflare changes its ranges rarely, but the firewall learns about it only when the playbook runs. Run it on a schedule.
- Allowing Cloudflare's ranges lets in all Cloudflare customers, not only your zone. Authenticated Origin Pulls closes that gap in the web server.
- Ports published by Docker are forwarded, so they bypass these inbound rules. Bind them to `127.0.0.1`.
- `systemctl stop nftables` or `restart` flushes all rules, including those of Docker. Use `reload`.
- The rollback covers the firewall only. The SSH role relies on its checks.
- Keys are checked for being valid, not for being yours. Make sure your own key is on the list.
- `Match` blocks are checked for the admin user and root, from one outside address. An exception for another user, group or network is not noticed.
- An existing swap file is not resized.
- node_exporter has no TLS or authentication. Across the internet, put it behind a VPN such as WireGuard.
- The web server itself is not installed.
