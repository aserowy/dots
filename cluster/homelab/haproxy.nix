{ charts, ... }:
let
  namespace = "haproxy";
in
{
  applications.haproxy = {
    inherit namespace;

    createNamespace = true;

    # NOTE: enroll namespace into cilium ztunnel mtls
    # resources.namespaces.${namespace}.metadata.labels."io.cilium/mtls-enabled" = "true";

    helm.releases.kubernetes-ingress = {
      chart = charts.haproxytech.kubernetes-ingress;

      values = {
        controller.defaultTLSSecret.secret = "default-tls-certificate";

        controller.service = {
          labels = {
            "cilium/ippool" = "haproxy";
            "cilium/l2" = "announce";
          };
          type = "LoadBalancer";
        };
      };
    };

    resources.certificates.default-tls-certificate.spec = {
      secretName = "default-tls-certificate";
      issuerRef = {
        name = "azure-acme-issuer";
        kind = "ClusterIssuer";
      };
      duration = "2160h";
      renewBefore = "720h";
      dnsNames = [
        "anderwerse.de"
        "*.anderwerse.de"
      ];
    };

    resources.ciliumClusterwideNetworkPolicies.haproxy = {
      apiVersion = "cilium.io/v2";
      kind = "CiliumClusterwideNetworkPolicy";
      metadata = {
        inherit namespace;
      };
      spec = {
        endpointSelector = {
          matchLabels = {
            "io.kubernetes.pod.namespace" = "haproxy";
            "app.kubernetes.io/name" = "kubernetes-ingress";
          };
        };
        ingress = [
          {
            fromEntities = [ "host" ];
            toPorts = [
              {
                ports = [
                  {
                    port = "1042";
                    protocol = "TCP";
                  }
                ];
              }
            ];
          }
          # NOTE: combining fromEndpoints and fromEntities is not supported
          {
            fromEntities = [ "world" ];
            toPorts = [
              {
                ports = [
                  {
                    port = "8443";
                    protocol = "TCP";
                  }
                ];
              }
            ];
          }
          {
            fromEndpoints = [
              { matchLabels."haproxy/ingress" = "allow"; }
            ];
            toPorts = [
              {
                ports = [
                  {
                    port = "8443";
                    protocol = "TCP";
                  }
                ];
              }
            ];
          }
        ];
        egress = [
          {
            toEntities = [ "kube-apiserver" ];
            toPorts = [
              {
                ports = [
                  {
                    port = "6443";
                    protocol = "TCP";
                  }
                ];
              }
            ];
          }
          {
            toEndpoints = [
              { matchLabels."app.kubernetes.io/component" = "app"; }
              { matchLabels."haproxy/egress" = "allow"; }
            ];
          }
        ];
      };
    };
  };
}
