package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/tailscale/tailcat"
	"nodecloud/tailcat/internal/derp"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

type fakeBridgeClient struct {
	id         int
	addr       string
	failDials  bool
	hangDials  atomic.Bool
	closed     atomic.Bool
	dialCount  atomic.Int32
	pingRegion tailcfg.DERPRegionID
	pingCode   string
}

func (f *fakeBridgeClient) DialTCPPort(ctx context.Context, port uint16) (net.Conn, error) {
	f.dialCount.Add(1)
	if f.hangDials.Load() {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	if f.failDials {
		return nil, errors.New("stale peer session after server restart")
	}
	c1, c2 := net.Pipe()
	go func() {
		defer c2.Close()
		_, _ = io.WriteString(c2, fmt.Sprintf("ok-client-%d-port-%d", f.id, port))
	}()
	return c1, nil
}

func (f *fakeBridgeClient) DiscoPing(ctx context.Context) (*ipnstate.PingResult, error) {
	return &ipnstate.PingResult{
		DERPRegionID:   f.pingRegion,
		DERPRegionCode: f.pingCode,
	}, nil
}

func (f *fakeBridgeClient) DERPRegion() *tailcfg.DERPRegion {
	return &tailcfg.DERPRegion{
		RegionID:   f.pingRegion,
		RegionCode: f.pingCode,
	}
}

func (f *fakeBridgeClient) Close() error {
	f.closed.Store(true)
	return nil
}

func TestBridgeAutoRecoversStaleClientAfterServerRestart(t *testing.T) {
	const testAddr = "tcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

	var mu sync.Mutex
	var clients []*fakeBridgeClient
	serverRestarted := false

	factory := func(addr string, cache tailcat.DERPMapCache) bridgeClient {
		if addr != testAddr {
			t.Fatalf("unexpected address mismatch (len=%d)", len(addr))
		}
		mu.Lock()
		defer mu.Unlock()
		idx := len(clients) + 1
		// Client #1 initially works, then goes stale after server restart.
		// Client #2 (created after stale failure) connects cleanly.
		c := &fakeBridgeClient{
			id:         idx,
			addr:       addr,
			failDials:  idx == 1 && serverRestarted,
			pingRegion: 9,
			pingCode:   "sin",
		}
		clients = append(clients, c)
		return c
	}

	localPort := startBridge(testAddr, 8000, factory, 300*time.Millisecond)
	if localPort <= 0 {
		t.Fatalf("startBridge failed: %d", localPort)
	}
	defer stopBridge()

	// Before server restart: first client dials successfully.
	conn1, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", localPort), 2*time.Second)
	if err != nil {
		t.Fatalf("first local dial failed: %v", err)
	}
	b1, err := io.ReadAll(conn1)
	_ = conn1.Close()
	if err != nil || string(b1) != "ok-client-1-port-8000" {
		t.Fatalf("unexpected first response: %q err=%v", string(b1), err)
	}

	// Simulate server restart: old peer session in client #1 now fails/hangs.
	mu.Lock()
	serverRestarted = true
	clients[0].hangDials.Store(true)
	mu.Unlock()

	// Subsequent request over the same loopback port times out stale client #1,
	// closes it cleanly, recreates client #2 for the same tc... address, and succeeds.
	conn2, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", localPort), 2*time.Second)
	if err != nil {
		t.Fatalf("second local dial failed: %v", err)
	}
	b2, err := io.ReadAll(conn2)
	_ = conn2.Close()
	if err != nil || string(b2) != "ok-client-2-port-8000" {
		t.Fatalf("expected transparent recovery via recreated client #2, got %q err=%v", string(b2), err)
	}

	mu.Lock()
	gotClients := len(clients)
	firstClosed := clients[0].closed.Load()
	mu.Unlock()
	if gotClients != 2 {
		t.Fatalf("expected 2 clients created across recovery, got %d", gotClients)
	}
	if !firstClosed {
		t.Fatalf("expected stale client #1 to be closed during replacement")
	}

	// Explicit reconnect keeps loopback port alive and creates client #3.
	if rc := reconnectBridge(); rc != 0 {
		t.Fatalf("reconnectBridge returned %d", rc)
	}
	conn3, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", localPort), 2*time.Second)
	if err != nil {
		t.Fatalf("third local dial after reconnect failed: %v", err)
	}
	b3, err := io.ReadAll(conn3)
	_ = conn3.Close()
	if err != nil || string(b3) != "ok-client-3-port-8000" {
		t.Fatalf("unexpected third response after reconnect: %q err=%v", string(b3), err)
	}
}

func TestRecreatedTailcatClientMatchesRestartedServerAddressWithPinnedRegion(t *testing.T) {
	priv := key.NewNode()
	psk := tailcat.NewPresharedKey()
	const mapURL = "https://derp.test.invalid/mobile-reconnect"

	dm := &tailcfg.DERPMap{
		Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{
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
	rawMap, err := json.Marshal(dm)
	if err != nil {
		t.Fatalf("marshal DERP map: %v", err)
	}
	cache := derp.NewFallbackCache()
	if err := cache.Put(mapURL, rawMap, "v1"); err != nil {
		t.Fatalf("seed cache: %v", err)
	}

	// Start server #1 with persisted keys and pinned RegionID=9.
	s1 := &tailcat.Server{
		Key:          priv,
		PresharedKey: psk,
		RegionID:     9,
		DERPMapURL:   mapURL,
		DERPMapCache: cache,
		Logf:         func(string, ...any) {},
	}
	if err := s1.Start(); err != nil {
		t.Fatalf("server 1 start failed: %v", err)
	}
	addr1 := s1.TailcatAddr()
	c1 := &tailcat.Client{
		Server:       addr1,
		DERPMapURL:   mapURL,
		DERPMapCache: cache,
		Logf:         func(string, ...any) {},
	}
	_ = c1.Close()
	_ = s1.Close()

	// Restart server #2 with the same persisted keys and RegionID=9.
	s2 := &tailcat.Server{
		Key:          priv,
		PresharedKey: psk,
		RegionID:     9,
		DERPMapURL:   mapURL,
		DERPMapCache: cache,
		Logf:         func(string, ...any) {},
	}
	if err := s2.Start(); err != nil {
		t.Fatalf("server 2 start failed: %v", err)
	}
	defer s2.Close()
	addr2 := s2.TailcatAddr()

	if addr1 == "" || addr1 != addr2 {
		t.Fatalf("expected byte-for-byte identical server address after restart (len1=%d len2=%d)", len(addr1), len(addr2))
	}

	// Recreate client cleanly against the unchanged address and verify its Server target matches.
	c2 := &tailcat.Client{
		Server:       addr2,
		DERPMapURL:   mapURL,
		DERPMapCache: cache,
		Logf:         func(string, ...any) {},
	}
	defer c2.Close()
	if c2.Server != addr1 || !strings.HasPrefix(string(c2.Server), "tc") {
		t.Fatalf("recreated client target mismatch (len=%d)", len(c2.Server))
	}
}

func TestDefaultClientFactoryUsesSharedDERPConfig(t *testing.T) {
	const testAddr = "tcAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
	defCfg := derp.DefaultMapConfig()
	got := defaultClientFactory(testAddr, nil)
	tcClient, ok := got.(*tailcat.Client)
	if !ok {
		t.Fatalf("expected *tailcat.Client, got %T", got)
	}
	if tcClient.DERPMapURL != defCfg.URL {
		t.Fatalf("expected DERPMapURL %q, got %q", defCfg.URL, tcClient.DERPMapURL)
	}
	if tcClient.DERPMapCache != defCfg.Cache {
		t.Fatal("expected Android Tailcat client to use shared multi-region FallbackCache")
	}
	_ = tcClient.Close()
}
