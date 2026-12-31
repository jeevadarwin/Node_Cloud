package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/tailscale/tailcat"
	"nodecloud/tailcat/internal/derp"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

type identity struct {
	PrivateKey string `json:"private_key"`
	Preshared  string `json:"preshared_key"`
	RegionID   int64  `json:"region_id,omitempty"`
}

type event struct {
	Type        string `json:"type"`
	Address     string `json:"address,omitempty"`
	RegionID    int64  `json:"region_id,omitempty"`
	Path        string `json:"path,omitempty"`
	Healthy     *bool  `json:"healthy,omitempty"`
	SleepResume bool   `json:"sleep_resume,omitempty"`
	Warning     string `json:"warning,omitempty"`
	Error       string `json:"error,omitempty"`
}

type serverStartConfig struct {
	Key            key.NodePrivate
	PresharedKey   tailcat.PresharedKey
	PinnedRegionID tailcfg.DERPRegionID
	DERPMapURL     string
	DERPMapCache   tailcat.DERPMapCache
	OnTCP          func(uint16) func(net.Conn)
}

func boolPtr(v bool) *bool { return &v }

func newTailcatServer(cfg serverStartConfig, regionID tailcfg.DERPRegionID, explicitRegion *tailcfg.DERPRegion) *tailcat.Server {
	defCfg := derp.DefaultMapConfig()
	derpURL := cfg.DERPMapURL
	if derpURL == "" {
		derpURL = defCfg.URL
	}
	cache := cfg.DERPMapCache
	if cache == nil {
		cache = defCfg.Cache
	}
	s := &tailcat.Server{
		Key:          cfg.Key,
		PresharedKey: cfg.PresharedKey,
		DERPMapURL:   derpURL,
		DERPMapCache: cache,
		OnTCP:        cfg.OnTCP,
		Logf:         func(string, ...any) {},
	}
	if explicitRegion != nil {
		s.Region = explicitRegion
	} else if regionID > 0 {
		s.RegionID = regionID
	}
	return s
}

func pickOptimalRegionID(ctx context.Context, derpURL string, cache tailcat.DERPMapCache) (tailcfg.DERPRegionID, error) {
	ci := &tailcat.ConnInfo{RegionID: -1}
	if err := ci.Expand(ctx, tailcat.ExpandForServer, tailcat.DERPMapURL(derpURL), cache); err != nil {
		return 0, err
	}
	if len(ci.Region) == 0 || ci.Region[0] == nil || ci.Region[0].RegionID <= 0 {
		return 0, errors.New("failed to select bootstrap DERP region")
	}
	return ci.Region[0].RegionID, nil
}

func startTailcatServer(ctx context.Context, cfg serverStartConfig) (*tailcat.Server, tailcfg.DERPRegionID, []string, error) {
	defCfg := derp.DefaultMapConfig()
	derpURL := cfg.DERPMapURL
	if derpURL == "" {
		derpURL = defCfg.URL
	}
	cache := cfg.DERPMapCache
	if cache == nil {
		cache = defCfg.Cache
	}
	cfg.DERPMapURL = derpURL
	cfg.DERPMapCache = cache

	var warnings []string
	if cfg.PinnedRegionID > 0 {
		server := newTailcatServer(cfg, cfg.PinnedRegionID, nil)
		if err := server.StartContext(ctx); err == nil {
			return server, cfg.PinnedRegionID, warnings, nil
		} else {
			if staticMap := derp.StaticFallbackDERPMap(); staticMap != nil {
				if staticReg := staticMap.Regions[cfg.PinnedRegionID]; staticReg != nil {
					staticServer := newTailcatServer(cfg, 0, staticReg)
					if staticErr := staticServer.StartContext(ctx); staticErr == nil {
						warnings = append(warnings, fmt.Sprintf("Pinned DERP region %d absent from live map; using static fallback region", cfg.PinnedRegionID))
						return staticServer, cfg.PinnedRegionID, warnings, nil
					}
				}
			}
			warnings = append(warnings, fmt.Sprintf("Pinned DERP region %d unavailable (%v); selecting optimal region", cfg.PinnedRegionID, err))
		}
	}

	chosenID, err := pickOptimalRegionID(ctx, derpURL, cache)
	if err != nil {
		return nil, 0, warnings, fmt.Errorf("Tailcat server could not start: %w", err)
	}
	server := newTailcatServer(cfg, chosenID, nil)
	if err := server.StartContext(ctx); err != nil {
		return nil, 0, warnings, fmt.Errorf("Tailcat server could not start: %w", err)
	}
	return server, chosenID, warnings, nil
}

func emit(v event) { _ = json.NewEncoder(os.Stdout).Encode(v) }

func keyFromText(raw string) (key.NodePrivate, error) {
	var out key.NodePrivate
	err := out.UnmarshalText([]byte(raw))
	return out, err
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "expected keygen or serve")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "keygen":
		priv := key.NewNode()
		psk := tailcat.NewPresharedKey()
		p, _ := priv.MarshalText()
		s, _ := psk.MarshalText()
		_ = json.NewEncoder(os.Stdout).Encode(identity{PrivateKey: string(p), Preshared: string(s)})
	case "serve":
		if err := serve(); err != nil {
			emit(event{Type: "error", Error: err.Error()})
			os.Exit(1)
		}
	default:
		fmt.Fprintln(os.Stderr, "unknown command")
		os.Exit(2)
	}
}

func serve() error {
	var id identity
	if err := json.NewDecoder(io.LimitReader(os.Stdin, 4096)).Decode(&id); err != nil {
		return errors.New("invalid identity input")
	}
	port := 8000
	if len(os.Args) > 2 {
		if v, err := strconv.Atoi(os.Args[2]); err == nil && v > 0 && v <= 65535 {
			port = v
		}
	}
	priv, err := keyFromText(id.PrivateKey)
	if err != nil {
		return errors.New("invalid identity")
	}
	var psk tailcat.PresharedKey
	if err := psk.UnmarshalText([]byte(id.Preshared)); err != nil {
		return errors.New("invalid identity")
	}
	onTCP := func(p uint16) func(net.Conn) {
		if int(p) != port {
			return nil
		}
		return func(remote net.Conn) {
			defer remote.Close()
			local, e := net.DialTimeout("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), 5*time.Second)
			if e != nil {
				return
			}
			defer local.Close()
			copyDone := make(chan struct{}, 1)
			go func() {
				_, _ = io.Copy(local, remote)
				if tcp, ok := local.(*net.TCPConn); ok {
					_ = tcp.CloseWrite()
				}
				copyDone <- struct{}{}
			}()
			_, _ = io.Copy(remote, local)
			if tcp, ok := remote.(*net.TCPConn); ok {
				_ = tcp.CloseWrite()
			}
			<-copyDone
		}
	}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// Try the live Tailscale DERP map first, and fall back to the full
	// multi-region static DERP map if the fetch fails or times out so
	// an unpinned startup picks the lowest-latency global relay once and
	// pins its RegionID permanently, while keeping direct UDP NAT traversal enabled.
	defDerp := derp.DefaultMapConfig()
	server, regionID, warnings, err := startTailcatServer(ctx, serverStartConfig{
		Key:            priv,
		PresharedKey:   psk,
		PinnedRegionID: tailcfg.DERPRegionID(id.RegionID),
		DERPMapURL:     defDerp.URL,
		DERPMapCache:   defDerp.Cache,
		OnTCP:          onTCP,
	})
	if err != nil {
		return err
	}
	defer server.Close()
	for _, w := range warnings {
		emit(event{Type: "warning", Warning: w})
	}
	address := string(server.TailcatAddr())
	emit(event{Type: "ready", Address: address, RegionID: int64(regionID)})

	lastWallUnix := time.Now().Unix()
	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-stop:
			return nil
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			nowUnix := time.Now().Unix()
			sleepResume := (nowUnix - lastWallUnix) > 20
			lastWallUnix = nowUnix

			path := "offline"
			st := server.Status()
			for _, peer := range st.Peer {
				if strings.TrimSpace(peer.CurAddr) != "" {
					if ap, parseErr := netip.ParseAddrPort(peer.CurAddr); parseErr == nil && ap.IsValid() {
						path = "direct"
						break
					}
				}
				if strings.TrimSpace(peer.Relay) != "" && path == "offline" {
					path = "relay"
				}
			}
			relayUp := st.Self != nil && strings.TrimSpace(st.Self.Relay) != ""
			healthy := relayUp || path != "offline"
			emit(event{
				Type:        "status",
				Path:        path,
				Healthy:     boolPtr(healthy),
				SleepResume: sleepResume,
			})
		}
	}
}
