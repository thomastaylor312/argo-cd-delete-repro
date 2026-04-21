# Argo CD "stuck delete" reproduction harness

The harness installs OSS Argo CD into the cluster, then for each common delete scenario creates a
deliberately-misconfigured `Application` and exercises both `--cascade=false` and `--cascade=true`
deletion paths. Any app that is still present after the delete attempts reproduces the bug.

## Scenarios

| #  | Scenario                                                                  | Expected                                                              |
|----|---------------------------------------------------------------------------|-----------------------------------------------------------------------|
| 01 | Application references missing AppProject                                 | Delete succeeds                                                       |
| 02 | Destination cluster registered but offline                                | Delete succeeds                                                       |
| 03 | Destination cluster not registered in Argo CD                             | Delete succeeds                                                       |
| 04 | Destination namespace invalid / missing                                   | Delete succeeds                                                       |
| 05 | Combination: missing project + offline cluster + bad namespace            | Delete succeeds                                                       |
| 06 | `post-delete-finalizer.argocd.argoproj.io/cleanup` + unreachable cluster  | Non-cascade delete expected to be stuck — repros the real bug (Bug D) |
| 07 | Cascade delete on an app that's already mid-deletion                      | Repros Bug C: server re-adds resources-finalizer to a deleting object |

For scenarios 01-05, if non-cascading delete does not clear the app the driver falls back to
cascading delete, and if *that* also fails, it patches off the finalizers — which is the manual
workaround you would use today. Scenario 06 skips the cascade fallback on purpose (it would trip
Bug C and muddy the signal); scenario 07 exercises that cascade retry explicitly.

See [`RESULTS.md`](./RESULTS.md) for the full write-up of bugs found with root causes and code
snippets.

## Prerequisites

- A provisioned Kubernetes cluster and your current `kubectl` context pointing at it. The scenario
  scripts assume you're talking to the right cluster — verify with `kubectl config current-context`
  before running anything.
- `kubectl`
- `argocd` CLI. The scripts drive deletes through the Argo CD API server (the same path the UI
  uses); without the CLI, the server's validation / finalizer-stripping code never runs. Install:
  <https://argo-cd.readthedocs.io/en/stable/cli_installation/>
- `jq`
- Internet access (Argo CD install manifests + the example-apps repo)

## Port-forward and login (automatic)

The scripts manage the `argocd-server` port-forward and login for you. When `require_argocd` runs
at the start of each scenario (and at the start of `run-all.sh`), it:

1. Checks if something is already listening on `localhost:${ARGOCD_LOCAL_PORT:-8080}` (your own
   port-forward, for instance) — if so, it reuses that.
2. Otherwise starts `kubectl port-forward svc/argocd-server ${ARGOCD_LOCAL_PORT}:443` in the
   background.
3. Verifies the session with a real RPC (`argocd cluster list`); if the token is missing or
   invalid (e.g. after argocd-server was restarted and rotated its JWT signing key), pulls the
   admin password from the `argocd-initial-admin-secret` and calls `argocd login`.
4. On exit, each process kills *only its own* port-forward — so child scenarios spawned by
   `run-all.sh` can't accidentally tear down the parent's forward (which was the bug in the
   original implementation).

If you prefer to run the port-forward yourself (e.g. you want it alive between invocations), just
start one in another terminal before running the scripts and the harness will skip starting a
second one:

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:443
```

Override the local port with `ARGOCD_LOCAL_PORT=9090 scripts/run-all.sh` if 8080 is busy with
something else.

## Layout

```
argo-issue-reproduction/
├── README.md
├── manifests/
│   ├── apps/
│   │   ├── 01-missing-project.yaml
│   │   ├── 02-offline-cluster.yaml
│   │   ├── 03-missing-cluster.yaml
│   │   ├── 04-invalid-namespace.yaml
│   │   ├── 05-combination.yaml
│   │   ├── 06-stuck-finalizers.yaml
│   │   ├── 07-cascade-after-noncascade.yaml
│   │   └── default-project.yaml
│   └── clusters/
│       ├── offline-cluster-secret.yaml
│       └── offline-cluster-07-secret.yaml
└── scripts/
    ├── lib.sh
    ├── setup.sh
    ├── cleanup.sh
    ├── run-all.sh
    ├── scenario-01-missing-project.sh
    ├── scenario-02-offline-cluster.sh
    ├── scenario-03-missing-cluster.sh
    ├── scenario-04-invalid-namespace.sh
    ├── scenario-05-combination.sh
    ├── scenario-06-stuck-finalizers.sh
    └── scenario-07-cascade-after-noncascade.sh
```

## Run it

```bash
# One-time: install Argo CD into the current kubectl context's cluster.
scripts/setup.sh

# Run every scenario and print a PASS/FAIL summary.
scripts/run-all.sh

# Or run an individual scenario:
scripts/scenario-01-missing-project.sh
scripts/scenario-06-stuck-finalizers.sh
```

### Environment overrides

All scripts honor these env vars:

- `CLUSTER_NAME`        — kind cluster name (default `argo-repro`)
- `ARGOCD_NS`           — namespace to install Argo CD into (default `argocd`)
- `ARGOCD_VERSION`      — Argo CD release to install (default `v3.3.8`)
- `ARGOCD_LOCAL_PORT`   — local port for the port-forward (default `8080`)
- `DELETE_WAIT_SECONDS` — how long to wait for an app to disappear before declaring it stuck
  (default 45)

Pin a specific Argo CD release, for example:

```bash
ARGOCD_VERSION=v3.0.6 scripts/setup.sh
```

## Interpreting the output

Each scenario script prints the Application state (deletionTimestamp, finalizers, project,
destination, conditions) both before and after each delete attempt, so you can tell *why* a given
delete got stuck. The important signals:

- A `deletionTimestamp` + non-empty `finalizers` after a delete attempt means Kubernetes has
  started the delete but Argo CD isn't clearing its finalizer.
- An Application that never picks up a `deletionTimestamp` after a CLI delete means the Argo CD
  **API server** refused the request.
