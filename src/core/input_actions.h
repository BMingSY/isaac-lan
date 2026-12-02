#pragma once
// LAN action IDs. The first sixteen match both games' compact input frame;
// version backends adapt differing native UI actions (for example Repentance restart).
namespace isaac::input::action {
inline constexpr int moveLeft = 0, moveRight = 1, moveUp = 2, moveDown = 3;
inline constexpr int shootLeft = 4, shootRight = 5, shootUp = 6, shootDown = 7;
inline constexpr int bomb = 8, item = 9, pillCard = 10;
inline constexpr int drop = 11;
inline constexpr int menuPause = 12, map = 13, menuConfirm = 14, menuBack = 15;
inline constexpr int restart = 18, emote = 30;
inline constexpr int menuLeft = 20, menuRight = 21, menuUp = 22, menuDown = 23;
inline constexpr int menuRightShoulder = 25;
} // namespace isaac::input::action
