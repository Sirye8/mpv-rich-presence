// SPDX-License-Identifier: AGPL-3.0-or-later
// Downloads avatars, covers and badges for the panel and writes them as raw pixels that mpv can draw.
#pragma once

#include "mpv_rich_presence/live_web.hpp"

#include <condition_variable>
#include <cstdint>
#include <map>
#include <optional>
#include <thread>

namespace mpvrp
{
    struct image_kind { int width, height; size_t limit; bool account_sites_only; };
    // avatar, badge, cover, poster, film, square or original. Null for anything else.
    const image_kind* find_image_kind(const std::string& mode);

    // A PNG, JPEG, GIF or WebP file, filling the frame without stretching, with the kind's shape cut out.
    // Premultiplied BGRA rows from the top, or nothing when it cannot be read.
    std::optional<std::vector<uint8_t>> decode_image(const std::string& data, const std::string& mode);

    // The colour that stands out most in those pixels, as RRGGBB. Empty for a cover without one.
    std::string cover_colour(const std::vector<uint8_t>& pixels);

    class image_loader
    {
    public:
        struct request { std::string url, mode, file, sender; };
        // Called from one of the loader's own threads.
        using answer = std::function<void(const request&, bool ready, const std::string& colour)>;

        image_loader(std::function<transport()> connect, answer done) : connect(std::move(connect)), done(std::move(done)) {}
        ~image_loader();
        image_loader(const image_loader&) = delete;
        image_loader& operator=(const image_loader&) = delete;

        // Original keeps the downloaded picture itself, and uses the one in the file when there is one already.
        // The newest request goes first. A second one for the same file replaces the first, which gets no answer.
        void load(request next);

    private:
        struct job { request asked; int ticket; };
        void loop();
        std::optional<std::string> fetch(const transport& send, const request& asked, const std::function<bool()>& cancelled) const;

        std::function<transport()> connect;
        answer done;
        std::mutex lock;
        std::condition_variable wake;
        std::vector<job> queue;
        std::map<std::string, int> current;     // the ticket each file waits for
        int tickets = 0, idle = 0;
        bool stop = false;
        std::vector<std::thread> threads;
    };
}
