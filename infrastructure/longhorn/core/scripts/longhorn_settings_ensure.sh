#!/usr/bin/env bash
set -euo pipefail

namespace="longhorn-system"

patch_setting() {
  local name="$1"
  local value="$2"

  kubectl -n "${namespace}" patch setting.longhorn.io "${name}" \
    --type=merge \
    -p "{\"value\":\"${value}\"}" >/dev/null
}

patch_setting default-engine-image "registry.bstein.dev/infra/longhorn-engine:v1.8.2"
patch_setting default-instance-manager-image "registry.bstein.dev/infra/longhorn-instance-manager:v1.8.2"
patch_setting default-backing-image-manager-image "registry.bstein.dev/infra/longhorn-backing-image-manager:v1.8.2"
patch_setting support-bundle-manager-image "registry.bstein.dev/infra/longhorn-support-bundle-kit:v0.0.56"
