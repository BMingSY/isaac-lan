#include "runtime/input_schedule.h"
#include "test_support.h"
#include <cstdio>

int main() {
    isaac::runtime::InputSchedule host, guest;
    unsigned hostSamples = 0, guestSamples = 0;
    for (unsigned frame = 0; frame < 120; ++frame) {
        // Poll before a native full/half update, then again before/after render.
        hostSamples += host.capture(true, false, frame);
        guestSamples += guest.capture(false, false, frame);
        if (frame % 2 == 0) {
            hostSamples += host.capture(true, true, frame);
            guestSamples += guest.capture(false, true, frame);
        }
        for (unsigned poll = 0; poll < 3; ++poll) {
            hostSamples += host.capture(true, false, frame);
            guestSamples += guest.capture(false, false, frame);
        }
    }
    require(hostSamples == 60 && guestSamples == 120, "Input cadence invariant failed");
    require(guest.previewSequence(120, 119, true) == 119 &&
                guest.previewSequence(120, 120, true) == 120 &&
                guest.previewSequence(120, 119, false) == 120 &&
                guest.previewSequence(0, 119, true) == 0,
            "A submitted preview was replayed twice or an unsent turn was acknowledged");
    isaac::runtime::InputConsumption consumed;
    for (unsigned tick = 0; tick < 4; ++tick) {
        consumed.observe(tick, 2 * tick + 1, true);
        require(consumed.cadence().paired == (tick == 3), "Unconfirmed paired input cadence");
    }
    consumed.observe(4, 7, true);
    using isaac::lan::InputCadence;
    require(consumed.cadence() == InputCadence{false, 1} && consumed.sequence() == 7,
            "Held input retained paired cadence");
    for (unsigned tick = 5; tick < 9; ++tick)
        consumed.observe(tick, 2 * tick - 1, true);
    require(consumed.cadence() == InputCadence{true}, "Steady input cadence never resumed");
    consumed.observe(9, 17, false);
    consumed.observe(10, 19, true);
    require(consumed.cadence() == InputCadence{}, "A room boundary inherited input cadence");
    consumed.observe(12, 21, true);
    consumed.observe(13, 23, true);
    consumed.observe(14, 25, true);
    require(consumed.cadence() == InputCadence{}, "A skipped simulation step maintained cadence");
    // Both directions of the relay dropped traffic. The next view still
    // acknowledges 1852 but its pose includes seven more simulation steps.
    for (unsigned tick = 929; tick <= 936; ++tick) {
        consumed.observe(tick, 1852, true);
        require(consumed.sequence() == 1852 && consumed.cadence().heldTicks == tick - 929,
                "Held input advanced its ACK or lost simulation time");
    }
    consumed.observe(937, 1868, true);
    require(consumed.cadence() == InputCadence{}, "New sample inherited held time");
    for (unsigned tick = 938; tick < 970; ++tick)
        consumed.observe(tick, 1868, true);
    require(consumed.cadence().heldTicks == InputCadence::maxHeldTicks,
            "Held input exceeded or wrapped the prediction budget");
    consumed.observe(970, 1868, false);
    consumed.observe(971, 1868, true);
    require(consumed.cadence() == InputCadence{}, "Pause retained held time");
    consumed.observe(972, 1868, true);
    consumed.observe(974, 1868, true);
    require(consumed.cadence() == InputCadence{}, "Simulation gap retained held time");
    for (unsigned code = 0; code <= 255; ++code) {
        if (code == 1 || (code % 2 == 0 && code <= 2 * InputCadence::maxHeldTicks)) {
            require(InputCadence::decode(code).encode() == code, "Cadence round trip failed");
        } else {
            rejects([&] { InputCadence::decode(code); }, "Invalid cadence accepted");
        }
    }
    rejects([] { InputCadence{true, 1}.encode(); }, "A held input was also paired");
    // After a stall capture only the current frame, never replay missed input.
    require(guest.capture(false, false, 500), "Input cadence invariant failed");
    require(!guest.capture(false, true, 500), "Input cadence invariant failed");
    // A native host update cannot stall on a separate input/render clock.
    require(host.capture(true, true, 500), "Input cadence invariant failed");
    require(host.capture(true, true, 500), "Input cadence invariant failed");
    guest = isaac::runtime::InputSchedule{};
    require(guest.capture(false, false, 500), "Input cadence invariant failed");
    require(guest.capture(false, false, 0xffffffffu), "Input cadence invariant failed");
    require(guest.capture(false, false, 0), "Input cadence invariant failed");
    isaac::runtime::InputSchedule slowerGuest(30), slowerHost(30);
    unsigned slowSamples = 0;
    for (unsigned frame = 0; frame < 120; ++frame) {
        slowSamples += slowerGuest.capture(false, false, frame);
        require(!slowerGuest.capture(false, true, frame), "Repeated poll bypassed 30 Hz input");
        require(!slowerHost.capture(true, false, frame), "Host sampled outside simulation");
        require(slowerHost.capture(true, true, frame), "Guest setting throttled host simulation");
    }
    require(slowSamples == 60, "30 Hz setting did not skip alternating render frames");
    require(slowerGuest.capture(false, false, 501), "Stall delayed current input");
    require(!slowerGuest.capture(false, false, 502), "Stall replayed missed input");
    require(slowerGuest.capture(false, false, 503), "Input cadence did not resume after a stall");
    slowerGuest = isaac::runtime::InputSchedule(30);
    require(slowerGuest.capture(false, false, 0xfffffffeu), "Session reset retained its timer");
    require(!slowerGuest.capture(false, false, 0xffffffffu), "30 Hz frame gap was lost");
    require(slowerGuest.capture(false, false, 0), "Frame counter wrap delayed input");
    std::puts(
        "PASS guest render cadence, host simulation cadence, repeated polls, stall and reset");
}
