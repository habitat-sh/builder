#!/bin/bash
# shellcheck disable=SC2034

pkg_name=builder-seaweedfs
pkg_origin=habitat
pkg_description="SeaweedFS S3-compatible artifact storage for Habitat Builder"
pkg_maintainer="The Habitat Maintainers <humans@habitat.sh>"
pkg_license=('Apache-2.0')
pkg_deps=(core/aws-cli core/bash core/coreutils core/findutils core/jq-static core/minio core/seaweedfs core/util-linux)
pkg_build_deps=(core/git)
pkg_svc_user=hab
pkg_svc_group=hab
pkg_exports=(
  [port]=bind_port
  [bucket-name]=bucket_name
)
pkg_exposes=(port)
pkg_shutdown_timeout_sec=30

pkg_version() {
  echo "$(($(git rev-list HEAD --count) + 5000))"
}

do_before() {
  git config --global --add safe.directory /src
  update_pkg_version
}

do_unpack() { return 0; }
do_build() { return 0; }
do_install() {
  # Install hooks have a separate configuration rendering phase in Habitat.
  mkdir -p "$pkg_prefix/config_install"
  cp "$PLAN_CONTEXT"/config/* "$pkg_prefix/config_install/"
  sed 's/pkg.svc_config_path/pkg.svc_config_install_path/g' \
    "$PLAN_CONTEXT/config/hook-helper.sh" >"$pkg_prefix/config_install/hook-helper.sh"
  sed 's|{{pkg.svc_config_path}}|${migration_config_dir:?}|g' \
    "$PLAN_CONTEXT/hooks/run" >"$pkg_prefix/config_install/server.sh"
  # Init invokes the same migration implementation if an install hook was skipped
  # or interrupted. Only paths are compiled here; configuration is read at run time.
  cp "$PLAN_CONTEXT/hooks/install" "$pkg_prefix/config_install/migrate.sh"
}
do_strip() { return 0; }
