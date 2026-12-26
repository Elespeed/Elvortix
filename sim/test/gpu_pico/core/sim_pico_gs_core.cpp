#include "mock_vram.hpp"

#include <algorithm>
#include <array>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <sstream>
#include <string>

namespace fs = std::filesystem;
using Plane = std::vector<uint16_t>;

struct Frame {
    Plane color;
    Plane z;
};

class Simulation {
public:
    explicit Simulation(VramTiming timing = {}) : memory(timing) {
        dut.rst_n = 0;
        dut.cmd_valid = 0;
        tick();
        tick();
        dut.rst_n = 1;
        wait_idle();
    }

    ~Simulation() { dut.final(); }

    void tick() {
        dut.clk = 0;
        dut.eval();
        memory.drive(dut, cycles);
        dut.eval();
        memory.sample(dut, cycles);
        dut.clk = 1;
        dut.eval();
        ++cycles;
        if (dut.flush_done) ++flushes;
        if (dut.draw_done) ++draws;
    }

    void wait_idle() {
        const auto deadline = cycles + 20'000'000;
        while (!dut.idle && cycles < deadline) tick();
        if (!dut.idle) {
            throw std::runtime_error("idle timeout at cycle " + std::to_string(cycles) +
                                     ", register " + std::to_string(dut.cmd_addr) +
                                     ", VRAM admissions " + std::to_string(memory.admissions));
        }
    }

    void write(unsigned addr, uint64_t data) {
        wait_idle();
        dut.cmd_addr = addr;
        dut.cmd_wdata = data;
        dut.cmd_rw = 0;
        dut.cmd_valid = 1;
        tick();
        dut.cmd_valid = 0;
        if (dut.cmd_error) throw std::runtime_error("register write rejected: " + std::to_string(addr));
        if (addr == 0x40) config = data;
    }

    void flush() {
        const auto before = flushes;
        write(0x45, 1);
        wait_idle();
        if (flushes != before + 1) throw std::runtime_error("missing flush acknowledgement");
    }

    static uint32_t pixel_slot(uint32_t base, int x, int y, int width) {
        const int tile = (y / 4) * (width / 4) + x / 4;
        const int pixel = (y % 4) * 4 + x % 4;
        return base + tile * 32 + pixel * 2;
    }

    Frame frame(int width, int height) const {
        Frame result;
        const auto color_base = uint32_t(config & 0xffff) << 9;
        const auto z_base = uint32_t((config >> 16) & 0xffff) << 9;
        for (int y = 0; y < height; ++y) {
            for (int x = 0; x < width; ++x) {
                result.color.push_back(memory.read(pixel_slot(color_base, x, y, width)));
                result.z.push_back(memory.read(pixel_slot(z_base, x, y, width)));
            }
        }
        return result;
    }

    MockVram memory;
    uint64_t cycles = 0;
    unsigned flushes = 0;
    unsigned draws = 0;

private:
    Vpico_gs_core_top dut;
    uint64_t config = 0;
};

static void save_plane(const fs::path& path, const Plane& plane) {
    std::ofstream out(path, std::ios::binary);
    for (auto word : plane) {
        out.put(char(word & 0xff));
        out.put(char(word >> 8));
    }
    if (!out) throw std::runtime_error("failed writing " + path.string());
}

static void run_script(const fs::path& path, const fs::path& outdir) {
    std::ifstream input(path);
    if (!input) throw std::runtime_error("cannot read " + path.string());
    Simulation sim;
    int width = 0, height = 0;
    std::string line;
    unsigned commands = 0;
    while (std::getline(input, line)) {
        if (line.rfind("## FRAMEBUFFER:", 0) == 0) {
            std::istringstream dims(line.substr(15));
            dims >> width >> height;
        }
        line.erase(line.find('#') == std::string::npos ? line.size() : line.find('#'));
        line.erase(std::remove(line.begin(), line.end(), '_'), line.end());
        std::istringstream row(line);
        unsigned addr;
        uint64_t data;
        if (!(row >> std::hex >> addr)) continue;
        if (!(row >> data)) throw std::runtime_error("bad script row: " + line);
        sim.write(addr, data);
        ++commands;
    }
    sim.wait_idle();
    if (sim.flushes == 0 || width <= 0 || height <= 0) {
        throw std::runtime_error("script requires framebuffer dimensions and acknowledged flush");
    }
    const auto frame = sim.frame(width, height);
    const std::string name = path.stem().string();
    save_plane(outdir / (name + ".rgb565"), frame.color);
    save_plane(outdir / (name + ".z16"), frame.z);
    std::ofstream(outdir / (name + ".size")) << width << ' ' << height << '\n';
    std::cout << name << " commands=" << commands << " draws=" << sim.draws
              << " flushes=" << sim.flushes << " cycles=" << sim.cycles << '\n';
}

static bool run_directed();

int main(int argc, char** argv) {
    try {
        if (argc == 2 && std::string(argv[1]) == "directed") return run_directed() ? 0 : 1;
        if (argc != 4 || std::string(argv[1]) != "golden")
            throw std::runtime_error("usage: directed | golden SCRIPT OUTDIR");
        run_script(argv[2], argv[3]);
    } catch (const std::exception& error) {
        std::cerr << "FAIL " << error.what() << '\n';
        return 1;
    }
}


struct Vertex {
    int x;
    int y;
    uint16_t z;
    uint16_t q = 0;
    uint16_t s = 0;
    uint16_t t = 0;
};

struct Triangle {
    std::array<Vertex, 3> v;
    uint32_t rgba;
    uint16_t rgb565;
};

constexpr int kWidth = 128;
constexpr int kHeight = 32;
constexpr uint32_t kZBase = 1u << 20;
constexpr uint32_t kRed = 0xff0000ff;
constexpr uint32_t kBlue = 0x0000ffff;
constexpr uint32_t kGreen = 0x00ff00ff;

static Triangle triangle(int x, int y, int size, uint16_t z, uint32_t rgba, uint16_t rgb565) {
    return {{{{x, y, z}, {x + size, y, z}, {x, y + size, z}}}, rgba, rgb565};
}

static void configure(Simulation& sim) {
    sim.write(0x40, (uint64_t{0x57} << 32) | (uint64_t{0x800} << 16));
    sim.write(0x18, 0x7670767076737673ULL);
    sim.write(0x30, 0x601d);
}

static void submit(Simulation& sim, const Triangle& tri) {
    const auto before = sim.draws;
    for (unsigned i = 0; i < tri.v.size(); ++i) {
        const auto& v = tri.v[i];
        sim.write(0x00, (uint64_t(tri.rgba) << 32) | 0xff);
        sim.write(0x01, (uint64_t(v.s) << 16) | v.t);
        sim.write(i == 2 ? 0x07 : 0x06,
                  (uint64_t(v.q) << 48) | (uint64_t(v.z) << 32) |
                  (uint64_t(v.y * 16) << 16) | uint64_t(v.x * 16));
    }
    sim.wait_idle();
    if (sim.draws != before + 1) throw std::runtime_error("missing draw acknowledgement");
}

static int cross(const Vertex& a, const Vertex& b, int x, int y) {
    return (b.x - a.x) * (y - a.y) - (b.y - a.y) * (x - a.x);
}

static Frame reference(const std::vector<Triangle>& triangles, bool textured) {
    Frame expected{Plane(kWidth * kHeight), Plane(kWidth * kHeight)};
    // 使用整数采样点的重心坐标计算覆盖、深度和透视除法。
    for (const auto& tri : triangles) {
        const auto& [a, b, c] = tri.v;
        const int area = cross(a, b, c.x, c.y);
        for (int y = 0; y < kHeight; ++y) {
            for (int x = 0; x < kWidth; ++x) {
                const int wa = cross(b, c, x, y);
                const int wb = cross(c, a, x, y);
                const int wc = cross(a, b, x, y);
                if (wa < 0 || wb < 0 || wc < 0) continue;
                const uint16_t z = (wa * a.z + wb * b.z + wc * c.z) / area;
                const int i = y * kWidth + x;
                if (z < expected.z[i]) continue;
                expected.z[i] = z;
                expected.color[i] = tri.rgb565;
                if (textured) {
                    const int q = wa * a.q + wb * b.q + wc * c.q;
                    // ST 为 Q4.12，Q 为 UQ1.15，纹理每轴有 16 个采样点。
                    const int u = 128 * (wa * a.s + wb * b.s + wc * c.s) / q;
                    const int v = 128 * (wa * a.t + wb * b.t + wc * c.t) / q;
                    const std::array<uint16_t, 4> texels{0xf800, 0x07e0, 0x001f, 0xffff};
                    // 上游顶层将 UV 总线的低半字送入 U，高半字送入 V。
                    expected.color[i] = texels[((u & 1) << 1) | (v & 1)];
                }
            }
        }
    }
    return expected;
}

static bool score(const std::string& name, const Frame& got, const Frame& expected) {
    const auto compare = [&](const char* plane, const Plane& a, const Plane& b) {
        if (a.size() != b.size()) throw std::runtime_error("scoreboard plane size mismatch");
        size_t failures = 0;
        std::ostringstream first;
        for (size_t i = 0; i < a.size(); ++i) {
            if (a[i] == b[i]) continue;
            if (++failures == 1)
                first << " first=(" << i % kWidth << ',' << i / kWidth
                      << ") got=0x" << std::hex << a[i] << " expected=0x" << b[i];
        }
        std::cout << name << ' ' << plane << " pass=" << a.size() - failures
                  << " fail=" << failures << first.str() << '\n';
        return failures == 0;
    };
    const bool color_ok = compare("RGB565", got.color, expected.color);
    const bool z_ok = compare("Z16", got.z, expected.z);
    return color_ok && z_ok;
}

static void upload_texture(Simulation& sim) {
    constexpr uint16_t palette_base = 0x880;
    constexpr uint16_t texture_base = 0xc00;
    sim.write(0x70, (uint32_t(palette_base) << 6) + 2);
    // 调色板槽零的索引 1 的四个象限为红、绿、蓝和白。字节顺序为 RGBA。
    sim.write(0x71, 0xff00ff00ff0000ffULL);
    sim.write(0x71, 0xffffffffffff0000ull);
    sim.write(0x12, 0x10000 | palette_base);
    sim.write(0x70, uint32_t(texture_base) << 6);
    for (int i = 0; i < 8; ++i)
        sim.write(0x71, 0x0101010101010101ULL);
    sim.write(0x10, (uint64_t(texture_base) << 32) | 0x4401);
    sim.write(0x18, 0x7670767073717371ULL);
}

static bool run_directed() {
    unsigned passed = 0, failed = 0;
    const auto run = [&](const std::string& name, const std::vector<Triangle>& triangles,
                         bool poison = false, bool textured = false) {
        Simulation sim;
        if (poison) {
            for (unsigned i = 0; i < 16; ++i) {
                sim.memory.write(2 * i, 0xaaaa);
                sim.memory.write(kZBase + 2 * i, 0xeeee);
            }
        }
        configure(sim);
        if (textured) upload_texture(sim);
        for (const auto& tri : triangles) submit(sim, tri);
        sim.flush();
        const bool ok = score(name, sim.frame(kWidth, kHeight), reference(triangles, textured));
        (ok ? passed : failed)++;
    };

    const auto far = triangle(2, 2, 16, 0x4000, kRed, 0xf800);
    const auto near = triangle(6, 2, 16, 0x8000, kBlue, 0x001f);
    run("01-far-then-near", {far, near});
    run("01-near-then-far", {near, far});
    auto equal = near;
    for (auto& v : equal.v) v.z = 0x4000;
    run("02-gequal", {far, equal});

    auto slope_x = triangle(2, 2, 16, 0x3000, kRed, 0xf800);
    auto slope_y = triangle(2, 2, 16, 0x3000, kGreen, 0x07e0);
    slope_x.v[1].z = 0x3800;
    slope_y.v[2].z = 0x3800;
    run("03-intersection", {slope_x, slope_y});

    run("04-depth-boundaries", {
        triangle(2, 2, 4, 0, kRed, 0xf800),
        triangle(10, 2, 4, 1, kGreen, 0x07e0),
        triangle(18, 2, 4, 0xfffe, kBlue, 0x001f),
        triangle(26, 2, 4, 0xffff, kRed, 0xf800),
    });
    run("05-lazy-fill", {triangle(0, 0, 2, 1, kGreen, 0x07e0)}, true);

    std::vector<Triangle> eviction;
    for (int row = 0; row < 6; ++row) {
        eviction.push_back(triangle(0, 4 * row, 2, 1 + row, kRed, 0xf800));
        eviction.push_back(triangle(0, 4 * row, 2, 200 + row, kGreen, 0x07e0));
    }
    eviction.push_back(triangle(0, 0, 2, 199, kBlue, 0x001f));
    eviction.push_back(triangle(0, 0, 2, 201, kRed, 0xf800));
    Frame baseline;
    for (const bool stress : {false, true}) {
        const std::string name = stress ? "07-backpressure" : "06-evict-flush";
        Simulation sim(stress ? VramTiming{4, 3, true} : VramTiming{});
        configure(sim);
        for (const auto& tri : eviction) submit(sim, tri);
        const auto writes_before_flush = sim.memory.write_bursts;
        sim.flush();
        const auto frame = sim.frame(kWidth, kHeight);
        bool ok = score(name, frame, reference(eviction, false));
        const bool exercised = writes_before_flush > 0 && sim.memory.read_bursts > 0 &&
                               sim.memory.write_bursts > writes_before_flush &&
                               (!stress || (sim.memory.blocked_cycles > 0 && sim.memory.read_gap_cycles > 0));
        std::cout << name << " evictions=" << writes_before_flush
                  << " flush_write_bursts=" << sim.memory.write_bursts - writes_before_flush
                  << " read_bursts=" << sim.memory.read_bursts
                  << " admission_stalls=" << sim.memory.blocked_cycles
                  << " read_beat_gaps=" << sim.memory.read_gap_cycles << '\n';
        if (stress) ok = score("07-bit-identical", frame, baseline) && ok;
        else baseline = frame;
        (ok && exercised ? passed : failed)++;
    }

    auto perspective = triangle(2, 2, 16, 0x3000, 0xffffffff, 0xffff);
    perspective.v[0].q = 0x4000;
    perspective.v[1].q = 0x2000;
    perspective.v[2].q = 0x4000;
    perspective.v[1].s = 1438;
    perspective.v[2].t = 1308;
    run("08-perspective-indexed8", {perspective}, false, true);
    std::cout << "directed cases_pass=" << passed << " cases_fail=" << failed << '\n';
    return failed == 0;
}

