#pragma once
#include "net/protocol.h"
#include <algorithm>
#include <array>
#include <optional>

namespace isaac::engine::native_completion {
// Repentance+/Repentance persistent event IDs, in completion_widget.anm2 layer order. Paper
// represents Delirium. Alternate bodies share their starting character's record.
// The low two bits are single-player marks; official online marks occupy
// higher bits and must not be rendered as single-player completion.
inline constexpr std::array<std::array<unsigned, 12>, 41> counters{{
    {173, 27, 41, 55, 69, 83, 97, 116, 130, 144, 423, 457},       // 0
    {174, 28, 42, 56, 70, 84, 98, 117, 131, 145, 424, 458},       // 1
    {175, 29, 43, 57, 71, 85, 99, 118, 132, 146, 425, 459},       // 2
    {176, 30, 44, 58, 72, 86, 100, 119, 133, 147, 426, 460},      // 3
    {177, 31, 45, 59, 73, 87, 101, 120, 134, 148, 427, 461},      // 4
    {178, 32, 46, 60, 74, 88, 102, 121, 135, 149, 428, 462},      // 5
    {179, 33, 47, 61, 75, 89, 103, 122, 136, 150, 429, 463},      // 6
    {180, 34, 48, 62, 76, 90, 104, 123, 137, 151, 430, 464},      // 7
    {181, 35, 49, 63, 77, 91, 105, 124, 138, 152, 431, 465},      // 8
    {182, 36, 50, 64, 78, 92, 106, 125, 139, 153, 432, 466},      // 9
    {183, 37, 51, 65, 79, 93, 107, 126, 140, 154, 433, 467},      // 10
    {181, 35, 49, 63, 77, 91, 105, 124, 138, 152, 431, 465},      // 11
    {176, 30, 44, 58, 72, 86, 100, 119, 133, 147, 426, 460},      // 12
    {184, 38, 52, 66, 80, 94, 108, 127, 141, 155, 434, 468},      // 13
    {185, 39, 53, 67, 81, 95, 109, 128, 142, 156, 435, 469},      // 14
    {186, 40, 54, 68, 82, 96, 110, 129, 143, 157, 436, 470},      // 15
    {213, 203, 204, 205, 206, 207, 208, 209, 210, 211, 437, 471}, // 16
    {213, 203, 204, 205, 206, 207, 208, 209, 210, 211, 437, 471}, // 17
    {404, 214, 233, 252, 271, 290, 309, 328, 347, 366, 438, 472}, // 18
    {405, 215, 234, 253, 272, 291, 310, 329, 348, 367, 439, 473}, // 19
    {405, 215, 234, 253, 272, 291, 310, 329, 348, 367, 439, 473}, // 20
    {406, 216, 235, 254, 273, 292, 311, 330, 349, 368, 440, 474}, // 21
    {407, 217, 236, 255, 274, 293, 312, 331, 350, 369, 441, 475}, // 22
    {408, 218, 237, 256, 275, 294, 313, 332, 351, 370, 442, 476}, // 23
    {409, 219, 238, 257, 276, 295, 314, 333, 352, 371, 443, 477}, // 24
    {410, 220, 239, 258, 277, 296, 315, 334, 353, 372, 444, 478}, // 25
    {411, 221, 240, 259, 278, 297, 316, 335, 354, 373, 445, 479}, // 26
    {412, 222, 241, 260, 279, 298, 317, 336, 355, 374, 446, 480}, // 27
    {413, 223, 242, 261, 280, 299, 318, 337, 356, 375, 447, 481}, // 28
    {414, 224, 243, 262, 281, 300, 319, 338, 357, 376, 448, 482}, // 29
    {415, 225, 244, 263, 282, 301, 320, 339, 358, 377, 449, 483}, // 30
    {416, 226, 245, 264, 283, 302, 321, 340, 359, 378, 450, 484}, // 31
    {417, 227, 246, 265, 284, 303, 322, 341, 360, 379, 451, 485}, // 32
    {418, 228, 247, 266, 285, 304, 323, 342, 361, 380, 452, 486}, // 33
    {419, 229, 248, 267, 286, 305, 324, 343, 362, 381, 453, 487}, // 34
    {420, 230, 249, 268, 287, 306, 325, 344, 363, 382, 454, 488}, // 35
    {421, 231, 250, 269, 288, 307, 326, 345, 364, 383, 455, 489}, // 36
    {422, 232, 251, 270, 289, 308, 327, 346, 365, 384, 456, 490}, // 37
    {414, 224, 243, 262, 281, 300, 319, 338, 357, 376, 448, 482}, // 38
    {422, 232, 251, 270, 289, 308, 327, 346, 365, 384, 456, 490}, // 39
    {420, 230, 249, 268, 287, 306, 325, 344, 363, 382, 454, 488}, // 40
}};
inline constexpr auto bitCounters = [] {
    std::array<bool, lan::Progress{}.counters.size()> result{};
    for (const auto& character : counters)
        for (auto id : character)
            result[id] = true;
    return result;
}();
// Native descriptor order differs from completion_widget.anm2 layer order.
struct Award {
    unsigned counter, achievement;
};
inline constexpr unsigned eventCount = 15, descriptorCount = 18;
using CharacterAwards = std::array<Award, descriptorCount>;
static_assert(sizeof(CharacterAwards) == 0x90);
enum Event : unsigned {
    heartEvent = 0,
    isaacEvent = 1,
    satanEvent = 2,
    blueBabyEvent = 4,
    lambEvent = 5,
    megaSatanEvent = 6,
    hushEvent = 9,
    motherEvent = 13,
    beastEvent = 14,
    taintedCloset = 15
};
inline constexpr unsigned normalBits = 1, hardBits = 3;
inline constexpr unsigned lazarus = 8, bethanyUnlock = 404;
inline constexpr unsigned megaBlast = 276, somethingWicked = 346, somethingWickedPlus = 347,
                          megaMush = 547, deathCertificate = 636;
inline constexpr bool earnsBethany(unsigned event) {
    // Native Lazarus without a prior revival, on a qualifying hard-mode victory.
    return event == heartEvent || event == isaacEvent || event == satanEvent ||
           event == blueBabyEvent || event == lambEvent || event == megaSatanEvent ||
           event == hushEvent || event == motherEvent || event == beastEvent;
}
inline constexpr std::uint32_t available = 1u << 24;
inline std::uint32_t preview(unsigned character, const lan::Progress& progress) {
    if (character >= counters.size())
        return 0;
    std::uint32_t result = available;
    for (unsigned layer = 0; layer < counters[character].size(); ++layer)
        result |= std::min(2u, progress.counters[counters[character][layer]] & 3u) << (2 * layer);
    return result;
}
inline std::optional<std::array<std::uint8_t, 12>> layers(std::uint32_t preview) {
    if (!(preview & available) || (preview & ~(available | (available - 1))))
        return {};
    std::array<std::uint8_t, 12> result;
    for (unsigned i = 0; i < result.size(); ++i) {
        result[i] = (preview >> (2 * i)) & 3;
        if (result[i] > 2)
            return {};
    }
    return result;
}
} // namespace isaac::engine::native_completion
