package main

/*
#include <stdint.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/tailscale/tailcat"
	"nodecloud/tailcat/internal/derp"
)

type bridgePathStatus struct {
	Running    bool   `json:"running"`
	Path       string `json:"path"`
	RegionID   int    `json:"region_id"`
	RegionCode string `json:"region_code,omitempty"`
}

var bridge struct {
	sync.Mutex
	client        *tailcat.Client
	listener      net.Listener
	stop          chan struct{}
	wg            sync.WaitGroup
	path          string
	regionID      int
	regionCode    string
	lastProbeTime time.Time
	probing       bool
}

func refreshBridgePathAsync(client *tailcat.Client, stopCh <-chan struct{}) {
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

		ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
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

//export tc_bridge_start
func tc_bridge_start(address *C.char, remotePort C.int) C.int {
	addr := C.GoString(address)
	port := int(remotePort)
	if len(addr) < 3 || len(addr) > 8192 || addr[:2] != "tc" || port < 1 || port > 65535 {
		return -1
	}
	bridge.Lock()
	defer bridge.Unlock()
	if bridge.listener != nil {
		return -2
	}
	client := &tailcat.Client{
		Server:       tailcat.Addr(addr),
		DERPMapURL:   derp.DefaultDERPMapURL,
		DERPMapCache: derp.NewFallbackCache(),
		Logf:         func(string, ...any) {},
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return -3
	}
	stopCh := make(chan struct{})
	bridge.client = client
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
				remote, e := client.DialTCPPort(context.Background(), uint16(port))
				if e != nil {
					return
				}
				defer remote.Close()
				if reg := client.DERPRegion(); reg != nil && reg.RegionID > 0 {
					bridge.Lock()
					if bridge.client == client {
						bridge.regionID = int(reg.RegionID)
						bridge.regionCode = reg.RegionCode
						if bridge.path == "offline" || bridge.path == "" {
							bridge.path = "relay"
						}
					}
					bridge.Unlock()
				}
				refreshBridgePathAsync(client, stopCh)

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
	return C.int(n)
}

//export tc_bridge_stop
func tc_bridge_stop() C.int {
	bridge.Lock()
	ln, client, stopCh := bridge.listener, bridge.client, bridge.stop
	bridge.listener, bridge.client, bridge.stop = nil, nil, nil
	bridge.path = "offline"
	bridge.regionID = 0
	bridge.regionCode = ""
	bridge.probing = false
	bridge.Unlock()
	if stopCh != nil {
		close(stopCh)
	}
	if ln == nil {
		return 0
	}
	_ = ln.Close()
	if client != nil {
		_ = client.Close()
	}
	bridge.wg.Wait()
	return 0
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
