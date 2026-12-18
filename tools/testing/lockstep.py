"""Cross-check native lockstep evidence on both sides of a protected run."""

import re


def _matched(host, client):
    # The runner may stop between the peers' last two simulation steps.
    common = min(len(host), len(client))
    return common > 0 and host[:common] == client[:common] and abs(len(host) - len(client)) <= 1


def check_lockstep(output, report, *, drop_link=False, expected_runs=None, actions=False):
    peers, runs = {}, {}
    for role in ("host", "client"):
        path = output / "engine" / role / "probe.log"
        log = path.read_text(errors="replace") if path.exists() else ""
        sessions = log.split("sync_mode=lockstep")
        failures = [
            (index, reason)
            for index, session in enumerate(sessions)
            for reason in re.findall(r"network_failure=([^\r\n]*)", session)
        ]
        # Packet loss is injected on the guest's first run only. The next
        # disconnect must be the explicit reconnect command, with no error.
        expected = [(1, "Peer disconnected")] if drop_link and role == "client" else []
        runs[role] = [
            re.findall(r"lockstep_check tick=(\d+) digest=(\d+)", run) for run in sessions[1:]
        ]
        peers[role] = {
            "runs": len(runs[role]),
            "checks": sum(map(len, runs[role])),
            "failed": failures != expected
            or "sync_mode=state" in log
            or "Lockstep desync" in log
            or (expected_runs is not None and len(runs[role]) != expected_runs),
        }
    host, client = runs["host"], runs["client"]
    match = (
        bool(host)
        and len(host) == len(client)
        and all(_matched(a, b) for a, b in zip(host, client))
    )
    report["lockstep"] = {"peers": peers, "matched": match}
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
