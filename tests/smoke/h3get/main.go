// h3get sends one HTTP/3 request and prints the status code. Used by
// tests/smoke/run.sh, because the curl of the CI runner speaks no HTTP/3.
//
//	h3get <address:port> <url>
//
// The connection goes to address:port whatever host the URL names, and the
// certificate is not verified: the test only wants to know that Traefik
// answers over QUIC.
package main

import (
	"context"
	"crypto/tls"
	"fmt"
	"io"
	"net/http"
	"os"
	"time"

	"github.com/quic-go/quic-go"
	"github.com/quic-go/quic-go/http3"
)

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: h3get <address:port> <url>")
		os.Exit(2)
	}
	addr, url := os.Args[1], os.Args[2]

	transport := &http3.Transport{
		TLSClientConfig: &tls.Config{InsecureSkipVerify: true}, //nolint:gosec // test client
		Dial: func(ctx context.Context, _ string, tlsCfg *tls.Config, cfg *quic.Config) (*quic.Conn, error) {
			return quic.DialAddr(ctx, addr, tlsCfg, cfg)
		},
	}
	defer transport.Close()

	client := &http.Client{Transport: transport, Timeout: 10 * time.Second}
	resp, err := client.Get(url)
	if err != nil {
		fmt.Fprintln(os.Stderr, "h3get:", err)
		os.Exit(1)
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, resp.Body)
	fmt.Printf("%d %s\n", resp.StatusCode, resp.Proto)
}
