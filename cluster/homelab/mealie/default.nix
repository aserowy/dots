{ ... }:
let
  application = "mealie";
  namespace = application;
in
{
  imports = [
    (import ./mealie.nix { inherit application namespace; })
  ];

  applications."${application}" = {
    inherit namespace;
    createNamespace = true;

    # NOTE: enroll namespace into cilium ztunnel mtls
    # resources.namespaces.${namespace}.metadata.labels."io.cilium/mtls-enabled" = "true";

    yamls = [
      (builtins.readFile ./mealie-secrets.sops.yaml)
    ];
  };
}
