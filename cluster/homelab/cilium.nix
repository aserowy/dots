{ charts, ... }:
let
  namespace = "kube-system";
in
{
  applications.cilium = {
    inherit namespace;

    compareOptions.serverSideDiff = true;

    helm.releases.cilium = {
      chart = charts.cilium.cilium;

      values = {
        operator.replicas = 2;

        # NOTE: replicate k3s environment
        ipam.operator.clusterPoolIPv4PodCIDRList = [ "10.42.0.0/16" ];

        k8sServiceHost = "192.168.178.201";
        k8sServicePort = 6443;

        # NOTE: mtls between workloads via ztunnel, namespaces are enrolled with label io.cilium/mtls-enabled
        # Do not enroll namespaces by now: ztunnel encrypts traffic before it leaves the pod, so L4
        # CiliumNetworkPolicies only see the HBONE port 15008 and drop traffic to application ports.
        # All namespace labels are commented out until policies and ztunnel play together.
        encryption = {
          enabled = true;
          type = "ztunnel";
          ztunnel.ca.type = "internal";
        };

        kubeProxyReplacement = true;
        l2announcements.enabled = true;

        # NOTE: per request load balancing through envoy for services annotated with service.cilium.io/lb-l7,
        # socket lb pins keep-alive connections to the backend chosen at connect time
        loadBalancer.l7.backend = "envoy";
        policyEnforcementMode = "default";

        hubble = {
          relay.enabled = true;
          ui.enabled = true;
          tls.auto.method = "cronJob";
        };
      };
    };

    # NOTE: provides cilium-ztunnel-secrets (bootstrap and ca keys) for ztunnel encryption
    yamls = [
      (builtins.readFile ./cilium-secrets.sops.yaml)
    ];

    resources = {
      # NOTE: patch hubble ui deployment to enable labeled ingress in HAProxy
      deployments.hubble-ui.spec.template.metadata.labels."haproxy/egress" = "allow";

      ciliumL2AnnouncementPolicies.default.spec = {
        loadBalancerIPs = true;
        serviceSelector.matchLabels = {
          "cilium/l2" = "announce";
        };
        nodeSelector.matchExpressions = [
          {
            key = "node-role.kubernetes.io/control-plane";
            operator = "DoesNotExist";
          }
        ];
        interfaces = [
          "eno1"
          "enp0s25"
          "enp12s0"
        ];
      };

      ciliumLoadBalancerIPPools = {
        dns-loadbalancer-ippool.spec = {
          blocks = [ { cidr = "192.168.178.230/32"; } ];
          serviceSelector.matchLabels = {
            "cilium/ippool" = "dns";
          };
        };
        haproxy-loadbalancer-ippool.spec = {
          blocks = [ { cidr = "192.168.178.231/32"; } ];
          serviceSelector.matchLabels = {
            "cilium/ippool" = "haproxy";
          };
        };
        rustdesk-loadbalancer-ippool.spec = {
          blocks = [ { cidr = "192.168.178.232/32"; } ];
          serviceSelector.matchLabels = {
            "cilium/ippool" = "rustdesk";
          };
        };
      };

      ingresses.hubble = {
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
              hosts = [ "hubble.cluster.anderwerse.de" ];
              secretName = "hubble-tls";
            }
          ];
          rules = [
            {
              host = "hubble.cluster.anderwerse.de";
              http.paths = [
                {
                  pathType = "Prefix";
                  path = "/";
                  backend.service = {
                    name = "hubble-ui";
                    port.number = 80;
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
