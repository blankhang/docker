#!/usr/bin/env bash
set -euo pipefail

: "${IMAGE_NAME:?}" "${IMAGE_VERSION:?}" "${SSH_PRIVATE_KEY:?}"
: "${ALI_REGISTRY:?}" "${ALI_USN:?}" "${ALI_PWD:?}"
image="${IMAGE_NAME}:${IMAGE_VERSION}-management"
registry_image="${ALI_REGISTRY}/${image}"
stack=rabbitmq-prod-stack
manager=1
nodes=(1 2 3 4 5)

ssh_dir=$(mktemp -d)
trap 'rm -rf "$ssh_dir"' EXIT
umask 077
printf '%s\n' "$SSH_PRIVATE_KEY" > "$ssh_dir/key"
unset SSH_PRIVATE_KEY
known_hosts="$(dirname "$0")/rabbitmq-sz-known-hosts"

remote() {
  local node=$1
  shift
  local command
  printf -v command '%q ' "$@"
  timeout 90 ssh -p 9117 -i "$ssh_dir/key" -o BatchMode=yes -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$known_hosts" \
    -o ConnectTimeout=10 "root@sz-${node}.xhc-bot.com" "$command"
}

service_name() {
  printf '%s_rabbit-sz%s' "$stack" "$1"
}

container_id() {
  remote "$1" docker ps --filter "label=com.docker.swarm.service.name=$(service_name "$1")" --format '{{.ID}}'
}

cluster_ready() {
  local node=$1 cid=$2 expected_version=$3
  remote "$node" docker exec "$cid" rabbitmq-diagnostics -q cluster_status --formatter json |
    jq -e --arg version "$expected_version" --arg member "rabbit-sz${node}@rabbit-sz${node}" '
      (.running_nodes | sort) == [range(1; 6) | "rabbit-sz\(.)@rabbit-sz\(.)"] and
      (.partitions | length) == 0 and (.alarms | length) == 0 and
      .versions[$member].rabbitmq_version == $version and
      all(.feature_flags[]; .stability != "stable" or .state == "enabled")
    ' >/dev/null
}

[[ $(remote "$manager" docker info --format '{{.Swarm.ControlAvailable}}') == true ]]
for node in "${nodes[@]}"; do
  service=$(service_name "$node")
  current=$(remote "$manager" docker service inspect --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$service")
  case "${current%@*}" in
    "$IMAGE_NAME:4.3.4-management") version=4.3.4 ;;
    "$image") version=$IMAGE_VERSION ;;
    *) echo "::error::Unexpected source image for $service: $current"; exit 1 ;;
  esac
  cid=$(container_id "$node")
  cluster_ready "$node" "$cid" "$version"
done

for node in "${nodes[@]}"; do
  echo "Preloading $image on sz-$node"
  printf '%s\n' "$ALI_PWD" |
    remote "$node" docker login "$ALI_REGISTRY" --username "$ALI_USN" --password-stdin
  remote "$node" docker pull "$registry_image"
  remote "$node" docker tag "$registry_image" "$image"
done

for node in "${nodes[@]}"; do
  service=$(service_name "$node")
  cid=$(container_id "$node")
  current=$(remote "$manager" docker service inspect --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$service")
  if [[ "$current" == "$image" ]] && cluster_ready "$node" "$cid" "$IMAGE_VERSION"; then
    echo "$service already runs $IMAGE_VERSION"
    continue
  fi

  remote "$node" docker exec "$cid" rabbitmq-diagnostics -q check_if_node_is_quorum_critical
  echo "Updating $service to $image"
  remote "$manager" docker service update --detach --no-resolve-image \
    --update-order stop-first --update-failure-action pause --image "$image" "$service"

  deadline=$((SECONDS + 480))
  while true; do
    state=$(remote "$manager" docker service inspect --format '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}' "$service")
    if [[ "$state" == paused || "$state" == rollback_* || $SECONDS -ge $deadline ]]; then
      echo "::error::$service did not converge (Swarm state: $state)"
      remote "$manager" docker service ps --no-trunc "$service" || true
      exit 1
    fi
    if [[ "$state" == completed ]]; then
      cid=$(container_id "$node")
      if [[ -n "$cid" ]] &&
         [[ $(remote "$node" docker inspect --format '{{.State.Health.Status}}' "$cid") == healthy ]] &&
         cluster_ready "$node" "$cid" "$IMAGE_VERSION"; then
        echo "$service is healthy and all five members are online"
        break
      fi
    fi
    sleep 10
  done
done

for node in "${nodes[@]}"; do
  cid=$(container_id "$node")
  cluster_ready "$node" "$cid" "$IMAGE_VERSION"
done
echo "All five SZ RabbitMQ nodes are running $IMAGE_VERSION"
