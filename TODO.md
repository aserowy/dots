# Tasks

## Rule

When analysing the brainpool, build concrete todos which are self contained and do not rely on prework or definitions. Write them into this todo.md with a header and the required tasks.

## Brainpool

- [ ] HPA collabora, gotenberg, tika, imaginary
- [ ] check if HA is possible for paperless, and other workloads
- [ ] netpol (flavor cilium) with helm chart

## mTLS between workloads with Cilium ztunnel

Goal: mutual TLS (SPIFFE workload identities) for pod-to-pod TCP traffic. Cilium 1.20 provides this natively via `encryption.type = "ztunnel"` (Istio ambient ztunnel as per-node L4 proxy, beta). Its predecessor, SPIRE-based `authentication.mutual`, is deprecated and already gone from the pinned chart (1.20.5). Config lives in `cluster/homelab/cilium.nix`. Docs: https://docs.cilium.io/en/v1.20/security/network/encryption-ztunnel/

Properties to keep in mind:
- ztunnel replaces WireGuard/IPsec: the chart renders only one `encryption.type`, so WireGuard is not enabled
- enrollment is per namespace via label `io.cilium/mtls-enabled=true`, not per pod
- traffic is only mTLS'd when source and destination are both enrolled (same-node traffic too); enrolled <-> non-enrolled traffic has to be tested
- TCP only: UDP stays plaintext (adguard DNS, rustdesk UDP ports)
- host-network pods cannot be enrolled

Tasks:
- [x] Enable ztunnel in `cluster/homelab/cilium.nix`: `encryption = { enabled = true; type = "ztunnel"; ztunnel.ca.type = "internal"; };` (Cilium's built-in CA; no SPIRE server needed)
- [ ] Create `cilium-ztunnel-secrets` (keys `bootstrap-private.key`, `bootstrap-root.crt`, `ca-private.key`, `ca-root.crt`, generated with the script from the Cilium ztunnel docs) as SopsSecret `cluster/homelab/cilium-secrets.sops.yaml`; already referenced in `cluster/homelab/cilium.nix`. Without it the cilium agent and ztunnel pods fail to mount the secret
- [ ] After the SopsSecret is synced, delete the manually created `cilium-ztunnel-secrets` so the sops operator recreates and owns it
- [ ] Deploy: ArgoCD syncs ztunnel and the namespace labels together. Afterwards check `kubectl -n kube-system get ds ztunnel-cilium` is ready on all nodes and `cilium-dbg status` is healthy; restart pods in enrolled namespaces so they get enrolled
- [ ] Smoke test each enrolled app: reachable through HAProxy, CNPG database connections work, Prometheus scraping works, kubelet probes pass, adguard DNS (TCP+UDP) answers
- [ ] Verify mTLS: ztunnel logs/admin config dump show SPIFFE identities for enrolled pods (`kubectl -n kube-system port-forward <ztunnel-pod> 15000` then `curl localhost:15000/config_dump`; the image is distroless), and Hubble shows the flows going via ztunnel (port 15008, HBONE)
- [ ] If something breaks due to enrolled <-> non-enrolled traffic, remove the label from that namespace (or enroll its peer) and redeploy
- [ ] Enrollment label `io.cilium/mtls-enabled` prepared but commented out per application on its namespace (L4 CiliumNetworkPolicies only see HBONE port 15008 and drop application traffic): `adguard`, `cnpg-system`, `haproxy`, `homeassistant`, `immich`, `mealie`, `monitoring`, `nextcloud`, `paperless`, `rustdesk`
- [x] Not enrolled: `kube-system`, `longhorn-system` (CNI/host network/iSCSI), `argocd` (keep GitOps recovery independent of ztunnel), `certificates`, `devices`, `kyverno`, `secrets` (talk almost only to the kube API server and serve admission webhooks; risk without mTLS gain)
- [x] Removed legacy TCP `4250`/`4251` from `systems/shared/homelab.nix`; rebuild homelab nodes whenever convenient (not required for mTLS)
- [ ] Once everything is enrolled and stable, enforce it: add Cilium network policies that only allow traffic between enrolled namespaces (ties into the brainpool item "netpol (flavor cilium)")
- [ ] Fallback if ztunnel beta turns out unusable: Istio ambient mode (GA, same ztunnel data plane, needs istiod + istio-cni and Cilium settings `cni.exclusive = false`, `socketLB.hostNamespaceOnly = true`)
