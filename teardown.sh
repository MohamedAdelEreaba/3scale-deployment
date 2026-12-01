#!/usr/bin/env bash
# Remove the lab: port-forwards, the kind cluster, the Gitea container and its data volume.
#
#   ./teardown.sh            asks for confirmation (-y or YES=1 to skip)
#   PURGE=1 ./teardown.sh    also removes the state directory (passwords, certificates, logs,
#                            downloads, operator source), the operator image and ./bin
#
# Without PURGE the state directory is kept, so a new lab reuses its generated passwords.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

if [ "${1:-}" = -y ] || [ "${YES:-0}" = 1 ]; then :
elif [ -t 0 ]; then
  printf 'Delete kind cluster %s, Gitea container %s and its data%s? [y/N] ' "$CLUSTER_NAME" "$GITEA_CONTAINER" \
    "$([ "${PURGE:-0}" = 1 ] && echo ", the state directory $LAB_STATE_DIR, the operator image and ./bin")"
  read -r answer; case "$answer" in y|Y|yes) ;; *) echo "aborted"; exit 1 ;; esac
else
  die "not a terminal: pass -y (or YES=1) to confirm"
fi
command -v docker >/dev/null || die "docker not found"
KIND=$LAB_BIN_DIR/kind; [ -x "$KIND" ] || KIND=$(command -v kind || true)

step "port-forwards"
if [ -d "$LAB_STATE_DIR/port-forwards" ]; then "$LAB_ROOT/access.sh" stop; else info "none"; fi

step "kind cluster $CLUSTER_NAME"
if [ -n "$KIND" ] && "$KIND" get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  "$KIND" delete cluster --name "$CLUSTER_NAME" --kubeconfig "$KUBECONFIG"
  ok "deleted"
elif docker inspect "$KIND_NODE" >/dev/null 2>&1; then
  docker rm -f "$KIND_NODE" >/dev/null; ok "node container $KIND_NODE removed"
else
  info "not found"
fi
rm -f "$KUBECONFIG" "$LAB_STATE_DIR"/helm-*.hash

step "Gitea container $GITEA_CONTAINER"
if docker inspect "$GITEA_CONTAINER" >/dev/null 2>&1; then
  owner=$(docker inspect -f '{{index .Config.Labels "3scale-kind-lab.cluster"}}' "$GITEA_CONTAINER")
  [ "$owner" = "$CLUSTER_NAME" ] || die "container $GITEA_CONTAINER was not created by this lab (label '$owner'): not removing it"
  docker rm -f "$GITEA_CONTAINER" >/dev/null; ok "container removed"
else
  info "not found"
fi
if docker volume inspect "$GITEA_CONTAINER-data" >/dev/null 2>&1; then
  docker volume rm "$GITEA_CONTAINER-data" >/dev/null; ok "volume $GITEA_CONTAINER-data removed"
fi
rm -f "$LAB_STATE_DIR/gitea-token"

step "Docker network kind"
if docker network inspect kind >/dev/null 2>&1; then
  if [ "$(docker network inspect -f '{{len .Containers}}' kind)" = 0 ]; then
    docker network rm kind >/dev/null; ok "removed (no containers left on it)"
  else
    info "kept: still used by $(docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' kind)"
  fi
else
  info "not present"
fi

if [ "${PURGE:-0}" = 1 ]; then
  step "purge"
  if docker image inspect "$THREESCALE_OPERATOR_IMAGE" >/dev/null 2>&1; then
    docker image rm "$THREESCALE_OPERATOR_IMAGE" >/dev/null; ok "image $THREESCALE_OPERATOR_IMAGE removed"
  fi
  case "$LAB_STATE_DIR" in
    ""|/|"$HOME") die "refusing to remove LAB_STATE_DIR=$LAB_STATE_DIR" ;;
  esac
  rm -rf "$LAB_STATE_DIR"; ok "state directory $LAB_STATE_DIR removed"
  rmdir "$(dirname "$LAB_STATE_DIR")" 2>/dev/null || true   # the parent, if no other lab uses it
  if [ "$LAB_BIN_DIR" = "$LAB_ROOT/bin" ]; then
    rm -rf "$LAB_BIN_DIR"; ok "$LAB_BIN_DIR removed"
  fi
  info "Docker's build cache (golang base image, Go modules) is not removed: docker builder prune"
else
  info "kept: $LAB_STATE_DIR (PURGE=1 removes it)"
fi
step "done"
