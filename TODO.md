# Longhorn encryption migration

Goal: every PVC on `longhorn-encrypted` (backed up) or `longhorn-encrypted-nobackup` (not backed up).
Old classes: `longhorn` (default class, `reclaimPolicy: Retain`) and `longhorn-nobackup`.

Every code block is self-contained: copy it as a whole into a shell started in the repo root.

Ground rules:

- Old volumes on `longhorn` keep their PV + Longhorn volume after the PVC is deleted (`Retain`). They are the
  fallback until the final cleanup step.
- Never sync with ArgoCD "Replace" or "Force" while PVCs are involved.
- Only continue after a copy step if the output ends with `IDENTICAL` and the `src`/`dst` counts match. If not:
  stop, scale the workload back up (resume step of that section) and investigate. Old PVCs are untouched until
  the second commit.
- "Wait for homelab" means: CI regenerated the manifests for your commit. Check with
  `git fetch origin && git log -1 --format='%cd %s' origin/homelab`.

---

## 0. Preparation (storage)

- [x] Test encryption on every node (creates a 10Mi encrypted test volume per node, prints `OK <node>`):
      ```sh
      for node in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
      kubectl apply -n default -f - <<EOF
      apiVersion: v1
      kind: PersistentVolumeClaim
      metadata:
        name: enc-test-$node
      spec:
        storageClassName: longhorn-encrypted
        accessModes: [ReadWriteOnce]
        resources:
          requests:
            storage: 10Mi
      ---
      apiVersion: v1
      kind: Pod
      metadata:
        name: enc-test-$node
      spec:
        nodeName: $node
        restartPolicy: Never
        securityContext:
          seccompProfile: { type: RuntimeDefault }
        containers:
          - name: test
            image: busybox:1.38.0
            command: ["sh", "-c", "echo ok > /data/test && cat /data/test"]
            volumeMounts:
              - { name: data, mountPath: /data }
        volumes:
          - name: data
            persistentVolumeClaim: { claimName: enc-test-$node }
      EOF
      done
      for node in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
        kubectl wait -n default pod/enc-test-$node --for=jsonpath='{.status.phase}'=Succeeded --timeout=5m \
          && echo "OK $node" || echo "FAILED $node"
      done
      ```
      Clean up afterwards:
      ```sh
      for node in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
        kubectl delete -n default pod/enc-test-$node pvc/enc-test-$node
      done
      ```
- [x] Create storage class `longhorn-encrypted-nobackup`. In `cluster/homelab/storage.nix`, inside
      `storageClasses = { ... }`, add next to `longhorn-encrypted`:
      ```nix
        longhorn-encrypted-nobackup = {
          metadata.name = "longhorn-encrypted-nobackup";
          provisioner = "driver.longhorn.io";
          allowVolumeExpansion = true;
          parameters = {
            dataEngine = "v1";
            dataLocality = "disabled";
            disableRevisionCounter = "true";
            encrypted = "true";
            fromBackup = "";
            fsType = "ext4";
            numberOfReplicas = "2";
            staleReplicaTimeout = "30";
            unmapMarkSnapChainRemoved = "ignored";

            "csi.storage.k8s.io/provisioner-secret-name" = "longhorn-encryption-secret";
            "csi.storage.k8s.io/provisioner-secret-namespace" = "longhorn-system";
            "csi.storage.k8s.io/node-stage-secret-name" = "longhorn-encryption-secret";
            "csi.storage.k8s.io/node-stage-secret-namespace" = "longhorn-system";
            "csi.storage.k8s.io/node-publish-secret-name" = "longhorn-encryption-secret";
            "csi.storage.k8s.io/node-publish-secret-namespace" = "longhorn-system";
            "csi.storage.k8s.io/node-expand-secret-name" = "longhorn-encryption-secret";
            "csi.storage.k8s.io/node-expand-secret-namespace" = "longhorn-system";
          };
        };
      ```
      ```sh
      git add cluster/homelab/storage.nix
      git commit -s -m "cluster: add longhorn-encrypted-nobackup storage class"
      git push
      ```
      Wait for homelab, then:
      ```sh
      argocd app sync storage
      kubectl get sc
      ```
- [x] Optional: `reclaimPolicy = "Retain";` for both encrypted classes. Add the line to `longhorn-encrypted` and
      `longhorn-encrypted-nobackup` in `cluster/homelab/storage.nix` (next to `allowVolumeExpansion`), then:
      ```sh
      git add cluster/homelab/storage.nix
      git commit -s -m "cluster: retain encrypted longhorn volumes"
      git push
      ```
      Wait for homelab. Storage classes are immutable, so recreate them (existing PVCs are not affected) and
      patch the existing encrypted PVs:
      ```sh
      kubectl delete sc longhorn-encrypted longhorn-encrypted-nobackup
      argocd app sync storage
      kubectl get sc
      for pv in $(kubectl get pv -o jsonpath='{range .items[?(@.spec.storageClassName=="longhorn-encrypted")]}{.metadata.name}{"\n"}{end}'); do
        kubectl patch pv $pv -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
      done
      ```
- [ ] Fresh Longhorn backup of every volume still on `longhorn` (Longhorn UI → Volume → select all volumes
      that are not encrypted → Create Backup). Wait until all backups are completed.

## 1. mealie

- [x] `mealie-pg17` on `longhorn-encrypted`.
- [x] `mealie-data-pvc` → `mealie-data-encrypted-pvc`.
- [x] Verified.

## 2. adguard

- [x] `adguard-work-pvc` → `adguard-work-encrypted-pvc`.
- [x] Verified.

## 3. homeassistant

Note: the app uses `syncOptions.replace = true`. New PVCs are only created through git, never by hand.

### 3.1 Postgres `homeassistant-pg17`

- [x] In `cluster/homelab/homeassistant/homeassistant.nix`, replace `storage.size = "8Gi";` of
      `homeassistant-pg17` with:
      ```nix
          storage = {
            size = "8Gi";
            storageClass = "longhorn-encrypted";
          };
      ```
      ```sh
      git add cluster/homelab/homeassistant/homeassistant.nix
      git commit -s -m "cluster: homeassistant postgres on encrypted storage"
      git push
      ```
      Wait for homelab, then `argocd app sync homeassistant`.
- [x] Destroy the replica (the operator recreates it on `longhorn-encrypted`):
      ```sh
      NS=homeassistant; C=homeassistant-pg17
      kubectl cnpg status $C -n $NS
      REPLICA=$(kubectl get pod -n $NS -l cnpg.io/cluster=$C,cnpg.io/instanceRole=replica -o jsonpath='{.items[0].metadata.name}')
      echo "destroying replica $REPLICA"
      kubectl cnpg destroy $C ${REPLICA##*-} -n $NS
      ```
- [x] Wait until in sync: `READY 2/2`, `Cluster in healthy state`, no `-join-` pod. In the status output the new
      instance is `streaming` with lag `0`:
      ```sh
      kubectl get cluster homeassistant-pg17 -n homeassistant -w
      ```
      ```sh
      kubectl cnpg status homeassistant-pg17 -n homeassistant
      ```
- [x] Promote the new replica, then destroy the old primary:
      ```sh
      NS=homeassistant; C=homeassistant-pg17
      OLD=$(kubectl get cluster $C -n $NS -o jsonpath='{.status.currentPrimary}')
      NEW=$(kubectl get pod -n $NS -l cnpg.io/cluster=$C,cnpg.io/instanceRole=replica -o jsonpath='{.items[0].metadata.name}')
      echo "promoting $NEW, old primary $OLD"
      kubectl cnpg promote $C $NEW -n $NS
      kubectl wait cluster/$C -n $NS --for=jsonpath='{.status.currentPrimary}'=$NEW --timeout=10m
      kubectl cnpg destroy $C ${OLD##*-} -n $NS
      ```
- [x] Wait until in sync again (same check as above), then verify all instances are encrypted:
      ```sh
      kubectl get pvc -n homeassistant -l cnpg.io/cluster=homeassistant-pg17 \
        -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,STATUS:.status.phase
      ```

### 3.2 Volumes `homeassistant-pvc`, `zigbee2mqtt-pvc` (copy) and `mosquitto-pvc` (recreate)

- [x] **Commit 1:** create the new PVCs next to the old ones.
      In `cluster/homelab/homeassistant/homeassistant.nix`, add to `yamls` after the `${homeassistant-pvc}` block:
      ```nix
            ''
              apiVersion: v1
              kind: PersistentVolumeClaim
              metadata:
                name: homeassistant-encrypted-pvc
              spec:
                storageClassName: "longhorn-encrypted"
                accessModes:
                  - ReadWriteOnce
                resources:
                  requests:
                    storage: 1Gi
            ''
      ```
      In `cluster/homelab/homeassistant/zigbee2mqtt.nix`, add to `yamls` after the `${zigbee2mqtt-pvc}` block:
      ```nix
            ''
              apiVersion: v1
              kind: PersistentVolumeClaim
              metadata:
                name: zigbee2mqtt-encrypted-pvc
              spec:
                storageClassName: "longhorn-encrypted"
                accessModes:
                  - ReadWriteOnce
                resources:
                  requests:
                    storage: 1Gi
            ''
      ```
      ```sh
      git add cluster/homelab/homeassistant
      git commit -s -m "cluster: add encrypted homeassistant pvcs"
      git push
      ```
      Wait for homelab, then:
      ```sh
      argocd app sync homeassistant
      kubectl get pvc -n homeassistant homeassistant-encrypted-pvc zigbee2mqtt-encrypted-pvc
      ```
      Both must be `Bound`.
- [ ] Pause ArgoCD and stop all workloads (Postgres keeps running, it is not a deploy/sts):
      ```sh
      argocd app set apps --sync-policy none
      argocd app set homeassistant --sync-policy none
      kubectl scale deploy,sts --all -n homeassistant --replicas=0
      kubectl wait pod -n homeassistant -l 'app.kubernetes.io/name in (homeassistant,zigbee2mqtt,mosquitto)' --for=delete --timeout=5m
      ```
- [ ] Copy and verify `homeassistant-pvc` → `homeassistant-encrypted-pvc`:
      ```sh
      kubectl apply -n homeassistant -f - <<'EOF'
      apiVersion: v1
      kind: Pod
      metadata:
        name: pvc-migrate
      spec:
        restartPolicy: Never
        securityContext:
          seccompProfile: { type: RuntimeDefault }
        containers:
          - name: migrate
            image: busybox:1.38.0
            command:
              - sh
              - -c
              - |
                set -e
                cp -a /src/. /dst/
                sync
                for d in src dst; do
                  (cd /$d && find . -type f -exec md5sum {} + | sort -k2) > /tmp/$d.sum
                  echo "$d: $(wc -l < /tmp/$d.sum) files, $(find /$d -type d | wc -l) dirs, $(find /$d -type l | wc -l) symlinks"
                done
                diff /tmp/src.sum /tmp/dst.sum && echo "IDENTICAL"
            volumeMounts:
              - { name: src, mountPath: /src }
              - { name: dst, mountPath: /dst }
        volumes:
          - name: src
            persistentVolumeClaim: { claimName: homeassistant-pvc }
          - name: dst
            persistentVolumeClaim: { claimName: homeassistant-encrypted-pvc }
      EOF
      until kubectl logs -n homeassistant pvc-migrate -f 2>/dev/null; do sleep 3; done
      ```
      Output ends with `IDENTICAL` → remove the pod:
      ```sh
      kubectl delete pod -n homeassistant pvc-migrate
      ```
- [ ] Copy and verify `zigbee2mqtt-pvc` → `zigbee2mqtt-encrypted-pvc`:
      ```sh
      kubectl apply -n homeassistant -f - <<'EOF'
      apiVersion: v1
      kind: Pod
      metadata:
        name: pvc-migrate
      spec:
        restartPolicy: Never
        securityContext:
          seccompProfile: { type: RuntimeDefault }
        containers:
          - name: migrate
            image: busybox:1.38.0
            command:
              - sh
              - -c
              - |
                set -e
                cp -a /src/. /dst/
                sync
                for d in src dst; do
                  (cd /$d && find . -type f -exec md5sum {} + | sort -k2) > /tmp/$d.sum
                  echo "$d: $(wc -l < /tmp/$d.sum) files, $(find /$d -type d | wc -l) dirs, $(find /$d -type l | wc -l) symlinks"
                done
                diff /tmp/src.sum /tmp/dst.sum && echo "IDENTICAL"
            volumeMounts:
              - { name: src, mountPath: /src }
              - { name: dst, mountPath: /dst }
        volumes:
          - name: src
            persistentVolumeClaim: { claimName: zigbee2mqtt-pvc }
          - name: dst
            persistentVolumeClaim: { claimName: zigbee2mqtt-encrypted-pvc }
      EOF
      until kubectl logs -n homeassistant pvc-migrate -f 2>/dev/null; do sleep 3; done
      ```
      Output ends with `IDENTICAL` → remove the pod:
      ```sh
      kubectl delete pod -n homeassistant pvc-migrate
      ```
- [ ] Delete the not-backed-up mosquitto PVC (retained MQTT messages are lost, devices republish):
      ```sh
      kubectl delete pvc -n homeassistant mosquitto-pvc
      ```
- [ ] **Commit 2:** switch to the new PVCs.
      In `cluster/homelab/homeassistant/homeassistant.nix`:
      - `homeassistant-pvc = "homeassistant-pvc";` → `homeassistant-pvc = "homeassistant-encrypted-pvc";`
      - in the `${homeassistant-pvc}` block: `storageClassName: "longhorn"` → `storageClassName: "longhorn-encrypted"`
      - delete the `homeassistant-encrypted-pvc` block added in commit 1

      In `cluster/homelab/homeassistant/zigbee2mqtt.nix`:
      - `zigbee2mqtt-pvc = "zigbee2mqtt-pvc";` → `zigbee2mqtt-pvc = "zigbee2mqtt-encrypted-pvc";`
      - in the `${zigbee2mqtt-pvc}` block: `storageClassName: "longhorn"` → `storageClassName: "longhorn-encrypted"`
      - delete the `zigbee2mqtt-encrypted-pvc` block added in commit 1

      In `cluster/homelab/homeassistant/mosquitto.nix`:
      - `storageClassName: "longhorn-nobackup"` → `storageClassName: "longhorn-encrypted-nobackup"`

      ```sh
      git add cluster/homelab/homeassistant
      git commit -s -m "cluster: migrate homeassistant pvcs to encrypted"
      git push
      ```
- [ ] Wait for homelab, then resume ArgoCD (restores replicas, recreates `mosquitto-pvc`, prunes the old PVCs):
      ```sh
      argocd app set apps --sync-policy automated --auto-prune --self-heal
      argocd app sync apps
      argocd app sync homeassistant
      argocd app get homeassistant | grep -i "sync policy"
      ```
- [ ] Verify:
      ```sh
      kubectl get pvc -n homeassistant -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,STATUS:.status.phase
      kubectl get pods -n homeassistant
      ```
      Only encrypted classes, all pods running. Home Assistant history present, zigbee devices respond, MQTT
      connected.

## 4. paperless

### 4.1 Postgres `paperless-pg17`

- [ ] In `cluster/homelab/paperless/paperless.nix`, replace `storage.size = "2Gi";` of `paperless-pg17` with:
      ```nix
          storage = {
            size = "2Gi";
            storageClass = "longhorn-encrypted";
          };
      ```
      ```sh
      git add cluster/homelab/paperless/paperless.nix
      git commit -s -m "cluster: paperless postgres on encrypted storage"
      git push
      ```
      Wait for homelab, then `argocd app sync paperless`.
- [ ] Destroy the replica:
      ```sh
      NS=paperless; C=paperless-pg17
      kubectl cnpg status $C -n $NS
      REPLICA=$(kubectl get pod -n $NS -l cnpg.io/cluster=$C,cnpg.io/instanceRole=replica -o jsonpath='{.items[0].metadata.name}')
      echo "destroying replica $REPLICA"
      kubectl cnpg destroy $C ${REPLICA##*-} -n $NS
      ```
- [ ] Wait until in sync (`READY 2/2`, healthy, new instance `streaming`, lag `0`):
      ```sh
      kubectl get cluster paperless-pg17 -n paperless -w
      ```
      ```sh
      kubectl cnpg status paperless-pg17 -n paperless
      ```
- [ ] Promote the new replica, then destroy the old primary:
      ```sh
      NS=paperless; C=paperless-pg17
      OLD=$(kubectl get cluster $C -n $NS -o jsonpath='{.status.currentPrimary}')
      NEW=$(kubectl get pod -n $NS -l cnpg.io/cluster=$C,cnpg.io/instanceRole=replica -o jsonpath='{.items[0].metadata.name}')
      echo "promoting $NEW, old primary $OLD"
      kubectl cnpg promote $C $NEW -n $NS
      kubectl wait cluster/$C -n $NS --for=jsonpath='{.status.currentPrimary}'=$NEW --timeout=10m
      kubectl cnpg destroy $C ${OLD##*-} -n $NS
      ```
- [ ] Wait until in sync again, then:
      ```sh
      kubectl get pvc -n paperless -l cnpg.io/cluster=paperless-pg17 \
        -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,STATUS:.status.phase
      ```

### 4.2 Volumes `paperless-data-pvc`, `paperless-media-pvc` (copy), consume + valkey (recreate)

- [ ] **Commit 1:** in `cluster/homelab/paperless/paperless.nix`, add to `yamls` after the
      `${paperless-media-pvc}` block:
      ```nix
            ''
              apiVersion: v1
              kind: PersistentVolumeClaim
              metadata:
                name: paperless-data-encrypted-pvc
              spec:
                storageClassName: "longhorn-encrypted"
                accessModes:
                  - ReadWriteOnce
                resources:
                  requests:
                    storage: 8Gi
            ''
            ''
              apiVersion: v1
              kind: PersistentVolumeClaim
              metadata:
                name: paperless-media-encrypted-pvc
              spec:
                storageClassName: "longhorn-encrypted"
                accessModes:
                  - ReadWriteOnce
                resources:
                  requests:
                    storage: 5Gi
            ''
      ```
      ```sh
      git add cluster/homelab/paperless/paperless.nix
      git commit -s -m "cluster: add encrypted paperless pvcs"
      git push
      ```
      Wait for homelab, then:
      ```sh
      argocd app sync paperless
      kubectl get pvc -n paperless paperless-data-encrypted-pvc paperless-media-encrypted-pvc
      ```
- [ ] Consume folder must be empty (no unprocessed documents). The command prints nothing if empty:
      ```sh
      kubectl exec -n paperless sts/paperless -- ls -A /usr/src/paperless/consume
      ```
- [ ] Note the valkey PVC name(s):
      ```sh
      kubectl get pvc -n paperless -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName | grep nobackup
      ```
- [ ] Pause ArgoCD and stop all workloads:
      ```sh
      argocd app set apps --sync-policy none
      argocd app set paperless --sync-policy none
      kubectl scale deploy,sts --all -n paperless --replicas=0
      kubectl get pods -n paperless -w    # wait until only paperless-pg17-* is left
      ```
- [ ] Copy and verify `paperless-data-pvc` → `paperless-data-encrypted-pvc`:
      ```sh
      kubectl apply -n paperless -f - <<'EOF'
      apiVersion: v1
      kind: Pod
      metadata:
        name: pvc-migrate
      spec:
        restartPolicy: Never
        securityContext:
          seccompProfile: { type: RuntimeDefault }
        containers:
          - name: migrate
            image: busybox:1.38.0
            command:
              - sh
              - -c
              - |
                set -e
                cp -a /src/. /dst/
                sync
                for d in src dst; do
                  (cd /$d && find . -type f -exec md5sum {} + | sort -k2) > /tmp/$d.sum
                  echo "$d: $(wc -l < /tmp/$d.sum) files, $(find /$d -type d | wc -l) dirs, $(find /$d -type l | wc -l) symlinks"
                done
                diff /tmp/src.sum /tmp/dst.sum && echo "IDENTICAL"
            volumeMounts:
              - { name: src, mountPath: /src }
              - { name: dst, mountPath: /dst }
        volumes:
          - name: src
            persistentVolumeClaim: { claimName: paperless-data-pvc }
          - name: dst
            persistentVolumeClaim: { claimName: paperless-data-encrypted-pvc }
      EOF
      until kubectl logs -n paperless pvc-migrate -f 2>/dev/null; do sleep 3; done
      ```
      Output ends with `IDENTICAL` → remove the pod:
      ```sh
      kubectl delete pod -n paperless pvc-migrate
      ```
- [ ] Copy and verify `paperless-media-pvc` → `paperless-media-encrypted-pvc`:
      ```sh
      kubectl apply -n paperless -f - <<'EOF'
      apiVersion: v1
      kind: Pod
      metadata:
        name: pvc-migrate
      spec:
        restartPolicy: Never
        securityContext:
          seccompProfile: { type: RuntimeDefault }
        containers:
          - name: migrate
            image: busybox:1.38.0
            command:
              - sh
              - -c
              - |
                set -e
                cp -a /src/. /dst/
                sync
                for d in src dst; do
                  (cd /$d && find . -type f -exec md5sum {} + | sort -k2) > /tmp/$d.sum
                  echo "$d: $(wc -l < /tmp/$d.sum) files, $(find /$d -type d | wc -l) dirs, $(find /$d -type l | wc -l) symlinks"
                done
                diff /tmp/src.sum /tmp/dst.sum && echo "IDENTICAL"
            volumeMounts:
              - { name: src, mountPath: /src }
              - { name: dst, mountPath: /dst }
        volumes:
          - name: src
            persistentVolumeClaim: { claimName: paperless-media-pvc }
          - name: dst
            persistentVolumeClaim: { claimName: paperless-media-encrypted-pvc }
      EOF
      until kubectl logs -n paperless pvc-migrate -f 2>/dev/null; do sleep 3; done
      ```
      Output ends with `IDENTICAL` → remove the pod:
      ```sh
      kubectl delete pod -n paperless pvc-migrate
      ```
- [ ] Delete all not-backed-up PVCs (consume + valkey):
      ```sh
      for pvc in $(kubectl get pvc -n paperless -o jsonpath='{range .items[?(@.spec.storageClassName=="longhorn-nobackup")]}{.metadata.name}{"\n"}{end}'); do
        kubectl delete pvc -n paperless $pvc
      done
      ```
- [ ] **Commit 2:** in `cluster/homelab/paperless/paperless.nix`:
      - `paperless-data-pvc = "paperless-data-pvc";` → `paperless-data-pvc = "paperless-data-encrypted-pvc";`
      - `paperless-media-pvc = "paperless-media-pvc";` → `paperless-media-pvc = "paperless-media-encrypted-pvc";`
      - in the `${paperless-data-pvc}` and `${paperless-media-pvc}` blocks:
        `storageClassName: "longhorn"` → `storageClassName: "longhorn-encrypted"`
      - in the `${paperless-consume-pvc}` block:
        `storageClassName: "longhorn-nobackup"` → `storageClassName: "longhorn-encrypted-nobackup"`
      - delete the two blocks added in commit 1

      In `cluster/homelab/paperless/valkey.nix`:
      - `className = "longhorn-nobackup";` → `className = "longhorn-encrypted-nobackup";`

      ```sh
      git add cluster/homelab/paperless
      git commit -s -m "cluster: migrate paperless pvcs to encrypted"
      git push
      ```
- [ ] Wait for homelab, then resume ArgoCD:
      ```sh
      argocd app set apps --sync-policy automated --auto-prune --self-heal
      argocd app sync apps
      argocd app sync paperless
      argocd app get paperless | grep -i "sync policy"
      ```
      If the sync fails with `Forbidden: updates to statefulset spec` for valkey, recreate that StatefulSet
      object (pods keep running) and sync again:
      ```sh
      kubectl delete sts -n paperless valkey --cascade=orphan
      argocd app sync paperless
      ```
- [ ] Verify:
      ```sh
      kubectl get pvc -n paperless -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,STATUS:.status.phase
      kubectl get pods -n paperless
      ```
      Only encrypted classes, all pods running. Documents open, thumbnails load, search works.

## 5. immich

### 5.1 Postgres `immich-pg18` (1 → 2 instances)

- [ ] In `cluster/homelab/immich.nix`, for `immich-pg18`: `instances = 1;` → `instances = 2;` and replace
      `storage.size = "1Gi";` with:
      ```nix
          storage = {
            size = "1Gi";
            storageClass = "longhorn-encrypted";
          };
      ```
      ```sh
      git add cluster/homelab/immich.nix
      git commit -s -m "cluster: immich postgres with 2 instances on encrypted storage"
      git push
      ```
      Wait for homelab, then `argocd app sync immich`. The new replica is created on `longhorn-encrypted`.
- [ ] Wait until in sync (`READY 2/2`, healthy, new instance `streaming`, lag `0`):
      ```sh
      kubectl get cluster immich-pg18 -n immich -w
      ```
      ```sh
      kubectl cnpg status immich-pg18 -n immich
      ```
- [ ] Promote the new replica, then destroy the old primary (the operator creates a second encrypted instance):
      ```sh
      NS=immich; C=immich-pg18
      OLD=$(kubectl get cluster $C -n $NS -o jsonpath='{.status.currentPrimary}')
      NEW=$(kubectl get pod -n $NS -l cnpg.io/cluster=$C,cnpg.io/instanceRole=replica -o jsonpath='{.items[0].metadata.name}')
      echo "promoting $NEW, old primary $OLD"
      kubectl cnpg promote $C $NEW -n $NS
      kubectl wait cluster/$C -n $NS --for=jsonpath='{.status.currentPrimary}'=$NEW --timeout=10m
      kubectl cnpg destroy $C ${OLD##*-} -n $NS
      ```
- [ ] Wait until in sync again, then:
      ```sh
      kubectl get pvc -n immich -l cnpg.io/cluster=immich-pg18 \
        -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,STATUS:.status.phase
      ```

### 5.2 Volumes `immich-library-pvc` (copy), valkey + machine-learning cache (recreate)

- [ ] **Commit 1:** in `cluster/homelab/immich.nix`, add to `yamls` after the `immich-library-pvc` block:
      ```nix
            ''
              apiVersion: v1
              kind: PersistentVolumeClaim
              metadata:
                name: immich-library-encrypted-pvc
              spec:
                storageClassName: "longhorn-encrypted"
                accessModes:
                  - ReadWriteOnce
                resources:
                  requests:
                    storage: 40Gi
            ''
      ```
      ```sh
      git add cluster/homelab/immich.nix
      git commit -s -m "cluster: add encrypted immich library pvc"
      git push
      ```
      Wait for homelab, then:
      ```sh
      argocd app sync immich
      kubectl get pvc -n immich immich-library-encrypted-pvc
      ```
- [ ] Pause ArgoCD and stop all workloads:
      ```sh
      argocd app set apps --sync-policy none
      argocd app set immich --sync-policy none
      kubectl scale deploy,sts --all -n immich --replicas=0
      kubectl get pods -n immich -w       # wait until only immich-pg18-* is left
      ```
- [ ] Copy and verify `immich-library-pvc` → `immich-library-encrypted-pvc` (40Gi, takes a while; if the log
      stream disconnects, run `kubectl logs -n immich pvc-migrate -f` again):
      ```sh
      kubectl apply -n immich -f - <<'EOF'
      apiVersion: v1
      kind: Pod
      metadata:
        name: pvc-migrate
      spec:
        restartPolicy: Never
        securityContext:
          seccompProfile: { type: RuntimeDefault }
        containers:
          - name: migrate
            image: busybox:1.38.0
            command:
              - sh
              - -c
              - |
                set -e
                cp -a /src/. /dst/
                sync
                for d in src dst; do
                  (cd /$d && find . -type f -exec md5sum {} + | sort -k2) > /tmp/$d.sum
                  echo "$d: $(wc -l < /tmp/$d.sum) files, $(find /$d -type d | wc -l) dirs, $(find /$d -type l | wc -l) symlinks"
                done
                diff /tmp/src.sum /tmp/dst.sum && echo "IDENTICAL"
            volumeMounts:
              - { name: src, mountPath: /src }
              - { name: dst, mountPath: /dst }
        volumes:
          - name: src
            persistentVolumeClaim: { claimName: immich-library-pvc }
          - name: dst
            persistentVolumeClaim: { claimName: immich-library-encrypted-pvc }
      EOF
      until kubectl logs -n immich pvc-migrate -f 2>/dev/null; do sleep 3; done
      ```
      Output ends with `IDENTICAL` → remove the pod:
      ```sh
      kubectl delete pod -n immich pvc-migrate
      ```
- [ ] Delete all not-backed-up PVCs (valkey + machine-learning cache):
      ```sh
      for pvc in $(kubectl get pvc -n immich -o jsonpath='{range .items[?(@.spec.storageClassName=="longhorn-nobackup")]}{.metadata.name}{"\n"}{end}'); do
        kubectl delete pvc -n immich $pvc
      done
      ```
- [ ] **Commit 2:** in `cluster/homelab/immich.nix`:
      - delete the `immich-library-pvc` block, keep the `immich-library-encrypted-pvc` block from commit 1
      - `immich.persistence.library.existingClaim = "immich-library-pvc";` →
        `immich.persistence.library.existingClaim = "immich-library-encrypted-pvc";`
      - valkey: `storageClass = "longhorn-nobackup";` → `storageClass = "longhorn-encrypted-nobackup";`
      - machine-learning: `storageClass = "longhorn-nobackup";` → `storageClass = "longhorn-encrypted-nobackup";`

      ```sh
      git add cluster/homelab/immich.nix
      git commit -s -m "cluster: migrate immich pvcs to encrypted"
      git push
      ```
- [ ] Wait for homelab, then resume ArgoCD:
      ```sh
      argocd app set apps --sync-policy automated --auto-prune --self-heal
      argocd app sync apps
      argocd app sync immich
      argocd app get immich | grep -i "sync policy"
      ```
- [ ] Check that the machine-learning cache (RWX on an encrypted volume) attaches:
      ```sh
      kubectl get pvc,pods -n immich
      kubectl describe pod -n immich -l app.kubernetes.io/name=machine-learning | tail -20
      ```
      If the pod is stuck `ContainerCreating` with an attach/mount error, change `accessMode = "ReadWriteMany";`
      → `accessMode = "ReadWriteOnce";` for the machine-learning cache in `cluster/homelab/immich.nix`, then:
      ```sh
      git add cluster/homelab/immich.nix
      git commit -s -m "cluster: immich ml cache as rwo"
      git push
      ```
      Wait for homelab, then:
      ```sh
      argocd app set apps --sync-policy none
      argocd app set immich --sync-policy none
      kubectl scale deploy -n immich -l app.kubernetes.io/name=machine-learning --replicas=0
      for pvc in $(kubectl get pvc -n immich -o jsonpath='{range .items[?(@.spec.accessModes[0]=="ReadWriteMany")]}{.metadata.name}{"\n"}{end}'); do
        kubectl delete pvc -n immich $pvc
      done
      argocd app set apps --sync-policy automated --auto-prune --self-heal
      argocd app sync apps
      argocd app sync immich
      ```
- [ ] Verify:
      ```sh
      kubectl get pvc -n immich -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,STATUS:.status.phase
      kubectl get pods -n immich
      ```
      Only encrypted classes, all pods running. Timeline loads, originals open, smart search works (ML models
      download once).

## 6. nextcloud

### 6.1 Postgres `nextcloud-pg17`

- [ ] In `cluster/homelab/nextcloud/nextcloud.nix`, replace `storage.size = "4Gi";` of `nextcloud-pg17` with:
      ```nix
          storage = {
            size = "4Gi";
            storageClass = "longhorn-encrypted";
          };
      ```
      ```sh
      git add cluster/homelab/nextcloud/nextcloud.nix
      git commit -s -m "cluster: nextcloud postgres on encrypted storage"
      git push
      ```
      Wait for homelab, then `argocd app sync nextcloud`.
- [ ] Destroy the replica:
      ```sh
      NS=nextcloud; C=nextcloud-pg17
      kubectl cnpg status $C -n $NS
      REPLICA=$(kubectl get pod -n $NS -l cnpg.io/cluster=$C,cnpg.io/instanceRole=replica -o jsonpath='{.items[0].metadata.name}')
      echo "destroying replica $REPLICA"
      kubectl cnpg destroy $C ${REPLICA##*-} -n $NS
      ```
- [ ] Wait until in sync (`READY 2/2`, healthy, new instance `streaming`, lag `0`):
      ```sh
      kubectl get cluster nextcloud-pg17 -n nextcloud -w
      ```
      ```sh
      kubectl cnpg status nextcloud-pg17 -n nextcloud
      ```
- [ ] Promote the new replica, then destroy the old primary:
      ```sh
      NS=nextcloud; C=nextcloud-pg17
      OLD=$(kubectl get cluster $C -n $NS -o jsonpath='{.status.currentPrimary}')
      NEW=$(kubectl get pod -n $NS -l cnpg.io/cluster=$C,cnpg.io/instanceRole=replica -o jsonpath='{.items[0].metadata.name}')
      echo "promoting $NEW, old primary $OLD"
      kubectl cnpg promote $C $NEW -n $NS
      kubectl wait cluster/$C -n $NS --for=jsonpath='{.status.currentPrimary}'=$NEW --timeout=10m
      kubectl cnpg destroy $C ${OLD##*-} -n $NS
      ```
- [ ] Wait until in sync again, then:
      ```sh
      kubectl get pvc -n nextcloud -l cnpg.io/cluster=nextcloud-pg17 \
        -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,STATUS:.status.phase
      ```

### 6.2 Volumes `nextcloud-nextcloud` and `nextcloud-nextcloud-data` (copy)

- [ ] Check the live sizes. The commit below assumes `8Gi` and `20Gi`; adjust it if the output differs:
      ```sh
      kubectl get pvc -n nextcloud nextcloud-nextcloud nextcloud-nextcloud-data
      ```
- [ ] **Commit 1:** in `cluster/homelab/nextcloud/nextcloud.nix`, add inside `applications."${application}" = {`
      (above `helm.releases.nextcloud`):
      ```nix
          yamls = [
            ''
              apiVersion: v1
              kind: PersistentVolumeClaim
              metadata:
                name: nextcloud-encrypted-pvc
              spec:
                storageClassName: "longhorn-encrypted"
                accessModes:
                  - ReadWriteOnce
                resources:
                  requests:
                    storage: 8Gi
            ''
            ''
              apiVersion: v1
              kind: PersistentVolumeClaim
              metadata:
                name: nextcloud-data-encrypted-pvc
              spec:
                storageClassName: "longhorn-encrypted"
                accessModes:
                  - ReadWriteOnce
                resources:
                  requests:
                    storage: 20Gi
            ''
          ];
      ```
      ```sh
      git add cluster/homelab/nextcloud/nextcloud.nix
      git commit -s -m "cluster: add encrypted nextcloud pvcs"
      git push
      ```
      Wait for homelab, then:
      ```sh
      argocd app sync nextcloud
      kubectl get pvc -n nextcloud nextcloud-encrypted-pvc nextcloud-data-encrypted-pvc
      ```
- [ ] Maintenance mode on, pause ArgoCD, suspend cron, stop nextcloud:
      ```sh
      kubectl exec -n nextcloud deploy/nextcloud -c nextcloud -- su -s /bin/sh www-data -c "php /var/www/html/occ maintenance:mode --on"
      argocd app set apps --sync-policy none
      argocd app set nextcloud --sync-policy none
      for cj in $(kubectl get cronjob -n nextcloud -o name); do
        kubectl patch -n nextcloud $cj -p '{"spec":{"suspend":true}}'
      done
      kubectl scale deploy -n nextcloud nextcloud --replicas=0
      kubectl delete job -n nextcloud --all
      kubectl get pods -n nextcloud -w    # wait until no nextcloud-* (except pg, collabora, imaginary) is left
      ```
- [ ] Copy and verify `nextcloud-nextcloud` → `nextcloud-encrypted-pvc`:
      ```sh
      kubectl apply -n nextcloud -f - <<'EOF'
      apiVersion: v1
      kind: Pod
      metadata:
        name: pvc-migrate
      spec:
        restartPolicy: Never
        securityContext:
          seccompProfile: { type: RuntimeDefault }
        containers:
          - name: migrate
            image: busybox:1.38.0
            command:
              - sh
              - -c
              - |
                set -e
                cp -a /src/. /dst/
                sync
                for d in src dst; do
                  (cd /$d && find . -type f -exec md5sum {} + | sort -k2) > /tmp/$d.sum
                  echo "$d: $(wc -l < /tmp/$d.sum) files, $(find /$d -type d | wc -l) dirs, $(find /$d -type l | wc -l) symlinks"
                done
                diff /tmp/src.sum /tmp/dst.sum && echo "IDENTICAL"
            volumeMounts:
              - { name: src, mountPath: /src }
              - { name: dst, mountPath: /dst }
        volumes:
          - name: src
            persistentVolumeClaim: { claimName: nextcloud-nextcloud }
          - name: dst
            persistentVolumeClaim: { claimName: nextcloud-encrypted-pvc }
      EOF
      until kubectl logs -n nextcloud pvc-migrate -f 2>/dev/null; do sleep 3; done
      ```
      Output ends with `IDENTICAL` → remove the pod:
      ```sh
      kubectl delete pod -n nextcloud pvc-migrate
      ```
- [ ] Copy and verify `nextcloud-nextcloud-data` → `nextcloud-data-encrypted-pvc`:
      ```sh
      kubectl apply -n nextcloud -f - <<'EOF'
      apiVersion: v1
      kind: Pod
      metadata:
        name: pvc-migrate
      spec:
        restartPolicy: Never
        securityContext:
          seccompProfile: { type: RuntimeDefault }
        containers:
          - name: migrate
            image: busybox:1.38.0
            command:
              - sh
              - -c
              - |
                set -e
                cp -a /src/. /dst/
                sync
                for d in src dst; do
                  (cd /$d && find . -type f -exec md5sum {} + | sort -k2) > /tmp/$d.sum
                  echo "$d: $(wc -l < /tmp/$d.sum) files, $(find /$d -type d | wc -l) dirs, $(find /$d -type l | wc -l) symlinks"
                done
                diff /tmp/src.sum /tmp/dst.sum && echo "IDENTICAL"
            volumeMounts:
              - { name: src, mountPath: /src }
              - { name: dst, mountPath: /dst }
        volumes:
          - name: src
            persistentVolumeClaim: { claimName: nextcloud-nextcloud-data }
          - name: dst
            persistentVolumeClaim: { claimName: nextcloud-data-encrypted-pvc }
      EOF
      until kubectl logs -n nextcloud pvc-migrate -f 2>/dev/null; do sleep 3; done
      ```
      Output ends with `IDENTICAL` → remove the pod:
      ```sh
      kubectl delete pod -n nextcloud pvc-migrate
      ```
- [ ] **Commit 2:** in `cluster/homelab/nextcloud/nextcloud.nix`, replace the `persistence` block with:
      ```nix
              persistence = {
                enabled = true;
                existingClaim = "nextcloud-encrypted-pvc";
                nextcloudData = {
                  enabled = true;
                  existingClaim = "nextcloud-data-encrypted-pvc";
                };
              };
      ```
      ```sh
      git add cluster/homelab/nextcloud/nextcloud.nix
      git commit -s -m "cluster: migrate nextcloud pvcs to encrypted"
      git push
      ```
- [ ] Wait for homelab, then resume ArgoCD (chart stops rendering its own PVCs, ArgoCD prunes them):
      ```sh
      argocd app set apps --sync-policy automated --auto-prune --self-heal
      argocd app sync apps
      argocd app sync nextcloud
      argocd app get nextcloud | grep -i "sync policy"
      kubectl rollout status deploy/nextcloud -n nextcloud --timeout=10m
      ```
- [ ] Unsuspend cron (if ArgoCD did not already) and turn maintenance mode off:
      ```sh
      for cj in $(kubectl get cronjob -n nextcloud -o name); do
        kubectl patch -n nextcloud $cj -p '{"spec":{"suspend":false}}'
      done
      kubectl exec -n nextcloud deploy/nextcloud -c nextcloud -- su -s /bin/sh www-data -c "php /var/www/html/occ maintenance:mode --off"
      ```
- [ ] Verify:
      ```sh
      kubectl get pvc -n nextcloud -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,STATUS:.status.phase
      kubectl exec -n nextcloud deploy/nextcloud -c nextcloud -- su -s /bin/sh www-data -c "php /var/www/html/occ files:scan --all"
      ```
      Only encrypted classes, scan finishes without errors. Login works, files open.

## 7. rustdesk

**Caution:** `rustdesk-server-pvc` holds the server key pair (`id_ed25519*`). Recreating it generates a new key
and every client needs the new public key. To keep the key, run the optional copy step below.

- [ ] Pause ArgoCD and stop rustdesk:
      ```sh
      argocd app set apps --sync-policy none
      argocd app set rustdesk --sync-policy none
      kubectl scale sts -n rustdesk rustdesk --replicas=0
      kubectl wait pod/rustdesk-0 -n rustdesk --for=delete --timeout=5m
      ```
- [ ] Optional, keep the server key: save it locally before deleting the PVC:
      ```sh
      kubectl apply -n rustdesk -f - <<'EOF'
      apiVersion: v1
      kind: Pod
      metadata:
        name: key-backup
      spec:
        restartPolicy: Never
        securityContext:
          seccompProfile: { type: RuntimeDefault }
        containers:
          - name: backup
            image: busybox:1.38.0
            command: ["sleep", "3600"]
            volumeMounts:
              - { name: data, mountPath: /data }
        volumes:
          - name: data
            persistentVolumeClaim: { claimName: rustdesk-server-pvc }
      EOF
      kubectl wait pod/key-backup -n rustdesk --for=condition=Ready --timeout=5m
      kubectl exec -n rustdesk key-backup -- ls -la /data
      kubectl cp rustdesk/key-backup:/data/id_ed25519 ./id_ed25519
      kubectl cp rustdesk/key-backup:/data/id_ed25519.pub ./id_ed25519.pub
      kubectl delete pod -n rustdesk key-backup
      ```
- [ ] Delete both not-backed-up PVCs:
      ```sh
      kubectl delete pvc -n rustdesk rustdesk-server-pvc rustdesk-relay-pvc
      ```
- [ ] **Commit:** in `cluster/homelab/rustdesk.nix`, in both PVC blocks:
      `storageClassName: "longhorn-nobackup"` → `storageClassName: "longhorn-encrypted-nobackup"`
      ```sh
      git add cluster/homelab/rustdesk.nix
      git commit -s -m "cluster: migrate rustdesk pvcs to encrypted"
      git push
      ```
- [ ] Wait for homelab, then resume ArgoCD:
      ```sh
      argocd app set apps --sync-policy automated --auto-prune --self-heal
      argocd app sync apps
      argocd app sync rustdesk
      argocd app get rustdesk | grep -i "sync policy"
      kubectl wait pod/rustdesk-0 -n rustdesk --for=condition=Ready --timeout=5m
      ```
- [ ] Optional, restore the saved server key:
      ```sh
      kubectl cp ./id_ed25519 rustdesk/rustdesk-0:/root/id_ed25519 -c rustdesk-server
      kubectl cp ./id_ed25519.pub rustdesk/rustdesk-0:/root/id_ed25519.pub -c rustdesk-server
      kubectl delete pod -n rustdesk rustdesk-0
      rm ./id_ed25519 ./id_ed25519.pub
      ```
- [ ] Verify:
      ```sh
      kubectl get pvc -n rustdesk -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,STATUS:.status.phase
      ```
      Clients connect (with the new public key if it was regenerated).

## 8. monitoring

### 8.1 Alertmanager (`longhorn`, 2 replicas, rotate one at a time; silences replicate from the peer)

- [ ] In `cluster/homelab/monitoring.nix`, in `alertmanagerSpec.storage.volumeClaimTemplate.spec`:
      `storageClassName = "longhorn";` → `storageClassName = "longhorn-encrypted";`
      ```sh
      git add cluster/homelab/monitoring.nix
      git commit -s -m "cluster: alertmanager on encrypted storage"
      git push
      ```
      Wait for homelab, then:
      ```sh
      argocd app sync monitoring
      kubectl get sts -n monitoring -o custom-columns=NAME:.metadata.name,SC:.spec.volumeClaimTemplates[*].spec.storageClassName
      ```
      The alertmanager StatefulSet must show `longhorn-encrypted` (the operator recreates it, wait a few seconds).
- [ ] Rotate replica 0:
      ```sh
      STS=$(kubectl get sts -n monitoring -o name | grep alertmanager | cut -d/ -f2)
      PVC=$(kubectl get pvc -n monitoring -o name | grep -- "-$STS-0$" | cut -d/ -f2)
      echo "deleting $PVC"
      kubectl delete pvc -n monitoring $PVC --wait=false
      kubectl delete pod -n monitoring $STS-0
      kubectl wait pod/$STS-0 -n monitoring --for=condition=Ready --timeout=10m
      ```
- [ ] Rotate replica 1:
      ```sh
      STS=$(kubectl get sts -n monitoring -o name | grep alertmanager | cut -d/ -f2)
      PVC=$(kubectl get pvc -n monitoring -o name | grep -- "-$STS-1$" | cut -d/ -f2)
      echo "deleting $PVC"
      kubectl delete pvc -n monitoring $PVC --wait=false
      kubectl delete pod -n monitoring $STS-1
      kubectl wait pod/$STS-1 -n monitoring --for=condition=Ready --timeout=10m
      ```

### 8.2 Prometheus (`longhorn-nobackup`, 2 replicas, TSDB of each replica starts empty)

- [ ] In `cluster/homelab/monitoring.nix`, in `prometheusSpec.storageSpec.volumeClaimTemplate.spec`:
      `storageClassName = "longhorn-nobackup";` → `storageClassName = "longhorn-encrypted-nobackup";`
      ```sh
      git add cluster/homelab/monitoring.nix
      git commit -s -m "cluster: prometheus on encrypted storage"
      git push
      ```
      Wait for homelab, then:
      ```sh
      argocd app sync monitoring
      kubectl get sts -n monitoring -o custom-columns=NAME:.metadata.name,SC:.spec.volumeClaimTemplates[*].spec.storageClassName
      ```
      The prometheus StatefulSet must show `longhorn-encrypted-nobackup`.
- [ ] Rotate replica 0:
      ```sh
      STS=$(kubectl get sts -n monitoring -o name | grep prometheus-kube | cut -d/ -f2)
      PVC=$(kubectl get pvc -n monitoring -o name | grep -- "-$STS-0$" | cut -d/ -f2)
      echo "deleting $PVC"
      kubectl delete pvc -n monitoring $PVC --wait=false
      kubectl delete pod -n monitoring $STS-0
      kubectl wait pod/$STS-0 -n monitoring --for=condition=Ready --timeout=10m
      ```
- [ ] Rotate replica 1:
      ```sh
      STS=$(kubectl get sts -n monitoring -o name | grep prometheus-kube | cut -d/ -f2)
      PVC=$(kubectl get pvc -n monitoring -o name | grep -- "-$STS-1$" | cut -d/ -f2)
      echo "deleting $PVC"
      kubectl delete pvc -n monitoring $PVC --wait=false
      kubectl delete pod -n monitoring $STS-1
      kubectl wait pod/$STS-1 -n monitoring --for=condition=Ready --timeout=10m
      ```
- [ ] Verify:
      ```sh
      kubectl get pvc -n monitoring -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,STATUS:.status.phase
      ```
      Only encrypted classes, Grafana dashboards show new data.

## 9. Final check before cleanup

- [ ] No PVC left on an old class (only the header line may be printed):
      ```sh
      kubectl get pvc -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,SC:.spec.storageClassName \
        | grep -v -- '-encrypted'
      ```
- [ ] ArgoCD auto-sync is on everywhere:
      ```sh
      argocd app list | awk '{print $1, $7}' | column -t     # SYNCPOLICY must be Auto-Prune for every app
      ```
- [ ] Every encrypted volume with backup has at least one completed backup (Longhorn UI → Backup). Trigger one
      manually where missing (Longhorn UI → Volume → Create Backup).

## 10. Cleanup: remove all unencrypted code, volumes and backups

- [ ] **Code:** no references to the old classes are left (must print nothing except `storage.nix`):
      ```sh
      grep -rn '"longhorn"\|longhorn-nobackup' cluster/
      ```
      In `cluster/homelab/storage.nix`:
      - delete the `longhorn-nobackup = { ... };` storage class
      - replace the longhorn helm `persistence = { ... };` block with:
        ```nix
                persistence.defaultClass = false;
        ```
      - add to `longhorn-encrypted`, below `metadata.name = "longhorn-encrypted";`:
        ```nix
                  metadata.annotations."storageclass.kubernetes.io/is-default-class" = "true";
        ```
      ```sh
      git add cluster/homelab/storage.nix
      git commit -s -m "cluster: drop unencrypted longhorn storage classes"
      git push
      ```
      Wait for homelab, then:
      ```sh
      argocd app sync storage
      kubectl delete sc longhorn-nobackup --ignore-not-found
      kubectl get sc
      ```
      Only `longhorn-encrypted` is marked `(default)`. `longhorn` itself stays (managed by the chart), unused.
- [ ] **Old PVs and Longhorn volumes** (left behind by `Retain`). List them first, all must be `Released`:
      ```sh
      kubectl get pv -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,STATUS:.status.phase,CLAIM:.spec.claimRef.namespace/.spec.claimRef.name \
        | grep -v -- '-encrypted'
      ```
      Delete every `Released` PV on an old class together with its Longhorn volume (replicas and snapshots go
      with it):
      ```sh
      for pv in $(kubectl get pv -o jsonpath='{range .items[?(@.status.phase=="Released")]}{.metadata.name}{" "}{.spec.storageClassName}{"\n"}{end}' \
        | grep -v -- '-encrypted' | awk '{print $1}'); do
        echo "deleting $pv"
        kubectl delete pv $pv
        kubectl -n longhorn-system delete volumes.longhorn.io $pv --ignore-not-found
      done
      ```
      Longhorn volumes without any PV (detached orphans) are listed by:
      ```sh
      comm -13 <(kubectl get pv -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort) \
               <(kubectl -n longhorn-system get volumes.longhorn.io -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort)
      ```
      Delete each listed volume after checking it in the Longhorn UI:
      `kubectl -n longhorn-system delete volumes.longhorn.io <name>`.
- [ ] **Old backups:** backup volumes whose Longhorn volume no longer exists belong to the old volumes:
      ```sh
      kubectl -n longhorn-system get backupvolumes.longhorn.io \
        -o custom-columns=NAME:.metadata.name,VOLUME:.spec.volumeName,LAST:.status.lastBackupAt
      kubectl -n longhorn-system get volumes.longhorn.io -o custom-columns=NAME:.metadata.name
      ```
      Delete every backup volume whose `VOLUME` (or `NAME`, on older Longhorn versions) is not in the second list,
      in the Longhorn UI → Backup, or with:
      `kubectl -n longhorn-system delete backupvolumes.longhorn.io <name>`.
      Afterwards the storage box holds only backups of encrypted volumes.
- [ ] Delete this file:
      ```sh
      git rm TODO.md
      git commit -s -m "cluster: finish longhorn encryption migration"
      git push
      ```
