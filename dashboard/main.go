// Command dashboard serves firstmate's plan, executions and open captain
// decisions on this machine's Tailscale address. Its writes are relaying an
// answer (answer.go) and changing the plan (edit.go), both through guarded
// commands. Start it with bin/fm-dashboard.sh.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// tailnet is the address range Tailscale assigns to its nodes.
var tailnet = netip.MustParsePrefix("100.64.0.0/10")

// tailscaleAddress returns this node's Tailscale IPv4 address from the output
// of `tailscale ip -4`. There is no fallback: no address means no server.
func tailscaleAddress(command func() ([]byte, error)) (netip.Addr, error) {
	out, err := command()
	if err != nil {
		return netip.Addr{}, fmt.Errorf("`tailscale ip -4` failed, is Tailscale up? %w", err)
	}
	first, _, _ := strings.Cut(strings.TrimSpace(string(out)), "\n")
	addr, err := netip.ParseAddr(strings.TrimSpace(first))
	if err != nil || !addr.Is4() || !tailnet.Contains(addr) {
		return netip.Addr{}, errors.New("`tailscale ip -4` returned no Tailscale address")
	}
	return addr, nil
}

func main() {
	root := flag.String("root", "", "firstmate code root holding bin/")
	home := flag.String("home", "", "firstmate home to read (defaults to the root)")
	port := flag.Int("port", 8787, "port on the Tailscale address")
	flag.Parse()
	if err := serve(*root, *home, *port); err != nil {
		fmt.Fprintln(os.Stderr, "dashboard:", err)
		os.Exit(1)
	}
}

func serve(root, home string, port int) error {
	if root == "" {
		return errors.New("--root is required")
	}
	root, err := filepath.Abs(root)
	if err != nil {
		return err
	}
	if home == "" {
		home = root
	}
	if home, err = filepath.Abs(home); err != nil {
		return err
	}
	if _, err := os.Stat(filepath.Join(home, "data")); err != nil {
		return fmt.Errorf("%s is not a firstmate home: %w", home, err)
	}
	if _, err := exec.LookPath("tasks-axi"); err != nil {
		return errors.New("tasks-axi is not on PATH")
	}
	addr, err := tailscaleAddress(func() ([]byte, error) {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		return exec.CommandContext(ctx, "tailscale", "ip", "-4").Output()
	})
	if err != nil {
		return err
	}
	hosts := []string{addr.String()}
	if name, err := os.Hostname(); err == nil {
		hosts = append(hosts, name) // the MagicDNS short name
	}
	server, err := NewServer(&Source{Root: root, Home: home}, hosts)
	if err != nil {
		return err
	}
	listener, err := net.Listen("tcp4", net.JoinHostPort(addr.String(), strconv.Itoa(port)))
	if err != nil {
		return err
	}
	log.Printf("dashboard on http://%s, home %s", listener.Addr(), home)
	// Warm up so the first visit is quick.
	go func() { server.foldedDecisions(server.snapshot().Homes) }()
	return (&http.Server{Handler: server.Handler(), ReadHeaderTimeout: 10 * time.Second}).Serve(listener)
}
