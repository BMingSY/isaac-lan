"""Cross-check native lockstep evidence on both sides of a protected run."""

from datetime import datetime
import re

from .lockstep_inventory import compare_checks


def _matched(host, client):
    # The runner may stop between the peers' last two simulation steps.
    common = min(len(host), len(client))
    return common > 0 and host[:common] == client[:common] and abs(len(host) - len(client)) <= 1


def _replay_times(log):
    """Measure completed client handoffs only. Live floor loads do not belong to a replay."""
    completed = []
    start = floor = None
    for stamp, event, value in re.findall(
        r"^\[([^\]\r\n]+)\].*?\b(lockstep_replay=START from=|lockstep_replay=LIVE tick=|"
        r"floor_transaction=BEGIN|floor_transaction=COMPLETE)(\d*)",
        log,
        re.MULTILINE,
    ):
        try:
            when = datetime.fromisoformat(stamp)
        except ValueError:
            continue
        if event.startswith("lockstep_replay=START") and value:
            start, cursor, floor, floors = when, int(value), None, []
        elif start is not None:
            if when < start:
                start = None
            elif event == "floor_transaction=BEGIN":
                floor = when
            elif event == "floor_transaction=COMPLETE" and floor is not None:
                if when >= floor:
                    floors.append(round((when - floor).total_seconds() * 1000))
                floor = None
            elif event.startswith("lockstep_replay=LIVE") and value:
                completed.append(
                    {
                        "from": cursor,
                        "live": int(value),
                        "elapsed_ms": round((when - start).total_seconds() * 1000),
                        "floors_ms": floors,
                    }
                )
                start = None
    return completed


def check_lockstep(
    output,
    report,
    *,
    drop_link=False,
    expected_runs=None,
    actions=False,
    replay=False,
    mismatch=False,
    stall=False,
    roles=("host", "client"),
):
    peers, runs, logs = {}, {}, {}
    for role in roles:
        path = output / "engine" / role / "probe.log"
        log = path.read_text(errors="replace") if path.exists() else ""
        logs[role] = log
        sessions = log.split("sync_mode=lockstep")
        failures = [
            (index, reason)
            for index, session in enumerate(sessions)
            for reason in re.findall(r"network_failure=([^\r\n]*)", session)
        ]
        # Packet loss is injected on the guest's first run only. The next
        # disconnect must be an explicit exit, with no transport error.
        expected = [(1, "Peer disconnected")] if drop_link and role == "client" else []
        runs[role] = [
            re.findall(r"lockstep_check tick=(\d+) digest=(\d+)", run) for run in sessions[1:]
        ]
        peers[role] = {
            "runs": len(runs[role]),
            "checks": sum(map(len, runs[role])),
            "failed": failures != expected
            or "sync_mode=state" in log
            or (
                "Lockstep desync" in log
                and not (
                    mismatch
                    and role == "client"
                    and log.count("Lockstep desync") == 1
                    and "Lockstep desync tick=30 " in log
                )
            )
            or "reason=Unexpected lockstep input" in log
            or (expected_runs is not None and len(runs[role]) != expected_runs),
        }
    host = runs["host"]
    match = (
        bool(host)
        and len(runs) > 1
        and all(
            len(host) == len(peer) and all(_matched(a, b) for a, b in zip(host, peer))
            for role, peer in runs.items()
            if role != "host"
        )
    )
    if replay:
        # A warm reconnect keeps the original simulator. The cold join must
        # reproduce all earlier checks from tick zero, then reach the live tip.
        guest = runs["client"]
        handoffs = re.findall(
            r"lockstep_replay=LIVE slot=1 verified=(\d+) tick=(\d+)", logs["host"]
        )
        starts = re.findall(r"lockstep_replay=START from=(\d+)", logs["client"])
        cold = re.findall(r"lockstep_replay=BEGIN slot=1 from=0 next=(\d+)", logs["host"])
        match = (
            len(host) == (2 if mismatch else 1)
            and len(guest) == (3 if mismatch else 2)
            and bool(guest[0])
            and guest[0] == host[0][: len(guest[0])]
            # A divergent cold replay can trigger a shared restore before the
            # next digest. In that case require the host's advancing cursor.
            and (
                len(guest[0]) < len(host[0])
                or (mismatch and len(cold) == 1 and int(cold[0]) > int(guest[0][-1][0]))
            )
            and len(handoffs) == (1 if mismatch else 2)
            and all(int(check) < int(tick) and check in dict(host[0]) for check, tick in handoffs)
            and [tick for _, tick in handoffs]
            == re.findall(r"lockstep_replay=LIVE tick=(\d+)", logs["client"])
            and (not stall or "lockstep_replay=RESUME" not in logs["client"])
            and len(starts) == 2
            and int(starts[0]) > 0
            and starts[1] == "0"
        )
        if mismatch:
            match = (
                match
                and len(guest[1]) == 2
                and guest[1][0] == host[0][0]
                and guest[1][1][0] == host[0][1][0] == "30"
                and guest[1][1][1] != host[0][1][1]
                and logs["host"].count("lockstep_replay=WAIT_CLEAR slot=1") == 1
                and logs["host"].count("lockstep_recovery=WAITING") == 1
                and logs["host"].count("lockstep_recovery=RESTORING") == 1
                and _matched(host[1], guest[2])
            )
        else:
            match = (
                match
                and _matched(host[0], guest[1])
                and all("lockstep_recovery=WAITING" not in log for log in logs.values())
            )
    report["lockstep"] = {"peers": peers, "matched": match}
    if replay:
        report["lockstep"]["handoffs"] = _replay_times(logs["client"])
    if not match or mismatch:
        host_runs = logs["host"].split("sync_mode=lockstep")[1:]
        for role, log in logs.items():
            if role == "host":
                continue
            for index, run in enumerate(log.split("sync_mode=lockstep")[1:]):
                # A cold reconnect creates a second client simulation of the
                # original run. A later common restore starts both peers anew.
                origin = max(0, index - 1) if replay else index
                if origin >= len(host_runs):
                    break
                difference = compare_checks(host_runs[origin], run)["first_difference"]
                if difference:
                    peers[role]["first_difference"] = dict(difference, run=index + 1)
                    break
    if actions:
        traces = []
        for role in ("host", "client"):
            path = output / "engine" / role / "log.txt"
            text = path.read_text(errors="replace") if path.exists() else ""
            traces.append(
                re.findall(r"LAN_NETWORK LOCKSTEP_ACTION tick=(\d+) kind=([CA]) slot=(\d+)", text)
            )
        kinds = {(kind, slot) for _, kind, slot in traces[0]}
        matched = traces[0] == traces[1] and kinds == {(k, s) for k in "CA" for s in "01"}
        report["lockstep"]["actions"] = {"count": len(traces[0]), "matched": matched}
        match = match and matched
    report["passed"] = report["passed"] and match and not any(p["failed"] for p in peers.values())
