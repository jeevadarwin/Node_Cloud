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
	"tailscale.com/types/key"
)

type identity struct {
	PrivateKey string `json:"private_key"`
	Preshared  string `json:"preshared_key"`
}

type event struct {
	Type    string `json:"type"`
	Address string `json:"address,omitempty"`
	Path    string `json:"path,omitempty"`
	Error   string `json:"error,omitempty"`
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
	server := &tailcat.Server{
		Key:          priv,
		PresharedKey: psk,
		// Try the live Tailscale DERP map first, and fall back to the full
		// multi-region static DERP map if the fetch fails or times out so
		// RegionID=0 picks the lowest-latency global relay automatically while
		// keeping direct UDP NAT traversal enabled.
		DERPMapURL:   derp.DefaultDERPMapURL,
		DERPMapCache: derp.NewFallbackCache(),
		Logf:         func(string, ...any) {},
	}
	server.OnTCP = func(p uint16) func(net.Conn) {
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
	if err := server.Start(); err != nil {
		return fmt.Errorf("Tailcat server could not start: %w", err)
	}
	defer server.Close()
	address := string(server.TailcatAddr())
	emit(event{Type: "ready", Address: address})
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-stop:
			return nil
		case <-ctx.Done():
			return nil
		case <-ticker.C:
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
			emit(event{Type: "status", Path: path})
		}
	}
}
