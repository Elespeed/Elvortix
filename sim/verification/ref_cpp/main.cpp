#include "renderer.hpp"

#include <iomanip>
#include <iostream>
#include <optional>
#include <set>
#include <sstream>

#ifndef GPU_REF_GIT_SHA
#define GPU_REF_GIT_SHA "0000000000000000000000000000000000000000"
#endif

namespace {

namespace fs = std::filesystem;
using namespace ref;
using Bytes = std::vector<uint8_t>;

struct PlaneFormat {
    const char* key;
    const char* label;
    int width, height, bytes;
    size_t size() const { return size_t(width) * height * bytes; }
};

constexpr PlaneFormat formats[] = {
    {"rgb565", "RGB565", width, height, 2},
    {"z16", "Z16", width, height, 2},
    {"rgb332", "RGB332", 2 * width, 2 * height, 1},
};

std::string hex(uint32_t value, int digits) {
    std::ostringstream result;
    result << "0x" << std::hex << std::setfill('0') << std::setw(digits) << value;
    return result.str();
}

std::string artifact(unsigned id, const PlaneFormat& format) {
    return "frame_" + std::to_string(id) + "_" + format.key + ".bin";
}

uint32_t crc32(const Bytes& data) {
    uint32_t crc = 0xffffffff;
    for (auto byte : data) {
        crc ^= byte;
        for (int bit = 0; bit < 8; ++bit) {
            const uint32_t lsb_mask = 0u - (crc & 1u);
            crc = (crc >> 1) ^ (0xedb88320u & lsb_mask);
        }
    }
    return crc ^ 0xffffffff;
}

Bytes little_endian(const Plane& pixels) {
    Bytes data;
    data.reserve(2 * pixels.size());
    for (uint16_t value : pixels) {
        data.push_back(value & 255);
        data.push_back(value >> 8);
    }
    return data;
}

Bytes scanout(const Plane& colors) {
    Bytes data(formats[2].size());
    for (int y = 0; y < 2 * height; ++y)
        for (int x = 0; x < 2 * width; ++x)
            data[y * (2 * width) + x] = rgb332(colors[(y / 2) * width + x / 2]);
    return data;
}

template<typename T>
void write(const fs::path& path, const T& data) {
    std::ofstream stream(path, std::ios::binary);
    if (!stream.write(reinterpret_cast<const char*>(data.data()), data.size()).flush())
        throw std::runtime_error("could not write: " + path.string());
}

void render_frame(std::ostream& out, Renderer& renderer, const Json& frame, unsigned id, const fs::path& dir) {
    const bool video = frame.at("check_video").as<bool>();
    if (const auto* clear = frame.find("clear"); clear && !std::holds_alternative<std::nullptr_t>(clear->data)) {
        renderer.clear(clear->at("color_en").as<bool>(), clear->at("z_en").as<bool>(),
                       number(clear->at("rgb565"), 65535));
    }
    const auto& commands = frame.at("commands").as<Json::Array>();
    for (size_t i = 0; i < commands.size(); ++i) {
        try {
            const bool presenting = commands[i].at("op").as<std::string>() == "present";
            if (presenting != (i + 1 == commands.size()))
                throw std::runtime_error("frame requires exactly one terminal present");
            command(renderer, commands[i]);
        } catch (const std::exception& e) {
            throw std::runtime_error("command " + std::to_string(i + 1) + ": " + e.what());
        }
    }
    if (commands.empty()) throw std::runtime_error("frame requires a terminal present");

    const std::array<Bytes, 3> planes = {little_endian(renderer.color()), little_endian(renderer.depth()),
                                        video ? scanout(renderer.color()) : Bytes{}};
    out << "    {\n      \"frame_id\": " << id << ",\n      \"page\": " << renderer.front_page()
        << ",\n      \"render_cycles\": 0";
    for (size_t i = 0; i < planes.size(); ++i) {
        const auto name = artifact(id, formats[i]);
        if (!planes[i].empty()) write(dir / name, planes[i]);
        else fs::remove(dir / name);
        out << ",\n      \"" << formats[i].key << "_crc32\": "
            << (planes[i].empty() ? "null" : quote(hex(crc32(planes[i]), 8)))
            << ",\n      \"" << formats[i].key << "_diff_count\": 0";
    }
    out << ",\n      \"video_timing_diff_count\": 0,\n      \"first_diff\": null,\n      \"artifacts\": {";
    for (size_t i = 0; i < (video ? 3u : 2u); ++i) {
        out << (i ? ", " : "") << quote(std::string(formats[i].key) + "_bin")
            << ": " << quote(artifact(id, formats[i]));
    }
    out << "}\n    }";
}

void render(const fs::path& scene_file, const fs::path& dir, const fs::path& rom) {
    std::ifstream input(scene_file, std::ios::binary);
    if (!input) throw std::runtime_error("could not open scene: " + scene_file.string());
    const std::string source((std::istreambuf_iterator<char>(input)), {});
    const auto scene = JsonParser(source).parse();
    if (number(scene.at("schema_version")) != 1) throw std::runtime_error("unsupported scene schema_version");
    const auto& frames = scene.at("frames").as<Json::Array>();
    if (frames.empty()) throw std::runtime_error("scene requires at least one frame");
    Renderer renderer(rom);
    if (const auto* textures = scene.find("textures")) {
        for (const auto& texture : textures->as<Json::Array>()) {
            const auto& kind = texture.at("kind").as<std::string>();
            if (kind != "checker" && kind != "upload_checker")
                throw std::runtime_error("unsupported texture kind: " + kind);
            if (const auto* phase = texture.find("phase")) {
                renderer.upload_checker(number(*phase, 1));
            } else {
                throw std::runtime_error("checker texture requires phase");
            }
        }
    }
    std::ostringstream out;
    out << "{\n  \"schema_version\": 1,\n  \"scene_id\": " << quote(scene.at("scene_id").as<std::string>())
        << ",\n  \"seed\": " << number(scene.at("seed"))
        << ",\n  \"producer\": \"gpu_ref_cpp\",\n  \"status\": \"PASS\",\n  \"git_sha\": " << quote(GPU_REF_GIT_SHA)
        << ",\n  \"clock_mode\": " << quote(scene.at("clock_mode").as<std::string>())
        << ",\n  \"protocol_checks\": {\"total\": 0, \"failures\": 0, \"first_error\": null},\n  \"frames\": [\n";
    fs::create_directories(dir);
    std::set<unsigned> ids;
    for (const auto& frame : frames) {
        const unsigned id = number(frame.at("frame_id"), UINT32_MAX);
        if (ids.count(id)) throw std::runtime_error("duplicate frame_id: " + std::to_string(id));
        if (!ids.empty()) out << ",\n";
        ids.insert(id);
        try {
            render_frame(out, renderer, frame, id, dir);
        } catch (const std::exception& e) {
            throw std::runtime_error("frame " + std::to_string(id) + ": " + e.what());
        }
    }
    out << "\n  ]\n}\n";
    write(dir / "result.json", out.str());
}

Bytes read_plane(const fs::path& path, size_t size) {
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    if (!input) throw std::runtime_error("missing plane: " + path.string());
    if (input.tellg() != std::streamoff(size)) throw std::runtime_error("invalid plane size: " + path.string());
    input.seekg(0);
    Bytes data(size);
    if (!input.read(reinterpret_cast<char*>(data.data()), size))
        throw std::runtime_error("could not read plane: " + path.string());
    return data;
}

struct Diff {
    unsigned id;
    PlaneFormat format;
    size_t pixel;
    int got, expected;

    std::string json() const {
        std::ostringstream out;
        out << "{\"frame_id\": " << id << ", \"plane\": " << quote(format.label)
            << ", \"x\": " << pixel % format.width << ", \"y\": " << pixel / format.width
            << ", \"got\": " << quote(hex(got, 2 * format.bytes))
            << ", \"expected\": " << quote(hex(expected, 2 * format.bytes)) << '}';
        return out.str();
    }
};

std::set<unsigned> frame_ids(const fs::path& dir) {
    std::set<unsigned> ids;
    for (const auto& item : fs::directory_iterator(dir)) {
        const auto name = item.path().filename().string();
        for (const auto& format : formats) {
            const std::string suffix = "_" + std::string(format.key) + ".bin";
            if (name.size() <= 6 + suffix.size() || name.compare(0, 6, "frame_") != 0 ||
                name.compare(name.size() - suffix.size(), suffix.size(), suffix) != 0) continue;
            ids.insert(unsigned_number(std::string_view(name).substr(6, name.size() - 6 - suffix.size()), UINT32_MAX));
        }
    }
    return ids;
}

int compare(const fs::path& got_dir, const fs::path& expected_dir, unsigned count, const fs::path& report) {
    auto ids = frame_ids(expected_dir);
    const auto got_ids = frame_ids(got_dir);
    ids.insert(got_ids.begin(), got_ids.end());
    if (!count || ids.size() != count)
        throw std::runtime_error("expected " + std::to_string(count) + " unique frame IDs, found " + std::to_string(ids.size()));

    std::array<uint64_t, 3> totals{};
    std::optional<Diff> first;
    std::ostringstream frames;
    bool comma = false;
    for (unsigned id : ids) {
        if (comma) frames << ",\n";
        comma = true;
        frames << "    {\"frame_id\": " << id;
        std::optional<Diff> frame_first;
        for (size_t i = 0; i < totals.size(); ++i) {
            const auto& format = formats[i];
            const auto name = artifact(id, format);
            const auto got_file = got_dir / name, exp_file = expected_dir / name;
            size_t differences = 0;
            if (format.bytes != 1 || fs::exists(got_file) || fs::exists(exp_file)) {
                const auto got = read_plane(got_file, format.size());
                const auto expected = read_plane(exp_file, format.size());
                const auto pixel = [&](const Bytes& data, size_t n) {
                    return format.bytes == 2 ? data[n] | (data[n + 1] << 8) : data[n];
                };
                for (size_t n = 0; n < got.size(); n += format.bytes) {
                    const int a = pixel(got, n), b = pixel(expected, n);
                    if (a == b) continue;
                    ++differences;
                    if (!frame_first) frame_first = Diff{id, format, n / format.bytes, a, b};
                }
            }
            totals[i] += differences;
            frames << ", \"" << format.key << "_diff_count\": " << differences;
        }
        if (!first) first = frame_first;
        frames << ", \"first_diff\": " << (frame_first ? frame_first->json() : "null") << '}';
    }
    std::ostringstream out;
    out << "{\n  \"schema_version\": 1,\n  \"status\": " << quote(first ? "FAIL" : "PASS");
    for (size_t i = 0; i < totals.size(); ++i)
        out << ",\n  \"" << formats[i].key << "_diff_count\": " << totals[i];
    out << ",\n  \"total_diff_count\": " << totals[0] + totals[1] + totals[2]
        << ",\n  \"first_diff\": " << (first ? first->json() : "null")
        << ",\n  \"frames\": [\n" << frames.str() << "\n  ]\n}\n";
    if (!report.empty()) write(report, out.str());
    std::cout << out.str();
    return first ? 1 : 0;
}

}  // namespace

int main(int argc, char** argv) {
    try {
        if ((argc == 5 || argc == 7) && std::string_view(argv[1]) == "--scene" &&
            std::string_view(argv[3]) == "--out-dir" &&
            (argc == 5 || std::string_view(argv[5]) == "--hex-dir")) {
            render(argv[2], argv[4], argc == 7 ? argv[6] : "rtl/gpu_pico/components/rasterizer");
            return 0;
        }
        if ((argc == 6 || argc == 8) && std::string_view(argv[1]) == "--compare" &&
            std::string_view(argv[4]) == "--frames" &&
            (argc == 6 || std::string_view(argv[6]) == "--out")) {
            return compare(argv[2], argv[3], unsigned_number(argv[5], UINT32_MAX), argc == 8 ? argv[7] : "");
        }
        std::cerr << "Usage:\n  gpu_ref_cpp --scene <scene.json> --out-dir <dir> [--hex-dir <dir>]\n"
                     "  gpu_ref_cpp --compare <got_dir> <expected_dir> --frames <N> [--out <diff.json>]\n";
    } catch (const std::exception& e) {
        std::cerr << "gpu_ref_cpp: " << e.what() << '\n';
    }
    return 2;
}
