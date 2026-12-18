# DevOps take-home: demo service on kind

A small Python HTTP service, packaged as a non-root container, deployed with a
Helm chart behind ingress-nginx on a local kind cluster by one idempotent
script. Part 4 (the debug lab) and Part 5 (written answers) live in `lab/` and
`ANSWERS.md`.

## What's here

| Path | Part | Contents |
|---|---|---|
| `setup.sh` | 3 | One command: kind cluster `demo`, ingress-nginx, image build + load, Helm release `demo`, smoke test. Safe to re-run. |
| `README.md` | 6 | This file. |
| `ANSWERS.md` | 5 | Written answers. |
| `service/` | 1 | `app/` (stdlib-only Python 3.14 server), `tests/` (unittest), multi-stage `Dockerfile`, `.dockerignore`. |
| `chart/` | 2 | Helm chart: Deployment, Service, Ingress (`demo.local`), ConfigMap, `helm test` hook. |
| `lab/` | 4 | Debug-lab handout. `scenario.sh` and `cluster-state/` unmodified; fixes in `broken-chart/`; `FINDINGS.md`; `part4-session.log`. |
| `.github/workflows/ci.yml` | bonus | shellcheck, helm lint, render checks, unit tests, image build, Trivy (image + config), then `setup.sh` twice on kind. |

## Run it

Prerequisites: Docker, kind, kubectl, Helm, curl, sha256sum. Ports 80 and 443 on
127.0.0.1 must be free (the kind node maps them for the Ingress).

Tested with Docker 29.10, kind v0.33.0, kubectl v1.36.8 and Helm v4.3.3. Helm 3
is supported (see the Helm 4 note under Design notes).

```bash
./setup.sh
```

What it does, in order: checks prerequisites, creates (or reuses) the kind
cluster `demo`, installs a pinned and checksum-verified ingress-nginx, waits for
its admission webhook, builds `demo-service:0.1.0`, loads it into the node,
runs `helm upgrade --install --wait`, then curls the service through the
Ingress.

It is idempotent: a second run reuses the cluster, skips the ingress-nginx
apply if the pinned version is already there, and converges the release. On my
machine the first run takes about 1m50s and a second run about 5s.

Cleanup: `kind delete cluster --name demo`.

## Verify

All commands are copy-paste from the repo root.

```bash
# GET / through the Ingress -> {"app": "demo-app", "version": "0.1.0", "pod": "demo-..."}
curl -s -H 'Host: demo.local' http://127.0.0.1/

# Health check status code -> 200
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: demo.local' http://127.0.0.1/healthz

# What is running
kubectl --context kind-demo -n demo get pods,svc,ingress
```

ConfigMap live reload (no restart, no rollout):

```bash
kubectl --context kind-demo -n demo patch configmap demo-app --type merge \
  -p '{"data":{"APP_NAME":"patched"}}'

# Repeat until both pods answer "patched" (I measured ~11s for both pods)
for i in $(seq 1 30); do curl -s -H 'Host: demo.local' http://127.0.0.1/; echo; sleep 1; done
```

Helm test hook:

```bash
helm test demo -n demo --kube-context kind-demo
```

Value overrides (examples):

```bash
helm upgrade demo ./chart -n demo --kube-context kind-demo --reuse-values --set replicaCount=3
helm upgrade demo ./chart -n demo --kube-context kind-demo --reuse-values --set config.appName=from-helm
```

A config change through Helm rolls the pods (via the `checksum/config`
annotation), so the new value is in both env and files.

Unit tests (no cluster needed; the same tests also run inside the Docker build):

```bash
cd service && python3 -m unittest discover -s tests -v
```

## Design notes

- **Live ConfigMap reload.** The same ConfigMap feeds `APP_NAME`/`VERSION` as
  env vars *and* is mounted as a volume at `/etc/app/config` (no `subPath`,
  because `subPath` mounts never update). The app reads env, then on every
  request lets the mounted files override it. A `kubectl patch` therefore shows
  up in `GET /` without a restart once kubelet syncs the volume. The app reads
  both keys through the `..data` symlink so it never mixes old and new values.
- **kind kubelet `syncFrequency: 10s`.** The default is 1 minute; 10s keeps the
  patch-to-visible time around 10–20s.
- **`checksum/config` annotation.** Env vars are only read at start, so a
  `helm upgrade` that changes config rolls the pods.
- **Image tag.** The tag is fixed in `values.yaml` (`0.1.0`) and `setup.sh`
  builds exactly that tag, so harness overrides that do not pass an image still
  find it. `setup.sh` also sets a pod annotation with the image ID, so a code
  change under the same tag still rolls the pods.
- **Helm 4 and `kubectl patch`.** Helm 4 uses server-side apply by default.
  After a `kubectl patch` of the ConfigMap, kubectl co-owns those fields and
  every later upgrade failed with a field-manager conflict. I found this while
  testing (commit "Fix Helm upgrade conflict after ConfigMap patch").
  `setup.sh` now passes `--server-side=false` on Helm 4 only (Helm 3 has no
  such flag and already uses client-side apply).
- **ingress-nginx.** The kind manifest for `controller-v1.15.1` is downloaded
  from a pinned URL and checked against a sha256 before it is applied.
  `setup.sh` then waits until the admission webhook actually accepts an
  Ingress (dry-run probe), which avoids a common race on first install.
- **kind load fallback.** With Docker's containerd image store,
  `kind load docker-image` can fail; `setup.sh` then falls back to
  `docker save` of a single-platform archive and `kind load image-archive`.
- **Security context.** Runs as UID/GID 10001 (numeric, so `runAsNonRoot` can
  verify it), read-only root filesystem, all capabilities dropped, no
  privilege escalation, seccomp `RuntimeDefault`, no ServiceAccount token
  mounted. The image is pinned by tag and digest, pip/setuptools are removed
  from the runtime stage, and bytecode is precompiled so nothing needs to
  write to the filesystem.
- **Recovery.** If an interrupted run left the release in a pending state,
  `setup.sh` rolls it back (or uninstalls it) before upgrading. On failure it
  prints pods and recent events.

## Resources and why

| | CPU | Memory |
|---|---|---|
| requests | 50m | 64Mi |
| limits | 250m | 128Mi |

What I measured with `docker stats` on a container of this image:

- idle: 12.7 MiB
- under a 20s loop of 8 parallel curl workers (~11.7k requests): 13.1–13.6 MiB
  and 26–87% of one core

Why these numbers:

- **Requests** are roughly the steady state plus headroom, so the scheduler
  reserves what the pod really needs without wasting node capacity. 64Mi is
  about 5x idle memory; 50m covers idle and light traffic.
- **Memory limit (128Mi)** is about 10x what I observed. That absorbs spikes,
  but a real leak still hits the limit and gets the container OOM-killed and
  restarted, instead of slowly starving the node.
- **CPU limit (250m)** allows bursts to 5x the request, but is low enough that
  one pod cannot be a noisy neighbour. The trade-off: under my load test the
  process wanted up to ~0.9 core, so with this limit it gets CFS-throttled and
  latency goes up under heavy load. Many teams drop CPU limits for
  latency-sensitive services; I kept one because the spec asks for limits and
  it protects a shared node.
- **In production** I would derive these from real metrics, for example p95
  usage over a week plus VPA recommendations in "Off" mode, not from a
  20-second test on a laptop.

## What I deliberately skipped, and the risk

| Skipped | Risk |
|---|---|
| TLS on the Ingress | Traffic is plain HTTP; fine on localhost, not acceptable anywhere real. Would use cert-manager. |
| NetworkPolicies | Any pod in the cluster can reach the service. |
| PodDisruptionBudget / HPA | A node drain can take both replicas at once; no scaling under load. |
| Image signing, SBOM, registry push | The image is only built locally and loaded into kind, so there is no provenance or supply-chain verification. |
| Moving off ingress-nginx | ingress-nginx is retired and gets no more CVE fixes. I would move to Gateway API (see `ANSWERS.md`). |
| Pinning the kind node image | I don't know the harness's kind version, so I use kind's default node image. `KIND_NODE_IMAGE` overrides it. Kubernetes version can differ between runs. |
| Trivy gate uses `--ignore-unfixed` | Known HIGH/CRITICAL issues with no fix available do not fail CI; they are accepted silently. |
| `apk upgrade` in the Dockerfile | Gets zero HIGH/CRITICAL today, but two builds of the same commit can produce different images. |
| Multi-arch build | Image is built only for the host architecture. |
| Running Helm 3 end to end | Helm 3 compatibility is by design (flag only added on v4), not tested by a real run. |

## What I would change for production

- Push images to a registry with immutable tags (commit SHA or digest), sign
  them (cosign) and attach an SBOM; verify signatures at admission.
- Replace ingress-nginx with a maintained Gateway API implementation, add TLS
  via cert-manager.
- Add NetworkPolicies (default deny, allow from the gateway only), a PDB, an
  HPA, and topology spread across nodes/zones.
- Right-size resources from real metrics (VPA recommendations, p95 usage), and
  review whether a CPU limit is worth the throttling.
- Metrics (`/metrics` for Prometheus), alerts on error rate and latency, and
  shipping the JSON logs to a central store.
- Separate liveness and readiness logic (readiness should reflect
  dependencies once the service has any).
- Deploy through GitOps (Argo CD or Flux) with per-environment values, instead
  of a script.
- Rebuild on a schedule to pick up base-image fixes, with the base image pinned
  by digest and updated by Renovate, instead of `apk upgrade` at build time.
- Multi-arch images; pin the Kubernetes version per environment.

## Part 4: debug lab

My notes are in [`lab/FINDINGS.md`](lab/FINDINGS.md) and the recorded terminal
session is [`lab/part4-session.log`](lab/part4-session.log). Each defect has its
own commit fixing `lab/broken-chart/` (security context `runAsUser`, `PORT`,
writable cache volume for the worker, gateway backend address, reporter
RoleBinding, metrics CPU within the LimitRange, migrate Job restart policy).
`scenario.sh` and `cluster-state/` are unmodified.

Final state on a clean `reset` → `up` → `verify`: **9 of 11 checks pass**.
The two failures (`deployment reporter` not ready, `reporter /report`) share
one cause that is not in the chart: the supplied image `eb-debug-app:1.0.1`
reads only the first 1024 bytes of the Kubernetes API response, and this
namespace's pod list is about 51 KB. I proved it (empty-namespace test, mock
API, binary analysis) and documented it in FINDINGS rather than hiding the
symptom; removing the probe or scaling to zero would only make the check lie.

## How I used AI

<!-- TODO: author to review and personalise -->

I used Claude Code (Anthropic) throughout.

- **Research.** Tool versions, base images, how ConfigMap volume updates and
  kubelet sync work, and the Gateway API migration for `ANSWERS.md`.
- **First drafts.** Parallel agents wrote the first versions of the service,
  chart, `setup.sh` and CI. I then ran them on a real kind cluster and fixed
  what broke. That is why the first commits are close together in time: they
  were committed after testing, not written in a few minutes.
- **What I had to correct.** Testing found a real bug the AI-written
  `setup.sh` missed: after a `kubectl patch` of the ConfigMap, the next Helm 4
  upgrade failed with a server-side apply field-manager conflict. The fix is
  in its own commit ("Fix Helm upgrade conflict after ConfigMap patch").
- **Part 4.** I ran every command in the recorded terminal. The AI read the
  log as it grew, suggested the next commands, and made the chart edits, which
  I reviewed with `git diff` in the recording before applying them with
  `./scenario.sh up`. For the reporter, AI agents also ran checks outside the
  recording: resource and filesystem experiments, a disassembly of the image
  binary, and the image run against a mock API server. `FINDINGS.md` marks
  which evidence came from where; the decisive empty-namespace test is in the
  recording.
- **Review.** AI review agents checked the Python code, security, chart,
  `setup.sh` and CI; I applied the fixes I agreed with in separate commits.
- **Writing.** README, `ANSWERS.md` and `FINDINGS.md` were drafted with AI and
  edited by me.

I can explain and change any part of this submission without the AI.
