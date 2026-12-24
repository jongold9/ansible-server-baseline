#!/usr/bin/env bash
# Runs the playbooks against a systemd container over SSH and checks the result from other containers.
# KEEP=1 leaves the containers running.
set -euo pipefail
cd "$(dirname "$0")/.."

name=ansible-server-baseline
logs=$(mktemp -d)

cleanup() {
  status=$?
  if [[ $status -ne 0 ]]; then
    echo "FAILED. Last Ansible output:"
    tail -n 60 "$logs/ansible" 2>/dev/null || true
  fi
  rm -rf "$logs"
  [[ -n "${KEEP:-}" ]] || remove
  exit "$status"
}
remove() {
  docker rm -f "$name"-{server,control,attacker,monitor,edge,stranger} >/dev/null 2>&1 || true
  docker network rm "$name" >/dev/null 2>&1 || true
}

step() { printf '\n== %s\n' "$*"; }
ok() { echo "  ok: $*"; }
fail() { echo "  FAIL: $*"; exit 1; }
expect() { local what=$1; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else fail "$what"; fi; }
refute() { local what=$1; shift; if "$@" >/dev/null 2>&1; then fail "$what"; else ok "$what"; fi; }
# retry <seconds> <command...>
retry() { local end=$((SECONDS + $1)); shift; until "$@"; do ((SECONDS < end)) || return 1; sleep 1; done; }

on() { local host=$1; shift; docker exec "$name-$host" "$@"; }
play() { on control ansible-playbook -i tests/inventory "$@" >"$logs/ansible" 2>&1; }
play_fails_with() { local message=$1; shift; ! play "$@" && grep -q "$message" "$logs/ansible"; }
reports_changes() { play "$@" && ! grep -q 'changed=0 ' "$logs/ansible"; }
unchanged() { play "$@" && grep -Eq 'changed=0 .*failed=0' "$logs/ansible"; }

# A new TCP connection every time: no multiplexing, no reuse.
key_login() { on control ssh -o BatchMode=yes -o ConnectTimeout=3 "${1:-ops}@198.18.0.10" true; }
# password_login <container>
password_login() {
  # The timeout is for a ban in the middle of a login, which leaves the client hanging.
  on "$1" timeout 10 sshpass -p "$password" ssh -o StrictHostKeyChecking=no -o ConnectTimeout=3 \
    -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive visitor@198.18.0.10 true
}
# Refused by sshd itself. Any other failure, such as a timeout, does not count.
denied() { grep -q 'Permission denied (publickey)' <<<"$("$@" 2>&1)"; }
# sshd counts a key it does not know as a failed attempt, so this login needs MaxAuthTries above 1.
second_key_login() {
  on control ssh -o BatchMode=yes -o ConnectTimeout=3 -o IdentitiesOnly=yes \
    -i /root/.ssh/unknown -i /root/.ssh/id_ed25519 ops@198.18.0.10 true
}
http() { on "$1" curl -fsS -o /dev/null --max-time 3 "$2"; }
# Dropped packets make curl time out (28). A refused connection would mean that nothing listens.
blocked() { local rc=0; http "$1" "$2" 2>/dev/null || rc=$?; [[ $rc -eq 28 ]]; }
max_retry() { [[ $(on server fail2ban-client get sshd maxretry) == "$1" ]]; }
# grep fails when it counts 0.
ignored() { on server grep -c 'Ignore 198.18.0.20' /var/log/fail2ban.log || true; }
ignored_since() { (($(ignored) >= $1 + 3)); }
banned() { grep -q "Banned IP list:.*$1" <<<"$(on server fail2ban-client status sshd)"; }

trap cleanup EXIT
remove

step "Build the images"
docker build -q -t "$name-server" -f tests/server.Dockerfile .
docker build -q -t "$name-client" -f tests/client.Dockerfile .

step "Lint"
lint() { docker run --rm -v "$PWD:/repo:ro" "$name-client" "$@"; }
lint yamllint .
lint ansible-lint
lint ansible-playbook -i inventory/example --syntax-check bootstrap.yml site.yml

step "Start the network"
docker network create --subnet 198.18.0.0/24 --ipv6 --subnet 2001:db8:18::/64 "$name" >/dev/null
run() { # run <host> <last octet> <image> [options]
  docker run -d --name "$name-$1" --hostname "$1" --network "$name" \
    --ip "198.18.0.$2" --ip6 "2001:db8:18::$2" "${@:4}" "$name-$3" >/dev/null
}
# systemd and nftables need privileges that containers normally lack.
run server 10 server --privileged --cgroupns private --tmpfs /run --tmpfs /tmp
run control 20 client -v "$PWD:/repo:ro"
run attacker 30 client
run monitor 40 client
run edge 50 client
run stranger 60 client
retry 60 on server systemctl is-active -q ssh.socket || fail "the server did not boot"

password=$(openssl rand -hex 16)
on server sh -c "echo 'visitor:$password' | chpasswd"
on control ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519
on control ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/unknown
on control cat /root/.ssh/id_ed25519.pub | docker exec -i "$name-server" sh -c 'umask 077; mkdir -p /root/.ssh; cat > /root/.ssh/authorized_keys'
# Read from the server itself, not over the network, so host key checking stays on.
on server cat /etc/ssh/ssh_host_ed25519_key.pub | awk '{print "198.18.0.10", $1, $2}' |
  docker exec -i "$name-control" sh -c 'cat > /root/.ssh/known_hosts'
docker exec -d "$name-control" python3 -m http.server 8000 --bind 127.0.0.1 --directory tests/cloudflare
listen() { on server systemd-run -q --unit "test-http-$1" python3 -m http.server "$1" --bind :: --directory /srv; }
listen 80
listen 8080

step "Before: the server is open"
expect "root can log in" retry 10 key_login root
expect "password login works" password_login attacker
expect "port 8080 is reachable" retry 10 http stranger http://198.18.0.10:8080

step "Bootstrap as root, then check mode"
expect "bootstrap.yml succeeds" play bootstrap.yml -u root
expect "site.yml --check succeeds on a server without the software" play site.yml --check --diff
refute "check mode did not install nftables" on server test -e /usr/sbin/nft
refute "check mode did not touch sshd" on server test -e /etc/ssh/sshd_config.d/00-baseline.conf

step "Converge"
expect "site.yml refuses to run as root" play_fails_with "Run bootstrap.yml first" site.yml -e ansible_user=root
expect "site.yml succeeds" play site.yml
expect "second run changes nothing" unchanged site.yml
expect "check mode reports no changes" unchanged site.yml --check
expect "the timezone is set" on server sh -c 'date +%Z | grep -Eq "^CES?T$"'
# The package turns upgrades on by itself. The reboot time can come only from the role.
expect "unattended upgrades run" on server sh -c \
  'apt-config dump | grep -q "Periodic::Unattended-Upgrade \"1\"" && unattended-upgrade --dry-run'
expect "the reboot time is set" on server sh -c 'apt-config dump | grep -q "Automatic-Reboot-Time \"04:00\""'

step "SSH"
expect "key login works" key_login
expect "sudo works" on control ssh -o BatchMode=yes ops@198.18.0.10 sudo -n true
expect "root login is refused" denied key_login root
expect "password login is refused" denied password_login control

step "Invalid admin keys"
admin_keys() { on server cat /home/ops/.ssh/authorized_keys; }
keys=$(admin_keys)
for key in 'ssh-ed25519 AAAA...replace-me ops@example.com' '' '# a comment'; do
  expect "'$key' is rejected" play_fails_with "Check that every key is valid" site.yml -e "{\"common_admin_ssh_keys\": [\"$key\"]}"
  [[ $(admin_keys) == "$keys" ]] || fail "the working keys were replaced"
  ok "the working keys are still there"
done

step "Firewall"
expect "8080 has a listener" on server curl -fsS -o /dev/null http://127.0.0.1:8080
for address in 198.18.0.10 '[2001:db8:18::10]'; do
  expect "$address: a CDN address reaches port 80" http edge "http://$address"
  expect "$address: others cannot reach port 80" blocked stranger "http://$address"
  expect "$address: port 8080 is blocked" blocked edge "http://$address:8080"
  expect "$address: SSH is blocked from other networks" blocked stranger "http://$address:22"
done
expect "the monitoring server reads metrics" http monitor http://198.18.0.10:9100/metrics
expect "the sandbox does not break the NTP metrics" sh -c \
  "docker exec $name-monitor curl -fsS http://198.18.0.10:9100/metrics | grep -q '^node_timex_offset_seconds'"
expect "others cannot read metrics" blocked stranger http://198.18.0.10:9100/metrics
expect "the control host cannot read metrics" blocked control http://198.18.0.10:9100/metrics

step "A bad list of CDN ranges"
rules() { on server cat /etc/nftables.conf; on server nft list table inet baseline; }
before=$(rules)
cdn_list() { play_fails_with "$2" site.yml -e "firewall_cloudflare_url=http://localhost:8000/$1"; }
expect "a list that is too wide is rejected" cdn_list too-wide.json "not a valid list of ranges"
expect "an error page is rejected" cdn_list error.html "not a valid list of ranges"
expect "a missing list is rejected" cdn_list missing.json "404"
[[ $(rules) == "$before" ]] || fail "the rules changed"
ok "the rules did not change"

step "Rules changed behind Ansible's back"
for damage in "insert rule inet baseline input accept" "delete table inet baseline"; do
  # shellcheck disable=SC2086
  on server nft $damage
  expect "$damage: port 8080 is open" http stranger http://198.18.0.10:8080
  expect "check mode reports it" reports_changes site.yml --check
  expect "site.yml succeeds" play site.yml
  expect "port 8080 is blocked again" blocked stranger http://198.18.0.10:8080
  expect "the next run changes nothing" unchanged site.yml
done

step "A firewall change that locks us out"
expect "the play fails at the new login" play_fails_with "timed out waiting for" site.yml \
  -e '{"firewall_ssh_networks": ["192.0.2.0/24"]}' -e firewall_rollback_seconds=40
refute "SSH is really blocked" key_login
expect "the rollback restores access" retry 45 key_login
[[ $(rules) == "$before" ]] || fail "the old rules are not back"
ok "the old rules are back"
expect "the next run changes nothing" unchanged site.yml

step "A broken sshd configuration"
dropin=$(on server cat /etc/ssh/sshd_config.d/00-baseline.conf)
expect "an invalid value is rejected" play_fails_with "failed to validate" site.yml -e ssh_max_auth_tries=many
[[ $(on server cat /etc/ssh/sshd_config.d/00-baseline.conf) == "$dropin" ]] || fail "the drop-in changed"
ok "the drop-in did not change"
on server sh -c 'echo "NoSuchOption yes" > /etc/ssh/sshd_config.d/99-broken.conf'
expect "a file broken by someone else stops the play" play_fails_with "Bad configuration option" site.yml -e ssh_max_auth_tries=5
expect "key login still works" key_login
on server rm /etc/ssh/sshd_config.d/99-broken.conf

# Valid while passwords are on, but not together with the drop-in that turns them off.
conf=/etc/ssh/sshd_config.d
on server sh -c "rm $conf/00-baseline.conf; echo 'AuthenticationMethods password' > $conf/60-methods.conf"
expect "a conflict with another file stops the play" play_fails_with "Check the complete configuration failed" site.yml
expect "the new file is removed" on server sh -c "! test -e $conf/00-baseline.conf && sshd -t"
on server sh -c "echo 'MaxSessions 7' > $conf/00-baseline.conf"
expect "the conflict stops the play again" play_fails_with "Check the complete configuration failed" site.yml
expect "the previous file is restored" on server sh -c "grep -qx 'MaxSessions 7' $conf/00-baseline.conf && sshd -t"
on server rm "$conf/60-methods.conf"
expect "site.yml succeeds without the conflict" play site.yml

for match in 'User root\nPermitRootLogin yes' 'Address *,!127.0.0.1\nPasswordAuthentication yes'; do
  on server sh -c "printf 'Match $match\n' > $conf/50-match.conf"
  expect "'Match ${match/\\n/: }' is noticed" play_fails_with "overrides the hardening" site.yml
  on server rm "$conf/50-match.conf"
done

step "sshd uses what is on disk"
expect "a login with a second key works" second_key_login
expect "site.yml limits logins to one attempt" play site.yml -e ssh_max_auth_tries=1
refute "a login with a second key fails" second_key_login
expect "key login still works" key_login
# The state after a run that was interrupted between writing the file and the reload.
on server sed -i 's/^MaxAuthTries.*/MaxAuthTries 4/' "$conf/00-baseline.conf"
expect "the next run finds nothing to change" unchanged site.yml
expect "but it repeats the lost reload" second_key_login

step "fail2ban"
expect "the attacker reaches sshd" on attacker sh -c 'ssh-keyscan -T 3 198.18.0.10 | grep -q ssh-ed25519'
for _ in 1 2 3 4; do password_login attacker >/dev/null 2>&1 || true; done
expect "the attacker is banned" retry 15 banned 198.18.0.30
refute "the attacker no longer reaches sshd" on attacker sh -c 'ssh-keyscan -T 3 198.18.0.10 | grep -q ssh-ed25519'
count=$(ignored)
for _ in 1 2 3 4; do password_login control >/dev/null 2>&1 || true; done
expect "failed logins from the ignored address are seen" retry 15 ignored_since "$count"
refute "it is not banned" banned 198.18.0.20
expect "key login from it works" key_login
expect "a later role fails" play_fails_with "404" site.yml -e fail2ban_max_retry=7 -e monitoring_node_exporter_version=0.0.0
expect "fail2ban uses its new settings anyway" max_retry 7
expect "the original value is restored" play site.yml

step "Restart the server"
docker restart "$name-server" >/dev/null
expect "key login works" retry 60 key_login
listen 8080
expect "8080 has a listener" retry 10 on server curl -fsS -o /dev/null http://127.0.0.1:8080
expect "port 8080 is still blocked" blocked edge http://198.18.0.10:8080
expect "the monitoring server reads metrics" retry 30 http monitor http://198.18.0.10:9100/metrics
expect "fail2ban runs" on server systemctl is-active fail2ban
expect "nothing left to change" unchanged site.yml

printf '\nAll tests passed in %s seconds.\n' "$SECONDS"
