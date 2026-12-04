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

## 1. paperless valkey: 2Gi → 512Mi (cache, delete + recreate)

Valkey is only the celery broker. Queued tasks that have not been processed yet are lost, so
don't upload documents while you do this.

- [x] 💻 Edit `cluster/homelab/paperless/valkey.nix`:

```diff
         persistence = {
           enabled = true;
           storageClass = "longhorn-encrypted-nobackup";
-          size = "2Gi";
+          size = "512Mi";
         };
```

- [x] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: shrink paperless valkey pvc to 512Mi" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [x] 🖥 Let argo pick up the commit. The sync is expected to **fail** for `PersistentVolumeClaim/valkey`
  with `field can not be less than previous value`:

```bash
kubectl -n argocd annotate application paperless argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application paperless -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
```

- [x] 🖥 Delete the PVC and pod, then trigger a sync so argo recreates the PVC at the new size:

```bash
kubectl -n paperless delete pvc valkey --wait=false
kubectl -n paperless get pods -o name | grep '^pod/valkey-' | xargs kubectl -n paperless delete
kubectl -n paperless wait --for=delete pvc/valkey --timeout=3m
kubectl -n argocd patch application paperless --type merge -p '{"operation":{"initiatedBy":{"username":"manual"},"sync":{"syncStrategy":{"hook":{}}}}}'
sleep 30
kubectl -n argocd get application paperless -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n paperless rollout status deploy/valkey --timeout=5m
kubectl -n paperless get pvc valkey
```

- [x] 🖥 Verify: PVC shows `512Mi`, argo shows `Synced Healthy`. Paperless logs have no redis errors:

```bash
kubectl -n paperless logs statefulset/paperless --since=5m | grep -iE 'redis|celery' | tail
```

- [x] 🖥 Cleanup old volume (check that the first line shows `Released paperless/valkey`):

```bash
kubectl get pv pvc-fa89ae93-7aa5-4a15-b1ac-53bdfb5db060 -o jsonpath='{.status.phase} {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}'
kubectl delete pv pvc-fa89ae93-7aa5-4a15-b1ac-53bdfb5db060
kubectl -n longhorn-system delete volumes.longhorn.io pvc-fa89ae93-7aa5-4a15-b1ac-53bdfb5db060
```

---

## 2. immich-machine-learning: 10Gi → 2Gi (cache, delete + recreate)

This is only a model cache. Models are downloaded again on the next ML job.

- [x] 💻 Edit `cluster/homelab/immich.nix`:

```diff
         machine-learning = {
           enabled = true;
           persistence.cache = {
             type = "persistentVolumeClaim";
-            size = "10Gi";
+            size = "2Gi";
```

- [x] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: shrink immich machine learning cache pvc to 2Gi" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [x] 🖥 Let argo pick up the commit (expected: sync fails for `PersistentVolumeClaim/immich-machine-learning`):

```bash
kubectl -n argocd annotate application immich argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application immich -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
```

- [x] 🖥 Delete the PVC and pod, then trigger a sync so argo recreates the PVC:

```bash
kubectl -n immich delete pvc immich-machine-learning --wait=false
kubectl -n immich get pods -o name | grep '^pod/immich-machine-learning-' | xargs kubectl -n immich delete
kubectl -n immich wait --for=delete pvc/immich-machine-learning --timeout=3m
kubectl -n argocd patch application immich --type merge -p '{"operation":{"initiatedBy":{"username":"manual"},"sync":{"syncStrategy":{"hook":{}}}}}'
sleep 30
kubectl -n argocd get application immich -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n immich rollout status deploy/immich-machine-learning --timeout=5m
kubectl -n immich get pvc immich-machine-learning
```

- [x] Verify: PVC shows `2Gi`, argo shows `Synced Healthy`. In immich, run *Administration → Jobs →
  Smart Search → Missing* and check that the models download (Ctrl-C to stop):

```bash
kubectl -n immich logs deploy/immich-machine-learning -f
```

- [x] 🖥 Cleanup old volume (check that the first line shows `Released immich/immich-machine-learning`):

```bash
kubectl get pv pvc-6ec6a50b-8ba2-42b6-9ae8-3c78f414a3b8 -o jsonpath='{.status.phase} {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}'
kubectl delete pv pvc-6ec6a50b-8ba2-42b6-9ae8-3c78f414a3b8
kubectl -n longhorn-system delete volumes.longhorn.io pvc-6ec6a50b-8ba2-42b6-9ae8-3c78f414a3b8
```

---

## 3. alertmanager ×2: 2Gi → 256Mi (operator recreates StatefulSet)

Do one replica at a time. Silences are gossiped between the two replicas, so the remaining replica
keeps them.

- [x] 💻 Edit `cluster/homelab/monitoring.nix`:

```diff
             storage.volumeClaimTemplate.spec = {
               storageClassName = "longhorn-encrypted";
-              resources.requests.storage = "2Gi";
+              resources.requests.storage = "256Mi";
             };
```

- [x] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: shrink alertmanager pvcs to 256Mi" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [x] 🖥 Let argo sync. This one should succeed, because only the Alertmanager CR changes:

```bash
kubectl -n argocd annotate application monitoring argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application monitoring -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
```

- [x] 🖥 Check that the operator recreated the StatefulSet with the new template (expected `256Mi`):

```bash
kubectl -n monitoring get sts alertmanager-kube-prometheus-alertmanager -o jsonpath='{.spec.volumeClaimTemplates[0].spec.resources.requests.storage}{"\n"}'
```

- [x] 🖥 **Only if the previous step still shows `2Gi`:** delete the StatefulSet with orphaned pods
  (the operator recreates it), then re-run the previous step:

```bash
kubectl -n monitoring delete sts alertmanager-kube-prometheus-alertmanager --cascade=orphan
```

- [x] 🖥 Recreate replica 0. If the pod hangs in `Pending` because the PVC is missing, the snippet
  deletes the pod again, so the StatefulSet creates the new PVC:

```bash
kubectl -n monitoring delete pvc alertmanager-kube-prometheus-alertmanager-db-alertmanager-kube-prometheus-alertmanager-0 --wait=false
kubectl -n monitoring delete pod alertmanager-kube-prometheus-alertmanager-0
kubectl -n monitoring wait --for=condition=Ready pod/alertmanager-kube-prometheus-alertmanager-0 --timeout=3m \
  || { kubectl -n monitoring delete pod alertmanager-kube-prometheus-alertmanager-0; kubectl -n monitoring wait --for=condition=Ready pod/alertmanager-kube-prometheus-alertmanager-0 --timeout=5m; }
kubectl -n monitoring get pvc alertmanager-kube-prometheus-alertmanager-db-alertmanager-kube-prometheus-alertmanager-0
```

- [x] 🖥 Recreate replica 1 (only after replica 0 is `Ready`):

```bash
kubectl -n monitoring delete pvc alertmanager-kube-prometheus-alertmanager-db-alertmanager-kube-prometheus-alertmanager-1 --wait=false
kubectl -n monitoring delete pod alertmanager-kube-prometheus-alertmanager-1
kubectl -n monitoring wait --for=condition=Ready pod/alertmanager-kube-prometheus-alertmanager-1 --timeout=3m \
  || { kubectl -n monitoring delete pod alertmanager-kube-prometheus-alertmanager-1; kubectl -n monitoring wait --for=condition=Ready pod/alertmanager-kube-prometheus-alertmanager-1 --timeout=5m; }
kubectl -n monitoring get pvc alertmanager-kube-prometheus-alertmanager-db-alertmanager-kube-prometheus-alertmanager-1
```

- [x] 🖥 Verify both PVCs show `256Mi` and argo is `Synced Healthy`:

```bash
kubectl -n monitoring get pvc | grep alertmanager
kubectl -n argocd get application monitoring -o jsonpath='{.status.sync.status} {.status.health.status}{"\n"}'
```

- [x] 🖥 Cleanup old volumes (check that both first lines show `Released monitoring/alertmanager-...`):

```bash
kubectl get pv pvc-449e6ffa-b643-481a-8608-73b56fd46a21 -o jsonpath='{.status.phase} {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}'
kubectl get pv pvc-f18ed3b5-75df-474f-a7b5-a7f4a178b13d -o jsonpath='{.status.phase} {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}'
kubectl delete pv pvc-449e6ffa-b643-481a-8608-73b56fd46a21 pvc-f18ed3b5-75df-474f-a7b5-a7f4a178b13d
kubectl -n longhorn-system delete volumes.longhorn.io pvc-449e6ffa-b643-481a-8608-73b56fd46a21 pvc-f18ed3b5-75df-474f-a7b5-a7f4a178b13d
```

---

## 4. mealie-data: 5Gi → 1Gi (copy into new PVC `mealie-data-v2-encrypted-pvc`)

Mealie is down between "commit 1" and "commit 2".

- [x] 💻 Commit 1: stop mealie and add the new PVC. Edit `cluster/homelab/mealie/mealie.nix`:

```diff
       statefulSets.mealie = {
         ...
         spec = {
-          replicas = 1;
+          replicas = 0;
           serviceName = "mealie";
```

```diff
           resources:
             requests:
               storage: 5Gi
       ''
+      ''
+        apiVersion: v1
+        kind: PersistentVolumeClaim
+        metadata:
+          name: mealie-data-v2-encrypted-pvc
+        spec:
+          storageClassName: "longhorn-encrypted"
+          accessModes:
+            - ReadWriteOnce
+          resources:
+            requests:
+              storage: 1Gi
+      ''
     ];
```

- [x] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: stop mealie and add smaller data pvc" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [x] 🖥 Sync and check that mealie is stopped (no `mealie-0` pod) and the new PVC is `Bound`:

```bash
kubectl -n argocd annotate application mealie argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application mealie -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n mealie get pods,pvc
```

- [x] 🖥 Copy the data (sizes and file counts in the log should match):

```bash
kubectl -n mealie apply -f - <<'EOF'
apiVersion: batch/v1
kind: Job
metadata:
  name: pvc-copy
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: copy
          image: busybox:1.38.0
          command: ["/bin/sh", "-c", "set -e; cp -a /src/. /dst/; du -sk /src /dst; find /src | wc -l; find /dst | wc -l"]
          volumeMounts:
            - { name: src, mountPath: /src, readOnly: true }
            - { name: dst, mountPath: /dst }
      volumes:
        - { name: src, persistentVolumeClaim: { claimName: mealie-data-encrypted-pvc, readOnly: true } }
        - { name: dst, persistentVolumeClaim: { claimName: mealie-data-v2-encrypted-pvc } }
EOF
kubectl -n mealie wait --for=condition=complete job/pvc-copy --timeout=30m
kubectl -n mealie logs job/pvc-copy
kubectl -n mealie delete job pvc-copy
```

- [x] 💻 Commit 2: switch to the new PVC and start mealie. Edit `cluster/homelab/mealie/mealie.nix`:

```diff
 let
-  dataPvc = "mealie-data-encrypted-pvc";
+  dataPvc = "mealie-data-v2-encrypted-pvc";
 in
```

```diff
         spec = {
-          replicas = 0;
+          replicas = 1;
           serviceName = "mealie";
```

  In `yamls`, set the existing block (the one with `${dataPvc}`) to `storage: 1Gi`, then **delete**
  the literal `mealie-data-v2-encrypted-pvc` block you added in commit 1. Only one PVC block remains:

```diff
           resources:
             requests:
-              storage: 5Gi
+              storage: 1Gi
       ''
-      ''
-        apiVersion: v1
-        kind: PersistentVolumeClaim
-        metadata:
-          name: mealie-data-v2-encrypted-pvc
-        ...
-              storage: 1Gi
-      ''
     ];
```

- [ ] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: switch mealie to smaller data pvc" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync. Argo prunes the old PVC (its PV is retained):

```bash
kubectl -n argocd annotate application mealie argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application mealie -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n mealie rollout status statefulset/mealie --timeout=5m
kubectl -n mealie get pvc
```

- [ ] Verify mealie in the browser: recipes, images, and login work.

- [ ] 🖥 Cleanup old volume (check that the first line shows `Released mealie/mealie-data-encrypted-pvc`):

```bash
kubectl get pv pvc-e7b12658-0b11-46dc-a8be-a71a07f6878f -o jsonpath='{.status.phase} {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}'
kubectl delete pv pvc-e7b12658-0b11-46dc-a8be-a71a07f6878f
kubectl -n longhorn-system delete volumes.longhorn.io pvc-e7b12658-0b11-46dc-a8be-a71a07f6878f
```

---

## 5. paperless-data: 8Gi → 1Gi (copy into new PVC `paperless-data-v2-encrypted-pvc`)

Paperless is down between "commit 1" and "commit 2".

- [x] 💻 Commit 1: stop paperless and add the new PVC. Edit `cluster/homelab/paperless/paperless.nix`:

```diff
       statefulSets.paperless = {
         ...
         spec = {
-          replicas = 1;
+          replicas = 0;
           selector.matchLabels."app.kubernetes.io/name" = "paperless";
```

```diff
     yamls = [
       ''
         apiVersion: v1
         kind: PersistentVolumeClaim
         metadata:
           name: ${paperless-data-pvc}
         ...
               storage: 8Gi
       ''
+      ''
+        apiVersion: v1
+        kind: PersistentVolumeClaim
+        metadata:
+          name: paperless-data-v2-encrypted-pvc
+        spec:
+          storageClassName: "longhorn-encrypted"
+          accessModes:
+            - ReadWriteOnce
+          resources:
+            requests:
+              storage: 1Gi
+      ''
```

- [ ] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: stop paperless and add smaller data pvc" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync and check that paperless is stopped (no `paperless-0` pod) and the new PVC is `Bound`:

```bash
kubectl -n argocd annotate application paperless argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application paperless -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n paperless get pods,pvc
```

- [ ] 🖥 Copy the data (sizes and file counts in the log should match):

```bash
kubectl -n paperless apply -f - <<'EOF'
apiVersion: batch/v1
kind: Job
metadata:
  name: pvc-copy
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: copy
          image: busybox:1.38.0
          command: ["/bin/sh", "-c", "set -e; cp -a /src/. /dst/; du -sk /src /dst; find /src | wc -l; find /dst | wc -l"]
          volumeMounts:
            - { name: src, mountPath: /src, readOnly: true }
            - { name: dst, mountPath: /dst }
      volumes:
        - { name: src, persistentVolumeClaim: { claimName: paperless-data-encrypted-pvc, readOnly: true } }
        - { name: dst, persistentVolumeClaim: { claimName: paperless-data-v2-encrypted-pvc } }
EOF
kubectl -n paperless wait --for=condition=complete job/pvc-copy --timeout=30m
kubectl -n paperless logs job/pvc-copy
kubectl -n paperless delete job pvc-copy
```

- [ ] 💻 Commit 2: switch to the new PVC and start paperless. Edit `cluster/homelab/paperless/paperless.nix`:

```diff
-  paperless-data-pvc = "paperless-data-encrypted-pvc";
+  paperless-data-pvc = "paperless-data-v2-encrypted-pvc";
```

```diff
         spec = {
-          replicas = 0;
+          replicas = 1;
           selector.matchLabels."app.kubernetes.io/name" = "paperless";
```

  In `yamls`, set the `${paperless-data-pvc}` block to `storage: 1Gi`, then **delete** the
  literal `paperless-data-v2-encrypted-pvc` block from commit 1:

```diff
           name: ${paperless-data-pvc}
         ...
-              storage: 8Gi
+              storage: 1Gi
       ''
-      ''
-        apiVersion: v1
-        kind: PersistentVolumeClaim
-        metadata:
-          name: paperless-data-v2-encrypted-pvc
-        ...
-              storage: 1Gi
-      ''
```

- [ ] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: switch paperless to smaller data pvc" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync:

```bash
kubectl -n argocd annotate application paperless argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application paperless -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n paperless rollout status statefulset/paperless --timeout=10m
kubectl -n paperless get pvc
```

- [ ] Verify paperless in the browser: full text search works, documents open, and a test
  upload gets classified.

- [ ] 🖥 Cleanup old volume (check that the first line shows `Released paperless/paperless-data-encrypted-pvc`):

```bash
kubectl get pv pvc-006c6382-55e7-4951-899e-248be41e2aa5 -o jsonpath='{.status.phase} {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}'
kubectl delete pv pvc-006c6382-55e7-4951-899e-248be41e2aa5
kubectl -n longhorn-system delete volumes.longhorn.io pvc-006c6382-55e7-4951-899e-248be41e2aa5
```

---

## 6. nextcloud-encrypted (app): 8Gi → 3Gi (copy into new PVC `nextcloud-v2-encrypted-pvc`)

Nextcloud is down between "commit 1" and "commit 2". The cron CronJob is disabled meanwhile
because its pods need the app pod (pod affinity) and mount the same volume.

- [x] 💻 Commit 1: stop nextcloud and cron, add the new PVC. Edit `cluster/homelab/nextcloud/nextcloud.nix`:

```diff
     yamls = [
       ''
         apiVersion: v1
         kind: PersistentVolumeClaim
         metadata:
           name: nextcloud-encrypted-pvc
         ...
               storage: 8Gi
       ''
+      ''
+        apiVersion: v1
+        kind: PersistentVolumeClaim
+        metadata:
+          name: nextcloud-v2-encrypted-pvc
+        spec:
+          storageClassName: "longhorn-encrypted"
+          accessModes:
+            - ReadWriteOnce
+          resources:
+            requests:
+              storage: 3Gi
+      ''
```

```diff
       values = {
+        replicaCount = 0;
+
         nextcloud = {
           host = "nextcloud.anderwerse.de";
```

```diff
         cronjob = {
-          enabled = true;
+          enabled = false;
           type = "cronjob";
```

- [ ] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: stop nextcloud and add smaller app pvc" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync and check that no nextcloud app or cron pod is running and the new PVC is `Bound`:

```bash
kubectl -n argocd annotate application nextcloud argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application nextcloud -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n nextcloud get pods,pvc,cronjob
```

- [ ] 🖥 Copy the data (sizes and file counts in the log should match):

```bash
kubectl -n nextcloud apply -f - <<'EOF'
apiVersion: batch/v1
kind: Job
metadata:
  name: pvc-copy
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: copy
          image: busybox:1.38.0
          command: ["/bin/sh", "-c", "set -e; cp -a /src/. /dst/; du -sk /src /dst; find /src | wc -l; find /dst | wc -l"]
          volumeMounts:
            - { name: src, mountPath: /src, readOnly: true }
            - { name: dst, mountPath: /dst }
      volumes:
        - { name: src, persistentVolumeClaim: { claimName: nextcloud-encrypted-pvc, readOnly: true } }
        - { name: dst, persistentVolumeClaim: { claimName: nextcloud-v2-encrypted-pvc } }
EOF
kubectl -n nextcloud wait --for=condition=complete job/pvc-copy --timeout=30m
kubectl -n nextcloud logs job/pvc-copy
kubectl -n nextcloud delete job pvc-copy
```

- [ ] 💻 Commit 2: switch to the new PVC and start nextcloud and cron. Edit `cluster/homelab/nextcloud/nextcloud.nix`:

  Delete the **old** `nextcloud-encrypted-pvc` block and keep the new one from commit 1:

```diff
     yamls = [
-      ''
-        apiVersion: v1
-        kind: PersistentVolumeClaim
-        metadata:
-          name: nextcloud-encrypted-pvc
-        ...
-              storage: 8Gi
-      ''
       ''
         apiVersion: v1
         kind: PersistentVolumeClaim
         metadata:
           name: nextcloud-data-encrypted-pvc
```

```diff
       values = {
-        replicaCount = 0;
-
         nextcloud = {
```

```diff
         cronjob = {
-          enabled = false;
+          enabled = true;
           type = "cronjob";
```

```diff
         persistence = {
           enabled = true;
-          existingClaim = "nextcloud-encrypted-pvc";
+          existingClaim = "nextcloud-v2-encrypted-pvc";
           nextcloudData = {
```

- [ ] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: switch nextcloud to smaller app pvc" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync:

```bash
kubectl -n argocd annotate application nextcloud argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application nextcloud -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n nextcloud rollout status deploy/nextcloud --timeout=10m
kubectl -n nextcloud get pvc,cronjob
```

- [ ] 🖥 Verify nextcloud: status is OK, no maintenance mode, login and files work in the browser:

```bash
kubectl -n nextcloud exec deploy/nextcloud -c nextcloud -- su -s /bin/sh www-data -c 'php occ status'
```

- [ ] 🖥 Cleanup old volume (check that the first line shows `Released nextcloud/nextcloud-encrypted-pvc`):

```bash
kubectl get pv pvc-64a40db1-ba1b-45c0-ab9a-afda9aeb51d2 -o jsonpath='{.status.phase} {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}'
kubectl delete pv pvc-64a40db1-ba1b-45c0-ab9a-afda9aeb51d2
kubectl -n longhorn-system delete volumes.longhorn.io pvc-64a40db1-ba1b-45c0-ab9a-afda9aeb51d2
```

---

## 7. adguard-work: 5Gi → 1Gi (hot copy into new PVC `adguard-work-v2-encrypted-pvc`)

AdGuard is your DNS. Scaling it to 0 for a whole CI cycle could break name resolution (and with
it argo's access to GitHub). That's why adguard keeps running here: the copy runs while it
serves DNS, on the same node, and only the final switch restarts the pod. Query log and stats
written between the copy and the switch are lost, which doesn't matter.

- [x] 💻 Commit 1: add the new PVC. Edit `cluster/homelab/adguard/default.nix`:

```diff
           resources:
             requests:
               storage: 5Gi
       ''
+      ''
+        apiVersion: v1
+        kind: PersistentVolumeClaim
+        metadata:
+          name: adguard-work-v2-encrypted-pvc
+        spec:
+          storageClassName: "longhorn-encrypted"
+          accessModes:
+            - ReadWriteOnce
+          resources:
+            requests:
+              storage: 1Gi
+      ''
     ];
```

- [ ] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: add smaller adguard work pvc" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync and check that the new PVC is `Bound`:

```bash
kubectl -n argocd annotate application adguard argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application adguard -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n adguard get pvc
```

- [ ] 🖥 Copy the data on the node where adguard runs, because the old RWO volume is attached there
  (sizes and file counts in the log should roughly match):

```bash
kubectl -n adguard apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: pvc-copy
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      nodeName: $(kubectl -n adguard get pod adguard-0 -o jsonpath='{.spec.nodeName}')
      containers:
        - name: copy
          image: busybox:1.38.0
          command: ["/bin/sh", "-c", "set -e; cp -a /src/. /dst/; du -sk /src /dst; find /src | wc -l; find /dst | wc -l"]
          volumeMounts:
            - { name: src, mountPath: /src, readOnly: true }
            - { name: dst, mountPath: /dst }
      volumes:
        - { name: src, persistentVolumeClaim: { claimName: adguard-work-encrypted-pvc, readOnly: true } }
        - { name: dst, persistentVolumeClaim: { claimName: adguard-work-v2-encrypted-pvc } }
EOF
kubectl -n adguard wait --for=condition=complete job/pvc-copy --timeout=30m
kubectl -n adguard logs job/pvc-copy
kubectl -n adguard delete job pvc-copy
```

- [ ] 💻 Commit 2: switch to the new PVC. Edit `cluster/homelab/adguard/default.nix`:

  Delete the **old** `adguard-work-encrypted-pvc` block and keep the new one from commit 1:

```diff
     yamls = [
       (builtins.readFile ./adguard-secrets.sops.yaml)
-
-      ''
-        apiVersion: v1
-        kind: PersistentVolumeClaim
-        metadata:
-          name: adguard-work-encrypted-pvc
-        ...
-              storage: 5Gi
-      ''
       ''
         apiVersion: v1
         kind: PersistentVolumeClaim
         metadata:
           name: adguard-work-v2-encrypted-pvc
```

```diff
                 {
                   name = "work-folder";
                   persistentVolumeClaim = {
-                    claimName = "adguard-work-encrypted-pvc";
+                    claimName = "adguard-work-v2-encrypted-pvc";
                   };
                 }
```

- [ ] 💻 Commit, push, wait for the build:

```bash
git commit -am "cluster: switch adguard to smaller work pvc" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync:

```bash
kubectl -n argocd annotate application adguard argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application adguard -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n adguard rollout status statefulset/adguard --timeout=5m
kubectl -n adguard get pvc
```

- [ ] Verify: DNS resolves (`nslookup github.com <adguard-ip>`), and the AdGuard UI shows stats
  and query log.

- [ ] 🖥 Cleanup old volume (check that the first line shows `Released adguard/adguard-work-encrypted-pvc`):

```bash
kubectl get pv pvc-0d450bdb-a7f0-4c6f-ac9a-b663223749e2 -o jsonpath='{.status.phase} {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}'
kubectl delete pv pvc-0d450bdb-a7f0-4c6f-ac9a-b663223749e2
kubectl -n longhorn-system delete volumes.longhorn.io pvc-0d450bdb-a7f0-4c6f-ac9a-b663223749e2
```

---

## 8. homeassistant-pg17: 8Gi → 4Gi (new CNPG cluster `homeassistant-pg17-v2` via import)

CNPG's webhook rejects lowering `storage.size` (`can't shrink existing storage`), so this needs a
second cluster. It gets bootstrapped with a logical import (`pg_dump`/`pg_restore`) from the old
one. Home Assistant keeps running on the old DB until the switch. Recorder history written between
the import and the HA restart in commit 2 (a few minutes) is lost.

> If you want to upgrade to Postgres 18 at the same time: use `major = 18` and the name
> `homeassistant-pg18` instead of `homeassistant-pg17-v2` everywhere below. The import works across
> major versions.

- [ ] 💻 Commit 1: add the new cluster. Edit `cluster/homelab/homeassistant/homeassistant.nix` and
  insert this **directly above** `configMaps.homeassistant-cm = {` (I tested this snippet with
  `nix build`, and it renders correctly):

```nix
      clusters.homeassistant-pg17-v2 = {
        spec = {
          instances = 2;
          imageCatalogRef = {
            apiGroup = "postgresql.cnpg.io";
            kind = "ClusterImageCatalog";
            name = "trixie";
            major = 17;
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
git commit -am "cluster: add homeassistant-pg17-v2 with smaller storage" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync and wait for the import plus the second instance (watch until
  `Cluster in healthy state`, 2/2 ready). Stop with Ctrl-C:

```bash
kubectl -n argocd annotate application homeassistant argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application homeassistant -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n homeassistant get cluster homeassistant-pg17-v2 -w
```

- [ ] 🖥 **Only if the previous step hangs:** look at the import logs:

```bash
kubectl -n homeassistant get pods | grep pg17-v2
kubectl -n homeassistant logs -l cnpg.io/cluster=homeassistant-pg17-v2 --all-containers --tail=50
```

- [ ] 🖥 Compare old and new (sizes similar, the new one a bit smaller because there is no bloat;
  row counts nearly equal, the old one slightly higher because HA kept writing):

```bash
kubectl -n homeassistant exec homeassistant-pg17-1 -c postgres -- psql -d homeassistant_db -Atc \
  "select pg_size_pretty(pg_database_size('homeassistant_db')), (select count(*) from states), (select count(*) from statistics);"
kubectl -n homeassistant exec homeassistant-pg17-v2-1 -c postgres -- psql -d homeassistant_db -Atc \
  "select pg_size_pretty(pg_database_size('homeassistant_db')), (select count(*) from states), (select count(*) from statistics);"
```

- [ ] 💻 Commit 2: point HA to the new cluster. Edit the secret:

```bash
sops cluster/homelab/homeassistant/homeassistant-secrets.sops.yaml
```

  In `secretTemplates[name=homeassistant].stringData."secrets.yaml"`, change the host in
  `recorder_db_url` from `homeassistant-pg17-rw` to `homeassistant-pg17-v2-rw` (keep everything
  else, including any `.homeassistant.svc...` suffix).

- [ ] 💻 In `cluster/homelab/homeassistant/homeassistant.nix`:
  - **delete** the whole old `clusters.homeassistant-pg17 = { ... };` block,
  - in `clusters.homeassistant-pg17-v2`, remove the bootstrap-only parts:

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
git commit -am "cluster: switch homeassistant to homeassistant-pg17-v2" && git push && sleep 15 && gh run watch "$(gh run list -w build_homelab_yaml -L1 --json databaseId -q '.[0].databaseId')" --exit-status
```

- [ ] 🖥 Sync. Argo prunes the old cluster, and CNPG deletes its pods and PVCs (PVs are retained):

```bash
kubectl -n argocd annotate application homeassistant argocd.argoproj.io/refresh=hard --overwrite
sleep 30
kubectl -n argocd get application homeassistant -o jsonpath='{.status.sync.status} {.status.health.status} {.status.operationState.phase}{"\n"}{.status.operationState.message}{"\n"}'
kubectl -n homeassistant get cluster,pvc
```

- [ ] 🖥 Check that the secret has the new host, then restart HA (the secret is copied in by the
  init container, so only a restart picks it up):

```bash
kubectl -n homeassistant get secret homeassistant -o jsonpath='{.data.secrets\.yaml}' | base64 -d | grep recorder_db_url
kubectl -n homeassistant rollout restart statefulset/homeassistant
kubectl -n homeassistant rollout status statefulset/homeassistant --timeout=10m
```

- [ ] 🖥 Verify: no recorder errors, and history and energy dashboards show old data:

```bash
kubectl -n homeassistant logs statefulset/homeassistant --since=10m | grep -iE 'recorder|sqlalchemy|psycopg' | tail -20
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
