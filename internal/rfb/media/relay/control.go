package relay

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
)

// RelayMode selects the transport recovery strategy.
type RelayMode uint8

// TunnelMode is an alias for RelayMode used by media.RelayConfig.
type TunnelMode = RelayMode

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

	controlRPCDeviceControl = "device_control"

	// Device control RPC actions (shutdown is intentionally omitted).
	DeviceControlActionStatus        = "status"
	DeviceControlActionSetBrightness = "set_brightness"
	DeviceControlActionSetVolume     = "set_volume"
	DeviceControlActionSetDisplay    = "set_display"
	DeviceControlActionSetCaffeinate = "set_caffeinate"
	DeviceControlActionRestart       = "restart"

	// MinMediaPort and MaxMediaPort enforce safe unprivileged UDP port bounds
	// (1024 <= port <= 65535) for announced Apple screensharingd media legs.
	MinMediaPort = 1024
	MaxMediaPort = 65535
)

var (
	ErrControlAuthFailed        = errors.New("relay/control: PSK authentication failed")
	ErrControlBadFrame          = errors.New("relay/control: malformed control frame")
	ErrControlInvalidPort       = errors.New("relay/control: invalid or missing media port (must be 1024..65535)")
	ErrControlInvalidSession    = errors.New("relay/control: invalid session token or zero session_id")
	ErrControlStaleGeneration   = errors.New("relay/control: stale session generation")
	ErrControlRejected          = errors.New("relay/control: session rejected by relay server")
	ErrControlInvalidAction     = errors.New("relay/control: invalid or unsupported device control action")
	ErrControlInvalidParameters = errors.New("relay/control: invalid device control parameters")
)

// RelayPortSpec describes a single announced Apple screensharingd UDP media leg.
// Kept purely self-contained in package relay (zero import of internal/rfb/media)
// so internal/rfb/media can import internal/rfb/media/relay with no import cycle.
type RelayPortSpec struct {
	Port    uint16 `json:"port"`
	Enabled bool   `json:"enabled"`
	HDR     bool   `json:"hdr,omitempty"`
}

// PortLeg is an alias for RelayPortSpec preserved for backwards compatibility.
type PortLeg = RelayPortSpec

// ValidPort reports whether port is within safe unprivileged bounds [1024, 65535].
func ValidPort(port uint16) bool {
	return int(port) >= MinMediaPort && int(port) <= MaxMediaPort
}

// RelayPorts holds the decoded Apple screensharingd UDP ports announced by the client.
// The relay ONLY receives port numbers and opaque session tokens — never RFB
// credentials, never SRTP master keys, and never AVConference negotiation secrets.
type RelayPorts struct {
	Audio  RelayPortSpec `json:"audio"`
	Video  RelayPortSpec `json:"video"`
	Video2 RelayPortSpec `json:"video2"`
}

// Validate checks that at least one leg is enabled and every enabled leg has
// a port strictly within [1024, 65535].
func (p RelayPorts) Validate() error {
	enabledCount := 0
	for _, leg := range []RelayPortSpec{p.Video, p.Video2, p.Audio} {
		if !leg.Enabled {
			continue
		}
		if !ValidPort(leg.Port) {
			return fmt.Errorf("%w: port=%d", ErrControlInvalidPort, leg.Port)
		}
		enabledCount++
	}
	if enabledCount == 0 {
		return ErrControlInvalidPort
	}
	return nil
}

// Valid reports whether RelayPorts satisfies Validate().
func (p RelayPorts) Valid() bool {
	return p.Validate() == nil
}

// AnnounceRequest is sent encrypted from the client to the Mac relay over the
// authenticated control channel after Apple RFB media port negotiation completes.
type AnnounceRequest struct {
	SessionToken       string     `json:"session_token"`
	SessionID          uint32     `json:"session_id"`
	Generation         uint64     `json:"generation,omitempty"`
	Mode               RelayMode  `json:"mode"`
	Ports              RelayPorts `json:"ports"`
	ClientUDPAddr      string     `json:"client_udp_addr,omitempty"`
	ClientAudioUDPAddr string     `json:"client_audio_udp_addr,omitempty"`
	KeepAlive          bool       `json:"keep_alive,omitempty"`
}

// AnnounceResponse is returned encrypted by the Mac relay after verifying the client.
type AnnounceResponse struct {
	Accepted          bool      `json:"accepted"`
	Reason            string    `json:"reason,omitempty"`
	SessionID         uint32    `json:"session_id"`
	Generation        uint64    `json:"generation,omitempty"`
	RelayUDPPort      uint16    `json:"relay_udp_port"`
	RelayAudioUDPPort uint16    `json:"relay_audio_udp_port,omitempty"`
	MaxPayloadSize    int       `json:"max_payload_size,omitempty"`
	Mode              RelayMode `json:"mode"`

	// BindingCloser is a server-side-only handle (never serialized on the wire)
	// that ControlServer closes automatically when this session is replaced by a
	// newer generation, when a KeepAlive control connection disconnects, or when
	// ControlServer.Close() is called.
	BindingCloser io.Closer `json:"-"`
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

// DeviceControlRequest is sent encrypted over the authenticated PSK control
// channel to query or adjust Mac hardware/system controls. Shutdown is
// intentionally excluded.
type DeviceControlRequest struct {
	RPC     string `json:"rpc"`
	Action  string `json:"action"`
	Value   *int   `json:"value,omitempty"`
	Muted   *bool  `json:"muted,omitempty"`
	On      *bool  `json:"on,omitempty"`
	Enabled *bool  `json:"enabled,omitempty"`
}

// DeviceControlStatus reports the live Mac hardware & power state.
type DeviceControlStatus struct {
	BrightnessPct    int    `json:"brightnessPct"`
	VolumePct        int    `json:"volumePct"`
	Muted            bool   `json:"muted"`
	DisplayAsleep    bool   `json:"displayAsleep"`
	CaffeinateState  string `json:"caffeinateState"`
	CaffeinateDetail string `json:"caffeinateDetail,omitempty"`
	Transport        string `json:"transport"`
}

// DeviceControlResponse is returned encrypted by ControlServer for a DeviceControlRequest.
type DeviceControlResponse struct {
	OK     bool                `json:"ok"`
	Error  string              `json:"error,omitempty"`
	Status DeviceControlStatus `json:"status"`
}

// ValidateDeviceControlRequest enforces the strict allow-list of device control
// actions and parameter bounds.
func ValidateDeviceControlRequest(req DeviceControlRequest) error {
	switch req.Action {
	case DeviceControlActionStatus, DeviceControlActionRestart:
		return nil
	case DeviceControlActionSetBrightness:
		if req.Value == nil || *req.Value < 0 || *req.Value > 100 {
			return fmt.Errorf("%w: set_brightness requires value in 0..100", ErrControlInvalidParameters)
		}
		return nil
	case DeviceControlActionSetVolume:
		if req.Value == nil && req.Muted == nil {
			return fmt.Errorf("%w: set_volume requires value or muted", ErrControlInvalidParameters)
		}
		if req.Value != nil && (*req.Value < 0 || *req.Value > 100) {
			return fmt.Errorf("%w: set_volume value must be in 0..100", ErrControlInvalidParameters)
		}
		return nil
	case DeviceControlActionSetDisplay:
		if req.On == nil {
			return fmt.Errorf("%w: set_display requires on", ErrControlInvalidParameters)
		}
		return nil
	case DeviceControlActionSetCaffeinate:
		if req.Enabled == nil {
			return fmt.Errorf("%w: set_caffeinate requires enabled", ErrControlInvalidParameters)
		}
		return nil
	default:
		return fmt.Errorf("%w: %q", ErrControlInvalidAction, req.Action)
	}
}

// DeviceControlHandler handles authenticated DeviceControlRequest RPCs on ControlServer.
type DeviceControlHandler func(ctx context.Context, req DeviceControlRequest, remoteAddr net.Addr) (DeviceControlResponse, error)

type controlDispatchHeader struct {
	RPC string `json:"rpc,omitempty"`
}

// AnnounceHandler is invoked by ControlServer after PSK authentication, AEAD
// decryption, port-bounds validation, and monotonic Generation fencing succeed.
// Any previous active session's BindingCloser has already been closed before
// AnnounceHandler runs so local UDP ports can be rebound cleanly.
type AnnounceHandler func(req AnnounceRequest, remoteAddr net.Addr) (AnnounceResponse, error)

type activeControlSession struct {
	sessionID  uint32
	generation uint64
	token      string
	closer     io.Closer
	keepConn   net.Conn
}

// ControlServer serves the PSK-authenticated ChaCha20-Poly1305 control channel on TCP.
// It enforces monotonic Generation fencing, strict port bounds [1024..65535],
// lock-safe startup/shutdown, and clean session teardown on re-bind or disconnect.
type ControlServer struct {
	psk      []byte
	handler  AnnounceHandler
	listener net.Listener

	deviceControlMu      sync.RWMutex
	deviceControlHandler DeviceControlHandler

	// mu guards closed, conns, and wg.Add(1) so Serve() and Close() never race.
	mu     sync.Mutex
	closed bool
	conns  map[net.Conn]struct{}
	wg     sync.WaitGroup

	// bindMu serializes generation checks, active session replacement, and teardown.
	// Never acquired while holding mu.
	bindMu        sync.Mutex
	maxGeneration uint64
	active        *activeControlSession
}

// SetDeviceControlHandler registers (or clears) the authenticated device control RPC handler.
func (s *ControlServer) SetDeviceControlHandler(h DeviceControlHandler) {
	s.deviceControlMu.Lock()
	s.deviceControlHandler = h
	s.deviceControlMu.Unlock()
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
	return &ControlServer{
		psk:      normalizeControlPSK(psk),
		handler:  handler,
		listener: ln,
		conns:    make(map[net.Conn]struct{}),
	}, nil
}

// Addr returns the bound TCP listener address.
func (s *ControlServer) Addr() net.Addr {
	return s.listener.Addr()
}

// ActiveSession returns the currently active session's ID and generation, if any.
func (s *ControlServer) ActiveSession() (sessionID uint32, generation uint64, ok bool) {
	s.bindMu.Lock()
	defer s.bindMu.Unlock()
	if s.active == nil {
		return 0, 0, false
	}
	return s.active.sessionID, s.active.generation, true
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

		// Guard closed check + socket registration + wg.Add(1) under the same mutex
		// so Close() can never race with Accept() or leak sockets.
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			_ = conn.Close()
			return nil
		}
		s.conns[conn] = struct{}{}
		s.wg.Add(1)
		s.mu.Unlock()

		go func(c net.Conn) {
			defer s.wg.Done()
			defer func() {
				s.mu.Lock()
				delete(s.conns, c)
				s.mu.Unlock()
				_ = c.Close()
			}()
			_ = s.handleConn(c)
		}(conn)
	}
}

// Close shuts down the listener, closes active control connections, waits for
// all handlers to finish, and tears down any remaining active session binding.
func (s *ControlServer) Close() error {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	s.closed = true
	conns := make([]net.Conn, 0, len(s.conns))
	for c := range s.conns {
		conns = append(conns, c)
	}
	s.mu.Unlock()

	err := s.listener.Close()
	for _, c := range conns {
		_ = c.Close()
	}
	s.wg.Wait()

	s.bindMu.Lock()
	active := s.active
	s.active = nil
	s.bindMu.Unlock()
	if active != nil && active.closer != nil {
		_ = active.closer.Close()
	}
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

	var dispatch controlDispatchHeader
	if err := json.Unmarshal(plain, &dispatch); err != nil {
		return ErrControlBadFrame
	}
	if dispatch.RPC == controlRPCDeviceControl {
		return s.handleDeviceControl(conn, aead, s2cNonce, serverNonce, env.ClientNonce, plain)
	}

	var req AnnounceRequest
	if err := json.Unmarshal(plain, &req); err != nil {
		return ErrControlBadFrame
	}
	if req.SessionToken == "" || req.SessionID == 0 {
		resp := AnnounceResponse{
			Accepted:  false,
			Reason:    ErrControlInvalidSession.Error(),
			SessionID: req.SessionID,
		}
		return s.sendEncryptedResp(conn, aead, s2cNonce, serverNonce, env.ClientNonce, resp)
	}
	if err := req.Ports.Validate(); err != nil {
		resp := AnnounceResponse{
			Accepted:  false,
			Reason:    err.Error(),
			SessionID: req.SessionID,
		}
		return s.sendEncryptedResp(conn, aead, s2cNonce, serverNonce, env.ClientNonce, resp)
	}

	s.bindMu.Lock()
	assignedGen := req.Generation
	if assignedGen == 0 {
		assignedGen = s.maxGeneration + 1
	} else if assignedGen <= s.maxGeneration {
		curGen := s.maxGeneration
		s.bindMu.Unlock()
		resp := AnnounceResponse{
			Accepted:   false,
			Reason:     fmt.Sprintf("%s: got %d <= active %d", ErrControlStaleGeneration.Error(), req.Generation, curGen),
			SessionID:  req.SessionID,
			Generation: curGen,
		}
		return s.sendEncryptedResp(conn, aead, s2cNonce, serverNonce, env.ClientNonce, resp)
	}

	// Tear down any previous active session cleanly BEFORE binding new ports.
	prev := s.active
	s.active = nil
	if prev != nil {
		if prev.keepConn != nil {
			_ = prev.keepConn.Close()
		}
		if prev.closer != nil {
			_ = prev.closer.Close()
		}
	}

	req.Generation = assignedGen
	resp, herr := s.handler(req, conn.RemoteAddr())
	if herr != nil || !resp.Accepted {
		s.bindMu.Unlock()
		if herr != nil {
			resp = AnnounceResponse{
				Accepted:   false,
				Reason:     herr.Error(),
				SessionID:  req.SessionID,
				Generation: assignedGen,
			}
		} else {
			resp.Generation = assignedGen
		}
		return s.sendEncryptedResp(conn, aead, s2cNonce, serverNonce, env.ClientNonce, resp)
	}

	s.maxGeneration = assignedGen
	resp.Generation = assignedGen
	var keepConn net.Conn
	if req.KeepAlive {
		keepConn = conn
	}
	s.active = &activeControlSession{
		sessionID:  req.SessionID,
		generation: assignedGen,
		token:      req.SessionToken,
		closer:     resp.BindingCloser,
		keepConn:   keepConn,
	}
	s.bindMu.Unlock()

	if err := s.sendEncryptedResp(conn, aead, s2cNonce, serverNonce, env.ClientNonce, resp); err != nil {
		s.teardownGeneration(assignedGen)
		return err
	}

	if !req.KeepAlive {
		return nil
	}

	// Hold the authenticated control TCP connection open; client disconnect or
	// session replacement tears down this generation's binding cleanly.
	_ = conn.SetDeadline(time.Time{})
	if tc, ok := conn.(*net.TCPConn); ok {
		_ = tc.SetKeepAlive(true)
		_ = tc.SetKeepAlivePeriod(5 * time.Second)
	}
	var drainBuf [64]byte
	for {
		if _, err := conn.Read(drainBuf[:]); err != nil {
			break
		}
	}
	s.teardownGeneration(assignedGen)
	return nil
}

func (s *ControlServer) teardownGeneration(gen uint64) {
	s.bindMu.Lock()
	var closer io.Closer
	if s.active != nil && s.active.generation == gen {
		closer = s.active.closer
		s.active = nil
	}
	s.bindMu.Unlock()
	if closer != nil {
		_ = closer.Close()
	}
}

func (s *ControlServer) handleDeviceControl(
	conn net.Conn,
	aead interface {
		Seal(dst, nonce, plaintext, additionalData []byte) []byte
	},
	s2cNonce, serverNonce, clientNonce, plain []byte,
) error {
	var req DeviceControlRequest
	if err := json.Unmarshal(plain, &req); err != nil {
		return ErrControlBadFrame
	}
	if err := ValidateDeviceControlRequest(req); err != nil {
		return s.sendEncryptedJSON(conn, aead, s2cNonce, serverNonce, clientNonce, DeviceControlResponse{
			OK:    false,
			Error: err.Error(),
		})
	}

	s.deviceControlMu.RLock()
	h := s.deviceControlHandler
	s.deviceControlMu.RUnlock()
	if h == nil {
		return s.sendEncryptedJSON(conn, aead, s2cNonce, serverNonce, clientNonce, DeviceControlResponse{
			OK:    false,
			Error: "device control is not enabled on this relay",
		})
	}

	ctx, cancel := context.WithTimeout(context.Background(), controlIOTimeout)
	defer cancel()
	resp, herr := h(ctx, req, conn.RemoteAddr())
	if herr != nil {
		resp.OK = false
		if resp.Error == "" {
			resp.Error = herr.Error()
		}
	}
	if resp.Status.Transport == "" {
		resp.Status.Transport = "relay"
	}
	return s.sendEncryptedJSON(conn, aead, s2cNonce, serverNonce, clientNonce, resp)
}

func (s *ControlServer) sendEncryptedResp(
	conn net.Conn,
	aead interface {
		Seal(dst, nonce, plaintext, additionalData []byte) []byte
	},
	s2cNonce, serverNonce, clientNonce []byte,
	resp AnnounceResponse,
) error {
	return s.sendEncryptedJSON(conn, aead, s2cNonce, serverNonce, clientNonce, resp)
}

func (s *ControlServer) sendEncryptedJSON(
	conn net.Conn,
	aead interface {
		Seal(dst, nonce, plaintext, additionalData []byte) []byte
	},
	s2cNonce, serverNonce, clientNonce []byte,
	payload any,
) error {
	raw, err := json.Marshal(payload)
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

// ControlSession represents an active KeepAlive control connection returned by
// ControlClient.OpenSession. Closing it immediately signals ControlServer to
// tear down the associated relay session bindings.
type ControlSession struct {
	conn net.Conn
	done chan struct{}
	once sync.Once
}

func newControlSession(conn net.Conn) *ControlSession {
	cs := &ControlSession{
		conn: conn,
		done: make(chan struct{}),
	}
	if conn == nil {
		close(cs.done)
		return cs
	}
	go cs.watch()
	return cs
}

func (cs *ControlSession) watch() {
	defer close(cs.done)
	var buf [64]byte
	for {
		if _, err := cs.conn.Read(buf[:]); err != nil {
			return
		}
	}
}

// Done returns a channel that closes as soon as the persistent control TCP
// connection is closed by the peer, encounters a read error, or is closed locally.
func (cs *ControlSession) Done() <-chan struct{} {
	if cs == nil {
		return nil
	}
	return cs.done
}

// Close closes the persistent control connection, triggering immediate teardown
// of the session binding on ControlServer and waiting for the monitor goroutine to exit.
func (cs *ControlSession) Close() error {
	if cs == nil {
		return nil
	}
	var err error
	cs.once.Do(func() {
		if cs.conn != nil {
			_ = cs.conn.SetReadDeadline(time.Unix(1, 0))
			err = cs.conn.Close()
		}
	})
	if cs.done != nil {
		<-cs.done
	}
	return err
}

// ControlClient performs the mutually authenticated PSK handshake with ControlServer.
type ControlClient struct {
	psk         []byte
	DialContext func(ctx context.Context, network, addr string) (net.Conn, error)
}

func (c *ControlClient) dialTCP(ctx context.Context, serverAddr string) (net.Conn, error) {
	if c.DialContext != nil {
		return c.DialContext(ctx, "tcp", serverAddr)
	}
	dialer := &net.Dialer{Timeout: controlIOTimeout}
	return dialer.DialContext(ctx, "tcp", serverAddr)
}

// NewControlClient constructs a control client with the shared PSK.
func NewControlClient(psk []byte) (*ControlClient, error) {
	if len(psk) == 0 {
		return nil, fmt.Errorf("%w: empty PSK", ErrControlAuthFailed)
	}
	return &ControlClient{psk: normalizeControlPSK(psk)}, nil
}

// normalizeControlPSK canonicalizes a 64-character ASCII hex PSK into its raw
// 32-byte key so callers passing raw hex bytes (such as oss-relayd's LoadPSK)
// and callers passing hex-decoded 32-byte keys derive identical HMAC/AEAD keys.
func normalizeControlPSK(psk []byte) []byte {
	if len(psk) == 64 {
		if decoded, err := hex.DecodeString(string(psk)); err == nil && len(decoded) == 32 {
			return decoded
		}
	}
	keyCopy := make([]byte, len(psk))
	copy(keyCopy, psk)
	return keyCopy
}

// Announce connects to the Mac relay control server, completes challenge-response
// mutual authentication, announces the decoded Apple media Ports and session token,
// closes the control TCP socket, and returns the relay's accepted session details.
func (c *ControlClient) Announce(ctx context.Context, serverAddr string, req AnnounceRequest) (AnnounceResponse, error) {
	req.KeepAlive = false
	sess, resp, err := c.doAnnounce(ctx, serverAddr, req)
	if sess != nil {
		_ = sess.Close()
	}
	return resp, err
}

// DeviceControl executes an authenticated DeviceControlRequest RPC over the
// existing PSK + ChaCha20-Poly1305 control channel (no extra ports).
func (c *ControlClient) DeviceControl(ctx context.Context, serverAddr string, req DeviceControlRequest) (DeviceControlResponse, error) {
	req.RPC = controlRPCDeviceControl
	if err := ValidateDeviceControlRequest(req); err != nil {
		return DeviceControlResponse{}, err
	}

	conn, err := c.dialTCP(ctx, serverAddr)
	if err != nil {
		return DeviceControlResponse{}, err
	}
	defer conn.Close()

	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	} else {
		_ = conn.SetDeadline(time.Now().Add(controlIOTimeout))
	}

	var ch controlChallenge
	if err := readControlJSON(conn, &ch); err != nil {
		return DeviceControlResponse{}, err
	}
	if ch.Version != controlProtoVersion || len(ch.ServerNonce) != controlNonceSize {
		return DeviceControlResponse{}, ErrControlBadFrame
	}

	clientNonce := make([]byte, controlNonceSize)
	if _, err := io.ReadFull(rand.Reader, clientNonce); err != nil {
		return DeviceControlResponse{}, err
	}

	aead, c2sNonce, s2cNonce, err := deriveControlAEAD(c.psk, ch.ServerNonce, clientNonce)
	if err != nil {
		return DeviceControlResponse{}, err
	}

	plainReq, err := json.Marshal(req)
	if err != nil {
		return DeviceControlResponse{}, err
	}
	ct := aead.Seal(nil, c2sNonce, plainReq, nil)
	mac := computeControlMAC(c.psk, "oss-relay-auth-c2s-v1", ch.ServerNonce, clientNonce, ct)

	if err := writeControlJSON(conn, controlAuthEnvelope{
		ClientNonce: clientNonce,
		Ciphertext:  ct,
		MAC:         mac,
	}); err != nil {
		return DeviceControlResponse{}, err
	}

	var respEnv controlRespEnvelope
	if err := readControlJSON(conn, &respEnv); err != nil {
		return DeviceControlResponse{}, err
	}
	if len(respEnv.MAC) != sha256.Size || len(respEnv.Ciphertext) == 0 {
		return DeviceControlResponse{}, ErrControlBadFrame
	}

	expectedServerMAC := computeControlMAC(c.psk, "oss-relay-auth-s2c-v1", ch.ServerNonce, clientNonce, respEnv.Ciphertext)
	if subtle.ConstantTimeCompare(respEnv.MAC, expectedServerMAC) != 1 {
		return DeviceControlResponse{}, ErrControlAuthFailed
	}

	plainResp, err := aead.Open(nil, s2cNonce, respEnv.Ciphertext, nil)
	if err != nil {
		return DeviceControlResponse{}, ErrControlAuthFailed
	}
	var resp DeviceControlResponse
	if err := json.Unmarshal(plainResp, &resp); err != nil {
		return DeviceControlResponse{}, ErrControlBadFrame
	}
	if !resp.OK {
		if resp.Error != "" {
			return resp, fmt.Errorf("%w: %s", ErrControlRejected, resp.Error)
		}
		return resp, ErrControlRejected
	}
	return resp, nil
}

// OpenSession performs the same mutually authenticated Announce handshake as Announce,
// but keeps the TCP control connection open so closing the returned *ControlSession
// (or unexpected disconnect) immediately tears down the server-side relay bindings.
func (c *ControlClient) OpenSession(ctx context.Context, serverAddr string, req AnnounceRequest) (*ControlSession, AnnounceResponse, error) {
	req.KeepAlive = true
	return c.doAnnounce(ctx, serverAddr, req)
}

func (c *ControlClient) doAnnounce(ctx context.Context, serverAddr string, req AnnounceRequest) (*ControlSession, AnnounceResponse, error) {
	if err := req.Ports.Validate(); err != nil {
		return nil, AnnounceResponse{}, err
	}
	if req.SessionToken == "" || req.SessionID == 0 {
		return nil, AnnounceResponse{}, ErrControlInvalidSession
	}
	conn, err := c.dialTCP(ctx, serverAddr)
	if err != nil {
		return nil, AnnounceResponse{}, err
	}
	keepOpen := false
	defer func() {
		if !keepOpen {
			_ = conn.Close()
		}
	}()

	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	} else {
		_ = conn.SetDeadline(time.Now().Add(controlIOTimeout))
	}

	var ch controlChallenge
	if err := readControlJSON(conn, &ch); err != nil {
		return nil, AnnounceResponse{}, err
	}
	if ch.Version != controlProtoVersion || len(ch.ServerNonce) != controlNonceSize {
		return nil, AnnounceResponse{}, ErrControlBadFrame
	}

	clientNonce := make([]byte, controlNonceSize)
	if _, err := io.ReadFull(rand.Reader, clientNonce); err != nil {
		return nil, AnnounceResponse{}, err
	}

	aead, c2sNonce, s2cNonce, err := deriveControlAEAD(c.psk, ch.ServerNonce, clientNonce)
	if err != nil {
		return nil, AnnounceResponse{}, err
	}

	plainReq, err := json.Marshal(req)
	if err != nil {
		return nil, AnnounceResponse{}, err
	}
	ct := aead.Seal(nil, c2sNonce, plainReq, nil)
	mac := computeControlMAC(c.psk, "oss-relay-auth-c2s-v1", ch.ServerNonce, clientNonce, ct)

	if err := writeControlJSON(conn, controlAuthEnvelope{
		ClientNonce: clientNonce,
		Ciphertext:  ct,
		MAC:         mac,
	}); err != nil {
		return nil, AnnounceResponse{}, err
	}

	var respEnv controlRespEnvelope
	if err := readControlJSON(conn, &respEnv); err != nil {
		return nil, AnnounceResponse{}, err
	}
	if len(respEnv.MAC) != sha256.Size || len(respEnv.Ciphertext) == 0 {
		return nil, AnnounceResponse{}, ErrControlBadFrame
	}

	expectedServerMAC := computeControlMAC(c.psk, "oss-relay-auth-s2c-v1", ch.ServerNonce, clientNonce, respEnv.Ciphertext)
	if subtle.ConstantTimeCompare(respEnv.MAC, expectedServerMAC) != 1 {
		return nil, AnnounceResponse{}, ErrControlAuthFailed
	}

	plainResp, err := aead.Open(nil, s2cNonce, respEnv.Ciphertext, nil)
	if err != nil {
		return nil, AnnounceResponse{}, ErrControlAuthFailed
	}
	var resp AnnounceResponse
	if err := json.Unmarshal(plainResp, &resp); err != nil {
		return nil, AnnounceResponse{}, ErrControlBadFrame
	}
	if !resp.Accepted {
		return nil, resp, fmt.Errorf("%w: %s", ErrControlRejected, resp.Reason)
	}
	if req.KeepAlive {
		_ = conn.SetDeadline(time.Time{})
		if tc, ok := conn.(*net.TCPConn); ok {
			_ = tc.SetKeepAlive(true)
			_ = tc.SetKeepAlivePeriod(5 * time.Second)
		}
		keepOpen = true
		return newControlSession(conn), resp, nil
	}
	return nil, resp, nil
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
