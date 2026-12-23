#!/usr/bin/env bash
# Run as root on an nginx.org Ubuntu host. Arguments: version, GeoIP2 SHA256, ip2region SHA256.
set -Eeuo pipefail
export LC_ALL=C
target=$1
[[ $target =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $2 =~ ^[a-f0-9]{64}$ && $3 =~ ^[a-f0-9]{64}$ ]]
[[ $(dpkg --print-architecture) == amd64 ]]
exec 9>/run/lock/nginx-ip-upgrade.lock
flock -w 120 9
conf=/etc/nginx/nginx.conf
dir=/docker/nginx/ip
geo=$dir/nginx-geoip2-nginx-$target-linux-amd64.so
region=$dir/nginx-ip2region-nginx-$target-linux-amd64.so
printf '%s  %s\n' "$2" "$geo" "$3" "$region" | sha256sum -c --quiet
old=$(dpkg-query -W -f='${Version}' nginx)
current=${old%%-*}
[[ $current =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
[[ $(nginx -v 2>&1) == "nginx version: nginx/$current" ]]
systemctl is-active --quiet nginx
nginx -t -q
verify() {
    local pid
    pid=$(systemctl show nginx -p MainPID --value)
    systemctl is-active --quiet nginx &&
    cmp -s /usr/sbin/nginx "/proc/$pid/exe" &&
    grep -Fq "$geo" "/proc/$pid/maps" &&
    grep -Fq "$region" "/proc/$pid/maps" &&
    grep -Fq "$dir/GeoLite2-City.mmdb" "/proc/$pid/maps" &&
    pgrep -P "$pid" -f 'nginx: worker process' >/dev/null
}
if [[ $current == "$target" ]]; then
    verify
    echo "Already active: $target"
    exit 0
fi
dpkg --compare-versions "$current" lt "$target" || { echo "Skipping downgrade from $current"; exit 0; }
if apt-mark showhold | grep -x nginx; then echo 'nginx is held'; exit 1; fi
[[ -s $dir/ip2region_v4.xdb && -s $dir/GeoLite2-City.mmdb && ! -L $conf ]]
# Refresh only the nginx.org index and never select an unmatched package.
source_list=/etc/apt/sources.list.d/nginx.list
candidate() { apt-cache policy nginx | awk '/Candidate:/ {print $2}'; }
pkg=$(candidate)
if [[ $pkg != "$target"-* && -f $source_list ]]; then
    apt-get -qq -o Acquire::Retries=1 -o Acquire::https::Timeout=20 -o Dir::Etc::sourcelist="$source_list" -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0 update
    pkg=$(candidate)
fi
[[ $pkg == "$target"-* ]] || { echo "Candidate $pkg does not match $target"; exit 1; }
backup=$(mktemp -d /root/nginx-ip-backup.XXXXXXXX)
echo "$current -> $target backup=$backup"
cd "$backup"
cp -p "$conf" original
apt-get -qq -o Acquire::Retries=1 -o Acquire::https::Timeout=20 download "nginx=$old"
apt-get -qq -o Acquire::Retries=1 -o Acquire::https::Timeout=20 download "nginx=$pkg"
dpkg-deb -x "nginx_${old}_amd64.deb" previous
cmp previous/usr/sbin/nginx /usr/sbin/nginx
dpkg-deb -x "nginx_${pkg}_amd64.deb" next
sed "/^load_module .*nginx\\/ip\\//s/-${current//./\\.}-linux-amd64/-$target-linux-amd64/" original > candidate.conf
for so in "$geo" "$region"; do grep -Fxq "load_module $so;" candidate.conf; done
testconf=$(mktemp /etc/nginx/xhc-test.XXXXXXXX)
trap 'unlink "$testconf"' EXIT
cp candidate.conf "$testconf"
next/usr/sbin/nginx -t -q -c "$testconf"
cmp original "$conf"

replace_config() {
    cp -p original "$conf.next.$$"
    cat "$1" > "$conf.next.$$"
    mv -f "$conf.next.$$" "$conf"
}
rollback() {
    trap - ERR
    echo "Restoring $old from $backup" >&2
    replace_config original
    dpkg --force-confold -i "nginx_${old}_amd64.deb" >rollback.log 2>&1
    systemctl daemon-reload
    nginx -t
    systemctl restart nginx
    exit 1
}
trap rollback ERR
replace_config candidate.conf
dpkg --force-confold -i "nginx_${pkg}_amd64.deb" >install.log 2>&1
systemctl daemon-reload
nginx -t -q
if ! verify; then systemctl restart nginx; fi
sleep 3
verify || rollback
trap - ERR
echo "Active: $target (both modules verified)"
