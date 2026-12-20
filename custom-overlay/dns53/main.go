package main

import (
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	defaultUpstreams   = "223.5.5.5:53,1.1.1.1:53"
	defaultTimeout     = 2500 * time.Millisecond
	maxUDPPacketBytes  = 4096
	maxTCPMessageBytes = 65535
	maxConcurrency     = 256
)

type forwarder struct {
	upstreams []string
	timeout   time.Duration
	sem       chan struct{}
}

func newForwarder(upstreams []string, timeout time.Duration) *forwarder {
	return &forwarder{
		upstreams: upstreams,
		timeout:   timeout,
		sem:       make(chan struct{}, maxConcurrency),
	}
}

func (f *forwarder) exchangeUDP(req []byte) ([]byte, error) {
	if len(req) < 2 {
		return nil, errors.New("dns packet too short")
	}
	var lastErr error
	for _, upstream := range f.upstreams {
		resp, err := queryUDPOnce(upstream, req, f.timeout)
		if err == nil {
			return resp, nil
		}
		lastErr = fmt.Errorf("%s: %w", upstream, err)
	}
	return nil, lastErr
}

func queryUDPOnce(upstream string, req []byte, timeout time.Duration) ([]byte, error) {
	conn, err := net.DialTimeout("udp", upstream, timeout)
	if err != nil {
		return nil, err
	}
	defer conn.Close()

	deadline := time.Now().Add(timeout)
	if err := conn.SetDeadline(deadline); err != nil {
		return nil, err
	}
	if _, err := conn.Write(req); err != nil {
		return nil, err
	}

	buf := make([]byte, maxUDPPacketBytes)
	for {
		n, err := conn.Read(buf)
		if err != nil {
			return nil, err
		}
		if n >= 2 && buf[0] == req[0] && buf[1] == req[1] {
			return buf[:n], nil
		}
	}
}

func (f *forwarder) exchangeTCP(req []byte) ([]byte, error) {
	if len(req) < 2 || len(req) > maxTCPMessageBytes {
		return nil, errors.New("invalid tcp dns payload length")
	}
	var lastErr error
	for _, upstream := range f.upstreams {
		resp, err := queryTCPOnce(upstream, req, f.timeout)
		if err == nil {
			return resp, nil
		}
		lastErr = fmt.Errorf("%s: %w", upstream, err)
	}
	return nil, lastErr
}

func queryTCPOnce(upstream string, req []byte, timeout time.Duration) ([]byte, error) {
	conn, err := net.DialTimeout("tcp", upstream, timeout)
	if err != nil {
		return nil, err
	}
	defer conn.Close()

	deadline := time.Now().Add(timeout)
	if err := conn.SetDeadline(deadline); err != nil {
		return nil, err
	}

	frame := make([]byte, 2+len(req))
	binary.BigEndian.PutUint16(frame[:2], uint16(len(req)))
	copy(frame[2:], req)
	if _, err := conn.Write(frame); err != nil {
		return nil, err
	}

	var lenBuf [2]byte
	if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
		return nil, err
	}
	respLen := int(binary.BigEndian.Uint16(lenBuf[:]))
	if respLen < 2 {
		return nil, errors.New("upstream tcp dns response too short")
	}

	resp := make([]byte, respLen)
	if _, err := io.ReadFull(conn, resp); err != nil {
		return nil, err
	}
	if resp[0] != req[0] || resp[1] != req[1] {
		return nil, errors.New("upstream tcp dns transaction id mismatch")
	}
	return resp, nil
}

func (f *forwarder) serveUDP(pc net.PacketConn) {
	buf := make([]byte, maxUDPPacketBytes)
	for {
		n, peer, err := pc.ReadFrom(buf)
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		if n < 2 {
			continue
		}
		// Copy payload immediately so each goroutine owns an immutable slice.
		req := make([]byte, n)
		copy(req, buf[:n])

		select {
		case f.sem <- struct{}{}:
			go func(pkt []byte, addr net.Addr) {
				defer func() { <-f.sem }()
				resp, err := f.exchangeUDP(pkt)
				if err != nil {
					return
				}
				_, _ = pc.WriteTo(resp, addr)
			}(req, peer)
		default:
			// Backpressure guard under query flood.
		}
	}
}

func (f *forwarder) serveTCP(ln net.Listener) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		select {
		case f.sem <- struct{}{}:
			go func(c net.Conn) {
				defer func() {
					_ = c.Close()
					<-f.sem
				}()
				f.handleTCPConn(c)
			}(conn)
		default:
			_ = conn.Close()
		}
	}
}

func (f *forwarder) handleTCPConn(c net.Conn) {
	var lenBuf [2]byte
	for {
		_ = c.SetDeadline(time.Now().Add(f.timeout * 2))
		if _, err := io.ReadFull(c, lenBuf[:]); err != nil {
			return
		}
		reqLen := int(binary.BigEndian.Uint16(lenBuf[:]))
		if reqLen < 2 || reqLen > maxTCPMessageBytes {
			return
		}
		req := make([]byte, reqLen)
		if _, err := io.ReadFull(c, req); err != nil {
			return
		}
		resp, err := f.exchangeTCP(req)
		if err != nil {
			return
		}
		out := make([]byte, 2+len(resp))
		binary.BigEndian.PutUint16(out[:2], uint16(len(resp)))
		copy(out[2:], resp)
		if _, err := c.Write(out); err != nil {
			return
		}
	}
}

func parseUpstreams(raw string) []string {
	var out []string
	for _, item := range strings.Split(raw, ",") {
		addr := strings.TrimSpace(item)
		if addr != "" {
			out = append(out, addr)
		}
	}
	return out
}

func main() {
	upstreamsFlag := flag.String("upstreams", defaultUpstreams, "comma-separated upstream DNS servers (primary,fallback)")
	timeoutFlag := flag.Duration("timeout", defaultTimeout, "per-upstream query timeout")
	flag.Parse()

	upstreamsEnv := os.Getenv("CF_DNS53_UPSTREAMS")
	rawUpstreams := *upstreamsFlag
	if upstreamsEnv != "" {
		rawUpstreams = upstreamsEnv
	}
	upstreams := parseUpstreams(rawUpstreams)
	if len(upstreams) == 0 {
		log.Fatal("no upstream DNS servers configured")
	}

	fwd := newForwarder(upstreams, *timeoutFlag)

	type udpTarget struct {
		network string
		addr    string
	}
	udpTargets := []udpTarget{
		{network: "udp4", addr: "127.0.0.1:53"},
		{network: "udp6", addr: "[::1]:53"},
	}
	tcpTargets := []udpTarget{
		{network: "tcp4", addr: "127.0.0.1:53"},
		{network: "tcp6", addr: "[::1]:53"},
	}

	var (
		closers []io.Closer
		wg      sync.WaitGroup
		bound   int
	)

	for _, t := range udpTargets {
		pc, err := net.ListenPacket(t.network, t.addr)
		if err != nil {
			log.Printf("warn: failed to bind %s %s: %v", t.network, t.addr, err)
			continue
		}
		log.Printf("listening on %s %s -> %v (timeout=%s)", t.network, t.addr, upstreams, *timeoutFlag)
		closers = append(closers, pc)
		bound++
		wg.Add(1)
		go func(conn net.PacketConn) {
			defer wg.Done()
			fwd.serveUDP(conn)
		}(pc)
	}

	for _, t := range tcpTargets {
		ln, err := net.Listen(t.network, t.addr)
		if err != nil {
			log.Printf("warn: failed to bind %s %s: %v", t.network, t.addr, err)
			continue
		}
		log.Printf("listening on %s %s -> %v (timeout=%s)", t.network, t.addr, upstreams, *timeoutFlag)
		closers = append(closers, ln)
		bound++
		wg.Add(1)
		go func(l net.Listener) {
			defer wg.Done()
			fwd.serveTCP(l)
		}(ln)
	}

	if bound == 0 {
		log.Fatal("failed to bind any local :53 listener")
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	sig := <-sigCh
	log.Printf("received signal %v, shutting down", sig)
	for _, c := range closers {
		_ = c.Close()
	}
	wg.Wait()
}
