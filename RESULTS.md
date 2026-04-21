# Argo CD "stuck delete" — repro results

Captured on 2026-04-21 against OSS Argo CD `v3.3.8` (image
`quay.io/argoproj/argocd:v3.3.8`) installed via the official
`manifests/install.yaml`, with the `argocd` CLI (v3.3.6) logged in as `admin`. Same four bugs
reproduced identically on `v3.0.6` with slightly different line numbers as well

All line numbers below are from a checkout on the 3.3.8 tag

## Scenario outcomes (stable across repeated runs)

| #  | Scenario                                              | Outcome | Bug IDs |
|----|-------------------------------------------------------|---------|---------|
| 01 | Missing AppProject                                    | STUCK   | A, B    |
| 02 | Offline destination cluster                           | CLEAN   | —       |
| 03 | Missing destination cluster                           | CLEAN   | —       |
| 04 | Invalid destination namespace                         | CLEAN   | —       |
| 05 | Missing project + offline cluster + invalid namespace | STUCK   | A, B    |
| 06 | Post-delete finalizers + offline cluster              | STUCK   | D       |
| 07 | Cascade delete on an app already mid-deletion         | STUCK   | C       |

Outcome codes: **CLEAN** = non-cascade delete worked, **STUCK** = needed manual finalizer patch
(bug reproduced).

## The four distinct bugs

I actually found 4 possible bugs, described below

### Bug A — Missing project rejects the Delete RPC

**Who it hits:** scenarios 1 and 5 (anything whose `spec.project` points at a project that no
longer exists).

**Signal from the server logs:**
```
grpc.code: InvalidArgument
grpc.error: rpc error: code = InvalidArgument desc = app is not allowed in project "does-not-exist",
            or the project does not exist
```

**Root cause** — `server/application/application.go`:

Every Delete request runs through `getApplicationEnforceRBACClient` → `getAppEnforceRBAC`, which
calls `getAppProject` before allowing the action:

```go
// server/application/application.go:237-241 (v3.3.8)
// Get the app's associated project, and make sure all project restrictions are enforced.
proj, err := s.getAppProject(ctx, a, logCtx)
if err != nil {
    return a, nil, err
}
```

`getAppProject` always returns the "vague" error when the project isn't in the lister:

```go
// server/application/application.go:1116-1140 (v3.3.8)
func (s *Server) getAppProject(ctx context.Context, a *v1alpha1.Application, logCtx *log.Entry) (*v1alpha1.AppProject, error) {
    proj, err := argo.GetAppProject(ctx, a, applisters.NewAppProjectLister(s.projInformer.GetIndexer()), s.ns, s.settingsMgr, s.db)
    if err == nil {
        return proj, nil
    }

    // If there's a permission issue or the app doesn't exist, return a vague error to avoid letting the user enumerate project names.
    vagueError := status.Errorf(codes.InvalidArgument, "app is not allowed in project %q, or the project does not exist", a.Spec.Project)

    if apierrors.IsNotFound(err) {
        return nil, vagueError
    }
    ...
    return nil, vagueError
}
```

The Delete path (line 1143) calls this before it ever touches the finalizer or issues a
Kubernetes delete, so the user can't remove an app whose project has been deleted — exactly the
issue we've seen reported.

**Suggested fix direction:** Delete should not require a valid project. Either bypass
`getAppProject` on the Delete path, or fall back to project-less authorization (namespace-scoped
RBAC only) when the project can't be resolved. The UI already has to show this app to let the
user click "Delete"; the API should not refuse the click.

### Bug B — Controller ALSO bails on missing project

**Who it hits:** same scenarios as Bug A. Relevant if anyone works around Bug A by editing the
Application directly in Kubernetes (e.g. `kubectl patch` to strip the `resources-finalizer`) —
the controller's cleanup still won't run.

**Root cause** — `controller/appcontroller.go:1195-1222` (v3.3.8):

```go
func (ctrl *ApplicationController) finalizeApplicationDeletion(app *appv1.Application, projectClusters func(project string) ([]*appv1.Cluster, error)) error {
    logCtx := log.WithFields(applog.GetAppLogFields(app))
    // Get refreshed application info, since informer app copy might be stale
    app, err := ctrl.applicationClientset.ArgoprojV1alpha1().Applications(app.Namespace).Get(...)
    if err != nil { ... }
    proj, err := ctrl.getAppProj(app)
    if err != nil {
        return err                          // <-- BAILS for missing project
    }

    // Get destination cluster
    destCluster, err := argo.GetDestinationCluster(context.Background(), app.Spec.Destination, ctrl.db)
    if err != nil {
        logCtx.WithError(err).Warn("Unable to get destination cluster")
        app.UnSetCascadedDeletion()             // <-- GRACEFUL for missing cluster
        app.UnSetPostDeleteFinalizerAll()       // (v3.3.x) clears post-delete too
        app.UnSetPreDeleteFinalizerAll()        // (v3.3.x) and pre-delete
        if err := ctrl.updateFinalizers(app); err != nil {
            return err
        }
        logCtx.Infof("Resource entries removed from undefined cluster")
        return nil
    }
    ...
}
```

Missing-cluster has a graceful "unset finalizers and return" path at lines 1212-1222 (and in
v3.3.x it now clears post-delete and pre-delete finalizers too via `UnSetPostDeleteFinalizerAll`
/ `UnSetPreDeleteFinalizerAll`). Missing-project has no equivalent — it just returns the error
and leaves the finalizer untouched.

`updateFinalizers` makes it worse (line 1383):

```go
// controller/appcontroller.go:1383-1398 (v3.3.8)
func (ctrl *ApplicationController) updateFinalizers(app *appv1.Application) error {
    _, err := ctrl.getAppProj(app)
    if err != nil {
        return fmt.Errorf("error getting project: %w", err)   // <-- again
    }
    ...
}
```

Even if the main function reached the cleanup, the finalizer patch itself would also fail on the
missing project.

**Suggested fix direction:** mirror the missing-cluster handling — unset finalizers and return on
a missing project. An Application whose project has been deleted is already in a broken state;
the controller's job on deletion is to let go, not to re-enforce project membership.

### Bug C — Cascade delete on an already-deleting app re-adds the finalizer

**Who it hits:** scenario 7. Practical path: a user does `argocd app delete --cascade=false` on
an app with post-delete finalizers; the app is stuck because the cluster is unreachable (Bug D);
the user tries `argocd app delete --cascade=true` as an escalation; it blows up with:

```
rpc error: code = InvalidArgument desc = error patching application with finalizers:
Application.argoproj.io "repro-07-cascade-after-noncascade" is invalid:
metadata.finalizers: Forbidden: no new finalizers can be added if the object is being deleted,
found new finalizers []string{"resources-finalizer.argocd.argoproj.io"}
```

**Root cause** — `server/application/application.go:1162-1194` (v3.3.8):

```go
patchFinalizer := false
if q.Cascade == nil || *q.Cascade {
    // validate the propgation policy
    policyFinalizer := getPropagationPolicyFinalizer(q.GetPropagationPolicy())
    if policyFinalizer == "" {
        return nil, status.Errorf(codes.InvalidArgument, "invalid propagation policy: %s", *q.PropagationPolicy)
    }
    if !a.IsFinalizerPresent(policyFinalizer) {
        a.SetCascadedDeletion(policyFinalizer)    // <-- re-adds resources-finalizer
        patchFinalizer = true
    }
} else if a.CascadedDeletion() {
    a.UnSetCascadedDeletion()
    patchFinalizer = true
}

if patchFinalizer {
    ...
    _, err = s.appclientset.ArgoprojV1alpha1().Applications(a.Namespace).Patch(ctx, a.Name, types.MergePatchType, patch, metav1.PatchOptions{})
    if err != nil {
        return nil, fmt.Errorf("error patching application with finalizers: %w", err)
    }
}
```

The cascade path unconditionally sets the propagation-policy finalizer if it's missing, without
first checking `a.DeletionTimestamp`. Kubernetes rejects the resulting patch because adding
finalizers to an object that's already being deleted is forbidden.

**Suggested fix direction:** guard the `SetCascadedDeletion` / patch block with `if
a.DeletionTimestamp == nil`. An app that's already being deleted shouldn't need its cascade
finalizer re-added — the only question left is whether the existing finalizers should be stripped
so deletion can complete.

### Bug D — Post-delete finalizers never clear on an unreachable cluster

**Who it hits:** scenario 6. Reported in the wild against apps whose destination cluster has
been taken offline or is otherwise unreachable.

**Signal from the app conditions after non-cascade delete succeeds:**
```
DeletionError = failed to get cluster info for "https://192.0.2.1:6443":
                error synchronizing cache state :
                Get "https://192.0.2.1:6443/version?timeout=32s": dial tcp 192.0.2.1:6443: i/o timeout
finalizers: ["post-delete-finalizer.argocd.argoproj.io",
             "post-delete-finalizer.argocd.argoproj.io/cleanup"]
```

**Root cause** — `controller/appcontroller.go:1318-1367` (v3.3.8):

```go
if app.HasPostDeleteFinalizer() {
    objsMap, err := ctrl.getPermittedAppLiveObjects(destCluster, app, proj, projectClusters)
    if err != nil {
        return err                    // <-- offline cluster → return err, finalizer never cleared
    }

    done, err := ctrl.executePostDeleteHooks(app, proj, objsMap, config, logCtx)
    if err != nil {
        return err
    }
    if !done {
        return nil
    }
    app.UnSetPostDeleteFinalizer()
    return ctrl.updateFinalizers(app)
}

// ... pre-delete cleanup block at 1335-1350 ...

if app.HasPostDeleteFinalizer("cleanup") {
    objsMap, err := ctrl.getPermittedAppLiveObjects(destCluster, app, proj, projectClusters)
    if err != nil {
        return err                    // <-- same error path for the /cleanup finalizer
    }
    ...
}
```

Both post-delete finalizer branches require live-objects from the destination cluster before
they can even enumerate what hooks should run. When the cluster is unreachable,
`getPermittedAppLiveObjects` fails on the cluster-cache sync and `finalizeApplicationDeletion`
returns without clearing anything. Every reconcile repeats the failure.

**Suggested fix direction:** post-delete hook cleanup should be able to short-circuit when the
destination cluster is unreachable. Options: (a) skip hook execution and unset the finalizer
after some deadline; (b) treat an unreachable cluster the same as a missing cluster (the
existing graceful path at line 1212-1222) for the purpose of clearing post-delete finalizers;
(c) make the behavior configurable per-app so operators can opt into "best-effort" cleanup.

