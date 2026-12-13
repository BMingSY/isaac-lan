#pragma once
namespace isaac::engine::native_room_queries {
struct Bindings {
    unsigned findType;
    unsigned hasType;
    unsigned birthright;
    unsigned hasBirthright;
    unsigned trinket;
    bool trinketReturnsPointer;
    unsigned trinketMultiplier;
};
extern const Bindings bindings;
} // namespace isaac::engine::native_room_queries
