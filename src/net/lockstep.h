#pragma once
#include "net/messages.h"
#include <algorithm>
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
    std::string scheduled;
    std::uint64_t digest = 0;

  public:
    // A transport failure may reclaim the seat. Protocol and digest failures
    // must not trigger an automatic reload of a potentially divergent run.
    bool reconnectable = true;
    std::optional<Start> checkpoint;
    struct Desync : std::runtime_error {
        using std::runtime_error::runtime_error;
    };
    static constexpr std::uint32_t checkPeriod = 30;
    // The guest must keep one round trip of inputs in flight. The two
    // simulation boundaries add up to two steps of scheduling delay. Never
    // discard queued inputs if an improved path reduces the desired lead.
    static bool canSubmit(std::uint32_t sequence, std::uint32_t next, int roundTripMs) {
        const auto ms = static_cast<std::uint32_t>(std::max(0, roundTripMs));
        const auto inFlight = (ms * stepsPerSecond + 999) / 1000;
        return sequence - next < std::clamp(inFlight + schedulingSteps, minLead, maxLead);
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
    void submit(unsigned slot, std::uint32_t next, const InputSample& sample) {
        auto& queue = pending.at(slot);
        if (queue.size() >= maxLead || sample.sequence != next + queue.size())
            throw std::runtime_error("Invalid lockstep input sequence");
        queue.push_back(sample);
    }
    static Writer input(std::string_view run, const InputSample& sample) {
        Writer w(Message::lockstepInput);
        w.string(run);
        writeInput(w, sample);
        return w;
    }
    std::optional<Frame> assemble(unsigned players, std::uint32_t tick) {
        for (unsigned i = 0; i < players; ++i)
            if (pending.at(i).empty())
                return {};
        Frame frame;
        frame.players = players;
        frame.connected = (1u << players) - 1;
        frame.tick = tick;
        for (unsigned i = 0; i < players; ++i) {
            auto& queue = pending[i];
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
        Writer w(Message::lockstepFrame);
        w.string(run);
        w.u64(digest);
        for (unsigned i = 0; i < frame.players; ++i) {
            writeInput(w, {frame.tick, frame.inputs[i], frame.inputRooms[i]});
            w.u8(static_cast<unsigned>(frame.commands[i]));
        }
        w.blob({reinterpret_cast<const std::uint8_t*>(frame.action.data()), frame.action.size()});
        return w;
    }
    void receive(Reader& r, std::string_view run, unsigned players, std::uint32_t next,
                 std::uint32_t submitted) {
        if (r.string() != run || confirmed.size() >= maxLead ||
            next + confirmed.size() >= submitted)
            throw std::runtime_error("Unexpected lockstep frame");
        Confirmed value{{}, r.u64()};
        auto& frame = value.frame;
        frame.players = players;
        frame.connected = (1u << players) - 1;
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
        if (confirmed.empty())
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
