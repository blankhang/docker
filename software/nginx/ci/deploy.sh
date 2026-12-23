#!/usr/bin/env bash
# Run from the repository root on a GitHub Linux runner.
set -euo pipefail
version=${TARGET_VERSION:?}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
src=software/nginx/ci
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
declare -a hashes=()
for module in geoip2 ip2region; do
    workflow=".github/workflows/docker-image-nginx-$module.yml"
    ref=$(awk -v key="${module}_REF:" '$1 == toupper(key) && NF == 2 {print $2; exit}' "$workflow")
    [[ $ref =~ ^[0-9a-f]{40}$ ]]
    tag="nginx-$module-nginx-$version-${ref:0:7}"
    file="nginx-$module-nginx-$version-linux-amd64.so"
    repo=blankhang/$module
    # Either workflow can finish first. The second one deploys the pair.
    if ! gh api "repos/$repo/releases/tags/$tag" > "$tmp/meta"; then
        if jq -e '.message == "Not Found"' "$tmp/meta" >/dev/null; then
            echo "::notice::Waiting for $repo release $tag"
            exit 0
        fi
        exit 1
    fi
    digest=$(jq -er --arg file "$file" '.assets[] | select(.name == $file and .state == "uploaded") | .digest' "$tmp/meta")
    [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]]
    gh release download "$tag" --repo "$repo" --pattern "$file" --dir "$tmp"
    hashes+=("${digest#sha256:}")
    printf '%s  %s\n' "${digest#sha256:}" "$tmp/$file" | sha256sum -c -
done

cp "$src/upgrade.sh" "$tmp/"
COPYFILE_DISABLE=1 tar -C "$tmp" -czf "$tmp/modules.tar.gz" upgrade.sh nginx-{geoip2,ip2region}-nginx-"$version"-linux-amd64.so
opts=(-p 9117 -o BatchMode=yes -o ConnectTimeout=12 -o ServerAliveInterval=15
      -o ServerAliveCountMax=3 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$src/known_hosts")
if [[ -n ${SSH_PRIVATE_KEY:-} ]]; then
    printf '%s\n' "$SSH_PRIVATE_KEY" > "$tmp/key"
    chmod 600 "$tmp/key"
    unset SSH_PRIVATE_KEY
    opts+=(-i "$tmp/key" -o IdentitiesOnly=yes)
fi

# Keep the active module inodes untouched. Only install verified files under new names.
remote=$(cat <<'REMOTE'
set -eu
work=$(mktemp -d /docker/nginx/ip/.incoming.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
cd "$work"
tar xzf -
geo=nginx-geoip2-nginx-$1-linux-amd64.so
region=nginx-ip2region-nginx-$1-linux-amd64.so
printf '%s  %s\n' "$2" "$geo" "$3" "$region" | sha256sum -c --quiet
for file in "$geo" "$region"; do
    if test -e "../$file"; then
        cmp "$file" "../$file"
    else
        chmod 755 "$file"
        mv "$file" "../$file"
    fi
done
bash upgrade.sh "$@"
REMOTE
)
failed=()
IFS=, read -ra hosts <<< "${SERVER_HOSTNAMES:?}"
for host in "${hosts[@]}"; do
    host=${host//[[:space:]]/}
    [[ -n $host ]] || continue
    echo "==> $host ($version)"
    if [[ $host =~ ^[a-z0-9-]+\.xhc-bot\.com$ ]] &&
        ssh "${opts[@]}" "root@$host" "set -- $version ${hashes[*]}; $remote" < "$tmp/modules.tar.gz"; then
        echo "$host verified"
    else
        failed+=("$host")
        echo "::warning::Failed on $host; continuing"
    fi
done
if (( ${#failed[@]} )); then
    echo "::error::Failed hosts: ${failed[*]}"
    exit 1
fi
