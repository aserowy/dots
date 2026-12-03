# Longhorn encryption migration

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
