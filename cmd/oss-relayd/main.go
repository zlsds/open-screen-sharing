package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"runtime/debug"
	"strings"
	"syscall"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

const (
	defaultGOMEMLIMITBytes = 128 << 20
	defaultGOGCPercent     = 400
)

func configureRuntimeGC() {
	if strings.TrimSpace(os.Getenv("GOMEMLIMIT")) == "" {
		debug.SetMemoryLimit(defaultGOMEMLIMITBytes)
	}
	if strings.TrimSpace(os.Getenv("GOGC")) == "" {
		debug.SetGCPercent(defaultGOGCPercent)
	}
}

func main() {
	configureRuntimeGC()
	rfbListen := flag.String("rfb-listen", DefaultRFBListen, "TCP listen address for transparent RFB proxy")
	rfbUpstream := flag.String("rfb-upstream", DefaultRFBUpstream, "Local Apple screensharingd TCP RFB upstream address")
	controlListen := flag.String("control-listen", DefaultControlListen, "TCP listen address for PSK-authenticated control channel")
	videoListen := flag.String("video-listen", DefaultVideoListen, "Outer UDP listen address for Video legs (WMM AC_VI)")
	audioListen := flag.String("audio-listen", DefaultAudioListen, "Outer UDP listen address for Audio leg (WMM AC_VO)")
	localSrc := flag.String("local-src", "", "Optional override for distinct local IPv4 source IP (default: auto-discover en0 IPv4)")
	pskFlag := flag.String("psk", "", "Shared PSK for control-channel authentication (or use --psk-file / OSS_RELAY_PSK env)")
	pskFile := flag.String("psk-file", "", "Path to file containing shared PSK (0600 recommended)")
	modeFlag := flag.String("mode", "phase2", "Default relay mode when client does not specify: raw, phase1, phase2")
	maxPayload := flag.Int("max-payload", relay.DefaultTunnelMaxPayloadSize, "Path-MTU max inner payload bytes (512..1440; default 1360 for IPv4+IPv6+Tailscale 1420 MTU)")
	genKey := flag.Bool("gen-key", false, "Generate a 32-byte hex PSK (writes to --psk-file if provided) and print pairing info")
	checkFlag := flag.Bool("check", false, "Run live zero-sudo self-check against local RFB upstream + distinct local IP + dual-address UDP")
	statusInterval := flag.Duration("status-interval", 5*time.Second, "Periodic status log interval while a relay session is active (0 disables)")

	flag.Parse()

	switch {
	case *genKey:
		if err := runGenKey(*pskFile, *localSrc, *rfbListen, *controlListen, *videoListen, *audioListen); err != nil {
			fmt.Fprintf(os.Stderr, "oss-relayd --gen-key failed: %v\n", err)
			os.Exit(1)
		}
		return

	case *checkFlag:
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		rep, err := RunSelfCheck(ctx, *rfbUpstream, *localSrc)
		if rep != nil {
			fmt.Printf("OSS Relay Daemon (--check) — Zero-Sudo Same-Host Verification\n")
			fmt.Printf("  Local Source IP   : %s (iface=%s)\n", rep.LocalSrcIP, rep.LocalSrcIface)
			fmt.Printf("  RFB Upstream      : %s\n", rep.RFBUpstream)
			if rep.RFBLocalAddr != "" {
				fmt.Printf("  RFB Dial Tuple    : %s -> %s (connect=%v, banner=%v)\n",
					rep.RFBLocalAddr, rep.RFBUpstream,
					rep.RFBConnectRTT.Round(time.Microsecond), rep.RFBBannerRTT.Round(time.Microsecond))
			}
			if rep.RFBBanner != "" {
				fmt.Printf("  RFB Server Banner : %q\n", rep.RFBBanner)
			}
			if rep.UDPPairPort != 0 {
				fmt.Printf("  Same-Port UDP Pair: %s:%d <-> %s:%d (bidirectional=%v)\n",
					rep.LocalSrcIP, rep.UDPPairPort, rep.LocalDstIP, rep.UDPPairPort, rep.UDPBidirectional)
			}
			fmt.Printf("  Darwin WMM QoS    : AC_VI=%v, AC_VO=%v\n", rep.QoSVISupported, rep.QoSVOSupported)
		}
		if err != nil {
			fmt.Fprintf(os.Stderr, "CHECK FAILED: %v\n", err)
			os.Exit(1)
		}
		fmt.Println("CHECK PASSED: zero-sudo local-src -> 127.0.0.1:5900 RFB + dual-address UDP relay path verified.")
		return
	}

	psk, pskSource, err := LoadPSK(*pskFlag, *pskFile, os.Getenv("OSS_RELAY_PSK"))
	if err != nil {
		fmt.Fprintf(os.Stderr, "oss-relayd: %v\n", err)
		os.Exit(1)
	}

	logger := log.New(os.Stdout, "[oss-relayd] ", log.LstdFlags)
	flightRec := newFlightRecorderManager(defaultFlightDumpDir, defaultFlightDumpCooldown, logger)
	defer flightRec.Close()

	daemon, err := NewDaemon(Config{
		RFBListen:      *rfbListen,
		RFBUpstream:    *rfbUpstream,
		ControlListen:  *controlListen,
		VideoListen:    *videoListen,
		AudioListen:    *audioListen,
		LocalSrcIP:     *localSrc,
		PSK:            psk,
		DefaultMode:    parseRelayMode(*modeFlag),
		MaxPayloadSize: *maxPayload,
		Logger:         logger,
	})
	if err != nil {
		fmt.Fprintf(os.Stderr, "oss-relayd startup failed: %v\n", err)
		os.Exit(1)
	}

	daemon.Start()
	logger.Printf("started (zero-sudo mode): localSrc=%s(%s) -> localDst=%s | rfb=%s->%s | ctrl=%s | video(AC_VI)=%s | audio(AC_VO)=%s | maxPayload=%dB | psk=%s",
		daemon.LocalSrcIP(), daemon.LocalSrcIface(), daemon.LocalDstIP(),
		daemon.RFBAddr(), *rfbUpstream,
		daemon.ControlAddr(), daemon.VideoAddr(), daemon.AudioAddr(),
		*maxPayload, pskSource)

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	dumpSigCh := make(chan os.Signal, 1)
	registerFlightDumpSignal(dumpSigCh)

	var tickerCh <-chan time.Time
	var ticker *time.Ticker
	if *statusInterval > 0 {
		ticker = time.NewTicker(*statusInterval)
		defer ticker.Stop()
		tickerCh = ticker.C
	}

	for {
		select {
		case sig := <-sigCh:
			logger.Printf("received signal %s, shutting down cleanly...", sig)
			_ = daemon.Close()
			logger.Printf("stopped.")
			return
		case <-dumpSigCh:
			if path, derr := flightRec.Dump("SIGUSR1"); derr != nil {
				logger.Printf("flight recorder dump failed: %v", derr)
			} else if path != "" {
				logger.Printf("flight recorder dumped trace to %s", path)
			}
		case <-tickerCh:
			active, sid, gen, vm, am := daemon.ActiveSessionStats()
			if !active {
				continue
			}
			var parts []string
			parts = append(parts, fmt.Sprintf("session=0x%08x gen=%d", sid, gen))
			if vm != nil {
				parts = append(parts, fmt.Sprintf("video[sent=%d frag=%d drop=%d parity=%d rtx=%d uplink=%d firCancel=%d fec=8+%d ovhd=%.1f%% act=%s]",
					vm.Sent, vm.FragmentedSent, vm.OversizeDrops, vm.ParitySent, vm.RTXSent, vm.UplinkReceived, vm.FIRCancellations, vm.CurrentM, vm.OverheadPct, vm.RCTL.Action))
			}
			if am != nil {
				parts = append(parts, fmt.Sprintf("audio[sent=%d frag=%d drop=%d dup=%d rtx=%d uplink=%d]",
					am.Sent, am.FragmentedSent, am.OversizeDrops, am.AudioDupSent, am.RTXSent, am.UplinkReceived))
			}
			logger.Printf("stats: %s", strings.Join(parts, " "))
		}
	}
}

func runGenKey(pskFile, localSrc, rfbListen, controlListen, videoListen, audioListen string) error {
	pskHex, err := GeneratePSKHex()
	if err != nil {
		return err
	}
	if pskFile != "" {
		if err := WritePSKFile(pskFile, pskHex); err != nil {
			return err
		}
		fmt.Printf("Wrote 256-bit PSK (mode 0600) to %s\n", pskFile)
	}

	lanStr := "<mac-ip>"
	if ip, iface, derr := DiscoverLocalSourceIP(localSrc); derr == nil {
		lanStr = fmt.Sprintf("%s (%s)", ip, iface)
	}

	fmt.Println("==========================================================================")
	fmt.Println("OSS Relay Daemon (oss-relayd) — Generated Pairing Pre-Shared Key (256-bit)")
	fmt.Println("==========================================================================")
	fmt.Printf("PSK (64 hex chars) : %s\n", pskHex)
	fmt.Printf("Detected Mac IP    : %s\n", lanStr)
	fmt.Printf("Relay Endpoints    : RFB=%s  Control=%s  Video(AC_VI)=%s  Audio(AC_VO)=%s\n",
		rfbListen, controlListen, videoListen, audioListen)
	fmt.Println()
	fmt.Println("Run daemon with env var:")
	fmt.Printf("  OSS_RELAY_PSK=%s oss-relayd\n", pskHex)
	if pskFile != "" {
		fmt.Println("Or with keyfile:")
		fmt.Printf("  oss-relayd --psk-file %q\n", pskFile)
	}
	return nil
}

func parseRelayMode(s string) relay.RelayMode {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "raw":
		return relay.ModeRaw
	case "phase1", "rtx":
		return relay.ModePhase1RTX
	default:
		return relay.ModePhase2FECRTX
	}
}
