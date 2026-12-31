package derp

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"sync"
	"time"

	"tailscale.com/net/dnsfallback"
	"tailscale.com/tailcfg"
)

// DefaultDERPMapURL is Tailscale's stable global DERP map endpoint.
// tailcat.dev failed DNS resolution on Windows test networks, whereas this
// endpoint serves the full multi-region DERP map used by tailcat.
const DefaultDERPMapURL = "https://controlplane.tailscale.com/derpmap/default"

// StaticFallbackDERPMap returns a copy of Tailscale's bundled multi-region
// fallback DERP map with all global regions intact (never locked to a single
// region such as Region 1).
func StaticFallbackDERPMap() *tailcfg.DERPMap {
	dm := dnsfallback.GetDERPMap()
	if dm == nil || len(dm.Regions) == 0 {
		return nil
	}
	return dm.Clone()
}

// FallbackCache implements tailcat.DERPMapCache. Before a live map has been
// fetched and stored via Put, Get returns the full bundled multi-region
// fallback map with a zero storedAt timestamp so tailcat always attempts the
// live fetch first and automatically falls back to all global regions if the
// fetch fails or times out.
type FallbackCache struct {
	mu           sync.Mutex
	entries      map[string]cacheEntry
	fallbackJSON []byte
}

type cacheEntry struct {
	data     []byte
	etag     string
	storedAt time.Time
}

// MapConfig bundles the DERP map URL and shared multi-region fallback cache so
// both desktop Tailcat sidecar and Android Tailcat bridge resolve identical regions.
type MapConfig struct {
	URL   string
	Cache *FallbackCache
}

var (
	sharedCacheOnce sync.Once
	sharedCache     *FallbackCache
)

// SharedFallbackCache returns a shared multi-region FallbackCache instance.
func SharedFallbackCache() *FallbackCache {
	sharedCacheOnce.Do(func() {
		sharedCache = NewFallbackCache()
	})
	return sharedCache
}

// DefaultMapConfig returns the unified DERP map loader URL and multi-region
// fallback cache used by both the desktop sidecar and Android bridge.
func DefaultMapConfig() MapConfig {
	return MapConfig{
		URL:   DefaultDERPMapURL,
		Cache: SharedFallbackCache(),
	}
}

// NewFallbackCache creates a shared DERPMapCache seeded with the full
// multi-region static fallback map.
func NewFallbackCache() *FallbackCache {
	var raw []byte
	if dm := StaticFallbackDERPMap(); dm != nil {
		if b, err := json.Marshal(dm); err == nil {
			raw = b
		}
	}
	return &FallbackCache{
		entries:      make(map[string]cacheEntry),
		fallbackJSON: raw,
	}
}

func (c *FallbackCache) Get(url string) ([]byte, string, time.Time, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if ent, ok := c.entries[url]; ok && len(ent.data) > 0 {
		return ent.data, ent.etag, ent.storedAt, true
	}
	if len(c.fallbackJSON) > 0 {
		// Epoch-zero timestamp forces tailcat's fetchDERPMap to attempt the
		// live HTTPS fetch first, while keeping the full static map ready as
		// its staleOr() fallback if the live request fails or times out.
		return c.fallbackJSON, "", time.Time{}, true
	}
	return nil, "", time.Time{}, false
}

func (c *FallbackCache) Put(url string, data []byte, etag string) error {
	if len(data) == 0 {
		return nil
	}
	cp := make([]byte, len(data))
	copy(cp, data)
	c.mu.Lock()
	c.entries[url] = cacheEntry{
		data:     cp,
		etag:     etag,
		storedAt: time.Now(),
	}
	c.mu.Unlock()
	return nil
}

// FetchOrFallback attempts to fetch a DERP map from fetchURL using client and
// falls back to the full multi-region static DERP map if the fetch fails,
// times out, or returns an empty/invalid map.
func FetchOrFallback(ctx context.Context, fetchURL string, client *http.Client) (*tailcfg.DERPMap, bool, error) {
	if fetchURL == "" {
		fetchURL = DefaultDERPMapURL
	}
	if client == nil {
		client = &http.Client{Timeout: 8 * time.Second}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, fetchURL, nil)
	if err == nil {
		resp, reqErr := client.Do(req)
		if reqErr == nil {
			defer resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				body, readErr := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
				if readErr == nil && len(body) > 0 {
					var live tailcfg.DERPMap
					if json.Unmarshal(body, &live) == nil && len(live.Regions) > 0 {
						return &live, false, nil
					}
				}
			}
		}
	}
	fb := StaticFallbackDERPMap()
	if fb == nil || len(fb.Regions) == 0 {
		return nil, true, errors.New("no fallback DERP regions available")
	}
	return fb, true, nil
}
