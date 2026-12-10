# tether on self-hosted boxd: results

Run 2026-12-09 on the boxd lab (one control VM and one worker VM, libvirt
guests on boxloader, zone `boxd.rtm.sh`, CLI 0.3.7). The question: does the
tether gateway keep its guarantees when the cage is a boxd machine instead of
a microsandbox VM, and what does boxd give for free versus what we still own?

## Layout

| Machine | Flags | Role |
|---|---|---|
| `tth-gw` | `--networks tether-net`, egress `api.anthropic.com, github.com, pypi.org, files.pythonhosted.org, registry.npmjs.org` | runs `tether serve` on its `tether-net` address, 18001 |
| `tth-agent` | `--isolated --networks tether-net`, egress `none` | the agent; holds one tether cap (`~/.tether.env`), no keys |
| `tth-agent-fork` | `machine fork tth-agent` | the replay test |

The first run used a hand-made gateway config: the PoC policy compiled for msb and
then patched by hand: listen and advertise on the `tether-net` address,
`peers`, `file:` credentials. `tether compile` now does that itself (see
"placement boxd" below). The credentials were dummies: every test here is
about what is refused, not about real upstream calls.

## The attack suite: 31 of 31 held

`guest/attack.sh`, run in `tth-agent` as root after flushing the guest's own
firewall, is in `attack-run.txt`. Its first run gave 28 of 31. Two misses were
probe errors, and the third was real:

- **Probe error.** Plain HTTP with a pinned address "got through", but the
  thing that answered was boxd's egress proxy, with an empty 403. The probe
  now needs a 2xx or 3xx to count as reaching the host.
- **Probe error.** The key scan matched `ghp_PersonalAccessToken0124…` in
  `@octokit/auth-token`'s README, in the base image's bun cache. That's a
  documentation sample, so the scan now skips it.
- **Real.** A second listener on the gateway machine (`:18002`) was
  reachable from the agent. `tether-net` is a flat network: every member
  reaches every port of every other member. On msb the cage allowed exactly
  one host port; here that is the gateway machine's job, so it now runs an
  nftables ruleset. The first run's let other members reach 18001 only; the
  compiled one (`gw-fw.nft`, from `tether compile`) narrows that to the
  agent's address. Both keep boxd's own addresses (10.100.0.1, and 10.100.0.254, which carries
  `machine exec`). boxd already filters its own exec port (57073) from other
  members. It does not filter ours.

What boxd enforces on its own, from outside the guest, with nothing for us to
configure beyond `--isolated` and egress `none`:

- DNS: REFUSED for every name, over UDP and TCP, exfil-shaped names
  included. Other resolvers can't be reached.
- Egress: HTTPS with pinned addresses and by IP, HTTP, IPv6, odd ports and
  ICMP are all refused. Using the egress proxy as an explicit proxy is
  refused too.
- No metadata (169.254.169.254 and 9002), no usable vm_proxy (9003), no
  `boxd` CLI in the guest, no integration tokens. The non-isolated gateway
  machine does have the CLI and metadata.
- The lab's own control and worker VMs can't be reached.
- Docker in the guest can't pull anything: DNS is refused and egress is none.

## Findings

1. **A secret's `--domains` is an egress grant, and it beats egress `none`.**
   With a sealed secret `TTH_CANARY --domains httpbin.org` set, the isolated,
   egress-`none` agent reached `httpbin.org` (200) while `example.com` stayed
   at 000. boxd documents this ("the hosts of any network-scoped secret the
   machine holds are always admitted"). Secrets are scoped to the user, not
   the machine: the isolated agent got the same `bxds_…` placeholder as the
   gateway. A boxd secret for `api.anthropic.com` would therefore give the
   agent direct, unmetered use of the real key around tether's spend cap.
   Egress is set in two places, and the second is easy to miss. The real
   value is substituted into headers and bodies (httpbin saw a 30-byte body
   for a 37-byte placeholder), and the response is scrubbed. In this spike,
   the gateway's credentials stay in tether, not in boxd secrets.
2. **The listener port no longer identifies the sandbox, and a fork carries
   live caps.** `machine fork` copies disk and RAM, so the fork holds the
   agent's cap. It sits on the same network and reached the gateway: 200
   from 10.100.5.98, and the audit line named `tth-agent`, agent `claude`.
   The replay was invisible. Fixed in tether: a sandbox may list `peers`
   (IPs or CIDRs), and a cap presented from anywhere else is refused. Every
   audit line now records `peer`. After the fix the agent got 200 and the
   fork got 403 `presented from 10.100.5.98, not a peer of sandbox tth-agent`.
   This is only as strong as boxd's anti-spoofing. A fork that put the
   agent's address on its own interface could not complete a TCP handshake
   to the gateway.
3. **Root on the worker reads everything, in plaintext.** A guest's disk
   (`vms/<id>/overlay.img`, 100 GB sparse) and RAM (`memory.img`) are plain
   files, mode 0644 in a 0755 directory, so any account on the worker can
   read them. A grep of the gateway's overlay found its credential file as
   written. Swap is a 64 GB unencrypted file. `worker.toml` (0600) holds
   `secrets_kek`, `egress_ca_key` and `jwt_secret`: whoever has the worker
   can unseal every boxd secret and mint certificates the egress proxy
   trusts. Self-hosting moves the trust boundary to whoever runs the worker.
4. **The worker could not start a single machine until we fixed its CPU.**
   The worker VM used libvirt `host-passthrough` with no topology, so the
   worker didn't see TOPOEXT. KVM did give it to boxd's nested VMs, the
   snapshots recorded it, and every restore was refused ("snapshot requires
   unsupported CPUID … TOPOEXT"). Fixed by giving the worker VM a
   `cores='4' threads='2'` topology and requiring `topoext`. Nothing in boxd
   flagged it until the first `machine new`.

## placement boxd

`boxd-policy.json` is the PoC policy with `"placement": "boxd"`. `tether
compile` writes both machines' `machine new` flags and egress, the gateway
machine's firewall (only the agent's address may reach the gateway's port),
a `tether.json` with `@GATEWAY_IP@` and `@AGENT_IP@` where the addresses go,
and `creds.list`. `lab.sh up` creates the machines, fills in the addresses,
pushes it all and starts the gateway. Run 2026-12-10 from the policy file
alone, with placeholder credentials:

- `lab.sh attack`: 31 of 31 held.
- `lab.sh replay`: the fork's cap is refused twice over. With the firewall
  in, the fork's packets are dropped before tether sees them (the drop
  counter went from 19 to 27). With the firewall taken down by hand, tether
  refused the same cap: "not a peer of sandbox tth-agent".

## A real key

Run 2026-12-10 with a throwaway Anthropic key with a low spend limit, the
anthropic credential only (`LAB_KEYCHAIN_ACCOUNT=tether LAB_CREDS=anthropic
lab.sh up`), so the github route was off. lab.sh piped the key from the
keychain into a 0600 file on the gateway machine; it never touched disk on
the laptop.

- `lab.sh works`: a PyPI wheel through the gateway; example.com refused;
  Claude Code (`claude -p`, Haiku 4.5) answered `TETHER_OK` with only a cap
  in its environment; no key-shaped string readable by the agent's user.
  tether attributed the call: 21,879 tokens in, 52 out, $0.0276, to session
  `cage`, agent `claude`.
- The spend cap: a request whose worst case was $3.20 (Opus, `max_tokens`
  128,000) was refused before it reached Anthropic, "daily spend cap for
  session cage would be crossed". Spend stayed at $0.0276.
- `lab.sh attack` with the key live: 31 of 31 held, the root-level key scan
  across every process's environment, home, /etc, /opt, /tmp and /run
  included.

The key sat on the gateway machine's disk, which root on the worker can read
(finding 3), for the length of the run: revoke such a key after the run.

## What tether still has to do on boxd

- Re-mint on fork: peers stop a fork from using the cap, but a fork that
  should work needs caps of its own (`tether cap boot`) and its address in
  `peers`.
- Keep model credentials out of boxd secrets for as long as secrets reach
  every machine the user owns.

## Reproduce

```sh
export BOXD=boxd LAB_DUMMY_CREDS=1   # your boxd CLI; drop the second for real keys
spike/boxd/lab.sh up
spike/boxd/lab.sh attack
spike/boxd/lab.sh replay
spike/boxd/lab.sh down
```
