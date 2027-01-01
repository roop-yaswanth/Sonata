"""Local Sonos transport for Sonata.

Calls are synchronous. The controller supplies the URL of its own listener and
serializes calls for this room. Music owns playback, seeking and its own volume.
The speaker sees one live MP4 at the tail of its queue.
"""
from __future__ import annotations

import asyncio
import contextlib
import ipaddress
import re
import time
from dataclasses import dataclass
from functools import wraps
from urllib.parse import unquote

import soco
from soco import config
from soco.data_structures import DidlMusicTrack, DidlResource

config.REQUEST_TIMEOUT = 2.5
config.CACHE_ENABLED = False
config.ZGT_EVENT_FALLBACK = False
_INSTANCE = [("InstanceID", 0)]
_NETWORKS = tuple(map(ipaddress.ip_network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")))
_IDLE = {"STOPPED", "NO_MEDIA_PRESENT"}
_QUIET = _IDLE | {"PAUSED_PLAYBACK"}
_TITLE = "Sonata • Apple Music"


class RoomError(RuntimeError):
    """A safe, displayable error. Do not include a URI or personal metadata."""


class RoomUnavailable(RoomError):
    """The local transport was not ready or timed out."""


def _require(condition, message):
    if not condition:
        raise RoomError(message)


def _lan(value):
    try:
        ip = ipaddress.IPv4Address(value)
        if any(ip in network for network in _NETWORKS):
            return str(ip)
    except ValueError:
        pass
    raise RoomError("Expected a private local IPv4 address.")


def _url(value):
    m = re.fullmatch(r"http://([0-9.]+):([1-9][0-9]{0,4})/sonata/[0-9a-f]{40}\.mp4", value or "")
    _require(m and int(m[2]) <= 65535 and _lan(m[1]) == m[1], "Expected a Sonata local stream URL.")


def _public(fn):
    @wraps(fn)
    def invoke(*args, **kwargs):
        try:
            return fn(*args, **kwargs)
        except RoomError:
            raise
        except soco.exceptions.SoCoUPnPException as exc:
            raise RoomError(f"Sonos rejected a room command (UPnP {exc.error_code}).") from None
        except Exception:
            raise RoomUnavailable("Couldn’t reach or verify Sonos. Check Local Network access and Wi-Fi.") from None
    return invoke


def _airplay(uri):
    return bool(re.match(r"^(?:x-sonos-vli:(?:.*,)?airplay:|x-(?:rincon|sonos)-airplay:)",
                         unquote(uri or ""), re.I))


def _seconds(text):
    if re.fullmatch(r"[0-9]+:[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?", text or ""):
        h, m, s = text.split(":")
        return int(h) * 3600 + int(m) * 60 + float(s)
    return None


@dataclass(frozen=True)
class _Position:
    state: str
    source: str
    track: str
    slot: int  # one-based, unlike SoCo's queue indices
    elapsed: str
    status: str

    @property
    def airplay(self):
        return _airplay(self.source) or _airplay(self.track)


def _uri(item):
    if item.resources:
        return item.resources[0].uri
    return None


def _flags(meta, settings):
    spatial = settings.get("enableSpatialAudio") if isinstance(settings, dict) else None
    item = meta.get("currentItem") if isinstance(meta, dict) else None
    track = item.get("track") if isinstance(item, dict) else None
    reported = set()
    if isinstance(track, dict):
        for src in (track, track.get("quality")):
            if isinstance(src, dict) and type(src.get("immersive")) is bool:
                reported.add(src["immersive"])
    return dict(immersive=reported.pop() if len(reported) == 1 else None,
                spatial=spatial if type(spatial) is bool else None)


async def _playhead(api, group):
    """Timestamp positionMillis at the midpoint of each local S2 request.

    Verify that this is an advancing millisecond clock, not a cached event,
    whole-second counter, seek or newly selected item. Keep no track data.
    """
    readings = []
    for i in range(2):
        if i:
            await asyncio.sleep(.16)
        start = time.monotonic()
        state = await asyncio.wait_for(api.playback.get_playback_status(group), .35)
        end = time.monotonic()
        pos = state.get('positionMillis')
        if (state.get('playbackState') != 'PLAYBACK_STATE_PLAYING' or
                type(pos) is not int or pos <= 0 or end - start > .1):
            return None
        readings.append(((start + end) / 2, pos, end - start, state.get('itemId')))
    a, b = readings
    elapsed = b[0] - a[0]
    if (a[3] != b[3] or not .14 <= elapsed <= .4 or
            abs((b[1] - a[1]) / 1000 - elapsed) > .05):
        return None
    best = min(readings, key=lambda r: r[2])
    return dict(midpoint=best[0], positionMillis=best[1], rtt=best[2])


async def _sample(ip, uid):
    from aiohttp import ClientSession
    from aiosonos.client import SonosLocalApiClient

    async with ClientSession() as session:
        client = SonosLocalApiClient(ip, session)
        await client.connect()
        listener = asyncio.create_task(client.api.start_listening())
        try:
            if client.player_id != uid:
                return _flags(None, None)
            api = client.api
            groups = await api.groups.get_groups(client.household_id)
            group = next(g["id"] for g in groups["groups"] if g["coordinatorId"] == uid)
            meta, settings, clock = await asyncio.gather(
                api.playback_metadata.get_metadata_status(group),
                api.settings.get_player_settings(uid), _playhead(api, group),
                return_exceptions=True,
            )
            result = _flags(meta, settings)
            if isinstance(clock, dict):
                result['clock'] = clock
            return result
        finally:
            listener.cancel()
            with contextlib.suppress(Exception, asyncio.CancelledError):
                await asyncio.wait_for(listener, 0.35)
            with contextlib.suppress(Exception):
                await asyncio.wait_for(client.disconnect(), 0.35)


class Room:
    def __init__(self, ip: str, uid: str):
        self.ip = _lan(ip)
        _require(isinstance(uid, str) and re.fullmatch(r"RINCON_[A-Za-z0-9]+", uid), "Invalid Sonos room ID.")
        self.uid = uid
        self.device = soco.SoCo(self.ip)
        self._queue = f"x-rincon-queue:{uid}#0".lower()
        self._saved = None
        self._transition = None
        self._guarded = None

    def _guard(self, fresh=True):
        if not fresh and self._guarded is not None and time.monotonic() - self._guarded < 5:
            return
        d = self.device
        info = d.get_speaker_info(refresh=True, timeout=2) or {}
        d.zone_group_state.clear_cache()
        group = d.group
        mac = re.sub("[^0-9a-fA-F]", "", info.get("mac_address", "")).upper()
        _require(d.uid == self.uid and "era 300" in (info.get("model_name") or "").lower()
                 and (not mac or self.uid.upper().startswith("RINCON_" + mac)),
                 "The speaker address changed. Select the Era 300 again.")
        _require(group and group.coordinator == d and d.is_visible and set(group.members) == {d},
                 "Ungroup this Era 300 in Sonos before connecting.")
        self._guarded = time.monotonic()

    def _read(self):
        tr = self.device.avTransport
        info = tr.GetTransportInfo(_INSTANCE, timeout=1.5)
        source = tr.GetMediaInfo(_INSTANCE, timeout=1.5)
        track = tr.GetPositionInfo(_INSTANCE, timeout=1.5)
        number = str(track.get("Track", ""))
        return _Position(info.get("CurrentTransportState", ""), source.get("CurrentURI", "") or "",
                         track.get("TrackURI", "") or "", int(number) if number.isdigit() else 0,
                         track.get("RelTime", "") or "", info.get("CurrentTransportStatus", ""))

    def _local(self, p):
        return p.source.lower() == self._queue

    def _owns(self, p):
        return bool(self._saved and self._local(p) and p.track == self._saved["url"] and p.slot > 0)

    def _check_mode(self):
        _require(self.device.play_mode in ("NORMAL", "REPEAT_ONE"),
                 "Turn off shuffle and repeat-all on Sonos. You can still use both in Music.")

    def _available(self, p, allow_airplay):
        self._check_mode()
        if p.state in _QUIET and (not p.source or self._local(p) or p.airplay
                                      or p.source.lower().startswith("x-sonos-vli:")):
            return
        if allow_airplay and p.airplay and p.state in ("TRANSITIONING", "PLAYING"):
            return
        raise RoomError("Another source is using the speaker. Stop it before connecting.")

    def _page(self, start=0, size=1):
        page = self.device.get_queue(start=start, max_items=size)
        return page, int(page.total_matches), int(page.update_id)

    def _slot(self, slot):
        rows, length, rev = self._page(max(slot-1, 0))
        return (_uri(rows[0]) if rows else None), length, rev

    def _find(self, url, hint):
        # A stable tail slot is the fast path. If another controller edited the
        # queue, locate the exact random URL against one continuous revision.
        if hint > 0:
            value, length, revision = self._slot(hint)
            if value == url and hint == length:
                return hint, length, revision
        start = 0
        expected = found = None
        deadline = time.monotonic() + 12
        while True:
            rows, length, rev = self._page(start, 200)
            _require(expected is None or expected == (length, rev), "The Sonos queue is changing. Retry cleanup.")
            expected = length, rev
            for offset, item in enumerate(rows, 1):
                if _uri(item) == url:
                    _require(found is None, "The Sonata entry was duplicated. No queue entry removed.")
                    found = start + offset
            start += len(rows)
            if start >= length:
                return found, length, rev
            _require(rows and time.monotonic() < deadline, "Couldn’t check the full queue for the Sonata entry.")

    @_public
    def start(self, url: str, allow_airplay=False, *, save=None):
        """Start this app's stream. Allow active AirPlay only on a matching Music picker event.

        save receives two small serializable recovery records, one before the
        append and one after. They contain no previous song titles or URIs.
        """
        _require(self._saved is None, "Disconnect the previous stream first.")
        _url(url)
        self._guard()
        first = self._read()
        self._available(first, allow_airplay)
        original = first.slot if self._local(first) else 0
        prior, length, revision = self._slot(original)
        if original and (original > length or not prior or first.track != prior):
            # A queue may be empty and still report slot 1 after the last removal.
            _require(not first.track and not length, "The paused queue selection could not be verified.")
            original = 0
        saved = dict(uid=self.uid, url=url, size=length, selected=original,
                     elapsed=first.elapsed if original else "", revision=None)
        if save:
            save(dict(saved))
        item = DidlMusicTrack(title=_TITLE, parent_id="-1", item_id="-1",
                              resources=[DidlResource(uri=url, protocol_info="http-get:*:audio/mp4:*")])
        self._saved = saved
        self._transition = None
        try:
            slot = self.device.add_to_queue(item, position=0, timeout=5)
            uri, size, rev = self._slot(slot)
            _require(slot == length+1 == size and uri == url and rev > 0 and rev != revision,
                     "Sonos did not append the stream at the expected queue position.")
            saved["revision"] = rev
            if save:
                save(dict(saved))
            current = self._read()
            self._available(current, allow_airplay)
            if self._local(first) and length:
                _require((current.source, current.slot, current.track, current.elapsed) ==
                         (first.source, first.slot, first.track, first.elapsed), "The previous queue selection changed.")
            elif first.source and not self._local(first):
                _require(current.source == first.source or (current.state in _IDLE and not current.source),
                         "Another source took over during connection.")
            self._guard()
            _require(self._slot(slot) == (url, size, rev), "The queue changed before selection.")
            self.device.play_from_queue(slot-1, start=False)
            deadline = time.monotonic() + 2
            while True:
                current = self._read()
                if (self._local(current) and current.slot == slot and current.track in ("", url)
                        and current.state in _IDLE):
                    break
                _require(time.monotonic() < deadline, "Sonos did not select the stream.")
                time.sleep(.1)
            self._check_mode()
            _require(self._slot(slot) == (url, size, rev), "The queue changed before playback.")
            current = self._read()
            _require(self._local(current) and current.slot == slot and current.track in ("", url)
                     and current.state in _IDLE, "The selected source changed before playback.")
            self.device.play(timeout=12)
            self._transition = time.monotonic()
        except BaseException:
            # This also covers an append that succeeded before a network timeout.
            with contextlib.suppress(Exception):
                self.stop()
            raise

    @_public
    def status(self):
        """Inspect the session. Give startup a short grace period for a blank URI or state."""
        self._guard(fresh=False)
        now = self._read()
        owned = self._owns(now)
        matching_slot = self._saved and self._local(now) and now.slot == self._saved["size"] + 1
        pending = (owned or (matching_slot and not now.track)) and (
            now.state in _IDLE or now.state == "TRANSITIONING" or (not owned and now.state == "PLAYING"))
        if pending and self._transition is None:
            self._transition = time.monotonic()
        valid = bool((owned and now.state == "PLAYING") or
                     (pending and time.monotonic() - self._transition < 7))
        if not pending:
            self._transition = None
        return dict(owned=owned, state=now.state, valid=bool(valid and now.status != "ERROR_OCCURRED"),
                    position=_seconds(now.elapsed), airplay=now.airplay,
                    volume=int(self.device.volume), muted=bool(self.device.mute))

    def quality(self):
        """S2 flags and optional timing. Both transport checks must own this stream."""
        try:
            before = self._read()
            if self._owns(before) and before.state == "PLAYING":
                result = asyncio.run(asyncio.wait_for(_sample(self.ip, self.uid), 3))
                after = self._read()
                if self._owns(after) and after.state == "PLAYING":
                    return result
        except (Exception, asyncio.CancelledError):
            pass
        return _flags(None, None)

    @_public
    def volume(self):
        self._guard(fresh=False)
        return int(self.device.volume)

    @_public
    def set_levels(self, volume, muted, selected):
        """Serialized physical writes. Verify the stream and output before changing a level."""
        _require(volume is None or (type(volume) is int and 0<=volume<=100), "Invalid speaker level.")
        _require(muted is None or type(muted) is bool, "Invalid speaker mute state.")
        self._guard(fresh=False)
        p=self._read()
        _require(self._owns(p) and p.state in ("PLAYING","TRANSITIONING"),
                 "The room source changed. The speaker volume was left alone.")
        # Switching to mute first prevents a burst at a newly selected level.
        if muted is True and selected():self.device.mute=True
        if volume is not None and selected():self.device.volume=volume
        if muted is False and selected():self.device.mute=False
        return int(self.device.volume),bool(self.device.mute)

    def set_volume(self, n):
        if type(n) is not int:raise RoomError("Invalid speaker level.")
        return self.set_levels(n,None,lambda:True)

    @_public
    def stop(self):
        if self._saved is None:
            return
        self._remove(self._saved)
        self._saved = self._transition = None

    @_public
    def recover(self, url, saved=None):
        """Remove a stale Sonata entry without selecting it or changing other playback."""
        _url(url)
        _require(not self._saved or self._saved["url"] == url, "A different Sonata session is running.")
        if saved is not None:
            _require(isinstance(saved, dict) and saved.get("uid") == self.uid and saved.get("url") == url
                     and type(saved.get("size")) is int and 0 <= saved["size"] <= 100000
                     and type(saved.get("selected")) is int and 0 <= saved["selected"] <= saved["size"]
                     and isinstance(saved.get("elapsed"), str)
                     and (saved.get("revision") is None or type(saved["revision"]) is int),
                     "Invalid Sonata recovery record.")
        self._remove(saved or dict(url=url, size=-1, selected=0, revision=None))
        self._saved = self._transition = None

    def _remove(self, saved):
        self._guard()
        url = saved["url"]
        slot, size, rev = self._find(url, saved["size"]+1)
        if not slot:
            return
        _require(rev > 0, "No queue revision available. No entry removed.")
        current = self._read()
        ours = self._local(current) and current.slot == slot and current.track == url
        if ours and current.state not in _IDLE:
            _require(self._slot(slot) == (url, size, rev), "The Sonata entry moved before stop.")
            check = self._read()
            _require(self._local(check) and check.slot == slot and check.track == url,
                     "The source changed before stop. Playback was left alone.")
            self.device.stop()
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline:
                current = self._read()
                if current.state in _IDLE or current.track != url:
                    break
                time.sleep(.1)
        _require(self._slot(slot) == (url, size, rev), "The queue changed before cleanup.")
        current = self._read()
        if self._local(current) and current.slot == slot:
            _require(current.state in _IDLE and current.track in ("", url),
                     "Sonos is still using this queue position. Cleanup deferred.")
        restore = (ours and self._local(current) and current.track == url and current.slot == slot
                   and saved["revision"] == rev and saved["size"]+1 == size and saved["selected"])
        new_rev = self.device.remove_range_from_queue(slot-1, 1, update_id=rev)
        if not restore:
            return
        # A user edit or source change supersedes the old selection. Never
        # autoplay the previous track to emulate PAUSED_PLAYBACK.
        prior, count, revision = self._slot(restore)
        if not prior or count != saved["size"] or revision != new_rev:
            return
        current = self._read()
        if not self._local(current) or current.state not in _IDLE:
            return
        if current.slot != restore:
            self.device.seek(track=restore-1)
            current = self._read()
        elapsed = saved.get("elapsed", "")
        if (self._local(current) and current.state in _IDLE and current.slot == restore and current.track == prior
                and current.elapsed != elapsed and re.fullmatch(r"\d{1,2}:[0-5]\d:[0-5]\d", elapsed)
                and self._slot(restore) == (prior, count, revision)):
            self.device.seek(position=elapsed)
