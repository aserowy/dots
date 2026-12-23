let
  commonSchemaVersion = "5.2.1";
in
{
  repo = "oci://ghcr.io/immich-app/immich-charts";
  chart = "immich";
  version = "0.14.0";
  chartHash = "sha256-+3CgspyHhIQqZsoSpYGa4M0M5psZWqTcXN1M7vzn6DU=";

  vendoredCommonSchema = {
    remoteBaseUrl = "https://raw.githubusercontent.com/bjw-s-labs/helm-charts/common-${commonSchemaVersion}/charts/library/common";
    source = {
      owner = "bjw-s-labs";
      repo = "helm-charts";
      rev = "common-${commonSchemaVersion}";
      hash = "sha256-JViFIRGYXUYtpqCSBxDUIB9cuM4DhRHdf4tFl08OztM=";
    };
  };
}
