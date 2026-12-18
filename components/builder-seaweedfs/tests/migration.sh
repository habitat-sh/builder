#!/bin/bash
# Run without Habitat or live services: bash components/builder-seaweedfs/tests/migration.sh
set -euo pipefail
component=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
cleanup() {
  local status=$?
  if ((status != 0)); then cat "$work/output" 2>/dev/null || true; fi
  rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT
export FAKE_S3="$work/s3"
mkdir -p "$work/bin" "$FAKE_S3" "$work/config" "$work/data"
minio_pkg_root=$work/minio-pkgs
minio_package=$minio_pkg_root/2025-09-07T16-13-09Z/20260715151914
cat >"$work/bin/aws" <<'FAKE_AWS'
#!/bin/bash
# Filesystem-backed S3 boundary for deterministic install-hook failure tests.
set -euo pipefail
endpoint=$2
shift 6
api=$1 operation=$2
shift 2
bucket="" key="" token=0 file=""
side=destination
if [[ "$endpoint" == http://127.0.0.1:19001 ]]; then side=source; fi
printf '%s %s %s\n' "$side" "$api" "$operation" >>"$FAKE_S3/requests"
if [[ "$side" == source ]]; then
  [[ -f "$FAKE_S3/minio.running" ]]
  [[ "$AWS_ACCESS_KEY_ID" == "$(jq -r '.key' "$FAKE_S3/minio-credentials.json")" ]]
  [[ "$AWS_SECRET_ACCESS_KEY" == "$(jq -r '.secret' "$FAKE_S3/minio-credentials.json")" ]]
  case "$operation" in head-bucket|list-objects-v2|get-object) ;; *) exit 99 ;; esac
else
  [[ "$AWS_ACCESS_KEY_ID" == seaweed-key && "$AWS_SECRET_ACCESS_KEY" == seaweed-secret ]]
fi
mode=$(cat "$FAKE_S3/mode")
if [[ "$mode" == source-unavailable && "$side" == source ]]; then exit 1; fi
if [[ "$api $operation" == 's3 cp' ]]; then
  [[ "$mode" != upload-failure ]] || exit 1
  file=$1 uri=$2
  shift 2
  uri=${uri#s3://}
  key=${uri#*/}
  metadata='{}'
  while (($#)); do
    case "$1" in
      --metadata) metadata=$2; shift 2 ;;
      --only-show-errors) shift ;;
      *) shift 2 ;;
    esac
  done
  jq --arg key "$key" --rawfile body "$file" --argjson metadata "$metadata" '
    map(select(.Key != $key)) + [{Key: $key, Body: $body, Metadata: $metadata,
      ETag: "destination-etag", LastModified: "2026-01-01"}]
  ' "$FAKE_S3/destination.json" >"$FAKE_S3/next.json"
  mv "$FAKE_S3/next.json" "$FAKE_S3/destination.json"
  exit
fi
while (($#)); do
  case "$1" in
    --bucket) bucket=$2; shift 2 ;;
    --key) key=$2; shift 2 ;;
    --continuation-token) token=$2; shift 2 ;;
    --max-keys) shift 2 ;;
    --no-paginate) shift ;;
    *) file=$1; shift ;;
  esac
done
case "$operation" in
  head-bucket|create-bucket|list-buckets)
    if [[ "$operation" == list-buckets ]]; then
      printf '{"Buckets":[{"Name":"artifacts"}]}\n'
    else printf '{}\n'; fi
    ;;
  list-objects-v2)
    calls=0
    if [[ -f "$FAKE_S3/$side-lists" ]]; then calls=$(cat "$FAKE_S3/$side-lists"); fi
    printf '%s\n' "$((calls + 1))" >"$FAKE_S3/$side-lists"
    if [[ "$mode" == changed-source && "$side" == source && "$calls" -ge 2 ]]; then
      jq '.[0].ETag = "changed"' "$FAKE_S3/source.json" >"$FAKE_S3/next.json"
      mv "$FAKE_S3/next.json" "$FAKE_S3/source.json"
    fi
    # Two objects per page deliberately exercises pagination with small fixtures.
    jq --argjson start "$token" '
      . as $all | {Contents: .[$start:$start+2] | map({Key, ETag, LastModified,
        Size: (.Body | utf8bytelength)}), IsTruncated: (length > $start+2),
        NextContinuationToken: (($start+2) | tostring)}
    ' "$FAKE_S3/$side.json"
    ;;
  get-object)
    if [[ "$mode" == pause-copy && "$side" == source ]]; then
      touch "$FAKE_S3/paused"
      while [[ ! -f "$FAKE_S3/release" ]]; do sleep 0.05; done
    fi
    jq -je --arg key "$key" '.[] | select(.Key == $key) | .Body' "$FAKE_S3/$side.json" >"$file"
    if [[ "$mode" == corrupt-copy && "$side" == destination ]]; then printf corrupt >>"$file"; fi
    jq -ce --arg key "$key" '.[] | select(.Key == $key) | {ETag, Metadata}' "$FAKE_S3/$side.json"
    ;;
  *) echo "Unsupported operation: $operation" >&2; exit 99 ;;
esac
FAKE_AWS
chmod +x "$work/bin/aws"
cat >"$work/minio" <<'MINIO'
#!/bin/bash
set -euo pipefail
trap 'rm -f "$FAKE_S3/minio.running"; exit 0' TERM
jq -n --arg key "$MINIO_ROOT_USER" --arg secret "$MINIO_ROOT_PASSWORD" '{key: $key, secret: $secret}' >"$FAKE_S3/minio-credentials.json"
touch "$FAKE_S3/minio.running"
echo started >>"$FAKE_S3/minio-starts"
printf '%s\n' "${0%/bin/minio}" >>"$FAKE_S3/minio-packages"
while true; do sleep 0.05; done
MINIO
chmod +x "$work/minio"
cat >"$work/bin/hab" <<'HAB'
#!/bin/bash
# The install hook must not invoke the Habitat CLI to discover MinIO.
echo unexpected >>"$FAKE_S3/hab.requests"
echo 'Unexpected Habitat CLI call during migration' >&2
exit 99
HAB
chmod +x "$work/bin/hab"
export PATH="$work/bin:$PATH"

sed -e "s|{{pkg.svc_var_path}}|$work/var|g" \
  -e "s|{{pkg.svc_config_path}}|$work/config|g" \
  -e "s|{{pkg.svc_data_path}}|$work/data|g" \
  -e "s|{{pkg.svc_pid_file}}|$work/PID|g" \
  "$component/habitat/config/hook-helper.sh" >"$work/config/hook-helper.sh"
sed -e "s|{{pkg.svc_config_install_path}}|$work/config|g" \
  -e "s|{{pkg.svc_var_path}}|$work/var|g" \
  -e "s|{{pkg.svc_data_path}}|$work/data|g" \
  -e "s|{{pkg.svc_pid_file}}|$work/PID|g" \
  -e "s|/hab/svc/builder-minio|$work/legacy|g" \
  -e "s|/hab/pkgs/core/minio|$minio_pkg_root|g" \
  -e "s|/hab/user/builder-minio/config/user.toml|$work/minio-user.toml|g" \
  "$component/habitat/hooks/install" >"$work/install"
sed -e "s|{{pkg.svc_config_path}}|$work/config|g" \
  -e "s|{{pkg.svc_config_install_path}}|$work/config|g" \
  -e "s|{{pkg.svc_var_path}}|$work/var|g" \
  -e "s|{{pkg.svc_data_path}}|$work/data|g" \
  "$component/habitat/hooks/init" >"$work/init"
cat >"$work/config/server.sh" <<'SERVER'
#!/bin/bash
trap 'exit 0' TERM
while true; do sleep 0.05; done
SERVER
printf '{}\n' >"$work/config/s3.json"

reset_case() {
  rm -rf "${work:?}/var" "$minio_pkg_root"
  mkdir -p "$minio_package/bin"
  cp "$work/minio" "$minio_package/bin/minio"
  case "$1" in
    missing-minio) rm -rf "$minio_pkg_root" ;;
    missing-binary) rm "$minio_package/bin/minio" ;;
    non-executable) chmod -x "$minio_package/bin/minio" ;;
  esac
  rm -f "$FAKE_S3/requests" "$FAKE_S3/source-lists" "$FAKE_S3/destination-lists" \
    "$FAKE_S3/paused" "$FAKE_S3/release" "$FAKE_S3/minio-starts" "$FAKE_S3/minio-packages" "$FAKE_S3/hab.requests"
  mkdir -p "$work/legacy/data/artifacts"
  printf '%s\n' 'bucket_name = "artifacts"' >"$work/minio-user.toml"
  printf 'original MinIO disk data\n' >"$work/legacy/data/artifacts/object"
  printf '%s\n' "$1" >"$FAKE_S3/mode"
  jq -n '[
    {Key: "pkgs/origin/pkg/one.hart", Body: "artifact one\u0000binary", Metadata: {checksum: "abc"}},
    {Key: "pkgs/key with spaces + unicode é.hart", Body: "artifact two", Metadata: {}},
    {Key: "pkgs/trailing-newline\n", Body: "", Metadata: {empty: "true"}}
  ] | map(. + {ETag: "multipart-etag-2", LastModified: "2026-01-01"})' >"$FAKE_S3/source.json"
  printf '[]\n' >"$FAKE_S3/destination.json"
  jq -n '{
    key_id: "seaweed-key", secret_key: "seaweed-secret", bucket_name: "artifacts",
    bind_address: "127.0.0.1", bind_port: 9001, readiness_attempts: 2, readiness_delay_seconds: 1,
    internal: {master_port: 19333, volume_port: 18080, filer_port: 18888, s3_grpc_port: 19001},
    storage: {volume_max: 8, volume_size_limit_mb: 30000}
  }' >"$work/config/service.json"
}

expect_failure() {
  local status=0
  bash "$work/install" >"$work/output" 2>&1 || status=$?
  if ((status == 0)); then cat "$work/output"; echo 'Expected migration failure' >&2; exit 1; fi
  [[ ! -f "$work/var/migration/complete.json" ]]
  [[ -f "$work/var/migration/failed" ]]
  [[ ! -f "$FAKE_S3/minio.running" ]]
  grep -q 'Original MinIO data retained' "$work/output"
}

echo '--- Successful migration: inherited root HOME, pagination, credentials, binary data, metadata'
reset_case success
bash "$work/init" >"$work/output" 2>&1
[[ ! -f "$work/var/migration/complete.json" && ! -f "$FAKE_S3/requests" ]]
before=$(sha256sum <"$FAKE_S3/source.json")
HOME=/root bash "$work/install" >"$work/output" 2>&1
bash "$work/init" >>"$work/output" 2>&1
[[ "$before" == "$(sha256sum <"$FAKE_S3/source.json")" ]]
jq -e '.objects == 3' "$work/var/migration/complete.json" >/dev/null
[[ ! -f "$FAKE_S3/minio.running" ]]
[[ $(jq -Sc 'sort_by(.Key) | map({Key, Body, Metadata})' "$FAKE_S3/source.json") == \
   "$(jq -Sc 'sort_by(.Key) | map({Key, Body, Metadata})' "$FAKE_S3/destination.json")" ]]

echo '--- Repeat upgrades skip migration and do not overwrite newer SeaweedFS data'
before=$(sha256sum <"$FAKE_S3/destination.json")
printf 'missing-minio\n' >"$FAKE_S3/mode"
rm -rf "$minio_pkg_root"
rm -f "$work/minio-user.toml"
jq '.key_id = "" | .secret_key = ""' "$work/config/service.json" >"$work/next.json"
mv "$work/next.json" "$work/config/service.json"
bash "$work/install" >"$work/output" 2>&1
[[ "$before" == "$(sha256sum <"$FAKE_S3/destination.json")" ]]
[[ $(wc -l <"$FAKE_S3/minio-starts") == 1 ]]

echo '--- A valid completion marker skips migration without inspecting the destination'
printf '[]\n' >"$FAKE_S3/destination.json"
bash "$work/install" >"$work/output" 2>&1
[[ $(jq length "$FAKE_S3/destination.json") == 0 ]]
[[ $(wc -l <"$FAKE_S3/minio-starts") == 1 ]]

for mode in source-unavailable upload-failure corrupt-copy missing-minio missing-binary non-executable; do
  echo "--- Failure and retry: $mode"
  reset_case "$mode"
  before=$(sha256sum <"$FAKE_S3/source.json")
  expect_failure
  [[ "$before" == "$(sha256sum <"$FAKE_S3/source.json")" ]]
  printf 'success\n' >"$FAKE_S3/mode"
  mkdir -p "$minio_package/bin"
  cp "$work/minio" "$minio_package/bin/minio"
  chmod +x "$minio_package/bin/minio"
  bash "$work/install" >"$work/output" 2>&1
  [[ -f "$work/var/migration/complete.json" && ! -f "$work/var/migration/failed" ]]
done

echo '--- Select newest executable version/release and skip incomplete installations'
reset_case success
for package in \
  "$minio_pkg_root/2024-01-01T00-00-00Z/20990101000000" \
  "$minio_pkg_root/2026-01-01T00-00-00Z/20260101000000" \
  "$minio_pkg_root/2026-01-01T00-00-00Z/20260101000001" \
  "$minio_pkg_root/2027-01-01T00-00-00Z/20270101000000"; do
  mkdir -p "$package/bin"
  cp "$work/minio" "$package/bin/minio"
done
chmod -x "$minio_pkg_root/2027-01-01T00-00-00Z/20270101000000/bin/minio"
mkdir -p "$minio_pkg_root/2028-01-01T00-00-00Z/20280101000000/bin"
HOME=/root bash "$work/install" >"$work/output" 2>&1
[[ "$(cat "$FAKE_S3/minio-packages")" == "$minio_pkg_root/2026-01-01T00-00-00Z/20260101000001" ]]
[[ ! -f "$FAKE_S3/hab.requests" ]]

echo '--- Concurrent source writes prevent cutover'
reset_case changed-source
expect_failure
grep -q 'inventory changed' "$work/output"

echo '--- Bucket discovery uses legacy user.toml, including quoted names and comments'
reset_case success
mv "$work/legacy/data/artifacts" "$work/legacy/data/legacy-artifacts"
printf "%s\n" "bucket_name = 'legacy-artifacts' # original source bucket" >"$work/minio-user.toml"
bash "$work/install" >"$work/output" 2>&1
jq -e '.identity.source_bucket == "legacy-artifacts"' "$work/var/migration/complete.json" >/dev/null

echo '--- An empty bucket directory is sufficient to check for migration'
reset_case success
rm "$work/legacy/data/artifacts/object"
printf '[]\n' >"$FAKE_S3/source.json"
bash "$work/install" >"$work/output" 2>&1
jq -e '.objects == 0' "$work/var/migration/complete.json" >/dev/null

echo '--- Invalid completion evidence does not skip an empty destination'
reset_case success
mkdir -p "$work/var/migration"
printf '{}\n' >"$work/var/migration/complete.json"
bash "$work/install" >"$work/output" 2>&1
jq -e '.objects == 3' "$work/var/migration/complete.json" >/dev/null

echo '--- A missing source bucket requires no MinIO package'
reset_case missing-minio
rm -rf "${work:?}/legacy/data/artifacts"
bash "$work/install" >"$work/output" 2>&1
[[ ! -f "$FAKE_S3/requests" && ! -f "$FAKE_S3/hab.requests" ]]

echo '--- A populated destination requires no MinIO package'
reset_case missing-minio
cp "$FAKE_S3/source.json" "$FAKE_S3/destination.json"
bash "$work/install" >"$work/output" 2>&1
[[ ! -f "$FAKE_S3/hab.requests" && ! -f "$FAKE_S3/minio-starts" ]]

echo '--- Missing legacy TOML fails instead of guessing the source bucket'
reset_case success
rm "$work/minio-user.toml"
if bash "$work/install" >"$work/output" 2>&1; then echo 'Expected missing legacy config failure'; exit 1; fi
grep -q 'Cannot read the legacy MinIO user.toml' "$work/output"
[[ ! -f "$FAKE_S3/requests" ]]

wait_until_paused() {
  local attempt
  for ((attempt=0; attempt<200; attempt++)); do
    if [[ -f "$FAKE_S3/paused" ]]; then return; fi
    sleep 0.05
  done
  cat "$work/output"; echo 'Migration did not reach the copy phase' >&2; exit 1
}

echo '--- TERM cleans temporary processes; retrying the failed install resumes copying'
reset_case pause-copy
bash "$work/install" >"$work/output" 2>&1 &
first=$!
wait_until_paused
kill -TERM "$first"
touch "$FAKE_S3/release"
wait "$first" 2>/dev/null && { echo 'Expected interrupted migration to fail'; exit 1; }
[[ ! -f "$FAKE_S3/minio.running" ]]
printf 'success\n' >"$FAKE_S3/mode"
bash "$work/install" >"$work/output" 2>&1
[[ -f "$work/var/migration/complete.json" && ! -f "$FAKE_S3/minio.running" ]]

echo '--- Clean installs need no MinIO service'
reset_case success
rm -rf "${work:?}/legacy"
jq '.key_id = "" | .secret_key = ""' "$work/config/service.json" >"$work/next.json"
mv "$work/next.json" "$work/config/service.json"
bash "$work/install" >"$work/output" 2>&1
[[ ! -f "$FAKE_S3/requests" ]]
echo 'Migration hook tests passed.'
