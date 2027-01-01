package libsharing

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
	"golang.org/x/crypto/ssh"
)

const (
	defaultRelayRFBPort     int32 = 5901
	defaultRelayControlPort int32 = 5902
	defaultRelayVideoPort   int32 = 5903
	defaultRelayAudioPort   int32 = 5904

	relayPairProbeTimeout = 800 * time.Millisecond
)

// RelayPairingResult is returned by PairRelayOverSSH with the fetched PSK,
// standard relay ports, observed SSH host key fingerprint, and live reachability.
type RelayPairingResult struct {
	PSKHex             string
	RFBPort            int32
	ControlPort        int32
	VideoPort          int32
	AudioPort          int32
	HostKeyFingerprint string
	RelayReachable     bool
	PSKSource          string
}

const pairRelayReadPSKScript = `for p in "/Library/Application Support/OSSRelay/psk.key" "$HOME/Library/Application Support/OSSRelay/psk.key"; do
  if [ -r "$p" ]; then
    printf 'PATH=%s\nKEY=%s\n' "$p" "$(tr -d '[:space:]' < "$p")"
    exit 0
  fi
done
exit 44`

func isValidRelayPSKHex(hexStr string) bool {
	s := strings.TrimSpace(hexStr)
	if len(s) != 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		isDigit := c >= '0' && c <= '9'
		isUpper := c >= 'A' && c <= 'F'
		isLower := c >= 'a' && c <= 'f'
		if !(isDigit || isUpper || isLower) {
			return false
		}
	}
	return true
}

func parseRelayPairOutput(out []byte) (path string, pskHex string, err error) {
	for _, rawLine := range strings.Split(string(out), "\n") {
		line := strings.TrimSpace(rawLine)
		if strings.HasPrefix(line, "PATH=") {
			path = strings.TrimSpace(strings.TrimPrefix(line, "PATH="))
		} else if strings.HasPrefix(line, "KEY=") {
			pskHex = strings.ToLower(strings.TrimSpace(strings.TrimPrefix(line, "KEY=")))
		}
	}
	if !isValidRelayPSKHex(pskHex) {
		return path, "", errors.New("oss-relayd PSK file does not contain a valid 64-character hex key")
	}
	return path, pskHex, nil
}

func dialSSHWithPrivateKey(
	ctx context.Context,
	dialAddr string,
	username string,
	password string,
	privateKey string,
	trustedHostKey string,
) (*ssh.Client, string, error) {
	trimmedKey := strings.TrimSpace(privateKey)
	var authMethods []ssh.AuthMethod
	if trimmedKey != "" {
		var (
			signer ssh.Signer
			err    error
		)
		if password != "" {
			signer, err = ssh.ParsePrivateKeyWithPassphrase([]byte(trimmedKey), []byte(password))
			if err != nil {
				signer, err = ssh.ParsePrivateKey([]byte(trimmedKey))
			}
		} else {
			signer, err = ssh.ParsePrivateKey([]byte(trimmedKey))
		}
		if err != nil {
			return nil, "", fmt.Errorf("parse SSH private key: %w", err)
		}
		authMethods = append(authMethods, ssh.PublicKeys(signer))
	}
	if password != "" {
		authMethods = append(authMethods,
			ssh.Password(password),
			ssh.KeyboardInteractive(func(_, _ string, questions []string, _ []bool) ([]string, error) {
				answers := make([]string, len(questions))
				for i := range answers {
					answers[i] = password
				}
				return answers, nil
			}),
		)
	}
	if len(authMethods) == 0 {
		return nil, "", errors.New("SSH password or private key is required")
	}

	dialCtx, dialCancel := context.WithTimeout(ctx, remoteAppsSSHDialTimeout)
	defer dialCancel()
	conn, err := new(net.Dialer).DialContext(dialCtx, "tcp", dialAddr)
	if err != nil {
		return nil, "", fmt.Errorf("SSH dial %s: %w", dialAddr, err)
	}

	handshakeCtx, handshakeCancel := context.WithTimeout(ctx, remoteAppsSSHDialTimeout)
	stop := context.AfterFunc(handshakeCtx, func() { _ = conn.Close() })

	var observedFingerprint string
	cfg := &ssh.ClientConfig{
		User: username,
		Auth: authMethods,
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

	sshConn, channels, requests, err := ssh.NewClientConn(conn, dialAddr, cfg)
	stopped := stop()
	handshakeCancel()
	if err != nil {
		_ = conn.Close()
		if !stopped && ctx.Err() != nil {
			return nil, "", ctx.Err()
		}
		return nil, "", err
	}
	return ssh.NewClient(sshConn, channels, requests), observedFingerprint, nil
}

func probeRelayEndpoints(ctx context.Context, dialHost, pskHex string, rfbPort, controlPort int32) bool {
	probeCtx, cancel := context.WithTimeout(ctx, relayPairProbeTimeout)
	defer cancel()

	// 1. Verify RFB relay port (5901) is accepting TCP connections.
	rfbAddr := net.JoinHostPort(dialHost, strconv.Itoa(int(rfbPort)))
	rfbConn, err := new(net.Dialer).DialContext(probeCtx, "tcp", rfbAddr)
	if err != nil {
		return false
	}
	_ = rfbConn.Close()

	// 2. Verify authenticated control port (5902) accepts this exact PSK.
	ctrlClient, err := relay.NewControlClient([]byte(pskHex))
	if err != nil {
		return false
	}
	ctrlAddr := net.JoinHostPort(dialHost, strconv.Itoa(int(controlPort)))
	resp, err := ctrlClient.DeviceControl(probeCtx, ctrlAddr, relay.DeviceControlRequest{
		Action: relay.DeviceControlActionStatus,
	})
	return err == nil && resp.OK
}

//ffi:async
func PairRelayOverSSH(
	ctx context.Context,
	host string,
	sshPort int32,
	username string,
	password string,
	privateKey string,
	trustedHostKey string,
) (RelayPairingResult, error) {
	trimmedHost := strings.TrimSpace(host)
	trimmedUser := strings.TrimSpace(username)
	if trimmedHost == "" {
		return RelayPairingResult{}, errors.New("host is required")
	}
	if trimmedUser == "" {
		return RelayPairingResult{}, errors.New("SSH username is required")
	}
	if password == "" && strings.TrimSpace(privateKey) == "" {
		return RelayPairingResult{}, errors.New("SSH password or private key is required")
	}

	dialHost := resolveDialHost(ctx, trimmedHost)
	dialAddr := net.JoinHostPort(dialHost, strconv.Itoa(effectiveSSHPort(sshPort)))

	var (
		stdout      []byte
		fingerprint string
		err         error
	)

	if strings.TrimSpace(privateKey) == "" {
		stdout, fingerprint, err = runRemoteAppsSSHCommand(
			ctx,
			defaultRemoteAppsSSHPool,
			trimmedHost,
			sshPort,
			trimmedUser,
			password,
			trustedHostKey,
			pairRelayReadPSKScript,
			nil,
		)
	} else {
		client, observedFP, derr := dialSSHWithPrivateKey(ctx, dialAddr, trimmedUser, password, privateKey, trustedHostKey)
		if derr != nil {
			return RelayPairingResult{}, derr
		}
		defer client.Close()
		fingerprint = observedFP
		var (
			stderr       []byte
			transportErr error
			cmdErr       error
		)
		stdout, stderr, transportErr, cmdErr = execSSHCommand(ctx, client, pairRelayReadPSKScript, nil, remoteAppsSSHCommandTimeout)
		if transportErr != nil {
			err = transportErr
		} else if cmdErr != nil {
			errMsg := strings.TrimSpace(string(stderr))
			if errMsg != "" {
				err = fmt.Errorf("SSH command failed: %s: %w", errMsg, cmdErr)
			} else {
				err = cmdErr
			}
		}
	}

	if err != nil {
		var exitErr *ssh.ExitError
		if errors.As(err, &exitErr) && exitErr.ExitStatus() == 44 {
			return RelayPairingResult{}, errors.New("oss-relayd PSK not found on Mac (install oss-relayd first)")
		}
		return RelayPairingResult{}, err
	}

	pskPath, pskHex, err := parseRelayPairOutput(stdout)
	if err != nil {
		return RelayPairingResult{}, err
	}

	reachable := probeRelayEndpoints(ctx, dialHost, pskHex, defaultRelayRFBPort, defaultRelayControlPort)

	return RelayPairingResult{
		PSKHex:             pskHex,
		RFBPort:            defaultRelayRFBPort,
		ControlPort:        defaultRelayControlPort,
		VideoPort:          defaultRelayVideoPort,
		AudioPort:          defaultRelayAudioPort,
		HostKeyFingerprint: fingerprint,
		RelayReachable:     reachable,
		PSKSource:          pskPath,
	}, nil
}
