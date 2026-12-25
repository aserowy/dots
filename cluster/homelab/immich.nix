{ charts, ... }:
let
  namespace = "immich";
in
{
  applications.immich = {
    inherit namespace;
    createNamespace = true;

    yamls = [
      (builtins.readFile ./immich-secrets.sops.yaml)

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
              storage: 120Gi
      ''
    ];

    helm.releases.immich = {
      chart = charts.immich-app.immich;

      values = {
        server.controllers.main.containers.main.env = {
          DB_HOSTNAME.value = "immich-pg18-rw.immich.svc.cluster.local";
          DB_DATABASE_NAME.value = "immich";

          DB_USERNAME.valueFrom = {
            secretKeyRef = {
              name = "database";
              key = "user";
            };
          };
          DB_PASSWORD.valueFrom = {
            secretKeyRef = {
              name = "database";
              key = "password";
            };
          };
        };

        immich.persistence.library.existingClaim = "immich-library-encrypted-pvc";

        valkey = {
          enabled = true;
          persistence.data = {
            type = "persistentVolumeClaim";
            size = "1Gi";
            accessMode = "ReadWriteOnce";
            storageClass = "longhorn-encrypted-nobackup";
          };
        };

        machine-learning = {
          enabled = true;
          controllers.main = {
            # NOTE: omit replicas from the deployment, the hpa owns the replica count
            replicas = null;
            # NOTE: ml is cpu bound, a second pod on the same node adds no throughput
            pod.topologySpreadConstraints = [
              {
                maxSkew = 1;
                topologyKey = "kubernetes.io/hostname";
                whenUnsatisfiable = "DoNotSchedule";
                labelSelector.matchLabels = {
                  "app.kubernetes.io/instance" = "immich";
                  "app.kubernetes.io/name" = "machine-learning";
                };
              }
            ];
            containers.main.resources.requests = {
              cpu = "500m";
              memory = "2Gi";
            };
          };
          # NOTE: immich-server reuses keep-alive connections, balance per request to reach scaled pods
          service.main.annotations = {
            "service.cilium.io/lb-l7" = "enabled";
            "service.cilium.io/lb-l7-algorithm" = "least_request";
          };
          persistence.cache = {
            type = "persistentVolumeClaim";
            size = "10Gi";
            accessMode = "ReadWriteMany";
            storageClass = "longhorn-encrypted-nobackup";
          };
        };
      };
    };

    resources = {
      # NOTE: enroll namespace into cilium ztunnel mtls
      # namespaces.${namespace}.metadata.labels."io.cilium/mtls-enabled" = "true";

      # Allow HAProxy's egress policy to select the Immich server as a backend.
      deployments.immich-server.spec.template.metadata.labels."haproxy/egress" = "allow";

      horizontalPodAutoscalers.immich-machine-learning = {
        apiVersion = "autoscaling/v2";
        metadata = {
          inherit namespace;
        };
        spec = {
          scaleTargetRef = {
            apiVersion = "apps/v1";
            kind = "Deployment";
            name = "immich-machine-learning";
          };
          minReplicas = 1;
          maxReplicas = 2;
          metrics = [
            {
              type = "Resource";
              resource = {
                name = "cpu";
                target = {
                  type = "Utilization";
                  averageUtilization = 80;
                };
              };
            }
          ];
          # NOTE: model loading is slow, avoid flapping
          behavior.scaleDown.stabilizationWindowSeconds = 600;
        };
      };

      clusters.immich-pg18 = {
        spec = {
          instances = 2;
          imageCatalogRef = {
            apiGroup = "postgresql.cnpg.io";
            kind = "ClusterImageCatalog";
            name = "trixie";
            major = 18;
          };

          storage = {
            size = "2Gi";
            storageClass = "longhorn-encrypted";
          };

          bootstrap.initdb = {
            owner = "immich";
            database = "immich";
            secret.name = "immich-pg";
          };

          postgresql = {
            shared_preload_libraries = [ "vchord.so" ];
            extensions = [
              {
                name = "vchord";
                image.reference = "ghcr.io/tensorchord/vchord-scratch:pg18-v1.1.1";
                dynamic_library_path = [
                  "/usr/lib/postgresql/18/lib"
                ];
                extension_control_path = [
                  "/usr/share/postgresql/18/"
                ];
              }
            ];
          };

          resources.requests = {
            cpu = "150m";
            memory = "400Mi";
          };

          managed.services.disabledDefaultServices = [
            "ro"
            "r"
          ];
        };
      };

      databases.immich = {
        spec = {
          name = "immich";
          owner = "immich";
          cluster.name = "immich-pg18";
          extensions = [
            {
              name = "vector";
              ensure = "present";
            }
            {
              name = "vchord";
              ensure = "present";
            }
            {
              name = "cube";
              ensure = "present";
            }
            {
              name = "earthdistance";
              ensure = "present";
            }
          ];
        };
      };

      ingresses.immich = {
        metadata = {
          inherit namespace;
          annotations."cert-manager.io/cluster-issuer" = "azure-acme-issuer";
        };
        spec = {
          ingressClassName = "haproxy";
          tls = [
            {
              hosts = [ "immich.anderwerse.de" ];
              secretName = "immich-tls";
            }
          ];
          rules = [
            {
              host = "immich.anderwerse.de";
              http.paths = [
                {
                  pathType = "Prefix";
                  path = "/";
                  backend.service = {
                    name = "immich-server";
                    port.number = 2283;
                  };
                }
              ];
            }
          ];
        };
      };
    };
  };
}
