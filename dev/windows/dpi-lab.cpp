// SPDX-License-Identifier: GPL-3.0-or-later
// Development-only DPI setup on an isolated single-display CI runner.
// Private DisplayConfig packet types are confined to this test tool.
// See https://github.com/lihas/windows-DPI-scaling-sample for packet layout.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <algorithm>
#include <array>
#include <cstdio>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
constexpr std::array<int, 12> scales{100,125,150,175,200,225,250,300,350,400,450,500};
struct GetScale {
    DISPLAYCONFIG_DEVICE_INFO_HEADER header;
    INT32 minimum, current, maximum;
};
struct SetScale {
    DISPLAYCONFIG_DEVICE_INFO_HEADER header;
    INT32 relative;
};
static_assert(sizeof(GetScale) == 32 && sizeof(SetScale) == 24,
              "Unexpected Windows SDK packet ABI");

void require(LONG result, const char* operation) {
    if (result != ERROR_SUCCESS) {
        fprintf(stderr, "%s failed: %ld\n", operation, result);
        throw std::runtime_error(operation);
    }
}

DISPLAYCONFIG_PATH_SOURCE_INFO single_source() {
    UINT32 path_count = 0, mode_count = 0;
    for (int retry = 0; retry < 5; ++retry) {
        require(GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &path_count, &mode_count),
                "GetDisplayConfigBufferSizes");
        std::vector<DISPLAYCONFIG_PATH_INFO> paths(path_count);
        std::vector<DISPLAYCONFIG_MODE_INFO> modes(mode_count);
        LONG result = QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &path_count, paths.data(),
                                         &mode_count, modes.data(), nullptr);
        if (result == ERROR_INSUFFICIENT_BUFFER) continue;
        require(result, "QueryDisplayConfig");
        if (path_count != 1)
            throw std::runtime_error("DPI lab requires exactly one active display path");
        return paths[0].sourceInfo;
    }
    throw std::runtime_error("Display topology did not stabilize");
}

GetScale query(const DISPLAYCONFIG_PATH_SOURCE_INFO& source) {
    GetScale packet{};
    packet.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-3);
    packet.header.size = sizeof(packet);
    packet.header.adapterId = source.adapterId;
    packet.header.id = source.id;
    require(DisplayConfigGetDeviceInfo(&packet.header), "Query display scale");
    const int recommended = -packet.minimum;
    const int current = recommended+packet.current;
    const int maximum = recommended+packet.maximum;
    if (recommended < 0 || recommended >= static_cast<int>(scales.size()) ||
        current < 0 || current >= static_cast<int>(scales.size()) ||
        maximum < current || maximum >= static_cast<int>(scales.size()))
        throw std::runtime_error("Unrecognized display scale range");
    return packet;
}

int run(int argc, wchar_t** argv) {
    const auto source = single_source();
    const auto info = query(source);
    const int current = scales[-info.minimum+info.current];
    if (argc == 2 && std::wstring(argv[1]) == L"query") {
        printf("%d\n", current);
        return 0;
    }
    if (argc != 3 || std::wstring(argv[1]) != L"set")
        throw std::runtime_error("Usage: dpi-lab query | set PERCENT");
    const int target = std::stoi(argv[2]);
    auto found = std::find(scales.begin(), scales.end(), target);
    if (found == scales.end()) throw std::runtime_error("Unsupported scale step");
    const auto relative = static_cast<int>(found-scales.begin())+info.minimum;
    if (relative < info.minimum || relative > info.maximum)
        throw std::runtime_error("Requested scale is unavailable on this display");
    SetScale packet{};
    packet.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-4);
    packet.header.size = sizeof(packet);
    packet.header.adapterId = source.adapterId;
    packet.header.id = source.id;
    packet.relative = relative;
    if (relative != info.current)
        require(DisplayConfigSetDeviceInfo(&packet.header), "Set display scale");
    for (int i = 0; i < 50; ++i) {
        if (query(source).current == relative) {
            printf("Display scale %d%% -> %d%%\n", current, target);
            return 0;
        }
        Sleep(100);
    }
    throw std::runtime_error("Display scale did not settle");
}
} // namespace

int wmain(int argc, wchar_t** argv) {
    try {
        return run(argc, argv);
    } catch (const std::exception& error) {
        fprintf(stderr, "DPI lab: %s\n", error.what());
        return 1;
    }
}
