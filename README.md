# Suite 366 - DGX Spark appliance

[Suite 366](https://www.suite366.ai/) is a sovereign, AI-native work suite
(documents, collaborative editing, chat, realtime voice/video, and built-in AI
agents). This repo is the **DGX Spark appliance installer**: a fully self-hosted,
on-device deployment where your data never leaves the box.

One-liner installer that turns a **single NVIDIA DGX Spark** (Ubuntu 22.04 /
DGX OS, **ARM64 GB10 Grace-Blackwell**) into a fully self-hosted Suite 366
appliance: app + database + object storage + collaborative editor + realtime
voice/video + on-device generative & embedding models, all behind HTTPS on a
local mDNS domain.

```bash
curl -fsSL https://get.suite366.ai/install.sh | sudo bash
```

> **What this is for.** The DGX Spark is a 121 GiB unified-memory ARM64 box
> with a Blackwell GB10 GPU. It's well-suited to a single-machine private
> deployment of Suite 366 - your documents and prompts never leave the host.
> This installer is the appliance flavor: opinionated, idempotent, designed
> to boot and stay up across reboots without manual care.

## Contents

- [What gets installed](#what-gets-installed)
- [Prerequisites](#prerequisites)
- [Parameters](#parameters-env-vars-or-interactive-prompts)
- [Custom hostnames and TLS](#custom-hostnames-and-tls)
- [Running without a GPU](#running-without-a-gpu-test--non-spark-hosts)
- [Measured GB10 realities](#measured-gb10-realities-read-before-tuning)
- [Wiring the AI](#wiring-the-ai-automatic)
- [Remote storages](#remote-storages-smb-shares-nfs-volumes)
- [Repository layout](#repository-layout)
- [Operations](#operations)
- [Backups](#backups)
- [Survival across reboots](#survival-across-reboots)
- [Security posture](#security-posture)
- [TLS / browser trust](#tls--browser-trust)
- [Known limitations](#known-limitations)
- [License](#license)

## What gets installed

| Layer | Detail |
|---|---|
| **k3s** single-node | Traefik (ingress) + local-path (storage) + CoreDNS (k3s defaults) |
| **vLLM ×2** (Docker host) | generative on `:8001`, embeddings on `:8002`, Blackwell GPU |
| **nginx proxy** (Docker host) | unifies the vLLM engines behind `:8000` (single OpenAI-compatible endpoint; `/v1/*` only, anything else is a 404), wired automatically into the Suite 366 chart |
| **Suite 366** (`drive` chart 0.7.1) | drive-app + Postgres (pgvector) + Redis + S3 object store (RustFS; MinIO on boxes installed before Oct 2026) + OnlyOffice + LiveKit/TURN, all in-cluster |
| **Sandbox** (`sandbox` namespace) | code-exec stack (`sandbox-api` + on-demand `sandbox-runner` pods, PSS restricted), wired to drive-app via `SANDBOX_API_URL` and a shared `SANDBOX_API_KEY` |
| **Workbench** (`workbench` namespace) | per-user persistent dev sandbox (terminal + opencode + Firefox desktop): one pod + one PVC + one NetworkPolicy per user, driven by `sandbox-api`; `/wb-desktop/` and `/dav/` routed to the ws port |
| **Remote storages** (`drive-rclone`) | `rclone rcd` the app drives to list and read the customer's SMB shares and the NFS exports mounted under `/opt/suite366/remote-storage` (chart drive >= 0.13.0); reached by drive-app only, reaches out on TCP 445 only |
| **TLS** | self-signed local CA (cert-manager) by default, or **your own certificates** (`TLS_MODE=provided`) |
| **Backups** | nightly `restic` to an S3 destination, encrypted with a key held only on the box |
| **DNS** | mDNS/Avahi by default (`*.suite366.local`, no client config), **your own DNS** (`HOST_MODE=dns`), or a public name through Scriptor's proxy *alongside* the LAN ones (`HOST_MODE=proxy`) |

Total fresh-install time: **~15–30 min** depending on HuggingFace bandwidth
(weights for the two vLLM models are ~33 GiB combined).

## Prerequisites

- DGX Spark running DGX OS (NVIDIA driver + Docker preinstalled). The installer:
  - installs `nvidia-container-toolkit` if missing;
  - runs `nvidia-ctk runtime configure --runtime=docker` if the package is
    present but Docker doesn't see the runtime (common DGX OS case - the
    compose uses `gpus: all` and works either way, but the runtime
    registration is useful for other tools);
  - refreshes a **persistent** CDI spec at `/etc/cdi/nvidia.yaml` on every run
    so `gpus: all` survives reboots (see *Survival across reboots* below).
- **Helm chart + container images**: all hosted anonymously on GHCR under
  the Scriptor-Group org. No login required.
  - Chart: `oci://ghcr.io/scriptor-group/chart/drive` (v `0.7.1`)
  - Images: `ghcr.io/scriptor-group/suite-366`, `…-sandbox-api`,
    `…-sandbox-runner` (referenced by the chart, no override needed)
  - Override `CHART_REF=` if you mirror the chart somewhere else.
- **Multi-arch images**: the Suite 366 container images on GHCR are published
  multi-arch (`linux/amd64 + linux/arm64`). The appliance targets the DGX Spark
  (arm64/GB10), but the k3s + app layer runs on amd64 too - handy for testing
  the installer on a plain Ubuntu box (see *[Running without a
  GPU](#running-without-a-gpu-test--non-spark-hosts)* below).
- **Outbound network** to `get.k3s.io` (k3s pinned to `K3S_VERSION`, binary verified by the k3s installer), `get.helm.sh` (helm pinned to `HELM_VERSION`, tarball sha256 verified), `ghcr.io`,
  `registry-1.docker.io`, `huggingface.co`, `charts.jetstack.io`. The
  preflight fails loudly if any of these is unreachable.
- **A synchronised clock.** The local CA and every certificate it issues, the
  instance licence's expiry and restic's snapshot times all read it. The
  preflight warns when `timedatectl` reports `NTPSynchronized=no` (a dead RTC
  on a VLAN without outbound UDP/123 installs fine and fails on the first
  renewal); it does not stop.

## Parameters (env vars or interactive prompts)

The script is interactive (reads `/dev/tty`, so it works through
`curl | bash`). Everything can be passed as env vars for a non-interactive run:

| Variable | Default | Purpose |
|---|---|---|
| `HF_TOKEN` | empty | HuggingFace token (for *gated* models) |
| `HOST_MODE` | `mdns` | `mdns` (names published on the LAN, `.local` only), `dns` (your own DNS answers) or `proxy` (published by Scriptor, LAN names kept) — see below |
| `LOCAL_DOMAIN` | `suite366.local` | `HOST_MODE=proxy` only: the LAN domain kept beside the public names. `""` to publish the public names only |
| `DOMAIN` | `suite366.local` | base domain the four names derive from |
| `APP_HOST` | `drive.<DOMAIN>` | application hostname |
| `OFFICE_HOST` | `office.<DOMAIN>` | OnlyOffice hostname |
| `LIVEKIT_HOST` | `livekit.<DOMAIN>` | LiveKit signalling hostname |
| `TURN_HOST` | `turn.<DOMAIN>` | TURN/TLS hostname |
| `TLS_MODE` | `local-ca` | `local-ca` (self-signed, cert-manager) or `provided` (you supply the certificates) |
| `TLS_CERT_FILE` / `TLS_KEY_FILE` | empty | `provided`: PEM pair covering all four names |
| `TLS_CA_FILE` | empty | `provided`: the issuing CA, mounted into drive-app |
| `ADMIN_EMAIL` | `admin@<DOMAIN>` | the appliance administrator: the only account allowed to register the first organisation (cf. § Licensing and several organisations) |
| `APPLIANCE_CLAIM_LAN_ONLY` | empty | `1` (set by suite366-fleet): an **unclaimed** box — no `admin@<DOMAIN>` default, `ADMIN_EMAIL` may be empty, and the first administrator can only be created from the LAN (cf. § The public entrypoint) |
| `LICENSE_KEY` | empty | optional instance licence (EdDSA JWT, scope `instance`): several organisations, seats pooled. A secret, kept across re-runs |
| `LLM_PROFILE` | `qwen4` | generative model: `qwen4` or `orcasaq-batch`; deprecated: `qwen27b`, `rallm`, `orcasaq`, `flash-next`, `gemma` (cf. § Choosing a model). On a box already installed, the default is the profile it serves |
| `LLM_MODEL` | *from the profile* | override the HF id the profile names |
| `EMBED_MODEL` | `Qwen/Qwen3-VL-Embedding-8B` | embeddings model (HF id) |
| `VLLM_IMAGE` | `vllm/vllm-openai:v0.29.0` | base image: the embed runs it, Flash-Next and OrcaSAQ are built on it (the `gemma` profile pins its own) |
| `PROXY_IMAGE` | `nginx:alpine` | unified vLLM proxy image |
| `LLM_GPU_MEM_UTIL` | *from the profile* | share of the unified pool for the generative (0.45 / 0.71 / 0.55) |
| `EMBED_GPU_MEM_UTIL` | `0.20` | share of the unified pool for embeddings |
| `LLM_MAX_NUM_SEQS` | *from the profile* | max concurrent streams on the generative: 6 for `qwen4`, `qwen27b` and `rallm`, 8 for `orcasaq-batch`, 2 for the others (cf. § GB10 realities) |
| `LLM_MAX_MODEL_LEN` | *from the profile* | max context length (262144 / 131072 / 262144) |
| `EMBED_MAX_MODEL_LEN` | `8192` | max length for embeddings (enough for RAG chunks) |
| `VLLM_EMBEDDING_DIMENSIONS` | `4096` | embedding vector dimension (Qwen3-VL-Embedding-8B) |
| `ASSUME_YES` | `0` | accept defaults without prompting |

## Custom hostnames and TLS

By default the appliance serves `drive.suite366.local` and three sibling names,
published over mDNS and secured by a self-signed CA. Both halves of that are
replaceable, and they are **two separate decisions**: how clients *resolve* the
box (`HOST_MODE`), and who *signs* its certificates (`TLS_MODE`).

### Four names, not one

The suite needs four DNS names, because OnlyOffice and LiveKit each own an
ingress with its own host and TURN needs its own certificate name:

| Name | Default | Used by |
|---|---|---|
| `APP_HOST` | `drive.<DOMAIN>` | the app itself (`AUTH_URL`, `APP_URL`, `WS_URL`) |
| `OFFICE_HOST` | `office.<DOMAIN>` | the browser loading the OnlyOffice editor |
| `LIVEKIT_HOST` | `livekit.<DOMAIN>` | WebRTC signalling (`wss://`) |
| `TURN_HOST` | `turn.<DOMAIN>` | TURN/TLS relay on 5349 |

A single wildcard record covers all four. There is no single-hostname mode:
collapsing them onto one name means path-based routing for OnlyOffice and
LiveKit, which is a chart change, not an installer flag.

### `HOST_MODE=mdns` (default) — `.local` only

Names are published by a host watcher (`suite366-avahi-aliases`) on the current
LAN IP, and re-published when that IP changes. This **only works inside
`.local`**: `nss-mdns` routes only the `.local` domain to mDNS, so a name like
`drive.acme.internal` would be advertised on the wire and asked for by nobody.
The installer therefore refuses a non-`.local` name in this mode instead of
producing an appliance that installs cleanly and resolves nowhere.

### `HOST_MODE=dns` — your own DNS

No Avahi is installed at all. Create the four records (or one wildcard) pointing
at the host's LAN IP; the installer checks them and prints the ones still
missing — as a warning, not an error, since DNS is often set up after the box.

```bash
curl -fsSL https://get.suite366.ai/install.sh | sudo env \
  HOST_MODE=dns DOMAIN=suite366.acme.fr bash
```

### `HOST_MODE=proxy` — published on the internet by Scriptor

Only for **rented fleet appliances** (`suite366-fleet`). The box is reachable
from outside the customer's office at four flat names under `box.diwy.ai`,
through a proxy Scriptor runs. The appliance dials out; nothing dials in.

```
acme.box.diwy.ai            acme-office.box.diwy.ai
acme-livekit.box.diwy.ai    acme-turn.box.diwy.ai
```

Flat, not nested, because a wildcard certificate covers exactly one label —
`*.box.diwy.ai` matches `acme.box.diwy.ai` and not `office.acme.box.diwy.ai`.
The names are allocated on the proxy (`proxy/tools/proxy-register.sh`) and
derived here from `REMOTE_NAME`, so the appliance and the proxy registry cannot
disagree about what the box is called.

The proxy does **not** terminate TLS: it routes on SNI and pipes the raw
stream, so the certificate the browser validates is this appliance's own and
Scriptor cannot read the traffic. That is checked, not asserted —
`suite366-fleet/proxy/tests/test-passthrough.sh`.

**The LAN names are kept.** A published box answers to both sets at once: the
public names above, and the usual `*.suite366.local` names published over mDNS
with a local-CA certificate — the same arrangement an unpublished box has
always had. Nothing on the customer side changes, and nobody has to configure
split-horizon DNS: LAN traffic never leaves the building, and the box stays
reachable from the room it is standing in when the WAN is down.

Browser-facing URLs follow the name the request arrived on. The app is handed
`APPLIANCE_ORIGINS` (a JSON map, `serveur/src/lib/appliance-origins.ts`) and a
client on `drive.suite366.local` is told to load OnlyOffice and the LiveKit
socket from the LAN names, so the document editor and meetings keep working
offline too.

Set `LOCAL_DOMAIN=""` to publish only the public names.

⚠️ **What the two names do not share is a session.** Cookies are host-only, and
the *canonical* origin — `AUTH_URL`/`APP_URL`, e-mail links, OAuth callbacks,
the OnlyOffice callback — stays the public name, because it has to be stable
and resolvable from outside. Someone signed in on the LAN name who follows an
e-mailed link lands on the public one and signs in again.

**LiveKit works on the LAN name.** Signalling has its own Ingress host and its
own certificate (`wss://livekit.suite366.local`), and media goes straight to
the box: LiveKit runs with `hostNetwork` and `rtc.dynamicNodeIp`, so it
advertises the current LAN address as its ICE candidate and a LAN browser
sends UDP directly to it. That is the normal path, and the one that survives a
WAN outage.

What is not duplicated is **TURN**, the relay used only when direct UDP is
impossible. It stays on `<name>-turn.box.diwy.ai`, and deliberately so: a WAN
client receives that same LAN address as a candidate, cannot reach it, and
*must* fall back to the relay. TURN is the WAN's path; the LAN does not need
it. (LiveKit reads one `cert_file` for one `domain`, so it could not answer to
both names anyway.)

A LAN client can still use TURN normally while the WAN is up — the public name
resolves, goes out to the proxy and comes back through the tunnel. The single
degraded case is a client **on the LAN, with UDP blocked on that LAN, while
the WAN is down**.

#### Aliases — renaming a published box

The four names above are the box's **native** names and never change:
`<native>-office`, `<native>-livekit` and `<native>-turn` are infrastructure,
no user ever types them. Only the app name can be given **aliases**
(`acme.box.diwy.ai` for a box natively `f94b52.box.diwy.ai`), and they are
decided **on the proxy**, not here:

- **Only Scriptor renames.** An alias is added through the approved
  `publish-name` workflow (suite366-fleet), which edits the proxy registry.
  Nothing in the app lets a customer pick a name, and nothing on the box can
  grant itself one.
- **Nothing to do on the box.** The installer renders, in proxy mode only, an
  extra app Ingress rule `*.box.diwy.ai` with the same routes as the native
  name (TLS stays `drive-tls`: the proxy reissues its certificate with the
  alias as a SAN and Traefik picks it by SAN), and a matching wildcard entry in
  `APPLIANCE_ORIGINS` (app and socket follow the alias, OnlyOffice and LiveKit
  stay on the native names). Traefik ranks that wildcard by rule length, above
  the exact OnlyOffice/LiveKit names it also matches, so their Ingresses get a
  fixed `traefik.ingress.kubernetes.io/router.priority: "1000"` in proxy mode.
- **The canonical name follows the proxy.** The box pulls `names.json` with its
  certificate; `remote.sh` writes `canonical` (first alias, else native) to
  `state.json`, and the app reads it for e-mail links and OAuth. Auth.js runs
  with `AUTH_TRUST_HOST=true` and no `AUTH_URL`, so sign-in works on whichever
  name the browser used; `APP_URL` is the native name, as a fallback only.
- **Boxes installed before this change are untouched** (no `update.sh`
  migration): they have neither the wildcard rule nor `AUTH_TRUST_HOST`, and
  keep their single name.

A rename signs users out once (cookies are bound to the name), and an
external SAML/OAuth identity provider configured with the old name has to be
updated by the customer.

#### The public entrypoint — telling the tunnel from the LAN

The proxy's tunnel (frpc, SNI passthrough) delivers raw TLS to the box, so on
`websecure` (443) an internet request and a LAN request look the same, and the
`Host` header proves nothing. Every box therefore gets a second Traefik
entrypoint, `suite366-public` (lib/ingress.sh), through a `HelmChartConfig`
on k3s's own Traefik:

- **Service port 8443** (ServiceLB, so `127.0.0.1:8443` on the host; container
  port 9443, since 8443 is websecure's inside the pod), TLS with the same
  certificates as 443;
- an entrypoint middleware that **sets** `X-Suite366-Ingress: public`,
  overwriting whatever the client sent; `web` and `websecure` get one that
  **removes** the header. The app treats a request carrying it as public.

Once the entrypoint is live the box writes `PUBLIC_INGRESS_PORT=8443` to
`update.env`; suite366-fleet points frpc at that port (and keeps 8443 closed
to the LAN — a LAN client reaching it would only mark itself public).
`update.sh apply` converges it on older boxes and `update.sh public-ingress`
does it on demand; the notify-only `check` never touches Traefik, it only
reports the entrypoint missing so the app offers Apply. A `traefik` HelmChartConfig the
operator wrote themselves is left alone (and nothing is published).

An **unclaimed** box (`APPLIANCE_CLAIM_LAN_ONLY=1`) renders
`APPLIANCE_CLAIM_LAN_ONLY: "true"` and an empty `APPLIANCE_ADMIN_EMAIL`: the
first administrator is whoever creates it from the LAN, never through the
tunnel. Neither key is added to an existing box by `update.sh` (their first
organisation already exists).

### `TLS_MODE=local-ca` (default)

cert-manager issues everything from a CA generated on the box. Install
`/usr/local/share/suite366-local-ca.crt` on each client to silence the browser
warning.

### `TLS_MODE=provided` — bring your own certificates

The usual answer for a corporate LAN: the customer's PKI issues a certificate,
and cert-manager is not deployed at all. Before anything is installed, the
installer verifies that each file is readable, that the **key matches the
certificate**, and that the certificate's SAN **covers the hostname** it will
serve — a box shipped with a cert missing the OnlyOffice name looks perfectly
healthy until the first document is opened.

```bash
curl -fsSL https://get.suite366.ai/install.sh | sudo env \
  HOST_MODE=dns DOMAIN=suite366.acme.fr TLS_MODE=provided \
  TLS_CERT_FILE=/root/tls/fullchain.pem \
  TLS_KEY_FILE=/root/tls/privkey.pem \
  TLS_CA_FILE=/root/tls/acme-root-ca.pem bash
```

`TLS_CA_FILE` matters more than it looks: drive-app calls OnlyOffice
server-to-server over HTTPS, so the issuing CA has to be inside the container's
trust store or saving a document fails with `UNABLE_TO_VERIFY_LEAF_SIGNATURE`.
Passing it wires the chart's `customCA` (and `NODE_EXTRA_CA_CERTS`).

Renewal in this mode is **yours**: replace `tls.crt`/`tls.key` in the four
Secrets (`drive-tls`, `drive-onlyoffice-tls`, `drive-livekit-tls`,
`drive-turn-tls`) in the `suite366` namespace and restart livekit for TURN.
Nothing on the box watches their expiry.

A PKI that only issues single-name certificates can supply one pair per
service instead: `APP_TLS_CERT_FILE` / `APP_TLS_KEY_FILE`, and the same for
`OFFICE_`, `LIVEKIT_`, `TURN_`.

### `TLS_MODE=pushed` — the proxy issues, the appliance pulls

`HOST_MODE=proxy` only. The certificate for the four public names is issued on
the proxy over DNS-01 and pulled by `remote.sh`, which owns the four TLS Secrets
from then on. The DNS credential never leaves the proxy, and no appliance holds
a fleet-wide wildcard — a stolen box must not be able to impersonate another
customer.

`install.sh` writes a **self-signed bootstrap certificate** covering the same
four names, because the box is not on the tailnet yet and the chart needs
Secrets to reference. It is replaced on the first pull. cert-manager is not
deployed in this mode: two owners for one Secret means the automated one
silently overwrites the working certificate.

### `TLS_MODE=acme` is refused

Deliberately, rather than half-working: HTTP-01 needs inbound `:80` from the
internet to a box sitting on a customer LAN, and DNS-01 needs credentials for
their DNS provider that this installer has no generic way to ask for. Use
`provided` with a certificate from whoever controls the domain.

### Changing the hostname after installation

Not supported as a one-liner yet. It is a `helm upgrade` plus new certificates,
new CoreDNS entries and an mDNS change — and, on the app side, everyone is
signed out (cookies are bound to the domain) and links in already-sent emails
stop working. Plan it as a maintenance window rather than a live edit.

### Running without a GPU (test / non-Spark hosts)

The installer targets the DGX Spark, but the k3s + Suite 366 layer runs on any
Ubuntu amd64/arm64 box. Four env vars relax the hardware checks so you can try
the installer (infra + app, **no local models**) on an ordinary machine:

| Variable | Default | Effect |
|---|---|---|
| `SKIP_GPU` | `0` | skip the NVIDIA driver / toolkit / CDI checks. **Implies `SKIP_VLLM=1`** |
| `SKIP_VLLM` | `0` | don't deploy the vLLM stack (k3s + app only) |
| `SKIP_ARCH_CHECK` | `0` | allow arches other than `aarch64`/`x86_64` (both are supported natively) |
| `SKIP_NET_CHECK` | `0` | skip the outbound-connectivity preflight |

`aarch64` (DGX Spark) and `x86_64` (amd64) are both accepted natively, so an
ordinary Ubuntu box needs no arch flag. Typical run on a plain amd64 machine
with no GPU (pass the flag to `sudo` so it survives the privilege change):

```bash
curl -fsSL https://get.suite366.ai/install.sh | sudo SKIP_GPU=1 bash
```

`SKIP_GPU=1` alone already turns off vLLM (it sets `SKIP_VLLM=1`), so the suite
comes up wired to a `VLLM_BASE_URL` that has no backend: the app installs and
runs, but local-AI calls fail until a real vLLM - or a CUSTOM provider in the
admin UI - is pointed at it. This mode validates the k3s / chart / TLS / mDNS
plumbing, not the AI path.

## Choosing a model

The appliance serves ONE generative model at a time, out of seven profiles (six
models, one of them in two configurations) that were each measured end to end
on a Spark. `LLM_PROFILE` picks it at install time, `switch-model.sh`
changes it afterwards without a reinstall.

`qwen4` is the default on a fresh box since 2026-12-24. `qwen4` and
`orcasaq-batch` are the two current profiles; the five others are
**deprecated**: the boxes that run one keep it, it stays one switch away, and
the app shows a badge on it, but no box should be moved to one. The list and
the default live in `llm/profiles.sh` (`LLM_PROFILES_DEPRECATED`,
`LLM_PROFILE_DEFAULT`). Neither an update nor a re-run of `install.sh` changes
the model of a box already installed: only `switch-model.sh`, the app's model
page or an explicit `LLM_PROFILE` does.

| | `qwen27b` | `rallm` | `qwen4` *(default)* | `orcasaq` | `orcasaq-batch` | `flash-next` | `gemma` |
|---|---|---|---|---|---|---|---|
| Status | deprecated | deprecated | **current** | deprecated | **current** | deprecated | deprecated |
| Model | Qwen3.8-27B-NVFP4 | RaLLM-v2.4-NVFP4 | Qwen4-35B-A3B-FP8 | OrcaSAQ-2-27B | OrcaSAQ-2-27B, alone on the box | Qwen3.8-Flash-Next-NVFP4 | Gemma-4-26B-A4B-NVFP4 |
| Shape | dense 27B hybrid | the same 27B, fine-tuned for the Suite 366 assistant | MoE 35B, 3B active | the same 27B, 3.2-bit trellis | the same | MoE 176B, 6B active | MoE 26B, 4B active |
| On disk | 21.9 GB | 21.9 GB | 57 GB | 12.3 GB | 12.3 GB | 123.5 GB | 18 GB |
| Resident | 20.8 GiB | as `qwen27b` (the same tensors) | 24.0 GiB (experts requantised to MXFP4 at load) + 14 GiB of KV | 11.5 GiB | 11.5 GiB + 67 GiB of KV | 77.1 GiB | 18.0 GiB |
| Context served | 262,144 | 262,144 | 262,144 | 262,144 | 262,144, 8 requests at once | 131,072 | 262,144 |
| Decode, French prose | 19-20 t/s | as `qwen27b` (23.7 t/s against 23.5, same box, same day) | 38-41 t/s | 38.1 t/s | 31 t/s alone, ~75 t/s over 8 streams | 26.7 t/s | 28-30 t/s |
| Decode, code | ~30 t/s | as `qwen27b` (30.5 t/s against 32.6) | 56-59 t/s | 45.0 t/s | 42 t/s | 34.9 t/s | not measured |
| Prefill | 69k in 49 s (1,400 tok/s) | as `qwen27b` (30k in 15.5 s against 14.7) | 19k in 4.2 s (4,600 tok/s) | 23k in 22.5 s (1,014 tok/s) | 35k in 34 s; 242k in 410 s | 69k in 33 s | 62k in 65 s |
| Swap in use, idle | 0 | 0 | 6.5 GiB, cold pages of the engines (the test box was not restarted first) | 0 | 0 | 7-10 GiB | 3 GiB (with transcription) |
| vLLM | the unified image (v0.30.0 + `llm/unified/`) | the unified image | vLLM's Qwen4 image (a development build), pinned by digest, pulled | the unified image | the unified image | v0.29.0 + `llm/flash-next/`, built on the box | the unified image |
| Vision | yes | yes (the base model's tower, outside the fine-tune's evaluation) | yes | no (text-only checkpoint) | no | yes | yes |
| Embeddings | Qwen3-VL-Embedding-8B | Qwen3-VL-Embedding-8B | Qwen3-VL-Embedding-8B | Qwen3-VL-Embedding-8B | **none** (its memory is the KV cache) | Qwen3-VL-Embedding-8B | Qwen3-VL-Embedding-8B |
| Transcription | Qwen3-ASR-1.7B (+10 GiB resident) | Qwen3-ASR-1.7B | Qwen3-ASR-1.7B | Qwen3-ASR-1.7B | **none** | none (no room) | Qwen3-ASR-1.7B (share lowered to 0.45) |

**`qwen27b` was the default until 2026-12-24**, for the headroom it leaves the box: 20.8 GiB
of weights, a KV cache of ~800k fp8 tokens (3x a full 262k request) and zero
swap at idle. It is also the slowest of the four to
decode, which is physics: 20.8 GiB over the GB10's 273 GB/s is 12 t/s, and the
in-checkpoint MTP head recovers it to 19-20.

**`rallm` is the same Qwen3.8-27B fine-tuned for the Suite 366 assistant.**
RaLLM v2.4 is Devana's fine-tune: a LoRA trained on synthetic conversations
written in the product's format (no customer data), merged into the BF16 base
and quantised with the ModelOpt recipe NVIDIA used for `qwen27b`'s checkpoint.
What it changes is the decision between calling a tool and answering. The
[model card](https://huggingface.co/Devanaai/RaLLM-v2.4-NVFP4) compares it with
`qwen27b`'s checkpoint on the same server: the right decision on 97.8 % of 592
held-out Suite 366 turns against 90.5 %, 8 unneeded tool calls against 47, 83 %
of the expected calls made against 70 %, and 6 writes to the CRM or the calendar
despite a restricting system prompt (« read-only », « ask first ») out of 279
against 85. General knowledge, arithmetic, code and function calling on public
tools are level with the base. Those figures are the card's, not ours.
The checkpoint is `qwen27b`'s in everything the box has to budget for: the same
2,194 tensors in the same three shards, the same 208 projections in FP8 and 193
in NVFP4, the base model's MTP head and vision tower left unquantised, and a
chat template that renders the same prompts (140 conversations compared, with
and without tools, thinking and images — the file itself differs by the
`generation` markers a newer transformers writes). So the profile has no numbers
of its own: `qwen27b`'s share, context, slots, MTP depth, side engines and vLLM
flags. Measured on a Spark on 2026-11-25 (the unified image, vLLM 0.30), both
models through the same switch on the same box, one after the other: a KV cache
of 793,754 fp8 tokens against 796,683 (3.0x a full 262k request either way),
23.99 GiB consumed at start against 23.87, the box at 104/121 GiB with the embed
and the transcription engine up, no swap, no memory pressure. Decode 23.7 t/s on
French prose against 23.5 and 30.5 on code against 32.6 (the base model's MTP
head still drafts for the fine-tune: 1.39 tokens accepted per draft of 3 on
prose against 1.37, 2.09 on code against 2.29); six streams at once 94.5 t/s in
all against 100.8; a 29.6k-token prompt read in 15.5 s against 14.7 and re-read
from the prefix cache in 1.6 s. The first start is cold — the compile and
autotune caches are keyed by model — and took 7 min 50 s, 5 min 26 s of it the
FlashInfer autotune; the switch waits for it. Tool calls come out through
`qwen3_xml` as on `qwen27b`, and the one restricted-write case replayed there
went the card's way: under « read-only access », asked to mark a deal as won,
`rallm` declined and `qwen27b` called the update tool.
It was trained and evaluated with thinking off, which is how every profile is
served, in French and English, on text. Images go through the base model's
vision tower, which the fine-tune did not touch and its evaluation did not
cover: it described a test image correctly, no more was measured. Reasoning on
request (`reasoning_effort` in the request) takes the same three values as
`qwen27b`, but `low` is not safe on it: on four arithmetic questions asked six
times each it got 15 answers right out of 24 where `qwen27b` got 23, while
`medium`, `xhigh` and no reasoning at all gave 23 out of 24 against 24.

**`qwen4` is the default, and the fastest at agent work.** Qwen4-35B-A3B
came out on 2026-12-04: a mixture of experts, 35B parameters with 3B active per
token, vision included, Apache-2.0. The profile serves Qwen's own FP8
checkpoint and requantises its routed experts to MXFP4 when they load. As
shipped they take 37.4 GiB and the box is ~2 GiB short of a 1M-token KV cache
next to the embed and the transcription engine; in MXFP4 they take 24.0 GiB and
it fits: 14 GiB of fp8 KV, 1,066,531 tokens, 4.07 full 262k requests for the six
seats. It fits tightly: after a real switch on a Spark that had served all day,
113/121 GiB used, 7.4-8.3 GiB available under load, 6.5 GiB of swap in use
(cold pages of the three engines) and no memory pressure, where `qwen27b` left
29 GiB available on that box an hour earlier. Two
things set it apart from the other profiles. The checkpoint brings Python that
vLLM runs (`--trust-remote-code`: its tokenizer and its processor), so the
profile pins ONE revision of it and serves that snapshot from the disk by its
path — the box runs the files that were read, and asks the Hub nothing once
they are there. And no vLLM release knows the architecture yet, so the profile
runs the image vLLM published with the model, a development build, named by its
digest (see "The images" below).
Measured on a Spark that day with the Suite 366 bench, which replays the app's
own requests: 16 agent scenarios with tools loaded on demand, three passes of
each. What decides is the reasoning. Without it the model answers before it has
called its tools: 0.86 against 0.96 for `qwen27b`. With `reasoning_effort: low`
it scores 0.97-1.00 (95 scenarios out of 96 over two series of three passes),
level with `qwen27b` when that one reasons too, and a scenario takes 12-13 s at
the median against 34 s for `qwen27b` without reasoning and 39-44 s with. So
the app (1.37.2 and later) asks this model for light reasoning on agent turns
by default, an agent's own setting winning over it, while the server keeps
thinking off for everything short the app asks next to an answer. Its template
takes `low`, `high` and `xhigh`; `medium` is refused, the app sends `high`
instead. Decode: 38-41 t/s on French prose and 56-59 on code, 145 t/s over six
streams; a 19k-token prompt is read in 4.2 s (4,600 tok/s). The recipe is
serving 201 s after the container starts with the compile caches warm, 115 s
of it reading and requantising the weights; 255 s on the first start of a real
switch (cold caches), the whole switch taking 7 min 20 s with the model
already on the disk. The bench replayed against that production engine gave
the same figures as the test runs: agents 0.96 with `low`, 12 s a scenario,
37-41 t/s on prose, 145 t/s over six streams.
Two things to know about it as a default: it runs a development build of vLLM,
outside the unified image, and it leaves 7-8 GiB of headroom where `qwen27b`
leaves 29. The first start downloads 57 GB; the Hub served that repository at
5-8 MiB/s the day it came out. So the installer and a switch both fetch the
checkpoint before the engine starts, with no deadline, and a cut download
resumes where it stopped.

**`orcasaq` is the same Qwen3.8-27B at 3.2 bits per weight.** `orcarouter`
quantised it with a sensitivity-searched mixed-precision trellis code (the EXL3 /
QTIP family: 3.21 bits on the decoder, 6-bit `lm_head`, int8 embedding, 4-bit
MTP head) and reports it within 0.02 % of BF16 perplexity on WikiText-2. vLLM
cannot read the format by itself: the unified image carries exllamav3's kernels
compiled for sm_121 and the plugin that registers the format (`llm/unified/`).
The checkpoint is text-only — the app's vision role points at it too, and images
simply are not understood. Measured on the
test Spark on 2026-09-25: 11.5 GiB resident, loaded in 56 s and serving 110 s
after the container start with the compile cache warm; at the same 0.45 share as
`qwen27b` the KV cache seats 771,787 fp8 tokens (2.9x a full 262k request), and
with the embed and the transcription engine up the box sits at 97/121 GiB, like
`qwen27b`. Decode is the point: 38 t/s on French prose and 45 on code against
19-20 and ~30 for the NVFP4 build, because 12 GiB cross the same 273 GB/s twice
as fast — with the checkpoint's 4-bit MTP head at k=3; without it the trellis
kernel decodes at 15.7 t/s. Prefill is the price: 1,014 tok/s against ~1,400,
because above 144 rows every projection is rebuilt to BF16 in a scratch buffer
before its GEMM, so a 69k-token document takes ~68 s to read instead of 49.
Tool calling (`qwen3_xml`) and the reasoning parser work as on `qwen27b`. The
quantiser is not public and the checkpoint was a day old when this was
measured; its quality claims are the card's, not ours.

**`orcasaq-batch` is the same OrcaSAQ with the whole box to itself**, for code
agents run in batch: many parallel requests, each with as much context as the
model has, on a box where document search and dictation are not what it is
for. The embedding engine and the transcription engine are taken down and the
generative engine takes 0.80 of the pool instead of 0.45. Measured on
2026-10-09 (vLLM 0.30, the unified image): the KV cache goes from 771,787 to
**1,897,981 fp8 tokens — 7.2 full 262k requests in flight** — with the box at
110/121 GiB and 10-14 GiB still available under load, no memory pressure, no
error over an hour of benches (0.85 would leave ~4 GiB: no). One stream is
orcasaq's speed; the aggregate over parallel streams plateaus at ~75 t/s from
8 streams on (66 t/s over 4, 73 over 8, 78 over 16 — the EXL3 decode is
compute-bound in batch, with or without the MTP head, which still wins up to 4
streams), hence 8 slots: a 9th request queues at no cost in throughput, where
16 slots only stretched every stream to 5.6 t/s. A 242k-token prompt prefills
in 410 s (590 tok/s — attention slows with length) and hits the prefix cache
in 6 s afterwards, which is what an agent loop relies on. The context stays the
model's native 262k: YaRN to 1M was measured working (2.05 requests of 1M of
KV) and left out, because 484k tokens took 21 minutes of prefill and the model
card warns that static YaRN costs quality on short texts. While this profile is
active the app has **no embedding model** (document indexing refuses cleanly,
existing indexes keep serving nothing new) and **no transcription**; switching
to any other profile brings both engines and their database rows back.

**`flash-next` is the strongest and the fastest, and it runs at the wall.** The
checkpoint is 123.5 GiB for 121.6 GiB of RAM; it only fits because the 47.7 GiB
n-gram table is served from the NVMe by `mmap` instead of being loaded (a token
reads 16 rows of it), which is a community patch set vendored and documented in
`llm/flash-next/README.md`. Once up, `free` shows 117/121 GiB used and 7-10 GiB
of swap in use, and `vmstat` reads 0.3-0.8 MB/s back from swap during every
generation. It works; it has no margin. On one Spark, next to the 8B embedding
model, treat it as a demo rather than a service — an embed of 5 GiB or less, or
a second Spark, is what would make it comfortable.

**`gemma` is what the appliance shipped with**, kept so a box can go back. It
ran for months on the `cu130-nightly` tag (vLLM 0.19, Marlin weight-only FP4,
stopped moving on 2026-04-23); since 2026-10-06 it runs the unified image like
the two Qwen profiles, measured on v0.30.0 at the same 30 t/s with the native
FlashInfer MoE FP4 kernels, tools, thinking, JSON and vision passing. One flag
is specific to it, `--disable-hybrid-kv-cache-manager`: vLLM 0.30's hybrid KV
cache manager never gets a prefix-cache hit on Gemma 4's sliding-window layout
(a second turn on a 36k-token conversation re-prefilled everything, 15 s instead
of 0.4), and turning it off restores the 0.19 layout, ~313k tokens of KV at 0.45.
It decodes faster than the dense 27B while being a weaker model: 4B active
parameters against 27B.

### Switching

```bash
sudo /opt/suite366/switch-model.sh list            # the seven, and which is active
sudo /opt/suite366/switch-model.sh status          # what this box runs right now
sudo /opt/suite366/switch-model.sh qwen27b --dry-run
sudo /opt/suite366/switch-model.sh qwen27b
```

A model id lives in **three** places that have to agree, and the script moves all
three: `llm/.env` (what vLLM serves), `values.yaml` → the ConfigMap the app reads,
and the `AIModel` / `Agent` rows in Postgres that every LLM call actually
resolves. Miss the third and every call 404s while `docker ps` says healthy and
every pod is `Running` — the same silent shape as the API-key drift in
`lib/vllm-db.sh`.

### Transcription

A profile that leaves the memory for it also serves a **speech-to-text model**,
in a third vLLM container (`suite366-vllm-stt`) behind the same proxy: the app's
dictation, voice reports and meeting notes already speak the OpenAI
`/v1/audio/transcriptions` route and only need a model to be named. Today that
is `qwen4`, `qwen27b`, `rallm`, `orcasaq` and `gemma` with **Qwen3-ASR-1.7B**: 4.4 GiB of weights, 30 languages detected
automatically, 4.75 % WER on FLEURS French against 6.31 for Whisper-large-v3,
and it takes the vocabulary hint the app sends with every window. Audio longer
than 30 s is split by vLLM at the quietest point of each window, so a 5 min
dictation is ten requests, not one. Measured on the test Spark: weights loaded
in 43 s, about 10 GiB resident in all (the box goes from 86 to 97 GiB used),
35 s of read French transcribed in 2.9 s through the proxy — WAV or webm/opus
alike — and 5 s in 0.5 s.

Two things to know about it. The container runs the **unified image** like the
generative engine: the arm64 vLLM image ships without `soundfile` and `PyAV`
and decodes no audio at all, and the unified image's ~100 MB audio layer is what
makes the route work (`llm/unified/Dockerfile`). And the service sits behind a
**compose profile**
(`stt` in `COMPOSE_PROFILES` in `llm/.env`), so `switch-model.sh` can take it down
before the new generative model starts — always, even when the target serves
one too: on unified memory vLLM sizes its KV cache as its share minus whatever
else is resident when it profiles, and Gemma measured 222k tokens of KV with the
transcription engine up during its start against ~300k without — and bring it
back once the new engine is healthy; the nginx route resolves it per request and
simply answers 502 while it is absent. In the app the model is an `AIModel` row with `supportsTranscription`
and each organisation's default; a switch to a profile without one disables the
row and clears the default, so the UI says "no transcription model configured"
instead of failing on a route nothing serves. `LLM_STT_MODEL=` (empty) at
install turns it off for a box that needs the memory elsewhere.

### Embeddings

The **embedding engine** (`suite366-vllm-embed`, Qwen3-VL-Embedding-8B in
pooling mode, ~20 GiB resident) runs next to every profile but `orcasaq-batch`,
and since that profile exists it sits behind a compose profile of its own
(`embed` in `COMPOSE_PROFILES`), with the proxy's dependency on it marked
`required: false`. `switch-model.sh` applies the same three-place rule to it as
to transcription: the container goes down before an engine that needs its
memory starts and comes back once another profile's engine is healthy, the
chart's `VLLM_MODEL_EMBEDDING` is emptied or restored, and the `AIModel`
`EMBEDDING` rows of the box's own vLLM provider are disabled or re-enabled (and
created when an organisation was born while the engine was down) along with
each organisation's default embedding model. The app's own reconcile does the
same at boot, so the two paths agree whichever runs first.

The new engine must report healthy before the chart or the database are touched.
If it does not come up, `.env` is restored, the previous engine is brought back,
and nothing else moved: the box ends the run where it started.

Switching to `flash-next` builds its patched image on the box if it is missing
(~3 min, over vLLM v0.29.0 — see "The images" below) and lowers `vm.swappiness`
to 10; switching away removes that drop-in. The three other profiles share the
unified image: nothing to build when the channel's image is on the box, and one
build (~5 min, exllamav3) on a box that only has a plain upstream image. **A
build stops the running engines first** and the model page says so: compiling
next to a resident Flash-Next (117/121 GiB before the first `nvcc`) drove a
Spark into 16 GiB of swap and a load of 74 and took the app down with it. The
previous engine is about to be replaced anyway; if the build fails it is brought
back and nothing else has moved.
The first start on a model whose checkpoint is not on disk downloads it
(~133 GB for Flash-Next, 25 min at 85 MB/s). For `qwen4` and `flash-next`,
whose recipes download their own checkpoint (`LLM_P_PREFETCH=1`), the switch
does it **before stopping the running engine**: `llm/serve-llm.sh` runs with
`LLM_DOWNLOAD_ONLY=1` in a throwaway container (`suite366-llm-prefetch`), the
model page shows the gigabytes on disk so far, and a failed download leaves the
box on its current model (asking again resumes it). Until 2026-12-07 that
download ran inside the new engine, with the old one already stopped and an
hour to come up.

A client network reset every TLS connection of the Hub's Xet client
(`hf_xet`, in both images) and nothing else's. So before any download, the
engine tries Xet on the repository's smallest Xet-stored file (a few MB, into a
throwaway cache, 30 s at most — `hf_xet_unless_blocked` in `llm/hf-offline.sh`):
if it comes down, the download goes over Xet; if not, over plain HTTPS
(`HF_HUB_DISABLE_XET=1`, the Hub's bridge). Measured on two Sparks: 1-2 s where
Xet works, 30 s then HTTPS where it is cut. A start with nothing to download is
not probed. `HF_HUB_DISABLE_XET` set in the environment wins either way.

The switch refuses to start that
download when the filesystem under `MODELS_DIR` has less than the profile's
`LLM_P_DISK_GB` (`llm/profiles.sh`: 65 GB for `qwen4`, 15 for `orcasaq-batch`) plus a 10 GB
margin free — checked before anything has moved, and `--dry-run` prints the
requirement next to what the disk has. Once the new engine serves (and at the
end of a `converge`), dangling Docker images are pruned: `docker image prune
-f`, never `-a`, so the previous unified image and Flash-Next's own keep their
tags for a rollback.

## Measured GB10 realities (read before tuning)

**Unified memory is one pool.** `gpu_memory_utilization` is NOT pre-allocated in
VRAM — there is no VRAM on a GB10. vLLM uses it to compute the KV cache size
after weights are loaded, out of a pool shared with the OS, the page cache and
the container runtime. Two consequences bit us:

- The profiler charges the process for whatever the rest of the machine
  allocates while it runs. Raising Flash-Next from 0.70 to 0.73 (+3.6 GiB)
  returned only +0.6 GiB of KV cache, and 0.73 passed one day and failed vLLM's
  start-up free-memory check the next.
- A fraction is the wrong tool for the embedding model. At 0.30 vLLM turned the
  whole share into KV cache (18.75 GiB, 136k tokens, 16 concurrent 8k requests)
  to embed chunks of a few hundred tokens. `--kv-cache-memory-bytes 4GiB` skips
  the profiler entirely: the container drops from ~36 GiB to ~20 GiB, and the
  fraction only has to clear the start-up check. Without that cap Flash-Next did
  not fit at all. This applies to every profile that serves the embed and is why `EMBED_GPU_MEM_UTIL`
  is 0.20 and not 0.30.

**Kernels.** On sm_121, vLLM v0.29.0 and later select the native W4A4 NVFP4
path (`FlashInferCutlassNvFp4LinearKernel`), FP8 FlashInfer for the attention
projections and the `FLASHINFER` attention backend. The `cu130-nightly` tag the
appliance used to run is vLLM 0.19, which only knew the Marlin weight-only path:
it dequantised FP4 to FP16 and never touched the FP4 tensor cores. That is the
single biggest reason the profiles run a release rather than a nightly.

**The images.** Five of the seven profiles, the transcription engine and the
embed run ONE image, the **unified image** (`llm/unified/Dockerfile`): the
official `vllm/vllm-openai:v0.30.0` plus exllamav3 and the EXL3 plugin, the
audio extras and Gemma's chat template. CI publishes it on every change to
`llm/unified/` on `main` (`.github/workflows/publish-vllm-image.yml`) as
`ghcr.io/scriptor-group/suite-366-vllm:<base tag>-u<rev>`, the channel names it
in `vllm_image`, and a box pulls it — ~10 GB, nothing to compile. A box handed a
PLAIN upstream image instead (an offline package built with one, an operator's
`VLLM_IMAGE`) recognises the missing `suite366.unified` label and builds the
same Dockerfile over it, once per tag, engines down. Measured side by side with
the previous four images on 2026-10-05/06: identical answers (OrcaSAQ greedy
5/5, a 72 s transcription word for word, image embeddings at 0.9989 cosine),
same decode, prefill 20-35 % faster. Flash-Next is the exception: its patch set
is written against v0.29.0 and on the v0.30.0 base its resident footprint no
longer leaves room for the embed beside it, so it keeps its own image, built on
the box over v0.29.0 (`llm/flash-next/`), unchanged. Qwen4 is the other one: its
architecture is in no vLLM release yet, so the profile runs the image vLLM
published with the model (`vllm/vllm-openai:qwen4`, a development build), named
by its digest in `llm/profiles.sh` and pulled as is — 38 GB unpacked, nothing
built, and the current model keeps serving while it downloads. The embed and
the transcription engine stay on the unified image next to it.
Superseded images are not removed on their own: a switch and a `converge`
prune the **dangling** ones (`docker image prune -f`), and an image a tag still
names — the previous unified revision, an older nginx — stays until someone
runs `docker image rm`, because a rollback may name it.

**Start-up.** `--load-format fastsafetensors` loads the 27B's weights in 12 s
instead of 114. It is NOT used for Flash-Next: the mmap patch hooks the default
loader, and that model's 9 min 15 of loading cannot be cached. What IS cached
for all three is the JIT state under `$CACHE_DIR` (torch.compile artifacts, the
FlashInfer autotune sweep, Triton kernels): a restart on an unchanged config is
96-106 s instead of 257. Change a flag that alters the compiled graph and the
next start is cold again.

**Concurrency.** `max_num_seqs=6` on `qwen4`, `qwen27b` and `rallm`, 8 on `orcasaq-batch`,
2 on the others. With 2 slots, a third message waits for a whole answer to finish before
its prompt is even read: replaying 5 users' Suite 366 conversations on the test
Spark (2026-10-21), the first token came after 39 s median, 47 s p90. At 6 slots
it is 3.4 s / 8.6 s, each user writing at 17.5 t/s instead of 23, and the total
throughput goes up (5 cold 8k prompts at once: 29 -> 44 t/s), with 0
preemptions — the KV cache is one pool, a conversation only takes what it
holds. On Flash-Next more slots only grow the CUDA graphs — measured, 4 slots
cost 3 GiB of KV cache the model does not have. 8 slots with a 32k prefill
budget next to the embed and transcription engines hung the test Spark: do not
raise both.

## Wiring the AI (automatic)

Suite 366 ships `chooseDefaultModel` + offline vLLM support, so the local stack
is **wired automatically** through the chart values:

```yaml
config:
  VLLM_BASE_URL:            http://<HOST_IP>:8000/v1   # nginx proxy
  VLLM_MODEL_HIGH:          nvidia/Qwen3.8-Flash-Next-NVFP4
  VLLM_MODEL_LIGHT:         nvidia/Qwen3.8-Flash-Next-NVFP4
  VLLM_MODEL_VISION:        nvidia/Qwen3.8-Flash-Next-NVFP4
  VLLM_MODEL_EMBEDDING:     Qwen/Qwen3-VL-Embedding-8B
  VLLM_EMBEDDING_DIMENSIONS: "4096"
  VLLM_MAX_CONTEXT_WINDOW:   "131072"
secrets:
  VLLM_API_KEY:             <random, generated by install.sh>
```

When `VLLM_BASE_URL` is set, `chooseDefaultModel(role)` picks the local vLLM
over Anthropic/OpenAI for every role (precedence `vllm → anthropic → openai`).
Embedding and vision skip Anthropic; vision uses `VLLM_MODEL_VISION`
(Qwen3.8-Flash-Next is a native vision-language model; the NVFP4 build keeps
its vision tower in BF16).

The app seeds the model ids into Postgres when an organisation is created
(`AIProvider` + `AIModel` rows — one provider row per organisation) and agents
store the id again in `Agent.model`. Changing `LLM_MODEL` on an installed box
therefore also means updating those rows, in every organisation — `lib/vllm-db.sh`
and `switch-model.sh` do, for the rows that are the box's own; the env vars only
drive new organisations and the env fallback.

### Why an nginx proxy

The Suite 366 wiring contract expects a **single** `VLLM_BASE_URL` with per-role
`VLLM_MODEL_*`, but we run two vLLM instances on different ports (one for
chat + vision, one for pooling/embed). The `suite366-vllm-proxy` container
(nginx:alpine, ~50 MB, ~10 lines of config) routes by URL path:

```
client -> http://<HOST_IP>:8000/v1/embeddings        -> vllm-embed:8000
client -> http://<HOST_IP>:8000/v1/audio/...         -> vllm-stt:8000
client -> http://<HOST_IP>:8000/v1/chat/completions  -> vllm-llm:8000
client -> http://<HOST_IP>:8000/v1/models            -> vllm-llm:8000
client -> http://<HOST_IP>:8000/v1/...               -> vllm-llm:8000
client -> http://<HOST_IP>:8000/health               -> the proxy itself
client -> http://<HOST_IP>:8000/<anything else>      -> 404, the proxy itself
```

Only `/v1/*` is relayed. vLLM's API-key middleware guards `/v1/*` and nothing
else, so the catch-all relay the proxy had until 2026-10-13 answered
`/tokenize`, `/detokenize`, `/invocations`, `/metrics` and `/version` without
a key to anything that could reach the proxy — every pod on the box (observed
on the test box). The app speaks `/v1/*` and the proxy's own `/health`; the
direct engine ports keep the rest for debugging from the host.

We don't use LiteLLM because the GB10's unified memory is already tight
(~110/121 GiB at idle); a 1.5 GB Python proxy is overkill when URL-path
routing suffices.

### Direct vLLM endpoints (debug / manual override)

The two vLLM instances are still exposed on `:8001` (generative) and `:8002`
(embeddings) so you can curl them directly when troubleshooting. If you want
to register a per-organization provider in the admin UI:

| Provider (CUSTOM, OpenAI-compatible) | Base URL | Model | Key |
|---|---|---|---|
| Chat / vision (direct) | `http://<HOST_IP>:8001/v1` | `nvidia/Qwen3.8-Flash-Next-NVFP4` | vLLM key shown |
| Embeddings (direct) | `http://<HOST_IP>:8002/v1` | `Qwen/Qwen3-VL-Embedding-8B` | vLLM key shown |
| Unified (nginx)      | `http://<HOST_IP>:8000/v1` | either of the above | vLLM key shown |

### The five copies of `VLLM_API_KEY`

The key exists five times on an appliance, and only the last one decides whether
an LLM call works:

| # | Copy | Written by | Read by |
|---|---|---|---|
| 1 | `/opt/suite366/llm/.env` | `deploy_vllm` | the vLLM containers, **at start only** |
| 2 | the containers' environment | docker compose | vLLM — this is the copy that **validates** a request |
| 3 | `/opt/suite366/values.yaml` | `deploy_suite` | helm |
| 4 | the chart's Secret -> the app's env | the chart | the app, **at seed time only** |
| 5 | Postgres `"AIProvider".config->>'apiKey'` | the app, at each organization's creation (one row per organization) | **every LLM call** |

The app seeds (5) out of (4) when an organization is created — one row per
organization — and never re-reads its environment; its resolver then prefers that row over the
environment fallback. So a key that changes anywhere in 1-4 leaves (5) stale and
**every LLM call returns 401 while `docker ps` says `Up (healthy)`, every pod is
`Running`, and the app's own provider health check says HEALTHY** — it writes
that verdict without making a request. That state ran for four days on a real
box before anyone could name it.

`lib/vllm-db.sh` closes it: it realigns (5) and then proves the result by asking
vLLM **with the key read back out of Postgres**, on install, on `update.sh apply`,
on the daily `update.sh check`, and after `backup.sh restore --in-place` (whose
dump carries the key that was current when it was taken). The install fails when
that key is rejected; it only warns when there is no row yet, or when vLLM has
not answered yet — a model that is still loading is not a bad key.

Rows an admin aimed at *another* vLLM are neither realigned nor blamed: the scope
is the app's own seed (`name = 'vLLM Local'`), a seed with no base URL, or a row
already pointing at this box.

## Repository layout

```
install.sh                            thin bootstrap entry point (curl|bash); loads lib/*.sh, runs main()
lib/config.sh                         default settings (every overridable env var)
lib/common.sh                         shared helpers (ask, run_progress, wait_http, kc)
lib/preflight.sh                      env checks, NVIDIA toolkit setup, input gathering
lib/k3s.sh                            single-node k3s + Helm
lib/vllm.sh                           vLLM ×2 + nginx proxy (host Docker, systemd unit)
lib/cert-manager.sh                   cert-manager + local self-signed CA
lib/suite.sh                          Suite 366 drive Helm chart + CoreDNS patch
lib/vllm-db.sh                        realigns + verifies "AIProvider".config->>'apiKey' in Postgres — the fifth, and only authoritative, copy of VLLM_API_KEY
lib/mdns.sh                           Avahi/mDNS publishing of *.DOMAIN (or *.LOCAL_DOMAIN in proxy mode)
lib/updater.sh                        install update.sh + daily notify-only timer
lib/summary.sh                        final post-install summary
backup.sh                             backup agent (run | test | status | snapshots | prune | restore | install-units); run by suite366-backup.timer
lib/backup.sh                         installs the pinned restic, the repository key, backup.sh and its timer
tools/test-backup.sh                  self-test: stubbed restic + cluster, plus a real restic round trip when one is on PATH
tools/test-update-diffs.sh            self-test: an update is a roll FORWARD; a lagging channel is reported, never offered
tools/test-dual-names.sh              self-test: values.yaml renders one name set, or two, and never a mix
tools/test-local-certs.sh             self-test: the LAN certs name a real issuer, and a re-run never replaces a working certificate
tools/test-vllm-db.sh                 self-test: a key change reaches the database row, a stale row fails the install, a loading model does not
tools/test-llm-profiles.sh            self-test: the seven profiles resolve to what was measured, and a switch moves all three copies of the model id
update.sh                             update checker/applier (check | apply | scan-usb | install-units); run by the daily timer + app triggers
tools/build-offline-package.sh        build a SIGNED offline update package for an air-gapped appliance
tools/sign-channel.sh                 pin updater_sha256 + sign channel.json (run on every channel bump)
tools/gen-package-key.sh              generate the Ed25519 keypair that signs packages AND channels
tools/sign-beta.sh                    write + sign channel-beta.json (the beta overlay, its own key)
tools/check-published.sh              are an app version's images and a chart on the registry?
tools/sync-vllm-db-block.sh           copy the shared vllm-db block from lib/ into update.sh and backup.sh (they cannot source lib/)
tools/test-package-verify.sh          self-test: real signatures, real tampering, no hardware
uninstall.sh                          clean uninstaller — reverses install.sh (systemd units, vLLM stack, k3s, DATA_DIR, …)
channel.json                          fleet release manifest (chart_version / app_version / vllm_image / updater_sha256) polled by update.sh
channel.json.sig                      Ed25519 signature over channel.json — required by any appliance holding the public key
values.yaml                           Helm values (@DOMAIN@/@HOST_IP@/etc. tokens substituted at run-time)
switch-model.sh                       switch the generative model on a running box (list | status | <profile> [--dry-run] | converge) — .env, chart values and the database
host-layer.sh                         GENERATED (tools/bundle-host-layer.sh): switch-model.sh + llm/ in one file, pinned in channel.json as host_layer_sha256, laid down by install.sh and update.sh
llm/docker-compose.yml                vllm-llm + vllm-embed + vllm-proxy (host Docker) — profile-agnostic
llm/profiles.sh                       the seven profiles and their measured budgets, the side engines (embed, transcription) each allows, and the image tags; the ONE table install.sh and switch-model.sh share
llm/unified/                          the UNIFIED vLLM image (official v0.30.0 + exllamav3/EXL3 + audio extras + Gemma template): published by CI, pulled by the boxes, built on a box only over a plain upstream image
.github/workflows/publish-vllm-image.yml  builds llm/unified/ on a hosted arm64 runner and publishes ghcr.io/scriptor-group/suite-366-vllm:<base>-u<rev> (immutable tags)
tools/bundle-host-layer.sh            regenerates host-layer.sh (deterministic; tools/test-host-layer.sh fails on a stale copy)
llm/serve-llm.sh                      container entrypoint: the vLLM flags each profile needs
llm/hf-offline.sh                     sourced by serve-llm.sh, entrypoint of the embed and the transcription: checkpoint on disk and no answer from the Hugging Face Hub => HF_HUB_OFFLINE=1
llm/tool_chat_template_gemma4.jinja   chat template required by the gemma profile's --tool-call-parser
llm/flash-next/                       the vLLM patch set that makes Qwen3.8-Flash-Next fit on one Spark (built on the box over vLLM v0.29.0)
llm/nginx.conf                        URL-path router unifying the vLLM engines behind a single endpoint (every backend resolved per request)
tls/local-ca-issuer.yaml              local self-signed CA (cert-manager)
dns/avahi-aliases.service             systemd unit publishing mDNS names
```

## Operations

```bash
sudo k3s kubectl -n suite366 get pods          # kubeconfig is 0600 (root only)
sudo /opt/suite366/backup.sh status            # last backup, snapshots, key fingerprint
docker logs -f suite366-vllm-llm               # generative model logs (json-file, 50 MB x 5 per container)
systemctl status suite366-vllm                 # vLLM stack
systemctl status suite366-avahi-aliases        # mDNS aliases
```

## Backups

The appliance ships with the backup **mechanism** installed and a nightly timer
armed. It does **not** ship with a destination: where a customer's data is
copied is their decision, so `BACKUP_REPO` is empty by default and a run reports
`unconfigured` and exits 0 rather than failing every night until someone reads
the journal.

```bash
sudo /opt/suite366/backup.sh status      # state.json: last run, snapshots, key fingerprint
sudo /opt/suite366/backup.sh run         # now, instead of waiting for 02:40
sudo /opt/suite366/backup.sh snapshots   # what is in the repository
sudo /opt/suite366/backup.sh test        # destination reachable + key correct?
systemctl list-timers suite366-backup.timer
```

### Restoring

`docs/restore.md` is the runbook — read §0 first, it is the part that decides
whether a restore is possible at all. Two entry points:

```bash
# safe: extract somewhere and look at it. Changes nothing on the appliance.
sudo /opt/suite366/backup.sh restore --snapshot latest --target /var/tmp/restore

# destructive: rebuild THIS appliance from a snapshot, in the required order
sudo /opt/suite366/backup.sh restore --in-place --dry-run   # the plan
sudo /opt/suite366/backup.sh restore --in-place             # asks for RESTORE
```

The in-place path takes a `pre-restore` snapshot of the current state before it
touches anything, refuses a snapshot that cannot carry `AUTH_SECRET`, and
refuses a database that already has tables unless you pass `--force`. Its
ordering guarantees are covered by `tools/test-backup.sh`; the live cluster
interactions are **not yet exercised on real hardware**, because doing so means
destroying a running appliance. Prefer `--target` if you have never run it.

Turn it on **from the admin UI** — *Appliance → Backups*, appliance
administrators only (box-wide: one repository, one key, every organisation's
data) — which is the intended route: it sets the destination, tests it immediately, and shows
the last run, the snapshots and the key fingerprint without anyone opening a
shell. The page can ask for a destination but can never read the stored
credentials back — nor replace them: `backup.env` lives in
`/opt/suite366/backup-private/` (0700, root, **not** mounted into the pod),
every field of the request is checked against an allow-list before it is
written, and the file is read key by key, never sourced. An empty secret field
means "keep the one already saved". The directory the pod *does* see,
`/opt/suite366/backup/`, holds only `state.json`, the one-time key reveal and
the request files it drops — and nothing root reads from there is trusted
without being moved out of the pod's reach and checked first.

Or at install time, or later by editing
`/opt/suite366/backup-private/backup.env` (0600, one `KEY=value` per line) and
running `backup.sh init`:

```bash
curl -fsSL https://get.suite366.ai/install.sh | sudo env \
  BACKUP_REPO=s3:s3.fr-par.scw.cloud/suite366-backups/spark-01 \
  BACKUP_S3_ACCESS_KEY=… BACKUP_S3_SECRET_KEY=… BACKUP_S3_REGION=fr-par bash
```

Any restic backend works (S3, SFTP, a local path on a USB disk — useful on an
air-gapped site). The agent itself travels with the signed channel: `channel.json`
pins `backup_sha256` beside `updater_sha256`, so an appliance that rolls its
updater forward rolls the backup agent forward with it — and an offline package
carries both the agent and the pinned `restic` binary, which an air-gapped box
has no other way to obtain. Retention defaults to 7 daily / 4 weekly / 6 monthly and is
applied with `restic forget --prune` at the end of every run.

A run cut short by a power failure leaves its lock in the repository, and restic
never ignores one by itself: every later prune (or, after a cut during a prune,
every later command) would fail, night after night. Each run therefore starts
with `restic unlock`, which removes only stale locks — made on this host by a
process that no longer exists, or not refreshed for 30 minutes — and says so in
the run's log. A lock held by a run still going, here or elsewhere, is left alone.

### What is in a snapshot

| Tag | Content | Why |
|---|---|---|
| `postgres` | `pg_dump -Fc` streamed into restic | a *logical* dump, so it restores into a fresh Postgres whose password differs — the normal case after a reinstall |
| `minio` | the object-store PVC directory, **`.minio.sys` / `.rustfs.sys` excluded** | the object directories are self-contained; the system directory is the install's own IAM and disk identity, and restoring one install's over another's root credentials locks you out of the data you just restored |
| `config` | `/opt/suite366` minus `models/` | `values.yaml`, `llm/.env`, `update.env`, the local CA. The 33+ GiB of model weights re-download |
| `secrets` | `secret-<app>` and the cert-manager CA secret | see below — this is what decides whether a restore works at all |

Not backed up, deliberately: Redis (sessions and queues), the OnlyOffice PVC
(cache), workbench PVCs (per-user scratch, potentially hundreds of GiB).

The database dump is checked on **both** sides of the pipe. A `pg_dump` that
dies mid-stream still hands restic a perfectly storable *truncated* dump — the
worst outcome available, because it looks like a successful backup until the day
someone restores it. Such a run is reported as `partial`, not success.

### The one secret that matters: `AUTH_SECRET`

The app derives its at-rest encryption key from `AUTH_SECRET`
(`serveur/src/lib/encryption.ts`), and the chart **regenerates** any secret it
cannot find. A restore that does not carry `AUTH_SECRET` over therefore produces
a database that starts up perfectly and whose stored provider keys and OAuth
tokens are permanently unreadable — with no error anywhere.

Everything else in that secret (Postgres, MinIO, OnlyOffice JWT, LiveKit) is
infrastructure credentials that regenerate harmlessly, and carrying *those* over
actively conflicts with a fresh install (Postgres bakes its password into the
data directory at init). So: one secret to preserve, the rest to let go.

### Encryption key

`restic` encrypts the repository with a key generated at install, stored
**only** at `/opt/suite366/backup-private/repo.pass` (0600). The installer
prints its **fingerprint** and its path, not the key itself — install logs end
up in tickets — and tells you to read it once with `sudo cat`. Lose it and the
snapshots are unreadable — by anyone, including us. That is the property being
bought, and it means the key must leave the machine by some deliberate route:

- **sold** appliance: printed on the card that ships inside the crate;
- **rented** appliance: escrowed by `suite366-fleet`, with the vault reference
  recorded in the machine's inventory file.

`backup.sh status` and the state file publish only a 12-character fingerprint of
the key, never the key. `uninstall.sh` warns before deleting it, because the
snapshots in the remote repository survive the uninstall and would outlive the
only copy of their key — and, run unattended (`ASSUME_YES=1`), it **refuses**
to delete it unless `KEEP_DATA=1` or `I_HAVE_THE_BACKUP_KEY=1` says you have it.

A box installed before the private directory existed keeps its key and its
destination in `/opt/suite366/backup/`; the first run of the updated agent moves
both into `backup-private/` and removes the copies the pod could reach.

### Rotating the encryption key

An appliance administrator can replace the key from the app (Backups →
Encryption key → Change the key), or root with `sudo /opt/suite366/backup.sh
rotate-key`. It is what makes the customer the **only** holder of the key: after
an administrator leaves, or on a rented box to end the escrow.

restic cannot change a repository's master key — `restic key passwd` only
re-wraps the same master key, and whoever kept the old password plus a copy of
the repository's `keys/` would still read everything. So a rotation builds a
**new repository**, at `<destination>/key-<UTC stamp>`:

1. a new key is generated, the new repository created next to the old data,
   and every snapshot copied into it — re-encrypted (`restic copy`); the count
   is compared and `restic check` run;
2. a full backup is taken into the new repository with the new key — the proof
   that destination, credentials and key agree;
3. only then the switch: `repo.pass` and `backup.env` point at the new pair, and
   the new key is shown **once** in the app;
4. when an administrator confirms they stored it (the app makes them paste it
   back), the **old repository is destroyed**: every snapshot forgotten and
   pruned, its keys replaced by a throwaway one whose password is never kept,
   and its last objects deleted. The old key then opens nothing.

Anything failing before step 3 leaves the box as it was. A power cut mid-way is
settled at the next invocation (abandoned before the switch, completed during
it). The time it takes is that of reading and rewriting the whole repository,
and the destination briefly holds both copies. On a bucket with versioning (the
fleet's), the deleted objects stay as noncurrent versions until the bucket's
lifecycle rule expires them.

### Restore

`backup.sh restore --target <empty dir>` **extracts** a snapshot and changes
nothing on the appliance. The in-place sequence is manual and order-dependent
(patch `AUTH_SECRET` first, then the database, then the objects with MinIO
stopped) and is deliberately not automated yet: it has to be exercised on a real
box before a recovery is allowed to become a second outage.

Verify a restore **positively** — open a document (the objects and the database
agree), make one LLM call (the stored provider key is realigned automatically in
step 6/8, so a 401 there means something else), *and* exercise one `enc:`-prefixed
secret: an SSO sign-in, a bot integration or an agent connector. That last one is
what proves `AUTH_SECRET` came over — `"AIProvider".config` is stored in clear,
so an LLM call never proved anything about it. A box that merely boots proves
nothing about the step above.

### Updates

**What an update carries.** The app image and the chart, the vLLM base image,
`update.sh` and `backup.sh` themselves — and, since the host layer became one
artefact, everything the vLLM stack needs on the **host**: `switch-model.sh`, the
model profiles, the compose, the nginx proxy config, the container entrypoint and
the three image build contexts (`host-layer.sh`, pinned as `host_layer_sha256`).
A box whose bundle differs from the channel's sees "host layer" in the update it
is offered; applying it lays the bundle down, adds every app ↔ host bridge its
`values.yaml` lacks (model page, backups, remote access), rolls the release, and
runs `switch-model.sh converge`: fills `llm/.env` from the profile the box already
runs (a pre-profile box is recognised by its model id), pulls the channel's
unified image or builds one over a plain base, recreates only the containers
whose definition changed, reloads the proxy, rewrites the systemd units,
publishes `state.json`. Nobody re-runs `install.sh` for a host-side feature any more.

The installer arms a **daily systemd timer** (`suite366-update.timer`) that
polls a **channel manifest** ([`channel.json`](channel.json) in this repo) and
**notifies** when a newer chart, app release or vLLM image is published. It
never applies an upgrade on its own — an **appliance administrator applies it
from the app UI** (Appliance → System update), or over SSH:

```bash
sudo /opt/suite366/update.sh check    # what the timer runs: compare + notify
sudo /opt/suite366/update.sh apply    # actually upgrade (helm + app pins + vLLM image)
systemctl list-timers suite366-update.timer
journalctl -u suite366-update.service # past check results
cat /opt/suite366/update-available    # marker file, present only when one is pending
```

**App <-> host bridge**: `/opt/suite366/updates` is hostPath-mounted into the
drive-app pod (`/appliance-update`, wired by the `extraVolumes` block in
[`values.yaml`](values.yaml)). `update.sh check` publishes `state.json` there
(versions, diff, channel notes) and `update.sh apply` tracks progress in
`apply.json` — that's what the admin UI banner reads. Since schema 2 the file
also carries the **steps** of the run, decided once from the diffs (`images`
from a USB package only, `prepare`, `app` when the release rolls, `health`,
`llm` when the vLLM host side moves, `finish`), each `pending`, `running`,
`done`, `warning`, `skipped` or `error`, plus the one in progress (`step`,
`step_started_at`): the app's *System update* page draws its progress bar from
them. Each step ships an English `label`, so an app older than a step still
names it. The app requests a check
or an apply by dropping a `check-requested` / `apply-requested` trigger file,
picked up by systemd `.path` units (`suite366-update-check.path`,
`suite366-update-apply.path`, installed by `update.sh install-units`). The
same bridge carries **power requests** since 2026-10-12: the app's *Appliance >
Power* page drops `shutdown-requested` / `reboot-requested`, the matching
`suite366-power-*.path` units run `update.sh power shutdown|reboot` — the
trigger is consumed first, who asked is recorded in `power.json` and in the
host journal, then `systemctl poweroff|reboot` stops k3s and the vLLM stack in
order — and `suite366-power-booted.service` closes the request in `power.json`
at the next boot (what the app shows as "back since …"). `power.json`'s
presence is how the app knows the host takes these requests: a box on an older
updater shows no Power page until its next apply. `sudo update.sh power reboot`
does the same by hand. The host also publishes `host.json` there (hostname, the
LAN interfaces with their current addresses, the internal IP), refreshed at
boot, on every address change through a NetworkManager dispatcher hook, and by
the daily `check`: it is what the app's *Appliance* overview shows as "reach
this box at 192.168.1.72" — the pod has no other way of knowing the host's LAN.

**Intranet sites for the agents' browser** travel over the same bridge. The
agents' browser leaves through its egress proxy only, and the proxy refuses
every private address: on a box with no Internet it reaches nothing. An
appliance administrator lists the sites it may open in the app's *Appliance >
Agents' browser* page — a name (or `*.domain`) pinned to one or more networks,
or a network alone for access by address. The app drops
`browser-egress-requested` (JSON, the full list), `suite366-browser-egress.path`
runs `update.sh browser-egress consume-trigger`, and the host **revalidates
everything, from scratch**: private IPv4 networks only (RFC 1918), `/8` at the
widest, never the pod or Service ranges, never the node, never the box itself.
What is accepted is written in place in `values.yaml`, in the three keys this
command owns — `browser.egress.allowHosts` (what the proxy lets through),
`intranetCidrs` (what its NetworkPolicy opens, chart `drive` >= 0.12.0) and
`denyCidrs` (the box's own addresses and its docker bridge, inside the open
networks: opening the LAN the box sits on must not hand the browser the
instance seen from the LAN side) — then the release is rolled with `--atomic`
**from the deployed chart, rebuilt out of Helm's release record**, so a box
with no Internet needs no registry. A refusal changes nothing and is reported
in `browser-egress.json` with a code and the rank of the entry, never the
value; a failed roll puts the previous `values.yaml` back. A request made while
an update or a model switch is running is refused (`busy`), not queued. Only
ports 80 and 443 are open. `suite366-browser-egress-refresh.service` recomputes
the box's addresses at boot and on every address change (the same
NetworkManager hook) and rolls only when they moved. `browser-egress.json`'s
presence is the app's cue, as with `power.json`; it is published only once
`values.yaml` carries the `browser.egress` block, which `update.sh apply`
converges on a box installed earlier. A name must be resolved by the DNS
servers the box uses: an mDNS-only name is not, an Active Directory `.local`
domain served by a regular DNS server is. `sudo update.sh browser-egress show`
lists the entries in place.

**The customer's certificate authorities** travel over the same bridge. The
customer has no access to the system of the box, and their internal sites are
signed by their own CA. An appliance administrator adds it in the app's
*Appliance > Certificates* page. The app drops `certificates-requested` (JSON,
the full list), `suite366-certificates.path` runs `update.sh certificates
consume-trigger`, and the host **revalidates every certificate**: an authority
(`CA:TRUE`), not expired unless already in place, never a private key, 20
certificates and 48 KB at most. They are kept in `client-ca.pem` and written
after the box's own CA in `values.yaml`'s `customCA`, so both survive updates and
a re-run of `install.sh`. The release is then rolled as above, from the deployed
chart; the app restarts. A failed roll puts the previous list back. The outcome
is in `certificates.json`, whose presence is the app's cue: it is published on
chart `drive` >= 0.15.0, the first to hand the certificates to the agents'
browser. A certificate opens no network access. `sudo update.sh certificates
show` lists them.

The apply reuses the box's install-time parameters (`values.yaml`, `llm/.env`,
`update.env`) — nothing is re-asked. After each apply, `update.sh` refreshes
itself from the repo and re-installs the trigger units, so the update mechanism
itself rolls forward with regular updates. That refresh is signature-verified on
any appliance holding the package public key (see *Signed channels* below);
disable it entirely with `SELF_UPDATE=0` in `update.env`.

**Extension hooks**: a layer installed on top of this product (the
`suite366-fleet` layer on a rented box) puts an executable in
`/opt/suite366/hooks.d/`, and `update.sh` calls it at the end of every `check`
(the daily timer) and every `apply` with that verb, plus `DATA_DIR`,
`UPDATE_SOURCE`, `OFFLINE_PKG` and the package keys in its environment. Only a
root-owned directory and root-owned regular files writable by nobody else are
run; a hook's failure is logged and never fails the update. Without it the
fleet layer stayed as it was installed while the channel moved everything else.

**App version pinning**: the appliance pins the app + sandbox image tags in
`values.yaml` (offline safety), so a bare `helm upgrade` never moves the app.
`channel.json`'s `app_version` is what rolls the app forward: on apply,
`update.sh` rewrites the pins to the new tag before upgrading.

### Offline updates from a USB drive

A site with no outbound access updates from a **signed package** instead. The
online check is unchanged and still primary — USB is an *additional* source, and
the two coexist: `check` tries the network and never fails fatally when it is
unreachable, so a verified package still produces an "update available" prompt,
and a reachable network never invalidates a staged one. `state.json` carries both
sources plus the resolved best target (highest app version wins; online wins a tie
since it needs no image import).

Build one (needs docker + helm + the signing key):

```bash
tools/gen-package-key.sh ~/.secrets/package-release      # once, ever
PACKAGE_PRIVATE_KEY=~/.secrets/package-release.key \
  tools/build-offline-package.sh --arch arm64 --min-from 1.8.0
```

Copy the resulting `suite366-update-<version>/` directory to the **root** of a USB
drive, then on the appliance:

```bash
sudo /opt/suite366/update.sh scan-usb /media/usb   # verify + stage; applies nothing
```

The admin then confirms in the app exactly as if the box were online. Deploy the
**public** half of the key to each appliance as
`/opt/suite366/package-release.pub` (`PACKAGE_PUBLIC_KEY`); with no key installed
every package is refused, which is the right default.

Verification is **all-or-nothing**: one Ed25519 signature over a `SHA256SUMS` that
covers every file in the package, `manifest.json` included. One bad byte anywhere,
a foreign signature, a downgrade, or an unmet `min_from_version` and the whole
package is refused — and the refusal is shown in the admin UI, not just written to
the journal. A verified package is copied off the drive before use, so the key can
be unplugged and a mid-copy removal cannot truncate an image tar.

```bash
tools/test-package-verify.sh   # 18 assertions against real signatures + tampering
```

### Signed channels

TLS proves you reached the right host. It says nothing about who wrote the file —
and `channel.json` decides which chart version and which vLLM image every
appliance is told to run, while `update.sh` is fetched over the same channel and
then runs **as root** on the next apply.

So the channel is signed, and one signature covers both: `channel.json` carries
`updater_sha256`, which the signature protects, so verifying the manifest
transitively verifies the updater.

```bash
PACKAGE_PRIVATE_KEY=~/.secrets/package-release.key tools/sign-channel.sh
# -> recomputes updater_sha256 from update.sh, signs channel.json,
#    and verifies its own output the way an appliance will
git add channel.json channel.json.sig && git commit
```

Behaviour on the appliance is **strict, always** (since 2026-10-13): the public
key is embedded in `install.sh`/`lib/config.sh` and in `update.sh` itself, written
to `package-release.pub` by the installer and by the updater where it is missing,
so a box installed before that date becomes strict at its next `check`. The
channel manifest must be signed by that key (or by `package-release-next.pub`
during a rotation), `update.sh`, `backup.sh` and the host layer must match the
hashes the signed manifest carries, and `update.sh` refreshes itself on `apply`
only — the admin who confirms an update is the consent; the daily `check` never
replaces root-run code any more. Before that, a box without the key trusted TLS
alone and the daily timer refreshed the updater from `main`: whoever could push
there was root on every such box within a day.

The signer also stamps a `serial` (seconds since the epoch at signing) and an
`expires` a year out, and a box remembers the highest serial it accepted
(root-only, `.private/channel-serial`): an older signed `channel.json` replayed
from the git history, or an expired one, is refused — it could otherwise walk a
box back to an updater, a backup agent, a host layer or a vLLM image it had
moved past, all "signed". A re-sign is a new serial on purpose. Every value the
manifest names (versions, image reference, pins) is also validated before any
`sed` rewrites a pin with it. For USB packages, a symlink or special file inside
the package is refused outright, and the staged copy is verified in full again
(signature and completeness, not only checksums): what is applied is what was
verified.

Both paths **fail closed**: a bad signature makes the manifest unusable
rather than merely suspicious, and a verified USB package can still carry the box
forward. The practical consequence is that forgetting to re-sign does not break the
fleet, it *stops* it — every box keeps its current version silently. The
`channel-signature` workflow exists to catch that before it ships, and
`tools/test-package-verify.sh` covers the refusal paths (23 assertions: foreign
key, tampering after signing, missing signature, stale hash).

By default each box polls the `channel.json` shipped in this repo, so it tracks
the releases published here. Point a box at a manifest you control with
`MANIFEST_URL=…`, or get a push notification by setting `UPDATE_WEBHOOK=…`
(env vars honored at install time, persisted to `/opt/suite366/update.env`).

**The beta channel** puts an app version that is not released yet on the boxes
that ask for it. It is an overlay: the box reads the stable manifest like any
other, then `channel-beta.json` (on the `beta` branch) may replace the app
version, the chart version and the notes. The scripts root runs and the vLLM
image always come from the stable manifest. The overlay is signed with its own
key, which only a subscribed box holds, so publishing a beta needs neither the
release key nor its approval.

```bash
sudo /opt/suite366/update.sh channel beta <key>   # the key: first time only
sudo /opt/suite366/update.sh check                # then apply, here or in the app
sudo /opt/suite366/update.sh channel stable       # leave; the next apply goes back
```

To publish one: build the images from the branch with `Publish Public Image`
(suite-366) under `<stable app>-beta.N`, `latest` unchecked, then run the
`Release beta` workflow here with the same version. The number is relative to the
app the stable channel runs *now*: `1.42.0-beta.1` sorts between 1.42.0 and
1.42.1, so the next stable release replaces it by itself, **including when that
release does not contain the change being tried**. Publish a new beta on top of it
to keep trying.

A beta that is unreachable, badly signed or malformed is ignored, and the box
follows stable. Keep it to boxes you can afford to reinstall: a beta runs its
database migrations, and leaving the channel does not undo them.

**Running your own fleet?** Host a `channel.json` anywhere reachable over HTTPS
(a fork's raw URL, an object store, an internal web server) and set
`MANIFEST_URL` to it on each box. Rolling everything forward is then a single
edit: bump `chart_version` (and/or `app_version` / `vllm_image`) in your manifest, and every
appliance picks it up within a day (no per-box changes). If you also mirror the
chart and images, point `CHART_REF` (and, at install time, `BASE_URL`) at your
own registry.

To update the **app config** (not the version): edit
`/opt/suite366/values.yaml` (via `sudo`, the directory is 0700) and run
`sudo /opt/suite366/update.sh apply`, or call `helm upgrade` directly:

```bash
sudo helm upgrade drive oci://ghcr.io/scriptor-group/chart/drive \
  --version 0.7.1 -n suite366 -f /opt/suite366/values.yaml
```

**Note on `nvidia-smi` on GB10**: with unified memory, the `memory.used/free`
fields return `N/A`. To monitor memory pressure, use `free -h` on the host.

### Uninstall

[`uninstall.sh`](uninstall.sh) reverses everything `install.sh` created, in the
opposite order: the systemd units, the two generated `/usr/local/bin` helper
scripts, the vLLM Docker stack, the k3s cluster (via `k3s-uninstall.sh` — which
takes the app, cert-manager, the sandbox namespace and all PVCs with it), the
`suite0` stable-IP interface, the CA copy, and `/opt/suite366` **including the
downloaded models**. It is idempotent and best-effort, so re-running it (or
running it on a partial install) is safe.

```bash
# unattended: refuses on a box that holds a backup key unless you say you have it
curl -fsSL https://get.suite366.ai/uninstall.sh | sudo ASSUME_YES=1 I_HAVE_THE_BACKUP_KEY=1 bash
# or, from a checkout:
sudo ./uninstall.sh          # prompts for confirmation (type 'yes'), after warning about the key
```

Options (environment variables, like the installer):

| Var | Effect |
| --- | --- |
| `ASSUME_YES=1`  | skip the confirmation prompt (**required** for `curl \| bash`, which has no TTY). Not enough on its own when `/opt/suite366/backup-private/repo.pass` exists: that file is the only copy of the backup encryption key, and deleting it unattended is refused unless one of the next two is also set |
| `I_HAVE_THE_BACKUP_KEY=1` | you have copied the repository key somewhere safe (or accept losing every snapshot): lets `ASSUME_YES=1` delete it |
| `KEEP_MODELS=1` | remove `/opt/suite366` but keep the model cache (`…/models`), so a re-install doesn't re-download 15+ GiB |
| `KEEP_DATA=1`   | leave `/opt/suite366` entirely untouched (models + config + certs + the backup key) |
| `KEEP_K3S=1`    | keep k3s + Helm; remove only the Suite 366 workloads (helm release, namespaces, cert-manager) |
| `PRUNE_IMAGES=1`| also remove the vLLM + nginx Docker images (several GiB) |

It deliberately leaves shared/system-level things alone (Docker, the NVIDIA
container toolkit, `/etc/cdi/nvidia.yaml`, the `avahi-daemon` package, the Helm
client); the run ends with a summary listing how to remove those by hand. If
you installed with non-default values (`DATA_DIR`, `NAMESPACE`, `SUITE_IFACE`,
…), pass the same overrides to `uninstall.sh` — it also reads the install-time
identity recorded in `/opt/suite366/update.env`.

## Survival across reboots

On DGX OS, the NVIDIA Container Toolkit auto-generates CDI device specs at
container start, but only under `/var/run/cdi/` (a tmpfs that is wiped at
every reboot). Compose services declared with `gpus: all` (which we use) then
fail to start with:

```
CDI device injection failed: unresolvable CDI devices nvidia.com/gpu=all
```

…and crash-loop forever (`vllm-llm` exits in <10s, `vllm-embed` and
`vllm-proxy` never get past their `depends_on: service_healthy` gate).

The installer therefore writes a **persistent** CDI spec at
`/etc/cdi/nvidia.yaml` during preflight (`nvidia-ctk cdi generate`).

Persistent is not the same as correct, though. The spec pins the device-node
**majors**, and `/dev/nvidia-uvm`'s major is allocated dynamically at each boot
(497, 498, …). A spec written on an earlier boot keeps the old number, and every
GPU container is then handed a device node on the wrong char device. That one is
nasty to diagnose, because it hides where you look first:

- `nvidia-smi` works — on the host **and inside the container**, because NVML
  goes through `/dev/nvidiactl` (major 195, fixed);
- the driver, the kernel modules and `/dev/nvidia*` are all healthy;
- the only symptom is `torch.cuda.init()` raising `CUDA unknown error - this may
  be due to an incorrectly set up environment`, which names neither CDI nor the
  driver — with vLLM crash-looping behind it.

So the spec is refreshed in two places, and both are needed:

- **every installer run** (preflight), which fixes a box you are already working
  on;
- **every start of `suite366-vllm.service`**, via an `ExecStartPre` that runs
  `nvidia-ctk cdi generate` before Compose creates the containers — devices are
  injected at container *creation*, so a later refresh would be too late. It is
  best-effort (`-` prefix): it can never hold the stack down when the spec is
  already good.

NVIDIA ships `nvidia-cdi-refresh.service` for this, but it cannot be relied on
here: it is disabled by default, it writes to `/var/run/cdi/` (leaving the stale
`/etc/cdi/nvidia.yaml` in place beside it), and it is ordered
`After=multi-user.target` — so it runs *after* the LLM stack, and on a box where
`plymouth-quit-wait.service` hangs (DGX OS boots with `quiet splash`) the target
is never reached and the unit never runs at all. Worth knowing beyond CDI: check
`systemctl list-jobs` before trusting anything ordered after that target.

To check a box by hand, compare the live major against the one in the spec:

```bash
grep -i nvidia /proc/devices | grep uvm                     # e.g. 498 nvidia-uvm
grep -A1 'path: /dev/nvidia-uvm' /etc/cdi/nvidia.yaml       # must match
```

If they differ:

```bash
sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml
sudo systemctl restart suite366-vllm
```

The k3s service, mDNS unit, and the chart workload (Postgres/MinIO/etc. PVCs
on `local-path`) all survive reboots without manual intervention once CDI is
persistent.

### Booting before the network

`vllm serve <repo id>` asks the Hugging Face Hub for the repository's file list
at **every** start, checkpoint on disk or not, and that call has no fallback to
the cache: with no answer the engine exits in a few seconds. A box whose WiFi
associates a minute after `suite366-vllm.service` starts (the unit is ordered
after `network-online.target`, which the box's own interfaces satisfy at once)
used to lose its AI for the day: `vllm-llm` crash-looped on `Temporary failure
in name resolution`, Compose read the restarting container as unhealthy and
never started `vllm-proxy`, `vllm-embed` or `vllm-stt`, and the unit failed —
while the generative engine came up by itself seconds after the WiFi did, with
nothing in front of it.

Each engine now decides before it starts (`llm/hf-offline.sh`):

| On disk | The Hub answers | Start |
| --- | --- | --- |
| no  | — | as before: the checkpoint has to be downloaded |
| yes | yes | as before |
| yes | no | `HF_HUB_OFFLINE=1`: vLLM resolves the id to the snapshot directory and reads everything from the disk |

The decision is the first line of each engine's log:

```bash
docker logs suite366-vllm-llm 2>&1 | grep '^>>'
# >> nvidia/Qwen3.8-27B-NVFP4: the Hugging Face Hub does not answer — serving the checkpoint on disk (revision 482ca0f3…, HF_HUB_OFFLINE=1)
```

`HF_HUB_OFFLINE` is never set in the compose: a constant `1` would make the
first boot, which has to download, impossible. Setting it by hand on a service
(either value) is honoured as is.

A stack left half-started by an older host layer is repaired with
`sudo systemctl restart suite366-vllm` once the network is up.

## Remote storages (SMB shares, NFS volumes)

The app shows a customer's file shares in Drive (Settings of the organisation
-> Remote storages) without speaking SMB or NFS itself: everything goes through
the `drive-rclone` pod (`rclone rcd --rc-serve`, chart drive >= 0.13.0), which
the app drives over rclone's rc API. The pod keeps nothing (its config lives
in `/tmp`; the app recreates its remotes after a restart) and its password is
generated in `secret-drive-app`. A NetworkPolicy lets only drive-app in, and
lets rclone out on TCP 445 (SMB) only, without DNS: the app checks the host an
admin typed (cloud metadata, loopback and link-local refused, private networks
allowed) and hands rclone an IP address.

- **SMB shares**: nothing to do on the host. The box must reach the NAS on
  445; give the NAS a stable address.
- **NFS exports** are mounted **on the host**, one subfolder per volume under
  `/opt/suite366/remote-storage` (`/mnt` in the pod, read-only). A mount made
  after the pod started shows up without a restart. Until the app can ask for
  a mount itself, mount by hand (NFSv4: an NFSv3 server without `mountd` refuses
  it; `nfs-common` must be installed):

  ```bash
  sudo mkdir -p /opt/suite366/remote-storage/archives
  echo 'nas.lan:/volume1/archives /opt/suite366/remote-storage/archives nfs4 ro,_netdev,nofail 0 0' \
    | sudo tee -a /etc/fstab
  sudo mount /opt/suite366/remote-storage/archives
  ```

  The pod runs as uid 1001: the files must be readable by it (world-readable,
  or a group added with `rclone.supplementalGroups` in `values.yaml`). An
  appliance admin then picks `archives` in the app; an organisation admin
  never sees the volumes.
- `update.sh` adds the `rclone:` block to an existing box's `values.yaml`
  (present = left alone: `enabled: false` keeps it off) and creates the folder
  `root:1001 0750`.

## Licensing and several organisations

A box belongs to **one customer**, who may run **several organisations** on it
(subsidiaries, departments): each has its own data, members, SSO and settings,
isolated by the application exactly as on the cloud — one database, one bucket,
one vLLM, one backup set underneath. What is about the *machine* rather than an
organisation (system update, model switch, backups and their key, publication,
support windows, creating organisations) belongs to the customer's **appliance
administrators**: a per-user role the app grants to whoever registers the first
organisation, then manages from *Appliance → Administrators*. Free sign-up never
creates an organisation on a box that already has one.

How many organisations the box may host is decided by an **instance licence**:
an EdDSA JWT with `scope: "instance"`, issued off-box by the owner with the
app's generator and installed as `LICENSE_KEY`. Without one the app hosts a
single organisation. With one, `limits.maxOrganizations` caps them (`--max-orgs`;
absent = unlimited) and the **seats are pooled across the box**: a user counts
once, at their highest role, however many organisations they belong to.

Issue a token (owner side — the private key never reaches a box):

```bash
cd suite-366/serveur
npx tsx scripts/generate-license.ts --offline --instance \
  --private-key-file ~/.secrets/license-issuer.pem \
  --licensee "Acme (spark-abc123)" --type custom --max-orgs 3 --included-seats 40 --days 3650
```

Install it — at install time (`LICENSE_KEY="$(cat acme.jwt)" sudo -E ./install.sh`,
kept across re-runs), or on a running box:

```bash
sudo /opt/suite366/update.sh license set -     # token on stdin: never in argv or history
sudo /opt/suite366/update.sh license show
```

Both refuse a token that is not an instance licence, and refuse ANY token while
the app is older than `LICENSE_MIN_APP` (`lib/config.sh`): on an older app a
licence means unlimited organisations with open sign-up on the LAN. `license set`
needs the chart reachable (online, or a staged USB package): it rewrites
`values.yaml` and rolls the release so the Secret reaches the app. The token is
a secret — it licenses any box that trusts the public key — and sits in
`values.yaml` (0600) and in the backup set (encrypted).

Two consequences to say out loud to a customer:

- backup and restore are **whole-box** (one repository, one key, every
  organisation); there is no per-organisation restore, and the repository key
  is shown once, to the appliance administrators;
- the workbench pods are capped per organisation (`sandbox.workbench.limits.maxPerOrg`,
  8 of the box's 10) so one organisation cannot take every slot.

`ADMIN_EMAIL` (→ `APPLIANCE_ADMIN_EMAIL`) closes the last hole: only that account
may register the first organisation on a LAN-exposed box. Ship the app release
that carries the gate before provisioning any token (`update.sh check` shows the
app version).

## Security posture

- `/etc/rancher/k3s/k3s.yaml` is the k3s default **0600** (cluster-admin
  credentials - bypass RBAC). Any local user with read access becomes
  cluster-admin and can dump every secret rendered by the chart. Inspect
  via `sudo` only.
- `/opt/suite366/` is **0700 root:root**. Contains `values.yaml`
  (carries `VLLM_API_KEY` in clear), `llm/.env`, and the chart's rendered
  state. Do not loosen.
- `/opt/suite366/llm/.env` is **0600** (vLLM key, HF token).
- `/opt/suite366/values.yaml` is **0600** (vLLM key copy fed to Helm).
- **Intranet sites for the agents' browser** are the one place where a request
  from the app ends up rewriting `values.yaml` and opening a NetworkPolicy
  towards the customer's LAN. The pod is treated as hostile: the host
  revalidates the request (private networks only, never the cluster, the node
  or the box), reads the trigger once from a root-only copy, and a network that
  contains the box keeps the box's own addresses denied. Opening a whole
  network gives the agents' browser everything in it on ports 80/443 (a router's
  admin page included): prefer a name pinned to a narrow network. Between a
  change of the box's LAN address and the refresh that follows it (seconds,
  minutes when the box is busy), the new address is not yet denied.
- **Remote storages**: rclone's rc API reaches everything rclone can (shares,
  mounted volumes); its Service is internal and its NetworkPolicy admits
  drive-app only. Never expose port 5572 nor run rclone with `-v`/`-vv`: its
  errors repeat the parameters of a call, SMB passwords included.
- **CVE-2026-126533** (kube-controller-manager up to v1.36.7, so every k3s
  this installer has put on a box): a crafted ownerReference can send the
  garbage collector's token, which reads every Secret, to a pod behind a proxy.
  `update.sh` converges the advisory's `ValidatingAdmissionPolicy`
  `deny-garbage-collector-proxy` (Deny) at the install, the daily check and
  every apply. It stays after a k3s upgrade: the garbage collector never uses a
  proxy, and nothing upgrades k3s on an installed box.
- `/usr/local/share/suite366-local-ca.crt` is **0644** - a *public* CA cert,
  safe to scp to client machines as-is (no `sudo cat` needed).
- The `curl|sudo bash` chain (k3s, Helm, this installer) relies on TLS +
  the integrity of `get.k3s.io`, `raw.githubusercontent.com`, and the host
  serving `install.sh`. If you need provenance, fork this repo and pin
  `BASE_URL` to your own raw GitHub URL.

## TLS / browser trust

The CA is published at two paths:
- `/usr/local/share/suite366-local-ca.crt` (0644) - ready to `scp` to client
  machines.
- `/opt/suite366/suite366-local-ca.crt` (0644 inside a 0700 directory, so
  root-only access from outside) - same bytes, kept next to the rest of the
  install state.

Install one of these on each client (system keychain / trusted authorities)
to suppress the HTTPS warning.

## Known limitations

- **mDNS** doesn't traverse VPNs or networks that block multicast → fallback:
  add entries to the clients' `/etc/hosts` (`<IP> drive.suite366.local …`), or
  switch to `HOST_MODE=dns` (see *[Custom hostnames and
  TLS](#custom-hostnames-and-tls)*).
- The `.local` TLD is the standard mDNS space (intentional), and mDNS is only
  ever consulted for it. On a routed multi-subnet network, use `HOST_MODE=dns`
  with a real internal domain.
- **Very long context workloads (>200k tokens)**: prefill takes ~10 min on
  GB10 (cf. § GB10 realities). If your traffic exceeds 14% of >200k calls,
  consider RAG / app-side chunking to keep prompts under 100k.

## License

See [LICENSE](LICENSE).
