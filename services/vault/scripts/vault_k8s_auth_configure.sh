#!/usr/bin/env sh
set -eu

log() { echo "[vault-k8s-auth] $*"; }

vault_cmd() {
  for attempt in 1 2 3 4 5 6; do
    set +e
    output="$(vault "$@" 2>&1)"
    status=$?
    set -e
    if [ "${status}" -eq 0 ]; then
      printf '%s' "${output}"
      return 0
    fi
    log "vault command failed; retrying (${attempt}/6)"
    sleep $((attempt * 2))
  done
  log "vault command failed; giving up"
  return 1
}

ensure_token() {
  if [ -n "${VAULT_TOKEN:-}" ]; then
    return
  fi
  role="${VAULT_K8S_ROLE:-vault}"
  jwt="$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)"
  if ! VAULT_TOKEN="$(vault_cmd write -field=token auth/kubernetes/login role="${role}" jwt="${jwt}")"; then
    log "kubernetes auth login failed; set VAULT_TOKEN or fix role ${role}"
    exit 1
  fi
  export VAULT_TOKEN
}

if ! status_json="$(vault_cmd status -format=json)"; then
  log "vault status failed; check VAULT_ADDR and VAULT_TOKEN"
  exit 1
fi

if ! printf '%s' "${status_json}" | grep -q '"initialized":[[:space:]]*true'; then
  log "vault not initialized; skipping"
  exit 0
fi

if printf '%s' "${status_json}" | grep -q '"sealed":[[:space:]]*true'; then
  log "vault sealed; skipping"
  exit 0
fi

ensure_token

k8s_host="https://${KUBERNETES_SERVICE_HOST}:443"
k8s_ca="$(cat /var/run/secrets/kubernetes.io/serviceaccount/ca.crt)"
k8s_token="$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)"
k8s_issuer="${VAULT_K8S_ISSUER:-}"
disable_iss_validation="${VAULT_K8S_DISABLE_ISS_VALIDATION:-true}"
role_ttl="${VAULT_K8S_ROLE_TTL:-1h}"
token_reviewer_jwt="${VAULT_K8S_TOKEN_REVIEWER_JWT:-}"

if [ -z "${token_reviewer_jwt}" ] && [ -n "${VAULT_K8S_TOKEN_REVIEWER_JWT_FILE:-}" ] && [ -r "${VAULT_K8S_TOKEN_REVIEWER_JWT_FILE}" ]; then
  token_reviewer_jwt="$(cat "${VAULT_K8S_TOKEN_REVIEWER_JWT_FILE}")"
fi
if [ -z "${token_reviewer_jwt}" ]; then
  token_reviewer_jwt="${k8s_token}"
fi

if ! vault_cmd auth list -format=json | grep -q '"kubernetes/"'; then
  log "enabling kubernetes auth"
  vault_cmd auth enable kubernetes
fi

ensure_default_policy_login() {
  default_policy="$(vault_cmd policy read default)"
  if printf '%s' "${default_policy}" | grep -q 'auth/kubernetes/login'; then
    return
  fi
  log "updating default policy to allow kubernetes login"
  default_policy="${default_policy}
path \"auth/kubernetes/login\" {
  capabilities = [\"create\", \"update\"]
}
"
  printf '%s\n' "${default_policy}" | vault_cmd policy write default -
}

log "configuring kubernetes auth"
if [ -n "${k8s_issuer}" ]; then
  vault_cmd write auth/kubernetes/config \
    token_reviewer_jwt="${token_reviewer_jwt}" \
    kubernetes_host="${k8s_host}" \
    kubernetes_ca_cert="${k8s_ca}" \
    issuer="${k8s_issuer}" \
    disable_iss_validation="${disable_iss_validation}"
else
  vault_cmd write auth/kubernetes/config \
    token_reviewer_jwt="${token_reviewer_jwt}" \
    kubernetes_host="${k8s_host}" \
    kubernetes_ca_cert="${k8s_ca}"
fi

ensure_default_policy_login

write_raw_policy() {
  name="$1"
  body="$2"
  log "writing policy ${name}"
  printf '%s\n' "${body}" | vault_cmd policy write "${name}" -
}

write_policy_and_role() {
  role="$1"
  namespace="$2"
  service_accounts="$3"
  read_paths="$4"
  write_paths="$5"
  audiences="${VAULT_K8S_BOUND_AUDIENCES:-}"

  policy_body=""
  for path in ${read_paths}; do
    policy_body="${policy_body}
path \"kv/data/atlas/${path}\" {
  capabilities = [\"read\"]
}
path \"kv/metadata/atlas/${path}\" {
  capabilities = [\"list\"]
}
"
  done
  for path in ${write_paths}; do
    policy_body="${policy_body}
path \"kv/data/atlas/${path}\" {
  capabilities = [\"create\", \"update\", \"read\"]
}
path \"kv/metadata/atlas/${path}\" {
  capabilities = [\"list\"]
}
"
  done
  if [ "${role}" = "maintenance" ]; then
    policy_body="${policy_body}
path \"sys/auth\" {
  capabilities = [\"read\"]
}
path \"sys/auth/*\" {
  capabilities = [\"create\", \"update\", \"read\", \"sudo\"]
}
path \"auth/kubernetes/*\" {
  capabilities = [\"create\", \"update\", \"read\"]
}
path \"auth/oidc/*\" {
  capabilities = [\"create\", \"update\", \"read\"]
}
path \"sys/policies/acl\" {
  capabilities = [\"list\"]
}
path \"sys/policies/acl/*\" {
  capabilities = [\"create\", \"update\", \"read\"]
}
"
  fi

  log "writing policy ${role}"
  printf '%s\n' "${policy_body}" | vault_cmd policy write "${role}" -

  log "writing role ${role}"
  if [ -n "${audiences}" ]; then
    vault_cmd write "auth/kubernetes/role/${role}" \
      bound_service_account_audiences="${audiences}" \
      bound_service_account_names="${service_accounts}" \
      bound_service_account_namespaces="${namespace}" \
      policies="${role}" \
      ttl="${role_ttl}"
    return
  fi
  vault_cmd write "auth/kubernetes/role/${role}" \
    bound_service_account_names="${service_accounts}" \
    bound_service_account_namespaces="${namespace}" \
    policies="${role}" \
    ttl="${role_ttl}"
}

vault_admin_policy='
path "sys/auth" {
  capabilities = ["read"]
}
path "sys/auth/*" {
  capabilities = ["create", "update", "delete", "sudo", "read"]
}
path "auth/kubernetes/*" {
  capabilities = ["create", "update", "read"]
}
path "auth/oidc/*" {
  capabilities = ["create", "update", "read"]
}
path "sys/policies/acl" {
  capabilities = ["list"]
}
path "sys/policies/acl/*" {
  capabilities = ["create", "update", "read"]
}
path "sys/internal/ui/mounts" {
  capabilities = ["read"]
}
path "sys/mounts" {
  capabilities = ["read"]
}
path "sys/mounts/auth/*" {
  capabilities = ["read", "update", "sudo"]
}
path "kv/data/atlas/vault/*" {
  capabilities = ["read"]
}
path "kv/metadata/atlas/vault/*" {
  capabilities = ["list"]
}
path "kv/data/*" {
  capabilities = ["create", "update", "read", "delete", "patch"]
}
path "kv/metadata" {
  capabilities = ["list"]
}
path "kv/metadata/*" {
  capabilities = ["read", "list", "delete"]
}
path "kv/data/atlas/shared/*" {
  capabilities = ["create", "update", "read", "patch"]
}
path "kv/metadata/atlas/shared/*" {
  capabilities = ["list"]
}
'

write_raw_policy "vault-admin" "${vault_admin_policy}"
dev_kv_policy='
path "kv/metadata" {
  capabilities = ["list"]
}
path "kv/metadata/atlas" {
  capabilities = ["list"]
}
path "kv/metadata/atlas/shared" {
  capabilities = ["list"]
}
path "kv/metadata/atlas/shared/*" {
  capabilities = ["list"]
}
path "kv/data/atlas/shared/*" {
  capabilities = ["read"]
}
'
write_raw_policy "dev-kv" "${dev_kv_policy}"
log "writing role vault-admin"
vault_cmd write "auth/kubernetes/role/vault-admin" \
  bound_service_account_names="vault-admin,ariadne" \
  bound_service_account_namespaces="vault,maintenance" \
  policies="vault-admin" \
  ttl="${role_ttl}"

write_policy_and_role "outline" "outline" "outline-vault" \
  "outline/* shared/postmark-relay" ""
write_policy_and_role "planka" "planka" "planka-vault" \
  "planka/* shared/postmark-relay" ""
write_policy_and_role "bstein-dev-home" "bstein-dev-home" "bstein-dev-home,bstein-dev-home-vault-sync" \
  "portal/* shared/chat-ai-keys-runtime shared/portal-e2e-client shared/postmark-relay mailu/mailu-initial-account-secret shared/harbor-pull" ""
write_policy_and_role "gitea" "gitea" "gitea-vault" \
  "gitea/*" ""
write_policy_and_role "vaultwarden" "vaultwarden" "vaultwarden-vault" \
  "vaultwarden/* mailu/mailu-initial-account-secret" ""
write_policy_and_role "sso" "sso" "sso-vault,sso-vault-sync,mas-secrets-ensure" \
  "sso/* portal/bstein-dev-home-keycloak-admin shared/keycloak-admin shared/portal-e2e-client shared/postmark-relay shared/harbor-pull" ""
write_policy_and_role "mailu-mailserver" "mailu-mailserver" "mailu-vault-sync" \
  "mailu/* shared/postmark-relay shared/harbor-pull" ""
write_policy_and_role "harbor" "harbor" "harbor-vault-sync" \
  "harbor/* shared/harbor-pull" ""
write_policy_and_role "nextcloud" "nextcloud" "nextcloud-vault" \
  "nextcloud/* shared/keycloak-admin shared/postmark-relay" ""
write_policy_and_role "comms" "comms" "comms-vault,atlasbot" \
  "comms/* shared/chat-ai-keys-runtime shared/harbor-pull" ""
write_policy_and_role "ai" "ai" "atlasbot" \
  "comms/* shared/chat-ai-keys-runtime shared/harbor-pull" ""
write_policy_and_role "jenkins" "jenkins" "jenkins,jenkins-vault-sync" \
  "jenkins/* shared/harbor-pull" ""
write_policy_and_role "monitoring" "monitoring" "monitoring-vault-sync" \
  "monitoring/* shared/postmark-relay shared/harbor-pull" ""
write_policy_and_role "logging" "logging" "logging-vault-sync" \
  "logging/* shared/harbor-pull" ""
write_policy_and_role "pegasus" "jellyfin" "pegasus-vault-sync" \
  "pegasus/* shared/harbor-pull" ""
write_policy_and_role "crypto" "crypto" "crypto-vault-sync" \
  "crypto/* shared/harbor-pull" ""
write_policy_and_role "health" "health" "health-vault-sync" \
  "health/*" ""
write_policy_and_role "maintenance" "maintenance" "ariadne,maintenance-vault-sync" \
  "maintenance/ariadne-db maintenance/soteria-restic portal/atlas-portal-db portal/bstein-dev-home-keycloak-admin mailu/mailu-db-secret mailu/mailu-initial-account-secret nextcloud/nextcloud-db nextcloud/nextcloud-admin health/wger-admin finance/firefly-secrets comms/mas-admin-client-runtime comms/atlasbot-credentials-runtime comms/synapse-db comms/synapse-admin vault/vault-oidc-config shared/harbor-pull" ""
write_policy_and_role "finance" "finance" "finance-vault" \
  "finance/* shared/postmark-relay" ""
write_policy_and_role "finance-secrets" "finance" "finance-secrets-ensure" \
  "" \
  "finance/*"
write_policy_and_role "longhorn" "longhorn-system" "longhorn-vault,longhorn-vault-sync" \
  "longhorn/* shared/harbor-pull" ""
write_policy_and_role "postgres" "postgres" "postgres-vault" \
  "postgres/postgres-db" ""
write_policy_and_role "vault" "vault" "vault" \
  "vault/*" ""

write_policy_and_role "sso-secrets" "sso" "mas-secrets-ensure" \
  "shared/keycloak-admin" \
  "harbor/harbor-oidc vault/vault-oidc-config comms/synapse-oidc logging/oauth2-proxy-logs-oidc finance/actual-oidc"
write_policy_and_role "crypto-secrets" "crypto" "crypto-secrets-ensure" \
  "" \
  "crypto/wallet-monero-temp-rpc-auth"
write_policy_and_role "comms-secrets" "comms" \
  "comms-secrets-ensure,mas-db-ensure,mas-admin-client-secret-writer,othrys-synapse-signingkey-job" \
  "" \
  "comms/turn-shared-secret comms/livekit-api comms/synapse-redis comms/synapse-macaroon comms/atlasbot-credentials-runtime comms/synapse-db comms/synapse-admin comms/synapse-registration comms/mas-db comms/mas-admin-client-runtime comms/mas-secrets-runtime comms/othrys-synapse-signingkey"
