#pragma once

#include <json.hpp>

#include <cmath>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <initializer_list>
#include <iterator>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

namespace studio::vocal {

using JSON = nlohmann::json;

inline std::string readFile(const std::filesystem::path &path, size_t maxBytes) {
    const auto size = std::filesystem::file_size(path);
    if (size == 0 || size > maxBytes) throw std::invalid_argument("File size is outside the supported range.");
    std::ifstream file(path, std::ios::binary);
    if (!file) throw std::runtime_error("Could not open " + path.string());
    std::string data(size, '\0');
    if (!file.read(data.data(), static_cast<std::streamsize>(size)) || file.peek() != EOF) {
        throw std::runtime_error("Could not read " + path.string());
    }
    return data;
}

inline JSON strictJSONText(const std::string &data) {
    if (data.find('\0') != std::string::npos) throw std::invalid_argument("Expected UTF-8 JSON.");
    std::vector<std::set<std::string>> objects;
    return JSON::parse(data, [&](int depth, JSON::parse_event_t event, JSON &value) {
        if (depth > 32) throw std::invalid_argument("JSON nesting is too deep.");
        if (event == JSON::parse_event_t::object_start) objects.emplace_back();
        if (event == JSON::parse_event_t::object_end) objects.pop_back();
        if (event == JSON::parse_event_t::key && !objects.back().insert(value.get<std::string>()).second) {
            throw std::invalid_argument("Duplicate JSON key: " + value.get<std::string>());
        }
        return true;
    });
}

inline JSON strictJSON(const std::filesystem::path &path, size_t maxBytes) {
    return strictJSONText(readFile(path, maxBytes));
}

inline void requireFields(const JSON &object, std::initializer_list<const char *> keys) {
    if (!object.is_object() || object.size() != keys.size()) throw std::invalid_argument("Unexpected JSON fields.");
    for (const auto *key : keys) {
        if (!object.contains(key)) throw std::invalid_argument(std::string("Missing JSON field: ") + key);
    }
}

inline const JSON &requireArray(const JSON &value, size_t count) {
    if (!value.is_array() || value.size() != count) throw std::invalid_argument("Unexpected JSON array length.");
    return value;
}

inline double number(const JSON &object, const char *key) {
    const auto &item = object.at(key);
    if (!item.is_number()) throw std::invalid_argument(std::string("Expected a number for ") + key);
    const double value = item.get<double>();
    if (!std::isfinite(value)) throw std::invalid_argument(std::string("Expected a finite value for ") + key);
    return value;
}

inline void setError(char *buffer, size_t capacity, const char *message) noexcept {
    if (buffer && capacity > 0) std::snprintf(buffer, capacity, "%s", message);
}

}
