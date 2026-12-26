"""Compare two local lockstep check logs without reading or modifying a save."""

import re


_CHECK = re.compile(r"\blockstep_check tick=(\d+) digest=(\d+)([^\r\n]*)")
_ROOM = re.compile(r"room=(-?\d+/-?\d+)")
_PLAYER = re.compile(r"p(\d+)\.(\d+)=[\da-f]{8}\[([^\]]*)\]")
_FIELD = re.compile(r"(active|charge|battery|trinket|card|pill|passive)\.(\d+)=(-?\d+)")
_SCALAR = re.compile(r"(character|hearts|soul|coins|keys|bombs|collectibles)=(-?\d+)")


def _checks(run):
    # Keep references to the last snapshot. Decode only the first mismatch.
    inventory = None
    checks = {}
    for tick, digest, details in _CHECK.findall(run):
        if details != " inventory=same":
            inventory = (
                details.removeprefix(" inventory=full ")
                if details.startswith(" inventory=full ")
                else None
            )
        checks[int(tick)] = (digest, inventory)
    return checks


def _decode(snapshot):
    if not snapshot:
        return None
    players = {}
    room = None
    for token in snapshot.split():
        if match := _ROOM.fullmatch(token):
            room = match[1]
            continue
        player = _PLAYER.fullmatch(token)
        if not room or not player:
            return None
        key = room, int(player[1]), int(player[2])
        if key in players:
            return None
        fields = {}
        entries = player[3].split(",") if player[3] else []
        truncated = bool(entries and entries[-1] == "truncated")
        if truncated:
            entries.pop()
        for entry in entries:
            if scalar := _SCALAR.fullmatch(entry):
                fields[scalar[1], None] = int(scalar[2])
                continue
            field = _FIELD.fullmatch(entry)
            if not field:
                return None
            fields[field[1], int(field[2])] = int(field[3])
        players[key] = fields, truncated
    return players or None


def _differences(host, guest):
    if host is None or guest is None:
        return {"status": "unavailable"}
    changes = []
    partial = False
    for key in sorted(host.keys() | guest.keys()):
        room, seat, actor = key
        identity = {"room": room, "seat": seat, "actor": actor}
        if key not in host or key not in guest:
            changes.append(dict(identity, field="present", host=key in host, client=key in guest))
            continue
        a, a_partial = host[key]
        b, b_partial = guest[key]
        partial |= a_partial or b_partial
        for field, index in sorted(a.keys() | b.keys()):
            item = field, index
            if field == "passive" and (
                (a_partial and item not in a) or (b_partial and item not in b)
            ):
                # An omitted entry outside the logged prefix is not proof of a missing item.
                continue
            left, right = a.get(item, 0), b.get(item, 0)
            if left == right:
                continue
            change = dict(identity, field=field, host=left, client=right)
            if index is not None:
                change["item_id" if field == "passive" else "slot"] = index
            if field in ("charge", "battery"):
                active = "active", index
                change.update(host_item=a.get(active, 0), client_item=b.get(active, 0))
            changes.append(change)
    return {"status": "partial" if partial else "complete", "changes": changes}


def compare_checks(host, client):
    """Compare overlapping ticks within one run. A cold replay belongs to its original host run."""
    left, right = _checks(host), _checks(client)
    ticks = sorted(left.keys() & right.keys())
    report = {"common_checks": len(ticks), "first_difference": None}
    for tick in ticks:
        a, b = left[tick], right[tick]
        if a[0] != b[0]:
            report["first_difference"] = {
                "tick": tick,
                "host_digest": a[0],
                "client_digest": b[0],
                "inventory": _differences(_decode(a[1]), _decode(b[1])),
            }
            break
    return report
