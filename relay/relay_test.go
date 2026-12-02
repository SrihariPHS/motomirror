package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"nhooyr.io/websocket"
)

// --- pairing-key unit tests ---

func TestPairingKeyIsSHA256(t *testing.T) {
	want := sha256.Sum256([]byte("test-token"))
	if got := pairingKey("test-token"); got != want {
		t.Fatalf("pairingKey = %x, want %x", got, want)
	}
}

func TestPairingKeyDistinctTokens(t *testing.T) {
	if pairingKey("token-a") == pairingKey("token-b") {
		t.Fatal("different tokens produced the same pairing key")
	}
}

func TestShortKey(t *testing.T) {
	key := pairingKey("test-token")
	short := shortKey(key)
	if len(short) != 8 {
		t.Fatalf("shortKey = %q, want 8 hex chars", short)
	}
	if short != hex.EncodeToString(key[:4]) {
		t.Fatalf("shortKey = %q, want %q", short, hex.EncodeToString(key[:4]))
	}
	if _, err := hex.DecodeString(short); err != nil {
		t.Fatalf("shortKey %q is not hex: %v", short, err)
	}
}

// --- hub unit tests ---

func TestHubRegisterPairsCounterparts(t *testing.T) {
	h := newHub()
	phone := newPeer(nil, rolePhone, pairingKey("tok"), "phone-addr")
	mac := newPeer(nil, roleMac, pairingKey("tok"), "mac-addr")

	if cp, rep := h.register(phone); cp != nil || rep != nil {
		t.Fatalf("first register: counterpart=%v replaced=%v, want both nil", cp, rep)
	}
	cp, rep := h.register(mac)
	if cp != phone || rep != nil {
		t.Fatalf("second register: counterpart=%v replaced=%v, want phone/nil", cp, rep)
	}
}

func TestHubRegisterReplacesSameRole(t *testing.T) {
	h := newHub()
	phone1 := newPeer(nil, rolePhone, pairingKey("tok"), "phone-1")
	phone2 := newPeer(nil, rolePhone, pairingKey("tok"), "phone-2")
	mac := newPeer(nil, roleMac, pairingKey("tok"), "mac-addr")

	h.register(phone1)
	h.register(mac)
	cp, rep := h.register(phone2)
	if rep != phone1 {
		t.Fatalf("re-register phone: replaced=%v, want first phone", rep)
	}
	if cp != mac {
		t.Fatalf("re-register phone: counterpart=%v, want mac", cp)
	}
}

func TestHubRegisterDifferentTokensDoNotPair(t *testing.T) {
	h := newHub()
	phone := newPeer(nil, rolePhone, pairingKey("tok-a"), "phone-addr")
	mac := newPeer(nil, roleMac, pairingKey("tok-b"), "mac-addr")

	h.register(phone)
	if cp, _ := h.register(mac); cp != nil {
		t.Fatal("different tokens paired, want no counterpart")
	}
}

func TestHubRemove(t *testing.T) {
	h := newHub()
	key := pairingKey("tok")
	phone := newPeer(nil, rolePhone, key, "phone-addr")
	mac := newPeer(nil, roleMac, key, "mac-addr")

	h.register(phone)
	h.register(mac)
	h.remove(phone)

	// A new phone must not pair with the still-registered mac via the
	// removed peer, and must see the mac as its counterpart.
	phone2 := newPeer(nil, rolePhone, key, "phone-2")
	if cp, _ := h.register(phone2); cp != mac {
		t.Fatalf("after remove: counterpart=%v, want mac", cp)
	}

	// Removing a peer that is not registered is a no-op, not a panic.
	h.remove(phone)
}

// --- helpers for the in-process integration tests ---

func testServer(t *testing.T) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(newServer().routes())
	t.Cleanup(srv.Close)
	return srv
}

func wsURL(srv *httptest.Server) string {
	return "ws" + strings.TrimPrefix(srv.URL, "http") + "/mirror"
}

// dialRelay dials /mirror and sends relay_hello. The caller owns the conn.
func dialRelay(t *testing.T, ctx context.Context, url, roleName, token string) *websocket.Conn {
	t.Helper()
	conn, _, err := websocket.Dial(ctx, url, nil)
	if err != nil {
		t.Fatalf("dial %s: %v", roleName, err)
	}
	hello := `{"type":"relay_hello","role":"` + roleName + `","token":"` + token + `"}`
	if err := conn.Write(ctx, websocket.MessageText, []byte(hello)); err != nil {
		t.Fatalf("write relay_hello (%s): %v", roleName, err)
	}
	return conn
}

func readFrame(t *testing.T, ctx context.Context, conn *websocket.Conn) (websocket.MessageType, []byte) {
	t.Helper()
	msgType, data, err := conn.Read(ctx)
	if err != nil {
		t.Fatalf("read frame: %v", err)
	}
	return msgType, data
}

// --- integration tests: two real clients bridged through the server ---

func TestBridgeForwardsTextAndBinaryBothWays(t *testing.T) {
	srv := testServer(t)
	url := wsURL(srv)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	phone := dialRelay(t, ctx, url, "phone", "pair-token-1")
	defer phone.Close(websocket.StatusNormalClosure, "test done")
	mac := dialRelay(t, ctx, url, "mac", "pair-token-1")
	defer mac.Close(websocket.StatusNormalClosure, "test done")

	// relay_hello itself must never be forwarded: the first frame the
	// Mac sees must be the phone's hello, not the phone's relay_hello.
	phoneHello := `{"type":"hello","client":"motomirror-mac/1.0","want":["video"]}`
	if err := phone.Write(ctx, websocket.MessageText, []byte(phoneHello)); err != nil {
		t.Fatalf("phone write hello: %v", err)
	}
	msgType, data := readFrame(t, ctx, mac)
	if msgType != websocket.MessageText || string(data) != phoneHello {
		t.Fatalf("mac got type=%v data=%q, want text %q", msgType, data, phoneHello)
	}

	// Text Mac -> phone.
	macMsg := `{"type":"ping","t":1712345678901}`
	if err := mac.Write(ctx, websocket.MessageText, []byte(macMsg)); err != nil {
		t.Fatalf("mac write: %v", err)
	}
	msgType, data = readFrame(t, ctx, phone)
	if msgType != websocket.MessageText || string(data) != macMsg {
		t.Fatalf("phone got type=%v data=%q, want text %q", msgType, data, macMsg)
	}

	// Binary phone -> Mac (video frame, kind 0x01 + payload).
	video := []byte{0x01, 0x00, 0x00, 0x04, 0x12, 0x01, 0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x28}
	if err := phone.Write(ctx, websocket.MessageBinary, video); err != nil {
		t.Fatalf("phone write binary: %v", err)
	}
	msgType, data = readFrame(t, ctx, mac)
	if msgType != websocket.MessageBinary || !bytes.Equal(data, video) {
		t.Fatalf("mac got type=%v data=%x, want binary %x", msgType, data, video)
	}

	// Binary Mac -> phone (screenshot frame, kind 0x03 + payload).
	shot := []byte{0x03, 0x00, 0x00, 0x04, 0x38, 0x00, 0x00, 0x09, 0x60, 0x89, 0x50, 0x4e, 0x47}
	if err := mac.Write(ctx, websocket.MessageBinary, shot); err != nil {
		t.Fatalf("mac write binary: %v", err)
	}
	msgType, data = readFrame(t, ctx, phone)
	if msgType != websocket.MessageBinary || !bytes.Equal(data, shot) {
		t.Fatalf("phone got type=%v data=%x, want binary %x", msgType, data, shot)
	}
}

func TestBridgeEndsWhenOneSideDisconnects(t *testing.T) {
	srv := testServer(t)
	url := wsURL(srv)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	phone := dialRelay(t, ctx, url, "phone", "pair-token-2")
	mac := dialRelay(t, ctx, url, "mac", "pair-token-2")
	defer mac.Close(websocket.StatusNormalClosure, "test done")

	// Pair them with one exchange so the bridge is definitely up.
	if err := phone.Write(ctx, websocket.MessageText, []byte(`{"type":"ping"}`)); err != nil {
		t.Fatalf("phone write: %v", err)
	}
	readFrame(t, ctx, mac)

	// Phone goes away; the Mac's next read must fail (pair torn down).
	phone.Close(websocket.StatusNormalClosure, "bye")
	readCtx, readCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer readCancel()
	if _, _, err := mac.Read(readCtx); err == nil {
		t.Fatal("mac read succeeded after phone disconnected, want an error")
	}
}

func TestReplacementClosesOldConnection(t *testing.T) {
	srv := testServer(t)
	url := wsURL(srv)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	phone1 := dialRelay(t, ctx, url, "phone", "pair-token-3")
	phone2 := dialRelay(t, ctx, url, "phone", "pair-token-3")
	defer phone2.Close(websocket.StatusNormalClosure, "test done")
	mac := dialRelay(t, ctx, url, "mac", "pair-token-3")
	defer mac.Close(websocket.StatusNormalClosure, "test done")

	// The replaced phone's connection must be closed: its next read fails.
	readCtx, readCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer readCancel()
	if _, _, err := phone1.Read(readCtx); err == nil {
		t.Fatal("replaced phone read succeeded, want the connection closed")
	}

	// The new phone is the live one: it can still talk to the Mac.
	if err := phone2.Write(ctx, websocket.MessageText, []byte(`{"type":"ping"}`)); err != nil {
		t.Fatalf("new phone write: %v", err)
	}
	msgType, data := readFrame(t, ctx, mac)
	if msgType != websocket.MessageText || string(data) != `{"type":"ping"}` {
		t.Fatalf("mac got type=%v data=%q, want the new phone's ping", msgType, data)
	}
}

func TestBadHelloClosesConnection(t *testing.T) {
	srv := testServer(t)
	url := wsURL(srv)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	conn, _, err := websocket.Dial(ctx, url, nil)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer conn.Close(websocket.StatusNormalClosure, "test done")

	// First frame is not a relay_hello: the server must close us.
	if err := conn.Write(ctx, websocket.MessageText, []byte(`{"type":"hello"}`)); err != nil {
		t.Fatalf("write: %v", err)
	}
	readCtx, readCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer readCancel()
	if _, _, err := conn.Read(readCtx); err == nil {
		t.Fatal("read succeeded after a bad first frame, want the connection closed")
	}
}

func TestBadRoleClosesConnection(t *testing.T) {
	srv := testServer(t)
	url := wsURL(srv)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	conn, _, err := websocket.Dial(ctx, url, nil)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer conn.Close(websocket.StatusNormalClosure, "test done")

	if err := conn.Write(ctx, websocket.MessageText,
		[]byte(`{"type":"relay_hello","role":"tablet","token":"x"}`)); err != nil {
		t.Fatalf("write: %v", err)
	}
	readCtx, readCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer readCancel()
	if _, _, err := conn.Read(readCtx); err == nil {
		t.Fatal("read succeeded after a bad role, want the connection closed")
	}
}

func TestOversizeTextFrameClosesConnection(t *testing.T) {
	srv := testServer(t)
	url := wsURL(srv)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	phone := dialRelay(t, ctx, url, "phone", "pair-token-4")
	defer phone.Close(websocket.StatusNormalClosure, "test done")
	mac := dialRelay(t, ctx, url, "mac", "pair-token-4")
	defer mac.Close(websocket.StatusNormalClosure, "test done")

	// One byte over the 64 KiB text limit.
	big := strings.Repeat("x", maxTextFrame+1)
	if err := phone.Write(ctx, websocket.MessageText, []byte(big)); err != nil {
		t.Fatalf("phone write oversize: %v", err)
	}
	readCtx, readCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer readCancel()
	if _, _, err := phone.Read(readCtx); err == nil {
		t.Fatal("phone read succeeded after an oversize text frame, want the connection closed")
	}
	// The pair is torn down, so the Mac is closed too.
	readCtx2, readCancel2 := context.WithTimeout(context.Background(), 5*time.Second)
	defer readCancel2()
	if _, _, err := mac.Read(readCtx2); err == nil {
		t.Fatal("mac read succeeded after the peer sent an oversize frame, want the connection closed")
	}
}

func TestUnpairedTimeout(t *testing.T) {
	old := unpairedTimeoutNs.Load()
	unpairedTimeoutNs.Store(int64(200 * time.Millisecond))
	t.Cleanup(func() { unpairedTimeoutNs.Store(old) })

	srv := testServer(t)
	url := wsURL(srv)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	phone := dialRelay(t, ctx, url, "phone", "pair-token-5")
	defer phone.Close(websocket.StatusNormalClosure, "test done")

	// No Mac ever arrives: the server must close the phone after the timeout.
	readCtx, readCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer readCancel()
	if _, _, err := phone.Read(readCtx); err == nil {
		t.Fatal("phone read succeeded past the unpaired timeout, want the connection closed")
	}
}

func TestHealth(t *testing.T) {
	srv := testServer(t)

	resp, err := http.Get(srv.URL + "/health")
	if err != nil {
		t.Fatalf("GET /health: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /health status = %d, want 200", resp.StatusCode)
	}
	if ct := resp.Header.Get("Content-Type"); ct != "application/json" {
		t.Fatalf("GET /health Content-Type = %q, want application/json", ct)
	}
	buf := new(bytes.Buffer)
	if _, err := buf.ReadFrom(resp.Body); err != nil {
		t.Fatalf("read /health body: %v", err)
	}
	if got := strings.TrimSpace(buf.String()); got != `{"status":"ok"}` {
		t.Fatalf("GET /health body = %q, want {\"status\":\"ok\"}", got)
	}
}
