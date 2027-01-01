"""One private, bounded local MP4 broadcast per speaker session.

The virtual device sends raw 48 kHz 7.1.4 Float32 directly to JOCForge through
an anonymous pipe. Only the resulting fixed-rate EC-3 access units are held
in the ~6 second retry buffer. A second GET can follow Sonos' initial probe
without starting a second output connection or encoder. No audio files.
"""
from __future__ import annotations

import ipaddress
import math
import os
import re
import secrets
import select
import socket
import struct
import subprocess
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from statistics import median

ROOT = Path(__file__).resolve().parent.parent
ORDER = 'FL,FR,FC,LFE,SL,SR,BL,BR,TFL,TFR,TBL,TBR'
RATE, SAMPLES, PACKET = 48000, 1536, 3072
FRAME = SAMPLES / RATE
# This JOCForge profile shifts an impulse by 256 PCM frames after EC-3
# decoding. mp4_header's edit list does not remove those priming samples.
_PRIMING = 256 / RATE
MAX_SECONDS = 6 * 3600
# Retain retry history behind the live edge. Never wait for it to fill.
WINDOW = 192 * PACKET
_HEALTH_KEYS = {'frames', 'zero_frames', 'longest_zero', 'callback_gaps',
                'max_callback_gap_ms', 'lost_frames'}
_LAN = tuple(map(ipaddress.ip_network, ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16')))


def _lan(s):
    ip = ipaddress.IPv4Address(s)
    if not any(ip in net for net in _LAN):
        raise ValueError('Expected a private IPv4 address.')
    return str(ip)


def encoder_command(executable):
    return (os.fspath(executable), 'encode-pcm', '-', '-', '--channel-layout', '7.1.4',
            '--input-format', 'f32le', '--sample-rate', str(RATE), '--channel-order', ORDER,
            '--data-rate', '768', '--custom-dialnorm=-31', '--joc-layout', 'idx3')


def _uint(*vals):
    return struct.pack('>' + str(len(vals)) + 'I', *vals)


def _box(tag, *parts):
    body = b''.join(parts)
    return _uint(len(body) + 8) + tag + body


def mp4_header(packets):
    """ISO BMFF fast-start movie with one constant-rate EC-3 track.

    One AU every 1,536 samples, 768 kb/s at 48 kHz. A six-hour track fits a
    signed 32-bit file length and both time scales. Only chunk offsets grow
    with duration (~8 KB for six hours). No dummy samples are generated.
    """
    if type(packets) is not int or not 1 <= packets <= MAX_SECONDS * RATE // SAMPLES:
        raise ValueError('MP4 packet count out of range.')
    ftyp = _box(b'ftyp', b'isom', _uint(512), b'isomdby1iso2mp41')
    matrix = _uint(65536, 0, 0, 0, 65536, 0, 0, 0, 1 << 30)
    ticks = packets * 2880  # 90 kHz movie timescale
    mvhd = _box(b'mvhd', _uint(0, 0, 0, 90000, ticks, 65536, 1 << 24, 0, 0),
                matrix, bytes(24), _uint(2))
    tkhd = _box(b'tkhd', _uint(3, 0, 0, 1, 0, ticks, 0, 0, 1, 1 << 24),
                matrix, bytes(8))
    edts = _box(b'edts', _box(b'elst', _uint(0, 1, ticks, 0, 65536)))
    mdhd = _box(b'mdhd', _uint(0, 0, 0, RATE, packets * SAMPLES, 0x55c40000))
    hdlr = _box(b'hdlr', bytes(8), b'soun', bytes(12), b'SoundHandler\0')
    smhd = _box(b'smhd', bytes(8))
    dinf = _box(b'dinf', _box(b'dref', _uint(0, 1), _box(b'url ', _uint(1))))
    # EC3SpecificBox for the configured JOCForge idx3 15-object 768 kb/s
    # profile. Compare against an independently muxed sample in test_streaming.
    dec3 = _box(b'dec3', bytes.fromhex('1800200f000110'))
    btrt = _box(b'btrt', _uint(0, 768000, 768000))
    entry = _box(b'ec-3', _uint(0, 1, 0, 0, 6 << 16 | 16, 0, RATE << 16), dec3, btrt)
    stsd = _box(b'stsd', _uint(0, 1), entry)
    stts = _box(b'stts', _uint(0, 1, packets, SAMPLES))
    per_chunk = (1 << 20) // PACKET
    complete, tail = divmod(packets, per_chunk)
    chunks = complete + bool(tail)
    groups = [1, per_chunk, 1] if complete else []
    if tail:
        groups += [complete + 1, tail, 1]
    stsc = _box(b'stsc', _uint(0, len(groups) // 3, *groups))
    stsz = _box(b'stsz', _uint(0, PACKET, packets))
    free = _box(b'free')
    mdat = _uint(8 + packets * PACKET) + b'mdat'

    def movie(offset):
        stco = _box(b'stco', _uint(0, chunks, *(offset + i * per_chunk * PACKET for i in range(chunks))))
        stbl = _box(b'stbl', stsd, stts, stsc, stsz, stco)
        minf = _box(b'minf', smhd, dinf, stbl)
        mdia = _box(b'mdia', mdhd, hdlr, minf)
        return _box(b'moov', mvhd, _box(b'trak', tkhd, edts, mdia))

    offset = len(ftyp + movie(0) + free + mdat)
    return ftyp + movie(offset) + free + mdat


def _range(raw, length):
    if raw is None:
        return 0, length
    m = re.fullmatch(r'bytes=([0-9]{0,12})-([0-9]{0,12})', raw.strip())
    if not m or not any(m.groups()):
        raise ValueError
    first, last = m.groups()
    if first:
        start, stop = int(first), min(length, int(last) + 1) if last else length
    else:
        start, stop = max(0, length - int(last)), length
    if not 0 <= start < stop <= length:
        raise ValueError
    return start, stop


def _terminate(proc):
    if proc is None:
        return
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=0.5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=1)
    for fd in (proc.stdout, proc.stderr):
        if fd is not None:
            fd.close()


class _Feed:
    def __init__(self, seconds, pcm_command, encoder, *, output_key):
        if not math.isfinite(seconds) or not 0 < seconds <= MAX_SECONDS:
            raise ValueError('Session must be between 0 and 6 hours.')
        if isinstance(pcm_command, (str, bytes)) or not pcm_command:
            raise ValueError('Expected a PCM producer argument list.')
        if not isinstance(output_key, bytes) or len(output_key) != 32:
            raise ValueError('Missing or invalid output pairing key.')
        self._output_key = output_key
        self.pcm_command = tuple(os.fspath(a) for a in pcm_command)
        self.encoder = encoder_command(encoder)
        self.packets = math.ceil(seconds * RATE / SAMPLES)
        self.header = mp4_header(self.packets)
        self.length = len(self.header) + self.packets * PACKET
        self.origin = time.monotonic()
        self.cv = threading.Condition()
        self.worker = None
        self.closed = False
        self.data = bytearray()
        self.produced = self.sent = self.readers = 0
        self.events = deque(maxlen=16)
        self.last_disconnect = None
        self.first_get = self.first_byte = self.last_byte = self.last_frame = None
        self.producer_start = self.producer_end = self.error = None
        self.levels = [0.0] * 12
        self.level_time = None
        self.gate = 'unknown'
        self.pcm_health = {}
        self.pcm_origins = deque(maxlen=5)
        self.last_health = None
        self.max_encoder_gap_ms = self.max_send_gap_ms = 0
        self.reconnects = self.overruns = 0
        self.sustained = False
        self.offset = 0
        self.end_offset = self.packets * PACKET

    def elapsed(self):
        return round(time.monotonic() - self.origin, 4)

    def request(self, method, start, stop, status):
        with self.cv:
            if self.closed or self.error or self.readers >= 4:
                return None
            event = dict(method=method, t=self.elapsed(), start=start,
                         stop_exclusive=stop, status=status, sent=0)
            if method == 'GET':
                if self.worker is None:
                    self.first_get = event['t']
                    self.worker = threading.Thread(target=self._run, daemon=True, name='Sonata encoder')
                    self.worker.start()
                # Sonos normally closes a short probe before the playback GET.
                # Once playback is established, count subsequent GETs separately.
                if self.sustained:
                    self.reconnects += 1
                # Preserve the exact requested byte on range retries whenever
                # still cached, even if Wi-Fi stalled for several seconds.
                # Only rebase an expired byte or a restart at byte zero. Keep
                # AU alignment if the preceding connection is still closing.
                origin = max(0, start - len(self.header))
                logical = self.offset + origin
                expired = logical < self.produced - len(self.data)
                restart = (not start and self.sustained and self.produced - logical > 48 * PACKET)
                if self.producer_end is None and (expired or restart):
                    self.offset = max(0, self.produced - 4 * PACKET) - (origin // PACKET) * PACKET
                    # Rejoining after an interruption still gets the declared
                    # number of bytes. Drop the expired interval permanently.
                    self.end_offset = self.packets * PACKET + self.offset
                event['offset'] = self.offset
                self.readers += 1
            self.events.append(event)
            return event

    def done(self):
        with self.cv:
            self.readers -= 1
            if not self.readers:
                self.last_disconnect = self.elapsed()
            self.cv.notify_all()

    def _run(self):
        source = encoder = None
        failure = None
        try:
            with self.cv:
                if self.closed:
                    return
                self.producer_start = self.elapsed()
            source = subprocess.Popen(self.pcm_command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, bufsize=0, close_fds=True)
            # Pass the pairing key once, entirely over a private pipe. Close
            # the pipe before starting the encoder, including on short writes.
            try:
                with source.stdin as pairing:
                    if pairing.write(self._output_key) != 32:
                        failure = 'output_pairing_failed'
                        return
            except OSError:
                failure = 'output_pairing_failed'
                return
            finally:
                self._output_key = None
            encoder = subprocess.Popen(self.encoder, stdin=source.stdout, stdout=subprocess.PIPE,
                                       stderr=subprocess.DEVNULL, bufsize=0, close_fds=True)
            source.stdout.close()
            report = bytearray()
            carry = bytearray()
            output = encoder.stdout.fileno()
            meters = source.stderr.fileno()
            inputs = [output, meters]
            while True:
                with self.cv:
                    if self.closed or self.produced >= self.end_offset:
                        break
                    t = self.elapsed()
                    if not self.readers and self.last_disconnect is not None and t - self.last_disconnect > 10:
                        failure = 'speaker_disconnected'
                        break
                    if t - (self.last_frame or self.producer_start) > 10:
                        failure = 'encoder_stalled'
                        break
                ready = select.select(inputs, [], [], 0.15)[0]
                if meters in ready:
                    block = os.read(meters, 4096)
                    if block:
                        report += block
                        while b'\n' in report:
                            line, _, report = report.partition(b'\n')
                            self._meter(line)
                        if len(report) > 8192:
                            report.clear()
                    else:
                        inputs.remove(meters)
                if output not in ready:
                    continue
                block = os.read(output, 32768)
                if not block:
                    failure = 'pcm_source_failed' if source.poll() not in (None, 0) else 'encoder_ended'
                    break
                carry += block
                n = len(carry) // PACKET * PACKET
                if not n:
                    continue
                for i in range(0, n, PACKET):
                    if carry[i:i + 4] != b'\x0b\x77\x05\xff':
                        raise ValueError('Unexpected EC-3 access unit')
                with self.cv:
                    take = min(n, self.end_offset - self.produced)
                    self.data.extend(carry[:take])
                    del carry[:n]
                    if len(self.data) > WINDOW:
                        del self.data[:len(self.data) - WINDOW]
                    self.produced += take
                    now = self.elapsed()
                    if self.last_frame is not None:
                        self.max_encoder_gap_ms = max(self.max_encoder_gap_ms, round(1000 * (now - self.last_frame)))
                    self.last_frame = now
                    self.cv.notify_all()
        except Exception as exc:
            failure = type(exc).__name__
        finally:
            for proc in (source, encoder):
                try:
                    _terminate(proc)
                except OSError:
                    failure = 'producer_cleanup_failed'
            if source is not None and source.returncode == 7:
                failure = 'output_pairing_failed'
            with self.cv:
                self.producer_end = self.elapsed()
                if failure and not self.closed:
                    self.error = failure
                self.cv.notify_all()

    def _meter(self, line):
        fields = line.split()
        if len(fields) == 3 and fields[:2] == [b'PCM', b'gate'] and fields[-1] in (b'open', b'idle', b'unknown', b'conflict'):
            with self.cv:
                self.gate = fields[-1].decode('ascii')
            return
        if fields[:1] == [b'health']:
            try:
                parts = (pair.decode('ascii').split('=', 1) for pair in fields[1:])
                counters = {k: int(v) for k, v in parts}
            except (ValueError, UnicodeDecodeError):
                return
            if counters.keys() == _HEALTH_KEYS and all(n >= 0 for n in counters.values()):
                received = time.monotonic()
                with self.cv:
                    # One new cumulative count every two seconds. The ring and
                    # encoder are downstream of this clock, not extra latency.
                    frames = counters['frames']
                    if frames > self.pcm_health.get('frames', 0):
                        self.pcm_origins.append(received - frames / RATE)
                        self.last_health = received
                    self.pcm_health = counters
            return
        if len(fields) != 13 or fields[0] != b'levels':
            return
        try:
            values = [float(x) for x in fields[1:]]
        except ValueError:
            return
        if all(math.isfinite(x) and x >= 0 for x in values):
            with self.cv:
                self.levels = values
                self.level_time = self.elapsed()

    def pull(self, event, pos):
        stop = event['stop_exclusive']
        with self.cv:
            if pos < len(self.header) and not self.closed:
                return self.header[pos:stop]
            offset = pos - len(self.header) + event['offset']
            if offset > self.produced + WINDOW:
                return b''
            while not self.closed and not self.producer_end and offset >= self.produced:
                self.cv.wait(timeout=.5)
            if self.closed or offset >= self.produced:
                return b''
            if offset < self.produced - len(self.data):
                # Do not splice new audio into a partially delivered EC3 frame.
                if not event.get('overrun'):
                    event['overrun'] = True
                    self.overruns += 1
                return b''
            i = offset - (self.produced - len(self.data))
            return bytes(self.data[i:i + min(stop - pos, 32768)])

    def record_sent(self, event, count):
        with self.cv:
            self.last_byte = self.elapsed()
            if self.first_byte is None:
                self.first_byte = self.last_byte
            event['sent'] += count
            self.sent += count
            # Track cadence of writes within a GET only. Header-to-first-AU
            # startup latency and time between connections are separate.
            media = event['sent'] - max(0, len(self.header) - event['start'])
            if media > 0:
                prior = event.get('last_media')
                if prior is not None:
                    self.max_send_gap_ms = max(self.max_send_gap_ms, round(1000 * (self.last_byte - prior)))
                event['last_media'] = self.last_byte
            if media >= 32 * PACKET:
                self.sustained = True

    def stop(self):
        with self.cv:
            self.closed = True
            worker = self.worker
            self.cv.notify_all()
        if worker:
            worker.join(timeout=4)
        with self.cv:
            self.data.clear()
            self.levels = [0.0] * 12

    def stats(self):
        with self.cv:
            levels = self.levels.copy()
            return dict(seconds=self.elapsed(), requests=[dict(e) for e in self.events],
                        length=self.length, header_bytes=len(self.header), bytes_sent=self.sent,
                        bytes_produced=len(self.header) + self.produced if self.worker else 0,
                        cache_bytes=len(self.data), first_get=self.first_get, first_byte=self.first_byte,
                        last_byte=self.last_byte, last_frame=self.last_frame,
                        producer_start=self.producer_start, producer_end=self.producer_end,
                        connected=self.readers > 0 and not self.closed,
                        ready=self.produced > 0 and not self.error and not self.closed,
                        pcm_levels=levels, peak=max(levels), gate=self.gate, level_time=self.level_time,
                        pcm_health=dict(self.pcm_health), max_encoder_gap_ms=self.max_encoder_gap_ms,
                        max_send_gap_ms=self.max_send_gap_ms, reconnects=self.reconnects,
                        overruns=self.overruns,
                        active_channels=sum(v > 0.00001 for v in levels),
                        height_channels=sum(v > 0.00001 for v in levels[8:]),
                        error=self.error)


class _Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.close_connection = True
        feed = self.server.feed
        if self.path != self.server.path:
            self.send_error(404)
            return
        raw = self.headers.get('Range')
        try:
            start, stop = _range(raw, feed.length)
        except ValueError:
            self.send_response(416)
            self.send_header('Connection', 'close')
            self.send_header('Content-Length', '0')
            self.send_header('Content-Range', f'bytes */{feed.length}')
            self.end_headers()
            return
        with feed.cv:
            # A receiver probing the trailer cannot seek into future audio.
            # HTTP allows a server to ignore Range and return a normal 200.
            # Never let a trailer probe end the producer before playback.
            if (self.command == 'GET' and raw and
                    start > len(feed.header) + feed.produced - feed.offset + 12 * PACKET):
                raw, start, stop = None, 0, feed.length
            status = 206 if raw is not None else 200
            event = feed.request(self.command, start, stop, status)
        if event is None:
            self.send_error(503)
            return
        try:
            self.send_response(status)
            self.send_header('Connection', 'close')
            self.send_header('Cache-Control', 'no-store')
            self.send_header('Content-Type', self.server.mime)
            self.send_header('Accept-Ranges', 'bytes')
            self.send_header('Content-Length', str(stop - start))
            if status == 206:
                self.send_header('Content-Range', f'bytes {start}-{stop - 1}/{feed.length}')
            self.end_headers()
            if self.command == 'HEAD':
                return
            pos = start
            while pos < stop:
                data = feed.pull(event, pos)
                if not data:
                    break
                self.wfile.write(data)
                pos += len(data)
                feed.record_sent(event, len(data))
        except OSError:
            pass
        finally:
            if self.command == 'GET':
                feed.done()

    do_HEAD = do_GET


class LiveServer(ThreadingHTTPServer):
    """Use as a context manager, or call start() and close() explicitly."""
    daemon_threads = True
    allow_reuse_address = False
    mime = 'audio/mp4'

    def __init__(self, host, peer, seconds=MAX_SECONDS, pcm_command=None, *, output_key, encoder=None):
        host, self.peer = _lan(host), _lan(peer)
        if host == self.peer:
            raise ValueError('Select a distinct speaker address.')
        if pcm_command is None:
            pcm_command = (ROOT / 'PCM' / 'pcm-source', '--system')
        self.feed = _Feed(seconds, pcm_command, encoder or ROOT / 'tools' / 'jocforge', output_key=output_key)
        self.path = '/sonata/' + secrets.token_hex(20) + '.mp4'
        self.origin = self.feed.origin
        self.worker = None
        self.guard = threading.Lock()
        super().__init__((host, 0), _Handler)
        self.url = f'http://{host}:{self.server_address[1]}{self.path}'

    def verify_request(self, req, addr):
        if addr[0] != self.peer or self.feed.closed:
            return False
        # An EC3 AU every 32 ms can end in a short TCP segment. Don't
        # hold that tail back while waiting for a delayed ACK.
        if isinstance(req, socket.socket):
            try:
                req.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except OSError:
                pass
        req.settimeout(5)
        return True

    def handle_error(self, request, client_address):
        pass

    def stats(self):
        return self.feed.stats()

    def estimate_latency(self, quality):
        """Estimated PCM-to-Sonos lag in ms or None. Call just after Room.quality().

        An output sample at media time T was rendered at pcm_origin + T. At the
        S2 measurement midpoint the audible sample is approximately the
        reported media position minus codec priming. The result describes
        the transport and excludes any unreported speaker DSP/acoustic delay.
        """
        clock = quality.get('clock') if isinstance(quality, dict) else None
        if not isinstance(clock, dict):
            return None
        midpoint, pos, rtt = (clock.get(k) for k in ('midpoint', 'positionMillis', 'rtt'))
        now = time.monotonic()
        if (type(midpoint) not in (int, float) or not 0 <= now - midpoint <= 2 or
                type(pos) is not int or not 0 < pos <= MAX_SECONDS * 1000 or
                type(rtt) not in (int, float) or not 0 <= rtt <= .1):
            return None
        feed = self.feed
        with feed.cv:
            if (feed.closed or feed.error or feed.producer_end is not None or
                    not feed.sustained or feed.readers != 1 or
                    feed.offset or feed.reconnects or feed.overruns or
                    feed.pcm_health.get('lost_frames') != 0 or
                    feed.last_health is None or now - feed.last_health > 2.75 or
                    feed.last_frame is None or now - feed.origin - feed.last_frame > .5 or
                    feed.last_byte is None or now - feed.origin - feed.last_byte > .5 or
                    len(feed.pcm_origins) < 2):
                return None
            origins = tuple(feed.pcm_origins)
        anchor = median(origins)
        # Do not trust clocks from a stalled producer, startup, or a prior URL.
        if (abs(origins[-1] - anchor) > .06 or
                sum(abs(o - anchor) <= .06 for o in origins) < 2 or
                midpoint - anchor < 3):
            return None
        delay = round((midpoint - anchor + _PRIMING) * 1000 - pos)
        return delay if 0 < delay <= 10000 else None

    def start(self):
        with self.guard:
            if self.feed.closed:
                raise RuntimeError('Server closed')
            if not self.worker:
                self.worker = threading.Thread(target=self.serve_forever, args=(.1,), daemon=True,
                                               name='Sonata HTTP')
                self.worker.start()
        return self

    def close(self):
        with self.guard:
            if self.feed.closed:
                return
            self.feed.stop()
            if self.worker:
                self.shutdown()
                self.worker.join(timeout=1)
            self.server_close()

    __enter__ = start

    def __exit__(self, *args):
        self.close()
