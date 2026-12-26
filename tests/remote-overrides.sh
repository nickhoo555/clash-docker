#!/bin/sh
# Run from any directory. No host ports, live subscriptions or host config mounts.
set -eu
cd "$(dirname "$0")/.."
image=${MIHOMO_IMAGE:-metacubex/mihomo:v1.19.34}

docker run --rm -i --network none --entrypoint /bin/sh \
  -v "$PWD/config/mihomo/start-mihomo.sh:/config/start-mihomo.sh:ro" \
  -v "$PWD/config/mihomo/configs/remote/example.override.yaml.example:/tmp/example:ro" \
  "$image" -seu <<'TEST'
remote=/config/configs/remote
cache=/config/configs/cache/home.yaml
candidate=/config/configs/cache/.home.yaml.new
override=$remote/home.override.yaml
mkdir -p "$remote" /tmp/bin
echo https://example.invalid/home > "$remote/home.url"
export MIHOMO_CONFIG=remote:home MIHOMO_CONFIG_UPDATE_INTERVAL=0

# Substitute only the subscription transport. Run the real validator and daemon.
cat >/tmp/bin/wget <<'FETCH'
#!/bin/sh
while [ "$#" -gt 0 ] && [ "$1" != -O ]; do shift; done
cp /tmp/subscription "$2"
FETCH
chmod +x /tmp/bin/wget
export PATH="/tmp/bin:$PATH"

cat >/tmp/subscription <<'YAML'
---
mixed-port: 0
allow-lan: false
proxies: []
rules:
  - DOMAIN,one.example,DIRECT
  - MATCH,REJECT
YAML

expect_api() {
  for _ in $(seq 1 60); do
    if busybox wget -qO- "http://127.0.0.1:9090/$1" 2>/dev/null | grep -Fq "$2"; then
      return 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  echo "expected $2 in /$1" >&2
  cat /tmp/start.log >&2
  exit 1
}

check_runtime() {
  sh /config/start-mihomo.sh >/tmp/start.log 2>&1 &
  pid=$!
  expect_api configs "\"mixed-port\":$1,"
  expect_api configs "\"allow-lan\":$2"
  expect_api rules "\"payload\":\"$3\""
  kill "$pid"
  wait "$pid" 2>/dev/null || :
  test ! -e "$candidate"
  test ! -e "$candidate.merged"
}

check_runtime 0 false one.example
cmp /tmp/subscription "$cache"
echo 'ok: without an override the download is unchanged'

cp /tmp/example "$override"
check_runtime 7890 true one.example
echo 'ok: local values win and remote rules survive'

sed -i 's/one.example/two.example/' /tmp/subscription
sed -i 's/^proxies: \[\]/proxy-providers: {}/' /tmp/subscription
check_runtime 7890 true two.example
cp "$cache" /tmp/good
check_runtime 7890 true two.example
cmp /tmp/good "$cache"
echo 'ok: updated rules, stable cache on repeat'

echo 'mixed-port: [' > "$override"
check_runtime 7890 true two.example
cmp /tmp/good "$cache"
grep -q 'using cached remote config' /tmp/start.log
echo 'ok: bad override keeps the last good config'

cp /tmp/example "$override"
cp /tmp/subscription /tmp/full
echo 'proxies: []' >/tmp/subscription
check_runtime 7890 true two.example
cmp /tmp/good "$cache"
grep -q 'using cached remote config' /tmp/start.log
echo 'ok: node-only response cannot replace the cached config'

# Another name must not fall back to home's cache.
cp "$remote/home.url" "$remote/office.url"
cp /tmp/example "$remote/office.override.yaml"
if MIHOMO_CONFIG=remote:office timeout 3 sh /config/start-mihomo.sh >/tmp/office.log 2>&1; then
  exit 1
fi
grep -q 'no valid cached config is available: remote:office' /tmp/office.log
echo 'ok: an invalid first download fails closed for a new name'

# Here the test shell is PID 1. Forward the refresh loop's signal to the daemon.
cp /tmp/full /tmp/subscription
trap 'kill -HUP "$pid"' HUP
MIHOMO_CONFIG_UPDATE_INTERVAL=1 sh /config/start-mihomo.sh >/tmp/start.log 2>&1 &
pid=$!
expect_api rules two.example
sed -i 's/two.example/three.example/' /tmp/subscription
expect_api rules three.example
expect_api configs '"mixed-port":7890,'
sed -i 's/allow-lan: true/allow-lan: false/' "$override"
expect_api configs '"allow-lan":false'
echo 'ok: changing either layer triggers a live reload'
mv "$override" /tmp/removed
expect_api configs '"mixed-port":0,'
cmp /tmp/subscription "$cache"
echo 'ok: removing the override restores the unmodified subscription'
TEST
