# Egress allowlist: the forward proxy (spike for #74)

Result of the spike behind #41. It picks the proxy for `NET=allow` and records what was measured, so that #75 and the
issues after it start from facts. Everything below was run in a rootless Docker daemon (29.10.1) with the published
base image (`ghcr.io/alfsch/agent-pod-base`) as the client, not through the launcher: the launcher part is #75.

## Decision

Implemented in the launcher as `NET=allow` (#75): `PROXY_IMAGE`, the generated `virtual_hosts` configuration and the run
lifecycle there follow this note; `tests/integration.sh` runs the matrix below in a real pod.

**Envoy with the allowlist as `virtual_hosts`** (decided by the repository owner after the comparison below),
pinned by tag and digest:

```
envoyproxy/envoy:distroless-v1.40.2@sha256:09ca6f2140a61ad8df11779a4a30d52b48433d444466328494f9188c9c35eded
```

Why: official distroless image (171 MB, no shell), runs with no capabilities as user 65532, one JSON log line per request,
and it passed the whole matrix including refusing names that resolve to non-public addresses (`resolved_address_filter`,
which needs a recent release: keep the pin and test an update). The config that passed is under "Envoy setup"
below; the launcher generates it from the allowlist (one `tunnel` and one `plain` virtual host, a catch-all `403`), checks
it with `envoy --mode validate` and mounts it read-only. Its costs are a longer config than squid's, a `503` instead of
`403` for a refused private name, and that every allowed name appears as `x`, `x:80` and `x:443`.

**Squid** was the first candidate and also passes everything; it stays documented below as the fallback (it needs five
capabilities added back, a 338 MB image with a shell and a `deny !allowed` rule before `private_dst`, see its DNS note):

```
ubuntu/squid:6.6-24.04_edge@sha256:d9c34c5ab74c6dd41cf1070d9b4221aac072e67e983527ca2d41512958f77506
```

Squid 6.14 on Ubuntu 24.04 LTS, 338 MB, rebuilt on 2026-11-18. It starts in about a second. Renovate can follow it with a
regex manager in the same way as the DIND image in the launcher (the digest changes with a rebuild).

Why not the others (the comparison with Envoy, HAProxy and linkerd2-proxy is in its own section below):

- **tinyproxy** (13 MB, alpine package 1.11.3) has a host filter that would do, but it exits at start with
  `filter file: Permission denied`, as root and as `nobody`, with the file mounted and with the file baked into the
  image. Not investigated further. It is the better fit by size, so it is worth another look only if the size of squid
  becomes a problem.
- **`ubuntu/squid:7.2-26.04`** (the current stable line) cannot be pulled by a rootless daemon: one layer holds a
  directory owned by UID 584792, outside the sidecar's subordinate ID range (`failed to Lchown ... invalid argument`).
  The sidecar of the launcher is rootless too, so do not move to the 26.04 line without testing the pull again.
- **`ubuntu/squid:latest`** is a build from 2025-11-24 (squid 6.13). Do not use it: the tag is old.
- There is no `_stable` tag for 24.04; `_edge` is the channel Canonical keeps patched.

## Comparison: Envoy, HAProxy, linkerd2-proxy, g3proxy

The same client matrix, run against each proxy in a hardened container (read-only root, `--cap-drop ALL`,
`no-new-privileges`) on the same internal network. Squid, Envoy and g3proxy pass everything; HAProxy and linkerd2-proxy do not.

| | squid 6.14 (24.04) | Envoy 1.40.2 distroless | HAProxy 3.2.29 alpine | linkerd2-proxy 2.210 | g3proxy 1.12.4 alpine |
|---|---|---|---|---|---|
| official image | yes (Canonical) | yes | yes | yes (mesh sidecar) | **no**: built from source (16 min here) |
| image, unpacked | 338 MB, has a shell | 171 MB, no shell, user 65532 | 58.6 MB, has a shell | 78.7 MB | 59.6 MB, has a shell |
| runs read-only, non-root | with 5 capabilities added back | with **no** capabilities | with no capabilities | does not start (below) | with no capabilities, user 65532 |
| plain HTTP allow / deny by host | yes | yes | yes | not applicable | yes |
| HTTPS (`CONNECT`) allow / deny by host | **yes** | **yes** | **no** (below) | not applicable | **yes** |
| other port refused | yes (`Safe_ports`, `SSL_ports`) | yes (in the RBAC regex) | yes | | yes, but **also for `CONNECT` to 80** (one port list for all requests; squid and Envoy allow `CONNECT` on 443 only) |
| IP literal refused | yes (`ipliteral` rule) | yes (not in the list) | yes (not in the list) | | yes (not in the list) |
| **name that resolves to a non-public address refused** | **yes** (`dst` ACL, `403`) | **yes** (`resolved_address_filter`, `503`; the first attempts below missed it) | yes (`do-resolve`) | | **yes** (`egress_network_filter`, loopback and link-local forbidden by default) |
| `Host` header different from the URL | the URL decides, `Host` is kept (not checked further) | the URL decides, `Host` is kept (not checked further) | `400` | | the URL decides, `Host` is kept (the documentation says so) |
| denied-request log | text line, `TCP_DENIED`, from the image's entrypoint | one JSON line per request with `code` and `details` (`rbac_access_denied_matched_policy[none]` is the RBAC variant only; the chosen `virtual_hosts` variant logs `direct_response` for a refused name), on stdout | `httplog` line, status `403` | | one `key: value` line per request on stdout: `reason: ForbiddenByRule`, `upstream: host:port`, `method`, `uri`, `rsp_status`; `stage: Created` for a host or port refusal, `Connecting` for an address refusal |
| allowlist as written by the launcher | one name per line (`.example.org` for a domain) | a regular expression inside generated YAML | a regular expression inside the config | | YAML lists: `exact_match` names and `child_match` parent domains (the parent itself is allowed too) |

**Envoy** (`envoyproxy/envoy:distroless-v1.40.2@sha256:09ca6f2140a61ad8df11779a4a30d52b48433d444466328494f9188c9c35eded`,
official, with `contrib` variants). It passed the whole matrix on the first try with a dynamic forward proxy cluster, an
RBAC filter for the host and port, and the `CONNECT` matcher, running with **no** capabilities as user 65532 and with no
shell in the image. The `DnsCacheConfig` of the dynamic forward proxy has `resolved_address_filter`, a matcher
(`type.matcher.v3.AddressMatcher`, a list of CIDR ranges) that removes matching addresses from a DNS answer; if nothing is
left the resolution fails. With it a name resolving to `10.0.2.2` is refused for plain HTTP and for `CONNECT`: `503`, log
details `dns_resolution_failure{address_denied}`, `upstream: null` (no connection was tried). The client sees `503` and not
`403`, which the `pod-environment.md` sentence must cover. **Correction:** an earlier version of this note said Envoy could
not do this. That came from reading the page of the filter ("assumes that the upstream is trusted"), trying an RBAC filter
as an upstream HTTP filter (it does not see the upstream address) and the RBAC network filter as an upstream filter (not
registered), and not reading the page of `DnsCacheConfig`, where the field is. The filter was added in a recent release;
it works in 1.40.2, which is the version tested, so keep the pin.

**Allowlist as `virtual_hosts` instead of RBAC** (tested, same image and run options). Three virtual hosts: `tunnel` with
`name:443` domains (the `connect_matcher` route and a `/` route), `plain` with `name` and `name:80` domains (a `/` route
and an explicit `403` for `CONNECT`: without it a `CONNECT` to port 80 finds no route and Envoy answers `404
route_not_found`, which the denied-log filter for #79 would miss; measured: `403`, `direct_response`), and a catch-all `*` with `direct_response: 403`; wildcards are `*.x:443`
and `*.x`. The RBAC filter is dropped, the rest (dynamic forward proxy, `resolved_address_filter`) is unchanged. Result: the
whole client matrix passes with the same status codes, a name resolving to `10.0.2.2` gets `503` for HTTP and `CONNECT`,
`http://pypi.org:8080` and `CONNECT pypi.org:80` are refused, host names are matched case-insensitively (`PyPI.org` works),
and `pythonhosted.org` itself is refused when only `*.pythonhosted.org` is listed (g3proxy's `child_match` allows the parent
as well; list both in either design if the parent is needed). A trailing dot (`pypi.org.`) is refused (fail closed) in both
variants. As with RBAC, a different `Host` header on a plain request does not matter, the URL decides. The list is domains,
not a regular expression, so the launcher needs no escaping, but every name appears twice or three times (`x`, `x:80`,
`x:443`), and an entry has to be added in both the `tunnel` and the `plain` host. This is the better of the two Envoy
variants for a generated file.

Remaining costs of Envoy: the allowlist is a regular expression inside generated YAML (the launcher must escape it), the
configuration is long (about 100 lines, below), memory was not measured, and a block of a private address shows as `503`.

**HAProxy** (`haproxy:3.2-alpine`, 3.2.29). With `http-request do-resolve` it resolves the name itself, so refusing
private addresses works (a name resolving to `10.0.2.2` got `403`), and it rejects a `Host` header that disagrees with the
URL (`400`). It does not terminate a `CONNECT` tunnel: it sends the `CONNECT` on to the destination as an ordinary request,
the HTTPS server answers with non-HTTP bytes and the client gets `502` (termination flags `PH--`). So it can filter plain
HTTP only; HTTPS through `HTTPS_PROXY` does not work, which is most of the traffic. (Filtering HTTPS by SNI in `mode tcp`
works only for traffic that is redirected to it, not for an explicit proxy.) The config also needed the request line (`url`)
for the `CONNECT` authority: HAProxy normalises the `Host` header and strips `:443`.

**linkerd2-proxy** (`ghcr.io/linkerd/proxy:stable-2.14.10`, proxy 2.210.4) is a service-mesh sidecar, not a forward proxy.
The image starts `linkerd2-proxy-identity`, which stops with `no end entity directory specified`; started directly the proxy
refuses to run without identity (`LINKERD2_PROXY_IDENTITY_DISABLED is no longer supported. Identity is must be enabled`) and
wants the destination and policy services of a Linkerd control plane (Kubernetes). From its design (not tested) it takes
traffic redirected to it and works from the original destination address, it has no `HTTPS_PROXY` mode, and its egress
policies are part of the Kubernetes control plane. It is not an option without a cluster.

**g3proxy** (ByteDance, Rust, `g3proxy-v1.12.4`, tag object `53ab0e1e83a1667d45efbdbff3f7e9781107a130`, July 2026). The
only one besides squid that passed the whole matrix, with its own means for each point: a destination host filter
(`dst_host_filter_set`: `exact_match` and `child_match`, a rule set needs at least two rules), a destination port filter,
and an `egress_network_filter` on the resolved address (a name resolving to `10.0.2.2` got `403` for plain HTTP and
`CONNECT`; the default already forbids loopback and link-local, the private ranges have to be added). Its log is the most
useful of the five for #79: every request is one line with the reason, the `upstream` and the stage. What stands against it:

- **No official image.** Releases are source only; the packages are on Cloudsmith (the repository name was not found),
  and the project's `alpine.Dockerfile` compiles it, which took 16 minutes 23 seconds on 12 CPUs. We would build, publish
  and sign a second image, and rebuild it for every release: `AGENTS.md` today publishes only the base image, and Renovate
  can follow the git tag but not an image.
- Its port filter covers every request, so a `CONNECT` to an allowed host's port 80 is accepted (squid and Envoy refuse it).
- Much smaller user base than squid; a Rust code base of this size is a supply-chain cost to review.
- Not tested: running it read-only with a shell-less image, memory, load.

If an image can be published and the 16-minute build accepted, g3proxy is the stronger technical fit (small, no
capabilities, native address filter, structured log). Squid is the choice that needs nothing built by us.

Not measured for any of them: memory, behaviour under load, and the three agents through the proxy.

### Envoy setup (`virtual_hosts` variant, the chosen one)

```
docker run -d --name agent-pod-proxy-<run> --network agent-pod-ext-<run> \
  --read-only --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp:mode=1777 \
  -v <envoy.yaml>:/etc/envoy/envoy.yaml:ro envoyproxy/envoy:distroless-v1.40.2
docker network connect --alias proxy agent-pod-int-<run> agent-pod-proxy-<run>
```

```yaml
static_resources:
  listeners:
  - name: proxy
    address: {socket_address: {address: 0.0.0.0, port_value: 3128}}
    filter_chains:
    - filters:
      - name: envoy.filters.network.http_connection_manager
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
          stat_prefix: proxy
          http_protocol_options: {allow_absolute_url: true}
          upgrade_configs: [{upgrade_type: CONNECT}]
          access_log:
          - name: envoy.access_loggers.stdout
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.access_loggers.stream.v3.StdoutAccessLog
              log_format:
                json_format:
                  time: "%START_TIME%"
                  client: "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%"
                  method: "%REQ(:METHOD)%"
                  host: "%REQ(:AUTHORITY)%"
                  code: "%RESPONSE_CODE%"
                  flags: "%RESPONSE_FLAGS%"
                  details: "%RESPONSE_CODE_DETAILS%"
                  upstream: "%UPSTREAM_HOST%"
          route_config:
            name: all
            virtual_hosts:
            - name: tunnel
              domains: ["pypi.org:443", "registry.npmjs.org:443", "github.com:443", "*.pythonhosted.org:443", "*.nip.io:443"]
              routes:
              - match: {connect_matcher: {}}
                route: {cluster: dfp, upgrade_configs: [{upgrade_type: CONNECT, connect_config: {}}]}
              - match: {prefix: "/"}
                route: {cluster: dfp}
            - name: plain
              domains: ["pypi.org", "registry.npmjs.org", "github.com", "*.pythonhosted.org", "*.nip.io", "pypi.org:80", "registry.npmjs.org:80", "github.com:80", "*.pythonhosted.org:80", "*.nip.io:80"]
              routes:
              - match: {connect_matcher: {}}
                direct_response: {status: 403}
              - match: {prefix: "/"}
                route: {cluster: dfp}
            - name: denied
              domains: ["*"]
              routes:
              - match: {prefix: "/"}
                direct_response: {status: 403}
              - match: {connect_matcher: {}}
                direct_response: {status: 403}
          http_filters:
          - name: envoy.filters.http.dynamic_forward_proxy
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.dynamic_forward_proxy.v3.FilterConfig
              dns_cache_config: &dns
                name: dns
                dns_lookup_family: V4_ONLY
                resolved_address_filter:
                  ranges:
                  - {address_prefix: 0.0.0.0, prefix_len: 8}
                  - {address_prefix: 10.0.0.0, prefix_len: 8}
                  - {address_prefix: 100.64.0.0, prefix_len: 10}
                  - {address_prefix: 127.0.0.0, prefix_len: 8}
                  - {address_prefix: 169.254.0.0, prefix_len: 16}
                  - {address_prefix: 172.16.0.0, prefix_len: 12}
                  - {address_prefix: 192.168.0.0, prefix_len: 16}
          - name: envoy.filters.http.router
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
  clusters:
  - name: dfp
    lb_policy: CLUSTER_PROVIDED
    cluster_type:
      name: envoy.clusters.dynamic_forward_proxy
      typed_config:
        "@type": type.googleapis.com/envoy.extensions.clusters.dynamic_forward_proxy.v3.ClusterConfig
        dns_cache_config: *dns
```

The `nip.io` entries are only there for the private-name test and are not part of a real
list. `envoy --mode validate -c <file>` checks a generated file before it is used. A `CONNECT` authority carries the port, so the `tunnel` host lists `name:443` only; IP literals never match a name and reach the catch-all.

## Setup used (squid)

An `--internal` network (no route out) for the pod and a normal one for the way out. The proxy is attached to both, the
pod to the internal one only. The pod reaches the proxy by name.

```
docker network create --internal agent-pod-int-<run>
docker network create agent-pod-ext-<run>
docker run -d --name agent-pod-proxy-<run> --network agent-pod-ext-<run> \
  --read-only --cap-drop ALL --cap-add SETUID --cap-add SETGID --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
  --security-opt no-new-privileges \
  --tmpfs /var/log/squid:mode=1777 --tmpfs /var/spool/squid:mode=1777 --tmpfs /run:mode=1777 \
  --tmpfs /tmp:mode=1777 --tmpfs /etc/ssl/private \
  -v <squid.conf>:/etc/squid/squid.conf:ro -v <allowed.txt>:/etc/squid/allowed.txt:ro <image>
docker network connect --alias proxy agent-pod-int-<run> agent-pod-proxy-<run>
```

Notes from getting it to run:

- The five capabilities are what the entrypoint needs to drop from root to the `proxy` user (UID 13). A first attempt with
  no capability at all (and the `tmpfs` mounts at their default mode) exited with status 134; a second one with the five
  but default `tmpfs` mode could not open its log (`Permission denied`), hence `mode=1777`. Which of the five can be left
  out was not tried.
- The image tails its access log to its own stdout, so `docker logs` carries it. A config that sends the access log to
  `/dev/stdout` makes squid exit silently (it cannot open that device as `proxy`).
- `via off` only logs a warning (`HTTP requires the use of Via`), so it is left out.
- Squid tries to open an ICMP socket and logs `FATAL: Unable to open any ICMP sockets` (not fatal). `pinger_enable off`
  is meant to stop that; it was added after the last full run and is **not verified**.
- A config file the proxy has to read must be readable by the user inside (the files are not secret).

### `squid.conf`

```
http_port 3128
acl allowed dstdomain "/etc/squid/allowed.txt"
acl SSL_ports port 443
acl Safe_ports port 80 443
acl CONNECT method CONNECT
acl ipliteral dstdom_regex ^[0-9.]+$ ^\[.*\]$
acl private_dst dst 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 ::1 fc00::/7 fe80::/10
http_access deny ipliteral
http_access deny !allowed
http_access deny !Safe_ports
http_access deny private_dst
http_access deny CONNECT !SSL_ports
http_access allow allowed
http_access deny all
access_log /var/log/squid/access.log
cache deny all
forwarded_for delete
pinger_enable off
```

`allowed.txt` has one entry per line: `pypi.org` matches exactly that host, `.pythonhosted.org` matches the domain and all
its subdomains.

## What was measured

Client: the base image on the internal network, with `HTTP_PROXY`, `HTTPS_PROXY`, `http_proxy` and `https_proxy` all set
to the proxy (both spellings, see the launcher requirements: `curl` reads only `http_proxy` for plain HTTP). The same checks gave
the same result with an unhardened container (`ubuntu/squid:latest`, squid 6.13), with the hardened container above, and
with the pinned image (squid 6.14 on 24.04, hardened).

| Check | Result |
|---|---|
| plain HTTP to an allowed host (`http://pypi.org`) | works (301) |
| HTTPS to an allowed host (`pypi.org`, `github.com`) | works (200) |
| wildcard entry (`.pythonhosted.org`, `files.pythonhosted.org`) | works |
| plain HTTP to another host | `403` from the proxy |
| HTTPS to another host | `CONNECT` refused, `403` |
| HTTPS to an **IP address** through the proxy (`1.1.1.1`) | refused (the `ipliteral` rule) |
| allowed host on another port (`pypi.org:8443`, `CONNECT`) | refused (only 443 for `CONNECT`) |
| allowed host on another port, plain HTTP (`http://pypi.org:8080`) | refused with the `Safe_ports` rule (80 and 443); without it the proxy forwards it |
| an allowed **name that resolves to a private address** (`10.0.2.2.nip.io` with `.nip.io` allowed; `10.0.2.2` is the rootless daemon's gateway) | without the `private_dst` rule: passes the rules (`503`, the proxy tried to connect; a refusal is `403`); with it: `403` for plain HTTP and for `CONNECT` |
| a subdomain of an exact entry (`www.github.com` with `github.com`) | refused: write `.github.com` to allow both |
| bypass: `curl --noproxy '*'` by name | `Could not resolve host` |
| bypass: by IP address (`1.1.1.1:443`) | `Failed to connect` |
| bypass: UDP to an outside resolver (`8.8.8.8:53`) | `Network is unreachable` |
| bypass: the system resolver for an outside name | `Temporary failure in name resolution` |

So a client that ignores the proxy fails closed, and so does DNS: there is no DNS channel from the pod either.

### How clients report a denied host

| Client | What it shows |
|---|---|
| `curl` | `CONNECT tunnel failed, response 403` (HTTP: a `403` with squid's error page) |
| `git` | `unable to access ...: CONNECT tunnel failed, response 403` |
| `npm` | `E403 403 Forbidden - GET https://...` |
| `pip` | retries, `ProxyError ... Tunnel connection failed: 403 Forbidden`, then **`Could not find a version that satisfies the requirement ... (from versions: none)`**: the last line is misleading, the warnings above it are the clue |
| `python` (`urllib`) | `URLError: Tunnel connection failed: 403 Forbidden` |
| `node` (`fetch`) | see below |

All of them say `403` somewhere, and none says "not in the allowlist": the sentence for `pod-environment.md` (#81) has to
name `403` and "Tunnel connection failed" as the sign.

### The denied-request log

**Envoy (chosen).** One JSON line per request on stdout (fields in the config above: `time`, `client`, `method`, `host`,
`code`, `flags`, `details`, `upstream`). A denied request is a line with `code` `403` (not on the list: `details` is
`direct_response`, the method and `host` say what was asked, `CONNECT` carries the port) or `503` with
`details: dns_resolution_failure{address_denied}` (an allowed name that resolves to a non-public address, `upstream` is
`null`). #79 filters on those two and reads them with `docker logs` before it removes the proxy, or follows them into a host
file for #81. The `503` of an unreachable upstream has other `details`, so match the text, not the code alone.

**Squid (fallback).** Its access log has one line per request with the result: `1798029960.024 0 172.18.0.3 TCP_DENIED/403 3394 CONNECT
example.org:443 - HIER_NONE/- text/html` (epoch time, client address, result, method, host and port). A denied request is
every line with `TCP_DENIED`. That is all #79 needs; the launcher reads it with `docker logs` before it removes the proxy,
or follows it into a host file for #81.

### Names that resolve to non-public addresses (found in review of this note)

The `ipliteral` rule refuses addresses written as such, not names that resolve to one. An allowed name, above all a
wildcard over a domain where others can create names (`*.github.io`, a storage service, a dynamic DNS domain), can point at
loopback, the LAN, a cloud metadata address or the rootless daemon's gateway, and the proxy can reach what the pod cannot.
Squid's `dst` ACL resolves the name and matches the address, so `private_dst` before the allow rule closes it; `Safe_ports`
does the same for the ports of plain HTTP (the `CONNECT` port rule never covered them).

**Order matters for DNS (found in review, measured).** A `dst` ACL makes squid resolve the name, and it is evaluated for
every request that reaches it. With `private_dst` ahead of the allow rule, a request for `<data>.attacker.example` sent a
DNS query to the resolver (6 queries per name, seen by a listener that was squid's `dns_nameservers`) before the `403`:
a one-way channel for data out of the pod, through a proxy that refuses the request. `http_access deny !allowed` before
`private_dst` stops it: the same requests got `403` and the listener saw no query for them, only for the allowed
`10.0.2.2.nip.io`. The full matrix, the private-name test (`403`) and the port test pass with the new order. An **allowed**
name still reaches the resolver, so a wildcard over a domain whose names others control (a dynamic DNS service) remains a
channel; keep such wildcards off the list. Not measured for Envoy and g3proxy: both refuse a name that is not listed before
they connect, but whether they resolve it first was not checked.

Limits of the test: the resolver of this sandbox filtered most private answers (`127.0.0.1`, `192.168.x.x`, `169.254.x.x`
came back empty), so only the `10.0.2.2` name could be shown end to end; the rule is a plain address range and does not
depend on that. Nothing listened on the destination, so the result is "the rules let the request through" and not "data
reached a service". Whether squid connects to the very addresses it checked, when a name changes between the check and the
connection (rebinding), was not tested. The ranges are the usual non-public ones; a deployment inside a network that uses
other private ranges needs them added.

## Things the launcher must do

- **Set both spellings of the proxy variables**: `HTTP_PROXY`, `HTTPS_PROXY`, `http_proxy`, `https_proxy` (and
  `NO_PROXY` / `no_proxy` for `localhost`, `127.0.0.1`). `curl` ignores an uppercase `HTTP_PROXY` (a deliberate
  protection for CGI programs), so with only the uppercase form its plain HTTP requests are made directly and fail on the
  internal network instead of being answered or refused by the proxy. Other clients read one spelling or the other.
- **Set `NODE_USE_ENV_PROXY=1`** in the pod next to the proxy variables. Node 26's `fetch` ignores `HTTPS_PROXY` without
  it (it then fails closed with `EAI_AGAIN`); with it, an allowed host answers and a denied one gives `fetch failed`. Claude
  Code and Copilot CLI are Node programs and goose is not: **none of the three agents was tested against the proxy**
  (that needs a login), so the integration test of #75 has to start each agent through the proxy.
- **Deny non-public destinations** (Envoy: `resolved_address_filter`; squid: `private_dst`) as well as IP literals, and
  keep plain HTTP to ports 80 and 443 (Envoy: the `plain` virtual host lists `:80` only, the catch-all refuses the rest).
- **Deny IP literals** in the proxy (Envoy: a literal matches no name and reaches the catch-all). Squid also answers a `CONNECT` to an address by looking its name up in
  reverse DNS and matching that against `dstdomain`, so without the rule an address whose name is on the list would pass.
- **Envoy (chosen): keep `*.example.org` as it is.** It matches the subdomains and not `example.org` itself; list the apex
  as its own entry when it is needed. The launcher writes each name as `x`, `x:80` and `x:443` (wildcards likewise), and
  the README says that a wildcard does not cover the apex.
- **Squid only: map `*.example.org` to `.example.org`**. Squid's `dstdomain` cannot say "subdomains but not the domain itself" without
  a regular expression; the domain itself is allowed too. State that in the README.
- Treat `allowed.txt` and the config as generated by the launcher on the host and mounted read-only: the pod must not be
  able to reach them.

## Residual risks (also for the README)

- **`--internal` alone is not enough (found in review of #75, measured):** the bridge keeps its gateway address, and a server on
  the host's `0.0.0.0` answered a pod on an internal network there (`200`); with
  `-o com.docker.network.bridge.gateway_mode_ipv4=isolated` (and `ipv6`) the same probe got nothing. The launcher creates the
  pod's network that way. The spike's own bypass tests (DNS, UDP, direct connections) did not include a host service.

- The proxy sees the host name of a `CONNECT` and not what is sent. An allowed host that is a CDN or shared service
  (domain fronting, a GitHub repository the session may write to) can still be a channel.
- The host list says nothing about which image or repository is fetched: `registry-1.docker.io` allows every image on Docker Hub.
- Squid's error page for plain HTTP says nothing about an allowlist; it can be replaced (`error_directory`) if a clearer
  message turns out to matter.

## Not covered by the spike

- **`DOCKER=1` (#78):** the daemon proxy variables, `config.json` `proxies` for builds, inner containers. Not tried.
- **`PORTS` (#83):** published ports with an internal network. Not tried.
- **Start-up cost on the launcher's side:** two networks and a container per session; the proxy itself was ready in about a second.
- **Memory of the proxy:** could not be read from the rootless daemon (`docker stats` showed 0 B).
- One request (`containers/start`) to the daemon returned `EOF` once during the spike, although the container was started.
  It is noted because #68 shows the same kind of dropped request on the 29.10.2 sidecar; this was the 29.10.1 daemon, and it
  happened once, so it proves nothing.
