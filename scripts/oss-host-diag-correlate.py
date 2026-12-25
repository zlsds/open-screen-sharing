#!/usr/bin/env python3
"""Read-only correlator between OpenScreenSharing client stall JSONL and
minimal allowlisted host screensharingd/ScreensharingAgent performance logs.

Strict privacy guarantees:
- Never starts a listener, port, or daemon.
- Never emits desktop contents, window titles, running app names, clipboard
  contents, credentials, tokens, raw IPs, usernames, or raw eventMessage text.
- Only allows process == "screensharingd" OR process == "ScreensharingAgent".
- Drops any log line containing sensitive keys (e.g. windowTitle, windowOwner,
  pasteboard, password, token, authorization, cookie, credential).
- Marks every unobserved metric explicitly as "no_data".
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import subprocess
import sys
import tempfile
from collections import Counter
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable, Optional

NO_DATA = "no_data"
ALLOWED_PROCESSES = frozenset({"screensharingd", "ScreensharingAgent"})
HOST_LOG_PREDICATE = 'process == "screensharingd" OR process == "ScreensharingAgent"'

SENSITIVE_MESSAGE_FRAGMENTS = (
    "windowtitle",
    "windowowner",
    "clipboard",
    "pasteboard",
    "password",
    "passwd",
    "pwd=",
    "secret",
    "token",
    "authorization",
    "bearer ",
    "api_key",
    "apikey",
    "api-key",
    "cookie",
    "set-cookie",
    "credential",
    "processid=",
    "data:image/",
    "plaintext",
)

SAFE_SSH_TARGET_RE = re.compile(r"^[A-Za-z0-9._@-]+$")
IPV4_RE = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b")
IPV6_RE = re.compile(r"\b(?:[0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}\b")
CODEC_DIM_RE = re.compile(r"codecType:\s*([A-Z0-9]+).*?(\d+)\s*x\s*(\d+)")
FOURCC_RE = re.compile(r"codec(?:Type)?\s+([A-Za-z0-9]{4})\b")
FPS_SUPPORT_RE = re.compile(r"both viewer and server support\s+(\d+)\s*FPS", re.IGNORECASE)
ENCODER_FPS_RE = re.compile(r"encoder support 60FPS\s+(\d+)\s+videoConfig\.framerate\s+(\d+)", re.IGNORECASE)
TX_MAX_BITRATE_RE = re.compile(r"txMaxBitrate\s*=\s*(\d+)")
RTCP_PACKETS_RE = re.compile(r"didReceiveRTCPPackets:\s*(\d+)\s+packets")
RECONFIG_FLAGS_RE = re.compile(r"display reconfigure\s+(\d+)\s+flags\s+(0x[0-9a-fA-F]+)")
DISPLAY_DIM_RE = re.compile(r"width=(\d+)\s+height=(\d+)")
DISPLAY_POWER_RE = re.compile(r"\[\s*Display:Power\s*\]\s*Event:\s*([A-Za-z0-9_.:-]+)")
VIRTUAL_DISPLAY_COUNT_RE = re.compile(r"virtualDisplayCount\s+(\d+)")
LOSSLESS_CODEC_RE = re.compile(r"lossless codec\s+(\d+)")
CONSOLE_STATE_RE = re.compile(r"SSAgentOnConsole\s+(\d+)")
READ_ERROR_RE = re.compile(r"read error\s+(\d+)")
LOCK_PID_RE = re.compile(r"lock screen pid\s+(\d+)")
DISPLAY_MODE_RE = re.compile(r"Mode\s+(\d+),\s*\((\d+(?:\.\d+)?)\s*x\s*(\d+(?:\.\d+)?)\).*?Depth\s+(\d+)\s*BPP")

EXPECTED_CLIENT_METRICS = (
    "hostID",
    "protocol",
    "networkPath",
    "codec",
    "resolution",
    "readyFPS",
    "fps",
    "expectedIntervalMs",
    "activeMaxExcessStallMs",
    "activeMaxStallMs",
    "droppedFrames",
    "receivedFrames",
    "presentedFrames",
    "bitsPerSecond",
    "rttMs",
    "networkMs",
    "remoteMs",
    "deviceMs",
    "loss",
)

EXPECTED_HOST_CATEGORIES = (
    "connect_lifecycle",
    "display_power",
    "codec_encoder",
    "stream_lifecycle",
    "hid_drop",
    "lock_state",
)


def parse_timestamp(value: Any) -> Optional[dt.datetime]:
    """Parse ISO-8601 or macOS `log show` timestamp strings into UTC-aware datetimes."""
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text:
        return None
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    # Handle macOS `log show` format: "2026-12-25 22:56:48.858663+0800"
    if len(text) >= 5 and (text[-5] in "+-") and text[-4:].isdigit() and ":" not in text[-5:]:
        text = text[:-2] + ":" + text[-2:]
    try:
        parsed = dt.datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


def format_utc(ts: Optional[dt.datetime]) -> Optional[str]:
    if ts is None:
        return None
    return ts.astimezone(dt.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def format_log_show_arg(ts: dt.datetime) -> str:
    return ts.astimezone(dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S+0000")


def redact_host_id(value: Any) -> Optional[str]:
    if not isinstance(value, str):
        return None
    text = value.strip().lower()
    if not text or text == NO_DATA:
        return None
    if re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", text):
        return text
    if re.fullmatch(r"host-[0-9a-f]{1,32}", text):
        return text
    return None


def safe_number(value: Any) -> Optional[float]:
    if isinstance(value, bool) or value is None:
        return None
    if isinstance(value, str):
        stripped = value.strip()
        if not stripped:
            return None
        try:
            value = float(stripped)
        except ValueError:
            return None
    if isinstance(value, (int, float)):
        if value != value or value in (float("inf"), float("-inf")):
            return None
        return float(value)
    return None


def safe_int(value: Any) -> Optional[int]:
    num = safe_number(value)
    if num is None:
        return None
    return int(round(num))


def extract_process_name(record: dict[str, Any]) -> str:
    path = record.get("processImagePath") or record.get("process") or ""
    if not isinstance(path, str):
        return ""
    return path.rsplit("/", 1)[-1].strip()


def classify_and_redact_host_event(record: dict[str, Any]) -> Optional[dict[str, Any]]:
    """Return a strictly allowlisted, redacted host event dict or None if dropped."""
    process = extract_process_name(record)
    if process not in ALLOWED_PROCESSES:
        return None

    timestamp = parse_timestamp(record.get("timestamp"))
    if timestamp is None:
        return None

    message = record.get("eventMessage")
    format_str = record.get("formatString")
    msg_text = message if isinstance(message, str) else ""
    fmt_text = format_str if isinstance(format_str, str) else ""
    combined = f"{fmt_text}\n{msg_text}"
    lowered = combined.lower()

    # Hard privacy drop before any matching.
    if any(fragment in lowered for fragment in SENSITIVE_MESSAGE_FRAGMENTS):
        return None

    category: Optional[str] = None
    event_name: Optional[str] = None
    fields: dict[str, Any] = {}

    if process == "screensharingd":
        if "new viewer connection" in lowered:
            category, event_name = "connect_lifecycle", "viewer_connected"
        elif "writeserverprotocolversion" in lowered:
            category, event_name = "connect_lifecycle", "server_protocol_version_written"
        elif "closing connection" in lowered:
            category, event_name = "connect_lifecycle", "viewer_closing"
        elif "reached eof" in lowered:
            category, event_name = "connect_lifecycle", "viewer_eof"
        elif "read error" in lowered:
            category, event_name = "connect_lifecycle", "viewer_read_error"
            match = READ_ERROR_RE.search(msg_text)
            if match:
                fields["errno"] = int(match.group(1))
        elif "ssagentonconsole" in lowered:
            category, event_name = "connect_lifecycle", "agent_console_state"
            match = CONSOLE_STATE_RE.search(msg_text)
            if match:
                fields["onConsole"] = int(match.group(1))
        elif "virtualdisplaycount" in lowered:
            category, event_name = "display_power", "virtual_display_count"
            match = VIRTUAL_DISPLAY_COUNT_RE.search(msg_text)
            if match:
                fields["virtualDisplayCount"] = int(match.group(1))
        elif "lossless codec" in lowered:
            category, event_name = "codec_encoder", "lossless_codec_state"
            match = LOSSLESS_CODEC_RE.search(msg_text)
            if match:
                fields["losslessCodec"] = int(match.group(1))
        elif "sendresolutionchargetoviewer" in lowered:
            category, event_name = "display_power", "resolution_change_sent"
    else:  # ScreensharingAgent
        if "[ display:power" in lowered:
            category, event_name = "display_power", "power_event"
            match = DISPLAY_POWER_RE.search(msg_text)
            fields["powerEvent"] = match.group(1) if match else NO_DATA
        elif "displayreconfigurenotificationhandler" in lowered:
            category, event_name = "display_power", "display_reconfigure_handler"
        elif "kcgsdisplaywillreconfigure" in lowered:
            category, event_name = "display_power", "display_will_reconfigure"
        elif "kcgsdisplaydidreconfigure" in lowered:
            category, event_name = "display_power", "display_did_reconfigure"
        elif "kcgsdisplayreconfigurehappened" in lowered:
            category, event_name = "display_power", "display_reconfigured"
        elif "display reconfigure" in lowered:
            match = RECONFIG_FLAGS_RE.search(msg_text)
            if match:
                category, event_name = "display_power", "display_reconfigure_flags"
                fields["displayIndex"] = int(match.group(1))
                fields["flags"] = match.group(2)
        elif "device is virtual display" in lowered:
            category, event_name = "display_power", "virtual_display_active"
        elif "appleavd: info:" in lowered and "codectype" in lowered:
            category, event_name = "codec_encoder", "avd_codec_session"
            dim_match = CODEC_DIM_RE.search(msg_text)
            if dim_match:
                fields["codec"] = dim_match.group(1)
                fields["width"] = int(dim_match.group(2))
                fields["height"] = int(dim_match.group(3))
            else:
                fc_match = FOURCC_RE.search(msg_text)
                if fc_match:
                    fields["codec"] = fc_match.group(1)
        elif "new compression session" in lowered and "vt-cs" in lowered:
            category, event_name = "codec_encoder", "vt_compression_session"
            fc_match = FOURCC_RE.search(msg_text)
            if fc_match:
                fields["codec"] = fc_match.group(1)
        elif "both viewer and server support" in lowered and "fps" in lowered:
            category, event_name = "codec_encoder", "negotiated_fps_capability"
            match = FPS_SUPPORT_RE.search(msg_text)
            if match:
                fields["supportedFPS"] = int(match.group(1))
        elif "encoder support 60fps" in lowered:
            category, event_name = "codec_encoder", "encoder_fps_config"
            match = ENCODER_FPS_RE.search(msg_text)
            if match:
                fields["supports60FPS"] = bool(int(match.group(1)))
                fields["configuredFPS"] = int(match.group(2))
        elif "txmaxbitrate" in lowered:
            category, event_name = "codec_encoder", "tx_max_bitrate"
            match = TX_MAX_BITRATE_RE.search(msg_text)
            if match:
                fields["txMaxBitrateBps"] = int(match.group(1))
        elif "avcvideostream-init" in lowered:
            category, event_name = "stream_lifecycle", "video_stream_init"
        elif "avcvideostream-configure" in lowered:
            category, event_name = "stream_lifecycle", "video_stream_configure"
        elif "avcvideostream-stop" in lowered or "avcvideostream-didstop" in lowered:
            category, event_name = "stream_lifecycle", "video_stream_stop"
        elif "avcaudiostream-init" in lowered:
            category, event_name = "stream_lifecycle", "audio_stream_init"
        elif "avcaudiostream-stop" in lowered:
            category, event_name = "stream_lifecycle", "audio_stream_stop"
        elif "api_vcmediastream_startconference" in lowered:
            category, event_name = "stream_lifecycle", "stream_start"
        elif "didreceivertcppackets" in lowered:
            category, event_name = "stream_lifecycle", "rtcp_packets"
            match = RTCP_PACKETS_RE.search(msg_text)
            if match:
                fields["rtcpPackets"] = int(match.group(1))
        elif "no virtual service; dropping events" in lowered:
            category, event_name = "hid_drop", "virtual_hid_dropped"
        elif "lock screen pid" in lowered:
            category, event_name = "lock_state", "lock_screen_active"
            match = LOCK_PID_RE.search(msg_text)
            if match:
                fields["present"] = int(match.group(1)) > 0
        elif "displayid=" in lowered and "width=" in lowered and "height=" in lowered:
            dim_match = DISPLAY_DIM_RE.search(msg_text)
            if dim_match:
                category, event_name = "display_power", "display_dimensions"
                fields["width"] = int(dim_match.group(1))
                fields["height"] = int(dim_match.group(2))
        elif "bpp" in lowered and "mode " in lowered:
            mode_match = DISPLAY_MODE_RE.search(msg_text)
            if mode_match:
                category, event_name = "display_power", "display_mode"
                fields["mode"] = int(mode_match.group(1))
                fields["width"] = float(mode_match.group(2))
                fields["height"] = float(mode_match.group(3))
                fields["depthBpp"] = int(mode_match.group(4))

    if category is None or event_name is None:
        return None

    # Belt-and-suspenders check: ensure no field value leaks IPs or sensitive text.
    sanitized_fields: dict[str, Any] = {}
    for k, v in fields.items():
        if isinstance(v, str):
            v = IPV4_RE.sub("<redacted-ip>", v)
            v = IPV6_RE.sub("<redacted-ip>", v)
            sanitized_fields[k] = v[:64]
        else:
            sanitized_fields[k] = v

    return {
        "timestamp": format_utc(timestamp),
        "_dt": timestamp,
        "process": process,
        "category": category,
        "event": event_name,
        "fields": sanitized_fields,
    }


@dataclass
class ClientSessionSummary:
    session_id: Optional[str] = None
    host_id: Optional[str] = None
    start_time: Optional[dt.datetime] = None
    end_time: Optional[dt.datetime] = None
    stall_samples: list[dict[str, Any]] = field(default_factory=list)
    freeze_events: list[dict[str, Any]] = field(default_factory=list)
    phase_events: list[dict[str, Any]] = field(default_factory=list)


def load_client_jsonl(path: Path, session_id_filter: Optional[str] = None) -> ClientSessionSummary:
    summary = ClientSessionSummary(session_id=session_id_filter)
    timestamps: list[dt.datetime] = []

    with path.open("r", encoding="utf-8", errors="replace") as handle:
        for raw_line in handle:
            line = raw_line.strip()
            if not line or not line.startswith("{"):
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(obj, dict):
                continue

            kind = obj.get("kind")
            if kind == "stall_sample":
                sid = obj.get("sessionID") if isinstance(obj.get("sessionID"), str) else None
                if session_id_filter and sid != session_id_filter:
                    continue
                if summary.session_id is None and sid:
                    summary.session_id = sid
                hid = redact_host_id(obj.get("hostID"))
                if summary.host_id is None and hid:
                    summary.host_id = hid
                ts = parse_timestamp(obj.get("timestamp"))
                started = parse_timestamp(obj.get("startedAt"))
                if started:
                    timestamps.append(started)
                if ts:
                    timestamps.append(ts)
                summary.stall_samples.append(obj)
                embedded_freezes = obj.get("longFreezeEvents")
                if isinstance(embedded_freezes, list):
                    for fe in embedded_freezes:
                        if isinstance(fe, dict):
                            summary.freeze_events.append(
                                {
                                    "source": "stall_sample",
                                    "timestamp": fe.get("timestamp") or obj.get("timestamp"),
                                    "monotonicMs": safe_int(fe.get("monotonicMs")),
                                    "excessStallMs": safe_number(fe.get("excessStallMs")),
                                    "presentDeltaMs": safe_number(fe.get("presentDeltaMs")),
                                    "captureDeltaMs": safe_number(fe.get("captureDeltaMs")),
                                    "thresholdMs": safe_number(fe.get("thresholdMs")),
                                    "queuedBacklog": bool(fe.get("queuedBacklog", False)),
                                }
                            )
            elif kind == "event":
                cat = obj.get("category")
                evt = obj.get("event")
                fields = obj.get("fields") if isinstance(obj.get("fields"), dict) else {}
                sid = fields.get("sessionID") if isinstance(fields.get("sessionID"), str) else None
                if session_id_filter and sid and sid != session_id_filter:
                    continue
                ts = parse_timestamp(obj.get("timestamp"))
                if cat == "stall" and evt == "long_freeze":
                    if summary.session_id is None and sid:
                        summary.session_id = sid
                    hid = redact_host_id(fields.get("hostID"))
                    if summary.host_id is None and hid:
                        summary.host_id = hid
                    if ts:
                        timestamps.append(ts)
                    summary.freeze_events.append(
                        {
                            "source": "event",
                            "timestamp": obj.get("timestamp"),
                            "monotonicMs": safe_int(fields.get("monotonicMs")),
                            "excessStallMs": safe_number(fields.get("excessStallMs")),
                            "presentDeltaMs": safe_number(fields.get("presentDeltaMs")),
                            "captureDeltaMs": safe_number(fields.get("captureDeltaMs")),
                            "thresholdMs": safe_number(fields.get("thresholdMs")),
                            "queuedBacklog": fields.get("queuedBacklog") == "true",
                        }
                    )
                elif cat == "session" and evt == "phase":
                    if session_id_filter and sid != session_id_filter:
                        continue
                    if ts:
                        timestamps.append(ts)
                    summary.phase_events.append(
                        {
                            "timestamp": obj.get("timestamp"),
                            "phase": fields.get("phase") or NO_DATA,
                        }
                    )
            elif kind == "session" and isinstance(obj.get("session"), dict):
                # Support existing sessions.jsonl summary lines as fallback input.
                sess = obj["session"]
                sid = sess.get("sessionID") if isinstance(sess.get("sessionID"), str) else None
                if session_id_filter and sid != session_id_filter:
                    continue
                if summary.session_id is None and sid:
                    summary.session_id = sid
                hid = redact_host_id(sess.get("hostID"))
                if summary.host_id is None and hid:
                    summary.host_id = hid
                ts = parse_timestamp(obj.get("endedAt") or sess.get("updatedAt"))
                started = parse_timestamp(sess.get("startedAt"))
                if started:
                    timestamps.append(started)
                if ts:
                    timestamps.append(ts)
                summary.stall_samples.append(
                    {
                        "timestamp": obj.get("endedAt") or sess.get("updatedAt"),
                        "startedAt": sess.get("startedAt"),
                        "sessionID": sid,
                        "hostID": sess.get("hostID"),
                        "protocol": sess.get("remoteProtocol"),
                        "networkPath": sess.get("networkPath") or sess.get("connectionMode"),
                        "codec": sess.get("videoCodec") or sess.get("encoding"),
                        "width": sess.get("negotiatedWidth"),
                        "height": sess.get("negotiatedHeight"),
                        "fps": sess.get("shownFPS"),
                        "readyFPS": sess.get("readyFPS"),
                        "expectedIntervalMs": sess.get("expectedFrameIntervalMs"),
                        "activeMaxExcessStallMs": sess.get("activeMaxExcessStallMs"),
                        "activeMaxStallMs": sess.get("activeMaxStallMs"),
                        "droppedFrames": sess.get("droppedFrames"),
                        "receivedFrames": sess.get("receivedFrames"),
                        "presentedFrames": sess.get("presentedFrames"),
                        "bitsPerSecond": sess.get("bitsPerSecond"),
                        "rttMs": sess.get("rttProxyMs"),
                        "networkMs": sess.get("networkMs"),
                        "remoteMs": sess.get("remoteMs"),
                        "deviceMs": sess.get("deviceMs"),
                        "loss": sess.get("loss"),
                        "missingMetrics": sess.get("missingMetrics") or [],
                    }
                )

    if timestamps:
        summary.start_time = min(timestamps)
        summary.end_time = max(timestamps)

    # Deduplicate freeze events emitted in both `event` and `stall_sample`.
    seen_freezes: set[tuple[Any, Any, Any]] = set()
    deduped_freezes: list[dict[str, Any]] = []
    for fe in summary.freeze_events:
        key = (
            fe.get("monotonicMs"),
            round(fe["excessStallMs"], 1) if isinstance(fe.get("excessStallMs"), (int, float)) else None,
            fe.get("queuedBacklog"),
        )
        if key not in seen_freezes:
            seen_freezes.add(key)
            deduped_freezes.append(fe)
    summary.freeze_events = deduped_freezes

    return summary


def pull_client_log_via_devicectl(
    device_id: str,
    domain_type: str,
    domain_id: str,
    source_path: str,
    destination: Path,
) -> None:
    cmd = [
        "xcrun",
        "devicectl",
        "device",
        "copy",
        "from",
        "--device",
        device_id,
        "--domain-type",
        domain_type,
        "--domain-identifier",
        domain_id,
        "--source",
        source_path,
        "--destination",
        str(destination),
    ]
    subprocess.run(cmd, check=True, timeout=60)


def iter_host_log_records(
    window_start: Optional[dt.datetime],
    window_end: Optional[dt.datetime],
    host_log_file: Optional[Path] = None,
    host_ssh: Optional[str] = None,
) -> tuple[list[dict[str, Any]], str, Optional[str]]:
    """Load raw host NDJSON records and return (records, source_label, error_or_none)."""
    if host_log_file is not None:
        records: list[dict[str, Any]] = []
        with host_log_file.open("r", encoding="utf-8", errors="replace") as handle:
            for raw in handle:
                line = raw.strip()
                if not line.startswith("{"):
                    continue
                try:
                    obj = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if isinstance(obj, dict):
                    records.append(obj)
        return records, f"file:{host_log_file.name}", None

    if window_start is None or window_end is None:
        return [], NO_DATA, "no_client_time_window"

    cmd = [
        "/usr/bin/log",
        "show",
        "--start",
        format_log_show_arg(window_start),
        "--end",
        format_log_show_arg(window_end),
        "--predicate",
        HOST_LOG_PREDICATE,
        "--style",
        "ndjson",
    ]
    source_label = "local_log_show"
    if host_ssh:
        if not SAFE_SSH_TARGET_RE.fullmatch(host_ssh):
            return [], "invalid_ssh_target", "unsafe_ssh_target"
        remote_cmd = (
            f"/usr/bin/log show --start '{format_log_show_arg(window_start)}' "
            f"--end '{format_log_show_arg(window_end)}' "
            f"--predicate '{HOST_LOG_PREDICATE}' --style ndjson"
        )
        cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host_ssh, remote_cmd]
        source_label = f"ssh:{host_ssh}"

    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return [], source_label, f"{type(exc).__name__}"

    if proc.returncode != 0:
        return [], source_label, f"exit_{proc.returncode}"

    records = []
    for raw in proc.stdout.splitlines():
        line = raw.strip()
        if not line.startswith("{"):
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(obj, dict):
            records.append(obj)
    return records, source_label, None


def summarize_numeric(values: Iterable[Optional[float]]) -> Optional[dict[str, float]]:
    clean = [v for v in values if v is not None]
    if not clean:
        return None
    return {
        "min": round(min(clean), 2),
        "avg": round(sum(clean) / len(clean), 2),
        "max": round(max(clean), 2),
        "samples": len(clean),
    }


def last_non_null(samples: list[dict[str, Any]], key: str) -> Any:
    for s in reversed(samples):
        v = s.get(key)
        if v is not None and v != "":
            return v
    return None


def correlate(
    client: ClientSessionSummary,
    raw_host_records: list[dict[str, Any]],
    host_source: str,
    host_error: Optional[str],
    padding_seconds: float = 5.0,
) -> dict[str, Any]:
    window_start = (
        client.start_time - dt.timedelta(seconds=padding_seconds)
        if client.start_time
        else None
    )
    window_end = (
        client.end_time + dt.timedelta(seconds=padding_seconds)
        if client.end_time
        else None
    )

    correlated_host_events: list[dict[str, Any]] = []
    dropped_non_allowlisted = 0
    for rec in raw_host_records:
        redacted = classify_and_redact_host_event(rec)
        if redacted is None:
            dropped_non_allowlisted += 1
            continue
        event_dt = redacted.pop("_dt")
        if window_start is not None and event_dt < window_start:
            continue
        if window_end is not None and event_dt > window_end:
            continue
        correlated_host_events.append(redacted)

    correlated_host_events.sort(key=lambda item: item["timestamp"])

    samples = client.stall_samples
    res_w = last_non_null(samples, "width")
    res_h = last_non_null(samples, "height")
    resolution = f"{res_w}x{res_h}" if res_w is not None and res_h is not None else None

    client_metrics: dict[str, Any] = {
        "protocol": last_non_null(samples, "protocol"),
        "networkPath": last_non_null(samples, "networkPath"),
        "codec": last_non_null(samples, "codec"),
        "resolution": resolution,
        "readyFPS": summarize_numeric(safe_number(s.get("readyFPS")) for s in samples),
        "fps": summarize_numeric(safe_number(s.get("fps")) for s in samples),
        "expectedIntervalMs": summarize_numeric(safe_number(s.get("expectedIntervalMs")) for s in samples),
        "activeMaxExcessStallMs": summarize_numeric(safe_number(s.get("activeMaxExcessStallMs")) for s in samples),
        "activeMaxStallMs": summarize_numeric(safe_number(s.get("activeMaxStallMs")) for s in samples),
        "droppedFrames": safe_int(last_non_null(samples, "droppedFrames")),
        "receivedFrames": safe_int(last_non_null(samples, "receivedFrames")),
        "presentedFrames": safe_int(last_non_null(samples, "presentedFrames")),
        "bitsPerSecond": summarize_numeric(safe_number(s.get("bitsPerSecond")) for s in samples),
        "rttMs": summarize_numeric(safe_number(s.get("rttMs")) for s in samples),
        "networkMs": summarize_numeric(safe_number(s.get("networkMs")) for s in samples),
        "remoteMs": summarize_numeric(safe_number(s.get("remoteMs")) for s in samples),
        "deviceMs": summarize_numeric(safe_number(s.get("deviceMs")) for s in samples),
        "loss": summarize_numeric(safe_number(s.get("loss")) for s in samples),
    }

    missing_client: list[str] = []
    if client.host_id is None:
        missing_client.append("hostID")
    for metric_name in EXPECTED_CLIENT_METRICS:
        if metric_name == "hostID":
            continue
        if client_metrics.get(metric_name) is None:
            missing_client.append(metric_name)

    category_counts = Counter(evt["category"] for evt in correlated_host_events)
    event_counts = Counter(f"{evt['process']}:{evt['event']}" for evt in correlated_host_events)

    missing_host: list[str] = []
    if host_error:
        missing_host.append(f"host_log_unavailable ({host_error})")
    elif not correlated_host_events:
        missing_host.append("host_events_in_window (no_data)")
    else:
        for cat in EXPECTED_HOST_CATEGORIES:
            if category_counts.get(cat, 0) == 0:
                missing_host.append(f"host:{cat}")

    # Also record what Apple screensharingd/ScreensharingAgent never expose via log show.
    missing_host.extend([
        "host:per_frame_encode_latency_ms (no_data)",
        "host:per_frame_capture_fps (no_data)",
        "host:actual_tx_bitrate_bps (no_data)",
    ])

    return {
        "schemaVersion": 1,
        "noDataSentinel": NO_DATA,
        "session": {
            "sessionID": client.session_id or NO_DATA,
            "hostID": client.host_id or NO_DATA,
            "clientStart": format_utc(client.start_time) or NO_DATA,
            "clientEnd": format_utc(client.end_time) or NO_DATA,
            "windowStart": format_utc(window_start) or NO_DATA,
            "windowEnd": format_utc(window_end) or NO_DATA,
            "paddingSeconds": padding_seconds,
            "stallSampleCount": len(samples),
            "longFreezeCount": len(client.freeze_events),
        },
        "client": {
            "metrics": {k: (v if v is not None else NO_DATA) for k, v in client_metrics.items()},
            "longFreezeEvents": client.freeze_events,
            "phaseEvents": client.phase_events,
        },
        "host": {
            "source": host_source,
            "error": host_error,
            "allowlistedProcesses": sorted(ALLOWED_PROCESSES),
            "rawRecordsScanned": len(raw_host_records),
            "droppedRecords": dropped_non_allowlisted,
            "correlatedEventCount": len(correlated_host_events),
            "categoryCounts": dict(sorted(category_counts.items())),
            "eventCounts": dict(sorted(event_counts.items())),
            "events": correlated_host_events[:200],
        },
        "missingOrNoData": {
            "client": missing_client,
            "host": missing_host,
        },
    }


def fmt_metric_value(value: Any) -> str:
    if value is None or value == NO_DATA:
        return NO_DATA
    if isinstance(value, dict) and {"min", "avg", "max"}.issubset(value.keys()):
        return f"min={value['min']} avg={value['avg']} max={value['max']} (n={value.get('samples', 0)})"
    return str(value)


def render_markdown(report: dict[str, Any]) -> str:
    sess = report["session"]
    client_metrics = report["client"]["metrics"]
    freezes = report["client"]["longFreezeEvents"]
    host = report["host"]
    missing = report["missingOrNoData"]

    lines: list[str] = [
        "# OSS Session Stall & Host Log Correlation",
        "",
        "## Session Window",
        "",
        "| Field | Value |",
        "| :--- | :--- |",
        f"| Session ID | `{sess['sessionID']}` |",
        f"| Host ID | `{sess['hostID']}` |",
        f"| Window Start (-{sess['paddingSeconds']}s) | `{sess['windowStart']}` |",
        f"| Window End (+{sess['paddingSeconds']}s) | `{sess['windowEnd']}` |",
        f"| Client Stall Samples | `{sess['stallSampleCount']}` |",
        f"| Long Freezes | `{sess['longFreezeCount']}` |",
        "",
        "## Client Cadence & Stall Summary",
        "",
        "| Metric | Value |",
        "| :--- | :--- |",
    ]
    for key in EXPECTED_CLIENT_METRICS:
        if key == "hostID":
            continue
        lines.append(f"| `{key}` | {fmt_metric_value(client_metrics.get(key))} |")

    lines.extend(["", "## Client Long-Freeze Events", ""])
    if not freezes:
        lines.append("- None observed (or `no_data` if no stall samples were recorded).")
    else:
        lines.append("| Timestamp | Excess Stall (ms) | Present Delta (ms) | Capture Delta (ms) | Backlog |")
        lines.append("| :--- | ---: | ---: | ---: | :--- |")
        for fe in freezes:
            lines.append(
                f"| `{fe.get('timestamp') or NO_DATA}` | "
                f"{fe.get('excessStallMs') if fe.get('excessStallMs') is not None else NO_DATA} | "
                f"{fe.get('presentDeltaMs') if fe.get('presentDeltaMs') is not None else NO_DATA} | "
                f"{fe.get('captureDeltaMs') if fe.get('captureDeltaMs') is not None else NO_DATA} | "
                f"{fe.get('queuedBacklog')} |"
            )

    lines.extend([
        "",
        "## Correlated Host Events (Allowlisted & Redacted)",
        "",
        f"- Source: `{host['source']}`" + (f" (error: `{host['error']}`)" if host["error"] else ""),
        f"- Processes: `{', '.join(host['allowlistedProcesses'])}`",
        f"- Raw scanned: `{host['rawRecordsScanned']}`, Dropped (non-allowlisted/sensitive): `{host['droppedRecords']}`, Correlated in window: `{host['correlatedEventCount']}`",
        "",
    ])
    if not host["events"]:
        lines.append(f"- `{NO_DATA}` (no allowlisted host events matched this session window).")
    else:
        lines.append("| Timestamp | Process | Category | Event | Fields |")
        lines.append("| :--- | :--- | :--- | :--- | :--- |")
        for evt in host["events"][:50]:
            f_str = json.dumps(evt["fields"], sort_keys=True) if evt["fields"] else "-"
            lines.append(
                f"| `{evt['timestamp']}` | `{evt['process']}` | `{evt['category']}` | `{evt['event']}` | `{f_str}` |"
            )

    lines.extend(["", "## Missing / No Data", "", "### Client (`no_data`)"])
    if missing["client"]:
        for item in missing["client"]:
            lines.append(f"- `{item}`")
    else:
        lines.append("- None")

    lines.extend(["", "### Host (`no_data`)"])
    if missing["host"]:
        for item in missing["host"]:
            lines.append(f"- `{item}`")
    else:
        lines.append("- None")

    lines.append("")
    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Correlate OpenScreenSharing client stall JSONL with minimal allowlisted host screensharingd/ScreensharingAgent logs."
    )
    parser.add_argument("--client-log", type=Path, help="Path to local client session.jsonl or sessions.jsonl.")
    parser.add_argument("--session-id", help="Optional sessionID filter when JSONL contains multiple sessions.")
    parser.add_argument("--padding-seconds", type=float, default=5.0, help="Seconds to pad session window on each side (default: 5).")
    parser.add_argument("--host-log-file", type=Path, help="Read host NDJSON logs from file instead of invoking `log show`.")
    parser.add_argument("--host-ssh", help="Optional existing SSH alias (e.g. `mini`) to run allowlisted `log show` remotely.")
    parser.add_argument("--devicectl-device", help="Optional paired iOS/iPadOS device UDID to pull client JSONL via `xcrun devicectl device copy from`.")
    parser.add_argument("--devicectl-domain-type", default="appDataContainer", help="devicectl domain type (default: appDataContainer).")
    parser.add_argument("--devicectl-domain-id", default="io.nekohasekai.screensharing", help="App bundle ID for devicectl copy.")
    parser.add_argument("--devicectl-source", default="Library/Caches/Diagnostics/session.jsonl", help="Remote path inside container.")
    parser.add_argument("--json-out", type=Path, help="Write correlated JSON report to this path.")
    parser.add_argument("--md-out", type=Path, help="Write correlated Markdown report to this path.")
    parser.add_argument("--format", choices=("markdown", "json"), default="markdown", help="Stdout format (default: markdown).")
    return parser


def main(argv: Optional[list[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    temp_dir: Optional[tempfile.TemporaryDirectory[str]] = None
    client_path = args.client_log
    try:
        if args.devicectl_device:
            temp_dir = tempfile.TemporaryDirectory(prefix="oss-diag-pull-")
            pulled = Path(temp_dir.name) / "session.jsonl"
            pull_client_log_via_devicectl(
                device_id=args.devicectl_device,
                domain_type=args.devicectl_domain_type,
                domain_id=args.devicectl_domain_id,
                source_path=args.devicectl_source,
                destination=pulled,
            )
            client_path = pulled

        if client_path is None:
            parser.error("Provide --client-log or --devicectl-device.")
        if not client_path.is_file():
            print(f"error: client log not found: {client_path}", file=sys.stderr)
            return 2

        client = load_client_jsonl(client_path, session_id_filter=args.session_id)
        pad = max(0.0, float(args.padding_seconds))
        w_start = client.start_time - dt.timedelta(seconds=pad) if client.start_time else None
        w_end = client.end_time + dt.timedelta(seconds=pad) if client.end_time else None

        raw_records, source_label, host_error = iter_host_log_records(
            window_start=w_start,
            window_end=w_end,
            host_log_file=args.host_log_file,
            host_ssh=args.host_ssh,
        )
        report = correlate(
            client=client,
            raw_host_records=raw_records,
            host_source=source_label,
            host_error=host_error,
            padding_seconds=pad,
        )

        json_text = json.dumps(report, indent=2, sort_keys=False) + "\n"
        md_text = render_markdown(report)

        if args.json_out:
            args.json_out.parent.mkdir(parents=True, exist_ok=True)
            args.json_out.write_text(json_text, encoding="utf-8")
        if args.md_out:
            args.md_out.parent.mkdir(parents=True, exist_ok=True)
            args.md_out.write_text(md_text, encoding="utf-8")

        sys.stdout.write(json_text if args.format == "json" else md_text)
        return 0
    finally:
        if temp_dir is not None:
            temp_dir.cleanup()


if __name__ == "__main__":
    raise SystemExit(main())
