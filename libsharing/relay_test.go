package libsharing

import (
	"context"
	"encoding/hex"
	"io"
	"net"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

func TestOfferOptionsRelayConfig(t *testing.T) {
	const pskHex = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
	wantPSK, _ := hex.DecodeString(pskHex)

	t.Run("valid 64-char hex PSK with default ports", func(t *testing.T) {
		opts := NewHighPerformanceOptions()
		opts.RelayEnabled = true
		opts.RelayPSK = "  " + pskHex + "\n"
		offer, err := offerOptions(opts)
		if err != nil {
			t.Fatalf("offerOptions: %v", err)
		}
		if !offer.Relay.Enabled {
			t.Fatal("expected offer.Relay.Enabled == true")
		}
		if string(offer.Relay.PSK) != string(wantPSK) {
			t.Fatalf("unexpected decoded PSK len=%d", len(offer.Relay.PSK))
		}
		if offer.Relay.ControlPort != 5902 || offer.Relay.VideoPort != 5903 || offer.Relay.AudioPort != 5904 {
			t.Fatalf("unexpected default relay ports: %+v", offer.Relay)
		}
		if offer.Relay.Mode != relay.ModePhase2FECRTX {
			t.Fatalf("unexpected relay mode: %v", offer.Relay.Mode)
		}
	})

	t.Run("custom ports preserved", func(t *testing.T) {
		opts := NewHighPerformanceOptions()
		opts.RelayEnabled = true
		opts.RelayPSK = pskHex
		opts.RelayControlPort = 15902
		opts.RelayVideoPort = 15903
		opts.RelayAudioPort = 15904
		offer, err := offerOptions(opts)
		if err != nil {
			t.Fatalf("offerOptions: %v", err)
		}
		if offer.Relay.ControlPort != 15902 || offer.Relay.VideoPort != 15903 || offer.Relay.AudioPort != 15904 {
			t.Fatalf("custom relay ports not preserved: %+v", offer.Relay)
		}
	})

	t.Run("invalid PSK disables relay safely", func(t *testing.T) {
		opts := NewHighPerformanceOptions()
		opts.RelayEnabled = true
		opts.RelayPSK = "not-a-valid-key"
		offer, err := offerOptions(opts)
		if err != nil {
			t.Fatalf("offerOptions should not fail on invalid PSK: %v", err)
		}
		if offer.Relay.Enabled || len(offer.Relay.PSK) != 0 {
			t.Fatalf("expected relay disabled for invalid PSK, got %+v", offer.Relay)
		}
	})
}

func TestIsRelayFallbackDialError(t *testing.T) {
	if !isRelayFallbackDialError(context.DeadlineExceeded) {
		t.Fatal("expected DeadlineExceeded to trigger relay fallback")
	}
	if !isRelayFallbackDialError(&net.OpError{Op: "dial", Net: "tcp", Err: io.EOF}) {
		t.Fatal("expected net.OpError to trigger relay fallback")
	}
	if !isRelayFallbackDialError(io.EOF) {
		t.Fatal("expected io.EOF to trigger relay fallback")
	}
	for _, nonFallback := range []error{
		context.Canceled,
		rfb.ErrSessionCancelled,
		rfb.ErrAuthenticationFailed,
		rfb.ErrPermissionDenied,
		rfb.ErrServerKeyChanged,
		rfb.ErrUnverifiedServer,
		rfb.ErrUnsupportedServer,
	} {
		if isRelayFallbackDialError(nonFallback) {
			t.Fatalf("error %v must NOT trigger relay fallback", nonFallback)
		}
	}
}
