#!/usr/bin/env bash
# Offline regression test. Run from repository root.
set -euo pipefail
testdir=$(mktemp -d)
trap 'rm -rf "$testdir"' EXIT
export PATH="$testdir:$PATH" TARGET_VERSION=1.31.11
export SERVER_HOSTNAMES=sz-1.xhc-bot.com,us-4.xhc-bot.com,shiyan.xhc-bot.com
export LOG="$testdir/hosts"
cat > "$testdir/gh" <<'EOF'
#!/usr/bin/env bash
set -eu
if [[ $1 == api ]]; then
    if [[ $2 == */ip2region/* && ${MISSING:-} == yes ]]; then
        echo '{"message":"Not Found"}'
        exit 1
    fi
    name=${2##*/}
    file=${name%-*}-linux-amd64.so
    digest=$(printf module | sha256sum | cut -d' ' -f1)
    printf '{"assets":[{"name":"%s","digest":"sha256:%s","state":"uploaded"}]}' "$file" "$digest"
else
    printf '%s' "${PAYLOAD:-module}" > "$9/$7"
fi
EOF
cat > "$testdir/ssh" <<'EOF'
#!/usr/bin/env bash
for arg; do
    case $arg in
        root@*) echo "$arg" >> "$LOG" ;;
    esac
done
[[ $* != *us-4.xhc-bot.com* ]] || exit 255
tar tzf - >/dev/null
EOF
chmod +x "$testdir/gh" "$testdir/ssh"
deploy=software/nginx/ci/deploy.sh
MISSING=yes bash "$deploy"
[[ ! -e $LOG ]]
if PAYLOAD=corrupt bash "$deploy"; then exit 1; fi
[[ ! -e $LOG ]]
if bash "$deploy" > "$testdir/output"; then exit 1; fi
[[ $(wc -l < "$LOG") -eq 3 ]]
grep -Fx 'shiyan.xhc-bot.com verified' "$testdir/output"
grep -Fx '::error::Failed hosts: us-4.xhc-bot.com' "$testdir/output"
echo 'Offline tests passed'
