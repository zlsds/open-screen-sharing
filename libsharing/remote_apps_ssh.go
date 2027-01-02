package libsharing

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
)

const (
	remoteAppsSSHIdleTTL                 = 60 * time.Second
	remoteAppsSSHMaxPoolEntries          = 8
	remoteAppsSSHIconBatchSize           = 16
	remoteAppsSSHDialTimeout             = 4 * time.Second
	remoteAppsSSHCommandTimeout          = 8 * time.Second
	remoteAppsFocusedInputCommandTimeout = 1200 * time.Millisecond
	remoteAppsSSHMaxOutputBytes          = 4 * 1024 * 1024
	remoteAppsMaxBundleIDLength          = 256
)

const listRemoteAppsJXAScript = `ObjC.import("AppKit");
var ws = $.NSWorkspace.sharedWorkspace;
var apps = ws.runningApplications;
var count = apps.count;
var out = [];
for (var i = 0; i < count; i++) {
  var app = apps.objectAtIndex(i);
  if (app.activationPolicy !== $.NSApplicationActivationPolicyRegular) continue;
  var bid = ObjC.unwrap(app.bundleIdentifier);
  if (!bid) continue;
  var name = ObjC.unwrap(app.localizedName) || bid;
  var url = app.bundleURL;
  var path = url ? (ObjC.unwrap(url.path) || "") : "";
  out.push({bundleID: String(bid), name: String(name), active: Boolean(app.active), bundlePath: String(path)});
}
JSON.stringify(out);`

const fetchRemoteAppIconsJXAScript = `ObjC.import("AppKit");
ObjC.import("Foundation");
var rawData = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
var rawStr = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(rawData, $.NSUTF8StringEncoding)) || "[]";
var reqs = JSON.parse(rawStr);
var ws = $.NSWorkspace.sharedWorkspace;
var emptyDict = $.NSDictionary.dictionary;
var result = {};
var size = 96;
for (var i = 0; i < reqs.length; i++) {
  try {
    var req = reqs[i];
    if (!req || !req.bundleID || !req.bundlePath) continue;
    var icon = ws.iconForFile(String(req.bundlePath));
    if (!icon) continue;
    var rep = $.NSBitmapImageRep.alloc.initWithBitmapDataPlanesPixelsWidePixelsHighBitsPerSampleSamplesPerPixelHasAlphaIsPlanarColorSpaceNameBytesPerRowBitsPerPixel(
      null, size, size, 8, 4, true, false, $.NSCalibratedRGBColorSpace, 0, 0
    );
    if (!rep) continue;
    rep.size = $.NSMakeSize(size, size);
    $.NSGraphicsContext.saveGraphicsState;
    var ctx = $.NSGraphicsContext.graphicsContextWithBitmapImageRep(rep);
    if (!ctx) {
      $.NSGraphicsContext.restoreGraphicsState;
      continue;
    }
    $.NSGraphicsContext.setCurrentContext(ctx);
    ctx.imageInterpolation = $.NSImageInterpolationHigh;
    icon.drawInRectFromRectOperationFraction(
      $.NSMakeRect(0, 0, size, size),
      $.NSZeroRect,
      $.NSCompositingOperationCopy,
      1.0
    );
    $.NSGraphicsContext.restoreGraphicsState;
    var png = rep.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, emptyDict);
    if (png) {
      var b64 = ObjC.unwrap(png.base64EncodedStringWithOptions(0));
      if (b64) result[String(req.bundleID)] = b64;
    }
  } catch (e) {}
}
JSON.stringify(result);`

const queryFocusedInputJXAScript = `ObjC.import("AppKit");
ObjC.import("ApplicationServices");
ObjC.import("Foundation");
var ws = $.NSWorkspace.sharedWorkspace;
var frontApp = ws.frontmostApplication;
var frontmostBundleID = frontApp ? String(ObjC.unwrap(frontApp.bundleIdentifier) || "") : "";
var frontPID = frontApp ? Number(frontApp.processIdentifier) : 0;
var trusted = Boolean($.AXIsProcessTrusted());
var editable = false;
var secure = false;
if (trusted) {
  var readAttr = function(el, attr) {
    var ref = Ref();
    if ($.AXUIElementCopyAttributeValue(el, $(attr), ref) !== 0 || !ref[0]) return null;
    return ref[0];
  };
  var readString = function(el, attr) {
    var raw = readAttr(el, attr);
    if (!raw) return "";
    try {
      var v = ObjC.unwrap(ObjC.castRefToObject(raw));
      return v ? String(v) : "";
    } catch (e) {
      return "";
    }
  };
  var readBool = function(el, attr) {
    var raw = readAttr(el, attr);
    if (!raw) return null;
    try {
      var v = ObjC.unwrap(ObjC.castRefToObject(raw));
      if (v === null || v === undefined) return null;
      if (typeof v === "boolean") return v;
      if (typeof v === "number") return v !== 0;
      if (typeof v === "object" && v.boolValue !== undefined) return Boolean(v.boolValue);
      return Boolean(v);
    } catch (e) {
      return null;
    }
  };
  var isValueSettable = function(el) {
    var ref = Ref();
    try {
      return $.AXUIElementIsAttributeSettable(el, $("AXValue"), ref) === 0 && Boolean(ref[0]);
    } catch (e) {
      return false;
    }
  };
  var textRoles = {AXTextField: 1, AXTextArea: 1, AXComboBox: 1, AXSearchField: 1};
  var terminalRoles = {AXTextArea: 1, AXGroup: 1, AXScrollArea: 1, AXWebArea: 1, AXWindow: 1};
  var terminalBundles = {
    "com.apple.Terminal": 1,
    "com.googlecode.iterm2": 1,
    "dev.warp.Warp-Stable": 1,
    "dev.warp.Warp": 1,
    "com.mitchellh.ghostty": 1,
    "net.kovidgoyal.kitty": 1,
    "com.github.wez.wezterm": 1,
    "io.alacritty": 1,
    "org.alacritty": 1,
    "co.zeit.hyper": 1,
    "com.raphaelamorim.rio": 1,
    "org.tabby": 1
  };
  var nonEditableLeafRoles = {AXButton: 1, AXLink: 1, AXCheckBox: 1, AXRadioButton: 1, AXMenuItem: 1, AXTab: 1};
  try {
    var sysWide = $.AXUIElementCreateSystemWide();
    var el = readAttr(sysWide, "AXFocusedUIElement");
    if (!el && frontPID > 0) {
      var appEl = $.AXUIElementCreateApplication(frontPID);
      if (appEl) el = readAttr(appEl, "AXFocusedUIElement");
    }
    if (el) {
      var role = readString(el, "AXRole");
      var subrole = readString(el, "AXSubrole");
      var enabled = readBool(el, "AXEnabled");
      var settable = isValueSettable(el);
      var axEditable = readBool(el, "AXEditable");
      if (subrole === "AXSecureTextField") {
        secure = true;
        editable = true;
      } else if (enabled !== false) {
        if ((textRoles[role] && (settable || axEditable === true)) || axEditable === true) {
          editable = true;
        } else if (terminalBundles[frontmostBundleID] && terminalRoles[role]) {
          editable = true;
        } else if (!nonEditableLeafRoles[role]) {
          var cur = el;
          for (var depth = 0; depth < 4; depth++) {
            var parent = readAttr(cur, "AXParent");
            if (!parent) break;
            cur = parent;
            var pEnabled = readBool(cur, "AXEnabled");
            if (pEnabled === false) break;
            var pSubrole = readString(cur, "AXSubrole");
            if (pSubrole === "AXSecureTextField") {
              secure = true;
              editable = true;
              break;
            }
            var pRole = readString(cur, "AXRole");
            if (pRole === "AXWindow" || pRole === "AXApplication") break;
            var pEditable = readBool(cur, "AXEditable");
            if (pEditable === true || (textRoles[pRole] && isValueSettable(cur))) {
              editable = true;
              break;
            }
          }
        }
      }
    }
  } catch (e) {}
}
JSON.stringify({trusted: trusted, editable: editable, secure: secure, frontmostBundleID: frontmostBundleID});`

// RemoteAppsSSHResult holds the observed SSH host key fingerprint (SHA256:...)
// and the JSON-encoded array of running macOS GUI applications.
type RemoteAppsSSHResult struct {
	HostKeyFingerprint string
	AppsJSON           string
}

// FocusedInputSSHResult holds the observed SSH host key fingerprint (SHA256:...),
// Accessibility trust status, whether the focused element is editable/secure,
// and the frontmost application's bundle identifier.
type FocusedInputSSHResult struct {
	HostKeyFingerprint string
	Trusted            bool
	Editable           bool
	Secure             bool
	FrontmostBundleID  string
}

type focusedInputJSONPayload struct {
	Trusted           bool   `json:"trusted"`
	Editable          bool   `json:"editable"`
	Secure            bool   `json:"secure"`
	FrontmostBundleID string `json:"frontmostBundleID"`
}

type remoteSSHAppEntry struct {
	BundleID   string `json:"bundleID"`
	Name       string `json:"name"`
	Active     bool   `json:"active"`
	BundlePath string `json:"bundlePath"`
}

type remoteSSHAppIconRequest struct {
	BundleID   string `json:"bundleID"`
	BundlePath string `json:"bundlePath"`
}

type remoteAppsSSHPoolKey struct {
	dialAddr       string
	username       string
	passwordHash   [32]byte
	trustedHostKey string
}

type remoteAppsSSHClient interface {
	Close() error
}

type remoteAppsSSHPoolEntry struct {
	key                remoteAppsSSHPoolKey
	client             *ssh.Client
	closer             remoteAppsSSHClient
	hostKeyFingerprint string
	lastUsed           time.Time
	inUse              int
	evicted            bool
}

type remoteAppsSSHClientPool struct {
	mu      sync.Mutex
	entries map[remoteAppsSSHPoolKey]*remoteAppsSSHPoolEntry
	ttl     time.Duration
	maxSize int
	now     func() time.Time
}

func newRemoteAppsSSHClientPool(ttl time.Duration, maxSize int, now func() time.Time) *remoteAppsSSHClientPool {
	if ttl <= 0 {
		ttl = remoteAppsSSHIdleTTL
	}
	if maxSize <= 0 {
		maxSize = remoteAppsSSHMaxPoolEntries
	}
	if now == nil {
		now = time.Now
	}
	return &remoteAppsSSHClientPool{
		entries: make(map[remoteAppsSSHPoolKey]*remoteAppsSSHPoolEntry),
		ttl:     ttl,
		maxSize: maxSize,
		now:     now,
	}
}

var defaultRemoteAppsSSHPool = newRemoteAppsSSHClientPool(remoteAppsSSHIdleTTL, remoteAppsSSHMaxPoolEntries, time.Now)

func (p *remoteAppsSSHClientPool) acquireExisting(dialAddr, username string, passwordHash [32]byte, trustedHostKey string) *remoteAppsSSHPoolEntry {
	now := p.now()
	var toClose []remoteAppsSSHClient

	p.mu.Lock()
	toClose = append(toClose, p.collectExpiredLocked(now)...)

	var matched *remoteAppsSSHPoolEntry
	trusted := strings.TrimSpace(trustedHostKey)
	if trusted != "" {
		key := remoteAppsSSHPoolKey{
			dialAddr:       dialAddr,
			username:       username,
			passwordHash:   passwordHash,
			trustedHostKey: trusted,
		}
		if entry, ok := p.entries[key]; ok {
			matched = entry
		}
	} else {
		// TOFU lookup: reuse any active connection matching the same endpoint & credentials.
		for _, entry := range p.entries {
			if entry.key.dialAddr == dialAddr &&
				entry.key.username == username &&
				entry.key.passwordHash == passwordHash {
				if matched == nil || entry.lastUsed.After(matched.lastUsed) {
					matched = entry
				}
			}
		}
	}
	if matched != nil {
		matched.inUse++
		matched.lastUsed = now
	}
	p.mu.Unlock()

	closeSSHClients(toClose)
	return matched
}

func (p *remoteAppsSSHClientPool) putAndAcquire(dialAddr, username string, passwordHash [32]byte, observedHostKey string, client *ssh.Client, closer remoteAppsSSHClient) *remoteAppsSSHPoolEntry {
	now := p.now()
	if closer == nil && client != nil {
		closer = client
	}
	key := remoteAppsSSHPoolKey{
		dialAddr:       dialAddr,
		username:       username,
		passwordHash:   passwordHash,
		trustedHostKey: strings.TrimSpace(observedHostKey),
	}
	entry := &remoteAppsSSHPoolEntry{
		key:                key,
		client:             client,
		closer:             closer,
		hostKeyFingerprint: strings.TrimSpace(observedHostKey),
		lastUsed:           now,
		inUse:              1,
	}

	var toClose []remoteAppsSSHClient
	p.mu.Lock()
	toClose = append(toClose, p.collectExpiredLocked(now)...)
	if prev, ok := p.entries[key]; ok {
		prev.evicted = true
		delete(p.entries, key)
		if prev.inUse == 0 && prev.closer != nil {
			toClose = append(toClose, prev.closer)
		}
	}
	p.entries[key] = entry
	for len(p.entries) > p.maxSize {
		var oldestKey remoteAppsSSHPoolKey
		var oldest *remoteAppsSSHPoolEntry
		for k, candidate := range p.entries {
			if candidate == entry || candidate.inUse > 0 {
				continue
			}
			if oldest == nil || candidate.lastUsed.Before(oldest.lastUsed) {
				oldest = candidate
				oldestKey = k
			}
		}
		if oldest == nil {
			break
		}
		oldest.evicted = true
		delete(p.entries, oldestKey)
		if oldest.closer != nil {
			toClose = append(toClose, oldest.closer)
		}
	}
	p.mu.Unlock()

	closeSSHClients(toClose)
	return entry
}

func (p *remoteAppsSSHClientPool) release(entry *remoteAppsSSHPoolEntry, broken bool) {
	if entry == nil {
		return
	}
	now := p.now()
	var toClose []remoteAppsSSHClient

	p.mu.Lock()
	if entry.inUse > 0 {
		entry.inUse--
	}
	if broken {
		entry.evicted = true
		if current, ok := p.entries[entry.key]; ok && current == entry {
			delete(p.entries, entry.key)
		}
		if entry.inUse == 0 && entry.closer != nil {
			toClose = append(toClose, entry.closer)
		}
	} else if entry.evicted {
		if entry.inUse == 0 && entry.closer != nil {
			toClose = append(toClose, entry.closer)
		}
	} else {
		entry.lastUsed = now
	}
	p.mu.Unlock()

	closeSSHClients(toClose)
}

func (p *remoteAppsSSHClientPool) evictExpired() int {
	now := p.now()
	p.mu.Lock()
	toClose := p.collectExpiredLocked(now)
	p.mu.Unlock()
	closeSSHClients(toClose)
	return len(toClose)
}

func (p *remoteAppsSSHClientPool) collectExpiredLocked(now time.Time) []remoteAppsSSHClient {
	var toClose []remoteAppsSSHClient
	for key, entry := range p.entries {
		if entry.inUse == 0 && now.Sub(entry.lastUsed) >= p.ttl {
			entry.evicted = true
			delete(p.entries, key)
			if entry.closer != nil {
				toClose = append(toClose, entry.closer)
			}
		}
	}
	return toClose
}

func (p *remoteAppsSSHClientPool) closeAll() {
	var toClose []remoteAppsSSHClient
	p.mu.Lock()
	for key, entry := range p.entries {
		entry.evicted = true
		delete(p.entries, key)
		if entry.closer != nil {
			toClose = append(toClose, entry.closer)
		}
	}
	p.mu.Unlock()
	closeSSHClients(toClose)
}

func (p *remoteAppsSSHClientPool) size() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.entries)
}

func closeSSHClients(clients []remoteAppsSSHClient) {
	for _, c := range clients {
		if c != nil {
			_ = c.Close()
		}
	}
}

func verifySSHHostKey(observedFingerprint, trustedHostKey string) error {
	trusted := strings.TrimSpace(trustedHostKey)
	if trusted == "" {
		return nil
	}
	if observedFingerprint != trusted {
		return fmt.Errorf("SSH host key mismatch: expected %s, got %s", trusted, observedFingerprint)
	}
	return nil
}

func validateRemoteAppBundleID(bundleID string) error {
	if bundleID == "" {
		return errors.New("bundle ID is required")
	}
	if len(bundleID) > remoteAppsMaxBundleIDLength {
		return errors.New("bundle ID exceeds maximum length")
	}
	if bundleID[0] == '-' {
		return errors.New("bundle ID must not start with '-'")
	}
	for i := 0; i < len(bundleID); i++ {
		c := bundleID[i]
		isAlpha := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
		isDigit := c >= '0' && c <= '9'
		isAllowedPunct := c == '.' || c == '_' || c == '-' || c == '+'
		if !isAlpha && !isDigit && !isAllowedPunct {
			return fmt.Errorf("bundle ID contains unsupported character %q", c)
		}
	}
	return nil
}

func parseRemoteAppsJSON(raw []byte) ([]remoteSSHAppEntry, error) {
	trimmed := bytes.TrimSpace(raw)
	start := bytes.IndexByte(trimmed, '[')
	end := bytes.LastIndexByte(trimmed, ']')
	if start < 0 || end < start {
		return nil, errors.New("invalid remote apps JSON output")
	}
	var parsed []remoteSSHAppEntry
	if err := json.Unmarshal(trimmed[start:end+1], &parsed); err != nil {
		return nil, fmt.Errorf("decode remote apps JSON: %w", err)
	}
	seen := make(map[string]int, len(parsed))
	result := make([]remoteSSHAppEntry, 0, len(parsed))
	for _, item := range parsed {
		bid := strings.TrimSpace(item.BundleID)
		if bid == "" {
			continue
		}
		name := strings.TrimSpace(item.Name)
		if name == "" {
			name = bid
		}
		entry := remoteSSHAppEntry{
			BundleID:   bid,
			Name:       name,
			Active:     item.Active,
			BundlePath: strings.TrimSpace(item.BundlePath),
		}
		if idx, exists := seen[bid]; exists {
			if entry.Active {
				result[idx].Active = true
			}
			if result[idx].BundlePath == "" && entry.BundlePath != "" {
				result[idx].BundlePath = entry.BundlePath
			}
			continue
		}
		seen[bid] = len(result)
		result = append(result, entry)
	}
	return result, nil
}

func parseRemoteAppIconRequests(requestsJSON string) ([]remoteSSHAppIconRequest, error) {
	trimmed := strings.TrimSpace(requestsJSON)
	if trimmed == "" {
		return nil, nil
	}
	var raw []remoteSSHAppIconRequest
	if err := json.Unmarshal([]byte(trimmed), &raw); err != nil {
		return nil, fmt.Errorf("decode icon requests JSON: %w", err)
	}
	seen := make(map[string]bool, len(raw))
	out := make([]remoteSSHAppIconRequest, 0, len(raw))
	for _, req := range raw {
		bid := strings.TrimSpace(req.BundleID)
		path := strings.TrimSpace(req.BundlePath)
		if bid == "" || path == "" || strings.ContainsRune(path, 0) {
			continue
		}
		if err := validateRemoteAppBundleID(bid); err != nil {
			continue
		}
		if seen[bid] {
			continue
		}
		seen[bid] = true
		out = append(out, remoteSSHAppIconRequest{
			BundleID:   bid,
			BundlePath: path,
		})
	}
	return out, nil
}

func chunkRemoteAppIconRequests(requests []remoteSSHAppIconRequest, maxBatch int) [][]remoteSSHAppIconRequest {
	if len(requests) == 0 {
		return nil
	}
	if maxBatch <= 0 {
		maxBatch = remoteAppsSSHIconBatchSize
	}
	chunks := make([][]remoteSSHAppIconRequest, 0, (len(requests)+maxBatch-1)/maxBatch)
	for start := 0; start < len(requests); start += maxBatch {
		end := start + maxBatch
		if end > len(requests) {
			end = len(requests)
		}
		chunks = append(chunks, requests[start:end])
	}
	return chunks
}

func parseRemoteAppIconsJSON(raw []byte) (map[string]string, error) {
	trimmed := bytes.TrimSpace(raw)
	start := bytes.IndexByte(trimmed, '{')
	end := bytes.LastIndexByte(trimmed, '}')
	if start < 0 || end < start {
		return nil, errors.New("invalid remote app icons JSON output")
	}
	var parsed map[string]string
	if err := json.Unmarshal(trimmed[start:end+1], &parsed); err != nil {
		return nil, fmt.Errorf("decode remote app icons JSON: %w", err)
	}
	if parsed == nil {
		parsed = make(map[string]string)
	}
	return parsed, nil
}

func parseFocusedInputJSON(raw []byte) (focusedInputJSONPayload, error) {
	trimmed := bytes.TrimSpace(raw)
	start := bytes.IndexByte(trimmed, '{')
	end := bytes.LastIndexByte(trimmed, '}')
	if start < 0 || end < start {
		return focusedInputJSONPayload{}, errors.New("invalid focused input JSON output")
	}
	var parsed focusedInputJSONPayload
	if err := json.Unmarshal(trimmed[start:end+1], &parsed); err != nil {
		return focusedInputJSONPayload{}, fmt.Errorf("decode focused input JSON: %w", err)
	}
	parsed.FrontmostBundleID = strings.TrimSpace(parsed.FrontmostBundleID)
	if !parsed.Trusted {
		parsed.Editable = false
		parsed.Secure = false
	} else if parsed.Secure {
		parsed.Editable = true
	}
	return parsed, nil
}

func effectiveSSHPort(port int32) int {
	if port <= 0 || port > 65535 {
		return sshDefaultPort
	}
	return int(port)
}

func dialRemoteAppsSSH(
	ctx context.Context,
	dialAddr string,
	username string,
	password string,
	trustedHostKey string,
) (*ssh.Client, string, error) {
	dialCtx, dialCancel := context.WithTimeout(ctx, remoteAppsSSHDialTimeout)
	defer dialCancel()

	conn, err := new(net.Dialer).DialContext(dialCtx, "tcp", dialAddr)
	if err != nil {
		return nil, "", fmt.Errorf("SSH dial %s: %w", dialAddr, err)
	}

	handshakeCtx, handshakeCancel := context.WithTimeout(ctx, remoteAppsSSHDialTimeout)
	stop := context.AfterFunc(handshakeCtx, func() { _ = conn.Close() })

	var observedFingerprint string
	config := &ssh.ClientConfig{
		User: username,
		Auth: []ssh.AuthMethod{
			ssh.Password(password),
			ssh.KeyboardInteractive(func(_, _ string, questions []string, _ []bool) ([]string, error) {
				answers := make([]string, len(questions))
				for i := range answers {
					answers[i] = password
				}
				return answers, nil
			}),
		},
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			fp := ssh.FingerprintSHA256(key)
			if err := verifySSHHostKey(fp, trustedHostKey); err != nil {
				return err
			}
			observedFingerprint = fp
			return nil
		},
		Timeout: remoteAppsSSHDialTimeout,
	}

	sshConn, channels, requests, err := ssh.NewClientConn(conn, dialAddr, config)
	stopped := stop()
	handshakeCancel()
	if err != nil {
		_ = conn.Close()
		if !stopped && ctx.Err() != nil {
			return nil, "", ctx.Err()
		}
		return nil, "", err
	}
	client := ssh.NewClient(sshConn, channels, requests)
	return client, observedFingerprint, nil
}

func runRemoteAppsSSHCommand(
	ctx context.Context,
	pool *remoteAppsSSHClientPool,
	host string,
	port int32,
	username string,
	password string,
	trustedHostKey string,
	command string,
	stdin []byte,
) ([]byte, string, error) {
	return runRemoteAppsSSHCommandWithTimeout(
		ctx,
		pool,
		host,
		port,
		username,
		password,
		trustedHostKey,
		command,
		stdin,
		remoteAppsSSHCommandTimeout,
	)
}

func runRemoteAppsSSHCommandWithTimeout(
	ctx context.Context,
	pool *remoteAppsSSHClientPool,
	host string,
	port int32,
	username string,
	password string,
	trustedHostKey string,
	command string,
	stdin []byte,
	commandTimeout time.Duration,
) ([]byte, string, error) {
	trimmedHost := strings.TrimSpace(host)
	trimmedUser := strings.TrimSpace(username)
	if trimmedHost == "" {
		return nil, "", errors.New("SSH host is required")
	}
	if trimmedUser == "" {
		return nil, "", errors.New("SSH username is required")
	}
	if password == "" {
		return nil, "", errors.New("SSH password is required")
	}

	dialHost := resolveDialHost(ctx, trimmedHost)
	dialAddr := net.JoinHostPort(dialHost, strconv.Itoa(effectiveSSHPort(port)))
	passwordHash := sha256.Sum256([]byte(password))

	for attempt := range 2 {
		reused := false
		entry := pool.acquireExisting(dialAddr, trimmedUser, passwordHash, trustedHostKey)
		if entry != nil {
			reused = true
		} else {
			client, observedFP, err := dialRemoteAppsSSH(ctx, dialAddr, trimmedUser, password, trustedHostKey)
			if err != nil {
				return nil, "", err
			}
			entry = pool.putAndAcquire(dialAddr, trimmedUser, passwordHash, observedFP, client, client)
		}

		stdout, stderr, transportErr, cmdErr, clientClosed := execSSHCommandWithClientState(ctx, entry.client, command, stdin, commandTimeout)
		if transportErr != nil {
			if errors.Is(ctx.Err(), context.Canceled) && !clientClosed {
				pool.release(entry, false)
				return nil, "", transportErr
			}
			pool.release(entry, true)
			if reused && attempt == 0 && ctx.Err() == nil {
				continue
			}
			return nil, "", transportErr
		}
		pool.release(entry, false)
		if cmdErr != nil {
			errMsg := strings.TrimSpace(string(stderr))
			if errMsg != "" {
				return nil, entry.hostKeyFingerprint, fmt.Errorf("SSH command failed: %s: %w", errMsg, cmdErr)
			}
			return nil, entry.hostKeyFingerprint, fmt.Errorf("SSH command failed: %w", cmdErr)
		}
		return stdout, entry.hostKeyFingerprint, nil
	}
	return nil, "", errors.New("SSH command failed after reconnect")
}

type limitedBuffer struct {
	buf bytes.Buffer
	max int
}

func (l *limitedBuffer) Write(p []byte) (int, error) {
	if l.buf.Len() < l.max {
		remaining := l.max - l.buf.Len()
		if len(p) > remaining {
			_, _ = l.buf.Write(p[:remaining])
		} else {
			_, _ = l.buf.Write(p)
		}
	}
	return len(p), nil
}

var remoteAppsSSHClientAbortGrace = 200 * time.Millisecond

func execSSHCommand(
	ctx context.Context,
	client *ssh.Client,
	command string,
	stdin []byte,
	timeout time.Duration,
) (stdout []byte, stderr []byte, transportErr error, cmdErr error) {
	stdout, stderr, transportErr, cmdErr, _ = execSSHCommandWithClientState(ctx, client, command, stdin, timeout)
	return stdout, stderr, transportErr, cmdErr
}

func execSSHCommandWithClientState(
	ctx context.Context,
	client *ssh.Client,
	command string,
	stdin []byte,
	timeout time.Duration,
) (stdout []byte, stderr []byte, transportErr error, cmdErr error, clientClosed bool) {
	if err := ctx.Err(); err != nil {
		return nil, nil, err, nil, false
	}
	if timeout <= 0 {
		timeout = remoteAppsSSHCommandTimeout
	}
	cmdCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	var (
		sessionMu     sync.Mutex
		session       *ssh.Session
		exited        bool
		graceTimer    *time.Timer
		destroyedConn atomic.Bool
	)
	abortGrace := remoteAppsSSHClientAbortGrace
	stop := context.AfterFunc(cmdCtx, func() {
		sessionMu.Lock()
		if exited {
			sessionMu.Unlock()
			return
		}
		sess := session
		if sess == nil {
			// Stuck in client.NewSession() on a half-open connection: tear down the
			// underlying client immediately so NewSession() unblocks.
			destroyedConn.Store(true)
			sessionMu.Unlock()
			_ = client.Close()
			return
		}
		// Close only this session channel first so sibling concurrent requests
		// sharing *ssh.Client are not disrupted. Escalate to client.Close() after
		// a short grace window if the TCP link is truly half-open and hung.
		graceTimer = time.AfterFunc(abortGrace, func() {
			sessionMu.Lock()
			if exited {
				sessionMu.Unlock()
				return
			}
			destroyedConn.Store(true)
			sessionMu.Unlock()
			_ = client.Close()
		})
		sessionMu.Unlock()
		_ = sess.Close()
	})
	finishGuard := func() bool {
		stopped := stop()
		sessionMu.Lock()
		exited = true
		t := graceTimer
		graceTimer = nil
		sessionMu.Unlock()
		if t != nil {
			t.Stop()
		}
		return stopped
	}
	defer func() {
		finishGuard()
	}()

	newSession, err := client.NewSession()
	if err != nil {
		finishGuard()
		if ctx.Err() != nil {
			return nil, nil, ctx.Err(), nil, destroyedConn.Load()
		}
		if cmdCtx.Err() != nil {
			return nil, nil, cmdCtx.Err(), nil, destroyedConn.Load()
		}
		return nil, nil, err, nil, destroyedConn.Load()
	}
	defer newSession.Close()

	sessionMu.Lock()
	if cmdCtx.Err() != nil {
		exited = true
		t := graceTimer
		graceTimer = nil
		sessionMu.Unlock()
		if t != nil {
			t.Stop()
		}
		if ctx.Err() != nil {
			return nil, nil, ctx.Err(), nil, destroyedConn.Load()
		}
		return nil, nil, cmdCtx.Err(), nil, destroyedConn.Load()
	}
	session = newSession
	sessionMu.Unlock()

	outBuf := &limitedBuffer{max: remoteAppsSSHMaxOutputBytes}
	errBuf := &limitedBuffer{max: 16 * 1024}
	newSession.Stdout = outBuf
	newSession.Stderr = errBuf
	if len(stdin) > 0 {
		newSession.Stdin = bytes.NewReader(stdin)
	}

	err = newSession.Run(command)
	stopped := finishGuard()
	if !stopped {
		if ctx.Err() != nil {
			return nil, nil, ctx.Err(), nil, destroyedConn.Load()
		}
		return nil, nil, cmdCtx.Err(), nil, destroyedConn.Load()
	}
	if err != nil {
		var exitErr *ssh.ExitError
		if errors.As(err, &exitErr) {
			return outBuf.buf.Bytes(), errBuf.buf.Bytes(), nil, err, false
		}
		if errors.Is(err, io.EOF) || errors.Is(err, net.ErrClosed) {
			return nil, nil, err, nil, destroyedConn.Load()
		}
		var exitMissing *ssh.ExitMissingError
		if errors.As(err, &exitMissing) {
			return nil, nil, err, nil, destroyedConn.Load()
		}
		return nil, nil, err, nil, destroyedConn.Load()
	}
	return outBuf.buf.Bytes(), errBuf.buf.Bytes(), nil, nil, false
}

//ffi:async
func ListRemoteAppsSSH(
	ctx context.Context,
	host string,
	port int32,
	username string,
	password string,
	trustedHostKey string,
) (RemoteAppsSSHResult, error) {
	cmd := "/usr/bin/osascript -l JavaScript -e '" + listRemoteAppsJXAScript + "'"
	stdout, fingerprint, err := runRemoteAppsSSHCommand(
		ctx,
		defaultRemoteAppsSSHPool,
		host,
		port,
		username,
		password,
		trustedHostKey,
		cmd,
		nil,
	)
	if err != nil {
		return RemoteAppsSSHResult{}, err
	}
	apps, err := parseRemoteAppsJSON(stdout)
	if err != nil {
		return RemoteAppsSSHResult{}, err
	}
	encoded, err := json.Marshal(apps)
	if err != nil {
		return RemoteAppsSSHResult{}, err
	}
	return RemoteAppsSSHResult{
		HostKeyFingerprint: fingerprint,
		AppsJSON:           string(encoded),
	}, nil
}

//ffi:async
func FetchRemoteAppIconsSSH(
	ctx context.Context,
	host string,
	port int32,
	username string,
	password string,
	trustedHostKey string,
	requestsJSON string,
) (string, error) {
	requests, err := parseRemoteAppIconRequests(requestsJSON)
	if err != nil {
		return "", err
	}
	if len(requests) == 0 {
		return "{}", nil
	}
	chunks := chunkRemoteAppIconRequests(requests, remoteAppsSSHIconBatchSize)
	merged := make(map[string]string, len(requests))
	cmd := "/usr/bin/osascript -l JavaScript -e '" + fetchRemoteAppIconsJXAScript + "'"
	effectiveTrusted := strings.TrimSpace(trustedHostKey)

	for _, chunk := range chunks {
		payload, err := json.Marshal(chunk)
		if err != nil {
			return "", err
		}
		stdout, observedFP, err := runRemoteAppsSSHCommand(
			ctx,
			defaultRemoteAppsSSHPool,
			host,
			port,
			username,
			password,
			effectiveTrusted,
			cmd,
			payload,
		)
		if err != nil {
			return "", err
		}
		if effectiveTrusted == "" && observedFP != "" {
			effectiveTrusted = observedFP
		}
		batchIcons, err := parseRemoteAppIconsJSON(stdout)
		if err != nil {
			return "", err
		}
		for bid, b64 := range batchIcons {
			if b64 != "" {
				merged[bid] = b64
			}
		}
	}

	encoded, err := json.Marshal(merged)
	if err != nil {
		return "", err
	}
	return string(encoded), nil
}

//ffi:async
func ActivateRemoteAppSSH(
	ctx context.Context,
	host string,
	port int32,
	username string,
	password string,
	trustedHostKey string,
	bundleID string,
) error {
	if err := validateRemoteAppBundleID(bundleID); err != nil {
		return err
	}
	cmd := "/usr/bin/open -b '" + bundleID + "'"
	_, _, err := runRemoteAppsSSHCommand(
		ctx,
		defaultRemoteAppsSSHPool,
		host,
		port,
		username,
		password,
		trustedHostKey,
		cmd,
		nil,
	)
	return err
}

//ffi:async
func QueryFocusedInputSSH(
	ctx context.Context,
	host string,
	port int32,
	username string,
	password string,
	trustedHostKey string,
) (FocusedInputSSHResult, error) {
	cmd := "/usr/bin/osascript -l JavaScript -e '" + queryFocusedInputJXAScript + "'"
	stdout, fingerprint, err := runRemoteAppsSSHCommandWithTimeout(
		ctx,
		defaultRemoteAppsSSHPool,
		host,
		port,
		username,
		password,
		trustedHostKey,
		cmd,
		nil,
		remoteAppsFocusedInputCommandTimeout,
	)
	if err != nil {
		return FocusedInputSSHResult{}, err
	}
	parsed, err := parseFocusedInputJSON(stdout)
	if err != nil {
		return FocusedInputSSHResult{}, err
	}
	return FocusedInputSSHResult{
		HostKeyFingerprint: fingerprint,
		Trusted:            parsed.Trusted,
		Editable:           parsed.Editable,
		Secure:             parsed.Secure,
		FrontmostBundleID:  parsed.FrontmostBundleID,
	}, nil
}
