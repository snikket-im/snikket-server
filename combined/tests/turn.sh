#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
image=${SNIKKET_TEST_IMAGE:-snikket-combined:test}
name=snikket-combined-turn-$(date +%s)-$$
volume=$(docker volume create)
cleanup() {
    result=$?
    if [ "$result" != 0 ]; then docker logs "$name" >&2 || true; fi
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker volume rm "$volume" >/dev/null
    docker network rm "$name" >/dev/null 2>&1 || true
    exit "$result"
}
trap cleanup EXIT
# coturn needs an address that is not private. This range is reserved for documentation.
docker network create --subnet 192.0.2.0/24 "$name" >/dev/null
docker run -d --name "$name" --network "$name" --network-alias example.test \
    -v "$volume:/snikket" -e SNIKKET_DOMAIN=example.test \
    -e SNIKKET_ADMIN_EMAIL=admin@example.test \
    -e SNIKKET_TWEAK_CERT_MANAGER=0 -e SNIKKET_TWEAK_WEB_PROXY=0 "$image" >/dev/null
for attempt in {1..60}; do
    if docker exec "$name" pgrep -u turnserver -x turnserver >/dev/null 2>&1; then break; fi
    sleep 1
done
sleep 2
# Relay through coturn with credentials derived the way Prosody derives them.
relay() {
    docker exec "$name" bash -c '
        user=$(( $(date +%s) + 3600 ))
        password=$(printf %s "$user" | openssl dgst -sha1 -hmac "$(cat /snikket/prosody/turn-auth-secret-v2)" -binary | base64)
        turnutils_uclient -y -n 20 -m 2 -l 200 -z 50 -u "$user" -w "$password" "$@" example.test 2>&1' relay "$@" \
        | grep -F 'Total lost packets 0 ' >/dev/null
}
relay
relay -t
relay -t -S -p 5349
docker exec "$name" bash -c '! tr "\0" " " < /proc/$(pgrep -o -x turnserver)/cmdline | grep -q static-auth-secret'
echo 'PASS TURN relay over UDP, TCP and TLS as the turnserver user'
