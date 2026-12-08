#!/bin/bash

set -eou pipefail
umask 0022

# Defaults
BLDR_ORIGIN=${BLDR_ORIGIN:="habitat"}

# Resolve paths relative to this script's location (not $PWD) so
# check_envfile works regardless of the caller's current directory.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

check_envfile() {
  if [ -f "${SCRIPT_DIR}/../bldr.env" ]; then
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/../bldr.env"
  elif [ -f /vagrant/bldr.env ]; then
    # shellcheck disable=SC1091
    source /vagrant/bldr.env
  else
    echo "ERROR: bldr.env file is missing!"
    exit 1
  fi
}

sudo() {
  if [[ $EUID = 0 ]]; then
    # Already root: no privilege escalation needed, and calling sudo here is
    # both unnecessary and would fail on systems without sudo installed.
    "$@"
    return
  fi

  # Newer sudo defaults (e.g. Ubuntu 26.04) no longer support "-E", and many
  # sudoers configs disable the SETENV tag, which is what `sudo VAR=val cmd`
  # relies on. We also must not pass secrets like HAB_AUTH_TOKEN as `sudo`/
  # command arguments, since argv is visible to other local users via `ps`.
  # Instead, write the variables to a temp file that only the owner (and
  # root) can read, have the root-side shell source it, delete it, and then
  # exec the real command. This forwards everything scripts/hab-sup.service.sh
  # needs (proxy settings, HAB_BLDR_URL/PEER_ARG), not just the auth token and
  # license.
  local -a forward_vars=()
  local var
  for var in HAB_AUTH_TOKEN HAB_LICENSE HAB_BLDR_URL HAB_BLDR_PEER_ARG \
    HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy \
    SSL_CERT_FILE; do
    if [[ -n "${!var:-}" ]]; then
      forward_vars+=("$var")
    fi
  done

  if [[ ${#forward_vars[@]} -eq 0 ]]; then
    command sudo "$@"
    return
  fi

  local envfile status
  envfile="$(mktemp)"
  chmod 600 "$envfile"
  for var in "${forward_vars[@]}"; do
    printf '%s=%q\n' "$var" "${!var}"
  done >"$envfile"

  command sudo bash -c '
    set -a
    # shellcheck disable=SC1090
    source "$1"
    rm -f "$1"
    shift
    exec "$@"
  ' _ "$envfile" "$@"
  status=$?
  rm -f "$envfile"
  return $status
}

user_toml_warn() {
  if [ -f "/hab/svc/$1/user.toml" ]; then
    mv "/hab/svc/$1/user.toml" "/hab/svc/$1/user.toml.bak"
    echo "WARNING: Previous user.toml exists in deprecated location. All user.toml"
    echo "files should be deposited into the path /hab/user/$1/config/user.toml."
    echo "Deprecated user.toml has been renamed user.toml.bak."
  fi
}

# In order to upgrade PostgreSQL via the install hook we need to be have both
# the version of PostgreSQL that we are upgrading from and the one that we are
# upgrading are available. The plan file of the version being initially
# installed or upgraded to ensures that the PostgreSQL version is available.
# However, when upgrading we need to execute hab pkg install for the previous
# version to ensure that it is available. Running hab pkg install requires root
# privileges and we cannot sudo inside the install hook because we are running
# as the hab user because the hab user isn't allowed to elevate its privileges.
install_previous_postgresql_version() {
  local -r pg_version_file='/hab/svc/builder-datastore/data/PG_VERSION'
  if [[ -f $pg_version_file ]]; then
    local -r installed_pg_ident="core/postgresql$(cat $pg_version_file | sed 's/\.//')"
    if ! hab pkg install "$installed_pg_ident"; then
      echo "Failed installing $installed_pg_ident, trying again on stable channel"
      hab pkg install "$installed_pg_ident" --channel stable
    fi
  fi
}

init_datastore() {
  install_previous_postgresql_version
  user_toml_warn builder-datastore
  mkdir -p /hab/user/builder-datastore/config
  cat <<-EOT >/hab/user/builder-datastore/config/user.toml
		max_locks_per_transaction = 128

		[superuser]
		name = 'hab'
		password = 'hab'
	EOT
}

configure() {
  export PGPASSWORD PGUSER
  if [ "${PG_EXT_ENABLED:-false}" = "true" ]; then
    PGUSER=${PG_USER:-hab}
    PGPASSWORD=${PG_PASSWORD:-hab}
  else
    PGUSER="hab"
    PGPASSWORD=""
  fi

  export ANALYTICS_ENABLED=${ANALYTICS_ENABLED:="false"}
  export ANALYTICS_COMPANY_ID
  export ANALYTICS_COMPANY_NAME
  export ANALYTICS_WRITE_KEY

  if [ "$ANALYTICS_ENABLED" = "true" ]; then
    ANALYTICS_WRITE_KEY=${ANALYTICS_WRITE_KEY:="NAwVPW04CeESMW3vtyqjJZmVMNBSQ1K1"}
    ANALYTICS_COMPANY_ID=${ANALYTICS_COMPANY_ID:="builder-on-prem"}
  else
    ANALYTICS_WRITE_KEY=""
    ANALYTICS_COMPANY_ID=""
    ANALYTICS_COMPANY_NAME=""
  fi

  export LOAD_BALANCED="false"
  if [ "${HAB_BLDR_PEER_ARG:-}" != "" ]; then
    LOAD_BALANCED="true"
  fi

  mkdir -p /hab/user/builder-api/config
  local artifact_endpoint artifact_key artifact_secret artifact_bucket
  if [ "${S3_ENABLED:-false}" = "true" ]; then
    export S3_BACKEND="aws"
    artifact_endpoint=$S3_REGION
    artifact_key=$S3_ACCESS_KEY
    artifact_secret=$S3_SECRET_KEY
    artifact_bucket=$S3_BUCKET
  else
    export S3_BACKEND="seaweedfs"
    artifact_endpoint=${SEAWEEDFS_ENDPOINT:-http://localhost:${SEAWEEDFS_PORT:-9001}}
    artifact_key=${SEAWEEDFS_ACCESS_KEY:-$MINIO_ACCESS_KEY}
    artifact_secret=${SEAWEEDFS_SECRET_KEY:-$MINIO_SECRET_KEY}
    artifact_bucket=${SEAWEEDFS_BUCKET_NAME:-$MINIO_BUCKET}
  fi
  if [ "${ARTIFACTORY_ENABLED:-false}" = "true" ]; then
    FEATURES_ENABLED="ARTIFACTORY"
  else
    FEATURES_ENABLED=""
    ARTIFACTORY_API_URL="http://localhost:8081"
    ARTIFACTORY_API_KEY="none"
    ARTIFACTORY_REPO="habitat-builder-artifact-store"
  fi
  PG_HOST=${POSTGRES_HOST:-localhost}
  PG_PORT=${POSTGRES_PORT:-5432}
  user_toml_warn builder-api
  cat <<-EOT >/hab/user/builder-api/config/user.toml
		log_level="error,tokio_core=error,tokio_reactor=error,zmq=error,hyper=error"
		jobsrv_enabled = false

		[http]
		handler_count = 10

		[api]
		features_enabled = "$FEATURES_ENABLED"
		targets = ["x86_64-linux", "x86_64-linux-kernel2", "x86_64-windows"]

		[depot]
		jobsrv_enabled = false

		[oauth]
		provider = "$OAUTH_PROVIDER"
		userinfo_url = "$OAUTH_USERINFO_URL"
		token_url = "$OAUTH_TOKEN_URL"
		redirect_url = "$OAUTH_REDIRECT_URL"
		client_id = "$OAUTH_CLIENT_ID"
		client_secret = "$OAUTH_CLIENT_SECRET"

		[s3]
		backend = "$S3_BACKEND"
		key_id = "$artifact_key"
		secret_key = "$artifact_secret"
		endpoint = "$artifact_endpoint"
		bucket_name = "$artifact_bucket"

		[artifactory]
		api_url = "$ARTIFACTORY_API_URL"
		api_key = "$ARTIFACTORY_API_KEY"
		repo = "$ARTIFACTORY_REPO"

		[memcache]
		ttl = 15

		[datastore]
		user = "$PGUSER"
		password = "$PGPASSWORD"
		connection_timeout_sec = 5
		host = "$PG_HOST"
		port = $PG_PORT
		ssl_mode = "prefer"
	EOT

  if [ "${OAUTH_PROVIDER}" = "chef-automate" ]; then
    ALLOW_OAUTH_ORIGIN="allow_oauth_origin = \"https://$(echo "$OAUTH_USERINFO_URL" | awk -F[/:] '{print $4}')\""
  else
    ALLOW_OAUTH_ORIGIN=""
  fi
  user_toml_warn builder-api-proxy
  mkdir -p /hab/user/builder-api-proxy/config
  cat <<-EOT >/hab/user/builder-api-proxy/config/user.toml
		log_level="info"
		enable_builder = false
		app_url = "${APP_URL}"
		load_balanced = ${LOAD_BALANCED}

		[oauth]
		provider = "$OAUTH_PROVIDER"
		client_id = "$OAUTH_CLIENT_ID"
		authorize_url = "$OAUTH_AUTHORIZE_URL"
		redirect_url = "$OAUTH_REDIRECT_URL"
		signup_url = "$OAUTH_SIGNUP_URL"

		[nginx]
		max_body_size = "2048m"
		proxy_send_timeout = 180
		proxy_read_timeout = 180
		enable_gzip = true
		enable_caching = true
		limit_req_zone_unknown = "\$limit_unknown zone=unknown:10m rate=30r/s"
		limit_req_unknown      = "burst=90 nodelay"
		limit_req_zone_known   = "\$http_x_forwarded_for zone=known:10m rate=30r/s"
		limit_req_known        = "burst=90 nodelay"
		$ALLOW_OAUTH_ORIGIN

		[http]
		keepalive_timeout = "180s"

		[server]
		listen_tls = $APP_SSL_ENABLED

		[analytics]
		enabled = $ANALYTICS_ENABLED
		company_id = "$ANALYTICS_COMPANY_ID"
		company_name = "$ANALYTICS_COMPANY_NAME"
		write_key = "$ANALYTICS_WRITE_KEY"
	EOT
}

start_api() {
  sudo hab svc load "${BLDR_ORIGIN}/builder-api" --bind memcached:builder-memcached.default --channel "${BLDR_CHANNEL}" --force
}

start_api_proxy() {
  sudo hab svc load "${BLDR_ORIGIN}/builder-api-proxy" --bind http:builder-api.default --channel "${BLDR_CHANNEL}" --force
}

start_datastore() {
  sudo hab svc load "${BLDR_DATASTORE_ORIGIN:=$BLDR_ORIGIN}/builder-datastore" --channel "${BLDR_DATASTORE_CHANNEL:=$BLDR_CHANNEL}" --force
}

start_minio() {
  sudo hab svc load "${BLDR_MINIO_ORIGIN:=$BLDR_ORIGIN}/builder-minio" --channel "${BLDR_MINIO_CHANNEL:=$BLDR_CHANNEL}" --force
}

storage_toml_string() {
  printf '%s' "$1" | sudo hab pkg exec core/jq-static jq -Rs .
}

read_legacy_minio_bucket() {
  local minio_user_config=/hab/user/builder-minio/config/user.toml source_bucket="" line
  if [[ ! -f "$minio_user_config" && -f /hab/svc/builder-minio/user.toml ]]; then
    minio_user_config=/hab/svc/builder-minio/user.toml
  fi
  if [[ ! -r "$minio_user_config" ]]; then
    echo "ERROR: Cannot read the legacy MinIO user.toml to determine its bucket" >&2; return 1
  fi
  local bucket_pattern="^[[:space:]]*bucket_name[[:space:]]*=[[:space:]]*(\"([a-zA-Z0-9._-]+)\"|'([a-zA-Z0-9._-]+)')[[:space:]]*(#.*)?$"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*\[ ]]; then break; fi
    if [[ "$line" =~ $bucket_pattern ]]; then
      source_bucket=${BASH_REMATCH[2]}${BASH_REMATCH[3]}
      break
    fi
  done <"$minio_user_config"
  if [[ -z "$source_bucket" || "$source_bucket" == "." || "$source_bucket" == ".." ]]; then
    echo "ERROR: Legacy MinIO user.toml has no valid root bucket_name setting" >&2; return 1
  fi
  printf '%s\n' "$source_bucket"
}

stop_storage_service() {
  local name=$1 pid="" attempt
  if [[ -f "/hab/sup/default/specs/$name.spec" ]]; then
    if [[ -f "/hab/svc/$name/PID" ]]; then pid=$(cat "/hab/svc/$name/PID"); fi
    local origin=$BLDR_ORIGIN
    if [[ "$name" == builder-seaweedfs ]]; then origin=${BLDR_SEAWEEDFS_ORIGIN:-$BLDR_ORIGIN}; fi
    if [[ "$name" == builder-minio ]]; then origin=${BLDR_MINIO_ORIGIN:-$BLDR_ORIGIN}; fi
    sudo hab svc stop "$origin/$name"
    for ((attempt = 0; attempt < 60; attempt++)); do
      if [[ -z "$pid" ]] || ! kill -0 "$pid" 2>/dev/null; then return; fi
      sleep 1
    done
    echo "ERROR: $name did not stop; refusing to migrate with active writers." >&2
    return 1
  fi
}

start_artifact_storage() {
  local ident="${BLDR_SEAWEEDFS_ORIGIN:-$BLDR_ORIGIN}/builder-seaweedfs"
  local channel=${BLDR_SEAWEEDFS_CHANNEL:-$BLDR_CHANNEL}
  local config attempt package_path completed_before="" legacy_bucket=""
  local destination_bucket=${SEAWEEDFS_BUCKET_NAME:-$MINIO_BUCKET}
  local state=/hab/svc/builder-seaweedfs/var/migration
  sudo hab pkg install core/jq-static
  stop_storage_service builder-api-proxy
  stop_storage_service builder-api
  stop_storage_service builder-seaweedfs
  # The SeaweedFS hook owns a temporary core/minio process on the retained data.
  stop_storage_service builder-minio

  config=$(mktemp)
  {
    printf 'bind_address = %s\n' "$(storage_toml_string "${SEAWEEDFS_BIND_ADDRESS:-127.0.0.1}")"
    printf 'bind_port = %s\n' "${SEAWEEDFS_PORT:-9001}"
    printf 'key_id = %s\n' "$(storage_toml_string "${SEAWEEDFS_ACCESS_KEY:-$MINIO_ACCESS_KEY}")"
    printf 'secret_key = %s\n' "$(storage_toml_string "${SEAWEEDFS_SECRET_KEY:-$MINIO_SECRET_KEY}")"
    printf 'bucket_name = %s\n' "$(storage_toml_string "$destination_bucket")"
  } >"$config"
  sudo mkdir -p "/hab/user/builder-seaweedfs/config"
  sudo install -o root -g hab -m 0640 "$config" "/hab/user/builder-seaweedfs/config/user.toml"
  rm -f "$config"

  if [[ -f "$state/complete.json" ]]; then completed_before=$(sha256sum <"$state/complete.json"); fi
  sudo hab pkg install "$ident" --channel "$channel"
  package_path=$(sudo hab pkg path "$ident")
  if [[ ! -f "$package_path/hooks/install" ]]; then
    echo "ERROR: Install a builder-seaweedfs release with the MinIO migration install hook. MinIO data retained." >&2
    return 1
  fi
  # A valid completion marker needs no legacy configuration. Otherwise discover
  # the source exactly as the install hook does, independently of MINIO_BUCKET.
  if [[ -d /hab/svc/builder-minio/data ]] &&
     ! sudo hab pkg exec core/jq-static jq -e --arg bucket "$destination_bucket" '
       .identity.destination_bucket == $bucket and
       .identity.legacy_data_path == "/hab/svc/builder-minio/data" and
       (.identity.source_bucket | type == "string" and length > 0) and
       (.objects | type == "number" and . >= 0 and . == floor)
     ' "$state/complete.json" >/dev/null 2>&1; then
    legacy_bucket=$(read_legacy_minio_bucket) || return 1
  fi
  # Package installation is the only migration entry point.
  sudo hab svc load "$ident" --channel "$channel" --force
  sudo hab svc start "$ident"
  for ((attempt = 0; attempt < 60; attempt++)); do
    if sudo hab pkg exec "$ident" bash -c '
      set -euo pipefail
      state=$1/svc/builder-seaweedfs/var/migration
      # PID is published for the runtime, after init completes. A responsive
      # temporary migration server alone must never permit API cutover.
      pid=$(cat "$1/svc/builder-seaweedfs/PID")
      [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || exit 1
      [[ ! -f "$state/in-progress.json" && ! -f "$state/failed" ]] || exit 1
      # Configuration is service-owned; read JSON without executing its scripts.
      service_config=$1/svc/builder-seaweedfs/config/service.json
      AWS_ACCESS_KEY_ID=$(jq -er ".key_id | strings | select(length > 0)" "$service_config")
      AWS_SECRET_ACCESS_KEY=$(jq -er ".secret_key | strings | select(length > 0)" "$service_config")
      export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
      export AWS_DEFAULT_REGION=us-east-1 AWS_EC2_METADATA_DISABLED=true AWS_PAGER=""
      export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_MAX_ATTEMPTS=1
      unset AWS_SESSION_TOKEN AWS_PROFILE AWS_DEFAULT_PROFILE AWS_ENDPOINT_URL AWS_ENDPOINT_URL_S3
      bucket_name=$(jq -er ".bucket_name | strings | select(length > 0)" "$service_config")
      address=$(jq -er ".bind_address | strings | select(length > 0)" "$service_config")
      port=$(jq -er ".bind_port | numbers | select(. > 0 and . < 65536 and . == floor)" "$service_config")
      case "$address" in
        0.0.0.0) address=127.0.0.1 ;;
        ::) address="[::1]" ;;
        *:*) address="[$address]" ;;
      esac
      s3api() {
        aws --endpoint-url "http://$address:$port" --cli-connect-timeout 2 --cli-read-timeout 5 s3api "$@"
      }
      s3api head-bucket --bucket "$bucket_name" >/dev/null
      # An already-successful install hook can be skipped by Habitat. Never cut
      # over an existing legacy artifact bucket to an empty destination without
      # valid completion evidence; use a new package release to run migration.
      if [[ -n "$3" && -d "$1/svc/builder-minio/data/$3" ]]; then
        objects=$(s3api list-objects-v2 --bucket "$bucket_name" --max-keys 1 --no-paginate)
        jq -e ".Contents | length > 0" <<<"$objects" >/dev/null || exit 1
      fi
      # Only read the historical manifest when this upgrade actually copied data.
      if [[ -f "$state/complete.json" ]] && [[ $(sha256sum <"$state/complete.json") != "$2" ]]; then
        manifest=$state/source-manifest.json
        [[ -f "$manifest" ]] || exit 1
        if [[ $(jq length "$manifest") != 0 ]]; then
          key=$(jq -r ".[0].Key" "$manifest")
          s3api get-object --bucket "$bucket_name" --key "$key" /dev/null >/dev/null
        fi
      fi
    ' _ "/hab" "$completed_before" "$legacy_bucket" >/dev/null 2>&1; then break; fi
    sleep 2
  done
  if ((attempt == 60)); then
    echo "ERROR: SeaweedFS is not ready or migration evidence is missing. Keep Builder stopped; MinIO data retained. Check install/migration logs; a previously successful hook needs a new package release." >&2
    return 1
  fi
  if [[ -f "/hab/sup/default/specs/builder-minio.spec" ]]; then
    sudo hab svc unload "${BLDR_MINIO_ORIGIN:-$BLDR_ORIGIN}/builder-minio"
  fi
}

start_memcached() {
  sudo hab svc load "${BLDR_ORIGIN}/builder-memcached" --channel "${BLDR_CHANNEL}" --force
}

generate_bldr_keys() {
  mapfile -t keys < <(find /hab/cache/keys -name "bldr-*.pub")

  if [ "${#keys[@]}" -gt 0 ]; then
    KEY_NAME=$(echo "${keys[0]}" | grep -Po "bldr-\\d+")
    echo "Re-using existing builder key: $KEY_NAME"
  else
    KEY_NAME=$(hab user key generate bldr | grep -Po "bldr-\\d+")
    echo "Generated new builder key: $KEY_NAME"
  fi

  hab file upload "builder-api.default" "$(date +%s)" "/hab/cache/keys/${KEY_NAME}.pub"
  hab file upload "builder-api.default" "$(date +%s)" "/hab/cache/keys/${KEY_NAME}.box.key"
}

upload_ssl_certificate() {
  if [ "${APP_SSL_ENABLED}" = "true" ]; then
    echo "SSL enabled - uploading certificate files"
    if ! [ -f "../ssl-certificate.crt" ] || ! [ -f "../ssl-certificate.key" ]; then
      pwd
      echo "ERROR: Certificate file(s) not found!"
      exit 1
    fi
    hab file upload "builder-api-proxy.default" "$(date +%s)" "../ssl-certificate.crt"
    hab file upload "builder-api-proxy.default" "$(date +%s)" "../ssl-certificate.key"
  fi
}

start_init() {
  echo
  echo "Starting Habitat Supervisor"
  create_users
  sudo systemctl start hab-sup
  sleep 2
}

start_frontend() {
  echo
  echo "Starting Builder Frontend Services"
  start_memcached
  start_api
  start_api_proxy
  # Reloading existing specs preserves desired=down from migration/retry.
  sudo hab svc start "${BLDR_ORIGIN}/builder-api"
  sudo hab svc start "${BLDR_ORIGIN}/builder-api-proxy"
}

set_pg_password() {
  while [ ! -f /hab/svc/builder-datastore/config/pwfile ]; do
    sleep 2
  done
  local pg_pass
  pg_pass=$(cat /hab/svc/builder-datastore/config/pwfile)
  cat <<-EOT >pg_pass.toml
		[datastore]
		password = "$pg_pass"
	EOT
  hab config apply builder-api.default "$(date +%s)" pg_pass.toml
}

start_builder() {
  echo
  echo "Starting Builder Services"
  if [ "${PG_EXT_ENABLED:-false}" = "false" ]; then
    init_datastore
    start_datastore
    set_pg_password
  fi
  if [ "${ARTIFACTORY_ENABLED:-false}" = "false" ] && [ "${S3_ENABLED:-false}" = "false" ]; then
    start_artifact_storage
  fi
  configure
  start_frontend
  sleep 2
  generate_bldr_keys
  upload_ssl_certificate
}

install_frontend() {
  #Check if api and datastore services are already configures or installed.
  if sudo hab svc status habitat/builder-api >/dev/null 2>/dev/null; then
    echo "ERROR: ${BLDR_ORIGIN}/builder-api is already running on this node!"
    echo "This script is only intended to be run on nodes that do not already"
    echo "have builder-api installed or configured. This process could be"
    echo "data destructive if performed on a pre-existing builder api node."
    echo
    echo "To proceed, unload ${BLDR_ORIGIN}/builder-api and its svc directory."
    return
  fi

  if sudo hab svc status habitat/builder-datastore >/dev/null 2>/dev/null; then
    echo "ERROR: ${BLDR_ORIGIN}/builder-datastore is running on this node!"
    echo "This script is only intended to be run on nodes that do not already"
    echo "have builder services installed, --install-frontend should not be used "
    echo "on a node running habitat/builder-datastore"
    echo
    return
  fi

  start_init
  configure
  start_frontend
  sleep 4

  local key_retry=0
  while ! ls /hab/svc/builder-api/files/*.pub &>/dev/null; do
    if [ $key_retry -eq 5 ]; then
      echo "builder key never showed up on ring...generating."
      generate_bldr_keys
      upload_ssl_certificate
      break
    fi
    echo "waiting for builder key..."
    key_retry=$((++key_retry))
    sleep 5
  done
}

install_postgresql() {
  #Check if externally hosted PostgreSQL is enabled
  if [ "${PG_EXT_ENABLED:-false}" = "true" ]; then
    echo "ERROR: --install-postgresql can not be used if you are using"
    echo "externally hosted PostgreSQL(RDS, Azure Database for PostgreSql etc)."
    echo "Set PG_EXT_ENABLED=false to fix this error."
    echo
    return
  fi

  start_init
  init_datastore
  start_datastore
  set_pg_password
  configure
  sleep 4
}

install_minio() {
  #Check if using S3 or Artifactory directly
  if [ "${S3_ENABLED:-false}" = "true" ] || [ "${ARTIFACTORY_ENABLED:-false}" = "true" ]; then
    echo "ERROR: --install-minio can not be used if you are using S3 or Artifactory directly."
    echo "Set S3_ENABLED=false and ARTIFACTORY_ENABLED=false to fix this error."
    echo
    return
  fi

  start_init
  start_artifact_storage
  sleep 4
}

install_tar() {
  hab pkg path core/tar >/dev/null 2>&1 || hab pkg install core/tar -b
}

Help() {
  # Display Help
  cat <<-EOF
		Habitat Builder Service Provisioning Script
		The default action, when no argument are passed, is to provision a node with Frontend and Backend services.

		Syntax: $0 <SUBCOMMAND>

		options:

		  -h, --help            Print this Help.

		  --install-frontend    Provision a Frontend/API only.

		  --install-postgresql  Provision the datastore only.

		  --install-seaweedfs   Provision artifact storage, migrating existing MinIO data.
		  --install-minio       Alias for --install-seaweedfs.

	EOF
}

create_users() {
  if command -v useradd >/dev/null; then
    sudo useradd --system --no-create-home hab || true
  else
    sudo adduser --system hab || true
  fi
  if command -v groupadd >/dev/null; then
    sudo groupadd --system hab || true
  else
    sudo addgroup --system hab || true
  fi
}

install_options() {
  if [ "${FRONTEND_INSTALL:-0}" = 1 ]; then
    if [[ "${POSTGRESQL_INSTALL:-0}" = 1 || "${MINIO_INSTALL:-0}" = 1 ]]; then
      echo "ERROR: --install-frontend can not not be used along with -install-postgresql or --install-minio "
      echo
      exit 1
    else
      install_frontend
    fi
  else
    if [ "${POSTGRESQL_INSTALL:-0}" = 1 ]; then
      install_postgresql
    fi
    if [ "${MINIO_INSTALL:-0}" = 1 ]; then
      install_minio
    fi
  fi
}

# Handle --help/-h before requiring bldr.env so the help text is available
# even when the env file hasn't been set up yet.
for arg in "$@"; do
  if [ "$arg" == "--help" ] || [ "$arg" == "-h" ]; then
    Help
    exit 0
  fi
done

check_envfile
if [ "$#" -eq 0 ]; then
  start_init
  start_builder
else
  for arg in "$@"; do
    if [ "$arg" == "--install-frontend" ]; then
      export FRONTEND_INSTALL=1
    elif [ "$arg" == "--install-postgresql" ]; then
      export POSTGRESQL_INSTALL=1
    elif [[ "$arg" == "--install-minio" || "$arg" == "--install-seaweedfs" ]]; then
      export MINIO_INSTALL=1
    else
      echo "ERROR: Invalid argument provided"
      echo "Use -h or --help to view the available options."
      exit 1
    fi
  done
  install_options
fi
