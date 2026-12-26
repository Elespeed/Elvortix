#include "renderer.hpp"

#include <algorithm>
#include <utility>

namespace ref {
namespace {

uint64_t bits(uint64_t value, unsigned start, unsigned size) {
    return (value >> start) & ((uint64_t{1} << size) - 1);
}

int64_t signed_bits(int64_t value, unsigned size) {
    const int64_t low = bits(value, 0, size);
    const int64_t sign = int64_t{1} << (size - 1);
    return (low ^ sign) - sign;
}

// 负数右移向负无穷取整，避免依赖 C++17 的实现定义行为。
int64_t floor_shift(int64_t value, unsigned shift) {
    const int64_t scale = int64_t{1} << shift;
    return value / scale - (value % scale < 0);
}

unsigned leading_zeros(uint32_t value, unsigned width) {
    unsigned count = 0;
    for (uint32_t mask = uint32_t{1} << (width - 1); !(value & mask); mask >>= 1) ++count;
    return count;
}

template<size_t N>
std::array<uint64_t, N> read_rom(const std::filesystem::path& file, uint64_t max) {
    std::ifstream input(file);
    std::array<uint64_t, N> rom{};
    std::string word;
    for (auto& entry : rom) {
        if (!(input >> word)) throw std::runtime_error("missing ROM entries: " + file.string());
        entry = unsigned_number(word, max, 16);
    }
    if (input >> word) throw std::runtime_error("extra ROM entries: " + file.string());
    return rom;
}

Color rgba(uint32_t value) {
    return {int(value >> 24), int(bits(value, 16, 8)), int(bits(value, 8, 8)), int(bits(value, 0, 8))};
}

Color constant_color(uint32_t value) {
    return {int(bits(value, 0, 8) / 2), int(bits(value, 8, 8) / 2),
            int(bits(value, 16, 8) / 2), int(bits(value, 24, 8) / 2)};
}

Color promote565(uint16_t value) {
    const auto promote5 = [](int c) { return 4 * c + (c >> 3) + (c >> 4); };
    const int g = bits(value, 5, 6);
    return {promote5(value >> 11), 2 * g + 2 * (g >> 5), promote5(value & 31), 128};
}

bool valid_selector(unsigned selector, bool rgb_c) {
    if (rgb_c) return selector <= 14 && selector != 2 && selector != 9;
    return selector <= 9 && selector != 2;
}

Color pass(uint32_t mode, const std::array<Color, 10>& sources) {
    const auto select = [&](unsigned sel, unsigned lane, bool rgb_c) {
        if (rgb_c) {
            switch (sel) {
            case 8: return sources[1][3];
            case 10: return sources[3][3];
            case 11: return sources[4][3];
            case 12: return sources[0][3];
            case 13: return sources[8][lane];
            case 14: return sources[8][3];
            }
        }
        return sources[sel][lane];
    };
    Color out{};
    for (unsigned lane = 0; lane < out.size(); ++lane) {
        const unsigned base = lane == 3 ? 16 : 0;
        const int a = select(bits(mode, base, 4), lane, false);
        const int b = select(bits(mode, base + 4, 4), lane, false);
        const int c = select(bits(mode, base + 8, 4), lane, lane != 3);
        const int d = select(bits(mode, base + 12, 4), lane, false);
        const int product = signed_bits(floor_shift((a - b) * c, 7), 11);
        out[lane] = std::clamp(product + d, 0, 128);
    }
    return out;
}

uint16_t quantize(Color color, bool dither, int x, int y) {
    constexpr int bayer[4][4] = {{0, 8, 2, 10}, {12, 4, 14, 6}, {3, 11, 1, 9}, {15, 7, 13, 5}};
    if (dither) {
        const int offset = bayer[y & 3][x & 3];
        color[0] += offset >> 2;
        color[1] += offset >> 3;
        color[2] += offset >> 2;
    }
    const auto unorm8 = [](int channel) { return (std::clamp(channel, 0, 128) * 255 + 64) >> 7; };
    return ((unorm8(color[0]) >> 3) << 11) | ((unorm8(color[1]) >> 2) << 5) | (unorm8(color[2]) >> 3);
}

bool depth_pass(unsigned mode, uint16_t z, uint16_t old) {
    switch (mode) {
    case 0: return z < old;
    case 1: return z <= old;
    case 2: return z == old;
    case 3: return z >= old;
    case 4: return z > old;
    case 5: return z != old;
    case 6: return true;
    default: return false;
    }
}

int edge(const Vertex& a, const Vertex& b, int x, int y) {
    return (b.x - a.x) * (y - a.y) - (b.y - a.y) * (x - a.x);
}

struct Gradient {
    int64_t start, dx, dy;
    int64_t at(int x, int y, unsigned size) const { return signed_bits(start + dx * x + dy * y, size); }
};

void check_position(int x, int y) {
    if (x < 0 || y < 0 || x >= 8192 || y >= 4096)
        throw std::runtime_error("BAD_CMD: vertex outside Q12.4 host bounds");
}

int wrap(int uv, unsigned log_size, unsigned mode) {
    const int size = 1 << log_size;
    const int texel = floor_shift(int64_t(uv) * size, 12);
    if (mode == 1) return std::clamp(texel, 0, size - 1);
    if (mode == 0) return bits(texel, 0, log_size);
    const int within = bits(texel, 0, log_size + 1);
    return within < size ? within : 2 * size - 1 - within;
}

}  // namespace

Renderer::Renderer(const std::filesystem::path& hex_dir)
    : area_rom_(read_rom<512>(hex_dir / "recip_area_init.hex", 0xfffffffff)),
      q_rom_(read_rom<1024>(hex_dir / "recip_q_init.hex", 0x3ffff)) {}

void Renderer::clear(bool color, bool depth, uint16_t rgb) {
    if (!color && !depth) throw std::runtime_error("BAD_CMD: CLEAR requires at least one plane");
    if (color) std::fill(pages_[1 - front_].begin(), pages_[1 - front_].end(), rgb);
    if (depth) std::fill(depth_.begin(), depth_.end(), 0);
}

void Renderer::draw(std::array<Vertex, 3> vertices) {
    for (auto& v : vertices) {
        check_position(v.x, v.y);
        v.x = bits(v.x, 4, 10);
        v.y = bits(v.y, 4, 10);
    }
    const auto& [a, b, c] = vertices;
    const int area = edge(a, b, c.x, c.y);
    if (area == 0) return;

    const int x0 = std::min({a.x, b.x, c.x}), y0 = std::min({a.y, b.y, c.y});
    const int x1 = std::min({width - 1, 511, std::max({a.x, b.x, c.x})});
    const int y1 = std::min({height - 1, 255, std::max({a.y, b.y, c.y})});
    const unsigned clz = leading_zeros(area > 0 ? area : -area, 22);
    const uint64_t norm = uint64_t(area > 0 ? area : -area) << clz;
    const auto entry = area_rom_[bits(norm, 12, 9)];
    const int64_t recip = bits(entry, 0, 18) - ((bits(entry, 18, 18) * bits(norm, 3, 9)) >> 9);
    const auto deriv = [&](int64_t numerator) {
        const auto raw = floor_shift(signed_bits(numerator * recip, 47), 22 - clz);
        return signed_bits(area > 0 ? raw : -raw, 32);
    };
    const auto grad = [&](int f0, int f1, int f2, bool color) {
        const int64_t dx = deriv((f1 - f0) * (c.y - a.y) - (f2 - f0) * (b.y - a.y));
        const int64_t dy = deriv((f2 - f0) * (b.x - a.x) - (f1 - f0) * (c.x - a.x));
        const int64_t start = signed_bits(int64_t(f0) * 65536 + dx * (x0 - a.x) + dy * (y0 - a.y), 32);
        if (!color) return Gradient{start, dx, dy};
        return Gradient{floor_shift(start, 8), signed_bits(floor_shift(dx, 8), 16),
                        signed_bits(floor_shift(dy, 8), 16)};
    };
    const auto shade = [&](uint32_t ca, uint32_t cb, uint32_t cc) {
        std::array<Gradient, 4> channel{};
        auto av = rgba(ca), bv = rgba(cb), cv = rgba(cc);
        if (!(mode_ & 1)) bv = cv = av;
        for (size_t i = 0; i < av.size(); ++i) channel[i] = grad(av[i], bv[i], cv[i], true);
        return channel;
    };
    const auto shade0 = shade(a.rgba, b.rgba, c.rgba), shade1 = shade(a.rgba1, b.rgba1, c.rgba1);
    const auto z = grad(a.z, b.z, c.z, false), q = grad(a.q, b.q, c.q, false);
    const auto s = grad(a.s, b.s, c.s, false), t = grad(a.t, b.t, c.t, false);
    auto& page = pages_[1 - front_];
    std::array<Color, 10> sources{};
    sources[4] = constant_color(const_colors_);
    sources[5] = constant_color(const_colors_ >> 32);
    sources[6] = {128, 128, 128, 128};
    const auto top16 = [](int64_t acc) { return int(bits(acc, 16, 16)); };

    for (int y = y0; y <= y1; ++y) {
        for (int x = x0; x <= x1; ++x) {
            if (const int direction = area > 0 ? 1 : -1;
                edge(a, b, x, y) * direction < 0 || edge(b, c, x, y) * direction < 0 ||
                edge(c, a, x, y) * direction < 0) continue;

            const int index = y * width + x, offset_x = x - x0, offset_y = y - y0;
            const uint16_t fragment_z = top16(z.at(offset_x, offset_y, 32));
            if ((mode_ & 4) && !depth_pass(bits(mode_, 13, 3), fragment_z, depth_[index])) continue;
            if (mode_ & 8) depth_[index] = fragment_z;
            if (!(mode_ & 16)) continue;

            for (unsigned channel = 0; channel < 4; ++channel) {
                sources[3][channel] = std::clamp<int64_t>(floor_shift(shade0[channel].at(offset_x, offset_y, 24), 9), 0, 127);
                sources[8][channel] = std::clamp<int64_t>(floor_shift(shade1[channel].at(offset_x, offset_y, 24), 9), 0, 127);
            }
            sources[1] = sample(floor_shift(s.at(offset_x, offset_y, 32), 16),
                                floor_shift(t.at(offset_x, offset_y, 32), 16),
                                top16(q.at(offset_x, offset_y, 32)));
            sources[0] = sources[9] = {};
            sources[0] = pass(combiner_, sources);
            sources[9] = promote565(page[index]);
            page[index] = quantize(pass(combiner_ >> 32, sources), mode_ & 0x400, x, y);
        }
    }
}

Color Renderer::sample(int s, int t, unsigned q) const {
    if (!(tex_ & 1)) return {128, 128, 128, 128};
    unsigned inverse = 0;
    if (q != 0) {
        const unsigned clz = leading_zeros(q, 32);
        const uint32_t norm = uint32_t(q) << clz;
        const unsigned index = bits(norm, 21, 10);
        const uint64_t a = q_rom_[index], b = q_rom_[std::min(index + 1, 1023u)];
        const uint64_t mantissa = a - (((a - b) * bits(norm, 13, 8)) >> 8);
        inverse = std::min<uint64_t>((mantissa << clz) >> 23, 0x1ffff);
    }
    const unsigned lw = bits(tex_, 8, 4), lh = bits(tex_, 12, 4);
    const int u = wrap(signed_bits(floor_shift(int64_t(s) * inverse, 10), 16), lw, bits(tex_, 16, 2));
    const int v = wrap(signed_bits(floor_shift(int64_t(t) * inverse, 10), 16), lh, bits(tex_, 18, 2));
    const unsigned slot = bits(tex_, 24, 1);
    if (!palette_loaded_[slot]) throw std::runtime_error("TEX0 uses an unloaded palette slot");

    const int iu = u >> 1, iv = v >> 1;
    const int blocks_per_row = 1 << (lw > 3 ? lw - 3 : 0);
    const unsigned offset = 16 * ((iv / 4) * blocks_per_row + iu / 4) + (iv % 4) * 4 + iu % 4;
    const unsigned halfword = (bits(tex_, 32, 16) << 8) + offset / 2;
    const unsigned index = bits(memory_[halfword - tex_begin], 8 * (offset & 1), 8);
    return palette_[slot][4 * index + 2 * (v & 1) + (u & 1)];
}

void Renderer::load_palette(unsigned slot, unsigned base) {
    if (base < tex_end || base > mem_end - 2048)
        throw std::runtime_error("palette source outside VRAM palette region");
    for (auto& color : palette_[slot]) {
        const auto low = memory_[base++ - tex_begin], high = memory_[base++ - tex_begin];
        color = {low & 255, low >> 8, high & 255, high >> 8};
        for (auto& channel : color) channel = (channel + (channel >> 7)) >> 1;
    }
    palette_loaded_[slot] = true;
}

void Renderer::upload_checker(unsigned phase) {
    if (phase > 1) throw std::runtime_error("UPLOAD_CHECKER phase must be 0 or 1");
    for (unsigned iv = 0; iv < 8; ++iv) {
        for (unsigned iu = 0; iu < 8; ++iu) {
            const unsigned offset = 16 * ((iv / 4) * 2 + iu / 4) + (iv % 4) * 4 + iu % 4;
            const unsigned shift = 8 * (offset & 1);
            const unsigned index = 1 + ((iu ^ iv ^ phase) & 1);
            auto& word = memory_[offset / 2];
            word = (word & ~(255u << shift)) | (index << shift);
        }
    }
    constexpr uint32_t colors[] = {0xff0000ff, 0xff00ff00, 0xffff0000, 0xffffffff};
    auto begin = memory_.begin() + (tex_end - tex_begin);
    std::fill(begin, begin + 2048, 0);
    for (unsigned index = 1; index <= 2; ++index) {
        for (unsigned q = 0; q < 4; ++q) {
            const auto value = colors[((index - 1) + q) & 3];
            begin[8 * index + 2 * q] = value;
            begin[8 * index + 2 * q + 1] = value >> 16;
        }
    }
    load_palette(0, tex_end);
}

void Renderer::set_texture(uint64_t data) {
    constexpr uint64_t allowed = 0x0000ffff010fff01;
    if (data & ~allowed) throw std::runtime_error("unsupported TEX0 filter, mipmap or reserved bits");
    if (data & 1) {
        unsigned lw = bits(data, 8, 4), lh = bits(data, 12, 4);
        if (lw < 1 || lh < 1 || lw > 9 || lh > 9 || bits(data, 16, 2) == 3 || bits(data, 18, 2) == 3)
            throw std::runtime_error("unsupported TEX0 dimensions or wrap mode");
        const unsigned base = bits(data, 32, 16) << 8;
        const unsigned footprint = 8u << (std::max(lw, 3u) + std::max(lh, 3u) - 6);
        if (base < tex_begin || base + footprint > tex_end)
            throw std::runtime_error("TEX0 index footprint outside VRAM texture region");
    }
    tex_ = data;
}

void Renderer::set_combiner(uint64_t data) {
    for (unsigned i = 0; i < 16; ++i) {
        const auto sel = bits(data, 4 * i, 4);
        if (!valid_selector(sel, i % 8 == 2))
            throw std::runtime_error("unsupported combiner selector " + std::to_string(sel) + " at nibble " + std::to_string(i));
    }
    combiner_ = data;
}

void Renderer::raw(unsigned reg, uint64_t data) {
    switch (reg) {
    case 0x00: colors_ = data; return;
    case 0x01:
        if (data >> 32) throw std::runtime_error("unsupported TEX1 ST");
        st_ = data;
        return;
    case 0x06: case 0x07: case 0x08: {
        const Vertex vertex{int(bits(data, 0, 16)), int(bits(data, 16, 16)),
                            int(bits(data, 32, 16)), int(bits(data, 48, 16)),
                            int(signed_bits(st_ >> 16, 16)), int(signed_bits(st_, 16)),
                            uint32_t(colors_ >> 32), uint32_t(colors_)};
        check_position(vertex.x, vertex.y);
        auto triangle = std::array<Vertex, 3>{vertices_[0], vertices_[1], vertex};
        vertices_[vertex_slot_] = vertex;
        vertex_slot_ = (vertex_slot_ + 1) % 3;
        if (reg == 0x08) std::swap(triangle[1], triangle[2]);
        if (reg != 0x06) draw(triangle);
        return;
    }
    case 0x10: set_texture(data); return;
    case 0x12: case 0x13:
        if (data & ~uint64_t{0x1ffff}) throw std::runtime_error("unsupported palette load bits");
        if (data & 0x10000) load_palette(reg - 0x12, bits(data, 0, 16) << 8);
        return;
    case 0x18: set_combiner(data); return;
    case 0x19: const_colors_ = data; return;
    case 0x30:
        if (data & ~uint64_t{0xe41d}) throw std::runtime_error("unsupported RENDER_MODE bits");
        mode_ = data;
        return;
    case 0x40:
        if (data != 0x0000008904000000) throw std::runtime_error("unsupported FB_CONFIG surface");
        return;
    case 0x70:
        if (data < tex_begin / 4 || data >= mem_end / 4)
            throw std::runtime_error("MEM_ADDR outside texture/palette VRAM (64-bit words)");
        mem_addr_ = data * 4;
        return;
    case 0x71:
        if (mem_addr_ < tex_begin || mem_addr_ > mem_end - 4)
            throw std::runtime_error("MEM_DATA outside texture/palette VRAM");
        for (unsigned lane = 0; lane < 4; ++lane) memory_[mem_addr_++ - tex_begin] = bits(data, 16 * lane, 16);
        return;
    default: throw std::runtime_error("unsupported RAW register " + std::to_string(reg));
    }
}

uint8_t rgb332(uint16_t pixel) {
    return (bits(pixel, 13, 3) << 5) | (bits(pixel, 8, 3) << 2) | bits(pixel, 3, 2);
}

Vertex parse_vertex(const Json& value) {
    const auto coord = [&](const char* key) { return int(number(value.at(key), 65535)); };
    const auto st = [&](const char* key) {
        const auto& field = value.at(key);
        if (const auto* n = std::get_if<Number>(&field.data); n && n->token.front() == '-')
            return -int(unsigned_number(std::string_view(n->token).substr(1), 32768));
        return int(signed_bits(number(field, 65535), 16));
    };
    const auto* rgba1 = value.find("rgba1");
    return {coord("x"), coord("y"), coord("z"), coord("q"), st("s"), st("t"),
            uint32_t(number(value.at("rgba"), UINT32_MAX)),
            rgba1 ? uint32_t(number(*rgba1, UINT32_MAX)) : 0x000000ff};
}

void command(Renderer& renderer, const Json& value) {
    const auto& op = value.at("op").as<std::string>();
    if (op == "draw_triangle") {
        const auto& verts = value.at("vertices").as<Json::Array>();
        if (verts.size() != 3) throw std::runtime_error("draw_triangle requires three vertices");
        const std::array triangle{parse_vertex(verts[0]), parse_vertex(verts[1]), parse_vertex(verts[2])};
        for (size_t i = 0; i < triangle.size(); ++i) {
            const auto& v = triangle[i];
            renderer.raw(0x00, (uint64_t(v.rgba) << 32) | v.rgba1);
            renderer.raw(0x01, (uint64_t(uint16_t(v.s)) << 16) | uint16_t(v.t));
            renderer.raw(i == 2 ? 0x07 : 0x06, (uint64_t(v.q) << 48) | (uint64_t(v.z) << 32) |
                         (uint64_t(v.y) << 16) | uint64_t(v.x));
        }
    } else if (op == "set_render_mode" || op == "set_combiner" || op == "set_texture" ||
               op == "set_tex0_cfg" || op == "set_const_color") {
        const unsigned reg = op == "set_render_mode" ? 0x30 : op == "set_combiner" ? 0x18 :
                             op == "set_const_color" ? 0x19 : 0x10;
        renderer.raw(reg, number(value.at("value")));
    } else if (op == "raw") {
        if (const auto* read = value.find("read"); read && read->as<bool>())
            throw std::runtime_error("unsupported RAW read");
        const auto* data = value.find("data");
        const auto* canonical = value.find("value");
        if (canonical && data && number(*canonical) != number(*data))
            throw std::runtime_error("conflicting RAW value and data");
        renderer.raw(number(value.at("reg"), 127), number(data ? *data : value.at("value")));
    } else if (op == "upload_checker") {
        renderer.upload_checker(number(value.at("phase"), 1));
    } else if (op == "clear") {
        renderer.clear(value.at("color_en").as<bool>(), value.at("z_en").as<bool>(),
                       number(value.at("rgb565"), 65535));
    } else if (op == "present") {
        renderer.present();
    } else if (op != "flush" && op != "check_surface") {
        throw std::runtime_error("unsupported operation: " + op);
    }
}

}  // namespace ref
