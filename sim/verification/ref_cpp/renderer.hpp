#pragma once

#include "json.hpp"

#include <array>
#include <filesystem>

namespace ref {

constexpr int width = 320, height = 240;
constexpr uint64_t solid = 0x7670767076737673;
constexpr uint64_t textured = 0x7670767073717371;
constexpr uint64_t add_dest = 0x7670967076737673;

using Plane = std::vector<uint16_t>;
using Color = std::array<int, 4>;

struct Vertex {
    int x, y, z, q, s, t;
    uint32_t rgba, rgba1 = 0;
};

class Renderer {
public:
    explicit Renderer(const std::filesystem::path& hex_dir);
    void clear(bool color, bool depth, uint16_t rgb);
    void draw(std::array<Vertex, 3> vertices);
    void raw(unsigned reg, uint64_t data);
    void upload_checker(unsigned phase);
    void present() { front_ = 1 - front_; }

    unsigned front_page() const { return front_; }
    const Plane& color() const { return pages_[front_]; }
    const Plane& depth() const { return depth_; }

private:
    static constexpr unsigned tex_begin = 0xc0000, tex_end = 0xc8000, mem_end = 0xc9000;
    std::array<uint64_t, 512> area_rom_;
    std::array<uint64_t, 1024> q_rom_;
    std::array<Plane, 2> pages_{Plane(width * height), Plane(width * height)};
    Plane depth_ = Plane(width * height);
    std::array<uint16_t, mem_end - tex_begin> memory_{};
    std::array<std::array<Color, 1024>, 2> palette_{};
    std::array<bool, 2> palette_loaded_{};
    std::array<Vertex, 3> vertices_{};
    unsigned vertex_slot_ = 0;
    unsigned front_ = 0;
    unsigned mem_addr_ = 0;
    uint64_t colors_ = 0, st_ = 0, const_colors_ = 0;
    uint64_t mode_ = 0, tex_ = 0, combiner_ = textured;

    Color sample(int s, int t, unsigned q) const;
    void load_palette(unsigned slot, unsigned base);
    void set_texture(uint64_t data);
    void set_combiner(uint64_t data);
};

uint8_t rgb332(uint16_t pixel);
Vertex parse_vertex(const Json& value);
void command(Renderer& renderer, const Json& value);

}  // namespace ref
