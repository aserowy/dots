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

- [ ] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: add homeassistant-pg18 with smaller storage" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync and wait for the import plus the second instance (watch until
  `Cluster in healthy state`, 2/2 ready). Stop with Ctrl-C:

```bash
kubectl -n argocd annotate application homeassistant argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application homeassistant -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n homeassistant get cluster homeassistant-pg18 -w
```

- [ ] 🖥 **Only if the previous step hangs:** look at the import logs:

```bash
kubectl -n homeassistant get pods | grep pg18
kubectl -n homeassistant logs -l cnpg.io/cluster=homeassistant-pg18 --all-containers --tail=50
```

- [ ] 🖥 Compare old and new. Expect version 17 vs. 18; sizes similar, the new one a bit smaller
  because there is no bloat; row counts nearly equal, the old one slightly higher because HA kept
  writing:

```bash
for c in homeassistant-pg17 homeassistant-pg18; do
  kubectl -n homeassistant exec "$c-1" -c postgres -- psql -d homeassistant_db -Atc \
    "select current_setting('server_version'), pg_size_pretty(pg_database_size('homeassistant_db')), (select count(*) from states), (select count(*) from statistics);"
done
```

- [ ] 💻 Commit 2: point HA to the new cluster. Edit the secret:

```bash
sops cluster/homelab/homeassistant/homeassistant-secrets.sops.yaml
```

  In `secretTemplates[name=homeassistant].stringData."secrets.yaml"`, change the host in
  `recorder_db_url` from `homeassistant-pg17-rw` to `homeassistant-pg18-rw` (keep everything
  else, including any `.homeassistant.svc...` suffix).

- [ ] 💻 In `cluster/homelab/homeassistant/homeassistant.nix`, remove the bootstrap-only parts from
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

- [ ] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: switch homeassistant to homeassistant-pg18" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync, check that the secret has the new host, then restart HA (the secret is copied in by
  the init container, so only a restart picks it up):

```bash
kubectl -n argocd annotate application homeassistant argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application homeassistant -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n homeassistant get secret homeassistant -o jsonpath='{.data.secrets\.yaml}' | base64 -d | grep recorder_db_url
kubectl -n homeassistant rollout restart statefulset/homeassistant
kubectl -n homeassistant rollout status statefulset/homeassistant --timeout=10m
```

- [ ] 🖥 Verify: no recorder errors, history and energy dashboards show old data, and HA writes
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

## 9. Final check

- [ ] 🖥 No released PVs left behind, and the scheduled space went down:

```bash
kubectl get pv | grep -v Bound
kubectl -n longhorn-system get nodes.longhorn.io -o json | jq -r '.items[] | .metadata.name as $n | .status.diskStatus | to_entries[] | [$n, (.value.storageMaximum/1073741824|floor), (.value.storageAvailable/1073741824|floor), (.value.storageScheduled/1073741824|floor)] | @tsv'
```

- [ ] 💻 Delete this file.
