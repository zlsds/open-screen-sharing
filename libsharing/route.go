package libsharing

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf16"

	"github.com/sagernet/sing/common"
	"golang.org/x/crypto/ssh"
	"golang.org/x/net/dns/dnsmessage"
)

const (
	sshDefaultPort     = 22
	sshDialTimeout     = 3 * time.Second
	sshCommandTimeout  = 6 * time.Second
	suggestTimeout     = 8 * time.Second
	quad100Address        = "100.100.100.100"
	quad100HTTPTimeout    = 1500 * time.Millisecond
	magicDNSSuffixMax     = 16
	magicDNSBareSuffixMax = 4
	tailnetHintPrefix     = "_tailnet-hint."
)

var (
	quad100DNSTimeout   = 1500 * time.Millisecond
	tailscaleIPv4Prefix = netip.MustParsePrefix("100.64.0.0/10")
	tailscaleIPv6Prefix = netip.MustParsePrefix("fd7a:115c:a1e0::/48")
	quad100Addr         = netip.MustParseAddr(quad100Address)
	resolvConfReader    = func() ([]byte, error) { return os.ReadFile("/etc/resolv.conf") }
	magicDNSProbeTarget = probeTarget
)

const unixTailscaleProbeScript = `
if [ -L /Library/Tailscale/ipnport ]; then
	port=$(readlink /Library/Tailscale/ipnport 2>/dev/null)
	token=$(cat "/Library/Tailscale/sameuserproof-$port" 2>/dev/null)
	if [ -n "$port" ] && [ -n "$token" ]; then
		out=$(curl -fsS -m 2 -u ":$token" "http://127.0.0.1:$port/localapi/v0/status?peers=false" 2>/dev/null)
		if [ -n "$out" ]; then
			printf '%s\n' "$out"
			exit 0
		fi
	fi
fi
for bin in \
	/Applications/Tailscale.app/Contents/MacOS/Tailscale \
	/opt/homebrew/bin/tailscale \
	/usr/local/bin/tailscale \
	/usr/bin/tailscale \
	/snap/bin/tailscale \
	/run/current-system/sw/bin/tailscale \
	tailscale
do
	if command -v "$bin" >/dev/null 2>&1 || [ -x "$bin" ]; then
		out=$(TAILSCALE_BE_CLI=true TERM=dumb "$bin" status --json --peers=false 2>/dev/null)
		if [ -n "$out" ]; then
			printf '%s\n' "$out"
			exit 0
		fi
	fi
done
`

const windowsTailscaleProbeScript = `
$bin = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
if (Test-Path $bin) {
	& $bin status --json --peers=false 2>$null
}
`

type RouteProbe struct {
	Index int32
	Probe ServerProbe
}

//ffi:async
func ResolveRoute(ctx context.Context, remoteProtocol int32, targets []string, trustedFingerprint string, checksOwnScreen bool) (RouteProbe, error) {
	return resolveRouteWithPriority(ctx, remoteProtocol, targets, trustedFingerprint, checksOwnScreen)
}

func probeTarget(ctx context.Context, protocol int32, host string, port int32, checksOwnScreen bool) ServerProbe {
	if protocol == ProtocolRDP {
		return probeRDP(ctx, host, port, checksOwnScreen, false)
	}
	return probeServer(ctx, host, port, checksOwnScreen)
}

//ffi:async
func SuggestTailscaleAddresses(
	parent context.Context,
	remoteProtocol int32,
	defaultPort int32,
	name string,
	existingHosts []string,
	trustedFingerprint string,
	sshHost string,
	username string,
	password string,
) ([]string, error) {
	ctx, cancel := context.WithTimeout(parent, suggestTimeout)
	defer cancel()

	var existing []string
	var suffixHints []string
	for _, raw := range common.FilterNotDefault(existingHosts) {
		if isTailnetHintHost(raw) {
			suffixHints = append(suffixHints, raw)
		} else {
			existing = append(existing, raw)
		}
	}
	existingNormalized := common.Map(existing, normalizeHost)
	existingIPs := make(map[netip.Addr]bool)
	var existingTSHosts []string
	for _, host := range existing {
		if addr, err := netip.ParseAddr(strings.Trim(host, "[]")); err == nil {
			existingIPs[addr.Unmap()] = true
		} else if isTailscaleDomain(host) {
			existingTSHosts = append(existingTSHosts, normalizeHost(host))
		}
	}
	if len(existingTSHosts) > 0 {
		preCtx, preCancel := context.WithTimeout(ctx, quad100DNSTimeout)
		var preMu sync.Mutex
		var preGroup sync.WaitGroup
		sem := make(chan struct{}, magicDNSMaxConcurrency)
		useQuad100 := hasLocalTailscaleInterface()
		for _, host := range existingTSHosts {
			preGroup.Add(1)
			go func(host string) {
				defer preGroup.Done()
				select {
				case sem <- struct{}{}:
					defer func() { <-sem }()
				case <-preCtx.Done():
					return
				}
				if useQuad100 {
					if addr, ok := lookupQuad100A(preCtx, host); ok {
						preMu.Lock()
						existingIPs[addr.Unmap()] = true
						preMu.Unlock()
						return
					}
				}
				if addrs, err := lookupHost(preCtx, host); err == nil {
					var tsAddrs []netip.Addr
					for _, raw := range addrs {
						if addr, err := netip.ParseAddr(raw); err == nil && isTailscaleIP(addr) {
							tsAddrs = append(tsAddrs, addr.Unmap())
						}
					}
					if len(tsAddrs) > 0 {
						preMu.Lock()
						for _, addr := range tsAddrs {
							existingIPs[addr] = true
						}
						preMu.Unlock()
					}
				}
			}(host)
		}
		preGroup.Wait()
		preCancel()
	}

	var (
		access            sync.Mutex
		discovered        []string
		discoveredIPIndex = make(map[netip.Addr]int)
		waitGroup         sync.WaitGroup
	)
	record := func(host string, ips []netip.Addr) {
		normalized := normalizeHost(host)
		if normalized == "" || slices.Contains(existingNormalized, normalized) {
			return
		}
		for _, ip := range ips {
			if existingIPs[ip.Unmap()] {
				return
			}
		}
		access.Lock()
		defer access.Unlock()
		if slices.ContainsFunc(discovered, func(saved string) bool { return normalizeHost(saved) == normalized }) {
			return
		}
		for _, ip := range ips {
			if existingIndex, found := discoveredIPIndex[ip.Unmap()]; found {
				if _, err := netip.ParseAddr(strings.Trim(discovered[existingIndex], "[]")); err == nil {
					if _, newErr := netip.ParseAddr(strings.Trim(host, "[]")); newErr != nil {
						discovered[existingIndex] = host
					}
				}
				return
			}
		}
		index := len(discovered)
		discovered = append(discovered, host)
		for _, ip := range ips {
			discoveredIPIndex[ip.Unmap()] = index
		}
	}

	if sshHost != "" && username != "" && password != "" {
		waitGroup.Add(1)
		go func() {
			defer waitGroup.Done()
			host, ips := probeTailscaleOverSSH(ctx, sshHost, username, password)
			if host != "" {
				record(host, ips)
			}
		}()
	}

	magicDNSExisting := existing
	if len(suffixHints) > 0 {
		magicDNSExisting = append(slices.Clone(existing), suffixHints...)
	}
	waitGroup.Add(1)
	go func() {
		defer waitGroup.Done()
		host, ip := probeTailscaleViaMagicDNS(ctx, remoteProtocol, defaultPort, name, magicDNSExisting, trustedFingerprint)
		if host != "" {
			var ips []netip.Addr
			if ip.IsValid() {
				ips = []netip.Addr{ip}
			}
			record(host, ips)
		}
	}()

	waitGroup.Wait()
	return discovered, parent.Err()
}

type tailscaleStatusJSON struct {
	BackendState   string `json:"BackendState"`
	CurrentTailnet *struct {
		MagicDNSEnabled bool `json:"MagicDNSEnabled"`
	} `json:"CurrentTailnet"`
	Self *struct {
		DNSName      string   `json:"DNSName"`
		TailscaleIPs []string `json:"TailscaleIPs"`
	} `json:"Self"`
}

func probeTailscaleOverSSH(ctx context.Context, host, username, password string) (string, []netip.Addr) {
	dialCtx, cancel := context.WithTimeout(ctx, sshDialTimeout)
	defer cancel()
	address := net.JoinHostPort(host, strconv.Itoa(sshDefaultPort))
	conn, err := new(net.Dialer).DialContext(dialCtx, "tcp", address)
	if err != nil {
		return "", nil
	}
	sshCtx, sshCancel := context.WithTimeout(ctx, sshCommandTimeout)
	defer sshCancel()
	stop := context.AfterFunc(sshCtx, func() { _ = conn.Close() })
	defer func() {
		stop()
		_ = conn.Close()
	}()
	config := &ssh.ClientConfig{
		User: username,
		Auth: []ssh.AuthMethod{
			ssh.Password(password),
			ssh.KeyboardInteractive(func(_, _ string, questions []string, _ []bool) ([]string, error) {
				if len(questions) != 1 {
					return nil, nil
				}
				return []string{password}, nil
			}),
		},
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         sshDialTimeout,
	}
	sshConn, channels, requests, err := ssh.NewClientConn(conn, address, config)
	if err != nil {
		return "", nil
	}
	client := ssh.NewClient(sshConn, channels, requests)
	defer client.Close()
	session, err := client.NewSession()
	if err != nil {
		return "", nil
	}
	defer session.Close()

	var stdout bytes.Buffer
	session.Stdout = &stdout
	if strings.Contains(strings.ToLower(string(sshConn.ServerVersion())), "windows") {
		err = session.Run("powershell -NoProfile -NonInteractive -EncodedCommand " + encodePowerShellCommand(windowsTailscaleProbeScript))
	} else {
		session.Stdin = strings.NewReader(unixTailscaleProbeScript)
		err = session.Run("/bin/sh -s")
	}
	if err != nil && stdout.Len() == 0 {
		return "", nil
	}
	return parseTailscaleStatusOutput(stdout.Bytes())
}

func encodePowerShellCommand(script string) string {
	encoded := utf16.Encode([]rune(script))
	raw := make([]byte, len(encoded)*2)
	for index, unit := range encoded {
		binary.LittleEndian.PutUint16(raw[index*2:], unit)
	}
	return base64.StdEncoding.EncodeToString(raw)
}

func parseTailscaleStatusOutput(output []byte) (string, []netip.Addr) {
	start := bytes.IndexByte(output, '{')
	end := bytes.LastIndexByte(output, '}')
	if start < 0 || end <= start {
		return "", nil
	}
	var status tailscaleStatusJSON
	if json.Unmarshal(output[start:end+1], &status) != nil || status.Self == nil {
		return "", nil
	}
	if status.BackendState != "" && status.BackendState != "Running" {
		return "", nil
	}
	var ips []netip.Addr
	var ipv4 string
	for _, raw := range status.Self.TailscaleIPs {
		addr, err := netip.ParseAddr(strings.TrimSpace(raw))
		if err != nil {
			continue
		}
		addr = addr.Unmap()
		if tailscaleIPv4Prefix.Contains(addr) && addr != quad100Addr {
			ips = append(ips, addr)
			if ipv4 == "" {
				ipv4 = addr.String()
			}
		} else if tailscaleIPv6Prefix.Contains(addr) {
			ips = append(ips, addr)
		}
	}
	dnsName := strings.TrimSuffix(strings.TrimSpace(status.Self.DNSName), ".")
	if status.CurrentTailnet != nil && status.CurrentTailnet.MagicDNSEnabled && dnsName != "" {
		return dnsName, ips
	}
	return ipv4, ips
}

func probeTailscaleViaMagicDNS(
	ctx context.Context,
	protocol int32,
	defaultPort int32,
	name string,
	existingHosts []string,
	trustedFingerprint string,
) (string, netip.Addr) {
	var realExisting []string
	for _, host := range existingHosts {
		if !isTailnetHintHost(host) {
			realExisting = append(realExisting, host)
		}
	}
	existingNormalized := common.Map(realExisting, normalizeHost)

	var stems []string
	addStem := func(raw string) {
		stem := sanitizeTailscaleHostname(raw)
		if stem == "" {
			return
		}
		if !slices.Contains(stems, stem) {
			stems = append(stems, stem)
		}
		if dash := strings.LastIndexByte(stem, '-'); dash > 0 {
			if _, err := strconv.Atoi(stem[dash+1:]); err == nil {
				base := stem[:dash]
				if base != "" && !slices.Contains(stems, base) {
					stems = append(stems, base)
				}
			}
		}
	}
	addStem(name)
	for _, host := range realExisting {
		trimmed := strings.TrimSuffix(strings.TrimSuffix(host, "."), "._rfb._tcp.local")
		trimmed = strings.TrimSuffix(trimmed, ".local")
		if dot := strings.IndexByte(trimmed, '.'); dot > 0 && net.ParseIP(trimmed) == nil {
			trimmed = trimmed[:dot]
		}
		if net.ParseIP(strings.Trim(trimmed, "[]")) == nil {
			addStem(trimmed)
		}
	}
	if len(stems) == 0 {
		return "", netip.Addr{}
	}

	fingerprint := trustedFingerprint
	if fingerprint == "" && len(realExisting) > 0 {
		probe := magicDNSProbeTarget(ctx, protocol, realExisting[0], defaultPort, false)
		fingerprint = probe.Fingerprint
	}
	if fingerprint == "" {
		return "", netip.Addr{}
	}

	suffix := discoverTailnetSuffix(ctx, existingHosts)
	isBareMode := suffix == ""

	var fqdns []string
	addCandidate := func(host string) {
		norm := normalizeHost(host)
		if norm == "" || slices.Contains(existingNormalized, norm) || slices.Contains(fqdns, host) {
			return
		}
		fqdns = append(fqdns, host)
	}
	if !isBareMode {
		for _, stem := range stems {
			addCandidate(stem + "." + suffix)
			for index := 1; index <= magicDNSSuffixMax; index++ {
				addCandidate(stem + "-" + strconv.Itoa(index) + "." + suffix)
			}
		}
	} else {
		for _, stem := range stems {
			addCandidate(stem)
			for index := 1; index <= magicDNSBareSuffixMax; index++ {
				addCandidate(stem + "-" + strconv.Itoa(index))
			}
		}
	}
	if len(fqdns) == 0 {
		return "", netip.Addr{}
	}

	type resolvedCandidate struct {
		fqdn      string
		addr      netip.Addr
		probeHost string
	}
	useQuad100 := hasLocalTailscaleInterface()
	resolvedChannel := make(chan resolvedCandidate, len(fqdns))
	var dnsGroup sync.WaitGroup
	dnsSem := make(chan struct{}, magicDNSMaxConcurrency)
	for _, fqdn := range fqdns {
		dnsGroup.Add(1)
		go func(fqdn string) {
			defer dnsGroup.Done()
			select {
			case dnsSem <- struct{}{}:
				defer func() { <-dnsSem }()
			case <-ctx.Done():
				return
			}
			if !isBareMode && useQuad100 {
				if addr, ok := lookupQuad100A(ctx, fqdn); ok {
					resolvedChannel <- resolvedCandidate{fqdn: fqdn, addr: addr, probeHost: addr.String()}
					return
				}
			}
			lookupCtx, lookupCancel := context.WithTimeout(ctx, quad100DNSTimeout)
			addrs, err := lookupHost(lookupCtx, fqdn)
			lookupCancel()
			if err != nil || len(addrs) == 0 {
				return
			}
			var tsAddr netip.Addr
			hasFakeIP := false
			hasDisallowedIP := false
			for _, raw := range addrs {
				addr, err := netip.ParseAddr(raw)
				if err != nil {
					continue
				}
				addr = addr.Unmap()
				if isTailscaleIP(addr) {
					if !tsAddr.IsValid() || (!tsAddr.Is4() && addr.Is4()) {
						tsAddr = addr
					}
				} else if isFakeIPAddr(addr) {
					hasFakeIP = true
				} else {
					hasDisallowedIP = true
				}
			}
			if isBareMode && hasDisallowedIP {
				return
			}
			if tsAddr.IsValid() {
				probeHost := tsAddr.String()
				if isBareMode {
					probeHost = fqdn
				}
				resolvedChannel <- resolvedCandidate{fqdn: fqdn, addr: tsAddr, probeHost: probeHost}
				return
			}
			if hasFakeIP {
				resolvedChannel <- resolvedCandidate{fqdn: fqdn, addr: netip.Addr{}, probeHost: fqdn}
			}
		}(fqdn)
	}
	dnsGroup.Wait()
	close(resolvedChannel)

	var candidates []resolvedCandidate
	for item := range resolvedChannel {
		candidates = append(candidates, item)
	}
	if len(candidates) == 0 {
		return "", netip.Addr{}
	}

	probeCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	matched := make(chan resolvedCandidate, len(candidates))
	var probeGroup sync.WaitGroup
	probeSem := make(chan struct{}, magicDNSMaxConcurrency)
	for _, item := range candidates {
		probeGroup.Add(1)
		go func(item resolvedCandidate) {
			defer probeGroup.Done()
			select {
			case probeSem <- struct{}{}:
				defer func() { <-probeSem }()
			case <-probeCtx.Done():
				return
			}
			probe := magicDNSProbeTarget(probeCtx, protocol, item.probeHost, defaultPort, false)
			if probe.ErrorCode == ErrorNone && probe.Fingerprint != "" && strings.EqualFold(probe.Fingerprint, fingerprint) {
				select {
				case matched <- item:
					cancel()
				default:
				}
			}
		}(item)
	}
	probeGroup.Wait()
	close(matched)
	if winner, ok := <-matched; ok {
		return winner.fqdn, winner.addr
	}
	return "", netip.Addr{}
}

func discoverTailnetSuffix(ctx context.Context, existingHosts []string) string {
	for _, host := range existingHosts {
		if suffix := extractTailnetSuffix(host); suffix != "" {
			return suffix
		}
	}
	if suffix := discoverTailnetSuffixFromResolvConf(); suffix != "" {
		return suffix
	}
	if !hasLocalTailscaleInterface() {
		return ""
	}
	selfIP := queryQuad100SelfIP(ctx)
	if !selfIP.IsValid() {
		return ""
	}
	octets := selfIP.As4()
	arpa := strconv.Itoa(int(octets[3])) + "." + strconv.Itoa(int(octets[2])) + "." +
		strconv.Itoa(int(octets[1])) + "." + strconv.Itoa(int(octets[0])) + ".in-addr.arpa."
	ptr := lookupQuad100PTR(ctx, arpa)
	return extractTailnetSuffix(ptr)
}

func discoverTailnetSuffixFromResolvConf() string {
	data, err := resolvConfReader()
	if err != nil || len(data) == 0 {
		return ""
	}
	for _, line := range strings.Split(string(data), "\n") {
		if idx := strings.IndexAny(line, "#;"); idx >= 0 {
			line = line[:idx]
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		keyword := strings.ToLower(fields[0])
		if keyword != "search" && keyword != "domain" {
			continue
		}
		for _, token := range fields[1:] {
			norm := normalizeHost(token)
			if norm != "" && !strings.HasPrefix(norm, ".") && isTailscaleDomain(norm) {
				return norm
			}
		}
	}
	return ""
}

func extractTailnetSuffix(host string) string {
	normalized := normalizeHost(host)
	if !isTailscaleDomain(normalized) {
		return ""
	}
	_, suffix, ok := strings.Cut(normalized, ".")
	if !ok || strings.HasPrefix(suffix, ".") || !isTailscaleDomain(suffix) {
		return ""
	}
	return suffix
}

func isTailnetHintHost(host string) bool {
	return strings.HasPrefix(normalizeHost(host), tailnetHintPrefix)
}

func queryQuad100SelfIP(ctx context.Context) netip.Addr {
	if conn, err := net.Dial("udp4", net.JoinHostPort(quad100Address, "53")); err == nil {
		localAddr, _ := conn.LocalAddr().(*net.UDPAddr)
		_ = conn.Close()
		if localAddr != nil {
			if addr, ok := netip.AddrFromSlice(localAddr.IP); ok {
				addr = addr.Unmap()
				if addr.Is4() && tailscaleIPv4Prefix.Contains(addr) && addr != quad100Addr {
					return addr
				}
			}
		}
	}
	if addresses, err := net.InterfaceAddrs(); err == nil {
		for _, item := range addresses {
			ipNet, ok := item.(*net.IPNet)
			if !ok {
				continue
			}
			if addr, ok := netip.AddrFromSlice(ipNet.IP); ok {
				addr = addr.Unmap()
				if addr.Is4() && tailscaleIPv4Prefix.Contains(addr) && addr != quad100Addr {
					return addr
				}
			}
		}
	}
	if !hasLocalTailscaleInterface() {
		return netip.Addr{}
	}
	httpCtx, cancel := context.WithTimeout(ctx, quad100HTTPTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(httpCtx, http.MethodGet, "http://"+quad100Address+"/", nil)
	if err != nil {
		return netip.Addr{}
	}
	resp, err := (&http.Client{Timeout: quad100HTTPTimeout}).Do(req)
	if err != nil {
		return netip.Addr{}
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if err != nil {
		return netip.Addr{}
	}
	text := string(body)
	for {
		start := strings.Index(text, "<li>")
		if start < 0 {
			break
		}
		text = text[start+4:]
		end := strings.Index(text, "</li>")
		if end < 0 {
			break
		}
		if addr, err := netip.ParseAddr(strings.TrimSpace(text[:end])); err == nil && addr.Is4() && tailscaleIPv4Prefix.Contains(addr) {
			return addr
		}
		text = text[end+5:]
	}
	return netip.Addr{}
}

func lookupQuad100PTR(ctx context.Context, arpa string) string {
	msg, ok := exchangeQuad100DNS(ctx, arpa, dnsmessage.TypePTR)
	if !ok {
		return ""
	}
	for _, answer := range msg.Answers {
		if ptr, isPTR := answer.Body.(*dnsmessage.PTRResource); isPTR {
			return ptr.PTR.String()
		}
	}
	return ""
}

func sanitizeTailscaleHostname(value string) string {
	const maxLabelLength = 63
	var builder strings.Builder
	hyphenPending := false
	for _, r := range strings.ToLower(value) {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9'):
			if hyphenPending && builder.Len() > 0 {
				if builder.Len()+2 > maxLabelLength {
					return builder.String()
				}
				builder.WriteByte('-')
			}
			hyphenPending = false
			builder.WriteRune(r)
			if builder.Len() >= maxLabelLength {
				return builder.String()
			}
		case r == '-' || r == ' ' || r == '_' || r == '.':
			hyphenPending = true
		}
	}
	return builder.String()
}

func normalizeHost(host string) string {
	return strings.TrimSuffix(strings.ToLower(strings.Trim(strings.TrimSpace(host), "[]")), ".")
}

func isTailscaleDomain(host string) bool {
	normalized := normalizeHost(host)
	return strings.HasSuffix(normalized, ".ts.net") || strings.HasSuffix(normalized, ".tailscale.net")
}
