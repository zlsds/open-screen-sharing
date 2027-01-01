package relay

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
	"golang.org/x/crypto/chacha20poly1305"
)

// RelayMode selects the transport recovery strategy.
type RelayMode uint8

const (
	// ModeRaw forwards raw UDP payloads with no outer header, FEC, or RTX (baseline).
	ModeRaw RelayMode = 0
	// ModePhase1RTX enables the 20B outer header, 4096-packet dedup window, and 250ms RTX/NACK (m=0).
	ModePhase1RTX RelayMode = 1
	// ModePhase2FECRTX enables Phase 1 plus dynamic RS-FEC (8+0..8+4) and Dual-Layer RCTL.
	ModePhase2FECRTX RelayMode = 2
)

func (m RelayMode) String() string {
	switch m {
	case ModeRaw:
		return "Raw UDP"
	case ModePhase1RTX:
		return "Phase 1 (RTX)"
	case ModePhase2FECRTX:
		return "Phase 2 (FEC+RTX+RCTL)"
	default:
		return fmt.Sprintf("Mode(%d)", uint8(m))
	}
}

const (
	controlProtoVersion = 1
	controlMaxFrameSize = 64 * 1024
	controlNonceSize    = 32
	controlIOTimeout    = 5 * time.Second
)

var (
	ErrControlAuthFailed  = errors.New("relay/control: PSK authentication failed")
	ErrControlBadFrame    = errors.New("relay/control: malformed control frame")
	ErrControlInvalidPort = errors.New("relay/control: no enabled media port announced")
	ErrControlRejected    = errors.New("relay/control: session rejected by relay server")
)

// PortLeg mirrors internal/rfb/media.Leg for JSON control announcements.
type PortLeg struct {
	Port    uint16 `json:"port"`
	Enabled bool   `json:"enabled"`
	HDR     bool   `json:"hdr,omitempty"`
}

// RelayPorts holds the decoded Apple screensharingd UDP ports announced by the client.
// The relay ONLY receives port numbers and opaque session tokens — never RFB
// credentials, never SRTP master keys, and never AVConference negotiation secrets.
type RelayPorts struct {
	Audio  PortLeg `json:"audio"`
	Video  PortLeg `json:"video"`
	Video2 PortLeg `json:"video2"`
}

// RelayPortsFromMedia converts decoded internal/rfb/media.Ports into RelayPorts.
func RelayPortsFromMedia(p *media.Ports) RelayPorts {
	if p == nil {
		return RelayPorts{}
	}
	return RelayPorts{
		Audio:  PortLeg{Port: p.Audio.Port, Enabled: p.Audio.Enabled, HDR: p.Audio.HDR},
		Video:  PortLeg{Port: p.Video.Port, Enabled: p.Video.Enabled, HDR: p.Video.HDR},
		Video2: PortLeg{Port: p.Video2.Port, Enabled: p.Video2.Enabled, HDR: p.Video2.HDR},
	}
}

// ToMediaPorts converts RelayPorts back into *media.Ports.
func (p RelayPorts) ToMediaPorts() *media.Ports {
	return &media.Ports{
		Audio:  media.Leg{Port: p.Audio.Port, Enabled: p.Audio.Enabled, HDR: p.Audio.HDR},
		Video:  media.Leg{Port: p.Video.Port, Enabled: p.Video.Enabled, HDR: p.Video.HDR},
		Video2: media.Leg{Port: p.Video2.Port, Enabled: p.Video2.Enabled, HDR: p.Video2.HDR},
	}
}

// Valid reports whether at least one enabled leg carries a non-zero UDP port.
func (p RelayPorts) Valid() bool {
	return (p.Video.Enabled && p.Video.Port > 0) ||
		(p.Video2.Enabled && p.Video2.Port > 0) ||
		(p.Audio.Enabled && p.Audio.Port > 0)
}

// AnnounceRequest is sent encrypted from the client to the Mac relay over the
// authenticated control channel after Apple RFB media port negotiation completes.
type AnnounceRequest struct {
	SessionToken  string     `json:"session_token"`
	SessionID     uint32     `json:"session_id"`
	Mode          RelayMode  `json:"mode"`
	Ports         RelayPorts `json:"ports"`
	ClientUDPAddr string     `json:"client_udp_addr,omitempty"`
}

// AnnounceResponse is returned encrypted by the Mac relay after verifying the client.
type AnnounceResponse struct {
	Accepted     bool      `json:"accepted"`
	Reason       string    `json:"reason,omitempty"`
	SessionID    uint32    `json:"session_id"`
	RelayUDPPort uint16    `json:"relay_udp_port"`
	Mode         RelayMode `json:"mode"`
}

type controlChallenge struct {
	Version     uint8  `json:"version"`
	ServerNonce []byte `json:"server_nonce"`
}

type controlAuthEnvelope struct {
	ClientNonce []byte `json:"client_nonce"`
	Ciphertext  []byte `json:"ciphertext"`
	MAC         []byte `json:"mac"`
}

type controlRespEnvelope struct {
	Ciphertext []byte `json:"ciphertext"`
	MAC        []byte `json:"mac"`
}

// AnnounceHandler is invoked by ControlServer after PSK authentication and AEAD
// decryption succeed. It binds/provisions the UDP relay session and returns the response.
type AnnounceHandler func(req AnnounceRequest, remoteAddr net.Addr) (AnnounceResponse, error)

// ControlServer serves the PSK-authenticated ChaCha20-Poly1305 control channel on TCP.
type ControlServer struct {
	psk      []byte
	handler  AnnounceHandler
	listener net.Listener

	mu      sync.Mutex
	closed  bool
	wg      sync.WaitGroup
}

// NewControlServer binds a TCP listener on listenAddr and prepares the control server.
func NewControlServer(listenAddr string, psk []byte, handler AnnounceHandler) (*ControlServer, error) {
	if len(psk) == 0 {
		return nil, fmt.Errorf("%w: empty PSK", ErrControlAuthFailed)
	}
	if handler == nil {
		return nil, errors.New("relay/control: nil announce handler")
	}
	ln, err := net.Listen("tcp", listenAddr)
	if err != nil {
		return nil, err
	}
	keyCopy := make([]byte, len(psk))
	copy(keyCopy, psk)
	return &ControlServer{
		psk:      keyCopy,
		handler:  handler,
		listener: ln,
	}, nil
}

// Addr returns the bound TCP listener address.
func (s *ControlServer) Addr() net.Addr {
	return s.listener.Addr()
}

// Serve accepts incoming control handshakes until Close is called.
func (s *ControlServer) Serve() error {
	for {
		conn, err := s.listener.Accept()
		if err != nil {
			s.mu.Lock()
			closed := s.closed
			s.mu.Unlock()
			if closed {
				return nil
			}
			return err
		}
		s.wg.Add(1)
		go func(c net.Conn) {
			defer s.wg.Done()
			defer c.Close()
			_ = s.handleConn(c)
		}(conn)
	}
}

// Close shuts down the listener and waits for active handshakes to finish.
func (s *ControlServer) Close() error {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	s.closed = true
	s.mu.Unlock()
	err := s.listener.Close()
	s.wg.Wait()
	return err
}

func (s *ControlServer) handleConn(conn net.Conn) error {
	_ = conn.SetDeadline(time.Now().Add(controlIOTimeout))

	serverNonce := make([]byte, controlNonceSize)
	if _, err := io.ReadFull(rand.Reader, serverNonce); err != nil {
		return err
	}
	if err := writeControlJSON(conn, controlChallenge{
		Version:     controlProtoVersion,
		ServerNonce: serverNonce,
	}); err != nil {
		return err
	}

	var env controlAuthEnvelope
	if err := readControlJSON(conn, &env); err != nil {
		return err
	}
	if len(env.ClientNonce) != controlNonceSize || len(env.MAC) != sha256.Size || len(env.Ciphertext) == 0 {
		return ErrControlBadFrame
	}

	expectedMAC := computeControlMAC(s.psk, "oss-relay-auth-c2s-v1", serverNonce, env.ClientNonce, env.Ciphertext)
	if subtle.ConstantTimeCompare(env.MAC, expectedMAC) != 1 {
		return ErrControlAuthFailed
	}

	aead, c2sNonce, s2cNonce, err := deriveControlAEAD(s.psk, serverNonce, env.ClientNonce)
	if err != nil {
		return err
	}
	plain, err := aead.Open(nil, c2sNonce, env.Ciphertext, nil)
	if err != nil {
		return ErrControlAuthFailed
	}

	var req AnnounceRequest
	if err := json.Unmarshal(plain, &req); err != nil {
		return ErrControlBadFrame
	}
	if req.SessionToken == "" || !req.Ports.Valid() {
		resp := AnnounceResponse{
			Accepted:  false,
			Reason:    ErrControlInvalidPort.Error(),
			SessionID: req.SessionID,
		}
		return s.sendEncryptedResp(conn, aead, s2cNonce, serverNonce, env.ClientNonce, resp)
	}

	resp, err := s.handler(req, conn.RemoteAddr())
	if err != nil {
		resp = AnnounceResponse{
			Accepted:  false,
			Reason:    err.Error(),
			SessionID: req.SessionID,
		}
	}
	return s.sendEncryptedResp(conn, aead, s2cNonce, serverNonce, env.ClientNonce, resp)
}

func (s *ControlServer) sendEncryptedResp(
	conn net.Conn,
	aead interface {
		Seal(dst, nonce, plaintext, additionalData []byte) []byte
	},
	s2cNonce, serverNonce, clientNonce []byte,
	resp AnnounceResponse,
) error {
	raw, err := json.Marshal(resp)
	if err != nil {
		return err
	}
	ct := aead.Seal(nil, s2cNonce, raw, nil)
	mac := computeControlMAC(s.psk, "oss-relay-auth-s2c-v1", serverNonce, clientNonce, ct)
	return writeControlJSON(conn, controlRespEnvelope{
		Ciphertext: ct,
		MAC:        mac,
	})
}

// ControlClient performs the mutually authenticated PSK handshake with ControlServer.
type ControlClient struct {
	psk []byte
}

// NewControlClient constructs a control client with the shared PSK.
func NewControlClient(psk []byte) (*ControlClient, error) {
	if len(psk) == 0 {
		return nil, fmt.Errorf("%w: empty PSK", ErrControlAuthFailed)
	}
	keyCopy := make([]byte, len(psk))
	copy(keyCopy, psk)
	return &ControlClient{psk: keyCopy}, nil
}

// Announce connects to the Mac relay control server, completes challenge-response
// mutual authentication, announces the decoded Apple media Ports and session token,
// and returns the relay's accepted session details.
func (c *ControlClient) Announce(ctx context.Context, serverAddr string, req AnnounceRequest) (AnnounceResponse, error) {
	if !req.Ports.Valid() {
		return AnnounceResponse{}, ErrControlInvalidPort
	}
	dialer := &net.Dialer{Timeout: controlIOTimeout}
	conn, err := dialer.DialContext(ctx, "tcp", serverAddr)
	if err != nil {
		return AnnounceResponse{}, err
	}
	defer conn.Close()

	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	} else {
		_ = conn.SetDeadline(time.Now().Add(controlIOTimeout))
	}

	var ch controlChallenge
	if err := readControlJSON(conn, &ch); err != nil {
		return AnnounceResponse{}, err
	}
	if ch.Version != controlProtoVersion || len(ch.ServerNonce) != controlNonceSize {
		return AnnounceResponse{}, ErrControlBadFrame
	}

	clientNonce := make([]byte, controlNonceSize)
	if _, err := io.ReadFull(rand.Reader, clientNonce); err != nil {
		return AnnounceResponse{}, err
	}

	aead, c2sNonce, s2cNonce, err := deriveControlAEAD(c.psk, ch.ServerNonce, clientNonce)
	if err != nil {
		return AnnounceResponse{}, err
	}

	plainReq, err := json.Marshal(req)
	if err != nil {
		return AnnounceResponse{}, err
	}
	ct := aead.Seal(nil, c2sNonce, plainReq, nil)
	mac := computeControlMAC(c.psk, "oss-relay-auth-c2s-v1", ch.ServerNonce, clientNonce, ct)

	if err := writeControlJSON(conn, controlAuthEnvelope{
		ClientNonce: clientNonce,
		Ciphertext:  ct,
		MAC:         mac,
	}); err != nil {
		return AnnounceResponse{}, err
	}

	var respEnv controlRespEnvelope
	if err := readControlJSON(conn, &respEnv); err != nil {
		return AnnounceResponse{}, err
	}
	if len(respEnv.MAC) != sha256.Size || len(respEnv.Ciphertext) == 0 {
		return AnnounceResponse{}, ErrControlBadFrame
	}

	expectedServerMAC := computeControlMAC(c.psk, "oss-relay-auth-s2c-v1", ch.ServerNonce, clientNonce, respEnv.Ciphertext)
	if subtle.ConstantTimeCompare(respEnv.MAC, expectedServerMAC) != 1 {
		return AnnounceResponse{}, ErrControlAuthFailed
	}

	plainResp, err := aead.Open(nil, s2cNonce, respEnv.Ciphertext, nil)
	if err != nil {
		return AnnounceResponse{}, ErrControlAuthFailed
	}
	var resp AnnounceResponse
	if err := json.Unmarshal(plainResp, &resp); err != nil {
		return AnnounceResponse{}, ErrControlBadFrame
	}
	if !resp.Accepted {
		return resp, fmt.Errorf("%w: %s", ErrControlRejected, resp.Reason)
	}
	return resp, nil
}

func computeControlMAC(psk []byte, domain string, serverNonce, clientNonce, payload []byte) []byte {
	m := hmac.New(sha256.New, psk)
	m.Write([]byte(domain))
	m.Write(serverNonce)
	m.Write(clientNonce)
	m.Write(payload)
	return m.Sum(nil)
}

func deriveControlAEAD(psk, serverNonce, clientNonce []byte) (aead interface {
	Seal(dst, nonce, plaintext, additionalData []byte) []byte
	Open(dst, nonce, ciphertext, additionalData []byte) ([]byte, error)
}, c2sNonce, s2cNonce []byte, err error) {
	key := computeControlMAC(psk, "oss-relay-aead-v1", serverNonce, clientNonce, nil)
	cipher, err := chacha20poly1305.New(key)
	if err != nil {
		return nil, nil, nil, err
	}
	c2sFull := computeControlMAC(key, "oss-relay-nonce-c2s", nil, nil, nil)
	s2cFull := computeControlMAC(key, "oss-relay-nonce-s2c", nil, nil, nil)
	return cipher, c2sFull[:chacha20poly1305.NonceSize], s2cFull[:chacha20poly1305.NonceSize], nil
}

func writeControlJSON(w io.Writer, v any) error {
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	if len(raw) > controlMaxFrameSize {
		return ErrControlBadFrame
	}
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(raw)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	_, err = w.Write(raw)
	return err
}

func readControlJSON(r io.Reader, dst any) error {
	var hdr [4]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return err
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if n == 0 || n > controlMaxFrameSize {
		return ErrControlBadFrame
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(r, buf); err != nil {
		return err
	}
	return json.Unmarshal(buf, dst)
}
