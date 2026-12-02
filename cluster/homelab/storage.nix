{ charts, ... }:
let
  namespace = "longhorn-system";
  nixosPath = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/run/wrappers/bin:/nix/var/nix/profiles/default/bin:/run/current-system/sw/bin";
in
{
  applications.storage = {
    inherit namespace;

    createNamespace = true;

    helm.releases.longhorn = {
      chart = charts.longhorn.longhorn;

      values = {
        defaultBackupStore = {
          backupTarget = "cifs://u727322-sub1.your-storagebox.de/u727322-sub1?cifsOptions=seal,vers=3.1.1,soft";
          backupTargetCredentialSecret = "longhorn-cifs-secret";
          pollInterval = "3600";
        };

        defaultSettings = {
          backupConcurrentLimit = "1";
          concurrentAutomaticEngineUpgradePerNodeLimit = "1";
          concurrentReplicaRebuildPerNodeLimit = "2";
          replicaAutoBalance = "best-effort";
          storageOverProvisioningPercentage = "75";
        };

        persistence = {
          # NOTE: better performance and less strain on network
          defaultClassReplicaCount = 2;
          reclaimPolicy = "Retain";
          recurringJobSelector = {
            enable = true;
            jobList = "[{\"name\":\"backup\",\"isGroup\":true}]";
          };
        };

        # NOTE: must be disabled for helm deployments inside argo cd
        preUpgradeChecker.jobEnabled = false;
      };
    };

    resources = {
      # NOTE: patch longhorn ui deployment to enable labeled ingress in HAProxy
      deployments.longhorn-ui.spec.template.metadata.labels."haproxy/egress" = "allow";

      ingresses.longhorn = {
        metadata = {
          inherit namespace;
          annotations = {
            "cert-manager.io/cluster-issuer" = "azure-acme-issuer";
          };
        };
        spec = {
          ingressClassName = "haproxy";
          tls = [
            {
              hosts = [ "longhorn.cluster.anderwerse.de" ];
              secretName = "longhorn-tls";
            }
          ];
          rules = [
            {
              host = "longhorn.cluster.anderwerse.de";
              http.paths = [
                {
                  pathType = "Prefix";
                  path = "/";
                  backend.service = {
                    name = "longhorn-frontend";
                    port.number = 80;
                  };
                }
              ];
            }
          ];
        };
      };

      ciliumNetworkPolicies.longhorn-ui = {
        apiVersion = "cilium.io/v2";
        kind = "CiliumNetworkPolicy";
        metadata = {
          inherit namespace;
        };
        spec = {
          endpointSelector = {
            matchLabels = {
              "app" = "longhorn-ui";
            };
          };
          ingress = [
            {
              fromEndpoints = [
                {
                  matchLabels = {
                    "io.kubernetes.pod.namespace" = "haproxy";
                    "app.kubernetes.io/name" = "kubernetes-ingress";
                  };
                }
              ];
              toPorts = [
                {
                  ports = [
                    {
                      port = "8000";
                      protocol = "TCP";
                    }
                  ];
                }
              ];
            }
          ];
          egress = [
            {
              toEndpoints = [
                {
                  matchLabels = {
                    "io.kubernetes.pod.namespace" = "kube-system";
                    "k8s-app" = "kube-dns";
                  };
                }
              ];
              toPorts = [
                {
                  ports = [
                    {
                      port = "53";
                      protocol = "UDP";
                    }
                  ];
                }
              ];
            }
            {
              toEndpoints = [
                {
                  matchLabels = {
                    "app" = "longhorn-manager";
                  };
                }
              ];
              toPorts = [
                {
                  ports = [
                    {
                      port = "9500";
                      protocol = "TCP";
                    }
                  ];
                }
              ];
            }
          ];
        };
      };

      storageClasses = {
        longhorn-encrypted = {
          metadata.name = "longhorn-encrypted";
          provisioner = "driver.longhorn.io";
          allowVolumeExpansion = true;
          reclaimPolicy = "Retain";
          parameters = {
            dataEngine = "v1";
            dataLocality = "best-effort";
            disableRevisionCounter = "true";
            encrypted = "true";
            fromBackup = "";
            fsType = "ext4";
            numberOfReplicas = "2";
            recurringJobSelector = "[{\"name\":\"backup\",\"isGroup\":true}]";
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

        longhorn-encrypted-nobackup = {
          metadata.name = "longhorn-encrypted-nobackup";
          provisioner = "driver.longhorn.io";
          allowVolumeExpansion = true;
          reclaimPolicy = "Retain";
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

        longhorn-nobackup = {
          metadata.name = "longhorn-nobackup";
          provisioner = "driver.longhorn.io";
          allowVolumeExpansion = true;
          parameters = {
            dataEngine = "v1";
            dataLocality = "disabled";
            disableRevisionCounter = "true";
            fromBackup = "";
            fsType = "ext4";
            numberOfReplicas = "2";
            staleReplicaTimeout = "30";
            unmapMarkSnapChainRemoved = "ignored";
          };
        };
      };
    };

    yamls = [
      (builtins.readFile ./storage-secrets.sops.yaml)

      # NOTE: backup
      ''
        apiVersion: longhorn.io/v1beta2
        kind: RecurringJob
        metadata:
          name: longhorn-volume-snapshot
          namespace: longhorn-system
        spec:
          name: longhorn-volume-snapshot
          task: snapshot
          concurrency: 1
          cron: 0 0 * * *
          retain: 4
          groups:
          - backup
      ''
      ''
        apiVersion: longhorn.io/v1beta2
        kind: RecurringJob
        metadata:
          name: longhorn-volume-backup
          namespace: longhorn-system
        spec:
          name: longhorn-volume-backup
          task: backup
          concurrency: 1
          cron: 0 3 * * 2,5
          retain: 8
          parameters:
            full-backup-interval: "4"
          groups:
            - backup
      ''
      ''
        apiVersion: longhorn.io/v1beta2
        kind: RecurringJob
        metadata:
          name: longhorn-system-backup
          namespace: longhorn-system
        spec:
          name: longhorn-system-backup
          task: system-backup
          concurrency: 1
          cron: 0 3 * * 5
          retain: 1
          parameters:
            volume-backup-policy: disabled
      ''

      # NOTE: cleaning resources
      ''
        apiVersion: longhorn.io/v1beta2
        kind: RecurringJob
        metadata:
          name: longhorn-filesystem-trim
          namespace: longhorn-system
        spec:
          name: longhorn-filesystem-trim
          task: filesystem-trim
          concurrency: 1
          cron: 0 0 * * *
          groups:
            - default
            - backup
      ''
      ''
        apiVersion: longhorn.io/v1beta2
        kind: RecurringJob
        metadata:
          name: longhorn-snapshot-cleanup
          namespace: longhorn-system
        spec:
          name: longhorn-snapshot-cleanup
          task: snapshot-cleanup
          concurrency: 1
          cron: 0 0 * * *
          groups:
            - backup
      ''

      # NOTE: patching path to enable longhorn on nixos
      ''
        apiVersion: v1
        kind: ConfigMap
        metadata:
          name: longhorn-nixos-path
          namespace: longhorn-system
        data:
          PATH: ${nixosPath}
      ''
      ''
        apiVersion: policies.kyverno.io/v1
        kind: NamespacedMutatingPolicy
        metadata:
          name: longhorn-add-nixos-path
          namespace: longhorn-system
          annotations:
            policies.kyverno.io/title: Add NixOS PATH Environment Variable
            policies.kyverno.io/subject: Pod
            policies.kyverno.io/category: Other
            policies.kyverno.io/description: >-
              Longhorn invokes executables on the host system, and needs
              to be aware of the host systems PATH. This modifies all
              pods such that the PATH is explicitly set to support
              NixOS based systems.
        spec:
          matchConstraints:
            resourceRules:
              - apiGroups: [""]
                apiVersions: ["v1"]
                operations: ["CREATE"]
                resources: ["pods"]
          mutations:
            - patchType: ApplyConfiguration
              applyConfiguration:
                expression: >-
                  Object{
                    spec: Object.spec{
                      containers: object.spec.containers.map(c,
                        Object.spec.containers{name: c.name, env: [
                          Object.spec.containers.env{
                            name: "PATH",
                            value: "${nixosPath}"
                          }
                        ]}
                      ),
                      ?initContainers: has(object.spec.initContainers)
                        ? optional.of(object.spec.initContainers.map(c,
                            Object.spec.initContainers{name: c.name, env: [
                              Object.spec.initContainers.env{
                                name: "PATH",
                                value: "${nixosPath}"
                              }
                            ]}
                          ))
                        : optional.none()
                    }
                  }
      ''
    ];

    # NOTE: https://github.com/longhorn/longhorn/discussions/10786
    ignoreDifferences = {
      "engineimages.longhorn.io" = {
        group = "apiextensions.k8s.io";
        kind = "CustomResourceDefinition";
        jsonPointers = [ "/spec/preserveUnknownFields" ];
      };
      "engines.longhorn.io" = {
        group = "apiextensions.k8s.io";
        kind = "CustomResourceDefinition";
        jsonPointers = [ "/spec/preserveUnknownFields" ];
      };
      "instancemanagers.longhorn.io" = {
        group = "apiextensions.k8s.io";
        kind = "CustomResourceDefinition";
        jsonPointers = [ "/spec/preserveUnknownFields" ];
      };
      "nodes.longhorn.io" = {
        group = "apiextensions.k8s.io";
        kind = "CustomResourceDefinition";
        jsonPointers = [ "/spec/preserveUnknownFields" ];
      };
      "replicas.longhorn.io" = {
        group = "apiextensions.k8s.io";
        kind = "CustomResourceDefinition";
        jsonPointers = [ "/spec/preserveUnknownFields" ];
      };
      "settings.longhorn.io" = {
        group = "apiextensions.k8s.io";
        kind = "CustomResourceDefinition";
        jsonPointers = [ "/spec/preserveUnknownFields" ];
      };
      "volumes.longhorn.io" = {
        group = "apiextensions.k8s.io";
        kind = "CustomResourceDefinition";
        jsonPointers = [ "/spec/preserveUnknownFields" ];
      };
    };
  };
}
