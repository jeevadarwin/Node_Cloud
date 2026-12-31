package derp

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"tailscale.com/tailcfg"
)

func TestStaticFallbackRetainsAllGlobalRegions(t *testing.T) {
	dm := StaticFallbackDERPMap()
	if dm == nil {
		t.Fatal("StaticFallbackDERPMap returned nil")
	}
	if len(dm.Regions) <= 1 {
		t.Fatalf("expected multi-region fallback DERP map, got %d region(s)", len(dm.Regions))
	}
	hasNonRegionOne := false
	for id := range dm.Regions {
		if id != 1 {
			hasNonRegionOne = true
			break
		}
	}
	if !hasNonRegionOne {
		t.Fatal("fallback DERP map was locked to Region 1")
	}
}

func TestFallbackCacheSeedsMultiRegionMapWithZeroTimestamp(t *testing.T) {
	cache := NewFallbackCache()
	raw, etag, storedAt, ok := cache.Get(DefaultDERPMapURL)
	if !ok || len(raw) == 0 {
		t.Fatal("expected FallbackCache to return seeded fallback map")
	}
	if etag != "" {
		t.Fatalf("expected empty initial etag, got %q", etag)
	}
	if !storedAt.IsZero() {
		t.Fatalf("expected zero storedAt so live fetch runs first, got %v", storedAt)
	}
	var dm tailcfg.DERPMap
	if err := json.Unmarshal(raw, &dm); err != nil {
		t.Fatalf("seeded fallback JSON failed to unmarshal: %v", err)
	}
	if len(dm.Regions) <= 1 {
		t.Fatalf("expected multi-region fallback JSON, got %d region(s)", len(dm.Regions))
	}

	livePayload := []byte(`{"Regions":{"99":{"RegionID":99,"RegionCode":"tst","RegionName":"Test","Nodes":[{"Name":"99a","RegionID":99,"HostName":"test.invalid"}]}}}`)
	if err := cache.Put(DefaultDERPMapURL, livePayload, `"v1"`); err != nil {
		t.Fatalf("Put failed: %v", err)
	}
	got, gotEtag, gotTime, gotOK := cache.Get(DefaultDERPMapURL)
	if !gotOK || string(got) != string(livePayload) || gotEtag != `"v1"` || gotTime.IsZero() {
		t.Fatal("expected FallbackCache to return stored live map after Put")
	}
}

func TestFetchOrFallbackUsesLiveFirstAndFallsBackToGlobalMap(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"Regions":{"2":{"RegionID":2,"RegionCode":"fra","RegionName":"Frankfurt"},"9":{"RegionID":9,"RegionCode":"dfw","RegionName":"Dallas"}}}`))
	}))
	defer srv.Close()

	liveMap, usedFallback, err := FetchOrFallback(context.Background(), srv.URL, srv.Client())
	if err != nil {
		t.Fatalf("FetchOrFallback live failed: %v", err)
	}
	if usedFallback {
		t.Fatal("expected usedFallback=false when live server succeeded")
	}
	if len(liveMap.Regions) != 2 {
		t.Fatalf("expected 2 live regions, got %d", len(liveMap.Regions))
	}

	deadSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusBadGateway)
	}))
	defer deadSrv.Close()

	fbMap, usedFallback2, err2 := FetchOrFallback(context.Background(), deadSrv.URL, &http.Client{Timeout: 2 * time.Second})
	if err2 != nil {
		t.Fatalf("FetchOrFallback fallback failed: %v", err2)
	}
	if !usedFallback2 {
		t.Fatal("expected usedFallback=true when live endpoint returned 502")
	}
	if len(fbMap.Regions) <= 1 {
		t.Fatalf("expected multi-region fallback map, got %d region(s)", len(fbMap.Regions))
	}
}

func TestDefaultMapConfigSharesMultiRegionFallbackCache(t *testing.T) {
	c1 := DefaultMapConfig()
	c2 := DefaultMapConfig()
	if c1.URL != DefaultDERPMapURL || c2.URL != DefaultDERPMapURL {
		t.Fatalf("unexpected DERP URLs: %q vs %q", c1.URL, c2.URL)
	}
	if c1.Cache == nil || c1.Cache != c2.Cache {
		t.Fatal("expected DefaultMapConfig to return the same shared FallbackCache")
	}
	raw, _, _, ok := c1.Cache.Get(DefaultDERPMapURL)
	if !ok || len(raw) == 0 {
		t.Fatal("expected shared fallback cache to provide seeded multi-region DERP map")
	}
	var dm tailcfg.DERPMap
	if err := json.Unmarshal(raw, &dm); err != nil {
		t.Fatalf("unmarshal shared fallback map failed: %v", err)
	}
	if len(dm.Regions) <= 1 {
		t.Fatalf("expected multi-region shared fallback map, got %d region(s)", len(dm.Regions))
	}
}
