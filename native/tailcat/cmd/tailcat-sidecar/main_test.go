package main

import (
	"context"
	"encoding/json"
	"testing"
	"time"

	"github.com/tailscale/tailcat"
	"nodecloud/tailcat/internal/derp"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

func testDERPMapFixture() *tailcfg.DERPMap {
	return &tailcfg.DERPMap{
		Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{
			1: {
				RegionID:   1,
				RegionCode: "nyc",
				RegionName: "New York City",
				Nodes: []*tailcfg.DERPNode{
					{Name: "1a", RegionID: 1, HostName: "derp1.invalid", DERPPort: 443},
				},
			},
			9: {
				RegionID:   9,
				RegionCode: "sin",
				RegionName: "Singapore",
				Nodes: []*tailcfg.DERPNode{
					{Name: "9a", RegionID: 9, HostName: "derp9.invalid", DERPPort: 443},
				},
			},
		},
	}
}

func testDERPMapWithoutRegion9() *tailcfg.DERPMap {
	dm := testDERPMapFixture()
	delete(dm.Regions, 9)
	return dm
}

func seedCache(t *testing.T, url string, dm *tailcfg.DERPMap) *derp.FallbackCache {
	t.Helper()
	raw, err := json.Marshal(dm)
	if err != nil {
		t.Fatalf("marshal DERP map: %v", err)
	}
	cache := derp.NewFallbackCache()
	if err := cache.Put(url, raw, "test-etag"); err != nil {
		t.Fatalf("seed cache: %v", err)
	}
	return cache
}

func TestPinnedRegionProducesIdenticalTailcatAddressAcrossRestarts(t *testing.T) {
	priv := key.NewNode()
	psk := tailcat.NewPresharedKey()
	const mapURL = "https://derp.test.invalid/default"

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	s1, rid1, warnings1, err := startTailcatServer(ctx, serverStartConfig{
		Key:            priv,
		PresharedKey:   psk,
		PinnedRegionID: 9,
		DERPMapURL:     mapURL,
		DERPMapCache:   seedCache(t, mapURL, testDERPMapFixture()),
	})
	if err != nil {
		t.Fatalf("first start failed: %v", err)
	}
	addr1 := string(s1.TailcatAddr())
	_ = s1.Close()

	if rid1 != 9 {
		t.Fatalf("expected pinned RegionID 9, got %d", rid1)
	}
	if len(warnings1) != 0 {
		t.Fatalf("unexpected warnings on valid pinned start: %v", warnings1)
	}

	s2, rid2, warnings2, err := startTailcatServer(ctx, serverStartConfig{
		Key:            priv,
		PresharedKey:   psk,
		PinnedRegionID: rid1,
		DERPMapURL:     mapURL,
		DERPMapCache:   seedCache(t, mapURL, testDERPMapFixture()),
	})
	if err != nil {
		t.Fatalf("second start failed: %v", err)
	}
	addr2 := string(s2.TailcatAddr())
	_ = s2.Close()

	if rid2 != rid1 {
		t.Fatalf("expected RegionID %d across restart, got %d", rid1, rid2)
	}
	if len(warnings2) != 0 {
		t.Fatalf("unexpected warnings on second pinned start: %v", warnings2)
	}
	if addr1 == "" || addr1 != addr2 {
		t.Fatalf("expected identical deterministic tc addresses across restart, got len1=%d len2=%d equal=%v", len(addr1), len(addr2), addr1 == addr2)
	}
}

func TestPinnedRegionMissingFromLiveMapFallsBackSafely(t *testing.T) {
	priv := key.NewNode()
	psk := tailcat.NewPresharedKey()
	const mapURL = "https://derp.test.invalid/without-9"

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// Region 9 exists in Tailscale's bundled static fallback map, so missing it in
	// the live map should still preserve Region 9 via static fallback + warning.
	s, rid, warnings, err := startTailcatServer(ctx, serverStartConfig{
		Key:            priv,
		PresharedKey:   psk,
		PinnedRegionID: 9,
		DERPMapURL:     mapURL,
		DERPMapCache:   seedCache(t, mapURL, testDERPMapWithoutRegion9()),
	})
	if err != nil {
		t.Fatalf("expected static fallback start to succeed, got error: %v", err)
	}
	_ = s.Close()
	if rid != 9 {
		t.Fatalf("expected RegionID 9 preserved via static fallback, got %d", rid)
	}
	if len(warnings) == 0 {
		t.Fatalf("expected warning when pinned region falls back to static map")
	}

	// An unknown region ID absent from both live and static maps should warn and
	// auto-select an available region rather than crashing.
	sUnknown, ridUnknown, warningsUnknown, err := startTailcatServer(ctx, serverStartConfig{
		Key:            priv,
		PresharedKey:   psk,
		PinnedRegionID: 999999,
		DERPMapURL:     mapURL,
		DERPMapCache:   seedCache(t, mapURL, testDERPMapWithoutRegion9()),
	})
	if err != nil {
		t.Fatalf("expected fallback for unknown region ID, got error: %v", err)
	}
	_ = sUnknown.Close()
	if ridUnknown <= 0 || ridUnknown == 999999 {
		t.Fatalf("expected valid auto-selected RegionID fallback, got %d", ridUnknown)
	}
	if len(warningsUnknown) == 0 {
		t.Fatalf("expected warning when unknown region ID triggers fallback")
	}
}

func TestDesktopSidecarUsesSharedDERPConfig(t *testing.T) {
	defCfg := derp.DefaultMapConfig()
	srv := newTailcatServer(serverStartConfig{
		Key:          key.NewNode(),
		PresharedKey: tailcat.NewPresharedKey(),
	}, 0, nil)
	if srv.DERPMapURL != defCfg.URL {
		t.Fatalf("expected DERPMapURL %q, got %q", defCfg.URL, srv.DERPMapURL)
	}
	if srv.DERPMapCache != defCfg.Cache {
		t.Fatal("expected desktop Tailcat sidecar to use shared multi-region FallbackCache")
	}
}
