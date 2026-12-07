#!/usr/bin/env bash
# Deploys / rolls back the app container on the EC2 host.
# Installed to /opt/devops-task/deploy.sh by Terraform user data and invoked by
# GitHub Actions through SSM Run Command.
#
#   deploy.sh deploy <image>   pull, swap, health-check; auto-revert on failure
#   deploy.sh rollback         go back to the image that ran before the last deploy
#   deploy.sh status           print current/previous images
set -euo pipefail

STATE_DIR=/opt/devops-task
CONFIG=/etc/devops-task/deploy.env
CONTAINER=app
HEALTH_RETRIES=20
HEALTH_INTERVAL=3

# shellcheck source=/dev/null
source "$CONFIG"
: "${AWS_REGION:?}" "${APP_ENV:?}" "${LOG_GROUP:?}" "${ADMIN_TOKEN_PARAM:?}" "${HOST_PORT:?}"

log() { printf '%s [deploy] %s\n' "$(date -u +%FT%TZ)" "$*"; }

read_state() { cat "$STATE_DIR/$1" 2>/dev/null || true; }

run_container() {
  local image=$1 env_file
  env_file=$(mktemp)
  chmod 600 "$env_file"
  # Secret is fetched at deploy time with the instance role and passed via a
  # 0600 env-file (not on the command line, so it is not visible in `ps`).
  {
    echo "APP_ENV=$APP_ENV"
    echo "LOG_LEVEL=info"
    echo "PORT=8080"
    token=$(aws ssm get-parameter --region "$AWS_REGION" --name "$ADMIN_TOKEN_PARAM" \
      --with-decryption --query Parameter.Value --output text 2>/dev/null || true)
    if [[ -n "$token" && "$token" != "unset" ]]; then echo "ADMIN_TOKEN=$token"; fi
  } >"$env_file"

  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker run -d --name "$CONTAINER" \
    --restart unless-stopped \
    --env-file "$env_file" \
    -p "${HOST_PORT}:8080" \
    --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --memory 256m --cpus 0.75 --pids-limit 256 \
    --stop-timeout 20 \
    --log-driver awslogs \
    --log-opt "awslogs-region=$AWS_REGION" \
    --log-opt "awslogs-group=$LOG_GROUP" \
    --log-opt "awslogs-stream=$(hostname)-$CONTAINER" \
    "$image" >/dev/null
  rm -f "$env_file"
}

wait_healthy() {
  local i
  for ((i = 1; i <= HEALTH_RETRIES; i++)); do
    if curl -fsS --max-time 2 "http://127.0.0.1:${HOST_PORT}/health" >/dev/null; then
      log "healthy after $i check(s)"
      return 0
    fi
    sleep "$HEALTH_INTERVAL"
  done
  return 1
}

deploy() {
  local image=$1 current
  current=$(read_state current_image)
  log "deploying $image (current: ${current:-none})"

  docker pull --quiet "$image"
  run_container "$image"

  if wait_healthy; then
    if [[ -n "$current" && "$current" != "$image" ]]; then
      echo "$current" >"$STATE_DIR/previous_image"
    fi
    echo "$image" >"$STATE_DIR/current_image"
    docker image prune -af --filter "until=168h" >/dev/null || true
    log "deploy of $image succeeded"
    return 0
  fi

  log "ERROR: $image failed health checks"
  docker logs --tail 50 "$CONTAINER" 2>&1 || true
  if [[ -n "$current" ]]; then
    log "reverting to last known good image $current"
    run_container "$current"
    wait_healthy || log "ERROR: last known good image is also unhealthy"
  fi
  return 1
}

rollback() {
  local previous current
  previous=$(read_state previous_image)
  current=$(read_state current_image)
  if [[ -z "$previous" ]]; then
    log "ERROR: no previous image recorded, cannot roll back"
    return 1
  fi
  log "rolling back from $current to $previous"
  run_container "$previous"
  wait_healthy || { log "ERROR: rollback image unhealthy"; return 1; }
  echo "$current" >"$STATE_DIR/previous_image"
  echo "$previous" >"$STATE_DIR/current_image"
  log "rollback to $previous succeeded"
}

case "${1:-}" in
  deploy)
    [[ -n "${2:-}" ]] || { echo "usage: $0 deploy <image>" >&2; exit 64; }
    deploy "$2"
    ;;
  rollback) rollback ;;
  status)
    echo "current:  $(read_state current_image)"
    echo "previous: $(read_state previous_image)"
    ;;
  *)
    echo "usage: $0 {deploy <image>|rollback|status}" >&2
    exit 64
    ;;
esac
