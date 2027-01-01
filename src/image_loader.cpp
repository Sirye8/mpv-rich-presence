// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/image_loader.hpp"

#include <webp/decode.h>
#include <webp/demux.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <format>
#include <fstream>
#include <memory>
#include <thread>

#define STB_IMAGE_IMPLEMENTATION
#define STB_IMAGE_STATIC
#define STBI_ONLY_JPEG
#define STBI_ONLY_PNG
#define STBI_ONLY_GIF
#define STBI_NO_STDIO
#define STBI_MAX_DIMENSIONS 8192
#include <stb_image.h>
#define STB_IMAGE_RESIZE_IMPLEMENTATION
#define STB_IMAGE_RESIZE_STATIC
#include <stb_image_resize2.h>

using namespace std::literals;

namespace mpvrp
{
    namespace
    {
        constexpr size_t most_threads = 3;
        constexpr long long most_pixels = 24'000'000;
        const std::map<std::string, image_kind> kinds{
            {"avatar", {64, 64, 512 * 1024, true}},
            {"badge", {64, 64, 2 * 1024 * 1024, false}},
            {"cover", {128, 128, 4 * 1024 * 1024, false}},
            {"poster", {160, 240, 2 * 1024 * 1024, true}},      // anime covers in My list, as rows and as a grid
            {"film", {160, 240, 4 * 1024 * 1024, false}},       // the same shape for films and shows
            {"square", {192, 192, 4 * 1024 * 1024, false}},     // album art without the badge's notch
            {"poster-small", {80, 120, 2 * 1024 * 1024, true}}, // the same three in half the size, for rows
            {"film-small", {80, 120, 4 * 1024 * 1024, false}},
            {"square-small", {96, 96, 4 * 1024 * 1024, false}},
            {"original", {160, 240, 4 * 1024 * 1024, false}},   // the size is only for finding its colour
        };
        constexpr std::array account_sites{"s4.anilist.co"sv, "lastfm-img.freetls.fastly.net"sv, "cdn.myanimelist.net"sv, "api-cdn.myanimelist.net"sv};

        std::string host_of(const std::string& url)
        {
            if (!url.starts_with("https://")) return {};
            return url.substr(8, url.find_first_of("/?#", 8) - 8);
        }

        constexpr size_t most_originals = 200;
        std::filesystem::path path_of(const std::string& file) { return std::u8string(file.begin(), file.end()); }

        std::string read_file(const std::filesystem::path& path)
        {
            std::ifstream file(path, std::ios::binary);
            return {std::istreambuf_iterator<char>(file), {}};
        }

        // Another window may be reading the same picture, so it appears all at once. The oldest ones make room.
        bool keep_original(const std::filesystem::path& path, const std::string& data)
        {
            std::filesystem::create_directories(path.parent_path());
            auto part = path;
            part += std::format(".{:x}.part", std::hash<std::thread::id>{}(std::this_thread::get_id()) ^ std::chrono::steady_clock::now().time_since_epoch().count());
            {
                std::ofstream file(part, std::ios::binary);
                file.write(data.data(), static_cast<std::streamsize>(data.size()));
                file.close();
                if (file.fail()) return false;
            }
            std::error_code error;
            std::filesystem::rename(part, path, error);
            if (error) { std::filesystem::remove(part, error); return false; }
            std::vector<std::pair<std::filesystem::file_time_type, std::filesystem::path>> all;
            for (const auto& item : std::filesystem::directory_iterator(path.parent_path(), error))
                if (const auto time = item.last_write_time(error); !error) all.emplace_back(time, item.path());
            if (all.size() <= most_originals) return true;
            std::ranges::sort(all);
            for (size_t i = 0; i + most_originals < all.size(); ++i) std::filesystem::remove(all[i].second, error);
            return true;
        }

        struct picture { std::unique_ptr<uint8_t, void (*)(void*)> pixels; int width = 0, height = 0; };

        picture read_webp(const std::string& data)
        {
            picture out{{nullptr, WebPFree}};
            const WebPData source{reinterpret_cast<const uint8_t*>(data.data()), data.size()};
            const std::unique_ptr<WebPDemuxer, void (*)(WebPDemuxer*)> file(WebPDemux(&source), WebPDemuxDelete);
            WebPIterator frame;
            if (!file || !WebPDemuxGetFrame(file.get(), 1, &frame)) return out;
            if (static_cast<long long>(frame.width) * frame.height <= most_pixels)
                out.pixels.reset(WebPDecodeRGBA(frame.fragment.bytes, frame.fragment.size, &out.width, &out.height));
            WebPDemuxReleaseIterator(&frame);
            return out;
        }

        picture read_other(const std::string& data)
        {
            picture out{{nullptr, stbi_image_free}};
            const auto bytes = reinterpret_cast<const stbi_uc*>(data.data());
            const auto size = static_cast<int>(data.size());
            int channels = 0;
            if (!stbi_info_from_memory(bytes, size, &out.width, &out.height, &channels) ||
                static_cast<long long>(out.width) * out.height > most_pixels) return out;
            out.pixels.reset(stbi_load_from_memory(bytes, size, &out.width, &out.height, &channels, 4));
            return out;
        }

        // How much of the pixel is inside the shape, from 0 to 1. Edges are soft.
        double inside(const std::string& mode, const image_kind& kind, int x, int y)
        {
            const auto covered = [](double distance, double radius) { return std::clamp(radius - distance + .5, 0., 1.); };
            const double last_x = kind.width - 1, last_y = kind.height - 1;
            if (mode == "avatar" || mode == "badge") return covered(std::hypot(x - last_x / 2, y - last_y / 2), kind.width / 2.);
            const double corner = kind.width * .1;
            const double dx = std::max({corner - x, x - (last_x - corner), 0.}), dy = std::max({corner - y, y - (last_y - corner), 0.});
            const double share = covered(std::hypot(dx, dy), corner + .5);
            if (mode != "cover") return share;
            // The panel places the badge over the lower right corner. Cutting its ring here matches Discord,
            // because mpv draws images above the panel's own shapes.
            const double notch = kind.width * .881;
            return std::min(share, 1 - covered(std::hypot(x - notch, y - notch), kind.width * .2024));
        }
    }

    const image_kind* find_image_kind(const std::string& mode)
    {
        const auto found = kinds.find(mode);
        return found == kinds.end() ? nullptr : &found->second;
    }

    std::optional<std::vector<uint8_t>> decode_image(const std::string& data, const std::string& mode)
    {
        const auto kind = find_image_kind(mode);
        if (!kind || data.size() < 12 || data.size() > kind->limit) return std::nullopt;
        const auto image = data.starts_with("RIFF") && data.compare(8, 4, "WEBP") == 0 ? read_webp(data) : read_other(data);
        if (!image.pixels || image.width < 1 || image.height < 1) return std::nullopt;

        // The middle part with the shape of the frame, as Discord crops artwork.
        const double wide = static_cast<double>(kind->width) / kind->height * image.height / image.width;
        const double share_x = std::min(1., wide), share_y = std::min(1., 1 / wide);
        std::vector<uint8_t> out(static_cast<size_t>(kind->width) * kind->height * 4);
        STBIR_RESIZE resize;
        stbir_resize_init(&resize, image.pixels.get(), image.width, image.height, 0, out.data(), kind->width, kind->height, 0,
            STBIR_RGBA, STBIR_TYPE_UINT8);
        stbir_set_pixel_layouts(&resize, STBIR_RGBA, STBIR_BGRA);
        stbir_set_input_subrect(&resize, (1 - share_x) / 2, (1 - share_y) / 2, (1 + share_x) / 2, (1 + share_y) / 2);
        if (!stbir_resize_extended(&resize)) return std::nullopt;

        for (int y = 0; y < kind->height; ++y)
            for (int x = 0; x < kind->width; ++x)
            {
                const auto pixel = &out[(static_cast<size_t>(y) * kind->width + x) * 4];
                const double alpha = pixel[3] / 255. * inside(mode, *kind, x, y);
                if (alpha == 1) continue;
                for (int channel = 0; channel < 3; ++channel) pixel[channel] = static_cast<uint8_t>(std::lround(pixel[channel] * alpha));
                pixel[3] = static_cast<uint8_t>(std::lround(255 * alpha));
            }
        return out;
    }

    std::string cover_colour(const std::vector<uint8_t>& pixels)
    {
        // Colourful pixels vote for their hue. Greys, near black and near white say nothing about a cover.
        struct { double weight = 0, red = 0, green = 0, blue = 0; } hues[24];
        double all = 0;
        for (size_t i = 0; i + 3 < pixels.size(); i += 4)
        {
            if (pixels[i + 3] < 255) continue;
            const double blue = pixels[i] / 255., green = pixels[i + 1] / 255., red = pixels[i + 2] / 255.;
            const double high = std::max({red, green, blue}), low = std::min({red, green, blue}), range = high - low;
            if (high < .15 || range < .12) continue;
            const double turn = high == red ? std::fmod((green - blue) / range + 6, 6) : high == green ? (blue - red) / range + 2 : (red - green) / range + 4;
            const double weight = range / high * range;
            auto& hue = hues[static_cast<int>(turn * 4) % 24];
            hue.weight += weight; hue.red += red * weight; hue.green += green * weight; hue.blue += blue * weight;
            all += weight;
        }
        if (all * 4 < pixels.size() * .004) return {};
        const auto around = [&](int i) { return hues[(i + 23) % 24].weight + hues[i].weight + hues[(i + 1) % 24].weight; };
        int best = 0;
        for (int i = 1; i < 24; ++i) if (around(i) > around(best)) best = i;
        double weight = 0, red = 0, green = 0, blue = 0;
        for (const int i : {(best + 23) % 24, best, (best + 1) % 24})
        { weight += hues[i].weight; red += hues[i].red; green += hues[i].green; blue += hues[i].blue; }
        const auto part = [&](double sum) { return static_cast<int>(std::lround(255 * sum / weight)); };
        return std::format("{:02X}{:02X}{:02X}", part(red), part(green), part(blue));
    }

    image_loader::~image_loader()
    {
        { std::lock_guard hold(lock); stop = true; }
        wake.notify_all();
        for (auto& thread : threads) thread.join();
    }

    void image_loader::load(request next)
    {
        {
            std::lock_guard hold(lock);
            std::erase_if(queue, [&](const job& waiting) { return waiting.asked.file == next.file; });
            current[next.file] = ++tickets;
            queue.push_back({std::move(next), tickets});
            if (static_cast<size_t>(idle) < queue.size() && threads.size() < most_threads) threads.emplace_back([this] { loop(); });
        }
        wake.notify_one();
    }

    std::optional<std::string> image_loader::fetch(const transport& send, const request& asked, const std::function<bool()>& cancelled) const
    {
        const auto kind = find_image_kind(asked.mode);
        if (!kind) return std::nullopt;
        web_request request;
        request.url = asked.url;
        request.accept = "image/webp,image/png,image/jpeg,image/gif";
        request.timeout_ms = 10000;
        request.limit = kind->limit;
        // Card art such as the Cover Art Archive sends on to its storage. The account sites never do.
        for (int hop = 0; hop < 4; ++hop)
        {
            const auto host = host_of(request.url);
            if (host.empty() || (kind->account_sites_only && std::ranges::find(account_sites, host) == account_sites.end())) return std::nullopt;
            auto reply = send(request, cancelled);
            if (reply.status == 200) return std::move(reply.text);
            if (reply.status < 300 || reply.status >= 400 || reply.location.empty() || kind->account_sites_only) return std::nullopt;
            request.url = reply.location.starts_with("/") && !reply.location.starts_with("//") ? "https://" + host + reply.location : reply.location;
        }
        return std::nullopt;
    }

    void image_loader::loop()
    {
        transport send;
        std::unique_lock hold(lock);
        while (true)
        {
            ++idle;
            const auto ready = [&] { return stop || !queue.empty(); };
            if (!wake.wait_for(hold, 30s, ready))
            {
                hold.unlock();
                send = nullptr;     // closes the connections
                hold.lock();
                wake.wait(hold, ready);
            }
            --idle;
            if (stop) return;
            const auto [asked, ticket] = std::move(queue.back());
            queue.pop_back();
            hold.unlock();

            const auto replaced = [&, ticket = ticket] { std::lock_guard guard(lock); return stop || current[asked.file] != ticket; };
            std::optional<std::vector<uint8_t>> pixels;
            std::string original;
            try
            {
                if (asked.mode == "original") pixels = decode_image(read_file(path_of(asked.file)), asked.mode);
                if (!pixels)
                {
                    if (!send) send = connect();
                    if (auto data = fetch(send, asked, replaced))
                    {
                        pixels = decode_image(*data, asked.mode);
                        if (pixels && asked.mode == "original") original = std::move(*data);
                    }
                }
            }
            catch (const std::exception&) {}

            hold.lock();
            if (stop) return;
            if (current[asked.file] != ticket) continue;
            bool written = false;
            const auto colour = pixels ? cover_colour(*pixels) : std::string{};
            if (pixels && asked.mode == "original") try { written = original.empty() || keep_original(path_of(asked.file), original); } catch (const std::exception&) {}
            else if (pixels) try
            {
                std::ofstream file(path_of(asked.file), std::ios::binary);
                file.write(reinterpret_cast<const char*>(pixels->data()), static_cast<std::streamsize>(pixels->size()));
                file.close();
                written = !file.fail();
            }
            catch (const std::exception&) {}
            current.erase(asked.file);
            hold.unlock();
            done(asked, written, colour);
            hold.lock();
        }
    }
}
