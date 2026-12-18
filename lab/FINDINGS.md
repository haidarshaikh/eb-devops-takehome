# Findings: Part 4 debug lab

The brief says six defects. I found and fixed seven separate problems in the
chart. The authors may count two of them as one; I list all seven.

After the fixes, `./scenario.sh verify` passes 9 of 11 checks. The two
remaining failures share one cause: a 1 KiB response-read limit inside the
supplied image (`eb-debug-app:1.0.1`). No chart change can fix that under the
lab rules. The evidence is in "Remaining failure" at the end.

All output below is copied from `lab/part4-session.log`. Each fix is its own
commit after `0b0e094 Import debug lab handout unchanged`. The defects are
numbered in the order I wrote them up, not the order I fixed them.

---

## Defect 1: migrate Job has `restartPolicy: Always`

**Symptom** (from the first `./scenario.sh up`):

```
Release "debug-lab" does not exist. Installing it now.
Error: server-side apply failed for object debug-lab/migrate batch/v1, Kind=Job: Job.batch "migrate" is invalid: spec.template.spec.restartPolicy: Required value: valid values: "OnFailure", "Never"
```

The same error came back on every later `up` until I fixed it, this time as an upgrade failure:

```
Error: UPGRADE FAILED: failed to create resource: server-side apply failed for object debug-lab/migrate batch/v1, Kind=Job: Job.batch "migrate" is invalid: spec.template.spec.restartPolicy: Required value: valid values: "OnFailure", "Never"
```

**Cause:** `templates/migrate-job.yaml` set `restartPolicy: Always`. A Job's
pod template only accepts `Never` or `OnFailure`, so the API server rejects the
Job and Helm marks the release `failed`. The Deployments were still created,
which is why the lab was "partially installed".

**Fix:** `restartPolicy: Never` (commit `ff71181`). I picked `Never` over
`OnFailure` because each failed attempt then stays as its own pod with its own
logs. When a migration fails, that's what you want to read. `backoffLimit`
still handles the retries. With `OnFailure` the kubelet restarts the container
in place and the earlier output is harder to get at.

**How I found it:** The error from `./scenario.sh up` names the field and the
allowed values. `helm -n debug-lab status debug-lab` showed `STATUS: failed`
with the same message. I fixed this one last, on purpose. Helm applies the
Deployments before it fails on the Job, so the workload errors were already
visible and the Job wasn't blocking them.

---

## Defect 2: `runAsNonRoot` with a non-numeric image user

**Symptom:** every workload pod was stuck in `CreateContainerConfigError`:

```
pod/backend-7948fd6b4b-26m67    0/1     CreateContainerConfigError   0          118s
pod/gateway-5cbdcd4bf8-wlzsl    0/1     CreateContainerConfigError   0          118s
pod/metrics-547dccf75-7bwcx     0/1     CreateContainerConfigError   0          118s
pod/reporter-6f8bff6b8d-hj4zv   0/1     CreateContainerConfigError   0          118s
pod/worker-5fcd6b9b6b-x2rjg     0/1     CreateContainerConfigError   0          118s
```

Events:

```
13s         Warning   Failed              pod/gateway-5cbdcd4bf8-wlzsl     Error: container has runAsNonRoot and image has non-numeric user (nonroot), cannot verify user is non-root ...
```

**Cause:** Every container sets `runAsNonRoot: true`, but the image's `USER`
is the name `nonroot`, not a UID. The kubelet can't resolve a name to a UID
without reading the image's `/etc/passwd`. It can't prove the user isn't root,
so it refuses to start the container.

**Fix:** I added `common.runAsUser: 65532` to `values.yaml`, and
`runAsUser`/`runAsGroup` from that value to every container's
`securityContext`, including the migrate Job (commit `8e75be4`). This keeps
`runAsNonRoot` in place, and the kubelet can now check it. Rejected:
removing `runAsNonRoot` (weaker security posture), and rebuilding the image
with a numeric `USER` (not in my control in this lab).

**How I found it:** `kubectl -n debug-lab get events --sort-by=.lastTimestamp`
gave the error text. To pick the right UID I checked what the image actually
uses:

```
User=nonroot Entrypoint=[/eb-debug-app] Cmd=[] Ports=map[8081/tcp:{}] Env=[PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt]
```

```
$ docker cp "$cid":/etc/passwd - | tar -xO | grep nonroot
nonroot:x:65532:65532:nonroot:/home/nonroot:/sbin/nologin
```

65532 is the image's own `nonroot` user, so file ownership inside the image
stays consistent. A random UID would also start, but files owned by `nonroot`
could then be unreadable or unwritable to it. Side note: `ExposedPorts` says
`8081`. That pointed me to Defect 4.

---

## Defect 3: metrics CPU request/limit above the namespace LimitRange

**Symptom:** after the security fix, metrics produced no pod at all. Its ReplicaSet couldn't create one:

```
10s         Warning   FailedCreate        replicaset/metrics-749f5448c9    Error creating: pods "metrics-749f5448c9-pzx7d" is forbidden: maximum cpu usage per Container is 1, but limit is 4
```

**Cause:** `values.yaml` gave metrics `requests.cpu: "2"` and
`limits.cpu: "4"`. The `debug-lab-guardrails` LimitRange caps a container at
1 CPU, so pod admission rejects every pod the ReplicaSet tries to create.

This one was masked at first. On the first `./scenario.sh up`, the
`kubectl apply -f cluster-state/` step created the namespace and the
LimitRange in one call, and the LimitRange lost the race:

```
namespace/debug-lab created
Error from server (NotFound): error when creating "cluster-state/limits.yaml": namespaces "debug-lab" not found
```

With no LimitRange in place, the first metrics pod was admitted (it shows up
above as `metrics-547dccf75-7bwcx` in `CreateContainerConfigError`). I re-ran
`kubectl apply -f cluster-state/`:

```
limitrange/debug-lab-guardrails created
namespace/debug-lab unchanged
```

The next rollout created new pods, admission enforced the limit, and the
error surfaced.

**Fix:** metrics now requests `50m` with a `200m` limit, the same as backend,
which runs the same `api` mode (commit `8a173ea`). I didn't raise the
LimitRange. It's cluster-provided policy; the chart fits the policy, not the
other way round. And nothing suggested metrics needs 2 to 4 cores.

**How I found it:** The Warning events after the second `up`. The namespace
error from the first run explained why it hadn't shown up straight away. I confirmed the LimitRange existed with
`kubectl -n debug-lab get limitrange`.

---

## Defect 4: app listens on 8081, probes and Services use 8080

**Symptom:** once the containers started, backend, gateway and reporter all failed readiness:

```
5s          Warning   Unhealthy           pod/backend-6865788b54-mj9zn     Readiness probe failed: Get "http://10.244.0.26:8080/healthz": dial tcp 10.244.0.26:8080: connect: connection refused
```

```
$ kubectl -n debug-lab logs deploy/backend --tail=20
Found 2 pods, using pod/backend-6865788b54-mj9zn
2026/12/18 20:18:12 eb-debug-app 2.0.0 starting: mode=api pod=backend-6865788b54-mj9zn listening on :8081 (image default is 8081; set PORT to override)
```

**Cause:** The binary listens on 8081 unless `PORT` is set. The chart
publishes `containerPort`, probes and Services on `common.port` (8080) and
never sets `PORT`, so nothing is listening where Kubernetes connects.

**Fix:** I added a `PORT` env var set to `{{ .Values.common.port }}` to every
Deployment (commit `a6789a7`). `common.port` is now the one setting for the
listen port, the probes and the Services. Rejected: `common.port: 8081`. The
chart would then quietly depend on the image's default, and a new image
version could change it.

**How I found it:** The probe events said "connection refused" on 8080.
That means nothing is listening, not that the app returned an error. The
startup log line gave the real port and the override variable. It matched
`ExposedPorts=map[8081/tcp:{}]` from the earlier `docker image inspect`.

---

## Defect 5: worker can't create its cache dir on a read-only root filesystem

**Symptom:**

```
worker-644f6d84cd-hdbt2     0/1     CrashLoopBackOff             1 (4s ago)   5s
```

```
$ kubectl -n debug-lab logs deploy/worker --previous --tail=30
Found 2 pods, using pod/worker-644f6d84cd-hdbt2
2026/12/18 20:20:52 FATAL: worker could not initialise its cache: mkdir /var/cache/app: read-only file system — the process needs a writable directory at /var/cache/app (mount a volume there, or set CACHE_DIR)
```

**Cause:** The worker sets `readOnlyRootFilesystem: true` but needs a writable
`/var/cache/app`. Nothing was mounted there.

**Fix:** I added an `emptyDir` volume mounted at `/var/cache/app` (commit
`31436d1`) and kept `readOnlyRootFilesystem: true`. Turning that off would
have fixed the crash by making the whole root filesystem writable. Pointing
`CACHE_DIR` at `/tmp` still needs a writable mount, so it's the same fix with
less obvious intent. `emptyDir` is wiped with the pod, so this assumes the
cache is disposable. The name says it is.

**How I found it:** The worker was the only pod in `CrashLoopBackOff`, so I
read the previous container's logs with `--previous`. The message names the
path and the fix. `describe pod` confirmed `Exit Code: 1`.

---

## Defect 6: gateway points at the backend in the wrong namespace

**Symptom:** after the PORT fix, gateway still failed readiness, now with an HTTP 503:

```
4s          Warning   Unhealthy      pod/gateway-55d6bff944-dlsd7    Readiness probe failed: HTTP probe failed with statuscode: 503
```

```
[pod/gateway-55d6bff944-dlsd7/gateway] 2026/12/18 20:25:01 readiness failed: backend not reachable: GET http://backend.default.svc:8080/healthz: Get "http://backend.default.svc:8080/healthz": dial tcp: lookup backend.default.svc on 10.96.0.10:53: no such host
[pod/gateway-55d6bff944-dlsd7/gateway] 2026/12/18 20:25:01 GET /healthz -> 503 (from 10.244.0.1:34406)
```

**Cause:** `gateway.env.BACKEND_URL` was `http://backend.default.svc:8080`,
but the release runs in `debug-lab`. There is no `backend` Service in
`default`, so the DNS lookup fails and gateway reports itself not ready.

**Fix:** I set `BACKEND_URL: "http://backend:8080"` (commit `0e779ed`). The
short name resolves through the pod's search domains to the Service in the
pod's own namespace, so it keeps working whatever namespace the chart is
installed into. Rejected: hard-coding `backend.debug-lab.svc`. It breaks the
moment the chart goes into another namespace.

**How I found it:** Dead end first. `kubectl -n debug-lab logs
deploy/gateway --tail=10` returned only the startup line from the *old* pod:

```
Found 2 pods, using pod/gateway-676cfd854-rqswg
2026/12/18 20:18:12 eb-debug-app 2.0.0 starting: mode=gateway pod=gateway-676cfd854-rqswg listening on :8081 (image default is 8081; set PORT to override)
```

The new pod never became Ready, so the rollout was stuck and the old
ReplicaSet's pod was still running. `deploy/gateway` picks one pod, and it
picked the stale one. I switched to `kubectl -n debug-lab logs -l app=gateway
--prefix --tail=8`, which shows every matching pod, prefixed with its name.
That surfaced the new pod's DNS error. Lesson: during a stuck rollout, don't
trust `logs deploy/...`.

---

## Defect 7: reporter RoleBinding binds the wrong ServiceAccount

**Symptom:**

```
  FAIL  ServiceAccount debug-lab/reporter cannot list pods
```

```
[pod/reporter-66cfdd58b6-fcj9c/reporter] 2026/12/18 20:25:05 pod list failed: kubernetes API returned HTTP 403: {"kind":"Status","apiVersion":"v1","metadata":{},"status":"Failure","message":"pods is forbidden: User \"system:serviceaccount:debug-lab:reporter\" cannot list resource \"pods\" ...
```

```
$ kubectl -n debug-lab get rolebinding reporter-read -o jsonpath='{.subjects}{"\n"}'
[{"kind":"ServiceAccount","name":"default","namespace":"debug-lab"}]
$ kubectl auth can-i list pods -n debug-lab --as=system:serviceaccount:debug-lab:reporter
no
```

**Cause:** The `reporter-read` Role was fine. The RoleBinding's subject was
the namespace's `default` ServiceAccount, but the reporter pod runs as
`reporter`, so it had no permissions.

**Fix:** The RoleBinding subject and the ServiceAccount name now both come
from `.Values.reporter.serviceAccountName` (commit `fef8699`), the same value
the Deployment uses. All three share one setting and can't drift apart
again. Rejected: running reporter as `default`. That grants pod-list rights to
every pod in the namespace that uses the default SA. After the upgrade:

```
$ kubectl auth can-i list pods -n debug-lab --as=system:serviceaccount:debug-lab:reporter
yes
```

**How I found it:** The reporter logs (read with `-l app=reporter --prefix`,
for the same reason as above) named the exact identity that was refused. I
read the RoleBinding's subjects, then confirmed with `kubectl auth can-i`,
which asks the same question `verify` asks.

---

## Final state (clean `reset` → `up` → `verify`)

```
  PASS  migrate Job completed
  PASS  deployment backend: 1/1 ready
  PASS  deployment gateway: 1/1 ready
  PASS  deployment worker: 1/1 ready
  FAIL  deployment reporter: 0/1 ready
  PASS  deployment metrics: 1/1 ready
  PASS  no pods in CrashLoopBackOff
  PASS  ServiceAccount debug-lab/reporter can list pods
  PASS  backend answers on http://backend:8080/healthz
  PASS  gateway /status reports backend=ok
  FAIL  reporter /report does not return a pod count

2 check(s) failing, 9 passing. Keep digging — every failure is a symptom.
```

An earlier run also failed `backend answers on http://backend:8080/healthz`
while backend was already `1/1` and the gateway could reach it. It passed on
the clean run, so I read it as a timing blip during the rollout, not a defect.

Environment quirk: `./scenario.sh up` creates the namespace and the LimitRange
in one `kubectl apply`, and on a fresh cluster the LimitRange loses that race
(`namespaces "debug-lab" not found`). I re-apply `cluster-state/` after `up`.
That's the environment, not the chart, so I left it alone.

---

## Remaining failure: reporter cannot parse the pod list (image bug, not chart-fixable)

**Symptom:** With RBAC fixed (`can-i` = yes), the reporter still never
becomes Ready and `/report` returns nothing:

```
$ kubectl -n debug-lab logs -l app=reporter --prefix --tail=3
...pod list failed: parse pod list: unexpected end of JSON input
```

**Cause:** The reporter reads only the first 1024 bytes of the API response.
The pod list for this namespace is 51 KB (one pod alone is ~4.6 KB), so the
JSON is always truncated:

```
$ kubectl get --raw '/api/v1/namespaces/debug-lab/pods?limit=100' --as=system:serviceaccount:debug-lab:reporter | wc -c
51452
```

Proof that the limit is the cause: the same image and ServiceAccount, pointed
at an empty namespace (response ~100 bytes), work:

```
$ kubectl get --raw '/api/v1/namespaces/debug-lab/pods/rep-probe:8080/proxy/report'
{"namespace":"rep-empty","pod":"rep-probe","pods":0}
```

**Fix:** None that the rules allow. The API URL and the 1 KiB cap are
compiled into the binary. No env var, volume, RBAC verb, resource or
securityContext changes them, and the image tag must not change.

I didn't take the options that make the check pass without fixing anything:
removing the readiness probe, scaling the reporter to 0, or pointing
`NAMESPACE` at an empty namespace (which only ever returns `pods:0`). The real
fix belongs in the app: read the whole body (or use a streaming decoder), or
paginate with a small `limit` and follow `continue`.

**How I found it:**

1. After the RBAC fix the 403 turned into the parse error. Auth worked; the
   body was the problem.
2. `kubectl get --raw` as the reporter's identity returned 51 KB of valid
   JSON, so the API side was fine.
3. Dead ends, outside the recording: raising the reporter's limits to 1 CPU /
   256Mi, and mounting writable `/tmp` and `/var/cache/app`. No change from
   either. (The resource experiment used `kubectl set resources`, which
   later made one `./scenario.sh up` fail with a server-side-apply field
   conflict; that is in the log, and the final `reset` cleared it.)
4. Image analysis, outside the recording: the binary sends
   `GET /api/v1/namespaces/<ns>/pods?limit=100` and reads the body through
   `io.LimitedReader{N: 1024}` before `json.Unmarshal`. Against a mock API
   server, bodies of 1024 bytes or less parsed and 1025 bytes or more failed
   with exactly this error.
5. In the recording: the empty-namespace test above confirmed it on the real
   cluster.

Gotcha: the reporter caches its last result, errors included, until the next
poll. Re-test after a restart, not before.
