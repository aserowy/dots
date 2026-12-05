{ lib, ... }:
let
  namespace = "adguard";

  # NOTE: resolvers are pinned in the cilium egress rule, thus only plain IPv4 is supported
  upstreamDns = [ "1.1.1.1" ];
  localPtrUpstreams = [ "192.168.178.1" ];

  filterHostCidrs = {
    "adguardteam.github.io" = [ "185.199.108.0/22" ];
  };

  filters = [
    {
      name = "AdGuard DNS filter";
      url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt";
    }
    {
      name = "HaGeZi's Pro Blocklist";
      url = "https://adguardteam.github.io/HostlistsRegistry/assets/filter_48.txt";
    }
  ];

  config =
    builtins.replaceStrings
      [ "@UPSTREAM_DNS@" "@LOCAL_PTR_UPSTREAMS@" "@FILTERS@" ]
      [
        (builtins.toJSON upstreamDns)
        (builtins.toJSON localPtrUpstreams)
        (builtins.toJSON (
          lib.imap1 (
            id: filter:
            filter
            // {
              inherit id;
              enabled = true;
            }
          ) filters
        ))
      ]
      (builtins.readFile ./adguard-config.yaml);

  filterCidrs = lib.unique (
    lib.concatMap (
      filter:
      let
        match = builtins.match "https://([^/:]+)(/.*)?" filter.url;
        host = builtins.head match;
      in
      if match == null then
        throw "adguard: filter url '${filter.url}' must be https to derive cilium egress rules"
      else if !(filterHostCidrs ? ${host}) then
        throw "adguard: filter host '${host}' is missing in filterHostCidrs"
      else
        filterHostCidrs.${host}
    ) filters
  );

  upstreamCidrs = lib.unique (
    map (
      ip:
      if builtins.match "[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+" ip != null then
        "${ip}/32"
      else
        throw "adguard: upstream '${ip}' must be a plain IPv4 address to derive cilium egress rules"
    ) (upstreamDns ++ localPtrUpstreams)
  );

  copyConfigContainer = {
    name = "copy-base-config";
    image = "busybox:1.38.0"; # docker/busybox@semver-coerced
    command = [
      "/bin/sh"
      "-c"
      ''
        cp -v /tmp/adguardhome.yaml /opt/adguardhome/conf/AdGuardHome.yaml
        cat /tmp/users.yaml >> /opt/adguardhome/conf/AdGuardHome.yaml
      ''
    ];
    securityContext = {
      allowPrivilegeEscalation = false;
      readOnlyRootFilesystem = true;
      capabilities.drop = [ "ALL" ];
    };
    volumeMounts = [
      {
        name = "config";
        mountPath = "/tmp/adguardhome.yaml";
        subPath = "adguardhome.yaml";
      }
      {
        name = "users";
        mountPath = "/tmp/users.yaml";
        subPath = "users.yaml";
      }
      {
        name = "config-folder";
        mountPath = "/opt/adguardhome/conf";
      }
    ];
  };

  adguardContainer = {
    name = "adguard";
    image = "docker.io/adguard/adguardhome:v1.0.1"; # docker/adguard/adguardhome@semver
    securityContext = {
      allowPrivilegeEscalation = false;
      readOnlyRootFilesystem = true;
    };
    ports = [
      {
        name = "dns-tcp";
        containerPort = 53;
        protocol = "TCP";
      }
      {
        name = "dns-udp";
        containerPort = 53;
        protocol = "UDP";
      }
      {
        name = "dhcp";
        containerPort = 67;
        protocol = "UDP";
      }
      {
        name = "http";
        containerPort = 3000;
        protocol = "TCP";
      }
    ];
    resources.requests = {
      cpu = "300m";
      memory = "500Mi";
    };
    readinessProbe = {
      tcpSocket.port = 53;
      periodSeconds = 5;
    };
    lifecycle.preStop.exec.command = [
      "sleep"
      "5"
    ];
    volumeMounts = [
      {
        name = "config-folder";
        mountPath = "/opt/adguardhome/conf";
      }
      {
        name = "work-folder";
        mountPath = "/opt/adguardhome/work";
      }
    ];
  };

  podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
    {
      labelSelector.matchLabels."app.kubernetes.io/name" = "adguard";
      topologyKey = "kubernetes.io/hostname";
    }
  ];

  volumes = claimName: [
    {
      name = "config";
      configMap = {
        name = "adguard-cm";
      };
    }
    {
      name = "users";
      secret = {
        secretName = "adguard-users";
      };
    }
    {
      name = "config-folder";
      emptyDir = { };
    }
    {
      name = "work-folder";
      persistentVolumeClaim = {
        inherit claimName;
      };
    }
  ];
in
{
  applications.adguard = {
    inherit namespace;
    createNamespace = true;

    yamls = [
      (builtins.readFile ./adguard-secrets.sops.yaml)

      ''
        apiVersion: v1
        kind: PersistentVolumeClaim
        metadata:
          name: adguard-work-v2-encrypted-pvc
        spec:
          storageClassName: "longhorn-encrypted"
          accessModes:
            - ReadWriteOnce
          resources:
            requests:
              storage: 1Gi
      ''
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
    ];

    resources = {
      # NOTE: enroll namespace into cilium ztunnel mtls
      # namespaces.${namespace}.metadata.labels."io.cilium/mtls-enabled" = "true";

      statefulSets = {
        adguard-primary = {
          apiVersion = "apps/v1";
          metadata = {
            inherit namespace;
            name = "adguard-primary";
            annotations."argocd.argoproj.io/sync-wave" = "1";
          };
          spec = {
            replicas = 1;
            selector.matchLabels = {
              "app.kubernetes.io/name" = "adguard";
              "app.kubernetes.io/instance" = "adguard-primary";
            };
            template = {
              metadata.labels = {
                "app.kubernetes.io/name" = "adguard";
                "app.kubernetes.io/instance" = "adguard-primary";
                "app.kubernetes.io/component" = "app";
              };
              spec = {
                securityContext.seccompProfile.type = "RuntimeDefault";
                affinity = { inherit podAntiAffinity; };
                initContainers = [ copyConfigContainer ];
                containers = [ adguardContainer ];
                volumes = volumes "adguard-work-v2-encrypted-pvc";
              };
            };
          };
        };

        adguard-secondary = {
          apiVersion = "apps/v1";
          metadata = {
            inherit namespace;
            name = "adguard-secondary";
          };
          spec = {
            replicas = 1;
            selector.matchLabels = {
              "app.kubernetes.io/name" = "adguard";
              "app.kubernetes.io/instance" = "adguard-secondary";
            };
            template = {
              metadata.labels = {
                "app.kubernetes.io/name" = "adguard";
                "app.kubernetes.io/instance" = "adguard-secondary";
                "app.kubernetes.io/component" = "app";
              };
              spec = {
                securityContext.seccompProfile.type = "RuntimeDefault";
                affinity = { inherit podAntiAffinity; };
                initContainers = [ copyConfigContainer ];
                containers = [ adguardContainer ];
                volumes = volumes "adguard-secondary-work-encrypted-pvc";
              };
            };
          };
        };
      };

      configMaps.adguard-cm = {
        metadata = {
          inherit namespace;
          name = "adguard-cm";
        };
        data."adguardhome.yaml" = config;
      };

      services = {
        adguard-dashboard = {
          metadata = {
            inherit namespace;
            name = "adguard-dashboard";
          };
          spec = {
            selector."app.kubernetes.io/instance" = "adguard-primary";
            ports = [
              {
                name = "http";
                protocol = "TCP";
                port = 3000;
              }
            ];
          };
        };

        adguard-dns = {
          metadata = {
            inherit namespace;
            name = "adguard-dns";
            labels = {
              "cilium/ippool" = "dns";
              "cilium/l2" = "announce";
            };
          };
          spec = {
            type = "LoadBalancer";
            selector."app.kubernetes.io/name" = "adguard";
            ports = [
              {
                name = "dns-tcp";
                protocol = "TCP";
                port = 53;
              }
              {
                name = "dns-udp";
                protocol = "UDP";
                port = 53;
              }
              {
                name = "dhcp";
                protocol = "UDP";
                port = 67;
              }
            ];
          };
        };
      };

      podDisruptionBudgets.adguard = {
        metadata = {
          inherit namespace;
        };
        spec = {
          minAvailable = 1;
          selector.matchLabels."app.kubernetes.io/name" = "adguard";
        };
      };

      ingresses.adguard = {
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
              hosts = [ "adguard.anderwerse.de" ];
              secretName = "adguard-tls";
            }
          ];
          rules = [
            {
              host = "adguard.anderwerse.de";
              http.paths = [
                {
                  pathType = "Prefix";
                  path = "/";
                  backend.service = {
                    name = "adguard-dashboard";
                    port.number = 3000;
                  };
                }
              ];
            }
          ];
        };
      };

      ciliumNetworkPolicies.adguard = {
        apiVersion = "cilium.io/v2";
        kind = "CiliumNetworkPolicy";
        metadata = {
          inherit namespace;
        };
        spec = {
          endpointSelector.matchLabels."app.kubernetes.io/name" = "adguard";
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
                      port = "3000";
                      protocol = "TCP";
                    }
                  ];
                }
              ];
            }
            {
              fromEntities = [ "world" ];
              toPorts = [
                {
                  ports = [
                    {
                      port = "53";
                      protocol = "TCP";
                    }
                    {
                      port = "53";
                      protocol = "UDP";
                    }
                    {
                      port = "67";
                      protocol = "UDP";
                    }
                  ];
                }
              ];
            }
          ];
          egress = [
            {
              toCIDR = upstreamCidrs;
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
              toCIDR = filterCidrs;
              toPorts = [
                {
                  ports = [
                    {
                      port = "443";
                      protocol = "TCP";
                    }
                  ];
                }
              ];
            }
          ];
        };
      };
    };
  };
}
