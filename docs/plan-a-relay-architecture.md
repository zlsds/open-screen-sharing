# Plan A: Same-Host Relay Architecture — Integration & Deployment Blueprint

> **Status:** Implementation-ready design blueprint
> **Scope:** OpenScreenSharing iOS/client (`oss-ios27`) ↔ Mac Relay Daemon (`oss-relayd`) ↔ Apple `screensharingd` / `ScreensharingAgent` / `avconferenced`
> **Existing building blocks in repo:** `internal/rfb/media/relay/{protocol,rs_fec,rtx,dedup}.go`, `cmd/oss-relay-probe/main.go`
> **Core invariant:** Zero RFB credential exposure, zero SRTP master-key exposure, zero inner-payload decryption on the relay host daemon, clean zero-regression fallback to direct UDP.

---

## 1. End-to-End Packet & Control Flow

Apple's High Performance Screen Sharing splits control and media:
- **TCP/5900 (RFB):** Encrypted end-to-end with AES-128-CBC + HMAC-SHA1 record framing (`internal/rfb/record.go:53-77`, rekeyed via `unwrapRekey` at `internal/rfb/record.go:30-42`). All `ClientMessageMediaStream` (`0x1c`, `internal/rfb/media/offer.go:18,373`) messages—including the client's 46-byte SRTP master keys (`audioSend`, `audioReceive`, `videoSend`, `videoReceive` at `internal/rfb/media/offer.go:200-203,386-390`) and the server's subtype-1 `Ports` reply (`internal/rfb/media/reply.go:80-95`)—stay inside this encrypted RFB stream.
- **UDP (SRTP/SRTCP):** `ScreensharingAgent` binds the *same* port number on both local and remote sockaddrs per leg (`internal/rfb/media/socket.go:13-22`) and emits encrypted SRTP/SRTCP directly from `avconferenced`.

Plan A keeps RFB TCP **completely untouched** and inserts a lightweight, zero-knowledge UDP resilience relay (`oss-relayd`) on the same Mac host.

```text
+--------------------------------------+            +---------------------------------------------+            +----------------------------------------+
|          iPhone OSS Client           |            |      Mac Host: oss-relayd (LaunchDaemon)    |            |     Mac Host: Apple System Daemons     |
|        (oss-ios27 / libsharing)      |            |         (Zero RFB / Zero SRTP Keys)         |            | screensharingd / Agent / avconferenced |
+--------------------------------------+            +---------------------------------------------+            +----------------------------------------+
|                                      |            |                                             |            |                                        |
| [1] RFB TCP/5900 (AES-128-CBC + HMAC-SHA1, E2E — oss-relayd NEVER terminates or inspects this)  |            |                                        |
|   Client ------------------------------------------- bypasses relay entirely -----------------------------> screensharingd:5900                    |
|   Client <-- 0x1c subtype 1 Ports {Video, Audio, Video2} (decrypted only on iPhone) ------------- <--------- screensharingd:5900                    |
|   Client --- 0x1c Offer {46B SRTP master keys, codecs, bands, maxBitrate} (encrypted E2E) ------> ---------> ScreensharingAgent / avconferenced     |
|   Client <-- 0x1c subtype 2 Answer {SSRC, W, H, TilesPerFrame, LTRP} ---------------------------- <--------- screensharingd:5900                    |
|                                      |            |                                             |            |                                        |
| [2] Paired Control Channel (TCP or UDP, PSK + HKDF + HMAC-SHA256 + nonce/seq/ts anti-replay)    |            |                                        |
|   RelayCtrlClient --- HELLO / AUTH (client_nonce, key_id, HMAC) --> RelayCtrlServer             |            |                                        |
|   RelayCtrlClient <-- AUTH_OK (server_nonce, daemon_caps) -------- RelayCtrlServer              |            |                                        |
|   RelayCtrlClient --- BIND {sessionID, bindGen, videoPort,        --> Validate same-host port,  |            |                                        |
|                             audioPort, video2Port, mtuHint,           socket ownership, lease   |            |                                        |
|                             audioPolicy, fecBounds, clientAddr}       Open local UDP leg(s) ----+--bind-----> 127.0.0.2 / LAN IP :<videoPort> (VI)   |
|                                                                       (SO_REUSEPORT per probe)  +--bind-----> 127.0.0.2 / LAN IP :<audioPort> (VO)   |
|   RelayCtrlClient <-- BIND_ACK {relayVideoPort, relayAudioPort,   <-- Return outer relay ports  |            |                                        |
|                                 effectiveMTU, bindGen}                & effective MTU ceiling   |            |                                        |
|   ... periodic HEARTBEAT (lease 10s) ...                                                        |            |                                        |
|   RelayCtrlClient --- UNBIND {sessionID, bindGen, reason} ----------> Close local UDP legs,     |            |                                        |
|                                                                       drop RTX/FEC/Dedup state  |            |                                        |
|                                      |            |                                             |            |                                        |
| [3] Outer Relay UDP Data Plane (20B header Magic=0x4F53, v1 — opaque SRTP/SRTCP payload)        |            |                                        |
|                                      |            |                                             |            |                                        |
|   Downlink Video (AC_VI outer sock)  |            |  SenderRelay (Video1, Video2):              |            |                                        |
|   RelayReceiver <== TypeData ======= | <== Wi-Fi/ | <== RS-FEC (8+0..8+4) + RTXBuffer (250ms) <=+== raw UDP == avconferenced (SRTP PT=100/123/126     |
|                 <== TypeFECParity == |  Tailscale |     (0B overhead passthrough when m=0)      |   SRTP/SRTCP + SRTCP SR/RR/APP on videoPort)       |
|                 <== TypeRTX ======== |            |     Tags FlagFrameEnd, FlagCongestionECN    |            |                                        |
|                 === TypeNACK ======> | =========> |     Sends RTX from ring buffer (max 2)      |            |                                        |
|                 === TypeControlPing/Pong / TypeTelemetry (36B) ===> Dynamic m & congestion loop |            |                                        |
|                 === TypeData (SRTCP RR/RCTL/FIR/LTR) ===> forwarded verbatim as raw UDP =======>+== raw UDP => avconferenced (videoPort)             |
|                                      |            |                                             |            |                                        |
|   Downlink Audio (AC_VO outer sock)  |            |  SenderRelay (Audio):                       |            |                                        |
|   RelayReceiver <== TypeData ======= | <== Wi-Fi/ | <== Low-latency 1+1 dup / 4+1..4+2 FEC /   <=+== raw UDP == avconferenced (SRTP PT=101 + SRTCP     |
|                 <== TypeFECParity/RTX|  Tailscale |     fast NACK (strict VO QoS socket)        |   SRTP/SRTCP on audioPort)                         |
|                 === TypeData (SRTCP RR) =========> forwarded verbatim as raw UDP ==============>+== raw UDP => avconferenced (audioPort)             |
|                                      |            |                                             |            |                                        |
| [4] Client Receiver Pipeline         |            |                                             |            |                                        |
|   DedupWindow (4096-pkt bitmap) ->   |            |                                             |            |                                        |
|   {raw, recovered, recoveryKind} ->  |            |                                             |            |                                        |
|   isRTCP() demux ->                  |            |                                             |            |                                        |
|     SRTP unprotect() ->              |            |                                             |            |                                        |
|       Dual-Layer RCTL (OWRD clean)   |            |                                             |            |                                        |
|       videoAssembler / audioReceiver |            |                                             |            |                                        |
+--------------------------------------+            +---------------------------------------------+            +----------------------------------------+
```

### Ordering Subtlety for the `0x1c` Handshake
1. Client receives `0x1c` subtype 1 `Ports` in `Client.receiveMediaStream` (`internal/rfb/mediastream.go:338-426`).
2. **Before** calling `c.send(session.offer.Message())` (`internal/rfb/mediastream.go:424`), `session.stream.HandleRectangle(payload)` (`internal/rfb/mediastream.go:404`) invokes `handlePorts` (`internal/rfb/media/stream.go:298-343`) and `openLeg` (`internal/rfb/media/stream.go:345-363`).
3. When relay mode is enabled, `openLeg` performs the `BIND` exchange (bounded timeout, e.g. `250 ms` connect + `250 ms` `BIND`, total `<= 500 ms`) so that local Mac relay sockets are bound *before* `avconferenced` receives the Offer and starts transmitting.
4. If `BIND` fails or times out, `openLeg` transparently falls back to `dialLeg` (`internal/rfb/media/socket.go:155-200`) and logs `media: relay unavailable, falling back to direct UDP`.
5. Note on source address seen by `avconferenced`: `oss-relayd` forwards the client's first startup SRTCP Receiver Reports (`startupReportDelays` at `internal/rfb/media/stream.go:88-92`) from the Mac-side local leg socket; `avconferenced` replies directly to that local leg socket's IP:port (never to the iPhone's remote IP). Depending on Phase 0 probe results (`cmd/oss-relay-probe/main.go`), `oss-relayd` binds either `127.0.0.2` (distinct loopback alias) or the active LAN IP on the announced port with `SO_REUSEADDR`/`SO_REUSEPORT`.

### Zero-Credential Guarantee
| Sensitive Artifact | Where It Lives | Exposed to `oss-relayd`? |
|---|---|---|
| macOS username / password / SRP verifier | iPhone Keychain ↔ `screensharingd` | **No** (RFB TCP bypassed) |
| RFB AES-128-CBC record keys & IVs | `internal/rfb/record.go:53-77` | **No** |
| 46-byte SRTP master keys (`audioSend/Recv`, `videoSend/Recv`) | `internal/rfb/media/offer.go:200-203` | **No** (encrypted inside RFB `0x1c`) |
| Decrypted RTP headers (sequence, timestamp, SSRC) / H.264/HEVC/AAC payload | iPhone `srtpReceiver` (`internal/rfb/media/srtp.go:168-224`) | **No** (opaque bytes in `relay.TypeData`) |
| Decrypted RTCP (`RCTL`, `FIR`, `LTR`, `SR`, `RR`) | iPhone `srtcpSender`/`srtcpReceiver` (`internal/rfb/media/srtp.go:238-299`) | **No** |
| Announced UDP port numbers (`videoPort`, `audioPort`, `video2Port`) | `BIND` request from authenticated client | **Yes** (metadata only, same-host restricted) |
| Outer relay transport metadata (`OuterSeq`, `FECGroupID`, `RTT`, `RawLossPermille`) | `internal/rfb/media/relay/protocol.go:118-370` | **Yes** (required for FEC/RTX) |

---

## 2. Exact Code Touchpoints in `oss-ios27`

### 2.1 Transport Abstraction: `media.Stream` & `socket.go`

#### Current Direct-Socket Coupling
- `leg.conn` is a concrete `*net.UDPConn` (`internal/rfb/media/stream.go:194`), used for:
  - Batched reads via `udpbatch.New(conn, maxDatagram, batch)` (`internal/rfb/media/stream.go:350`, `internal/udpbatch/reader.go:5-9`)
  - Deadline wakeups in `HandleRectangle` (`stream.go:286`), `SetDisplaysAsleep` (`stream.go:507`), `wakeVideoRead` (`stream.go:529`), `updateReadDeadline` / `updateReadDeadlineWithIdle` (`stream.go:716-733`), and `updateAudioReadDeadline` (`stream.go:735-747`)
  - SRTCP writes via `target.conn.Write(target.sendBuffer)` (`stream.go:426`)
  - Teardown via `video.conn.Close()` / `audio.conn.Close()` (`stream.go:697-701`)
- `dialLeg` (`internal/rfb/media/socket.go:155-200`) sets:
  - `control.ReuseAddr()` (`socket.go:169`) — note: on Darwin, direct client sockets use `control.ReuseAddr()`, while `oss-relayd`'s same-host local leg sockets facing `avconferenced` must explicitly configure `SO_REUSEADDR` and `SO_REUSEPORT` according to the Phase 0 matrix (`cmd/oss-relay-probe/main.go:478-550`).
  - `bindMediaSocketInterface` (`socket.go:179`, `internal/rfb/media/qos_darwin.go:11-19`) for fake-IP/Shadowrocket/Surge bypass (`isFakeIPv4`, `socket.go:32-35`).
  - `configureMediaSocket(fd, audio)` (`socket.go:182`, `internal/rfb/media/qos_darwin.go:21-26`), which applies `SO_NET_SERVICE_TYPE = NET_SERVICE_TYPE_VI (3)` for video and `NET_SERVICE_TYPE_VO (4)` for audio.
  - `reportPortUnreachable` (`socket.go:193`, `socket_other.go:12`, `socket_windows.go:16`) and `setReadBufferBestEffort` (`socket.go:198,205-213`).

#### Proposed Interface Design (`internal/rfb/media/transport.go`, new file)
Replace the concrete `*net.UDPConn` field on `leg` (`stream.go:194`) with a minimal transport interface that keeps the direct `udpbatch` path zero-allocation and lets relay legs carry per-packet recovery metadata:

```go
// RecoveryKind identifies how an inner SRTP/SRTCP datagram was obtained.
type RecoveryKind uint8

const (
    RecoveryOriginal RecoveryKind = iota // Direct UDP or relay TypeData arriving first
    RecoveryFEC                          // Reconstructed by relay RS-FEC (rs_fec.go)
    RecoveryRTX                          // Recovered via relay NACK/TypeRTX (rtx.go)
)

// DatagramMeta accompanies each packet returned by a legTransport.
// Zero value means RecoveryOriginal (direct UDP hot path).
type DatagramMeta struct {
    Recovery RecoveryKind
    Flags    uint8 // Copy of relay.Header.Flags (FlagFrameEnd, FlagCongestionECN)
}

// CongestionAdvisory carries receiver-relay physical link state to Dual-Layer RCTL.
type CongestionAdvisory struct {
    Active          bool          // True when CongestionState >= 2 or sustained queue spike
    State           uint8         // 0=None, 1=Elevated, 2=Active (protocol.go:396)
    RawLossPermille uint16        // Pre-FEC/RTX physical loss (0.1% units)
    PhysicalOWRD    time.Duration // Clean non-recovered physical queuing delay
    RelayRTT        time.Duration // Outer ControlPing/Pong RTT
    FECM            uint8         // Active parity shard count m
}

// legTransport abstracts a single media leg (Video1 or Audio).
// Direct UDP wraps *net.UDPConn + udpbatch.Reader with zero extra copies.
type legTransport interface {
    ReadBatch() (datagrams [][]byte, metas []DatagramMeta, err error)
    Release()
    DroppedOversized() uint64
    WriteRTCP(datagram []byte) (int, error)
    SetReadDeadline(t time.Time) error
    Close() error
    Congestion() CongestionAdvisory // Zero value on direct UDP
    EffectiveMaxPayload() int       // 4096 on direct UDP; dynamic 1208..1440 on relay
}
```

#### Concrete Implementations & Exact Touchpoints
1. **`directLegTransport` (wraps `dialLeg` + `udpbatch.Reader`):**
   - Calls `dialLeg(local, remote, buffer, audio)` (`internal/rfb/media/socket.go:155-200`) unchanged — preserving `control.ReuseAddr()`, `bindMediaSocketInterface`, `configureMediaSocket` (`VI`/`VO`), `reportPortUnreachable`, `setReadBufferBestEffort`, and `recvmsg_x` (`internal/udpbatch/reader_darwin.go:39-105`).
   - Returns `metas == nil` (callers treat `nil` as `RecoveryOriginal`), keeping LAN direct performance byte-for-byte identical.
   - `Congestion()` returns zero value; `EffectiveMaxPayload()` returns `maxDatagram` (`4096`, `stream.go:57`).

2. **`relayLegTransport` (outer UDP leg per QoS class):**
   - **Critical Darwin QoS constraint:** `SO_NET_SERVICE_TYPE` is **per-socket** (`qos_darwin.go:21-26`). Therefore, open **two separate outer UDP sockets** on the client (and two matching listeners on `oss-relayd`):
     - **Video outer socket:** `configureMediaSocket(fd, false)` → `NET_SERVICE_TYPE_VI` (WMM `AC_VI`), `videoReceiveBuffer` (`8 MiB`, `stream.go:19`), `readBatchSize = 128` (`stream.go:58`).
     - **Audio outer socket:** `configureMediaSocket(fd, true)` → `NET_SERVICE_TYPE_VO` (WMM `AC_VO`), `audioReceiveBuffer` (`256 KiB`, `stream.go:20`), `audioBatchSize = 8` (`stream.go:59`).
     - Single-socket multiplexed mode may be kept as a NAT-restricted fallback when the audio outer port is blocked, explicitly noting that audio loses independent `AC_VO` WMM queueing.
   - Reuses `dialLeg` with a new helper `dialOuterRelaySocket(local, relayRemote, receiveBuffer, audio)` in `internal/rfb/media/socket.go` (sharing `isFakeIPv4` / `findDirectInterface` / `bindMediaSocketInterface` / `configureMediaSocket` / `setReadBufferBestEffort` lines `155-213`, omitting local-port pinning to `remote.Port()` so the client uses an ephemeral outer source port instead of colliding with `avconferenced`'s port).
   - **RTP/RTCP same-port demux preservation:** Both SRTP and SRTCP for a leg travel unmodified inside `relay.TypeData` payloads (`internal/rfb/media/relay/protocol.go:61`) tagged with `LegVideo1` (`0`) or `LegAudio` (`2`) (`protocol.go:95-97`). On receipt, `relayLegTransport` runs `relay.ParsePacket` (`protocol.go:262`), routes `TypeData`/`TypeFECParity`/`TypeRTX` through `RSCodec.DecodeGroup` (`rs_fec.go:178`), `GapDetector` (`rtx.go:188`), and `DedupWindow.TryAccept` (`dedup.go:33`), and yields raw inner datagrams to `Stream.receiveVideoBatch` (`stream.go:1071`) / `Stream.receiveAudio` (`stream.go:1398`). Existing `isRTCP(datagram)` checks (`internal/rfb/media/rtp.go:29-31`, `stream.go:969,1074,1446`) continue to demux SRTP vs SRTCP identically.
   - **Out-of-band relay signaling:** `TypeNACK`, `TypeControlPong`, and `TypeTelemetry` (`protocol.go:63-67`) are sent directly by `relayLegTransport` on the same outer UDP socket (never handed to `srtpReceiver`/`srtcpReceiver`), while `WriteRTCP` wraps client-generated SRTCP inside `TypeData` with `LegID` and sends immediately (unbuffered, never delayed by FEC batching).

3. **Fields added to `StreamConfig` (`internal/rfb/media/stream.go:94-102`):**
   ```go
   type RelayConfig struct {
       Enabled       bool
       ControlAddr   netip.AddrPort     // e.g. <rfb-remote>:5910 (or discovered endpoint)
       KeyID         string
       PSK           [32]byte           // Paired secret (never logged; zeroed on Close)
       SessionID     uint32             // Unique per media.Stream instance
       BindGen       uint64             // Monotonic fence from libsharing Session.mediaGeneration
       MTUOverride   int                // Optional manual ceiling (0 = auto-detect)
       AudioPolicy   relay.AudioPolicy  // Dup1Plus1 / FEC4Plus1 / NACKOnly
       FallbackDirect bool              // Default true: fall back to dialLeg on relay failure
   }
   ```
   - `Stream.handlePorts` (`stream.go:298-343`) passes `s.config.Relay` and `ports.Video.Port` / `ports.Audio.Port` / `ports.Video2.Port` into `openLeg` (`stream.go:345-363`).
   - `Stream.openLeg` (`stream.go:345`) tries `openRelaySession(ports)` once per `Stream` (binding both video & audio legs in a single atomic `BIND` RPC). If `BIND` succeeds, it constructs `relayLegTransport` for video and audio; otherwise, if `FallbackDirect` is true, it falls back cleanly to `directLegTransport` (calling `dialLeg`) before `Offer` is sent.
   - Replace `video.conn` / `audio.conn` calls at `stream.go:286,426,507,529,698-702,716-747,846-852,1412,1421` with `target.transport.*`.
   - `Stream.stop` (`stream.go:692-710`) sends an asynchronous best-effort `UNBIND {sessionID, bindGen}` (with a short `100 ms` timeout so `StopMediaStream` never blocks) and closes outer UDP sockets.
   - `Stream.refreshRoundTrip` (`stream.go:565-571`) continues using RFB RTT as baseline, while `relayLegTransport` also exposes outer `RelayRTT` from `ControlPing`/`ControlPong` (`protocol.go:303-348`) for accurate RTX pacing (`rtx.go:118`).

4. **Upstream Propagation (`libsharing` & `internal/rfb`):**
   - `libsharing/media.go:76-94`: add relay fields to `HighPerformanceOptions` (`RelayEnabled`, `RelayMode`, `RelayControlAddr`, `RelayKeyID`, `RelayPSK` or resolver callback so raw PSKs never sit in Swift `UserDefaults`).
   - `libsharing/media_resilience_local.go:15-22`: carry relay config in `pendingHighPerformance` and include it in `offersDiffer` only if a live mode toggle requires restarting the stream.
   - `internal/rfb/mediastream.go:153-180`: pass `RelayConfig` with `BindGen: atomicNextGen` into `media.NewStream(media.StreamConfig{...})`.

---

### 2.2 Dual-Layer RCTL Integration in `internal/rfb/media/rtcp.go`

#### Exact Defect If Naive Relay Drops Recovered Packets Into Existing Code
In `Stream.recordRTPBatchLocked` (`internal/rfb/media/stream.go:1023-1069`):
- `stream.go:1044` calls `target.source(packet.ssrc).record(packet.sequence, packet.timestamp, videoClockRate, now)`.
- `stream.go:1045` calls `s.rate.record(packet.ssrc, packet.sequence, packet.timestamp, now)`.

Inside `rateFeedback.record` (`internal/rfb/media/rtcp.go:345-373`):
```go
if !f.haveSample || f.sampleTimestamp-timestamp > 0x7ffffffe { // rtcp.go:366
    f.haveSample = true
    f.sampleTimestamp = timestamp                              // rtcp.go:368
    f.sampleArrival = arrival                                  // rtcp.go:369
    f.sampleReceived = f.received                              // rtcp.go:370
    f.delay.sample(timestamp, videoClockRate, elapsed.Seconds()*1000.0) // rtcp.go:371
}
```
And inside `rateFeedback.appendReport` (`internal/rfb/media/rtcp.go:379-435`):
- `sinceArrival := now.Sub(f.sampleArrival)/time.Millisecond` (`rtcp.go:412`)
- `owrd` packed into RCTL bytes `[26..27]` (`rtcp.go:416`)
- `burstLoss` extracted from `f.sequences` and packed into high 4 bits of `[28..29]` (`rtcp.go:423-432`)

**Two failure modes occur without Dual-Layer RCTL:**
1. **OWRD & jitter poisoning:** An RTX packet arrives ~1 RTT late (e.g. `15–80 ms`); an FEC-reconstructed packet waits for the RS block + `DefaultReorderGrace`/`DefaultFECWaitGrace` (`rtx.go:15-18`, `4–5 ms`). Passing its local `arrival` time into `f.delay.sample(...)` (`rtcp.go:371`) inflates `lag = (receive - firstReceive) - (send - firstSend)` (`internal/rfb/media/ratecontrol.go:79`). Single spikes > `owrdSpuriousLag` (`30 ms`, `ratecontrol.go:49,84`) are rejected, but smaller recovery delays (`5–29 ms`) enter `e.short = 0.9*e.short + 0.1*lag` (`ratecontrol.go:97`), falsely inflating `s.owrd` (`stream.go:1051-1052`), `effectiveKeyframeInterval` (`stream.go:590`), `videoPlayoutDelay`, and `audioOWRD` (`stream.go:578`). Sustained recovery bursts (`> owrdResetAfter = 30`, `ratecontrol.go:50,91`) wipe and reset the estimator. Meanwhile `receptionStats.record` (`rtcp.go:61-65`) inflates RFC 3550 `r.jitter`.
2. **Blind congestion vs panic backoff:**
   - Because `DedupWindow` delivers healed packets with intact RTP sequences, `window.record` (`rtcp.go:254-305`) closes every gap, so `burstLoss` (`rtcp.go:424`) reports `0`. During bufferbloat where RTX still barely saves packets, `avconferenced` can keep pushing bitrate higher while adding FEC overhead—causing a congestion collapse spiral.
   - Conversely, feeding raw pre-FEC random Wi-Fi loss straight into `burstLoss` defeats Plan A by causing Apple's rate controller to slash bitrate and emit unnecessary refreshes on losses that FEC healed invisibly.

#### Dual-Layer RCTL Design
Split `rateFeedback` (`rtcp.go:205-217`) and `receptionStats` (`rtcp.go:27-40`) cleanly into **logical sequence tracking** (all deduplicated packets) and **physical timing estimation** (original non-recovered packets only), plus a **bounded congestion advisory bridge**:

1. **Extend `receivedRTP` (`stream.go:957-960`):**
   ```go
   type receivedRTP struct {
       packet   rtpPacket
       bytes    int
       recovery RecoveryKind
   }
   ```
   Propagate `metas[index].Recovery` in `unprotectRTPRun` (`stream.go:963-980`).

2. **Timing-clean `receptionStats.recordWithRecovery` (`rtcp.go:42-67`):**
   - Always update `lastPacketAt`, `highestSequence`, and `received` (so RTCP Receiver Report cumulative loss & fraction lost reflect *true post-relay unrecovered loss*).
   - Update RFC 3550 `lastTransit` and `jitter` (`rtcp.go:61-65`) **only when `recovery == RecoveryOriginal`**.

3. **Timing-clean `rateFeedback.recordWithMeta` (`rtcp.go:345-373`):**
   - Always call `window.record(sequence, elapsed)` (`rtcp.go:349-364`) and increment `f.received++` (`rtcp.go:365`) for **all** deduplicated packets (original, FEC, RTX) so `burstLoss` reports *logical unrecovered loss* (and does not panic on healed random loss).
   - Guard lines `366-372` with `if recovery == RecoveryOriginal`:
     ```go
     if recovery == RecoveryOriginal && (!f.haveSample || f.sampleTimestamp-timestamp > 0x7ffffffe) {
         f.haveSample = true
         f.sampleTimestamp = timestamp
         f.sampleArrival = arrival
         f.sampleReceived = f.received
         f.delay.sample(timestamp, videoClockRate, elapsed.Seconds()*1000.0)
     }
     ```
   - **Edge case (all packets in a burst recovered):** `rateFeedbackStaleWindow` (`250 ms`, `rtcp.go:21,383`) prevents stale `sampleArrival` echoes (`rtcp.go:412`). Do **not** let FEC/RTX packets refresh `sampleArrival`—if zero original packets arrive for `> 250 ms`, pausing RCTL emission until the next original packet (or firing the congestion advisory below) is strictly safer than injecting fake latency.
   - **Keep `f.restart()` (`rtcp.go:375-377`)** clearing any pending congestion advisory alongside `rateLossWindow` and `owrdEstimator`.

4. **Physical Congestion Propagation (`appendReportWithAdvisory`, `rtcp.go:379-435`):**
   Add `advisory CongestionAdvisory` and `advisoryFloor uint32` to `rateFeedback`:
   - **Case A — Queuing spike (`CongestionState == 1`, Elevated):** Original packets *genuinely* experience elevated queue delay on the physical link, so clean `f.delay.value` (`rtcp.go:371,416`) rises naturally with zero distortion. Sender relay holds or trims `FECM` slightly (never ramps parity aggressively into a growing queue).
   - **Case B — Active congestion (`CongestionState == 2`, Active):** Triggered when receiver relay observes **both** rising physical queuing (`PhysicalOWRD` delta > `12 ms` and > `45 ms` absolute, aligning with `owrdRisingMinDelay` / `owrdRisingMinDelta` at `stream.go:44-45`) **or** `RawLossPermille` exceeding healthy FEC capacity (e.g., `> 80‰` with rising RTX retry rate) even if RTX temporarily hides packet gaps:
     - Sender relay **caps `FECM`** (e.g. `min(m, 2)` or backs off toward `m=1`) and sets `FlagCongestionECN` (`protocol.go:118`) so redundancy cannot amplify collapse.
     - Client `appendReportWithAdvisory` computes `effectiveBurst = max(logicalBurstLoss, advisoryBurstFloor)` where `advisoryBurstFloor` is capped at `1..3` (conservative nudge, honoring `singleIntervalBurstLossCap = 8` at `rtcp.go:24,429-431` and NOT triggering FIR spam). Because Apple's `VCVideoStreamRateAdaptation` interprets small sustained `RCTL` loss + rising clean `OWRD` as congestion, it lowers encoder bitrate smoothly until `PhysicalOWRD` stabilizes.
   - **Case C — Truly unrecovered loss (`logicalBurstLoss > 0`):** Passed straight through untouched (`rtcp.go:424-432`), preserving existing behavior.
   - **Mirror `stream.go:1049-1052`:** Only update `s.owrd`, `s.owrdUpdatedAt`, and `observeOWRDTrendLocked` when the batch contained at least one `RecoveryOriginal` packet (or `s.rate.delay.value` changed from an original sample).

---

### 2.3 MTU Safety & Per-Leg Policies (Video `VI` vs Audio `VO`)

#### Reconciling `relay.MaxPayloadSize` With Tunnel MTUs
Look closely at the existing constant in `internal/rfb/media/relay/protocol.go:41-47`:
```go
MaxPayloadSize = 1440
```
That fits **Ethernet IPv4 (1500 B)** only:
- Ethernet IPv4 (1500 B): `20 (IPv4) + 8 (UDP) + 20 (outer hdr) + 2 (OrigLen) + 2 (RS len prefix) + 1440 = 1492 B ≤ 1500 B`.
- **Gap to close:** Over **Ethernet IPv6 (1500 B)**, `40 + 8 + 24 + 1440 = 1512 B > 1500 B` (fragments/drops!). Over **Tailscale / WireGuard (1420 B MTU)**, outer parity overhead consumes `20+8+24 = 52 B` (IPv4) or `40+8+24 = 72 B` (IPv6).

| Path / Link Profile | Outer Path MTU | Overhead (IP + UDP + Relay Hdr + Parity Prefix) | Exact Safe Inner Ceiling | Recommended Operational Ceiling |
|---|---:|---:|---:|---:|
| LAN Ethernet (IPv4) | 1500 B | `20 + 8 + 20 + 4 = 52 B` | 1448 B | **1440 B** (`relay.MaxPayloadSize`) |
| LAN Ethernet (IPv6) | 1500 B | `40 + 8 + 20 + 4 = 72 B` | 1428 B | **1400 B** |
| Tailscale / WireGuard (IPv4) | 1420 B | `20 + 8 + 20 + 4 = 52 B` | 1368 B | **1360 B** |
| Tailscale / WireGuard (IPv6) | 1420 B | `40 + 8 + 20 + 4 = 72 B` | 1348 B | **1340 B** |
| Cellular / Restrictive WG (IPv6) | 1280 B | `40 + 8 + 20 + 4 = 72 B` | 1208 B | **1200 B** |

**Required runtime enforcement (both `oss-relayd` and `relayLegTransport`):**
1. Add `effectiveMaxPayload` returned in `BIND_ACK`, computed from outer interface/route MTU (and DF-bit `IP_DONTFRAG` / `IPV6_DONTFRAG` probe) minus outer IP/UDP + `ParityHeaderSize` (`22 B`, `protocol.go:39`) + `2 B` RS length prefix (`rs_fec.go:118`). Default to **`1360 B`** on `100.64.0.0/10` / `fd7a:115c:a1e0::/48` (Tailscale prefixes already defined in `internal/rfb/media/socket.go:25-26`) and **`1400 B`** on LAN until DF probe confirms higher.
2. **Never IP-fragment outer UDP.** On Darwin/macOS, set `IP_DONTFRAG` / `IPV6_DONTFRAG` on outer relay sockets. If an opaque inner Apple SRTP packet exceeds `effectiveMaxPayload`:
   - Send it as `TypeData` without RS-FEC inclusion (saving 4 B parity prefix: `1372 B` IPv4 / `1352 B` IPv6 on 1420 MTU), or if it even exceeds `pathMTU - IP - UDP - HeaderSize`, emit a rate-limited warning (matching `oversizedDropWarnInterval`, `stream.go:61,536-550`) and fall back cleanly or drop to prevent silent black-holing.
   - Note: Apple `avconferenced` SRTP packets are typically `900–1350 B` (`protocol.go:45`), so `1360 B` covers normal streams over Tailscale without fragmentation; the guard specifically protects against jumbo/unusual frames and `1280 B` cellular paths.
3. **Bitrate headroom in `OpenScreenSharing/Model/NetworkConfiguration.swift`:**
   - Current anchors: `NetworkQuality` (`:4-8`), `StreamBandMode` (`:10-16`), `proxyTunnelMaximumBitrateMbps = 15` (`:187`), `effectiveConfiguration(...)` (`:313-404`), `maximumBitrate` (`:448-464`), `chroma` (`:471-478`).
   - Add per-endpoint & default `RelayMode` (`.automatic` / `.enabled` / `.disabled`) following the exact `NSLock` + `UserDefaults` dictionary pattern of `StreamBandPreferences` (`:18-62`) and `LocalBitrateCapPreferences` (`:110-154`). **Store only non-secret mode/IDs in `UserDefaults`; store paired PSKs strictly in Keychain.**
   - When relay is active, reserve overhead headroom so `videoMaxBitrate * (1 + m/k) <= linkBudget` (e.g. if `adaptiveBitrateCapMbps` or `internetBandwidthMbps` is 15 Mbps and worst-case video FEC is `8+2` (+25%), cap Apple's offered `maximumBitrate` to ~12 Mbps; avoid applying the legacy `proxyTunnelMaximumBitrateMbps` penalty twice on LAN+relay direct subnets).
   - Keep `chroma == .yuv420` (`:471-478`) on Tailscale/Internet/single-band relay links to cut packet rate and reduce burst loss exposure.

#### Audio `VO` vs Video `VI` Leg Policies

| Dimension | Video Leg (`LegVideo1` / reserved `LegVideo2`) | Audio Leg (`LegAudio`) |
|---|---|---|
| Outer socket QoS | `NET_SERVICE_TYPE_VI` (`3`, `qos_darwin.go:6`) | `NET_SERVICE_TYPE_VO` (`4`, `qos_darwin.go:7`) |
| `SO_RCVBUF` / batch | `8 MiB` / `readBatchSize = 128` (`stream.go:19,58`) | `256 KiB` / `audioBatchSize = 8` (`stream.go:20,59`) |
| Outer socket isolation | Dedicated outer UDP port (`AC_VI`) | Dedicated outer UDP port (`AC_VO`) |
| Typical packet size / rate | `900–1350 B`, high burst per frame | `~100–300 B`, ~50 pps (20 ms AAC frames) |
| Primary loss recovery | **Dynamic Cauchy RS-FEC `k=8, m=0..4`** (`rs_fec.go:107-295`) + **1-RTT RTX** (`rtx.go:39-145`) | **Low-latency small-group policy** (selectable by RTT & loss):<br>• `RawLoss == 0`: `m=0` passthrough<br>• `RawLoss > 0` & `bw` ok: **1+1 duplication** (duplicate each `TypeData` with distinct `OuterSeq` or redundant flag, 0 ms recovery delay, tiny ~20–40 kbps cost)<br>• Alternative high-loss mode: **RS-FEC `4+1`..`4+2`** (max group wait ~60 ms only if acceptable; otherwise prefer 1+1 dup) |
| Partial-group flush trigger | `FlagFrameEnd` (RTP marker) OR group full (`k=8`) OR `12 ms` timer (`FlagPartialFlush`, `protocol.go:117`) | Immediate send for 1+1 dup; `k=4` or `10 ms` flush if using `4+1..4+2` |
| NACK / RTX policy | `ReorderGrace = 4 ms`, `FECWaitGrace = 5 ms`, `MaxGapAge = 220 ms`, `MaxRetries = 2` (`rtx.go:15-22`) | Fast NACK only if `RTT <= 35 ms` (`ReorderGrace = 2 ms`, `MaxGapAge = 60 ms`, `MaxRetries = 1`), because late audio past playout is useless |
| Congestion response | Trim `FECM` down + propagate `CongestionState=2` to Dual-Layer RCTL | **Exempt from video FEC throttling**; tiny bitrate (`~40 kbps`) should keep protection even when video backs off |
| SRTCP packets (`isRTCP`) | Sent as `TypeData` immediately (never held in FEC batch); excluded from bitrate accounting spikes | Sent as `TypeData` immediately; protected by 1+1 dup during active loss so `RR` heartbeats survive |

*Implementation note for 1+1 audio duplication:* Keep the existing `protocol.go` wire format unchanged by carrying duplicated audio in a second `TypeData` packet with the **same `OuterSeq`** (deduplicated transparently by `DedupWindow.TryAccept`, `dedup.go:34`, while updating physical raw-loss telemetry by tracking primary vs dup arrival) OR as a `TypeFECParity` with `k=1, m=1` (zero extra protocol change, though `TypeData` with same `OuterSeq` avoids the 4 B parity prefix!). Prefer same-`OuterSeq` duplicate `TypeData` for simplicity and zero overhead; verify `GapDetector.OnOriginalSeq` (`rtx.go:205`) ignores duplicate `seq` (it already does when `diff <= 0` and not in `missing`!).

---

### 2.4 Media Restarts, Live Switches & Display Reconfiguration

`oss-ios27` triggers media restarts through **three distinct paths**; `oss-relayd` must tear down and re-bind cleanly in all three with zero leaked FDs, zero stale sockets, and zero cross-generation races.

| Trigger in `oss-ios27` | Exact Repo Flow | What Changes | Required Relay Behavior |
|---|---|---|---|
| **1. Live bitrate cap / stream mode / band switch** | `Session.RestartHighPerformance` (`libsharing/media.go:346`) → `restartHighPerformance` (`libsharing/media_resilience_local.go:151`) → `runMediaRestartsWithStart` (`:190`) calls `client.StopMediaStream()` (`internal/rfb/mediastream.go:308`) → closes old `media.Stream` (`stream.go:692`) → `SetMediaStream(false)` → starts fresh `mediaSession` (`mediastream.go:153`) with incremented `s.mediaGeneration` (`media_resilience_local.go:106,203`) | New `SessionID`, higher `BindGen`, usually **new** `videoPort`/`audioPort` from a fresh `0x1c` subtype 1 reply | Old `UNBIND(oldSessionID, gen N)` closes local sockets & frees `RTXBuffer`/`GapDetector`/`DedupWindow`. New `BIND(newSessionID, gen N+1, newPorts)` binds fresh sockets. Delayed `UNBIND(gen N)` **cannot** affect `gen N+1` (fenced by `BindGen`!). |
| **2. Virtual display resize / HDR toggle** | `Client.SetVirtualDisplay` / `SetHDR` (`internal/rfb/virtualdisplay.go:32,48`) → `sendDisplayChangeForceLocked` (`:99-122`) sets `c.media.reconfiguring = true` and calls `s.ExpectRestart()` (`stream.go:474`) → `avconferenced` restarts sender → `screensharingd` re-announces `0x1c` subtype 1 `Ports` (`mediastream.go:360-416`). `Stream.handlePorts` (`stream.go:313-321`) accepts **identical** ports (calling `awaitPacketsLocked()`) and rejects moved ports. | Same `SessionID`, same `BindGen`, **same** `Ports` (or if moved, full teardown + renegotiation) | Treat `BIND` with identical `(sessionID, bindGen, ports)` as **idempotent**: refresh lease TTL, clear `RTXBuffer`/`GapDetector` stale sequences, reset `owrd` baseline flag, keep local sockets bound (avoiding `EADDRINUSE` during `avconferenced`'s `VTP_Close` race noted at `stream.go:660-665`!). On `moved ports`, `handlePorts` returns error → full teardown → `UNBIND` → fresh `SessionID`. |
| **3. Silent stream recovery / legacy fallback** | `evaluateVideoSilenceLocked` (`stream.go:1190-1210`) invokes `Config.Restart` (`mediastream.go:180-200`) → virtual display reconfigure OR `renegotiateMediaSession` (`mediastream.go:242-304`) with `Drain` (`stream.go:666-690`). | New `SessionID` / `BindGen` after `Drain` (`150–1000 ms`) | Honor `media.Stream.Drain` (`stream.go:666-690`) before tearing down the local leg when possible, OR let `oss-relayd` keep the old local socket in a `250 ms` drain state on `UNBIND(reason=drain)` (dropping outbound sends toward `avconferenced` cleanly without sending ICMP Port Unreachable that could disturb `VTP_Close`). |

**Stale-session & port-leak invariants in `oss-relayd`:**
1. **Per-device single-owner fencing:** Index active sessions by `sessionID` AND enforce a port-ownership map `localPort -> (deviceID, sessionID, bindGen)`. A newer `BIND` for the same `(deviceID, localPort)` with strictly higher `bindGen` atomically swaps/closes the prior session before returning `BIND_ACK`.
2. **Idempotent `UNBIND`:** `UNBIND(sessionID, bindGen)` only tears down if the stored session matches **both** `sessionID` and `stored.bindGen == bindGen`. Duplicate/late `UNBIND` returns `OK (no-op)`.
3. **Hard lease reaper:** Background tick every `1 s` reaps any session with no authenticated `HEARTBEAT` AND no valid inner packet flow for `10 s` (configurable), closing UDP FDs and zeroing ring buffer references so Go GC reclaims packet slabs immediately.
4. **Max concurrent sessions cap:** Default `2` active sessions per paired `deviceID` (`4` total across host), preventing runaway FD exhaustion if an iOS app crashes mid-session.
5. **Graceful shutdown (`SIGTERM`):** `oss-relayd` sends `UNBIND` notice on active control sockets (clients seamlessly fail over or keep direct fallback on next restart), closes all local/outer sockets within `2 s`.

---

## 3. Zero-Trust Security & macOS LaunchDaemon Deployment

### 3.1 Pairing, Key Storage & Control-Plane Cryptography

- **Pairing ceremony (one-time, local physical presence or authenticated SSH/Tailscale bootstrap):**
  1. On the Mac, `oss-relayd --pair` generates a one-time 6-digit pairing PIN + 32-byte random pairing secret (QR code or stdout, valid `5 minutes`, single-use).
  2. Client and daemon perform an ephemeral **X25519** key exchange authenticated by the pairing PIN (SPAKE2-like or HMAC confirmation), deriving a unique **256-bit per-device PSK** (`devicePSK`) + `keyID` (UUID).
  3. **No shared global password** — revoking one lost iPhone deletes only its `keyID` entry and immediately drops its active sessions.
- **Key storage:**
  - **iPhone (`oss-ios27`):** `devicePSK` stored in iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never synced to iCloud unless explicitly opted in, never written to `UserDefaults` or logs).
  - **Mac (`oss-relayd`):** `/Library/Application Support/OSSRelay/peers.json` owned by `root:wheel`, directory mode `0700`, file mode `0600` (optional macOS System Keychain storage in Productization). Reloaded atomically on `SIGHUP` or `oss-relayd --revoke <keyID>`.
- **Control channel framing & key derivation:**
  - Derive domain-separated subkeys via `HKDF-SHA256(devicePSK, salt=clientNonce||serverNonce)`:
    - `ctrlMACKey` (32 B): HMAC-SHA256 authentication on every control message.
    - `ctrlEncKey` (32 B): optional ChaCha20-Poly1305 envelope if ever traversing untrusted networks (recommended by default for zero metadata leakage of port numbers).
  - Canonical HMAC input: `version || msgType || keyID || sessionID || bindGen || ctrlSeq || timestampNS || bodyLen || body`.
  - Compare MAC with `hmac.Equal` (constant-time). Zero `devicePSK` bytes in memory on revoke/exit.

### 3.2 Anti-Replay & Binding Restrictions

1. **Control-plane anti-replay:**
   - Fresh 32-byte `clientNonce` + `serverNonce` on every `HELLO`/`AUTH`.
   - Strictly monotonic 64-bit `ctrlSeq` per authenticated control session.
   - `timestampNS` skew check: reject messages outside `±30 s` of host UTC clock.
   - Cache last `1024` seen `nonce` digests across `60 s` to defeat cross-connection replays.
2. **Data-plane anti-replay & spoofing defense:**
   - Every outer datagram must match an active `SessionID` and the paired client's pinned source IP:port (updated only via authenticated `REBIND` on Wi-Fi↔cellular roaming, or optional 8-byte truncated `HMAC-SHA256` trailer per packet using HKDF `dataMACKey` when `requireDataAuth=true` on untrusted public networks).
   - `DedupWindow` (`internal/rfb/media/relay/dedup.go:10-76`) enforces a strict `4096`-packet sliding bitmap replay filter over 32-bit `OuterSeq`, matching `srtp.go:19,97-115` (`replayWindowSize = 4096`).
   - Inner SRTP/SRTCP remains fully verified by Apple's HMAC-SHA1-80 + replay protection (`srtp.go:168-281`).
3. **Strict Same-Host Binding & Anti-SSRF Restrictions (mandatory):**
   - `oss-relayd` **refuses** any target IP other than the local Mac host (`127.0.0.1`, `127.0.0.2`, or an IP assigned to a local non-loopback interface matching the RFB host). It can **never** act as an open UDP forwarder or amplification reflector to third-party hosts.
   - Reject destination ports `< 1024`, the relay's own control/data listener ports, and well-known local service ports (`5353` mDNS, `53` DNS, `123` NTP).
   - **Process-ownership check (root LaunchDaemon privilege advantage):** Before returning `BIND_ACK`, verify via libproc / `lsof`-equivalent kernel socket table that the requested UDP port is bound by `screensharingd`, `ScreensharingAgent`, or `avconferenced` (with a fallback allowlist flag `--skip-proc-check` solely for Phase 0 synthetic probe tests). This prevents a compromised paired device from bouncing UDP traffic to arbitrary local services.
   - **Listener interface scoping:** Bind control and outer UDP listeners by default to private LAN + Tailscale CIDRs (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`, `fd7a:115c:a1e0::/48`) rather than unfiltered `0.0.0.0` on public Wi-Fi. Enforce per-peer rate limits (`max 20 ctrl req/s`, `max 2 concurrent sessions`, `max 3 legs/session`).

### 3.3 Why a `LaunchAgent` Fails (Must Use `LaunchDaemon`)

| Requirement | `LaunchAgent` (`~/Library/LaunchAgents`) | `LaunchDaemon` (`/Library/LaunchDaemons`) |
|---|---|---|
| Runs at **LoginWindow** (boot before user login, FileVault unlock) | **FAIL** — requires an active user `Aqua` GUI session | **PASS** — runs in `system` launchd domain before login |
| Survives **screen lock / logout / Fast User Switching** | **FAIL** — killed on logout; suspended or isolated across user switches | **PASS** — persistent across all GUI sessions (matches `screensharingd`) |
| Protects `/Library/Application Support/OSSRelay/peers.json` (`0600`) | Weak — user-writable / user-readable | **PASS** — `root:wheel` `0600`, tamper-resistant |
| Darwin `SO_REUSEPORT` UID matching & `proc_pidinfo` check vs `avconferenced`/`screensharingd` | **FAIL** — user UID cannot inspect system daemon sockets or share root-owned `SO_REUSEPORT` ports | **PASS** — matches system domain (see least-privilege note below) |
| Headless Mac mini / Mac Studio operation | **FAIL** — no logged-in session guarantees downtime | **PASS** — always reachable |

> **Least-privilege note:** If Phase 0 confirms that binding a distinct IP (`127.0.0.2` / LAN alias) avoids `SO_REUSEPORT` UID matching with `avconferenced`, consider dropping privileges after startup socket checks or running a dedicated `_ossrelay` service user (`UserName` = `_ossrelay`) with only the peer file readable by `_ossrelay`. Until Phase 0 confirms that, keep `root` solely because `proc_pidinfo` inspection and Darwin same-port `SO_REUSEPORT` rules require matching UID (`optAppleAgent` in `cmd/oss-relay-probe/main.go:509`).

### 3.4 Ready-to-Use `/Library/LaunchDaemons/com.oss.relay.plist`

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.oss.relay</string>

    <key>ProgramArguments</key>
    <array>
        <string>/usr/local/libexec/oss-relayd</string>
        <string>--config</string>
        <string>/Library/Application Support/OSSRelay/config.json</string>
        <string>--peers</string>
        <string>/Library/Application Support/OSSRelay/peers.json</string>
        <string>--control-listen</string>
        <string>:5910</string>
        <string>--video-listen</string>
        <string>:5911</string>
        <string>--audio-listen</string>
        <string>:5912</string>
        <string>--allow-private-and-tailscale</string>
    </array>

    <key>RunAtLoad</key>
    <true/>

    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
        <key>Crashed</key>
        <true/>
    </dict>

    <key>ThrottleInterval</key>
    <integer>5</integer>

    <key>ExitTimeOut</key>
    <integer>5</integer>

    <!-- Prevent App Nap / E-core throttling for low-jitter real-time UDP forwarding -->
    <key>ProcessType</key>
    <string>Interactive</string>

    <key>Nice</key>
    <integer>-10</integer>

    <key>WorkingDirectory</key>
    <string>/Library/Application Support/OSSRelay</string>

    <key>Umask</key>
    <integer>63</integer> <!-- 0077 octal -->

    <key>SoftResourceLimits</key>
    <dict>
        <key>NumberOfFiles</key>
        <integer>4096</integer>
    </dict>
    <key>HardResourceLimits</key>
    <dict>
        <key>NumberOfFiles</key>
        <integer>8192</integer>
    </dict>

    <key>StandardOutPath</key>
    <string>/var/log/oss-relay/stdout.log</string>
    <key>StandardErrorPath</key>
    <string>/var/log/oss-relay/stderr.log</string>

    <key>EnvironmentVariables</key>
    <dict>
        <key>GOMAXPROCS</key>
        <string>2</string>
    </dict>
</dict>
</plist>
```

> **Note:** Check `Umask` = decimal `63` (`0077` octal). Adjust `GOMAXPROCS` only if profiling shows contention; `2` keeps scheduling latency tight on Apple Silicon P-cores. Also ensure `/etc/newsyslog.d/oss-relay.conf` rotates `/var/log/oss-relay/*.log` (e.g., `10 MB`, keep `5`).

### 3.5 Install, Verify & Uninstall Commands

#### Install
```bash
# 1. Build signed binary (arm64; or universal lipo binary)
CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build -trimpath -o /tmp/oss-relayd ./cmd/oss-relayd

# 2. Install binary, config directory, log directory
sudo install -d -o root -g wheel -m 0755 /usr/local/libexec
sudo install -o root -g wheel -m 0755 /tmp/oss-relayd /usr/local/libexec/oss-relayd
sudo install -d -o root -g wheel -m 0700 "/Library/Application Support/OSSRelay"
sudo install -d -o root -g wheel -m 0750 /var/log/oss-relay

# 3. Initialize empty peer store & default config (mode 0600)
sudo sh -c '[ -f "/Library/Application Support/OSSRelay/peers.json" ] || printf "{\"peers\":[]}\n" > "/Library/Application Support/OSSRelay/peers.json"'
sudo chmod 0600 "/Library/Application Support/OSSRelay/peers.json"
sudo chown root:wheel "/Library/Application Support/OSSRelay/peers.json"

# 4. Install LaunchDaemon plist & validate syntax
sudo install -o root -g wheel -m 0644 com.oss.relay.plist /Library/LaunchDaemons/com.oss.relay.plist
plutil -lint /Library/LaunchDaemons/com.oss.relay.plist

# 5. Bootstrap into system domain (persists across reboot/logout/LoginWindow)
sudo launchctl bootout system/com.oss.relay 2>/dev/null || true
sudo launchctl bootstrap system /Library/LaunchDaemons/com.oss.relay.plist
sudo launchctl enable system/com.oss.relay

# 6. Optional: allow through macOS Application Firewall (if enabled)
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add /usr/local/libexec/oss-relayd
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp /usr/local/libexec/oss-relayd

# 7. Verify daemon is live and pair first iPhone
sudo launchctl print system/com.oss.relay | grep -E "state|pid|last exit"
sudo /usr/local/libexec/oss-relayd --peers "/Library/Application Support/OSSRelay/peers.json" --pair
```

#### Uninstall
```bash
sudo launchctl bootout system/com.oss.relay 2>/dev/null || true
sudo launchctl disable system/com.oss.relay 2>/dev/null || true
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --remove /usr/local/libexec/oss-relayd 2>/dev/null || true
sudo rm -f /Library/LaunchDaemons/com.oss.relay.plist
sudo rm -f /usr/local/libexec/oss-relayd
# Optional: remove pairing keys and logs (skip if upgrading/reinstalling)
sudo rm -rf "/Library/Application Support/OSSRelay"
sudo rm -rf /var/log/oss-relay
```

#### Recommended macOS Tuning Check
Check `kern.ipc.maxsockbuf` (ideally `>= 8388608` to match `videoReceiveBuffer = 8 << 20` at `internal/rfb/media/stream.go:19`; note `setReadBufferBestEffort` at `socket.go:205-213` gracefully halves down if capped lower) and verify `net.inet.udp.maxdgram` covers `>= 1500 B`.

---

## 4. Phased Rollout Checklist & Explicit Pass/Fail Gates

### Phase 0: Same-Host Darwin Socket & Feasibility Probe
**Deliverable:** Run `cmd/oss-relay-probe` against target macOS versions (logged-in session **and** LoginWindow).
```bash
go run ./cmd/oss-relay-probe -port 5900
```
| Gate | Pass Criteria | Fail Action |
|---|---|---|
| **P0-1: Local UDP interception** | At least one binding strategy in Check 2 (`127.0.0.2`, LAN alias, or `SO_REUSEADDR`/`SO_REUSEPORT` matching `optAppleAgent`) receives packets bidirectionally from `avconferenced` with **zero self-loop and zero packet stealing**. | Investigate `pf` `rdr`/loopback alias (`ifconfig lo0 alias 127.0.0.2`) or reconsider relay placement (router/bridge host). |
| **P0-2: Dual-leg isolation** | Video and Audio ports bind independently without `EADDRINUSE` and keep distinct `VI`/`VO` `SO_NET_SERVICE_TYPE` values. | Document required fallback port/IP pairing rule. |
| **P0-3: LoginWindow reachability** | Probe succeeds against `screensharingd` before user GUI login (cold boot / post-logout). | Verify `LaunchDaemon` root domain and socket UID rules. |
| **P0-4: MTU & sysctl baseline** | `net.inet.udp.maxdgram >= 1500`, `kern.ipc.maxsockbuf` recorded, DF-bit MTU measured on LAN (`1500`) and Tailscale (`1420`). | Lock runtime `effectiveMaxPayload` table to measured values. |

---

### Phase 1: MVP Passthrough Relay + Control Plane (`m=0`, No FEC/RTX)
**Deliverables:**
- `legTransport` interface in `internal/rfb/media/transport.go` + `directLegTransport` + `relayLegTransport` (passthrough mode).
- `cmd/oss-relayd` LaunchDaemon with PSK/HKDF/HMAC-SHA256 control plane, `BIND`/`BIND_ACK`/`HEARTBEAT`/`UNBIND`, anti-replay, same-host port verification, and `com.oss.relay.plist`.
- Fallback to `directLegTransport` when relay is unreachable or disabled.

| Gate | Pass Criteria | Fail Action |
|---|---|---|
| **P1-1: Zero-credential audit** | Code inspection + runtime debug logs + packet capture confirm `oss-relayd` never touches RFB TCP/5900, 46-byte SRTP keys, or plaintext RTP/RTCP. | Block Phase 2 until leak removed. |
| **P1-2: Latency overhead (LAN)** | p50 added one-way latency `<= 0.5 ms`, p99 `<= 1.0 ms` vs direct UDP baseline. | Profile syscall batching (`recvmsg_x`/`sendmsg_x` or socket buffer sizing). |
| **P1-3: Fallback reliability** | Stopping `oss-relayd` mid-connect falls back to direct UDP in `<= 500 ms` with working video+audio; killing `oss-relayd` mid-stream triggers clean reconnect/fallback with zero app hang. | Fix `BIND` timeout / deadline cancellation. |
| **P1-4: Restart & leak soak** | 10× live bitrate cap switches + 10× band switches + 10× virtual display resizes + 5× HDR toggles: **0** leaked UDP FDs (`lsof -p $(pgrep oss-relayd)` returns to baseline), **0** stale sessions after `12 s`, **0** `avconferenced` crashes (`VTP_Close` regression check). | Fix `BindGen` fencing / `Drain` handling before enabling FEC. |
| **P1-5: LoginWindow & logout** | Cold-boot Mac to LoginWindow → connect from iPhone via relay → unlock desktop → log out → reconnect: passes without manual SSH. | Fix `LaunchDaemon` plist / permissions. |
| **P1-6: Existing unit tests** | `go test ./internal/rfb/... ./libsharing/...` passes 100% with direct UDP path unchanged. | Fix regression in `Stream` refactor. |

---

### Phase 2: Full Resilience Engine (RS-FEC + RTX + Dual-Layer RCTL + Audio Policy)
**Deliverables:**
- Wire `internal/rfb/media/relay/{rs_fec,rtx,dedup}.go` into `oss-relayd` SenderRelay and `relayLegTransport` ReceiverRelay.
- Implement Dual-Layer RCTL (`recordWithRecovery`, `recordWithMeta`, `appendReportWithAdvisory`) in `internal/rfb/media/rtcp.go` and `stream.go`.
- Implement dynamic `effectiveMaxPayload` (`1360 B` Tailscale / `1400 B` LAN IPv6 / `1440 B` LAN IPv4) with DF bit set.
- Implement separate `AC_VI` video socket (RS-FEC `8+0..8+4` + 1-RTT RTX) and `AC_VO` audio socket (1+1 dup / `4+1..4+2`).
- Test matrix using macOS `dnctl` / `pfctl` (or Linux `tc netem` on a middlebox) across LAN and Tailscale.

| Gate | Scenario | Pass Criteria |
|---|---|---|
| **P2-1: Clean link overhead** | 0% loss, 15–35 Mbps | Dynamic FEC settles to `m=0`; wire bandwidth overhead `<= 1.6%` (`20 B` outer hdr per `~1250 B` pkt); CPU `< 5%` of 1 core on Apple Silicon. |
| **P2-2: Random Wi-Fi loss** | 2% random loss, 10 ms RTT, 1500 MTU | FEC recovers `>= 95%` of lost packets before NACK; `0` spurious FIR storms; clean `s.owrd` drift `<= 2 ms` vs 0% loss baseline. |
| **P2-3: Tailscale burst loss** | 5% loss, burst length 3, 35 ms RTT, **1420 MTU** | Combined FEC+RTX recovers `>= 99%` of video packets; **0** IP-fragmented packets (`DF=1` capture check); keyframe requests reduced `>= 5×` vs direct UDP. |
| **P2-4: OWRD isolation proof** | Inject artificial 40 ms RTX recovery delay on 3% of packets with zero queue buildup | Unit + integration test proves `f.delay.value` (`rtcp.go:371`) and `s.owrd` stay flat (`< 1 ms` change) and `receptionStats.jitter` is unaffected. |
| **P2-5: Congestion backoff** | Throttle link bandwidth below target bitrate (e.g. 20 Mbps → 8 Mbps) | `CongestionState == 2` fires within `<= 300 ms`; `FECM` caps at `<= 2`; `avconferenced` backs off smoothly without bufferbloat spike `> 120 ms` or collapse spiral. |
| **P2-6: Audio VO continuity** | 5% random loss + competing 25 Mbps video flood | Audio reports `< 1` unrecovered loss per `10 s` (1+1 dup active); video congestion backoff does **not** disable audio protection. |

---

### Productization
**Deliverables & Gates:**
1. **Installer & Signing:** Developer ID-signed + notarized `.pkg` (or companion macOS menu-bar utility) installing `/usr/local/libexec/oss-relayd`, `com.oss.relay.plist`, `newsyslog` rotation, and an uninstaller script.
2. **One-Tap Pairing UX:** QR code / 6-digit PIN X25519 pairing storing `devicePSK` in iOS Keychain and Mac `peers.json` (`0600`) with one-click device revocation UI.
3. **Auto-Discovery & Config UI:** Optional Bonjour `_ossrelay._tcp` advertisement on LAN + default `:5910` probe on RFB host IP / Tailscale IP; `NetworkConfiguration.swift` exposes `Auto / Relay / Direct` per computer and default, with automatic FEC headroom reservation on `maximumBitrate`.
4. **Observability Overlay:** Surface live HUD stats in iOS app (`Relay: Active (Tailscale, MTU 1360)`, `FEC 8+2`, `Raw 3.2% → Unrec 0.0%`, `FEC hits / RTX hits`, `Clean OWRD vs Physical OWRD`).
5. **Security & Fuzzing Gate:** Run Go fuzz targets (`go test -fuzz`) on `relay.ParsePacket`, `ParseNACKPayload`, `ParseTelemetryPayload`, `RSCodec.DecodeGroup`, and the control-plane parser for `>= 10M` executions each with zero panics or unbounded allocations; confirm `peer` file permission audit and rate limits under flood test.
6. **Upgrade & Rollback Gate:** In-place upgrade replaces binary + `launchctl kickstart -k system/com.oss.relay` while preserving `peers.json`; failed health check auto-reverts to previous binary and clients degrade gracefully to direct UDP.
