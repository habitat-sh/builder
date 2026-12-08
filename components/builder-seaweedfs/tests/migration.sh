#!/bin/bash
# Run without Habitat or live services: bash components/builder-seaweedfs/tests/migration.sh
set -euo pipefail
component=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export FAKE_S3="$work/s3"
mkdir -p "$work/bin" "$FAKE_S3" "$work/config" "$work/data"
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
cat >"$work/bin/minio" <<'MINIO'
#!/bin/bash
set -euo pipefail
trap 'rm -f "$FAKE_S3/minio.running"; exit 0' TERM
jq -n --arg key "$MINIO_ROOT_USER" --arg secret "$MINIO_ROOT_PASSWORD" '{key: $key, secret: $secret}' >"$FAKE_S3/minio-credentials.json"
touch "$FAKE_S3/minio.running"
echo started >>"$FAKE_S3/minio-starts"
while true; do sleep 0.05; done
MINIO
chmod +x "$work/bin/minio"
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
  "$component/habitat/hooks/install" >"$work/install"
cp "$work/install" "$work/config/migrate.sh"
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
  rm -rf "${work:?}/var"
  rm -f "$FAKE_S3/requests" "$FAKE_S3/source-lists" "$FAKE_S3/destination-lists" \
    "$FAKE_S3/paused" "$FAKE_S3/release" "$FAKE_S3/minio-starts"
  mkdir -p "$work/legacy/artifacts"
  printf 'original MinIO disk data\n' >"$work/legacy/artifacts/object"
  printf '%s\n' "$1" >"$FAKE_S3/mode"
  jq -n '[
    {Key: "pkgs/origin/pkg/one.hart", Body: "artifact one\u0000binary", Metadata: {checksum: "abc"}},
    {Key: "pkgs/key with spaces + unicode é.hart", Body: "artifact two", Metadata: {}},
    {Key: "pkgs/trailing-newline\n", Body: "", Metadata: {empty: "true"}}
  ] | map(. + {ETag: "multipart-etag-2", LastModified: "2026-01-01"})' >"$FAKE_S3/source.json"
  printf '[]\n' >"$FAKE_S3/destination.json"
  jq -n --arg legacy "$work/legacy" '{
    key_id: "seaweed-key", secret_key: "seaweed-secret", bucket_name: "artifacts",
    bind_address: "127.0.0.1", bind_port: 9001, readiness_attempts: 2, readiness_delay_seconds: 1,
    internal: {master_port: 19333, volume_port: 18080, filer_port: 18888, s3_grpc_port: 19001},
    storage: {volume_max: 8, volume_size_limit_mb: 30000},
    migration: {source_bucket: "", source_port: 19001, legacy_data_path: $legacy}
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

echo '--- Successful migration: pagination, distinct credentials, binary data, unusual keys, metadata, empty objects'
reset_case success
before=$(sha256sum <"$FAKE_S3/source.json")
bash "$work/install" >"$work/output" 2>&1
bash "$work/init" >>"$work/output" 2>&1
[[ "$before" == "$(sha256sum <"$FAKE_S3/source.json")" ]]
jq -e '.objects == 3' "$work/var/migration/complete.json" >/dev/null
[[ ! -f "$FAKE_S3/minio.running" ]]
[[ $(jq -Sc 'sort_by(.Key) | map({Key, Body, Metadata})' "$FAKE_S3/source.json") == \
   "$(jq -Sc 'sort_by(.Key) | map({Key, Body, Metadata})' "$FAKE_S3/destination.json")" ]]

echo '--- Repeat upgrades skip migration and do not overwrite newer SeaweedFS data'
before=$(sha256sum <"$FAKE_S3/destination.json")
bash "$work/install" >"$work/output" 2>&1
[[ "$before" == "$(sha256sum <"$FAKE_S3/destination.json")" ]]
[[ $(wc -l <"$FAKE_S3/minio-starts") == 1 ]]

echo '--- Empty destination triggers migration even with a previous completion marker'
printf '[]\n' >"$FAKE_S3/destination.json"
bash "$work/init" >"$work/output" 2>&1
[[ $(jq length "$FAKE_S3/destination.json") == 3 ]]
[[ $(wc -l <"$FAKE_S3/minio-starts") == 2 ]]

for mode in source-unavailable upload-failure corrupt-copy; do
  echo "--- Failure and retry: $mode"
  reset_case "$mode"
  before=$(sha256sum <"$FAKE_S3/source.json")
  expect_failure
  [[ "$before" == "$(sha256sum <"$FAKE_S3/source.json")" ]]
  printf 'success\n' >"$FAKE_S3/mode"
  bash "$work/init" >"$work/output" 2>&1
  [[ -f "$work/var/migration/complete.json" && ! -f "$work/var/migration/failed" ]]
done

echo '--- Concurrent source writes prevent cutover'
reset_case changed-source
expect_failure
grep -q 'inventory changed' "$work/output"

echo '--- No enabled setting or original source credentials are required'
reset_case success
bash "$work/init" >"$work/output" 2>&1
[[ -f "$work/var/migration/complete.json" ]]

wait_until_paused() {
  local attempt
  for ((attempt=0; attempt<200; attempt++)); do
    if [[ -f "$FAKE_S3/paused" ]]; then return; fi
    sleep 0.05
  done
  cat "$work/output"; echo 'Migration did not reach the copy phase' >&2; exit 1
}

echo '--- A concurrent init waits for the active install migration'
reset_case pause-copy
bash "$work/install" >"$work/output" 2>&1 &
first=$!
wait_until_paused
bash "$work/init" >"$work/waiter-output" 2>&1 &
second=$!
sleep 0.2
kill -0 "$second"
[[ $(wc -l <"$FAKE_S3/minio-starts") == 1 ]]
touch "$FAKE_S3/release"
wait "$first"
wait "$second"
[[ $(wc -l <"$FAKE_S3/minio-starts") == 1 ]]

echo '--- TERM cleans temporary processes; init resumes the interrupted copy'
reset_case pause-copy
bash "$work/install" >"$work/output" 2>&1 &
first=$!
wait_until_paused
kill -TERM "$first"
touch "$FAKE_S3/release"
wait "$first" 2>/dev/null && { echo 'Expected interrupted migration to fail'; exit 1; }
[[ ! -f "$FAKE_S3/minio.running" ]]
printf 'success\n' >"$FAKE_S3/mode"
bash "$work/init" >"$work/output" 2>&1
[[ -f "$work/var/migration/complete.json" && ! -f "$FAKE_S3/minio.running" ]]

echo '--- A recorded leftover process prevents concurrent access to storage'
reset_case success
mkdir -p "$work/var/migration"
printf '%s\n' "$$" >"$work/var/migration/server.pid"
if bash "$work/install" >"$work/output" 2>&1; then echo 'Expected leftover-process guard'; exit 1; fi
grep -q 'previous temporary process may still be running' "$work/output"
[[ ! -f "$FAKE_S3/requests" ]]

echo '--- Clean installs need no MinIO service'
reset_case success
rm -rf "${work:?}/legacy"
bash "$work/install" >"$work/output" 2>&1
[[ ! -f "$FAKE_S3/requests" ]]
echo 'Migration hook tests passed.'
