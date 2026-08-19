# tyk-shared-response-cache

A Tyk **post-auth Go plugin** that makes the gateway's response cache **shared across all API keys**
instead of segmented per key — so one upstream call can serve every consumer, while each consumer is
still counted and billed for every request they make.

Useful when many consumers request the same data (reference data, forecasts, catalogues, pricing
feeds) and you're paying per upstream call but charging per API call.

```
                 without                              with
  key A ──▶ cache entry A ──▶ upstream       key A ──┐
  key B ──▶ cache entry B ──▶ upstream       key B ──┼─▶ one cache entry ──▶ upstream (once)
  key C ──▶ cache entry C ──▶ upstream       key C ──┘
```

Measured on a real deployment: **25 consumer requests → 5 upstream calls**, with all 25 still
recorded and billable per consumer.

## Why a plugin is needed

Tyk builds its response-cache key from the auth token (`gateway/mw_redis_cache.go`):

```go
token := ctxGetAuthToken(r)
if token == "" { token = request.RealIP(r) }
...
return m.Spec.APIID + keyName + reqChecksum   // keyName == token
```

The token is concatenated in unconditionally, and there is **no configuration flag to exclude it**
(`cacheByHeaders` only *adds* to the key). So every key gets its own cache entry.

This plugin runs on the `post_key_auth` hook — after authentication, before the cache middleware —
and replaces **only** the auth token in the request context with a constant. The cache middleware
then computes the same key for every consumer.

It deliberately does **not** touch the session (`ctx.SessionData`): consumer limits, access rights,
alias and metadata all survive. It specifically does not call `ctx.SetSession`, which would
overwrite both the session and the token (`ctx/ctx.go:102`) and lose the consumer's identity.

## What still works, and what doesn't

Verified on Tyk Gateway 5.14.0 with two real portal-issued keys and a 25-request workload.

| | Result |
|---|---|
| Cache shared across keys | ✅ one entry serves all consumers |
| Quota counted per consumer | ✅ keyed on `session.KeyID`, untouched by the plugin |
| `quota_remaining` visible to the consumer | ✅ |
| Per-consumer usage data (analytics) | ✅ but see below — **not** via `apikey` |
| Rate limiting per consumer | ❌ **shared** — the one real loss |

**Rate limiting becomes shared.** `mw_rate_limiting.go:62` keys the rate limiter on the same context
value this plugin overwrites (`rateLimitKey := ctxGetAuthToken(r)`), so one consumer's burst counts
against everyone's rate limit. There is no fix from inside the plugin. If per-consumer rate limiting
is a hard requirement, use the two-API config approach instead (a consumer-facing API proxying over
HTTP to a cached hop authenticated by a single shared service key).

**Quota is unaffected — do NOT "fix" it with `rate_limit_pattern`.** Quota keys off
`session.KeyID` (`session_manager.go:462-468`), which this plugin never touches, so it is already
per consumer with no configuration. Setting `rate_limit_pattern` in key metadata forces `quotaKey`
to a custom value, moving the counter off the standard key — after which `quota_remaining` reads
`None` and consumers can no longer see their remaining quota in a developer portal.

**Usage data survives, but not on `apikey`.** `handler_success.go:203` reads the overwritten token,
so the analytics record's `apikey` collapses to the shared constant. The session is untouched, so
session-derived fields — `alias`, policy tags, and the `portal-app-N` tag that a Tyk developer
portal emits — remain per consumer, and that is what portal/Dashboard usage reporting aggregates on.

> **Don't verify billing by grouping on `apikey`.** It shows a single bucket and looks like total
> data loss. Group on the portal-app tag or alias, or just export the per-developer usage CSV.

## Build

The plugin ABI must match the gateway **exactly** — same version *and* same edition (`-ee` for
Enterprise). Cross-compile arguments are positional: `<name>.so <build_id> <GOOS> <GOARCH>`, and the
compiler image itself must run as `linux/amd64` (it is an amd64 cross-build environment; required on
macOS).

```bash
# arm64 gateway (Apple Silicon / Graviton), Enterprise edition
docker run --rm -v "$(pwd)":/plugin-source --platform=linux/amd64 \
  tykio/tyk-plugin-compiler-ee:v5.14.0 shared-response-cache.so "" linux arm64

# amd64 gateway, OSS edition
docker run --rm -v "$(pwd)":/plugin-source \
  tykio/tyk-plugin-compiler:v5.14.0 shared-response-cache.so
```

Produces `shared-response-cache_v5.14.0_linux_arm64.so`. The gateway resolves that filename from the
plain path automatically — `{dir}/{name}_{version}_{GOOS}_{GOARCH}.so`
(`goplugin/plugin_name_builder.go`) — so API definitions reference `shared-response-cache.so`.

A wrong-architecture or wrong-edition build will not load. Rebuild on every gateway upgrade.
`.so` files are gitignored.

## Deploy

The gateway needs the `.so` on disk. A ConfigMap won't work (1MB limit).

- **Kubernetes, production:** bake it into a gateway image (`FROM tykio/tyk-gateway-ee:<version>`,
  `COPY` the `.so`), or use an init container that fetches it onto an `emptyDir`.
- **Kubernetes, local (kind / docker-desktop):** a `hostPath` volume works, since the node is your
  machine.
- **Docker Compose:** bind-mount the directory to `/opt/tyk-gateway/plugins`.

Helm values for the Tyk chart:

```yaml
tyk-gateway:
  extraVolumes:
    - name: go-plugins
      hostPath: { path: /path/to/tyk-shared-response-cache, type: Directory }
  extraVolumeMounts:
    - name: go-plugins
      mountPath: /opt/tyk-gateway/plugins
      readOnly: true
```

## Wire it to an API

Tyk OAS, under `x-tyk-api-gateway.middleware.global`:

```json
{
  "pluginConfig": { "driver": "goplugin" },
  "postAuthenticationPlugins": [
    {
      "enabled": true,
      "functionName": "SharedCacheKey",
      "path": "/opt/tyk-gateway/plugins/shared-response-cache.so"
    }
  ],
  "cache": {
    "enabled": true,
    "timeout": 300,
    "cacheAllSafeRequests": true,
    "cacheResponseCodes": [200]
  }
}
```

**`pluginConfig.driver` is required.** Without it the gateway logs
`level=error message="Unsupported driver ''" prefix=coprocess` and returns **500 on every request**,
while still reporting "API Loaded" at startup — it fails at request time, not load time.

Tyk Classic equivalent: `custom_middleware.driver: "goplugin"` with the function under
`custom_middleware.post_key_auth[]`.

## Verify

```bash
./test-shared-cache.sh <URL> <KEY_A> <KEY_B>
```

`URL` is any cacheable GET endpoint on an API with the plugin enabled. The two keys must belong to
**different** consumers — the script refuses identical keys, because a key hitting its own cache
entry proves nothing.

```
-- consumer A (first request, expect MISS) --
   A -> MISS 200
-- consumer B, DIFFERENT key, same URL (expect HIT) --
   B -> HIT 200
-- consumer A again (expect HIT: A shares the same entry, not a private one) --
   A -> HIT 200

-- results --
  PASS  consumer A got a fresh response (cache was cold)
  PASS  cache is SHARED: consumer B hit the entry warmed by consumer A
  PASS  consumer A also serves from the shared entry on its next request
  PASS  exactly 1 cache entry created for 2 consumers (per-key caching would create 2)
  PASS  cache key contains the shared constant, not a consumer's token
  PASS  consumer A billed for both its requests (1 miss + 1 hit)
  PASS  consumer B billed for its request (a cache hit)
```

Exits non-zero on failure, so it doubles as a post-upgrade regression check — worth running after
any gateway version bump, since the plugin ABI is version-locked.

Optional environment, each unlocking extra assertions:

| Variable | Enables | Default |
|---|---|---|
| `REDIS_CMD` | cache-entry count (**the authoritative check**) | `kubectl exec -n tyk tyk-redis-master-0 -- redis-cli` |
| `GW_SECRET` | per-consumer billing assertions | unset |
| `GW` | gateway base URL for the management API | derived from `URL` |

```bash
# Docker Compose
REDIS_CMD="docker exec tyk-redis redis-cli" ./test-shared-cache.sh "$URL" "$KEY_A" "$KEY_B"
```

Without `REDIS_CMD` the script can't clear the cache first, so it reports those checks as SKIP
rather than failing — consumer B's HIT still proves sharing, since with per-key caching B could
never hit an entry warmed by A.

> **Never judge a cache hit by response time.** If a CDN sits in front of your upstream, a repeat
> request can return an identical body fast enough to look exactly like a Tyk cache hit while Tyk's
> cache is still segmented per key. This mistake was made during development. Count the Redis
> entries — that is what the script asserts on.

Note the script **clears the gateway's response cache** when Redis is reachable, so run it on a
test or demo environment rather than production.

## Query parameters

Nothing to configure. The cache key includes the full request URL, so `units`, `format`, `language`,
version/duration path segments etc. each get their own entry, and each entry is still shared across
consumers.

Two things to know:

- **Parameter order matters.** The key uses the raw URL string with no normalisation, so
  `?a=1&b=2` and `?b=2&a=1` are different entries. Same data, two upstream calls. If that hurts,
  normalise with a URL rewrite — rewrite middleware runs *before* the cache middleware.
- **Cardinality multiplies.** Every combination of parameters is its own entry, so hit rate depends
  heavily on how uniform your consumers' requests are.

## Compatibility

Developed and verified against **Tyk Gateway 5.14.0 (Enterprise)**. The middleware-chain ordering
and context-key behaviour it relies on are internal, so re-verify on major gateway upgrades — the
Redis entry-count test above is the check that matters.
