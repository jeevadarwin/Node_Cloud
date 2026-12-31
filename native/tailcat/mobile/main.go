package main

/*
#include <stdint.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/tailscale/tailcat"
	"nodecloud/tailcat/internal/derp"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
)

const defaultBridgeDialTimeout = 8 * time.Second

type bridgePathStatus struct {
	Running    bool   `json:"running"`
	Path       string `json:"path"`
	RegionID   int    `json:"region_id"`
	RegionCode string `json:"region_code,omitempty"`
}

type bridgeClient interface {
	DialTCPPort(ctx context.Context, port uint16) (net.Conn, error)
	DiscoPing(ctx context.Context) (*ipnstate.PingResult, error)
	DERPRegion() *tailcfg.DERPRegion
	Close() error
}

type clientFactoryFunc func(addr string, cache tailcat.DERPMapCache) bridgeClient

var bridge struct {
	sync.Mutex
	address       string
	remotePort    uint16
	derpCache     tailcat.DERPMapCache
	clientFactory clientFactoryFunc
	dialTimeout   time.Duration
	client        bridgeClient
	listener      net.Listener
	stop          chan struct{}
	wg            sync.WaitGroup
	path          string
	regionID      int
	regionCode    string
	lastProbeTime time.Time
	probing       bool
}

func defaultClientFactory(addr string, cache tailcat.DERPMapCache) bridgeClient {
	defCfg := derp.DefaultMapConfig()
	if cache == nil {
		cache = defCfg.Cache
	}
	return &tailcat.Client{
		Server:       tailcat.Addr(addr),
		DERPMapURL:   defCfg.URL,
		DERPMapCache: cache,
		Logf:         func(string, ...any) {},
	}
}

func contextWithStopTimeout(stopCh <-chan struct{}, timeout time.Duration) (context.Context, context.CancelFunc) {
	if timeout <= 0 {
		timeout = defaultBridgeDialTimeout
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	done := make(chan struct{})
	go func() {
		select {
		case <-stopCh:
			cancel()
		case <-done:
		}
	}()
	return ctx, func() {
		close(done)
		cancel()
	}
}

func ensureBridgeClientLocked() bridgeClient {
	if bridge.client != nil {
		return bridge.client
	}
	if bridge.address == "" {
		return nil
	}
	factory := bridge.clientFactory
	if factory == nil {
		factory = defaultClientFactory
	}
	if bridge.derpCache == nil {
		bridge.derpCache = derp.NewFallbackCache()
	}
	bridge.client = factory(bridge.address, bridge.derpCache)
	return bridge.client
}

func replaceStaleClient(failedClient bridgeClient, stopCh <-chan struct{}) bridgeClient {
	var oldToClose bridgeClient
	bridge.Lock()
	if bridge.listener == nil || bridge.stop != stopCh {
		bridge.Unlock()
		return nil
	}
	if failedClient == nil || bridge.client == failedClient {
		oldToClose = bridge.client
		bridge.client = nil
		bridge.path = "relay"
		bridge.regionID = 0
		bridge.regionCode = ""
		bridge.lastProbeTime = time.Time{}
		bridge.probing = false
	}
	nextClient := ensureBridgeClientLocked()
	bridge.Unlock()

	if oldToClose != nil {
		_ = oldToClose.Close()
	}
	return nextClient
}

func dialPortWithRecovery(port uint16, stopCh <-chan struct{}) (net.Conn, bridgeClient, error) {
	bridge.Lock()
	if bridge.listener == nil || bridge.stop != stopCh {
		bridge.Unlock()
		return nil, nil, errors.New("bridge stopped")
	}
	timeout := bridge.dialTimeout
	if timeout <= 0 {
		timeout = defaultBridgeDialTimeout
	}
	client := ensureBridgeClientLocked()
	bridge.Unlock()
	if client == nil {
		return nil, nil, errors.New("client unavailable")
	}

	dialCtx, cancel := contextWithStopTimeout(stopCh, timeout)
	remote, err := client.DialTCPPort(dialCtx, port)
	cancel()
	if err == nil {
		return remote, client, nil
	}

	select {
	case <-stopCh:
		return nil, nil, err
	default:
	}

	// Server restarts invalidate the remote peer session table even though the
	// tc... address stays identical. Recreate the Tailcat client cleanly and
	// retry once so a fresh peer announcement re-establishes WireGuard state.
	fresh := replaceStaleClient(client, stopCh)
	if fresh == nil {
		return nil, nil, err
	}
	retryCtx, retryCancel := contextWithStopTimeout(stopCh, timeout)
	defer retryCancel()
	remote2, err2 := fresh.DialTCPPort(retryCtx, port)
	if err2 != nil {
		return nil, nil, err2
	}
	return remote2, fresh, nil
}

func refreshBridgePathAsync(client bridgeClient, stopCh <-chan struct{}) {
	bridge.Lock()
	if bridge.client != client || bridge.probing || time.Since(bridge.lastProbeTime) < 8*time.Second {
		bridge.Unlock()
		return
	}
	bridge.probing = true
	bridge.lastProbeTime = time.Now()
	bridge.Unlock()

	bridge.wg.Add(1)
	go func() {
		defer bridge.wg.Done()
		defer func() {
			bridge.Lock()
			bridge.probing = false
			bridge.Unlock()
		}()

		select {
		case <-stopCh:
			return
		default:
		}

		ctx, cancel := contextWithStopTimeout(stopCh, 4*time.Second)
		defer cancel()
		res, err := client.DiscoPing(ctx)
		reg := client.DERPRegion()

		bridge.Lock()
		defer bridge.Unlock()
		if bridge.client != client {
			return
		}
		if reg != nil && reg.RegionID > 0 {
			bridge.regionID = int(reg.RegionID)
			bridge.regionCode = reg.RegionCode
		}
		if err == nil && res != nil {
			if strings.TrimSpace(res.Endpoint) != "" {
				bridge.path = "direct"
			} else if res.DERPRegionID > 0 {
				bridge.path = "relay"
				bridge.regionID = int(res.DERPRegionID)
				if res.DERPRegionCode != "" {
					bridge.regionCode = res.DERPRegionCode
				}
			}
		}
	}()
}

func startBridge(addr string, port int, factory clientFactoryFunc, dialTimeout time.Duration) int {
	if len(addr) < 3 || len(addr) > 8192 || addr[:2] != "tc" || port < 1 || port > 65535 {
		return -1
	}
	bridge.Lock()
	defer bridge.Unlock()
	if bridge.listener != nil {
		return -2
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return -3
	}
	if factory == nil {
		factory = defaultClientFactory
	}
	if dialTimeout <= 0 {
		dialTimeout = defaultBridgeDialTimeout
	}
	stopCh := make(chan struct{})
	cache := derp.DefaultMapConfig().Cache
	bridge.address = addr
	bridge.remotePort = uint16(port)
	bridge.derpCache = cache
	bridge.clientFactory = factory
	bridge.dialTimeout = dialTimeout
	bridge.client = factory(addr, cache)
	bridge.listener = ln
	bridge.stop = stopCh
	bridge.path = "relay"
	bridge.regionID = 0
	bridge.regionCode = ""
	bridge.lastProbeTime = time.Time{}
	bridge.probing = false

	bridge.wg.Add(1)
	go func() {
		defer bridge.wg.Done()
		for {
			local, e := ln.Accept()
			if e != nil {
				return
			}
			bridge.wg.Add(1)
			go func(local net.Conn) {
				defer bridge.wg.Done()
				defer local.Close()
				remote, activeClient, e := dialPortWithRecovery(uint16(port), stopCh)
				if e != nil {
					return
				}
				defer remote.Close()
				if reg := activeClient.DERPRegion(); reg != nil && reg.RegionID > 0 {
					bridge.Lock()
					if bridge.client == activeClient {
						bridge.regionID = int(reg.RegionID)
						bridge.regionCode = reg.RegionCode
						if bridge.path == "offline" || bridge.path == "" {
							bridge.path = "relay"
						}
					}
					bridge.Unlock()
				}
				refreshBridgePathAsync(activeClient, stopCh)

				done := make(chan struct{}, 1)
				go func() {
					_, _ = io.Copy(remote, local)
					if c, ok := remote.(*net.TCPConn); ok {
						_ = c.CloseWrite()
					}
					done <- struct{}{}
				}()
				_, _ = io.Copy(local, remote)
				if c, ok := local.(*net.TCPConn); ok {
					_ = c.CloseWrite()
				}
				<-done
			}(local)
		}
	}()
	_, localPort, err := net.SplitHostPort(ln.Addr().String())
	if err != nil {
		_ = ln.Close()
		bridge.listener = nil
		return -4
	}
	n, err := strconv.Atoi(localPort)
	if err != nil {
		_ = ln.Close()
		bridge.listener = nil
		return -4
	}
	return n
}

func stopBridge() int {
	bridge.Lock()
	ln, client, stopCh := bridge.listener, bridge.client, bridge.stop
	bridge.listener, bridge.client, bridge.stop = nil, nil, nil
	bridge.address = ""
	bridge.remotePort = 0
	bridge.clientFactory = nil
	bridge.dialTimeout = 0
	bridge.path = "offline"
	bridge.regionID = 0
	bridge.regionCode = ""
	bridge.probing = false
	bridge.Unlock()
	if stopCh != nil {
		close(stopCh)
	}
	if ln == nil {
		if client != nil {
			_ = client.Close()
		}
		return 0
	}
	_ = ln.Close()
	if client != nil {
		_ = client.Close()
	}
	bridge.wg.Wait()
	return 0
}

func reconnectBridge() int {
	bridge.Lock()
	if bridge.listener == nil || bridge.stop == nil {
		bridge.Unlock()
		return -1
	}
	old := bridge.client
	stopCh := bridge.stop
	bridge.Unlock()
	if replaceStaleClient(old, stopCh) == nil {
		return -1
	}
	return 0
}

//export tc_bridge_start
func tc_bridge_start(address *C.char, remotePort C.int) C.int {
	return C.int(startBridge(C.GoString(address), int(remotePort), nil, defaultBridgeDialTimeout))
}

//export tc_bridge_stop
func tc_bridge_stop() C.int {
	return C.int(stopBridge())
}

//export tc_bridge_reconnect
func tc_bridge_reconnect() C.int {
	return C.int(reconnectBridge())
}

//export tc_bridge_status
func tc_bridge_status() C.int {
	bridge.Lock()
	defer bridge.Unlock()
	if bridge.listener == nil {
		return 0
	}
	if bridge.path == "direct" {
		return 2
	}
	return 1
}

//export tc_bridge_path_info
func tc_bridge_path_info(buf *C.char, bufLen C.int) C.int {
	if buf == nil || bufLen <= 1 {
		return -1
	}
	bridge.Lock()
	running := bridge.listener != nil
	st := bridgePathStatus{
		Running:    running,
		Path:       "offline",
		RegionID:   bridge.regionID,
		RegionCode: bridge.regionCode,
	}
	if running {
		if bridge.path == "direct" || bridge.path == "relay" {
			st.Path = bridge.path
		} else {
			st.Path = "relay"
		}
	}
	client := bridge.client
	stopCh := bridge.stop
	bridge.Unlock()

	if running && client != nil && stopCh != nil {
		refreshBridgePathAsync(client, stopCh)
	}

	raw, err := json.Marshal(st)
	if err != nil {
		return -2
	}
	maxCopy := int(bufLen) - 1
	if len(raw) > maxCopy {
		return -3
	}
	dst := unsafe.Slice((*byte)(unsafe.Pointer(buf)), int(bufLen))
	copy(dst, raw)
	dst[len(raw)] = 0
	return C.int(len(raw))
}

func main() {}
