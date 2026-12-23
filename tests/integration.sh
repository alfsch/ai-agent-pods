#!/usr/bin/env bash
# Integration tests for agent-pod against a REAL Docker daemon (the stub tests in stubbed-docker.sh need none).
# They check what an update of a tooling image (docker CLI, DIND sidecar, node base, yq) can break: that the
# pod image still has its tools, that the pinned sidecar image still honours the contract the launcher relies
# on, and that `DOCKER=1` sessions, the cache, TLS and signal handling work end to end.
#
# Needs: Docker, the images `agent-pod:claude`, `agent-pod:copilot` and `agent-pod:goose` (./install.sh builds them) and, for the rootless sidecar, unprivileged
# user namespaces (on Ubuntu 24.04+: kernel.apparmor_restrict_unprivileged_userns=0). Network access to pull the
# inner test image (ITEST_INNER_IMAGES, tried in order). Only exit codes and results are asserted, never timings; the time
# of each section and of the image pulls is printed for the CI log (tests/integration.sh is where the run time goes).
# With a rootless default daemon the launcher runs DOCKER=1 sessions on the rootful daemon at /var/run/docker.sock; the
# script finds it itself (tests/integration.sh --show-daemons prints what it found), checks sidecars, caches and leaks
# there and keeps the pod image and plain sessions on the default daemon. It needs access to that socket and the
# sysctl above on its host. Without a rootful daemon the DOCKER=1 checks fail, as the launcher refuses to start them.
# The leak check compares resource names before and after, so it assumes that no other agent-pod session starts on
# the same daemon while the tests run (sessions that end do not matter).
# The project folder must be visible to the Docker daemon: set ITEST_TMPDIR (default $TMPDIR or /tmp) to a
# directory the daemon can see if it runs in another mount namespace or a VM.
# Usage: tests/integration.sh        Exit status 1 if any check failed.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAUNCHER="$ROOT/agent-pod"
# The launcher takes the agent as its first argument; most checks run with Claude Code, the rest cover Copilot CLI too.
AGENT=claude
read -ra INNER_IMAGES <<<"${ITEST_INNER_IMAGES:-mirror.gcr.io/library/alpine:3 alpine:3}"

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); echo "ok   $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL $1"; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else fail "$d"; fi; }
check_not() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$d"; else ok "$d"; fi; }
# Each section's duration is collected and printed at the end; it is information, nothing checks it.
SEC_NAME=; SEC_T=$SECONDS; SEC_TIMES=
section_end() { if [ -n "$SEC_NAME" ]; then SEC_TIMES+="$(printf '%5s s  %s' "$((SECONDS - SEC_T))" "$SEC_NAME")"$'\n'; fi; }
section() { section_end; SEC_NAME="$1"; SEC_T=$SECONDS; echo; echo "== $1"; }
indent() { sed 's/^/    | /'; }

command -v docker >/dev/null || { echo "docker is required" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "the Docker daemon is not running" >&2; exit 2; }
# The daemon that DOCKER=1 sessions use. With a rootless default daemon the launcher moves them to the rootful daemon
# at the usual socket (the sidecar cannot run inside a rootless one), so every check on a sidecar, its network, its
# volumes and its cache goes there (sd), while the pod image and the plain sessions stay on the default daemon.
# SD_ENV is empty when both are the same daemon.
SD_ENV=(); SD_NOTE="the default daemon"
_sdsec="$(docker info -f '{{.SecurityOptions}}' 2>/dev/null || true)"
if grep -q name=rootless <<<"$_sdsec"; then
  _sdhost=unix:///var/run/docker.sock
  if _sdsec="$(env -u DOCKER_CONTEXT DOCKER_HOST="$_sdhost" docker info -f '{{.SecurityOptions}}' 2>/dev/null)" && ! grep -q name=rootless <<<"$_sdsec"; then
    SD_ENV=(env -u DOCKER_CONTEXT DOCKER_HOST="$_sdhost"); SD_NOTE="the rootful daemon at $_sdhost"
  else
    SD_NOTE="none: the default daemon is rootless and no rootful one answers at $_sdhost, DOCKER=1 sessions will fail"
  fi
fi
sd() { ${SD_ENV[@]+"${SD_ENV[@]}"} docker "$@"; }
# --show-daemons: print what was found and stop (the stub tests use it)
if [ "${1:-}" = --show-daemons ]; then echo "DOCKER=1 sessions use: $SD_NOTE"; echo "sd runs: ${SD_ENV[*]:-} docker"; sd version -f '{{.Server.Version}}' >/dev/null 2>&1; exit 0; fi

for _a in claude copilot goose; do
  [ -n "$(docker image ls -q "agent-pod:$_a" 2>/dev/null)" ] || { echo "image 'agent-pod:$_a' not found: run ./install.sh first" >&2; exit 2; }
done

# The launcher runs with a private HOME; keep the caller's Docker config (contexts, credentials) for it, so that
# it talks to the same daemon as the checks above.
DOCKER_CONFIG_DIR="${DOCKER_CONFIG:-$HOME/.docker}"
BASE="${ITEST_TMPDIR:-${TMPDIR:-/tmp}}"; mkdir -p "$BASE"
WORK="$(mktemp -d "$BASE/agent-pod-itest.XXXXXX")" || exit 2
PROJ="$WORK/project"; mkdir -p "$PROJ" "$WORK/home" "$WORK/state"
BG_PIDS=()
# The names of the resources a session creates, now and after the tests: whatever exists afterwards and did not
# before is what the tests left behind. Sessions of other users of this daemon, starting or ending, do not matter.
# Fails when any listing fails: an empty list from a broken Docker must not look like "nothing left".
_snap() {   # _snap <docker command> <prefix>
  local a b c d e
  a="$($1 ps -a --filter label=agent-pod.run --format 'sidecar {{.Names}}' 2>/dev/null)" || return 1
  b="$($1 ps -a --filter name=agent-pod-run- --format 'pod {{.Names}}' 2>/dev/null)" || return 1
  c="$($1 network ls --filter name=agent-pod-net- --format 'network {{.Name}}' 2>/dev/null)" || return 1
  d="$($1 volume ls --filter name=agent-pod-certs- --format 'volume {{.Name}}' 2>/dev/null)" || return 1
  e="$($1 network ls --filter name=agent-pod-int- --filter name=agent-pod-ext- --format 'network {{.Name}}' 2>/dev/null)" || return 1
  printf '%s\n%s\n%s\n%s\n%s\n' "$a" "$b" "$c" "$d" "$e" | sed "/^\$/d;s/^/$2/"
}
# both daemons when there are two: a leak on the rootful one counts as much as one on the default
snapshot() {
  local all r; all="$(_snap docker "")" || return 1
  if [ "${#SD_ENV[@]}" -gt 0 ]; then r="$(_snap sd "rootful ")" || return 1; all="$all"$'\n'"$r"; fi
  printf '%s\n' "$all" | sed '/^$/d' | sort
}
PRE_SNAPSHOT="$(snapshot)" || { echo "cannot list the Docker resources of agent-pod" >&2; exit 2; }
leaks_of() { comm -13 <(printf '%s\n' "$PRE_SNAPSHOT") <(printf '%s\n' "$1"); }

# The cache volume name is sha256 of the project path and the sidecar's uid:gid (see the launcher): 1000:1000 for
# the stock image, the host ids for the derived image used on Linux hosts with other uids.
HOST_UID="$(id -u)"; HOST_GID="$(id -g)"
if [ "$(uname -s)" = Linux ] && [ "$HOST_UID" != 1000 ] && [ "$HOST_UID" != 0 ]; then SIDECAR_IDS="$HOST_UID:$HOST_GID"; else SIDECAR_IDS=1000:1000; fi
CACHE_HASH="$(cd "$PROJ" && { pwd -P; echo "$SIDECAR_IDS"; } | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)"
CACHE_VOL="agent-pod-docker-$CACHE_HASH"
# A cache volume of another project that the prune test lets expire; named after this run's directory (16 hex
# characters, as the launcher requires), so that concurrent runs on one daemon cannot touch each other's.
PRUNE_VOL="agent-pod-docker-$(printf '%s' "$WORK" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)"

CANARY_NAME="agent-pod-canary-$$"   # the server of the NET=allow isolation probe (a container in the daemon's network namespace)
cleanup() {
  local p
  docker rm -f "$CANARY_NAME" >/dev/null 2>&1   # an interrupted run must not leave a server listening on the daemon host
  for p in ${BG_PIDS[@]+"${BG_PIDS[@]}"}; do kill "$p" 2>/dev/null; done
  wait 2>/dev/null
  sd volume rm "$CACHE_VOL" "$PRUNE_VOL" >/dev/null 2>&1
  [ -n "${WORK:-}" ] && [ -d "$WORK" ] && rm -rf -- "$WORK"
  return 0
}
trap cleanup EXIT

# run_launcher [VAR=value ...] -- args: the launcher in the project folder, with a private HOME and state dir.
run_launcher() {
  local envs=(); while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  (cd "$PROJ" && exec env HOME="$WORK/home" DOCKER_CONFIG="$DOCKER_CONFIG_DIR" XDG_STATE_HOME="$WORK/state" XDG_CONFIG_HOME="$WORK/config" \
     AGENT_POD_NO_UPDATE=1 ${envs[@]+"${envs[@]}"} "$LAUNCHER" "$AGENT" "$@")
}
# start_launcher [VAR=value ...] -- args: like run_launcher, in the background. LP is the launcher's own pid (the
# subshell execs it), so a signal sent to LP reaches the launcher and not a wrapper around it.
start_launcher() {
  local envs=(); while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  (cd "$PROJ" && exec env HOME="$WORK/home" DOCKER_CONFIG="$DOCKER_CONFIG_DIR" XDG_STATE_HOME="$WORK/state" XDG_CONFIG_HOME="$WORK/config" \
     AGENT_POD_NO_UPDATE=1 ${envs[@]+"${envs[@]}"} "$LAUNCHER" "$AGENT" "$@") &
  LP=$!; BG_PIDS+=("$LP")
}
# wait_running <container name>: wait until exactly that container runs (not just any agent-pod session).
wait_running() {
  local _; for _ in $(seq 1 240); do
    [ -n "$(sd ps -q --filter "name=^$1\$")" ] && return 0; sleep 0.5; done; return 1
}

echo "host uid:gid $HOST_UID:$HOST_GID, docker $(docker version -f '{{.Server.Version}}' 2>/dev/null), inner images: ${INNER_IMAGES[*]}"
echo "DOCKER=1 sessions use: $SD_NOTE"

section "pod image: the tools the pod and its Docker CLI need"
for a in claude copilot goose; do
  check "agent-pod:$a has its agent: $a --version" docker run --rm "agent-pod:$a" sh -c "$a --version"
  for t in "gh --version" "yq --version" "git --version" "docker --version" "docker compose version" "docker buildx version"; do
    check "agent-pod:$a has: $t" docker run --rm "agent-pod:$a" sh -c "$t"
  done
done
# pod-environment.md tells the agents which tools exist: every tool on its "Tools on PATH" line must be there, and the
# file must be where each agent looks for it.
ENV_TOOLS="$(sed -n 's/^Tools on PATH: //p' "$ROOT/pod-environment.md" | tr -d ' ' | tr ',' ' ')"
check "pod-environment.md lists its tools" test -n "$ENV_TOOLS"
for a in claude copilot goose; do
  for t in $ENV_TOOLS; do
    check "agent-pod:$a has the tool pod-environment.md names: $t" docker run --rm "agent-pod:$a" sh -c "command -v $t"
  done
  check "agent-pod:$a has /etc/claude-code/CLAUDE.md as in the repo" bash -c 'docker run --rm "$0" cat /etc/claude-code/CLAUDE.md | cmp -s - "$1"' "agent-pod:$a" "$ROOT/pod-environment.md"
  # for Copilot the same text with front matter that applies it to every file (a plain AGENTS.md there counted as nested)
  check "agent-pod:$a has the instructions for Copilot, applied to every file" bash -c 'docker run --rm "$0" cat /etc/agent-pod/pod-environment.instructions.md | cmp -s - <(printf -- "---\napplyTo: \"**\"\n---\n\n"; cat "$1")' "agent-pod:$a" "$ROOT/pod-environment.md"
  check "agent-pod:$a has no AGENTS.md in /etc/agent-pod" bash -c 'docker run --rm "$0" test ! -e /etc/agent-pod/AGENTS.md' "agent-pod:$a"
  # goose reads this one, from outside its mounted state dir
  check "agent-pod:$a has the instructions for goose at ~/.agents/AGENTS.md" bash -c 'docker run --rm "$0" cat /home/agent-pod/.agents/AGENTS.md | cmp -s - "$1"' "agent-pod:$a" "$ROOT/pod-environment.md"
  check "agent-pod:$a points Copilot at /etc/agent-pod" bash -c 'docker run --rm "$0" sh -c "echo \$COPILOT_CUSTOM_INSTRUCTIONS_DIRS" | grep -qx /etc/agent-pod' "agent-pod:$a"
done
# the label that makes the launcher rebuild a stale image is the hash install.sh computes now
for a in claude copilot goose; do
  # both values are fetched with their exit status and must be non-empty: two empty strings are not "the same hash"
  check "agent-pod:$a was built from the current repo (label agent-pod.build)" bash -c 'l="$(docker image inspect --format "{{index .Config.Labels \"agent-pod.build\"}}" "$0")" || exit 1; w="$("$1/install.sh" --build-hash)" || exit 1; [ -n "$w" ] && [ "$l" = "$w" ]' "agent-pod:$a" "$ROOT"
done
check "agent-pod:claude does not carry Copilot CLI" bash -c 'docker run --rm "$0" sh -c "command -v $1"; [ $? = 127 ]' agent-pod:claude copilot
check "agent-pod:copilot does not carry Claude Code" bash -c 'docker run --rm "$0" sh -c "command -v $1"; [ $? = 127 ]' agent-pod:copilot claude
check "agent-pod:goose does not carry Claude Code or Copilot CLI" bash -c 'for c in claude copilot; do docker run --rm "$0" sh -c "command -v $c"; [ $? = 127 ] || exit 1; done' agent-pod:goose

section "pinned sidecar image: the contract the launcher relies on"
PIN="$(grep -o 'docker:[0-9a-z.-]*-dind-rootless@sha256:[0-9a-f]\{64\}' "$LAUNCHER" | head -n1)"
check "launcher pins a rootless dind image by digest" test -n "$PIN"
if [ -n "$PIN" ]; then
  _t0=$SECONDS
  check "pull $PIN" bash -c 'for i in 1 2 3; do docker pull -q "$0" && exit 0; sleep 5; done; exit 1' "$PIN"
  echo "     (pull of the sidecar image, retries included, took $((SECONDS - _t0)) s)"
  contract() { docker run --rm --entrypoint sh "$PIN" -c "$1"; }
  check "user rootless is 1000:1000 (the derived image renumbers exactly this)" contract "grep -q '^rootless:x:1000:1000:' /etc/passwd"
  check "group rootless is 1000" contract "grep -q '^rootless:x:1000:' /etc/group"
  check "subuid and subgid ranges are keyed by the user name" contract "grep -q '^rootless:[0-9]*:65536' /etc/subuid && grep -q '^rootless:[0-9]*:65536' /etc/subgid"
  check "newuidmap and the entrypoint exist" contract "command -v newuidmap && command -v dockerd-entrypoint.sh"
  check "data dir /home/rootless/.local/share/docker is owned by 1000" contract "[ \"\$(stat -c %u /home/rootless/.local/share/docker)\" = 1000 ]"
  check "docker CLI in the sidecar image (the launcher probes readiness with it)" contract "command -v docker"
fi

section "session: DOCKER=1 (rootless sidecar, mTLS, inner containers, project writes)"
# One session runs all steps and prints "STEP ok|FAIL <name>" lines, so there is one sidecar start for them all.
POD_SCRIPT='
step() { local n="$1" out rc; shift; out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" = 0 ]; then echo "STEP ok $n"; else echo "STEP FAIL $n"; printf "%s\n" "$out" | tail -n 12 | sed "s/^/    | /"; fi; }
pick() { local r i t; for r in "$@"; do for i in 1 2 3; do t=$SECONDS; docker pull -q "$r" >/dev/null 2>&1 && { IMG="$r"; echo "TIMING pull of $r in the sidecar took $((SECONDS - t)) s"; return 0; }; sleep 3; done; done; return 1; }
info() { docker info >/dev/null 2>&1 && docker info -f "{{.SecurityOptions}}" | grep -q "name=rootless" && [ -n "$(docker info -f "{{.ServerVersion}}")" ]; }
tls_env() { [ "$DOCKER_TLS_VERIFY" = 1 ] && [ "$DOCKER_HOST" = tcp://dind:2376 ]; }
step docker-info-reports-rootless info
step tls-env-points-at-the-sidecar tls_env
pick "$@" && echo "STEP ok pull-inner-image" || { echo "STEP FAIL pull-inner-image"; exit 0; }
step inner-run docker run --rm "$IMG" echo inner-ok
inner_write() { docker run --rm -v "$PWD:$PWD" -w "$PWD" "$IMG" touch inner-root && [ "$(stat -c %u inner-root)" = "$(id -u)" ]; }
step inner-root-writes-the-project-as-the-host-user inner_write
inner_chown() { docker run --rm -v "$PWD:$PWD" -w "$PWD" "$IMG" sh -c "touch m && chown 5000:5000 m"; }
step inner-chown-to-another-uid inner_chown
inner_build() { printf "FROM %s\nRUN echo built > /built\n" "$IMG" > Dockerfile && docker build -q -t itest-build . >/dev/null && [ "$(docker run --rm itest-build cat /built)" = built ]; }
step inner-docker-build inner_build
compose_up() { printf "services:\n  s:\n    image: %s\n    command: [\"echo\", \"compose-ok\"]\n" "$IMG" > compose.yaml
  local out up dout down; out="$(docker compose up --abort-on-container-exit 2>&1)"; up=$?
  dout="$(docker compose down 2>&1)"; down=$?
  if [ "$up" = 0 ] && [ "$down" = 0 ] && grep -q compose-ok <<<"$out"; then return 0; fi
  # say why: step prints the last lines of what a failed check writes
  printf "%s\n" "$out" "$dout" "compose up exit $up, down exit $down"; return 1; }
step inner-docker-compose compose_up
'
SESSION_OUT="$WORK/session.out"
# The sidecar is gone when the session ends, so follow its log while it runs; it is shown if a step fails (a daemon that
# drops a request says so there and nowhere else).
SIDECAR_LOG="$WORK/sidecar.log"
_old_sidecars="$(sd ps -q --filter name=agent-pod-dind)"   # on the daemon the launcher uses; not one that was running before
( for _ in $(seq 1 180); do
    _id="$(sd ps -q --filter name=agent-pod-dind | grep -vxF -e "$_old_sidecars" | head -n1)"
    [ -z "$_id" ] || { sd logs -f "$_id" >"$SIDECAR_LOG" 2>&1; break; }; sleep 1; done ) &
BG_PIDS+=("$!")
run_launcher DOCKER=1 -- bash -c "$POD_SCRIPT" bash "${INNER_IMAGES[@]}" >"$SESSION_OUT" 2>&1; rc=$?
if [ "$rc" = 0 ]; then ok "session exits 0"; else fail "session exits 0 (got $rc)"; fi
session_failed=$([ "$rc" = 0 ] || echo 1)
while IFS= read -r line; do
  case "$line" in
    "STEP ok "*) ok "${line#STEP ok }" ;;
    "STEP FAIL "*) fail "${line#STEP FAIL }"; session_failed=1 ;;
  esac
done <"$SESSION_OUT"
[ "$(grep -c '^STEP ' "$SESSION_OUT")" -ge 8 ] || { fail "session ran all its steps"; session_failed=1; }
[ -z "$session_failed" ] || { echo "  session output:"; tail -n 60 "$SESSION_OUT" | indent
  echo "  sidecar log:"; tail -n 60 "$SIDECAR_LOG" 2>&1 | indent; }
grep '^TIMING ' "$SESSION_OUT" | sed 's/^TIMING /     (/; s/$/)/'

section "exit code of the pod is the exit code of the launcher"
run_launcher DOCKER=1 -- sh -c 'exit 7' >"$WORK/exit.out" 2>&1; rc=$?
if [ "$rc" = 7 ]; then ok "pod exit 7 -> launcher exit 7"; else fail "pod exit 7 -> launcher exit 7 (got $rc)"; tail -n 20 "$WORK/exit.out" | indent; fi

section "session: NET=allow (egress proxy: only the listed hosts, in a real pod)"
# localhost is a listed name that resolves to a non-public address: the proxy must refuse it (checked in its log, which says why),
# which needs no outside host. The canary is a server on the host's own 0.0.0.0: the pod must not reach it around the proxy.
NA_OUT="$WORK/netallow.out"; NA_FAIL0=$FAIL; NA_DONE="$PROJ/netallow.done"
CANARY_PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("", 0)); print(s.getsockname()[1])' 2>/dev/null)"
# The canary runs as a container with --network host, i.e. in the network namespace of the daemon, where the pod's bridge is: a rootless
# daemon has its own, and a server started on this host would then be unreachable for any pod and the probe would prove nothing.
if [ -n "$CANARY_PORT" ]; then docker run -d --rm --network host --name "$CANARY_NAME" agent-pod:claude python3 -m http.server "$CANARY_PORT" --bind 0.0.0.0 >/dev/null 2>&1 || CANARY_PORT=; fi
start_launcher NET=allow NET_ALLOW="pypi.org *.pypi.org *.pythonhosted.org localhost" -- bash -c '
p() { local n="$1" c rc; shift; c="$(curl -s -m 25 -o /dev/null -w "%{http_code}/%{http_connect}" "$@" 2>/dev/null)"; rc=$?; echo "$n $c rc=$rc"; }
echo "proxy-env $HTTPS_PROXY $https_proxy $NODE_USE_ENV_PROXY"
p https-allowed https://pypi.org/simple/
p http-allowed http://pypi.org/
p https-denied https://example.org/
# wildcard entry (the Copilot CLI list has one): subdomains match, the apex and a name that only ends in the same letters do not
p wildcard-sub https://files.pythonhosted.org/
# plain HTTP needs an origin whose own answer is not a 403 (files.pythonhosted.org says 403 itself), so this one is a redirect that only the origin sends
p wildcard-sub-http http://test.pypi.org/
p wildcard-apex https://pythonhosted.org/
p wildcard-lookalike https://xpythonhosted.org/
p http-denied http://example.org/
p https-ip-literal https://1.1.1.1/
p http-ip-literal http://1.1.1.1/
p https-other-port https://pypi.org:8443/
p connect-port-80 -p http://pypi.org/
p direct-by-name --noproxy "*" https://pypi.org/
p direct-by-ip --noproxy "*" https://1.1.1.1/
p private-name-http --noproxy "" http://localhost/
p private-name-connect --noproxy "" https://localhost/
# the agents are Node programs: fetch uses the proxy variables only with NODE_USE_ENV_PROXY=1, and how it speaks CONNECT to the proxy is
# not what curl does (an update of the node image or of Envoy could break this and nothing above would show it)
nf() { node -e "fetch(process.argv[1], {signal: AbortSignal.timeout(25000)}).then(r => console.log(process.argv[2], r.status)).catch(() => console.log(process.argv[2], \"failed\"))" "$1" "$2"; }
nf https://pypi.org/simple/ node-allowed
nf https://example.org/ node-denied
getent hosts example.org >/dev/null 2>&1 && echo dns-answers || echo dns-silent
claude --version >/dev/null 2>&1 && echo agent-starts || echo agent-fails
touch netallow.done; sleep 300' >"$NA_OUT" 2>&1
for _ in $(seq 1 240); do [ -e "$NA_DONE" ] && break; sleep 0.5; done
# This session's resources only: the launcher's run id starts with its pid (LP), so a session of someone else on this daemon cannot
# be picked up, and the network is the one the pod is attached to, not one found by its name.
NA_PROXY="$(docker ps -q --filter "name=agent-pod-proxy-$LP-")"; NA_POD="$(docker ps -q --filter "name=agent-pod-run-$LP-")"
NA_NET="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$NA_POD" 2>/dev/null | tr -d ' ')"
NA_SCOPE_OK=
if [ -n "$NA_PROXY" ] && [ -n "$NA_POD" ] && [ "$(wc -w <<<"$NA_PROXY")" -eq 1 ] && [ "$(wc -w <<<"$NA_POD")" -eq 1 ] && [[ "$NA_NET" == "agent-pod-int-$LP-"* ]]; then NA_SCOPE_OK=1; fi
# the proxy writes its access log in batches: wait for the line that tells why localhost was refused
for _ in $(seq 1 30); do NA_LOG="$(docker logs "$NA_PROXY" 2>&1 || true)"; grep -q 'dns_resolution_failure{address_denied}' <<<"$NA_LOG" && break; sleep 1; done
# The first address of the pod's network: where the gateway would be (the bridge has none in isolated mode).
NA_SUBNET="$(docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' "$NA_NET" 2>/dev/null)"
NA_GW="$(python3 -c 'import ipaddress, sys; print(ipaddress.ip_network(sys.argv[1]).network_address + 1)' "$NA_SUBNET" 2>/dev/null)"
NA_CANARY="$(docker exec "$NA_POD" curl -s -m 5 --noproxy '*' -o /dev/null -w '%{http_code}' "http://$NA_GW:$CANARY_PORT/" 2>/dev/null)"
kill -TERM "$LP" 2>/dev/null; wait "$LP" 2>/dev/null
na() { grep -qE "$1" "$NA_OUT"; }
check "NET=allow: the pod gets the proxy variables"            na '^proxy-env http://proxy:3128 http://proxy:3128 1$'
check "NET=allow: a wildcard entry lets a subdomain through (HTTPS)"  na '^wildcard-sub [0-9]+/200 rc=0$'
check "NET=allow: a wildcard entry lets a subdomain through (HTTP)"   na '^wildcard-sub-http 301/000 rc=0$'
check "NET=allow: a wildcard entry does not cover the apex"           na '^wildcard-apex 000/403 rc=56$'
check "NET=allow: a wildcard entry does not match a name that merely ends alike" na '^wildcard-lookalike 000/403 rc=56$'
check "NET=allow: HTTPS to a listed host works"                na '^https-allowed 200/200 rc=0$'
check "NET=allow: plain HTTP to a listed host works"           na '^http-allowed (200|301)/000 rc=0$'
check "NET=allow: HTTPS to another host is refused by the proxy (CONNECT 403)" na '^https-denied 000/403 rc=56$'
check "NET=allow: plain HTTP to another host gets 403"         na '^http-denied 403/000 rc=0$'
check "NET=allow: an IP address is refused (HTTPS and HTTP)"   bash -c "grep -qE '^https-ip-literal 000/403 ' '$NA_OUT' && grep -qE '^http-ip-literal 403/000 ' '$NA_OUT'"
check "NET=allow: a listed host on another port is refused by the proxy (CONNECT 403)" na '^https-other-port 000/403 '
check "NET=allow: CONNECT to port 80 is refused by the proxy (CONNECT 403)" na '^connect-port-80 000/403 '
check "NET=allow: without the proxy there is no way out (name and IP)" bash -c "grep -qE '^direct-by-name 000/000 rc=[1-9]' '$NA_OUT' && grep -qE '^direct-by-ip 000/000 rc=[1-9]' '$NA_OUT'"
check "NET=allow: a listed name that resolves to a non-public address is refused (503)" bash -c "grep -qE '^private-name-http 503/000 ' '$NA_OUT' && grep -qE '^private-name-connect 000/503 ' '$NA_OUT'"
check "NET=allow: ... and the proxy's log says it was the address (address_denied), not a failed connection" grep -q 'dns_resolution_failure{address_denied}' <<<"$NA_LOG"
check "NET=allow: Node's fetch works to a listed host through the proxy" na '^node-allowed 200$'
check "NET=allow: Node's fetch to another host fails"           na '^node-denied failed$'
check "NET=allow: the pod has no DNS of its own"               na '^dns-silent$'
check "NET=allow: the probes ran against this session's own proxy, pod and network" test -n "$NA_SCOPE_OK"
check "NET=allow: a server on the host is not reachable around the proxy (bridge address)" test -n "$NA_SCOPE_OK" -a -n "$CANARY_PORT" -a -n "$NA_GW" -a "$NA_CANARY" = 000
check "NET=allow: ... and the canary does run in the daemon's namespace" bash -c "[ -n '$CANARY_PORT' ] && [ \"\$(docker exec '$CANARY_NAME' curl -s -m 5 -o /dev/null -w '%{http_code}' 'http://127.0.0.1:$CANARY_PORT/')\" = 200 ]"
check "NET=allow: the agent starts"                            na '^agent-starts$'
docker rm -f "$CANARY_NAME" >/dev/null 2>&1 || true
[ "$FAIL" = "$NA_FAIL0" ] || { echo "  NET=allow session output:"; indent <"$NA_OUT"; echo "  proxy log:"; printf '%s\n' "$NA_LOG" | tail -n 30 | indent; echo "  canary: port '$CANARY_PORT' gateway '$NA_GW' answer '$NA_CANARY'"; }

section "cache (DOCKER_CACHE=1)"
CACHE_IMG=
for ref in "${INNER_IMAGES[@]}"; do
  if run_launcher DOCKER=1 DOCKER_CACHE=1 -- docker pull -q "$ref" >>"$WORK/cache1.out" 2>&1; then CACHE_IMG="$ref"; break; fi
done
check "first session pulled an inner image into the cache" test -n "$CACHE_IMG"
check "first session creates the cache volume $CACHE_VOL" grep -q "created new $CACHE_VOL" "$WORK/cache1.out"
check "cache volume exists" sd volume inspect "$CACHE_VOL"
run_launcher DOCKER=1 DOCKER_CACHE=1 -- docker image inspect "${CACHE_IMG:-none}" >"$WORK/cache2.out" 2>&1; rc=$?
check "second session reuses the cache" grep -q "reusing $CACHE_VOL" "$WORK/cache2.out"
if [ -n "$CACHE_IMG" ] && [ "$rc" = 0 ]; then ok "the pulled image is still in the cache"; else fail "the pulled image is still in the cache"; tail -n 10 "$WORK/cache2.out" | indent; fi

# The other agent in the same project folder shares the cache: one cache per project, not per agent.
AGENT=copilot run_launcher DOCKER=1 DOCKER_CACHE=1 -- docker image inspect "${CACHE_IMG:-none}" >"$WORK/cache3.out" 2>&1; rc=$?
check "the other agent reuses the same cache" grep -q "reusing $CACHE_VOL" "$WORK/cache3.out"
if [ -n "$CACHE_IMG" ] && [ "$rc" = 0 ]; then ok "the image pulled by the first agent is in the cache of the other"; else fail "the image pulled by the first agent is in the cache of the other"; tail -n 10 "$WORK/cache3.out" | indent; fi
AGENT=copilot run_launcher DOCKER=1 -- sh -c 'copilot --version && docker info >/dev/null' >"$WORK/copilot.out" 2>&1; rc=$?
if [ "$rc" = 0 ]; then ok "a Copilot CLI session with DOCKER=1 runs"; else fail "a Copilot CLI session with DOCKER=1 runs (exit $rc)"; tail -n 20 "$WORK/copilot.out" | indent; fi
# goose keeps config, data and state in one mounted dir: what goose itself writes (`goose info` logs to its state dir)
# lands in ~/.goose-pod on the host, not in the throwaway home. ~/.agents is read-only in the image; the dirs agents write
# there (global skills, goose's plugins) are mounts the host uid can write, and they persist on the host.
# the plugin source is in the project folder: the only host dir the pod sees
PLUG="$PROJ/plugsrc"; mkdir -p "$PLUG/skills/audit"
printf '{"name":"itest-plugin","version":"1.0.0"}\n' > "$PLUG/gemini-extension.json"
printf -- '---\nname: audit\ndescription: Audit\n---\nDo an audit.\n' > "$PLUG/skills/audit/SKILL.md"
(cd "$PLUG" && git init -q && git -c user.email=a@b -c user.name=n add . && git -c user.email=a@b -c user.name=n commit -qm i)
AGENT=goose run_launcher -- sh -c 'goose info && goose plugin install "$1" && mkdir -p "$HOME/.agents/skills/probe" "$HOME/.agents/agents" && echo s > "$HOME/.agents/skills/probe/SKILL.md" && echo a > "$HOME/.agents/agents/probe.md" && cat "$HOME/.agents/AGENTS.md" >/dev/null && gh config set editor probe' sh "$PLUG" >"$WORK/goose.out" 2>&1; rc=$?
check "a goose session succeeds and goose writes its log into the host state dir" bash -c '[ "$1" = 0 ] && [ -n "$(find "$2/state/goose/logs" -type f 2>/dev/null | head -n1)" ]' x "$rc" "$WORK/home/.goose-pod"
check "a goose plugin install works as the host uid and persists on the host" test -f "$WORK/config/agent-pod/goose-plugins/itest-plugin/skills/audit/SKILL.md"
check "gh's config (its login) written in a goose session does not land in the persistent state dir" bash -c '[ "$1" = 0 ] && [ ! -e "$2/config/gh" ]' x "$rc" "$WORK/home/.goose-pod"
check "a global skill written by goose persists on the host" test -f "$WORK/config/agent-pod/goose-skills/probe/SKILL.md"
check "a global agent definition written by goose persists on the host" test -f "$WORK/config/agent-pod/goose-agents/probe.md"
for a in claude copilot; do
  AGENT=$a run_launcher -- sh -c 'mkdir -p "$HOME/.agents/skills/probe" && echo s > "$HOME/.agents/skills/probe/SKILL.md"' >"$WORK/skills-$a.out" 2>&1; rc=$?
  check "a $a session can write a global skill in ~/.agents/skills, which persists on the host" bash -c '[ "$1" = 0 ] && [ -f "$2/agent-pod/$3-skills/probe/SKILL.md" ]' x "$rc" "$WORK/config" "$a"
done
check "a goose session has no config file mount and leaves ~/.config/agent-pod without goose.json" bash -c '[ ! -e "$1/agent-pod/goose.json" ]' x "$WORK/config"

section "a running cache session: exclusivity, TLS, SIGTERM"
start_launcher DOCKER=1 DOCKER_CACHE=1 -- sleep 300 >"$WORK/long.out" 2>&1
# This project's cache sidecar has a fixed name; its run label names the pod of the same session.
SIDE="agent-pod-dind-cache-$CACHE_HASH"; POD=
if wait_running "$SIDE"; then
  POD="agent-pod-run-$(sd inspect -f '{{index .Config.Labels "agent-pod.run"}}' "$SIDE")"
fi
if [ -n "$POD" ] && wait_running "$POD"; then ok "cache session is up"; else fail "cache session is up"; tail -n 30 "$WORK/long.out" | indent; fi
run_launcher DOCKER=1 DOCKER_CACHE=1 -- true >"$WORK/conflict.out" 2>&1; rc=$?
if [ "$rc" != 0 ] && grep -q "docker rm -f agent-pod-dind-cache-$CACHE_HASH" "$WORK/conflict.out"; then
  ok "a second session on the same cache is rejected with the leftover hint"
else fail "a second session on the same cache is rejected with the leftover hint (rc $rc)"; tail -n 10 "$WORK/conflict.out" | indent; fi
check "the first session is unaffected" test -n "$(sd ps -q --filter "name=^${POD:-none}\$")"

if [ -n "$(sd ps -q --filter "name=^$SIDE\$")" ]; then
  NET="$(sd inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$SIDE")"
  CERTS="$(sd inspect -f '{{range .Mounts}}{{if eq .Destination "/certs"}}{{.Name}}{{end}}{{end}}' "$SIDE")"
  tls() { sd run --rm --network "$NET" -v "$CERTS:/certs:ro" --entrypoint sh agent-pod:claude -c "$1"; }
  tls_out="$(tls 'curl -s -m 5 http://dind:2376/_ping' 2>&1)"
  check "plain HTTP on 2376 is refused (HTTPS server)" grep -q 'HTTP request to an HTTPS server' <<<"$tls_out"
  # Only the expected curl exit code counts as a refusal: 7 connection refused, 35/56 TLS handshake or alert. A
  # setup failure (exit 99 below), DNS (6) or a timeout (28) must not pass for one.
  refused() { local codes="$1" d="$2" rc; tls "$3" >/dev/null 2>&1; rc=$?
    case " $codes " in *" $rc "*) ok "$d (curl exit $rc)" ;; *) fail "$d (exit $rc, expected one of: $codes)" ;; esac; }
  refused "7" "port 2375 is closed" 'curl -s -m 5 http://dind:2375/_ping'
  refused "35 56" "TLS without a client certificate is refused" 'curl -s -m 5 --cacert /certs/client/ca.pem https://dind:2376/_ping'
  refused "35 56" "a client certificate from another CA is refused" 'cd /tmp && openssl req -x509 -newkey rsa:2048 -nodes -keyout k.pem -out c.pem -subj /CN=other -days 1 >/dev/null 2>&1 || exit 99; curl -s -m 5 --cacert /certs/client/ca.pem --cert c.pem --key k.pem https://dind:2376/_ping'
  ping_out="$(tls 'curl -s -m 5 --cacert /certs/client/ca.pem --cert /certs/client/cert.pem --key /certs/client/key.pem https://dind:2376/_ping' 2>&1)"
  check "the pod's own credentials are accepted" test "$ping_out" = OK
else
  fail "found the cache session's sidecar for the TLS checks"
fi
kill -TERM "$LP" 2>/dev/null; wait "$LP" 2>/dev/null; rc=$?
if [ "$rc" = 143 ]; then ok "SIGTERM to the launcher -> exit 143"; else fail "SIGTERM to the launcher -> exit 143 (got $rc)"; tail -n 20 "$WORK/long.out" | indent; fi

section "cache pruning (DOCKER_CACHE_MAX_AGE_DAYS)"
check "volume for the prune test is created" sd volume create "$PRUNE_VOL"
mkdir -p "$WORK/state/agent-pod/caches"; touch -d '3 days ago' "$WORK/state/agent-pod/caches/$PRUNE_VOL" 2>/dev/null \
  || touch -t "$(date -d '3 days ago' +%Y%m%d%H%M 2>/dev/null || date -v-3d +%Y%m%d%H%M)" "$WORK/state/agent-pod/caches/$PRUNE_VOL"
run_launcher DOCKER=1 DOCKER_CACHE=1 DOCKER_CACHE_MAX_AGE_DAYS=1 -- true >"$WORK/prune.out" 2>&1; rc=$?
if [ "$rc" = 0 ]; then ok "the session that prunes starts and ends normally"
else fail "the session that prunes starts and ends normally (exit $rc)"; tail -n 20 "$WORK/prune.out" | indent; fi
check_not "a cache unused for longer than the limit is removed" sd volume inspect "$PRUNE_VOL"
check "the current project's cache is kept" sd volume inspect "$CACHE_VOL"

section "git credentials"
# Create a credentials file outside the project with fake tokens
CREDS_DIR="$(mktemp -d "$WORK/credentials.XXXXXX")"
CREDS_FILE="$CREDS_DIR/creds"
printf 'https://test-user:S3CRET-TOKEN-0001@github.com\nhttps://test-user2:S3CRET-TOKEN-0002@gitlab.com\nhttps://test-user3:S3CRET-TOKEN-0003@git.example.com:8443\n' > "$CREDS_FILE"
cp "$CREDS_FILE" "$WORK/creds.before"

# Build a script that tests all git credential functionality in one session
POD_SCRIPT='
# Test git credential fill for each host
for host in github.com gitlab.com git.example.com:8443; do
  case "$host" in
    gitlab.com) expected_user="test-user2" expected_pass="S3CRET-TOKEN-0002" ;;
    git.example.com:8443) expected_user="test-user3" expected_pass="S3CRET-TOKEN-0003" ;;
    *) expected_user="test-user" expected_pass="S3CRET-TOKEN-0001" ;;
  esac
  _git_out=$(printf "protocol=https\nhost=%s\n\n" "$host" | GIT_TERMINAL_PROMPT=0 git credential fill)
  fill_rc=$?
  # Extract only username and password lines, ignoring protocol and host
  result=$(printf "%s" "$_git_out" | grep -E "^(username|password)=") || result=""
  expected="username=$expected_user
password=$expected_pass"
  if [ "$result" = "$expected" ] && [ "$fill_rc" = 0 ]; then
    echo "STEP ok git credential fill returns correct user and password for $host"
  else
    echo "STEP FAIL git credential fill returns correct user and password for $host"
    echo "  expected: $expected"
    echo "  got: $result"
    echo "  exit code: $fill_rc"
  fi
done

# Test unknown host with git credential fill exits non-zero and prints no password
_git_out=$(printf "protocol=https\nhost=unknown.example.com\n\n" | GIT_TERMINAL_PROMPT=0 git credential fill)
fill_rc=$?
# Extract only username and password lines, ignoring protocol and host
result=$(printf "%s" "$_git_out" | grep -E "^(username|password)=") || result=""
if [ "$fill_rc" != 0 ] && ! echo "$result" | grep -q "^password="; then
  echo "STEP ok unknown host fill exits non-zero with no password"
else
  echo "STEP FAIL unknown host fill exits non-zero with no password"
  echo "  exit code: $fill_rc"
  echo "  got: $result"
fi

# Keep ONE direct helper call for the unknown host (prints nothing, exit 0)
result=$(printf "protocol=https\nhost=unknown.example.com\n\n" | /usr/local/bin/git-credential-agent-pod get)
if [ -z "$result" ]; then
  echo "STEP ok unknown host helper returns nothing"
else
  echo "STEP FAIL unknown host helper returns nothing"
  echo "  got: $result"
fi

# Test approve and reject leave the file byte-identical
cp /run/agent-pod/git-credentials /tmp/creds-backup
printf "protocol=https\nhost=github.com\nusername=test-user\npassword=S3CRET-TOKEN-0001\n\n" | git credential approve
approve_rc=$?
printf "protocol=https\nhost=github.com\n\n" | git credential reject
reject_rc=$?
if [ "$approve_rc" = 0 ] && [ "$reject_rc" = 0 ] && cmp -s /run/agent-pod/git-credentials /tmp/creds-backup; then
  echo "STEP ok approve and reject leave the credentials file byte-identical"
else
  echo "STEP FAIL approve and reject leave the credentials file byte-identical"
  echo "  approve exit code: $approve_rc"
  echo "  reject exit code: $reject_rc"
fi
rm -f /tmp/creds-backup

# Test gh is the wrapper
gh_path=$(command -v gh)
if [ "$gh_path" = "/usr/local/bin/gh" ]; then
  echo "STEP ok gh is the wrapper in the pod"
else
  echo "STEP FAIL gh is the wrapper in the pod"
  echo "  got: $gh_path"
fi

# Test that the fake tokens do not appear in the environment
if ! env | grep -q "S3CRET-TOKEN"; then
  echo "STEP ok fake tokens do not appear in pod environment"
else
  echo "STEP FAIL fake tokens do not appear in pod environment"
  env | grep "S3CRET-TOKEN"
fi
'

# Run the session with the credentials file
run_launcher AGENT_POD_GIT_CREDENTIALS="$CREDS_FILE" -- sh -c "$POD_SCRIPT" sh >"$WORK/git-creds.out" 2>&1; rc=$?
if [ "$rc" = 0 ]; then ok "git credentials session exits 0"; else fail "git credentials session exits 0 (got $rc)"; tail -n 20 "$WORK/git-creds.out" | indent; fi

# Check the output for the expected STEP lines
session_failed=$([ "$rc" = 0 ] || echo 1)
while IFS= read -r line; do
  case "$line" in
    "STEP ok "*) ok "${line#STEP ok }" ;;
    "STEP FAIL "*) fail "${line#STEP FAIL }"; session_failed=1 ;;
  esac
done <"$WORK/git-creds.out"
[ "$(grep -c '^STEP ok ' "$WORK/git-creds.out")" -eq 8 ] || { fail "git credentials session ran all its steps"; session_failed=1; }
[ -z "$session_failed" ] || { echo "  session output:"; tail -n 60 "$WORK/git-creds.out" | indent; }

# Check that the credentials file on the host is unchanged
cmp -s "$CREDS_FILE" "$WORK/creds.before" && ok "the credentials file on the host is unchanged" || fail "the credentials file on the host is unchanged"

# Test that credential.helper reset prevents store from writing to pod
# Create a gitconfig with helper = store
GITCONFIG_DIR="$(mktemp -d "$WORK/gitconfig.XXXXXX")"
GITCONFIG_FILE="$GITCONFIG_DIR/gitconfig"
printf '[credential]\n\thelper = store\n' > "$GITCONFIG_FILE"

# Run a session with both credentials and gitconfig
POD_SCRIPT_T1='
# Test that store helper does not write to pod when our helper resets it first
printf "protocol=https\nhost=github.com\nusername=test-user\npassword=S3CRET-TOKEN-T1\n\n" | git credential approve
approve_rc=$?
if [ "$approve_rc" = 0 ] && [ ! -f "$HOME/.git-credentials" ]; then
  echo "STEP ok credential helper reset prevents store from writing to pod"
else
  echo "STEP FAIL credential helper reset prevents store from writing to pod"
  echo "  approve exit code: $approve_rc"
  echo "  .git-credentials exists: $[ -f "$HOME/.git-credentials" ]"
  if [ -f "$HOME/.git-credentials" ]; then
    echo "  contents:"
    cat "$HOME/.git-credentials"
  fi
fi
'

run_launcher AGENT_POD_GIT_CREDENTIALS="$CREDS_FILE" AGENT_POD_GITCONFIG="$GITCONFIG_FILE" -- sh -c "$POD_SCRIPT_T1" sh >"$WORK/git-creds-t1.out" 2>&1; rc=$?
if [ "$rc" = 0 ]; then ok "git credentials helper-reset session exits 0"; else fail "git credentials helper-reset session exits 0 (got $rc)"; tail -n 20 "$WORK/git-creds-t1.out" | indent; fi

# Check the output for the expected STEP line
while IFS= read -r line; do
  case "$line" in
    "STEP ok "*) ok "${line#STEP ok }" ;;
    "STEP FAIL "*) fail "${line#STEP FAIL }" ;;
  esac
done <"$WORK/git-creds-t1.out"

# Clean up
rm -rf "$CREDS_DIR" "$GITCONFIG_DIR"

section "nothing left behind"
LEAKS=; SNAP_OK=
for _ in $(seq 1 30); do
  if NOW="$(snapshot)"; then SNAP_OK=1; LEAKS="$(leaks_of "$NOW")"; [ -z "$LEAKS" ] && break; else SNAP_OK=; fi
  sleep 1
done
if [ -z "$SNAP_OK" ]; then fail "cleanup could not be verified: listing the Docker resources failed"
elif [ -z "$LEAKS" ]; then ok "the tests left no container, network or certificate volume behind"
else fail "the tests left resources behind"; printf '%s\n' "$LEAKS" | indent; fi

section_end
echo; echo "time per section (not asserted):"; printf '%s' "$SEC_TIMES" | indent
echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
