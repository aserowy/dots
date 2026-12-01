{
  haumea,
  nix-kube-generators,
}:
{ pkgs }:
let
  kubernetesGeneratorLibrary = nix-kube-generators.lib { inherit pkgs; };

  vendorCommonSchema =
    downloadedChart: vendoredCommonSchema:
    let
      commonSchemaSource = pkgs.fetchFromGitHub vendoredCommonSchema.source;
      remoteSchemaDirectory = vendoredCommonSchema.remoteBaseUrl;
    in
    pkgs.runCommand "${downloadedChart.name}-with-local-schema" { } ''
      cp -R ${downloadedChart}/. "$out"
      chmod -R u+w "$out"

      # The packaged common chart excludes its supporting schemas. Restore the
      # complete, pinned schema tree so Helm can validate without network access.
      mkdir -p "$out/charts/common/schemas"
      cp -R ${commonSchemaSource}/charts/library/common/schemas/. "$out/charts/common/schemas/"
      cp ${commonSchemaSource}/charts/library/common/values.schema.json \
        "$out/charts/common/values.schema.json"

      # Preserve each schema's base URI semantics while redirecting references
      # from GitHub to the immutable patched chart in the Nix store. Upstream
      # tags do not always bump the version in their internal refs (e.g.
      # common-5.2.1 still points at common-5.2.0), so match any version.
      sed -i -E \
        's#https://raw\.githubusercontent\.com/${vendoredCommonSchema.source.owner}/${vendoredCommonSchema.source.repo}/common-[^/]+/charts/library/common#file://'"$out"'/charts/common#g' \
        "$out/charts/common"/*.json "$out/charts/common/schemas"/*.json

      if grep -rq 'https://raw.githubusercontent.com' "$out/charts/common"; then
        echo "remote schema references remain in vendored common chart" >&2
        exit 1
      fi

      substituteInPlace "$out/values.schema.json" \
        --replace-fail \
        '${remoteSchemaDirectory}/values.schema.json' \
        "file://$out/charts/common/values.schema.json"
    '';

  loadChart =
    { ... }:
    chartDefinitionPath:
    let
      chartDefinition = import chartDefinitionPath;
      helmDownloadArguments = builtins.removeAttrs chartDefinition [ "vendoredCommonSchema" ];
      downloadedChart = kubernetesGeneratorLibrary.downloadHelmChart helmDownloadArguments;
    in
    if chartDefinition ? vendoredCommonSchema then
      vendorCommonSchema downloadedChart chartDefinition.vendoredCommonSchema
    else
      downloadedChart;
in
haumea.lib.load {
  src = ./charts;
  loader = loadChart;
  transformer = haumea.lib.transformers.liftDefault;
}
