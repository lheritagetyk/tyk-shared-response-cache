#!/usr/bin/env bash
# Prove tyk-shared-response-cache is working:
#   one cached response serves every API key, and every key is still billed for every request.
#
#   ./test-shared-cache.sh <URL> <KEY_A> <KEY_B>
#
#   URL      any cacheable GET endpoint on an API that has the plugin + cache enabled
#   KEY_A/B  two keys belonging to DIFFERENT consumers (identical keys prove nothing)
#
# Optional environment:
#   GW_SECRET   gateway secret -> enables the per-consumer billing assertions
#   GW          gateway base URL for the management API (default: derived from URL)
#   REDIS_CMD   how to reach redis-cli, e.g.
#               "kubectl exec -n tyk tyk-redis-master-0 -- redis-cli"   (default)
#               "docker exec tyk-redis redis-cli"
#               "redis-cli -h localhost"
#
# Exits non-zero if any assertion fails, so it works as a CI / post-upgrade regression check.
set -uo pipefail

URL="${1:-}"; KEY_A="${2:-}"; KEY_B="${3:-}"
REDIS_CMD="${REDIS_CMD:-kubectl exec -n tyk tyk-redis-master-0 -- redis-cli}"

if [ -z "$URL" ] || [ -z "$KEY_A" ] || [ -z "$KEY_B" ]; then
  echo "usage: $0 <URL> <KEY_A> <KEY_B>" >&2
  echo "example: $0 'http://localhost:8080/my-api/resource?id=1' \$KEY_A \$KEY_B" >&2
  exit 2
fi
if [ "$KEY_A" = "$KEY_B" ]; then
  echo "ERROR: both keys are identical. This test needs two different consumers —" >&2
  echo "       the same key would hit its own cache entry and prove nothing." >&2
  exit 2
fi

GW="${GW:-$(printf '%s' "$URL" | sed -E 's#^(https?://[^/]+).*#\1#')}"

# NOTE: we deliberately do NOT append a cache-busting query parameter. It would change the
# cache key (good) but many upstreams reject unknown parameters with a 400 (bad). Instead we
# clear the cache when Redis is reachable, and degrade gracefully when it isn't.

pass=0; fail=0; skip=0
ok()   { echo "  PASS  $1"; pass=$((pass+1)); }
bad()  { echo "  FAIL  $1"; fail=$((fail+1)); }
note() { echo "  SKIP  $1"; skip=$((skip+1)); }

# HIT when the gateway served from cache (X-Tyk-Cached-Response: 1)
call() { # $1=key -> "HIT <code>" | "MISS <code>"
  local hdrs code
  hdrs="$(curl -sD- -o /dev/null -m 30 "$URL" -H "Authorization: $1")"
  code="$(printf '%s' "$hdrs" | awk 'NR==1{print $2}')"
  if printf '%s' "$hdrs" | grep -qi 'x-tyk-cached-response'; then echo "HIT $code"; else echo "MISS $code"; fi
}

redis_ok=0
if $REDIS_CMD PING >/dev/null 2>&1; then redis_ok=1; fi
cache_keys() { $REDIS_CMD --scan --pattern 'cache-*' 2>/dev/null; }

quota() { # $1=key -> quota_remaining, empty when unavailable
  [ -n "${GW_SECRET:-}" ] || return 0
  curl -s -m 10 -H "x-tyk-authorization: $GW_SECRET" "$GW/tyk/keys/$1" \
    | python3 -c 'import sys,json
try: print(json.load(sys.stdin).get("quota_remaining",""))
except Exception: print("")' 2>/dev/null
}

echo "=============================================================="
echo " tyk-shared-response-cache — verification"
echo "=============================================================="
echo " URL   : $URL"
echo " redis : $([ $redis_ok -eq 1 ] && echo "reachable" || echo "unreachable (entry-count check skipped)")"
echo " quota : $([ -n "${GW_SECRET:-}" ] && echo "GW_SECRET set" || echo "GW_SECRET unset (billing checks skipped)")"
echo

# Clear the response cache so consumer A's request is a genuine MISS.
# This clears the cache for ALL APIs on this gateway — fine on a test/demo environment.
before_keys=""
if [ $redis_ok -eq 1 ]; then
  cache_keys | xargs -r $REDIS_CMD DEL >/dev/null 2>&1
  before_keys="$(cache_keys | sort)"
fi

qa0="$(quota "$KEY_A")"; qb0="$(quota "$KEY_B")"

echo "-- consumer A (first request, expect MISS) --"
ra="$(call "$KEY_A")"; echo "   A -> $ra"
echo "-- consumer B, DIFFERENT key, same URL (expect HIT) --"
rb="$(call "$KEY_B")"; echo "   B -> $rb"
echo "-- consumer A again (expect HIT: A shares the same entry, not a private one) --"
ra2="$(call "$KEY_A")"; echo "   A -> $ra2"
echo
echo "-- results --"

case "$ra" in
  MISS\ 200) ok "consumer A got a fresh response (cache was cold)" ;;
  HIT\ *)
    if [ $redis_ok -eq 1 ]; then
      bad "consumer A got a cache HIT straight after a flush — unexpected"
    else
      # Without Redis we cannot clear the cache first. Consumer B's HIT below still proves
      # sharing: with per-key caching, B could never hit an entry warmed by A.
      note "consumer A hit a pre-existing entry (no Redis to flush first) — not a failure"
    fi ;;
  *)         bad "consumer A request failed: $ra" ;;
esac

case "$rb" in
  HIT\ 200)  ok "cache is SHARED: consumer B hit the entry warmed by consumer A" ;;
  MISS\ 200) bad "cache NOT shared: consumer B missed. Check the plugin is loaded and that
                 pluginConfig.driver is set to \"goplugin\"" ;;
  *)         bad "consumer B request failed: $rb" ;;
esac

case "$ra2" in
  HIT\ 200)  ok "consumer A also serves from the shared entry on its next request" ;;
  MISS\ 200) bad "consumer A missed on its second request — cache not being written?" ;;
  *)         bad "consumer A second request failed: $ra2" ;;
esac

if [ $redis_ok -eq 1 ]; then
  # only the entries created by THIS run
  new_keys="$(comm -13 <(printf '%s\n' "$before_keys") <(cache_keys | sort))"
  n="$(printf '%s\n' "$new_keys" | grep -c . )"
  if [ "$n" -eq 1 ]; then
    ok "exactly 1 cache entry created for 2 consumers (per-key caching would create 2)"
  else
    bad "expected 1 new cache entry, found $n"
    printf '%s\n' "$new_keys" | sed 's/^/        /'
  fi
  if printf '%s' "$new_keys" | grep -q 'shared-response-cache'; then
    ok "cache key contains the shared constant, not a consumer's token"
  else
    bad "cache key does not contain 'shared-response-cache' — plugin not applied to this API?"
    printf '%s\n' "$new_keys" | sed 's/^/        /'
  fi
else
  note "cache entry count (set REDIS_CMD to enable — this is the authoritative check)"
fi

if [ -n "$qa0" ] && [ -n "$qb0" ]; then
  ua=$(( qa0 - $(quota "$KEY_A") )); ub=$(( qb0 - $(quota "$KEY_B") ))
  [ "$ua" -eq 2 ] && ok "consumer A billed for both its requests (1 miss + 1 hit)" || bad "consumer A quota moved by $ua, expected 2"
  [ "$ub" -eq 1 ] && ok "consumer B billed for its request (a cache hit)"          || bad "consumer B quota moved by $ub, expected 1"
else
  note "per-consumer billing (set GW_SECRET to enable)"
fi

echo
echo "=============================================================="
echo " $pass passed, $fail failed, $skip skipped"
echo "=============================================================="

if [ "$fail" -eq 0 ] && [ "$skip" -gt 0 ]; then
  echo
  echo "NOTE: never rely on response times to judge a cache hit — a CDN in front of your"
  echo "      upstream can return an identical body fast enough to look like a Tyk cache hit"
  echo "      while Tyk's cache is still segmented per key. Count the Redis entries."
fi

[ "$fail" -eq 0 ] || exit 1
