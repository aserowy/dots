# PVC shrink TODO

Kubernetes, Longhorn and CNPG cannot shrink a volume in place. Every PVC below is therefore
recreated smaller, either by deleting it (cache data), by letting the operator rebuild it, or by
copying the data into a new PVC with a new name.

Conventions used below:

- 💻 = workstation, repo root (`~/src/dots`)
- 🖥 = node with `kubectl` (e.g. `homelab-01-nuc`)
- All storage classes use `reclaimPolicy: Retain`. A deleted PVC leaves its PV and Longhorn volume
  behind. Every task therefore ends with a cleanup step that frees the disk space. Run cleanup
  only after you verified the app.

Suggested order (lowest risk first): 1 → 2 → 3 → 4 → 5 → 6 → 7 → 8.

---

## 8. homeassistant-pg17 → homeassistant-pg18: 8Gi → 4Gi and Postgres 17 → 18 (new CNPG cluster via import)

CNPG's webhook rejects lowering `storage.size` (`can't shrink existing storage`), so this needs a
second cluster anyway. That makes it the cheapest moment for the major upgrade: the new cluster
runs Postgres 18 (already in the `trixie` image catalog as `18.1`) and gets bootstrapped with a
logical import (`pg_dump`/`pg_restore`) from the old 17 one. CNPG runs `pg_dump` from the new 18
image against the 17 server, which Postgres supports, and runs `ANALYZE` after the restore.

Home Assistant keeps running on the old DB until the switch. Recorder history written between the
import and the HA restart in commit 2 (a few minutes) is lost.

The old 17 cluster stays in place until HA runs fine on 18 (commit 3). Up to then, rolling back
only means reverting the host in the secret and restarting HA.

The existing network policies match on `app.kubernetes.io/name: postgresql` and not on the cluster
name. The import traffic between the two clusters and HA's access to the new cluster are allowed
without changes.

- [x] 💻 Commit 1: add the new cluster. Edit `cluster/homelab/homeassistant/homeassistant.nix` and
  insert this **directly above** `configMaps.homeassistant-cm = {` (tested with
  `nixidy build .#homelab`, renders correctly):

```nix
      clusters.homeassistant-pg18 = {
        spec = {
          instances = 2;
          imageCatalogRef = {
            apiGroup = "postgresql.cnpg.io";
            kind = "ClusterImageCatalog";
            name = "trixie";
            major = 18;
          };

          storage = {
            size = "4Gi";
            storageClass = "longhorn-encrypted";
          };

          bootstrap.initdb = {
            owner = "homeassistant";
            database = "homeassistant_db";
            secret.name = "homeassistant-pg";
            import = {
              type = "microservice";
              databases = [ "homeassistant_db" ];
              source.externalCluster = "homeassistant-pg17";
            };
          };

          externalClusters = [
            {
              name = "homeassistant-pg17";
              connectionParameters = {
                host = "homeassistant-pg17-rw";
                user = "homeassistant";
                dbname = "homeassistant_db";
                sslmode = "require";
              };
              password = {
                name = "homeassistant-pg";
                key = "password";
              };
            }
          ];

          resources.requests = {
            cpu = "300m";
            memory = "500Mi";
          };

          managed.services.disabledDefaultServices = [
            "ro"
            "r"
          ];
        };
      };

```

- [x] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: add homeassistant-pg18 with smaller storage" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [x] 🖥 Sync and wait for the import plus the second instance (watch until
  `Cluster in healthy state`, 2/2 ready). Stop with Ctrl-C:

```bash
kubectl -n argocd annotate application homeassistant argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application homeassistant -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n homeassistant get cluster homeassistant-pg18 -w
```

- [x] 🖥 **Only if the previous step hangs:** look at the import logs:

```bash
kubectl -n homeassistant get pods | grep pg18
kubectl -n homeassistant logs -l cnpg.io/cluster=homeassistant-pg18 --all-containers --tail=50
```

- [x] 🖥 Compare old and new. Expect version 17 vs. 18; sizes similar, the new one a bit smaller
  because there is no bloat; row counts nearly equal, the old one slightly higher because HA kept
  writing:

```bash
for c in homeassistant-pg17 homeassistant-pg18; do
  kubectl -n homeassistant exec "$c-1" -c postgres -- psql -d homeassistant_db -Atc \
    "select current_setting('server_version'), pg_size_pretty(pg_database_size('homeassistant_db')), (select count(*) from states), (select count(*) from statistics);"
done
```

- [x] 💻 Commit 2: point HA to the new cluster. Edit the secret:

```bash
sops cluster/homelab/homeassistant/homeassistant-secrets.sops.yaml
```

  In `secretTemplates[name=homeassistant].stringData."secrets.yaml"`, change the host in
  `recorder_db_url` from `homeassistant-pg17-rw` to `homeassistant-pg18-rw` (keep everything
  else, including any `.homeassistant.svc...` suffix).

- [x] 💻 In `cluster/homelab/homeassistant/homeassistant.nix`, remove the bootstrap-only parts from
  `clusters.homeassistant-pg18` (CNPG ignores them after the bootstrap). **Keep** the old
  `clusters.homeassistant-pg17` block for now:

```diff
           bootstrap.initdb = {
             owner = "homeassistant";
             database = "homeassistant_db";
             secret.name = "homeassistant-pg";
-            import = {
-              type = "microservice";
-              databases = [ "homeassistant_db" ];
-              source.externalCluster = "homeassistant-pg17";
-            };
           };
-
-          externalClusters = [
-            {
-              ...
-            }
-          ];
```

- [x] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: switch homeassistant to homeassistant-pg18" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [x] 🖥 Sync, check that the secret has the new host, then restart HA (the secret is copied in by
  the init container, so only a restart picks it up):

```bash
kubectl -n argocd annotate application homeassistant argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application homeassistant -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n homeassistant get secret homeassistant -o jsonpath='{.data.secrets\.yaml}' | base64 -d | grep recorder_db_url
kubectl -n homeassistant rollout restart statefulset/homeassistant
kubectl -n homeassistant rollout status statefulset/homeassistant --timeout=10m
```

- [x] 🖥 Verify: no recorder errors, history and energy dashboards show old data, and HA writes
  into the new cluster (run the count twice a minute apart; it should grow):

```bash
kubectl -n homeassistant logs statefulset/homeassistant --since=10m | grep -iE 'recorder|sqlalchemy|psycopg' | tail -20
kubectl -n homeassistant exec homeassistant-pg18-1 -c postgres -- psql -d homeassistant_db -Atc "select count(*) from states;"
```

  **Rollback** (only if HA misbehaves on 18): set the host back to `homeassistant-pg17-rw` in the
  secret, commit, push, sync and restart HA as above. Then debug the new cluster without pressure.

- [ ] 💻 Commit 3: remove the old cluster. In `cluster/homelab/homeassistant/homeassistant.nix`,
  **delete** the whole `clusters.homeassistant-pg17 = { ... };` block. Then commit, push, wait for
  the build:

```bash
git commit -am "cluster: remove homeassistant-pg17" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync. Argo prunes the old cluster, and CNPG deletes its pods and PVCs (PVs are retained):

```bash
kubectl -n argocd annotate application homeassistant argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application homeassistant -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n homeassistant get cluster,pvc
```

- [ ] 🖥 Cleanup old volumes (check that both first lines show `Released homeassistant/homeassistant-pg17-...`):

```bash
kubectl get pv pvc-21541924-5b37-4dc4-9efa-23d470cd3426 -o jsonpath='{.status.phase} {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}'
kubectl get pv pvc-790ae1b6-8462-406c-8ffa-1ebd63c99aa2 -o jsonpath='{.status.phase} {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}'
kubectl delete pv pvc-21541924-5b37-4dc4-9efa-23d470cd3426 pvc-790ae1b6-8462-406c-8ffa-1ebd63c99aa2
kubectl -n longhorn-system delete volumes.longhorn.io pvc-21541924-5b37-4dc4-9efa-23d470cd3426 pvc-790ae1b6-8462-406c-8ffa-1ebd63c99aa2
```

---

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
  both instances. Add a PDB `minAvailable: 1` for drains.
- Argo sync waves: `adguard-secondary` stays in wave 0 and `adguard` gets wave 1. Argo waits until
  wave 0 is healthy before it touches wave 1. A Renovate bump of the shared image tag then rolls
  the two instances one after the other, never at the same time.
- The primary's selector (`app.kubernetes.io/name: adguard`) is immutable and stays as it is.
  It overlaps the secondary's pods, but the StatefulSet controller ignores pods that another
  controller owns. The secondary uses the narrower selector `name + instance`.
- Not covered: if the node that answers ARP for the VIP dies, the L2 lease moves to another node
  after the Cilium lease timeout (a few seconds). Restarting a pod does not move the VIP.

Order matters. The primary's pod template only changes once the secondary is Ready, so restarting
`adguard-0` is covered.

- [ ] 💻 Zero-downtime probe: keep this running in a second terminal during every sync below.
  Any `FAIL` line means DNS was down:

```bash
while true; do dig +short +time=1 +tries=1 @192.168.178.230 example.com >/dev/null || echo "FAIL $(date +%T)"; sleep 0.2; done
```

- [ ] 💻 Commit 1: add the secondary, leave the primary's pod template untouched. In
  `cluster/homelab/adguard/default.nix`:
  - Add a PVC `adguard-secondary-work-encrypted-pvc` (copy of `adguard-work-v2-encrypted-pvc`,
    `longhorn-encrypted`, 1Gi) to `yamls`.
  - Add a `let` function `mkStatefulSet = { name, claimName, selector, image }: { ... }`. Build it
    from a copy of the current `statefulSets.adguard` block. Use `selector` for
    `spec.selector.matchLabels`. Pod labels: `selector // { "app.kubernetes.io/name" =
    "adguard"; "app.kubernetes.io/component" = "app"; "app.kubernetes.io/instance" = name; }`.
    The `work-folder` claim is `claimName`. Add to the pod spec / container:

```nix
              affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
                {
                  labelSelector.matchLabels."app.kubernetes.io/name" = "adguard";
                  topologyKey = "kubernetes.io/hostname";
                }
              ];
```

```nix
                  readinessProbe = {
                    tcpSocket.port = 53;
                    periodSeconds = 5;
                  };
                  lifecycle.preStop.exec.command = [ "sleep" "5" ];
```

  - Add `statefulSets.adguard-secondary = mkStatefulSet { name = "adguard-secondary"; claimName =
    "adguard-secondary-work-encrypted-pvc"; selector = { "app.kubernetes.io/name" = "adguard";
    "app.kubernetes.io/instance" = "adguard-secondary"; }; image = "docker.io/adguard/adguardhome:v0.107.80"; };`
  - On the **existing** `statefulSets.adguard`, change only `metadata` (no pod restart): add
    `annotations."argocd.argoproj.io/sync-wave" = "1";`.
  - `services.adguard-dashboard.spec.selector`: replace with
    `"statefulset.kubernetes.io/pod-name" = "adguard-0";`.
  - Add `podDisruptionBudgets.adguard` with `minAvailable = 1` and
    `selector.matchLabels."app.kubernetes.io/name" = "adguard"`.
  - Check with `nixidy build .#homelab` that the rendered `StatefulSet/adguard` pod template is
    byte-identical to before (`git stash` + build + diff). Only the annotation may differ.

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

- [ ] 💻 Commit 2: harden the primary. Replace the literal `statefulSets.adguard` block with
  `mkStatefulSet { name = "adguard"; claimName = "adguard-work-v2-encrypted-pvc"; selector = {
  "app.kubernetes.io/name" = "adguard"; }; image = "docker.io/adguard/adguardhome:v0.107.80"; }`,
  plus the sync-wave annotation (`// { metadata.annotations... }` or a function parameter). The
  selector **must** stay exactly `{ name: adguard }` (immutable). This restarts `adguard-0`; the
  secondary covers it. Keep the probe loop running.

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

- [ ] 💻 Commit 1: bump only the secondary: `image = "docker.io/adguard/adguardhome:v1.0.1";`
  in the `adguard-secondary` call.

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

- [ ] 💻 Commit 2: bump the primary as well. Then collapse both calls onto one shared `let image =
  "docker.io/adguard/adguardhome:v1.0.1"; # docker/adguard/adguardhome@semver` so Renovate keeps
  working. From now on the sync waves make Renovate bumps roll secondary first, then primary.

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
