#include "renderer.hpp"

#include <algorithm>
#include <iostream>

namespace {

using namespace ref;

void expect(bool condition, const char* message) {
    if (!condition) throw std::runtime_error(message);
}

template<typename Action> void expect_error(Action action, const char* diagnostic) {
    try {
        action();
    } catch (const std::runtime_error& e) {
        expect(std::string(e.what()).find(diagnostic) != std::string::npos, e.what());
        return;
    }
    throw std::runtime_error(std::string("missing error: ") + diagnostic);
}

std::array<Vertex, 3> triangle(uint32_t color, int z = 100) {
    return {{{16, 16, z, 4096, 0, 0, color}, {80, 16, z, 4096, 0, 0, color},
             {16, 80, z, 4096, 0, 0, color}}};
}

uint16_t pixel(const Renderer& r, int x, int y) { return r.color()[y * width + x]; }

void clear_pages(const std::filesystem::path& rom) {
    Renderer r(rom);
    r.clear(true, true, 0x1234);
    expect(pixel(r, 0, 0) == 0, "CLEAR changed front page");
    r.present();
    expect(r.front_page() == 1 && pixel(r, 319, 239) == 0x1234 && r.depth().back() == 0, "first CLEAR/PRESENT");
    r.clear(true, false, 0x5aaa);
    r.present();
    expect(r.front_page() == 0 && pixel(r, 0, 0) == 0x5aaa, "second CLEAR/PRESENT");
}

void coverage(const std::filesystem::path& rom) {
    for (bool cw : {false, true}) {
        Renderer r(rom);
        r.raw(0x30, 0x19);
        r.raw(0x18, solid);
        auto tri = triangle(0xff0000ff);
        tri[0].x += 15;
        if (cw) std::swap(tri[1], tri[2]);
        r.draw(tri);
        auto line = triangle(0x00ff00ff);
        line[2].x = 48;
        line[2].y = 16;
        r.draw(line);
        r.present();
        expect(std::count(r.color().begin(), r.color().end(), 0xf800) == 15, "CCW/CW inclusive coverage");
        expect(pixel(r, 1, 1) == 0xf800 && pixel(r, 3, 3) == 0xf800 && pixel(r, 4, 3) == 0,
               "fractional coordinate, shared edge or degenerate triangle");
    }
    Renderer r(rom);
    r.raw(0x30, 0x19);
    r.raw(0x18, solid);
    auto tri = triangle(0xff0000ff);
    for (auto& v : tri) { v.x += 318 * 16; v.y += 238 * 16; }
    r.draw(tri);
    r.present();
    expect(pixel(r, 319, 239) == 0xf800 &&
           std::count(r.color().begin(), r.color().end(), 0xf800) == 1, "visible clipping");
}

void depth_and_edges(const std::filesystem::path& rom) {
    constexpr bool accepts_equal[] = {false, true, true, true, false, false, true, false};
    constexpr bool accepts_nearer[] = {false, false, false, true, true, true, true, false};
    constexpr bool accepts_farther[] = {true, true, false, false, false, true, true, false};
    for (unsigned mode = 0; mode < 8; ++mode) {
        for (int difference : {-1, 0, 1}) {
            Renderer r(rom);
            r.raw(0x18, solid);
            r.raw(0x30, 0x19);
            r.draw(triangle(0xff0000ff));
            auto second = triangle(0x0000ffff, 100 + difference);
            second[0].x = second[0].y = 80;
            r.raw(0x30, (mode << 13) | 0x1d);
            r.draw(second);
            r.present();
            const bool passes = difference < 0 ? accepts_farther[mode] :
                                difference > 0 ? accepts_nearer[mode] : accepts_equal[mode];
            expect(pixel(r, 3, 3) == (passes ? 0x001f : 0xf800), "shared edge depth compare");
            expect(r.depth()[3 * width + 3] == (passes ? 100 + difference : 100), "shared edge depth write");
        }
    }
}

void interpolation(const std::filesystem::path& rom) {
    for (bool flat : {false, true}) {
        Renderer r(rom);
        r.raw(0x30, flat ? 0x18 : 0x19);
        r.raw(0x18, solid);
        auto tri = triangle(0x000000ff, 100);
        tri[1].rgba = 0xff0000ff;
        tri[1].z = 200;
        r.draw(tri);
        r.present();
        // X 中点的红通道为 floor(127.5/2)=63，量化后 R5=15，深度为 150。
        expect(pixel(r, 3, 1) == (flat ? 0 : 0x7800) && r.depth()[width + 3] == 150,
               "Gouraud/flat color or depth interpolation");
    }
    for (bool cw : {false, true}) {
        Renderer r(rom);
        r.raw(0x30, 8);
        auto tri = triangle(0, 100);
        tri[1].x = 64;
        tri[2].y = 64;
        tri[1].z = 101;
        if (cw) std::swap(tri[1], tri[2]);
        r.draw(tri);
        // 面积为 9，导数在 CCW 为 21845，在 CW 为 21846。
        expect(r.depth()[width + 4] == (cw ? 101 : 100), "signed derivative rounding");
    }
}

void perspective(const std::filesystem::path& rom) {
    Renderer r(rom);
    r.upload_checker(0);
    r.raw(0x10, 0x00000c0000004401);
    r.raw(0x18, textured);
    r.raw(0x30, 0x11);
    auto tri = triangle(0xffffffff);
    for (auto& v : tri) v.q = 16384;
    tri[1].s = 512;
    r.draw(tri);
    r.present();
    // u 从 0 到 4，交替取 NW/NE，再进入下一索引。
    expect(pixel(r, 1, 1) == 0xf800 && pixel(r, 2, 1) == 0x07e0 &&
           pixel(r, 3, 1) == 0x07e0 && pixel(r, 4, 1) == 0x001f && pixel(r, 5, 1) == 0xf800,
           "perspective checker lookup");
    tri[1].q = 32768;
    r.draw(tri);
    r.present();
    expect(pixel(r, 2, 1) == 0xf800 && pixel(r, 3, 1) == 0x07e0 &&
           pixel(r, 4, 1) == 0x07e0 && pixel(r, 5, 1) == 0x07e0, "varying Q changes texel selection");
    for (const auto& entry : std::array<std::pair<unsigned, uint16_t>, 3>{{{0, 0x001f}, {1, 0xf800}, {2, 0xf800}}}) {
        r.raw(0x10, 0x00000c0000004401 | (uint64_t(entry.first) << 16));
        for (auto& v : tri) v.s = -128;
        r.draw(tri);
        r.present();
        expect(pixel(r, 1, 1) == entry.second, "negative UV wrap");
    }
}

void raw_palette(const std::filesystem::path& rom) {
    Renderer r(rom);
    r.raw(0x70, 0x30000);
    r.raw(0x71, 1);
    r.raw(0x70, 0x32202);
    r.raw(0x71, 0x00000000ffffff00);
    r.raw(0x13, 0x10c88);
    // 调色板加载复制内容，之后对源显存的写入不改此副本。
    r.raw(0x70, 0x32202);
    r.raw(0x71, 0);
    r.raw(0x10, 0x00000c0001001101);
    r.raw(0x30, 0x11);
    r.raw(0x18, textured);
    const auto tri = triangle(0xffffffff);
    for (size_t i = 0; i < tri.size(); ++i) {
        const auto& v = tri[i];
        r.raw(0x00, uint64_t(v.rgba) << 32);
        r.raw(i == 2 ? 0x08 : 0x06, uint64_t(v.q) << 48 | uint64_t(v.z) << 32 | uint64_t(v.y) << 16 | v.x);
    }
    r.present();
    expect(pixel(r, 1, 1) == 0x07ff, "RAW upload, palette1 LOAD, or RAW CW kick");
}

void color_pipeline(const std::filesystem::path& rom) {
    Renderer r(rom);
    r.clear(true, false, 0x07e0);
    r.raw(0x18, add_dest);
    r.raw(0x30, 0x11);
    r.draw(triangle(0xff0000ff));
    r.present();
    expect(pixel(r, 1, 1) == 0xffe0, "ADD_DEST output");
    expect(rgb332(0xffe0) == 0xfc && rgb332(0x10a2) == 0 && rgb332(0xffff) == 0xff, "RGB332 truncation");

    r.raw(0x18, solid);
    r.raw(0x30, 0x411);
    r.draw(triangle(0x0e0000ff));
    r.present();
    // R=7，Bayer(1,1)=4 加 1，Bayer(2,1)=14 加 3。
    expect(pixel(r, 1, 1) == 0x1000 && pixel(r, 2, 1) == 0x1000 &&
           pixel(r, 2, 2) == 0x0800, "Bayer offsets");

    r.raw(0x30, 0x11);
    // 第一遍用 SHADE1 alpha 广播乘 CONST0，再加 CONST1，第二遍透传。
    r.raw(0x18, 0x7670767076775e74);
    r.raw(0x19, 0x00002000ff0000ff);
    auto tri = triangle(0);
    for (auto& v : tri) v.rgba1 = 0x00000080;
    r.draw(tri);
    r.present();
    expect(pixel(r, 1, 1) == 0x7900, "general combiner selectors");
}

void errors(const std::filesystem::path& rom) {
    Renderer r(rom);
    expect_error([&] { command(r, JsonParser(R"({"op":"invented"})").parse()); }, "unsupported operation: invented");
    expect_error([&] { r.raw(0x11, 0); }, "unsupported RAW register");
    expect_error([&] { r.raw(0x18, 2); }, "unsupported combiner selector");
    expect_error([&] { r.raw(0x30, 2); }, "unsupported RENDER_MODE");
    expect_error([&] { r.clear(false, false, 0); }, "at least one plane");
    expect_error([&] { r.raw(0x70, 0); }, "outside texture/palette VRAM");
    expect_error([&] { JsonParser(R"({"x":0,"x":1})").parse(); }, "duplicate key");
    expect(JsonParser(R"("\u00e9\u4e2d\ud83d\ude00")").parse().as<std::string>() ==
           "\xc3\xa9\xe4\xb8\xad\xf0\x9f\x98\x80", "JSON Unicode escapes");
    expect(number(JsonParser(R"("0xffffffffffffffff")").parse()) == UINT64_MAX, "JSON exact uint64");
}

}  // namespace

int main(int argc, char** argv) {
    try {
        if (argc != 2) throw std::runtime_error("test_ref_cpp requires the reciprocal ROM directory");
        const std::filesystem::path rom = argv[1];
        const std::array tests = {clear_pages, coverage, depth_and_edges, interpolation,
                                  perspective, raw_palette, color_pipeline, errors};
        for (auto test : tests) test(rom);
        std::cout << "PASS: " << tests.size() << " test groups\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "FAIL: " << e.what() << '\n';
        return 1;
    }
}
