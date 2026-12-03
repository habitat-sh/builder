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
if [[ "$endpoint" == http://minio:9000 ]]; then side=source; fi
printf '%s %s %s\n' "$side" "$api" "$operation" >>"$FAKE_S3/requests"
if [[ "$side" == source ]]; then
  [[ "$AWS_ACCESS_KEY_ID" == minio-key && "$AWS_SECRET_ACCESS_KEY" == minio-secret ]]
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
    jq -je --arg key "$key" '.[] | select(.Key == $key) | .Body' "$FAKE_S3/$side.json" >"$file"
    if [[ "$mode" == corrupt-copy && "$side" == destination ]]; then printf corrupt >>"$file"; fi
    jq -ce --arg key "$key" '.[] | select(.Key == $key) | {ETag, Metadata}' "$FAKE_S3/$side.json"
    ;;
  *) echo "Unsupported operation: $operation" >&2; exit 99 ;;
esac
FAKE_AWS
chmod +x "$work/bin/aws"
export PATH="$work/bin:$PATH"

for file in hook-helper.sh; do
  sed -e "s|{{pkg.svc_var_path}}|$work/var|g" \
    -e "s|{{pkg.svc_config_path}}|$work/config|g" \
    -e "s|{{pkg.svc_data_path}}|$work/data|g" \
    -e "s|{{pkg.svc_pid_file}}|$work/PID|g" \
    "$component/habitat/config/$file" >"$work/config/$file"
done
sed -e "s|{{pkg.svc_config_install_path}}|$work/config|g" \
  -e "s|{{pkg.svc_var_path}}|$work/var|g" \
  -e "s|{{pkg.svc_data_path}}|$work/data|g" \
  -e "s|{{pkg.svc_pid_file}}|$work/PID|g" \
  "$component/habitat/hooks/install" >"$work/install"
sed -e "s|{{pkg.svc_config_path}}|$work/config|g" \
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
  rm -rf "$work/var"
  rm -f "$FAKE_S3/requests" "$FAKE_S3/source-lists" "$FAKE_S3/destination-lists"
  printf '%s\n' "$1" >"$FAKE_S3/mode"
  jq -n '[
    {Key: "pkgs/origin/pkg/one.hart", Body: "artifact one\u0000binary", Metadata: {checksum: "abc"}},
    {Key: "pkgs/key with spaces + unicode é.hart", Body: "artifact two", Metadata: {}},
    {Key: "pkgs/trailing-newline\n", Body: "", Metadata: {empty: "true"}}
  ] | map(. + {ETag: "multipart-etag-2", LastModified: "2026-01-01"})' >"$FAKE_S3/source.json"
  printf '[]\n' >"$FAKE_S3/destination.json"
  jq -n --arg legacy "$work/legacy" '{
    key_id: "seaweed-key", secret_key: "seaweed-secret", bucket_name: "artifacts",
    bind_address: "127.0.0.1", bind_port: 9001, readiness_attempts: 1, readiness_delay_seconds: 1,
    internal: {master_port: 19333, volume_port: 18080, filer_port: 18888, s3_grpc_port: 19001},
    storage: {volume_max: 8, volume_size_limit_mb: 30000},
    migration: {enabled: true, source_endpoint: "http://minio:9000", source_bucket: "artifacts",
      source_key_id: "minio-key", source_secret_key: "minio-secret", legacy_data_path: $legacy}
  }' >"$work/config/service.json"
}

expect_failure() {
  local status=0
  bash "$work/install" >"$work/output" 2>&1 || status=$?
  if ((status == 0)); then cat "$work/output"; echo 'Expected migration failure' >&2; exit 1; fi
  [[ ! -f "$work/var/migration/complete.json" ]]
  [[ -f "$work/var/migration/failed" ]]
  [[ ! -d "$work/var/migration/lock" ]]
  grep -q 'Original MinIO data retained' "$work/output"
}

echo '--- Successful migration: pagination, distinct credentials, binary data, unusual keys, metadata, empty objects'
reset_case success
if bash "$work/init" >"$work/output" 2>&1; then echo 'Expected incomplete migration to block startup'; exit 1; fi
before=$(sha256sum <"$FAKE_S3/source.json")
bash "$work/install" >"$work/output" 2>&1
bash "$work/init" >>"$work/output" 2>&1
[[ "$before" == "$(sha256sum <"$FAKE_S3/source.json")" ]]
jq -e '.objects == 3' "$work/var/migration/complete.json" >/dev/null
[[ ! -d "$work/var/migration/lock" ]]
[[ $(jq -Sc 'sort_by(.Key) | map({Key, Body, Metadata})' "$FAKE_S3/source.json") == \
   "$(jq -Sc 'sort_by(.Key) | map({Key, Body, Metadata})' "$FAKE_S3/destination.json")" ]]

echo '--- Repeat upgrades skip migration and do not overwrite newer SeaweedFS data'
before=$(sha256sum <"$FAKE_S3/requests")
bash "$work/install" >"$work/output" 2>&1
[[ "$before" == "$(sha256sum <"$FAKE_S3/requests")" ]]

for mode in source-unavailable upload-failure corrupt-copy; do
  echo "--- Failure and retry: $mode"
  reset_case "$mode"
  before=$(sha256sum <"$FAKE_S3/source.json")
  expect_failure
  [[ "$before" == "$(sha256sum <"$FAKE_S3/source.json")" ]]
  printf 'success\n' >"$FAKE_S3/mode"
  bash "$work/install" >"$work/output" 2>&1
  [[ -f "$work/var/migration/complete.json" && ! -f "$work/var/migration/failed" ]]
done

echo '--- Concurrent source writes prevent cutover'
reset_case changed-source
expect_failure
grep -q 'inventory changed' "$work/output"

echo '--- Unconfigured legacy data prevents fresh-install treatment'
reset_case success
mkdir -p "$work/legacy"
jq '.migration.enabled = false' "$work/config/service.json" >"$work/next.json"
mv "$work/next.json" "$work/config/service.json"
if bash "$work/install" >"$work/output" 2>&1; then echo 'Expected legacy detection failure'; exit 1; fi
[[ ! -f "$work/var/migration/complete.json" ]]

echo '--- Clean installs need no MinIO service'
rmdir "$work/legacy"
bash "$work/install" >"$work/output" 2>&1
[[ ! -f "$FAKE_S3/requests" ]]
echo 'Migration hook tests passed.'
