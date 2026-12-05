# TODO

## 9. adguard: second instance behind the DNS VIP (no LAN DNS downtime on restarts)

Today `adguard-0` is the only backend of `adguard-dns` (`192.168.178.230`). Every restart (image
bump, node drain, config change) takes LAN DNS down until the pod is up again. A second
StatefulSet `adguard-secondary` joins the same service (it selects `app.kubernetes.io/name:
adguard`), so the VIP and the DHCP DNS setting on the Fritzbox stay unchanged.

Design:

- Config is stateless (ConfigMap + users secret copied into an `emptyDir` on every start). Both
  instances get the same config, rewrites, filters and users. Only `work/` (query log, stats,
  filter cache) is per instance, on its own PVC.
- The web UI keeps a login session per instance. `adguard-dashboard` therefore selects
  `statefulset.kubernetes.io/pod-name: adguard-0` only. The UI shows only the primary's query
  log and stats. You can reach the secondary with `kubectl port-forward`.
- `readinessProbe` (tcp 53) and a `preStop` sleep make sure a pod gets traffic only once DNS is up.
  On shutdown, Cilium has time to drop the backend before AdGuard stops.
- Required pod anti-affinity on `kubernetes.io/hostname`: one node going down never takes out
  both instances. A PDB `minAvailable: 1` covers drains.
- Argo sync waves: `adguard-secondary` stays in wave 0 and `adguard` gets wave 1. Argo waits until
  wave 0 is healthy before it touches wave 1. A Renovate bump of the shared image then rolls the two
  instances one after the other, never at the same time.
- The primary's selector (`app.kubernetes.io/name: adguard`) is immutable and stays as it is.
  It overlaps the secondary's pods, but the StatefulSet controller ignores pods that another
  controller owns. The secondary uses the narrower selector `name + instance`.
- Both StatefulSets are written out concretely (metadata, selector, labels). They share plain `let`
  bindings: `copyConfigContainer`, `adguardContainer` (one image line with the Renovate comment),
  `podAntiAffinity` and `volumes = claimName: [ ... ]`.
- Not covered: if the node that answers ARP for the VIP dies, the L2 lease moves to another node
  after the Cilium lease timeout (a few seconds). Restarting a pod does not move the VIP.

Order matters. The primary's pod template only changes once the secondary is Ready (commit 2), so
restarting `adguard-0` is covered.

- [ ] 💻 Zero-downtime probe: keep this running in a second terminal during every sync below.
  Any `FAIL` line means DNS was down:

```bash
while true; do dig +short +time=1 +tries=1 @192.168.178.230 example.com >/dev/null || echo "FAIL $(date +%T)"; sleep 0.2; done
```

- [x] 💻 Commit 1: add the secondary. Leave the primary's pod template untouched. In
  `cluster/homelab/adguard/default.nix`:

  1. In `yamls`, add a second PVC below `adguard-work-v2-encrypted-pvc`:

```nix
      ''
        apiVersion: v1
        kind: PersistentVolumeClaim
        metadata:
          name: adguard-secondary-work-encrypted-pvc
        spec:
          storageClassName: "longhorn-encrypted"
          accessModes:
            - ReadWriteOnce
          resources:
            requests:
              storage: 1Gi
      ''
```

  2. In `statefulSets.adguard.metadata`, add **only** the sync wave (metadata only, no pod restart):

```nix
          annotations."argocd.argoproj.io/sync-wave" = "1";
```

  3. Move the init container, the `adguard` container and the volumes into `let` bindings
     (`copyConfigContainer`, `adguardContainer`, `volumes = claimName: [ ... ]`) and add
     `podAntiAffinity`. The primary uses them unchanged:

```nix
                initContainers = [ copyConfigContainer ];
                containers = [ adguardContainer ];
                volumes = volumes "adguard-work-v2-encrypted-pvc";
```

     Add `statefulSets.adguard-secondary` (no sync wave, selector and labels with
     `"app.kubernetes.io/instance" = "adguard-secondary";`) with:

```nix
                affinity = { inherit podAntiAffinity; };
                initContainers = [ copyConfigContainer ];
                containers = [
                  (
                    adguardContainer
                    // {
                      readinessProbe = {
                        tcpSocket.port = 53;
                        periodSeconds = 5;
                      };
                      lifecycle.preStop.exec.command = [
                        "sleep"
                        "5"
                      ];
                    }
                  )
                ];
                volumes = volumes "adguard-secondary-work-encrypted-pvc";
```

  4. `services.adguard-dashboard.spec.selector`: replace it with:

```nix
            selector."statefulset.kubernetes.io/pod-name" = "adguard-0";
```

  5. Below `services`, add:

```nix
      podDisruptionBudgets.adguard = {
        metadata = {
          inherit namespace;
        };
        spec = {
          minAvailable = 1;
          selector.matchLabels."app.kubernetes.io/name" = "adguard";
        };
      };
```

  6. Run `nixidy build .#homelab` and check the diff of `StatefulSet/adguard`: only the sync-wave
     annotation may be new. Anything in its `spec.template` would restart `adguard-0` before the
     secondary is up.

- [ ] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: add second adguard instance behind dns vip" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync and check: `adguard-0` was **not** restarted (age unchanged), `adguard-secondary-0`
  is 1/1 Ready on a different node, and the DNS service has two ready endpoints:

```bash
kubectl -n argocd annotate application adguard argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application adguard -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n adguard get pods -o wide
kubectl -n adguard get endpointslices -l kubernetes.io/service-name=adguard-dns -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]} ready={.conditions.ready} {.targetRef.name}{"\n"}{end}'
kubectl -n adguard logs adguard-secondary-0 | grep -iE "error|filter|listen" | tail -20
```

- [ ] 🖥 Check that the secondary really answers LAN queries. Log in at http://localhost:3000.
  After a minute, its query log should show LAN clients (the VIP spreads queries across both
  instances):

```bash
kubectl -n adguard port-forward pod/adguard-secondary-0 3000:3000
```

- [ ] 💻 Commit 2: harden the primary. Move `readinessProbe` + `lifecycle` from the secondary's
  `adguardContainer // { ... }` override into the `adguardContainer` binding (the secondary then
  uses plain `[ adguardContainer ]`, its rendered spec stays the same). Add
  `affinity = { inherit podAntiAffinity; };` to the primary's pod `spec`. Do **not** touch its
  `selector` (immutable) or its labels. Check with a build that `StatefulSet/adguard-secondary` is
  unchanged: only `adguard-0` restarts, and the secondary covers it. Keep the probe loop running.

```bash
git commit -am "cluster: harden primary adguard with probes and anti-affinity" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync as above. The probe loop shows no `FAIL`. Both pods are Ready on different nodes.
  The dashboard at https://adguard.anderwerse.de still works and logs in.

- [ ] 🖥 Drain test (optional, proves the PDB + anti-affinity). Drain the node of `adguard-0` and
  watch the probe loop, then uncordon:

```bash
NODE=$(kubectl -n adguard get pod adguard-0 -o jsonpath='{.spec.nodeName}')
kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --pod-selector=app.kubernetes.io/name=adguard
kubectl -n adguard get pods -o wide -w   # wait until adguard-0 is Ready elsewhere, Ctrl-C
kubectl uncordon "$NODE"
```

- [ ] 💻 Remove `adguard` from the HA TODO comment in `cluster/homelab/default.nix:4`.

---

## 10. adguard: v0.107.80 → v1.0.1, one instance at a time

Impact analysis: no config migration needed (`schema_version` 28 is migrated to 35 in the
`emptyDir` on every start, like today's 28 → 34). The removed HTTP APIs and CLI flags are not
used. The upstream default change does not apply (`1.1.1.1` is set explicitly). Target v1.0.1, not
v1.0.0: v1.0.1 fixes, among others, "DNS rewrites to same domain rejected" and a query log crash.

Rollback = revert the tag. The config is rebuilt from the ConfigMap on every start, so v0.107.80
never sees a schema-35 file. Only `work/` persists. Mixed versions for a while are fine.

- [ ] 💻 Commit 1: bump only the secondary with a temporary override in
  `statefulSets.adguard-secondary`: `containers = [ (adguardContainer // { image =
  "docker.io/adguard/adguardhome:v1.0.1"; }) ];`. No Renovate comment on the override line.

```bash
git commit -am "cluster: upgrade secondary adguard to v1.0.1" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync (probe loop running, no `FAIL`). Check the version, the migration and filter loading
  in the logs. Check the UI via port-forward: query log, stats, both rewrites, both filter lists
  enabled with rule counts:

```bash
kubectl -n adguard logs adguard-secondary-0 | grep -iE "version|schema|migrat|error|filter" | head -30
kubectl -n adguard port-forward pod/adguard-secondary-0 3000:3000
```

- [ ] 🖥 Soak for ~1 day. Check the secondary's logs for errors or restarts
  (`kubectl -n adguard get pods`).

- [ ] 💻 Commit 2: bump the primary. Change the image in the `adguardContainer` binding to `v1.0.1`
  and remove the secondary's override again (`containers = [ adguardContainer ];`). The secondary's
  rendered spec stays the same, so only `adguard-0` restarts.

```bash
git commit -am "cluster: upgrade primary adguard to v1.0.1" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync (probe loop running, no `FAIL`). Check the dashboard at https://adguard.anderwerse.de:
  login, query log, stats, rewrites, filters.

- [ ] 💻 Since 1.0, minor releases may break compatibility. Make sure Renovate does not auto-merge
  `adguard/adguardhome` updates (check `renovate.json5`; currently no `automerge` is configured).

---

## 11. Final check

- [ ] 🖥 No released PVs left behind, and the scheduled space went down:

```bash
kubectl get pv | grep -v Bound
kubectl -n longhorn-system get nodes.longhorn.io -o json | jq -r '.items[] | .metadata.name as $n | .status.diskStatus | to_entries[] | [$n, (.value.storageMaximum/1073741824|floor), (.value.storageAvailable/1073741824|floor), (.value.storageScheduled/1073741824|floor)] | @tsv'
```

- [ ] 💻 Delete this file.
