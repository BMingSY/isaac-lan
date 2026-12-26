#pragma once
#include "net/lockstep_replay.h"
#include "net/messages.h"
#include <algorithm>
#include <chrono>
#include <deque>

namespace isaac::lan {
// The reliable channel preserves each sender's order. Limit lead in simulation
// steps, independent of rendering rate and the number of calls to poll().
class Lockstep {
    static constexpr std::uint32_t minLead = 3;
    static constexpr std::uint32_t maxLead = 12;
    static constexpr std::uint32_t stepsPerSecond = 30;
    static constexpr std::uint32_t schedulingSteps = 2;
    struct Confirmed {
        Frame frame;
        std::uint64_t previousDigest;
    };
    std::array<std::deque<InputSample>, maxPlayers> pending;
    std::deque<Confirmed> confirmed;
    using Clock = std::chrono::steady_clock;
    // Once a deadline is missed, the host clocks neutral frames continuously
    // until a timely sample arrives. Do not charge a fresh timeout per frame.
    static constexpr auto grace = std::chrono::milliseconds(120);
    static constexpr auto parkAfter = std::chrono::seconds(1);
    static constexpr std::size_t maxBuffered = 256;
    std::array<std::optional<Clock::time_point>, maxPlayers> missing{};
    std::array<std::optional<std::uint32_t>, maxPlayers> activate{};
    std::string scheduled;
    std::uint64_t digest = 0;

  public:
    LockstepHistory history;
    std::array<std::optional<ReplayCursor>, maxPlayers> replay;
    bool reconnectable = true, replaying = false, blocked = false, resuming = false;
    std::uint32_t replayTarget = 0;
    static constexpr unsigned maxReplaySteps = 24;
    static constexpr auto replayBudget = std::chrono::milliseconds(10);
    bool canResume = true;
    static constexpr unsigned maxStepsPerUpdate = 8;
    std::size_t buffered() const {
        return confirmed.size();
    }
    std::uint64_t lastDigest() const {
        return digest;
    }
    std::optional<Start> checkpoint;
    struct Desync : std::runtime_error {
        using std::runtime_error::runtime_error;
    };
    static constexpr std::uint32_t checkPeriod = 30;
    // The guest must keep one round trip of inputs in flight. The two
    // simulation boundaries add up to two steps of scheduling delay. Never
    // discard queued inputs if an improved path reduces the desired lead.
    static std::uint32_t lead(int roundTripMs) {
        const auto ms = static_cast<std::uint32_t>(std::max(0, roundTripMs));
        const auto inFlight = (ms * stepsPerSecond + 999) / 1000;
        return std::clamp(inFlight + schedulingSteps, minLead, maxLead);
    }
    static bool canSubmit(std::uint32_t sequence, std::uint32_t next, int roundTripMs) {
        return sequence >= next && sequence - next < lead(roundTripMs);
    }
    bool schedule(std::string_view action) {
        if (action.empty() || action.size() > maxCommunicationSize || !scheduled.empty())
            return false;
        scheduled.assign(action);
        return true;
    }
    void complete(std::uint64_t value) {
        digest = value;
    }
    void clearSeat(unsigned slot) {
        pending.at(slot).clear();
        missing.at(slot).reset();
        activate.at(slot).reset();
        replay.at(slot).reset();
    }
    bool admitted(unsigned slot) const {
        return activate.at(slot).has_value();
    }
    std::uint32_t admit(unsigned slot, std::uint32_t next) {
        clearSeat(slot);
        activate.at(slot) = next + maxLead;
        return *activate[slot];
    }
    bool submit(unsigned slot, std::uint32_t next, const InputSample& sample) {
        auto& queue = pending.at(slot);
        if (sample.sequence < next || (activate[slot] && sample.sequence < *activate[slot]))
            return false;
        if (queue.size() >= maxLead || sample.sequence - next >= maxLead ||
            (!queue.empty() && sample.sequence <= queue.back().sequence))
            throw std::runtime_error("Invalid lockstep input sequence");
        queue.push_back(sample);
        return true;
    }
    bool shouldPark(unsigned slot, Clock::time_point now, bool stable = true) {
        auto& since = missing.at(slot);
        // Local floor loading is not evidence of an unresponsive peer.
        if (!stable && since)
            since = std::max(*since, now - grace);
        return stable && since && now - *since >= parkAfter && pending[slot].empty();
    }
    static Writer input(std::string_view run, const InputSample& sample) {
        Writer w(Message::lockstepInput);
        w.string(run);
        writeInput(w, sample);
        return w;
    }
    std::optional<Frame> assemble(unsigned players, std::uint32_t tick, unsigned active,
                                  Clock::time_point now) {
        if (pending[0].empty())
            return {};
        bool waiting = false;
        for (unsigned i = 1; i < players; ++i) {
            if (activate[i] && tick >= *activate[i])
                active |= 1u << i;
            if (!(active & (1u << i)))
                continue;
            if (!pending[i].empty()) {
                missing[i].reset();
                continue;
            }
            if (!missing[i])
                missing[i] = now;
            waiting |= now - *missing[i] < grace;
        }
        if (waiting)
            return {};
        Frame frame;
        frame.players = players;
        frame.connected = active;
        frame.tick = tick;
        for (unsigned i = 0; i < players; ++i) {
            if (active & (1u << i))
                activate[i].reset();
            auto& queue = pending[i];
            if (queue.empty() || queue.front().sequence > tick)
                continue;
            if (queue.front().sequence != tick)
                throw std::runtime_error("Lockstep input gap");
            frame.inputs[i] = queue.front().input;
            frame.inputRooms[i] = queue.front().room;
            queue.pop_front();
        }
        frame.action.swap(scheduled);
        return frame;
    }
    Writer encode(std::string_view run, const Frame& frame) const {
        // History retains the allocated buffer, including unused capacity.
        constexpr auto header = 1 + 2 + 8 + 2 + 4; // type, run length, digest, seats, action length
        constexpr auto room = 4 + 2 + 1 + 4 + 1;   // epoch, index, dimension, intro serial/active
        constexpr auto player = 4 + inputWireSize + 1 + room + 1; // sequence, sample, room, command
        Writer w(Message::lockstepFrame,
                 header + run.size() + player * frame.players + frame.action.size());
        w.string(run);
        w.u64(digest);
        w.u8(frame.connected);
        w.u8(frame.assisted);
        for (unsigned i = 0; i < frame.players; ++i) {
            writeInput(w, {frame.tick, frame.inputs[i], frame.inputRooms[i]});
            w.u8(static_cast<unsigned>(frame.commands[i]));
        }
        w.blob({reinterpret_cast<const std::uint8_t*>(frame.action.data()), frame.action.size()});
        return w;
    }
    void receive(Reader& r, std::string_view run, unsigned players, unsigned bots,
                 std::uint32_t next) {
        if (r.string() != run || confirmed.size() >= maxBuffered)
            throw std::runtime_error("Unexpected lockstep frame");
        Confirmed value{{}, r.u64()};
        auto& frame = value.frame;
        frame.players = players;
        frame.connected = r.u8();
        frame.assisted = r.u8();
        if (!(frame.connected & 1) || (frame.connected & frame.assisted) ||
            (frame.assisted & bots) != bots ||
            (frame.connected | frame.assisted) >= (1u << players))
            throw std::runtime_error("Invalid lockstep roster");
        frame.tick = next + confirmed.size();
        for (unsigned i = 0; i < players; ++i) {
            const auto sample = readInput(r);
            const auto command = static_cast<Command>(r.u8());
            if (sample.sequence != frame.tick || command > Command::saveExit ||
                (i && command == Command::saveExit))
                throw std::runtime_error("Invalid lockstep frame");
            frame.inputs.at(i) = sample.input;
            frame.inputRooms[i] = sample.room;
            frame.commands[i] = command;
        }
        const auto bytes = r.blobView(maxCommunicationSize);
        frame.action.assign(bytes.begin(), bytes.end());
        r.finish();
        confirmed.push_back(std::move(value));
    }
    std::optional<Frame> take(std::uint32_t next) {
        if (blocked || confirmed.empty())
            return {};
        const auto& value = confirmed.front();
        if (value.frame.tick != next)
            throw std::runtime_error("Lockstep frame gap");
        if (value.previousDigest != digest)
            throw Desync("Lockstep desync tick=" + std::to_string(next - 1) + " host=" +
                         std::to_string(value.previousDigest) + " local=" + std::to_string(digest));
        auto result = std::move(confirmed.front().frame);
        confirmed.pop_front();
        return result;
    }
};
} // namespace isaac::lan
