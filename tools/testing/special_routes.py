"""Combine character and side-route fixtures without restarting game processes."""

import math
import re
from testing.lua import ROOT, factory, write_suite


LANBOT_DECISION_ERROR = "ISAAC_LAN LANBOT error="
CASES = ("lazarus", "poop", "knife", "hush")
DIAGNOSTICS = (
    "room-rules-off",
    "room-rules",
    "room-rules-resume",
    "room-rules-items",
    "room-rules-items-off",
    "item-generation",
    "item-scope",
    "red-key",
    "deep-pockets",
    "party-compat",
    "death-certificate",
    "feedback-november",
    "tnt-smelter",
    "victory-lap",
    "victory-no",
    "audio",
    "room-ambience",
    "rewind",
    "hourglass-routes",
    "home-debug",
    "home",
    "endings",
    "motion",
    "door-prediction",
    "input-response",
    "shared-intro",
    "devil-combat",
    "input-response-speeds",
    "action-prediction",
    "attack-response",
    "attack-mirror",
    "tear-trajectory",
    "attached-motion",
    "item-charge-bars",
    "weak-network",
    "entity-fields",
    "room-recovery",
    "mod-npcs",
    "mod-npcs-tainted",
    "view-costs",
    "hit-prediction",
    "entity-size",
    "revive-command",
    "delete-this-shop",
    "chasing-shadows",
    "tmtrainer-pedestals",
    "boss-reward-pickup",
    "deal-boss-reward",
    "abyss-boss-reward",
    "void-boss-reward",
    "dismantle-boss-reward",
    "pickup-pressure",
    "local-hud",
    "guest-visuals",
    "character-revival",
    "player-outlines",
    "player-opacity",
    "feedback-b7fs",
    "feedback-october",
    "tainted-feedback",
    "feedback-items",
    "feedback-eid",
    "feedback-puppy",
    "feedback-flies",
    "feedback-esau",
    "d-infinity",
    "flip-split",
    "floor-items",
    "floor-sources",
    "mod-integrations",
    "mod-integrations-dual",
    "shared-curses",
    "shared-deals",
    "dogma-warning",
    "ascent-compat",
    "greed",
    "greedier",
    "campaign",
    "lobby-solo",
    "lobby-companion",
    "lobby-challenge",
    "lobby-bots",
    "lobby-teamwork",
    "lanbot",
    "lanbot-resources",
    "lanbot-campaign",
    "lanbot-spiders",
    "lanbot-greed",
    "lanbot-run",
    "room-entry",
    "client-room-entry",
    "mother-controls",
    "mother-guest",
    "mother-together",
    "reconnect-motion",
    "reconnect-takeover",
    "reconnect-shop",
    "dice-floor",
    "room-followers",
    "ludovico-rooms",
    "item-room-effects",
    "abyss-escape",
    "beast-layering",
    "chain-traps",
    "secret-exit-doors",
    "split-render",
    "mirror-camera",
    "mirror-route",
    "ambush-audio",
    "hornfel",
)


def build(
    output,
    cases=CASES,
    *,
    first_floor=False,
    lockstep=False,
    lanbot_seed=None,
    lanbot_characters=None,
):
    if not cases or len(set(cases)) != len(cases) or not set(cases) <= set(CASES + DIAGNOSTICS):
        raise ValueError("Choose distinct known special routes")
    if first_floor and "endings" not in cases:
        raise ValueError("First-floor coverage requires the six ending routes")
    fixtures = []
    for name in cases:
        filename = {
            "room-rules-off": "state_room_rules.lua",
            "room-rules": "state_room_rules.lua",
            "room-rules-resume": "state_room_rules.lua",
            "room-rules-items": "state_room_rules.lua",
            "room-rules-items-off": "state_room_rules.lua",
            "lazarus": "state_lazarus_mines.lua",
            "audio": "state_guest_presentation_audio.lua",
            "room-ambience": "state_room_ambience.lua",
            "home": "state_endings.lua",
            "home-debug": "state_endings.lua",
            "rewind": "state_hourglass.lua",
            "hourglass-routes": "state_hourglass_routes.lua",
            "endings": "state_endings.lua",
            "motion": "state_motion.lua",
            "door-prediction": "state_door_prediction.lua",
            "input-response": "state_input_response.lua",
            "shared-intro": "state_shared_intro.lua",
            "devil-combat": "state_devil_combat.lua",
            "input-response-speeds": "state_input_response.lua",
            "action-prediction": "state_action_prediction.lua",
            "attack-response": "state_attack_response.lua",
            "attack-mirror": "state_attack_response.lua",
            "tear-trajectory": "state_tear_trajectory.lua",
            "attached-motion": "state_attached_motion.lua",
            "item-charge-bars": "state_weapon_charge.lua",
            "weak-network": "state_weak_network.lua",
            "entity-fields": "state_entity_fields.lua",
            "room-recovery": "state_room_recovery.lua",
            "mod-npcs": "state_mod_npcs.lua",
            "mod-npcs-tainted": "state_mod_npcs.lua",
            "view-costs": "state_view_costs.lua",
            "hit-prediction": "state_hit_prediction.lua",
            "entity-size": "state_entity_size.lua",
            "revive-command": "state_revive_command.lua",
            "delete-this-shop": "state_generated_pedestals.lua",
            "chasing-shadows": "state_chasing_shadows.lua",
            "tmtrainer-pedestals": "state_generated_pedestals.lua",
            "boss-reward-pickup": "state_boss_reward_pickup.lua",
            "deal-boss-reward": "state_boss_reward_pickup.lua",
            "abyss-boss-reward": "state_boss_reward_pickup.lua",
            "void-boss-reward": "state_boss_reward_pickup.lua",
            "dismantle-boss-reward": "state_boss_reward_pickup.lua",
            "pickup-pressure": "state_pickup_pressure.lua",
            "local-hud": "state_local_hud.lua",
            "guest-visuals": "state_guest_visuals.lua",
            "character-revival": "state_character_revival.lua",
            "player-outlines": "state_player_outlines.lua",
            "player-opacity": "state_player_outlines.lua",
            "feedback-b7fs": "state_feedback_b7fs.lua",
            "feedback-october": "state_feedback_20261027.lua",
            "tainted-feedback": "state_tainted_feedback.lua",
            "feedback-items": "state_feedback_items.lua",
            "feedback-eid": "state_feedback_item_state.lua",
            "feedback-puppy": "state_feedback_item_state.lua",
            "feedback-flies": "state_feedback_item_state.lua",
            "feedback-esau": "state_feedback_item_state.lua",
            "d-infinity": "state_d_infinity.lua",
            "flip-split": "state_flip_split.lua",
            "floor-items": "state_floor_items.lua",
            "floor-sources": "state_floor_sources.lua",
            "mod-integrations": "state_mod_integrations.lua",
            "mod-integrations-dual": "state_mod_integrations.lua",
            "shared-curses": "state_shared_curses.lua",
            "shared-deals": "state_shared_deals.lua",
            "party-compat": "state_party_compat.lua",
            "death-certificate": "state_death_certificate.lua",
            "feedback-november": "state_feedback_november.lua",
            "tnt-smelter": "state_tnt_smelter.lua",
            "item-generation": "state_item_generation.lua",
            "item-scope": "state_item_scope.lua",
            "red-key": "state_red_key.lua",
            "deep-pockets": "state_deep_pockets.lua",
            "victory-lap": "state_endings.lua",
            "victory-no": "state_endings.lua",
            "greed": "state_greed.lua",
            "greedier": "state_greed.lua",
            "dogma-warning": "state_endings.lua",
            "ascent-compat": "state_endings.lua",
            "campaign": "state_endings.lua",
            "lobby-solo": "state_lobby_bots.lua",
            "lobby-companion": "state_lobby_bots.lua",
            "lobby-challenge": "state_lobby_bots.lua",
            "lobby-bots": "state_lobby_bots.lua",
            "lobby-teamwork": "state_lobby_bots.lua",
            "lanbot": "state_lanbot.lua",
            "lanbot-resources": "state_lanbot_resources.lua",
            "lanbot-campaign": "state_lanbot_campaign.lua",
            "lanbot-spiders": "state_lanbot_spiders.lua",
            "lanbot-greed": "state_lanbot_greed.lua",
            "lanbot-run": "state_lanbot_run.lua",
            "room-entry": "state_room_entry.lua",
            "client-room-entry": "state_client_room_entry.lua",
            "mother-controls": "state_mother_controls.lua",
            "mother-guest": "state_mother_controls.lua",
            "mother-together": "state_mother_controls.lua",
            "reconnect-motion": "state_reconnect_motion.lua",
            "reconnect-takeover": "state_reconnect_motion.lua",
            "reconnect-shop": "state_reconnect_motion.lua",
            "dice-floor": "state_dice_floor.lua",
            "room-followers": "state_room_followers.lua",
            "ludovico-rooms": "state_ludovico_rooms.lua",
            "item-room-effects": "state_item_room_effects.lua",
            "abyss-escape": "state_side_routes.lua",
            "beast-layering": "state_endings.lua",
            "chain-traps": "state_chain_traps.lua",
            "secret-exit-doors": "state_secret_exit.lua",
            "split-render": "state_split_render.lua",
            "mirror-camera": "state_mirror_camera.lua",
            "mirror-route": "state_mirror_route.lua",
            "ambush-audio": "state_ambush_audio.lua",
            "hornfel": "state_hornfel.lua",
        }.get(name, "state_side_routes.lua")
        options = {
            "route": "knife" if name == "abyss-escape" else name,
            "abyssEscape": name == "abyss-escape",
            "beastLayering": name == "beast-layering",
            "playerOpacity": name == "player-opacity",
            "integrationDual": name == "mod-integrations-dual",
            "modNpcTainted": name == "mod-npcs-tainted",
            "motherEntrant": 1 if name == "mother-guest" else 0,
            "motherTogether": name == "mother-together",
            "inputResponseSpeeds": name == "input-response-speeds",
            "itemChargeBars": name == "item-charge-bars",
            "attackMirror": name == "attack-mirror",
            "homeOnly": name in ("home", "home-debug", "dogma-warning", "beast-layering"),
            "dogmaWarning": name in ("dogma-warning", "ascent-compat"),
            "crawlspace": name == "ascent-compat",
            "debug10": name == "home-debug",
            "consoleRewind": name == "rewind",
            "campaign": name == "campaign",
            "victoryLap": name == "victory-lap",
            "victoryNo": name == "victory-no",
            "firstFloor": first_floor and name == "endings",
            "greedCampaign": name in ("greed", "greedier"),
        }
        if name == "lanbot-run":
            options["lanbotSeed"] = lanbot_seed or "YV039KQF"
            options["lanbotCharacters"] = lanbot_characters or ["isaac", "isaac"]
        if name in ("home", "home-debug", "dogma-warning", "ascent-compat", "beast-layering"):
            options["endingRoutes"] = ["ascent"]
        elif name in ("campaign", "victory-lap", "victory-no"):
            options["endingRoutes"] = ["lamb"]
        if name in ("lobby-solo", "lobby-companion", "lobby-challenge"):
            options["soloMode"] = "lockstep" if lockstep else "state"
        prelude = ""
        if name == "reconnect-shop":
            prelude = (
                "local createShopCheck = (function()\n"
                + (ROOT / "tests/support/reconnect_shop.lua").read_text()
                + "\nend)()\n"
            )
        if name in ("room-rules-items", "room-rules-items-off"):
            prelude = (
                "local addPvpItemCases = (function()\n"
                + (ROOT / "tests/fixtures/pvp_items.lua").read_text()
                + "\nend)()\n"
            )
        if name in ("attached-motion", "weak-network"):
            prelude = (
                "local fields = (function()\n"
                + (ROOT / "src/bridge/sync/fields.lua").read_text()
                + "\nend)()\n"
                + "local worldSchema = (function()\n"
                + (ROOT / "src/bridge/sync/world_schema.lua").read_text()
                + "\nend)()\n"
            )
        if name == "abyss-escape":
            prelude = (
                "local createAbyssEscapeProbe = (function()\n"
                + (ROOT / "tests/fixtures/abyss_escape_probe.lua").read_text()
                + "\nend)()\n"
            )
        if name == "beast-layering":
            prelude = (
                "local createBeastLayerProbe = (function()\n"
                + (ROOT / "tests/fixtures/beast_layer_probe.lua").read_text()
                + "\nend)()\n"
            )
        if name == "entity-fields":
            prelude = (
                "local createEntityFieldsProbe = (function()\n"
                + (ROOT / "tests/fixtures/entity_fields_probe.lua").read_text()
                + "\nend)()\n"
            )
        fixtures.append(factory(filename, options=options, prelude=prelude))
    write_suite(output, fixtures)


def lanbot_behavior_passed(checkpoints):
    expected = {
        "exit-pickup",
        "arrival",
        "buttons",
        "cleared-spikes",
        "timed-spikes",
        "crossing-projectiles",
        "door-transfer",
        "poop-obstacle",
        "brown-fire-obstacle",
        "red-fire-obstacle",
        "follow-party",
        "moving-target",
        "brimstone",
        "tech-x",
        "knife",
        "boss",
        "guest-stoney",
        "guest-stonehead",
        "follow-shop",
    }
    checks = [
        re.search(r"LANBOT_CASE (\S+) passed=(true|false)(?: |$)", line) for line in checkpoints
    ]
    checks = [check for check in checks if check]
    return (
        len(checks) == len(expected)
        and {check[1] for check in checks} == expected
        and all(check[2] == "true" for check in checks)
    )


def _attempt_values(checkpoints, marker):
    records = [line.split(marker, 1)[1] for line in checkpoints if marker in line]
    if len(records) != 1:
        raise ValueError(f"Expected exactly one {marker.strip()} record")
    tokens = records[0].split()
    result = dict(token.split("=", 1) for token in tokens)
    if len(tokens) != len(result):
        raise ValueError(f"Duplicate field in {marker.strip()}")
    return result


def _attempt_result(checkpoints, marker):
    values = _attempt_values(checkpoints, marker)
    if values.get("outcome") not in {"win", "death", "stalled", "timeout", "bot_error"}:
        raise ValueError("Unknown LANBOT run outcome")
    won = values["outcome"] == "win"
    if values.get("cleared") != str(won).lower():
        raise ValueError("Run outcome disagrees with the cleared flag")
    if values.get("native_ending") not in ("true", "false"):
        raise ValueError("Invalid ending flag")
    values["cleared"] = won
    values["native_ending"] = values["native_ending"] == "true"
    for key in ("stage", "shots0", "shots1", "hits0", "hits1"):
        values[key] = int(values[key])
        if values[key] < 0:
            raise ValueError(f"Negative {key}")
    values["simulation_s"] = float(values["simulation_s"])
    if not math.isfinite(values["simulation_s"]) or values["simulation_s"] < 0:
        raise ValueError("Invalid simulation time")
    if won and not values["native_ending"]:
        raise ValueError("A win requires a native ending")
    return values


def lanbot_greed_result(checkpoints):
    values = _attempt_result(checkpoints, "LANBOT_GREED RESULT ")
    values["wave"] = int(values["wave"])
    values["wall_s"] = float(values["wall_s"])
    if values["cleared"] and values["stage"] != 7:
        raise ValueError("Greed win requires a native final-floor ending")
    return values


def lanbot_run_result(host, client):
    marker = "LANBOT_RUN RESULT "
    if any(marker in line for line in client):
        raise ValueError("Only the host can report the LANBOT run result")
    values = _attempt_result(host, marker)
    values["rooms"] = int(values["rooms"])
    values["cleared_rooms"] = int(values["cleared_rooms"])
    counters = {"max_stall_s": float, "split_s": float, "deaths": int, "coin_drops": int}
    if counters.keys() & values.keys():
        for name, parse in counters.items():
            if name not in values:
                raise ValueError(f"Missing {name}")
            values[name] = parse(values[name])
            if not math.isfinite(values[name]) or values[name] < 0:
                raise ValueError(f"Invalid {name}")
        if values["split_s"] > values["simulation_s"]:
            raise ValueError("Split time exceeds observed run")
    if any("LANBOT_RUN SUMMARY " in line for line in host):
        summary = _attempt_values(host, "LANBOT_RUN SUMMARY ")
        longest = float(summary["longest_split_s"])
        if not math.isfinite(longest) or not 0 <= longest <= values["split_s"]:
            raise ValueError("Invalid continuous split time")
        values["seed"] = summary["seed"]
        values["longest_split_s"] = longest
        if "host" in summary or "guest" in summary:
            values["characters"] = [summary["host"], summary["guest"]]
        observations = ("key_drops", "bomb_drops", "stalls_30s")
        if any(key in summary for key in observations):
            for key in observations:
                if key not in summary or int(summary[key]) < 0:
                    raise ValueError(f"Invalid {key}")
                values[key] = int(summary[key])
        floors = []
        for line in host:
            if "LANBOT_RUN FLOOR " in line:
                row = _attempt_values([line], "LANBOT_RUN FLOOR ")
                floor = {key: int(row[key]) for key in ("stage", "ms", "rooms", "cleared")}
                if min(floor.values()) < 0 or not floor["stage"]:
                    raise ValueError("Invalid floor observations")
                floors.append(floor)
        if (
            not floors
            or floors[-1]["stage"] != values["stage"]
            or sum(row["rooms"] for row in floors) != values["rooms"]
            or sum(row["cleared"] for row in floors) != values["cleared_rooms"]
        ):
            raise ValueError("Incomplete LANBOT floor observations")
        values["floors"] = floors
    if values["stage"] < 1 or not 0 <= values["cleared_rooms"] <= values["rooms"]:
        raise ValueError("Invalid floor or room counters")
    for role, records in (("host", host), ("client", client)):
        # A decision can fail between the last periodic status and game over.
        if any(LANBOT_DECISION_ERROR in line for line in records):
            raise ValueError(f"LANBOT decision failed on {role}")
        evidence = _attempt_values(records, "LANBOT_RUN PASS attempt observed ")
        counts = {key: int(evidence[key]) for key in ("move_inputs", "shoot_inputs")}
        if min(counts.values()) < 0 or values["cleared"] and min(counts.values()) == 0:
            raise ValueError(f"Invalid LANBOT input counters on {role}")
        values[role] = counts
    return values
