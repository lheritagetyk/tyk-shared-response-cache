// Package main implements a Tyk post-auth Go plugin that makes the gateway's response
// cache SHARED across developers instead of segmented per API key.
//
// WHY THIS EXISTS
//
// Tyk builds its response-cache key from the auth token (gateway/mw_redis_cache.go):
//
//	token := ctxGetAuthToken(r)
//	if token == "" { token = request.RealIP(r) }
//	return m.Spec.APIID + keyName + reqChecksum   // keyName == token
//
// so every consumer gets their own cache entry and the upstream is hit once per key.
// This plugin runs on the post_key_auth hook — after authentication, before the cache
// middleware — and replaces ONLY the auth token in the request context with a constant.
// The cache middleware then computes the same key for every developer: one shared entry.
//
// WHAT IT DELIBERATELY DOES NOT TOUCH
//
// The session (ctx.SessionData) is left exactly as authentication set it, so the
// developer's own limits, access rights and alias remain intact. We do not call
// ctx.SetSession, because that would overwrite BOTH SessionData and AuthToken
// (ctx/ctx.go:102) and lose the developer's identity entirely.
//
// KNOWN CONSEQUENCES — read before deploying
//
//  1. RATE LIMITING becomes SHARED. gateway/mw_rate_limiting.go:62 keys the rate limiter
//     on the same context value this hook overwrites:
//         rateLimitKey := ctxGetAuthToken(r)
//     so one consumer's burst counts against every consumer's rate limit. Not fixable from
//     inside the plugin. This is the only real functional loss.
//
//  2. QUOTA IS FINE. Quota keys off session.KeyID (session_manager.go:462-468), which this
//     plugin does not touch, so it stays per consumer with no configuration.
//     Do NOT set "rate_limit_pattern" key metadata to "fix" quota: it forces quotaKey to a
//     custom value, moving the counter off the standard key, after which quota_remaining
//     reads None and consumers can no longer see their remaining quota.
//
//  3. ANALYTICS: handler_success.go:203 also reads ctxGetAuthToken(r), so the record's
//     apikey field collapses to SharedCacheToken below. Session-derived fields are NOT
//     affected — alias, policy tags and a developer portal's portal-app-N tag stay per
//     consumer, and that is what portal/Dashboard usage reporting aggregates on.
//     Per-consumer billing works; just don't verify it by grouping on apikey.
package main

import (
	"context"
	"net/http"

	"github.com/TykTechnologies/tyk/ctx"
	"github.com/TykTechnologies/tyk/log"
)

var logger = log.Get()

// SharedCacheToken is the constant substituted for the consumer's token when building
// the cache key. Its only job is to be identical for every request on this API. It is not
// a credential and grants nothing — authentication has already completed by this point.
const SharedCacheToken = "shared-response-cache"

// SharedCacheKey is the post_key_auth hook. Wire it up with:
//
//	"postAuthenticationPlugins": [{
//	  "enabled": true,
//	  "functionName": "SharedCacheKey",
//	  "path": "/opt/tyk-gateway/plugins/shared-response-cache.so"
//	}]
func SharedCacheKey(rw http.ResponseWriter, r *http.Request) {
	original := ctx.GetAuthToken(r)
	if original == "" {
		// Keyless request, or an auth method that never populated the context. Leaving it
		// alone means the cache middleware falls back to RealIP, which is its normal
		// keyless behaviour — better than inventing a shared key on an unauthenticated API.
		logger.Warn("shared-response-cache: no auth token in context, leaving cache key untouched")
		return
	}

	if original == SharedCacheToken {
		return // already applied (e.g. re-entrant chain); nothing to do
	}

	// Replace ONLY the auth token. SessionData is untouched.
	*r = *r.WithContext(context.WithValue(r.Context(), ctx.AuthToken, SharedCacheToken))

	logger.Debug("shared-response-cache: cache key collapsed to shared token")
}

func main() {}
