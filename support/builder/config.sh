#!/bin/bash
set -euo pipefail

sleep 5

pwfile=/hab/svc/builder-datastore/config/pwfile
while [ ! -f $pwfile ] \
&&  hab svc status habitat/builder-datastore > /dev/null 2>&1;
do
  echo "Waiting for password"
  sleep 2
done

if [ -f $pwfile ]; then
  export PGPASSWORD
  PGPASSWORD=$(cat $pwfile)
else
  hab svc status
  echo "ERROR: $0: $pwfile does not exist and habitat/builder-datastore is not running"
  exit 1
fi

s3_endpoint=${BUILDER_TEST_S3_ENDPOINT:-${SEAWEEDFS_ENDPOINT:-http://localhost:9000}}
s3_bucket=${BUILDER_TEST_S3_BUCKET:-${SEAWEEDFS_BUCKET_NAME:-habitat-builder-artifact-store.default}}
s3_key_id=${BUILDER_TEST_S3_KEY_ID:-${SEAWEEDFS_ACCESS_KEY:-depot}}
s3_secret_key=${BUILDER_TEST_S3_SECRET_KEY:-${SEAWEEDFS_SECRET_KEY:-password}}

mkdir -p /hab/user/builder-seaweedfs/config
if [[ ! -f /hab/user/builder-seaweedfs/config/user.toml ]]; then
  cat <<EOT > /hab/user/builder-seaweedfs/config/user.toml
key_id = "$s3_key_id"
secret_key = "$s3_secret_key"
bucket_name = "$s3_bucket"
EOT
  chmod 0600 /hab/user/builder-seaweedfs/config/user.toml
fi

mkdir -p /hab/user/builder-api/config
cat <<EOT > /hab/user/builder-api/config/user.toml
log_level = "debug,tokio_core=error,tokio_reactor=error,zmq=error,hyper=error"

[api]
allowed_users_for_origin_create = ['bobo', 'mystique', 'wesker', 'lkennedy', 'oauth-identity-original', 'oauth-identity-inviter']
features_enabled = ""

[http]
handler_count = 15

# The OAuth identity tests verify that OAuth logins cannot take over this account.
[provision]
auto_provision_account = true
username = "oauth-identity-service"
email = "oauth-identity-service@example.com"
origins = []
channels = []

[oauth]
provider = "$OAUTH_PROVIDER"
token_url = "$OAUTH_TOKEN_URL"
userinfo_url = "$OAUTH_USERINFO_URL"
redirect_url = "$OAUTH_REDIRECT_URL"
client_id = "$OAUTH_CLIENT_ID"
client_secret = "$OAUTH_CLIENT_SECRET"

[github]
api_url = "$GITHUB_API_URL"
app_id = $GITHUB_APP_ID

[datastore]
password = "$PGPASSWORD"
port = 5433
EOT

cat <<EOT >> /hab/user/builder-api/config/user.toml

[s3]
backend = "seaweedfs"
endpoint = "$s3_endpoint"
bucket_name = "$s3_bucket"
key_id = "$s3_key_id"
secret_key = "$s3_secret_key"
EOT

mkdir -p /hab/user/builder-api-proxy/config
cat <<EOT > /hab/user/builder-api-proxy/config/user.toml
log_level = "info"
enable_builder = true
enable_publisher_docker = true

app_url = "http://${APP_HOSTNAME}"

[github]
api_url = "$GITHUB_API_URL"
client_secret = "$OAUTH_CLIENT_SECRET"
app_id = $GITHUB_APP_ID
app_url = "${GITHUB_APP_URL}"

[oauth]
provider       = "$OAUTH_PROVIDER"
client_id      = "$OAUTH_CLIENT_ID"
authorize_url  = "$OAUTH_AUTHORIZE_URL"
redirect_url   = "$OAUTH_REDIRECT_URL"

[nginx]
max_body_size = "2048m"
proxy_send_timeout = 180
proxy_read_timeout = 180

[http]
keepalive_timeout = "180s"
EOT
