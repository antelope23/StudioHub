#include "StudioVocalStretch.h"
#include "StrictJSON.hpp"

#include <memory>

struct StudioVocalWarpMap {
    std::vector<StudioVocalWarpAnchor> anchors;
};

StudioVocalWarpMap *studio_vocal_warp_open(const char *path, char *error, size_t capacity) {
    using namespace studio::vocal;
    try {
        if (!path) throw std::invalid_argument("Provide a WarpMap JSON path.");
        const auto json = strictJSON(path, 16 * 1024 * 1024);
        if (!json.is_array() || json.size() < 2) throw std::invalid_argument("A WarpMap requires at least two anchors.");
        auto map = std::make_unique<StudioVocalWarpMap>();
        map->anchors.reserve(json.size());
        for (const auto &item : json) {
            requireFields(item, {"src_sec", "dst_sec", "kind"});
            const auto &kind = item.at("kind");
            StudioVocalWarpKind category;
            if (kind == "breath") category = STUDIO_VOCAL_BREATH;
            else if (kind == "consonant") category = STUDIO_VOCAL_CONSONANT;
            else if (kind == "vowel") category = STUDIO_VOCAL_VOWEL;
            else throw std::invalid_argument("Unknown WarpMap anchor kind.");
            map->anchors.push_back({number(item, "src_sec"), number(item, "dst_sec"), category});
        }
        return map.release();
    } catch (const std::exception &e) {
        setError(error, capacity, e.what());
        return nullptr;
    }
}

const StudioVocalWarpAnchor *studio_vocal_warp_anchors(const StudioVocalWarpMap *map, size_t *count) {
    if (count) *count = map ? map->anchors.size() : 0;
    return map ? map->anchors.data() : nullptr;
}

void studio_vocal_warp_destroy(StudioVocalWarpMap *map) { delete map; }
