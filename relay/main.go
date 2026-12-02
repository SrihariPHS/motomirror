// Command motomirror-relay is a small WebSocket relay for MotoMirror.
//
// It lets the Mac and the phone reach each other when they are not on the
// same network and Tailscale is not available. Both sides dial OUT to this
// server; it pairs them by pairing token and forwards frames unchanged.
//
// Wire contract: docs/COMPANION-PROTOCOL.md §2.8 (motomirror-companion/1).
//   - WebSocket endpoint: /mirror
//   - Health endpoint:  GET /health -> {"status":"ok"}
//   - First text frame from each client MUST be:
//     {"type":"relay_hello","role":"phone"|"mac","token":"<pairing token>"}
//     The relay never forwards relay_hello.
//   - Pairing key is SHA-256(token); the raw token is never stored or logged.
//   - When a phone and a Mac with the same key are both connected, the relay
//     bridges them: every subsequent frame (text or binary) is forwarded
//     unchanged in both directions.
//   - Only one pair per token at a time; a new connection for the same
//     role+token replaces the old one (the old one is closed).
//   - A connection unpaired after 60s is closed.
//   - Max frame sizes are the protocol §1 limits: 64 KiB text, 4 MiB binary.
//     Oversize frames close the connection.
//
// Trust model (honest): the relay sees the pairing token (it must, to pair)
// and can see and modify the frames it forwards — there is no end-to-end
// encryption in v1. It runs on the user's own server and is reached only
// via Cloudflare Tunnel + Cloudflare Access. See relay/README.md.
package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"sync"
	"sync/atomic"
	"time"

	"nhooyr.io/websocket"
)

const (
	// maxTextFrame is the protocol §1 limit for text (JSON control) frames.
	maxTextFrame = 64 * 1024
	// maxBinaryFrame is the protocol §1 limit for binary (media) frames.
	maxBinaryFrame = 4 * 1024 * 1024
)

// unpairedTimeoutNs is how long a connection may wait for its counterpart
// before the relay closes it (protocol §2.8: 60s), in nanoseconds. It is
// atomic because tests shorten it while server goroutines read it.
var unpairedTimeoutNs atomic.Int64

func init() {
	unpairedTimeoutNs.Store(int64(60 * time.Second))
}

// unpairedTimeout returns the current unpaired timeout.
func unpairedTimeout() time.Duration {
	return time.Duration(unpairedTimeoutNs.Load())
}

// pairingKey returns the SHA-256 of the pairing token. The raw token is
// never stored, logged, or used as a map key — only this hash is.
func pairingKey(token string) [32]byte {
	return sha256.Sum256([]byte(token))
}

// shortKey renders the first 8 hex chars of a pairing key for logs.
// That is enough to correlate connect/disconnect/pair events without
// leaking anything useful about the token.
func shortKey(key [32]byte) string {
	return hex.EncodeToString(key[:4])
}

// role is which side of a pair a connection is.
type role string

const (
	rolePhone role = "phone"
	roleMac   role = "mac"
)

// peer is one connected client (phone or Mac) waiting for, or bridged to,
// its counterpart.
type peer struct {
	conn   *websocket.Conn
	role   role
	key    [32]byte
	remote string // remote address, for logs only

	// pairedCh is closed exactly once when the peer is bridged to its
	// counterpart. done is closed exactly once when the connection is
	// closed for any reason (replacement, timeout, remote close).
	pairedCh   chan struct{}
	pairedOnce sync.Once
	done       chan struct{}
	closeOnce  sync.Once
}

func newPeer(conn *websocket.Conn, r role, key [32]byte, remote string) *peer {
	return &peer{
		conn:     conn,
		role:     r,
		key:      key,
		remote:   remote,
		pairedCh: make(chan struct{}),
		done:     make(chan struct{}),
	}
}

// markPaired signals that this peer is now bridged to its counterpart.
func (p *peer) markPaired() {
	p.pairedOnce.Do(func() { close(p.pairedCh) })
}

// close terminates the WebSocket exactly once and signals done. It is
// safe to call from any goroutine (bridge directions, timeout,
// replacement). The close handshake runs in its own goroutine: nhooyr's
// Close waits up to ~5s for the peer to echo the close frame, and a peer
// that is not currently reading would stall teardown for that long.
// The socket is closed either way; the handshake is best effort.
func (p *peer) close(code websocket.StatusCode, reason string) {
	p.closeOnce.Do(func() {
		close(p.done)
		go func() {
			// Best effort: the peer may already be gone.
			_ = p.conn.Close(code, reason)
		}()
	})
}

// pair holds the two sides of one token. Either side may be nil while
// it waits for its counterpart.
type pair struct {
	phone *peer
	mac   *peer
}

// hub tracks all currently connected peers, grouped by pairing key.
type hub struct {
	mu    sync.Mutex
	pairs map[[32]byte]*pair
}

func newHub() *hub {
	return &hub{pairs: make(map[[32]byte]*pair)}
}

// register adds p to the hub. It returns the counterpart peer if one is
// already waiting with the same key (so the caller can bridge them), and
// the peer p replaces if one was already connected for the same role+key
// (the caller must close it).
func (h *hub) register(p *peer) (counterpart, replaced *peer) {
	h.mu.Lock()
	defer h.mu.Unlock()

	pr, ok := h.pairs[p.key]
	if !ok {
		pr = &pair{}
		h.pairs[p.key] = pr
	}
	switch p.role {
	case rolePhone:
		replaced = pr.phone
		pr.phone = p
		counterpart = pr.mac
	case roleMac:
		replaced = pr.mac
		pr.mac = p
		counterpart = pr.phone
	}
	return counterpart, replaced
}

// remove drops p from the hub. It is a no-op if p is no longer the
// registered peer for its role+key (e.g. it was already replaced).
func (h *hub) remove(p *peer) {
	h.mu.Lock()
	defer h.mu.Unlock()

	pr, ok := h.pairs[p.key]
	if !ok {
		return
	}
	switch p.role {
	case rolePhone:
		if pr.phone == p {
			pr.phone = nil
		}
	case roleMac:
		if pr.mac == p {
			pr.mac = nil
		}
	}
	if pr.phone == nil && pr.mac == nil {
		delete(h.pairs, p.key)
	}
}

// relayHello is the first text frame every client must send (protocol §2.8).
type relayHello struct {
	Type  string `json:"type"`
	Role  string `json:"role"`
	Token string `json:"token"`
}

// server is the relay: an HTTP server with /health and /mirror.
type server struct {
	hub *hub
}

func newServer() *server {
	return &server{hub: newHub()}
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/health", s.handleHealth)
	mux.HandleFunc("/mirror", s.handleMirror)
	return mux
}

// handleHealth answers GET /health with {"status":"ok"}.
func (s *server) handleHealth(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_, _ = w.Write([]byte(`{"status":"ok"}`))
}

// handleMirror upgrades the connection and runs the relay_hello handshake,
// then bridges the peer to its counterpart once one arrives.
func (s *server) handleMirror(w http.ResponseWriter, r *http.Request) {
	// The relay is reached via Cloudflare Tunnel + Cloudflare Access, and
	// the pairing token is the authentication; the browser Origin check
	// adds nothing here (clients are native apps that send no Origin),
	// so accept any origin.
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		OriginPatterns: []string{"*"},
	})
	if err != nil {
		log.Printf("mirror: accept failed from %s: %v", r.RemoteAddr, err)
		return
	}
	// The read limit is the largest legal frame (binary, 4 MiB). Text
	// frames are checked against their smaller 64 KiB limit after read.
	conn.SetReadLimit(maxBinaryFrame)

	remote := r.RemoteAddr
	log.Printf("mirror: connect remote=%s", remote)

	// The first frame must be relay_hello, within the unpaired timeout.
	helloCtx, cancel := context.WithTimeout(r.Context(), unpairedTimeout())
	defer cancel()
	p, err := s.readHello(helloCtx, conn, remote)
	if err != nil {
		log.Printf("mirror: hello failed remote=%s: %v", remote, err)
		_ = conn.Close(websocket.StatusPolicyViolation, "bad relay_hello")
		return
	}

	// From here on the peer is registered; the hub owns the pairing.
	counterpart, replaced := s.hub.register(p)
	if replaced != nil {
		log.Printf("mirror: replace role=%s key=%s remote=%s (old connection closed)", p.role, shortKey(p.key), p.remote)
		replaced.close(websocket.StatusPolicyViolation, "replaced by a new connection")
		s.hub.remove(replaced)
	}

	if counterpart != nil {
		// The counterpart arrived first and is waiting in its own
		// handler; bridge the two now. This handler runs one direction,
		// a new goroutine runs the other.
		s.startBridge(p, counterpart)
		return
	}

	// We arrived first: wait for the counterpart, the unpaired timeout,
	// or the connection going away (replacement closes it). Frames the
	// client sends in the meantime (e.g. its `hello`) sit in the socket
	// buffers until the bridge starts reading.
	log.Printf("mirror: waiting role=%s key=%s remote=%s", p.role, shortKey(p.key), p.remote)
	timer := time.AfterFunc(unpairedTimeout(), func() {
		log.Printf("mirror: unpaired timeout role=%s key=%s remote=%s", p.role, shortKey(p.key), p.remote)
		p.close(websocket.StatusPolicyViolation, "unpaired timeout")
		s.hub.remove(p)
	})
	defer timer.Stop()

	select {
	case <-p.pairedCh:
		// Paired: the counterpart's handler owns both forward
		// directions now; this handler can return. The connection
		// stays alive because the forward goroutines hold it.
		return
	case <-p.done:
		return
	}
}

// readHello reads and validates the first frame. It must be a text frame
// holding a relay_hello JSON object with a valid role and a non-empty token.
func (s *server) readHello(ctx context.Context, conn *websocket.Conn, remote string) (*peer, error) {
	msgType, data, err := conn.Read(ctx)
	if err != nil {
		return nil, fmt.Errorf("reading first frame: %w", err)
	}
	if msgType != websocket.MessageText {
		return nil, errors.New("first frame must be text")
	}
	if len(data) > maxTextFrame {
		return nil, errors.New("relay_hello exceeds 64 KiB")
	}
	var hello relayHello
	if err := json.Unmarshal(data, &hello); err != nil {
		return nil, fmt.Errorf("relay_hello is not valid JSON: %w", err)
	}
	if hello.Type != "relay_hello" {
		return nil, fmt.Errorf("first frame type is %q, want relay_hello", hello.Type)
	}
	var r role
	switch hello.Role {
	case "phone":
		r = rolePhone
	case "mac":
		r = roleMac
	default:
		return nil, fmt.Errorf("unknown role %q", hello.Role)
	}
	if hello.Token == "" {
		return nil, errors.New("relay_hello has an empty token")
	}
	return newPeer(conn, r, pairingKey(hello.Token), remote), nil
}

// bridge owns one paired connection: its teardown (unregister + close
// both sides + log) runs exactly once, whichever direction fails first.
type bridge struct {
	hub  *hub
	a, b *peer
	once sync.Once
}

func (br *bridge) teardown() {
	br.once.Do(func() {
		br.hub.remove(br.a)
		br.hub.remove(br.b)
		br.a.close(websocket.StatusNormalClosure, "pair ended")
		br.b.close(websocket.StatusNormalClosure, "pair ended")
		log.Printf("mirror: unpaired key=%s", shortKey(br.a.key))
	})
}

// startBridge connects two paired peers and forwards frames in both
// directions until either side disconnects or errors. Frames are
// forwarded unchanged; their contents are never parsed, stored, or logged.
// It blocks until the pair ends.
func (s *server) startBridge(a, b *peer) {
	br := &bridge{hub: s.hub, a: a, b: b}
	a.markPaired()
	b.markPaired()
	log.Printf("mirror: paired key=%s phone=%s mac=%s", shortKey(a.key), peerAddr(a, b, rolePhone), peerAddr(a, b, roleMac))

	go s.forward(b, a, br)
	s.forward(a, b, br)
	// forward() calls br.teardown() on exit, so by the time both
	// directions have returned the pair is fully torn down.
}

// peerAddr returns the remote address of whichever of a/b has the given role.
func peerAddr(a, b *peer, r role) string {
	for _, p := range []*peer{a, b} {
		if p.role == r {
			return p.remote
		}
	}
	return "?"
}

// forward copies frames from src to dst until src errors or closes, then
// tears the pair down. A text frame over 64 KiB is a protocol error: both
// sides are closed.
func (s *server) forward(src, dst *peer, br *bridge) {
	defer br.teardown()
	ctx := context.Background()
	for {
		msgType, data, err := src.conn.Read(ctx)
		if err != nil {
			return
		}
		if msgType == websocket.MessageText && len(data) > maxTextFrame {
			log.Printf("mirror: oversize text frame role=%s key=%s (%d bytes), closing", src.role, shortKey(src.key), len(data))
			return
		}
		if err := dst.conn.Write(ctx, msgType, data); err != nil {
			return
		}
	}
}

func main() {
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	addr := ":" + port

	srv := newServer()
	httpServer := &http.Server{
		Addr:              addr,
		Handler:           srv.routes(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	log.Printf("motomirror-relay listening on %s (endpoints: /health, /mirror)", addr)
	if err := httpServer.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatalf("server failed: %v", err)
	}
}
