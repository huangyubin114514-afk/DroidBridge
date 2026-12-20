package main

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"testing"
	"time"
)

func TestUDPForwardAndFallback(t *testing.T) {
	// Primary upstream intentionally blackholes packets to trigger timeout fallback.
	primary, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen primary: %v", err)
	}
	defer primary.Close()

	// Secondary upstream echoes query with QR response bit set.
	secondary, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen secondary: %v", err)
	}
	defer secondary.Close()

	go func() {
		buf := make([]byte, 512)
		for {
			n, addr, err := secondary.ReadFrom(buf)
			if err != nil {
				return
			}
			resp := make([]byte, n)
			copy(resp, buf[:n])
			if len(resp) >= 3 {
				resp[2] |= 0x80
			}
			_, _ = secondary.WriteTo(resp, addr)
		}
	}()

	local, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen local: %v", err)
	}
	defer local.Close()

	fwd := newForwarder(
		[]string{primary.LocalAddr().String(), secondary.LocalAddr().String()},
		150*time.Millisecond,
	)
	go fwd.serveUDP(local)

	client, err := net.Dial("udp4", local.LocalAddr().String())
	if err != nil {
		t.Fatalf("dial local: %v", err)
	}
	defer client.Close()

	req := []byte{0xab, 0xcd, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}
	_ = client.SetDeadline(time.Now().Add(2 * time.Second))
	if _, err := client.Write(req); err != nil {
		t.Fatalf("write query: %v", err)
	}

	resp := make([]byte, 512)
	n, err := client.Read(resp)
	if err != nil {
		t.Fatalf("read response: %v", err)
	}
	expected := append([]byte(nil), req...)
	expected[2] |= 0x80
	if !bytes.Equal(resp[:n], expected) {
		t.Fatalf("unexpected udp response: got %x want %x", resp[:n], expected)
	}
}

func TestTCPForward(t *testing.T) {
	upstream, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen tcp upstream: %v", err)
	}
	defer upstream.Close()

	go func() {
		for {
			c, err := upstream.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				var lb [2]byte
				if _, err := io.ReadFull(conn, lb[:]); err != nil {
					return
				}
				n := int(binary.BigEndian.Uint16(lb[:]))
				payload := make([]byte, n)
				if _, err := io.ReadFull(conn, payload); err != nil {
					return
				}
				payload[2] |= 0x80
				out := make([]byte, 2+n)
				binary.BigEndian.PutUint16(out[:2], uint16(n))
				copy(out[2:], payload)
				_, _ = conn.Write(out)
			}(c)
		}
	}()

	local, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen tcp local: %v", err)
	}
	defer local.Close()

	fwd := newForwarder([]string{upstream.Addr().String()}, 500*time.Millisecond)
	go fwd.serveTCP(local)

	req := []byte{0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}
	resp, err := queryTCPOnce(local.Addr().String(), req, time.Second)
	if err != nil {
		t.Fatalf("query tcp local: %v", err)
	}
	expected := append([]byte(nil), req...)
	expected[2] |= 0x80
	if !bytes.Equal(resp, expected) {
		t.Fatalf("unexpected tcp response: got %x want %x", resp, expected)
	}
}
