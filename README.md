# DevOps take-home: demo service on kind

A small Python HTTP service in a non-root container, deployed with Helm behind
ingress-nginx on a local kind cluster. One idempotent script builds and installs
all of it. The debug lab (Part 4) is in `lab/`, the written answer (Part 5) in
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

Prerequisites: Docker, kind, kubectl, Helm, curl, sha256sum. Ports 80 and 443
on 127.0.0.1 must be free, because the kind node maps them for the Ingress.

Tested with Docker 29.10, kind v0.33.0, kubectl v1.36.8 and Helm v4.3.3. Helm 3
also works (see the Helm 4 note under Design notes).

```bash
./setup.sh
```

In order, it checks prerequisites, creates or reuses the kind cluster `demo`,
installs a pinned, checksum-verified ingress-nginx, waits for its admission
webhook, builds `demo-service:0.1.0`, loads it into the node, runs
`helm upgrade --install --wait`, and curls the service through the Ingress.

Re-running is safe. The second run reuses the cluster, skips the ingress-nginx
apply when the pinned version is already there, and converges the release. On
my machine the first run takes about 1m50s, the second about 5s.

Cleanup: `kind delete cluster --name demo`.

## Verify

Every command runs as-is from the repo root.

```bash
# GET / through the Ingress -> {"app": "demo-app", "version": "0.1.0", "pod": "demo-..."}
curl -s -H 'Host: demo.local' http://127.0.0.1/

# Health check status code -> 200
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: demo.local' http://127.0.0.1/healthz

# What is running
kubectl --context kind-demo -n demo get pods,svc,ingress
```

ConfigMap live reload, with no restart and no rollout:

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

Value overrides:

```bash
helm upgrade demo ./chart -n demo --kube-context kind-demo --reuse-values --set replicaCount=3
helm upgrade demo ./chart -n demo --kube-context kind-demo --reuse-values --set config.appName=from-helm
```

A config change through Helm does roll the pods (the `checksum/config`
annotation changes), so env and mounted files both get the new value.

Unit tests. No cluster needed, and the same tests run inside the Docker build:

```bash
cd service && python3 -m unittest discover -s tests -v
```

## Design notes

- **Live ConfigMap reload.** One ConfigMap feeds `APP_NAME`/`VERSION` twice:
  as env vars, and as a volume at `/etc/app/config`. No `subPath`, because
  `subPath` mounts never update. The app starts from env, then on every request
  lets the mounted files override it. So a `kubectl patch` shows up in `GET /`
  without a restart, once kubelet syncs the volume. Both keys are read through
  the `..data` symlink, so a response never mixes an old value with a new one.
- **kind kubelet `syncFrequency: 10s`.** The default is 1 minute. At 10s the
  patch-to-visible time stays around 10–20s.
- **`checksum/config` annotation.** Env vars are read once, at start. A
  `helm upgrade` that changes config therefore has to roll the pods.
- **Image tag.** `values.yaml` fixes the tag at `0.1.0` and `setup.sh` builds
  exactly that tag, so harness overrides that don't pass an image still find
  it. `setup.sh` also sets a pod annotation with the image ID, so a code change
  under the same tag still rolls the pods.
- **Helm 4 and `kubectl patch`.** Helm 4 uses server-side apply by default.
  After a `kubectl patch` of the ConfigMap, kubectl co-owns those fields, and
  every later upgrade failed with a field-manager conflict. Testing caught it
  (commit "Fix Helm upgrade conflict after ConfigMap patch"). `setup.sh` now
  passes `--server-side=false` on Helm 4 only. Helm 3 has no such flag and
  already uses client-side apply.
- **ingress-nginx.** The kind manifest for `controller-v1.15.1` comes from a
  pinned URL and is checked against a sha256 before it is applied. `setup.sh`
  then waits until the admission webhook actually accepts an Ingress (a dry-run
  probe). That avoids a common race on first install.
- **kind load fallback.** With Docker's containerd image store,
  `kind load docker-image` can fail. `setup.sh` then falls back to
  `docker save` of a single-platform archive and `kind load image-archive`.
- **Security context.** UID/GID 10001 (numeric, so `runAsNonRoot` can verify
  it), read-only root filesystem, all capabilities dropped, no privilege
  escalation, seccomp `RuntimeDefault`, no ServiceAccount token mounted. The
  image is pinned by tag and digest. pip and setuptools are removed from the
  runtime stage and bytecode is precompiled, so nothing needs to write to disk.
- **Recovery.** If an interrupted run left the release pending, `setup.sh`
  rolls it back (or uninstalls it) before upgrading. On failure it prints pods
  and recent events.

## Resources and why

| | CPU | Memory |
|---|---|---|
| requests | 50m | 64Mi |
| limits | 250m | 128Mi |

Measured with `docker stats` on a container of this image:

- idle: 12.7 MiB
- 20s of 8 parallel curl workers (~11.7k requests): 13.1–13.6 MiB, and 26–87%
  of one core

Measured, not guessed. But it was 20 seconds on a laptop, so it's a sanity
check, not a sizing study.

How I got from there to the numbers:

- Requests are steady state plus headroom. The scheduler reserves what the pod
  needs without hoarding node capacity. 64Mi is about 5x idle memory; 50m
  covers idle and light traffic.
- The 128Mi memory limit is about 10x what I observed. It absorbs spikes, but a
  real leak still hits the ceiling, gets OOM-killed and restarts, instead of
  slowly starving the node.
- The 250m CPU limit allows bursts to 5x the request and stops one pod being a
  noisy neighbour. The cost: under my load test the process wanted up to ~0.9
  core, so at this limit it gets CFS-throttled and latency rises under heavy
  load. Plenty of teams drop CPU limits on latency-sensitive services. I kept
  one because the brief asks for limits and it protects a shared node.
- In production I'd size from real metrics, for example p95 usage over a week
  plus VPA recommendations in "Off" mode.

## What I deliberately skipped, and the risk

| Skipped | Risk |
|---|---|
| TLS on the Ingress | Plain HTTP. Fine on localhost, not acceptable anywhere real. I'd use cert-manager. |
| NetworkPolicies | Any pod in the cluster can reach the service. |
| PodDisruptionBudget / HPA | A node drain can take both replicas at once, and nothing scales under load. |
| Image signing, SBOM, registry push | The image is built locally and loaded into kind. No provenance, no supply-chain verification. |
| Moving off ingress-nginx | ingress-nginx is retired and gets no more CVE fixes. I'd move to Gateway API (see `ANSWERS.md`). |
| Pinning the kind node image | I don't know the harness's kind version, so I use kind's default node image (`KIND_NODE_IMAGE` overrides it). The Kubernetes version can differ between runs. |
| Trivy gate uses `--ignore-unfixed` | Known HIGH/CRITICAL issues with no fix available don't fail CI. They are accepted silently. |
| `apk upgrade` in the Dockerfile | Zero HIGH/CRITICAL today, but two builds of the same commit can produce different images. |
| Multi-arch build | The image is built for the host architecture only. |
| Running Helm 3 end to end | Helm 3 support is by design (the flag is only added on v4). I haven't tested it with a real run. |

## What I would change for production

- Push images to a registry with immutable tags (commit SHA or digest), sign
  them with cosign, attach an SBOM, and verify signatures at admission.
- Replace ingress-nginx with a maintained Gateway API implementation and add
  TLS through cert-manager.
- Add NetworkPolicies (default deny, allow from the gateway only), a PDB, an
  HPA, and topology spread across nodes and zones.
- Size resources from real metrics (VPA recommendations, p95 usage), and decide
  whether a CPU limit is worth the throttling.
- Expose `/metrics` for Prometheus, alert on error rate and latency, and ship
  the JSON logs to a central store.
- Split liveness and readiness. Readiness should reflect dependencies once the
  service has any.
- Deploy through GitOps (Argo CD or Flux) with per-environment values, not a
  script.
- Rebuild on a schedule to pick up base-image fixes, with the base image pinned
  by digest and bumped by Renovate, instead of `apk upgrade` at build time.
- Build multi-arch images and pin the Kubernetes version per environment.

## Part 4: debug lab

Notes are in [`lab/FINDINGS.md`](lab/FINDINGS.md), and the recorded terminal
session is [`lab/part4-session.log`](lab/part4-session.log). Each defect has its
own commit against `lab/broken-chart/`: security context `runAsUser`, `PORT`,
a writable cache volume for the worker, the gateway's backend address, the
reporter RoleBinding, metrics CPU within the LimitRange, and the migrate Job
restart policy. `scenario.sh` and `cluster-state/` are unmodified.

Final state on a clean `reset` → `up` → `verify`: 9 of 11 checks pass.

The two failures (`deployment reporter` not ready, `reporter /report`) have one
cause, and it isn't in the chart. The supplied image `eb-debug-app:1.0.1` reads
only the first 1024 bytes of the Kubernetes API response, and this namespace's
pod list is about 51 KB. I proved it three ways (empty-namespace test, mock API,
binary analysis) and wrote it up in FINDINGS instead of hiding the symptom.
Removing the probe or scaling to zero would only make the check lie.

## How I used AI

I used Claude Code (Anthropic) throughout. Where it helped, and where I had to
step in:

- **Research.** Tool versions, base images, how ConfigMap volume updates and
  kubelet sync work, and the Gateway API migration for `ANSWERS.md`.
- **First drafts.** Parallel agents wrote the first versions of the service,
  chart, `setup.sh` and CI. I ran them on a real kind cluster and fixed what
  broke. That's why the first commits are close together in time: they were
  committed after testing, not written in a few minutes.
- **What I had to correct.** Testing found a real bug the AI-written
  `setup.sh` missed. After a `kubectl patch` of the ConfigMap, the next Helm 4
  upgrade failed with a server-side apply field-manager conflict. The fix is in
  its own commit ("Fix Helm upgrade conflict after ConfigMap patch").
- **Part 4.** I ran every command in the recorded terminal. The AI read the log
  as it grew, suggested the next commands, and made the chart edits. I reviewed
  each edit with `git diff` in the recording before applying it with
  `./scenario.sh up`. For the reporter, AI agents also ran checks outside the
  recording: resource and filesystem experiments, a disassembly of the image
  binary, and the image run against a mock API server. `FINDINGS.md` marks which
  evidence came from where. The decisive empty-namespace test is in the
  recording.
- **Review.** AI review agents checked the Python code, security, chart,
  `setup.sh` and CI. I applied the fixes I agreed with, in separate commits.
- **Writing.** README, `ANSWERS.md` and `FINDINGS.md` were drafted with AI from
  the real test results and session log, then reviewed by me.
