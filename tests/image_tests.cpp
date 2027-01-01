// SPDX-License-Identifier: AGPL-3.0-or-later
// Panel images: every format, the crop and the cut shapes, and what may be downloaded from where.
#include "mpv_rich_presence/image_loader.hpp"

#include <webp/encode.h>

#define STB_IMAGE_WRITE_IMPLEMENTATION
#define STBI_WRITE_NO_STDIO
#include <stb_image_write.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>

using namespace mpvrp;
using namespace std::literals;

namespace
{
    int failures = 0;
#define CHECK(x) do { if (!(x)) { ++failures; std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); } } while (0)

    // Red on the left half and blue on the right, with a white band in the middle third.
    std::vector<uint8_t> drawing(int width, int height, uint8_t alpha = 255)
    {
        std::vector<uint8_t> out;
        for (int y = 0; y < height; ++y)
            for (int x = 0; x < width; ++x)
            {
                const bool band = x * 3 >= width && x * 3 < width * 2;
                out.insert(out.end(), {static_cast<uint8_t>(band || x * 2 < width ? 255 : 0), static_cast<uint8_t>(band ? 255 : 0),
                    static_cast<uint8_t>(band || x * 2 >= width ? 255 : 0), alpha});
            }
        return out;
    }
    void append(void* to, void* data, int size) { static_cast<std::string*>(to)->append(static_cast<char*>(data), size); }
    std::string png(int width, int height, uint8_t alpha = 255)
    {
        std::string out;
        const auto pixels = drawing(width, height, alpha);
        stbi_write_png_to_func(append, &out, width, height, 4, pixels.data(), width * 4);
        return out;
    }
    std::string jpeg(int width, int height)
    {
        std::string out;
        const auto pixels = drawing(width, height);
        stbi_write_jpg_to_func(append, &out, width, height, 4, pixels.data(), 95);
        return out;
    }
    std::string webp(int width, int height)
    {
        uint8_t* data = nullptr;
        const auto pixels = drawing(width, height);
        const auto size = WebPEncodeLosslessRGBA(pixels.data(), width, height, width * 4, &data);
        std::string out(reinterpret_cast<char*>(data), size);
        WebPFree(data);
        return out;
    }
    struct pixel { int b, g, r, a; };
    pixel at(const std::vector<uint8_t>& image, int width, int x, int y)
    {
        const auto* p = &image[(static_cast<size_t>(y) * width + x) * 4];
        return {p[0], p[1], p[2], p[3]};
    }

    void shapes()
    {
        for (const auto& data : {png(300, 300), jpeg(300, 300), webp(300, 300)})
        {
            const auto cover = decode_image(data, "cover");
            CHECK(cover && cover->size() == 128 * 128 * 4);
            if (!cover) continue;
            const auto left = at(*cover, 128, 10, 40), middle = at(*cover, 128, 64, 64), right = at(*cover, 128, 118, 40);
            CHECK(left.r > 240 && left.b < 15 && left.a == 255);
            CHECK(middle.r > 240 && middle.g > 240 && middle.b > 240);
            CHECK(right.b > 240 && right.r < 15);
            CHECK(at(*cover, 128, 0, 0).a == 0 && at(*cover, 128, 0, 64).a == 255);
            CHECK(at(*cover, 128, 113, 113).a == 0);         // where the badge goes
        }
        const auto badge = decode_image(png(64, 64), "badge");
        CHECK(badge && at(*badge, 64, 0, 0).a == 0 && at(*badge, 64, 32, 32).a == 255 && at(*badge, 64, 32, 0).a > 0);
        const auto poster = decode_image(png(160, 240), "poster");
        CHECK(poster && poster->size() == 160 * 240 * 4 && at(*poster, 160, 141, 211).a == 255 && at(*poster, 160, 0, 0).a == 0);

        // A wide picture loses its sides, a tall one its top and bottom, and neither is stretched.
        const auto wide = decode_image(png(900, 300), "cover");
        CHECK(wide && at(*wide, 128, 2, 64).g > 240 && at(*wide, 128, 125, 64).g > 240);
        const auto tall = decode_image(png(300, 900), "cover");
        CHECK(tall && at(*tall, 128, 10, 64).g < 15 && at(*tall, 128, 64, 64).g > 240);
        CHECK(decode_image(png(1, 1), "cover"));

        // Half see-through pixels carry their colour at half strength, which is how mpv reads them.
        const auto faint = decode_image(png(128, 128, 128), "cover");
        CHECK(faint && at(*faint, 128, 64, 64).a == 128 && std::abs(at(*faint, 128, 64, 64).r - 128) < 2);
    }

    void broken_files()
    {
        for (const std::string data : {""s, "<html>not an image</html>"s, png(50, 50).substr(0, 60), webp(50, 50).substr(0, 40), jpeg(50, 50).substr(0, 30),
                 "RIFF\xFF\xFF\xFF\xFFWEBPVP8 garbage"s, "\x89PNG\r\n\x1a\n"s + std::string(200, '\xFF'), "GIF89a"s + std::string(50, '\xFF')})
            CHECK(!decode_image(data, "cover"));
        CHECK(!decode_image(png(10, 10), "other"));
        const auto film = decode_image(png(160, 240), "film"), poster = decode_image(png(160, 240), "poster"), square = decode_image(png(300, 300), "square");
        CHECK(film && poster && film->size() == poster->size() && square && square->size() == 192 * 192 * 4);
        for (const auto* name : {"poster-small", "film-small"})
        {
            const auto small = decode_image(png(160, 240), name);
            CHECK(small && small->size() == 80 * 120 * 4);
        }
        // A small red part stands out more than the grey around it. Grey alone has no colour.
        std::vector<uint8_t> grey(160 * 240 * 4, 90);
        for (size_t i = 3; i < grey.size(); i += 4) grey[i] = 255;
        CHECK(cover_colour(grey).empty());
        for (size_t i = 0; i < grey.size() / 10; i += 4) { grey[i] = 20; grey[i + 1] = 30; grey[i + 2] = 220; }
        CHECK(cover_colour(grey) == "DC1E14");
        CHECK(!decode_image(std::string(600 * 1024, 'x'), "avatar"));
        // A small file that says it is enormous.
        auto huge = png(10, 10);
        huge.replace(16, 8, "\0\0\x7F\xFF\0\0\x7F\xFF"s);
        CHECK(!decode_image(huge, "cover"));
    }

    bool settle(const std::function<bool()>& ready)
    {
        for (int i = 0; i < 400 && !ready(); ++i) std::this_thread::sleep_for(10ms);
        return ready();
    }

    void downloads()
    {
        const auto folder = std::filesystem::temp_directory_path() / ("mpvrp-images-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
        std::filesystem::create_directories(folder);
        const auto path = [&](const std::string& name) { return (folder / name).generic_string(); };
        std::mutex lock;
        std::vector<std::string> asked;
        std::map<std::string, bool> answers;
        std::atomic<int> connections = 0;
        std::atomic<bool> hold = false;
        const auto send = [&](const web_request& request, const std::function<bool()>& cancelled) -> web_reply
        {
            { std::lock_guard guard(lock); asked.push_back(request.url); }
            if (request.url.ends_with("slow")) while (hold && !cancelled()) std::this_thread::sleep_for(5ms);
            web_reply out;
            out.status = 200;
            out.text = png(100, 100);
            if (request.url.ends_with("missing")) out = {404};
            if (request.url.ends_with("page")) out.text = "<html></html>";
            if (request.url.ends_with("front")) { out = {307}; out.location = "https://storage.example/x"; }
            if (request.url.ends_with("plain")) { out = {307}; out.location = "http://storage.example/plain-http"; }
            if (request.url.ends_with("loop")) { out = {302}; out.location = "/loop"; }
            return out;
        };
        const auto count = [&](const std::string& url) { std::lock_guard guard(lock); return std::ranges::count(asked, url); };
        const auto answered = [&](const std::string& url) { std::lock_guard guard(lock); return answers.contains(url); };
        const auto ready = [&](const std::string& url) { std::lock_guard guard(lock); return answers.contains(url) && answers[url]; };
        {
            image_loader loader([&] { ++connections; return transport(send); }, [&](const image_loader::request& r, bool ok, const std::string&) { std::lock_guard guard(lock); answers[r.url] = ok; });
            CHECK(connections == 0);
            const std::vector<std::array<std::string, 2>> good{{"https://image.example/a", "cover"}, {"https://s4.anilist.co/a", "avatar"},
                {"https://cdn.myanimelist.net/a", "poster"}, {"https://art.example/front", "cover"}};
            const std::vector<std::array<std::string, 2>> bad{{"https://image.example/b", "avatar"}, {"https://image.example/c", "poster"}, {"http://image.example/d", "cover"},
                {"file:///C:/a.png", "cover"}, {"https:///a.png", "cover"}, {"https://s4.anilist.co.evil.example/a", "poster"}, {"https://s4.anilist.co@evil.example/a", "poster"},
                {"https://image.example/missing", "cover"}, {"https://image.example/page", "cover"}, {"https://image.example/plain", "cover"},
                {"https://image.example/loop", "cover"}, {"https://s4.anilist.co/front", "poster"}, {"https://image.example/e", "nothing"}};
            int number = 0;
            for (const auto& [url, mode] : good) loader.load({url, mode, path(std::to_string(++number)), "test"});
            for (const auto& [url, mode] : bad) loader.load({url, mode, path(std::to_string(++number)), "test"});
            CHECK(settle([&] { std::lock_guard guard(lock); return answers.size() == good.size() + bad.size(); }));
            for (const auto& item : good) CHECK(ready(item[0]));
            for (const auto& item : bad) { CHECK(!ready(item[0])); if (ready(item[0])) std::fprintf(stderr, "  %s\n", item[0].c_str()); }
            CHECK(count("http://storage.example/plain-http") == 0 && count("https://image.example/b") == 0 && count("http://image.example/d") == 0);
            CHECK(count("https://image.example/loop") <= 4);
            CHECK(std::filesystem::file_size(path("1")) == 128 * 128 * 4 && std::filesystem::file_size(path("3")) == 160 * 240 * 4);
            CHECK(connections <= 3);

            // The file changed its mind: only the last picture is written and answered.
            hold = true;
            loader.load({"https://image.example/slow", "cover", path("same"), "test"});
            CHECK(settle([&] { return count("https://image.example/slow") == 1; }));
            loader.load({"https://image.example/second", "badge", path("same"), "test"});
            CHECK(settle([&] { return answered("https://image.example/second"); }));
            std::this_thread::sleep_for(50ms);
            CHECK(!answered("https://image.example/slow") && std::filesystem::file_size(path("same")) == 64 * 64 * 4);

            loader.load({"https://image.example/other/slow", "cover", path("last"), "test"});
            CHECK(settle([&] { return count("https://image.example/other/slow") == 1; }));

            // The whole picture is kept as it came, and asked for once.
            const auto kept = path("covers/a.png");
            loader.load({"https://image.example/whole", "original", kept, "test"});
            CHECK(settle([&] { return answered("https://image.example/whole"); }) && ready("https://image.example/whole"));
            CHECK(std::filesystem::file_size(kept) == png(100, 100).size());
            loader.load({"https://image.example/whole-again", "original", kept, "test"});
            CHECK(settle([&] { return answered("https://image.example/whole-again"); }) && ready("https://image.example/whole-again"));
            CHECK(count("https://image.example/whole-again") == 0);
            loader.load({"https://image.example/page", "original", path("covers/b.png"), "test"});
            loader.load({"https://image.example/after", "original", path("covers/c.png"), "test"});
            CHECK(settle([&] { return answered("https://image.example/after"); }));
            CHECK(!std::filesystem::exists(path("covers/b.png")));
            for (int i = 0; i < 210; ++i) { std::ofstream old(path("covers/old" + std::to_string(i))); }
            std::filesystem::last_write_time(path("covers/old7"), std::filesystem::file_time_type::clock::now() - 24h);
            loader.load({"https://image.example/newest", "original", path("covers/d.png"), "test"});
            CHECK(settle([&] { return answered("https://image.example/newest"); }));
            CHECK(std::distance(std::filesystem::directory_iterator(folder / "covers"), {}) == 200);
            CHECK(std::filesystem::exists(path("covers/d.png")) && !std::filesystem::exists(path("covers/old7")));
        }       // closing while a download is still running does not wait for it
        CHECK(!answered("https://image.example/other/slow"));
        std::filesystem::remove_all(folder);
    }
}

int main()
{
    shapes();
    broken_files();
    downloads();
    if (!failures) std::puts("panel images: all passed");
    return failures != 0;
}
