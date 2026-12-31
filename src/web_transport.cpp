// SPDX-License-Identifier: AGPL-3.0-or-later
// The only part of recognition that touches the network.
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "mpv_rich_presence/live_web.hpp"

#include <cpr/cpr.h>

#include <map>
#include <memory>
#include <mutex>

namespace mpvrp
{
    constexpr size_t largest_answer = 4'000'000;

    transport make_transport(std::string user_agent)
    {
        struct connections { std::map<std::string, std::unique_ptr<cpr::Session>> open; std::mutex lock; };
        auto shared = std::make_shared<connections>();
        return [shared, user_agent = std::move(user_agent)](const web_request& request, const std::function<bool()>& cancelled)
        {
            const auto host_end = request.url.find('/', request.url.find("://") + 3);
            const auto host = request.url.substr(0, host_end) + (request.head ? " head" : "");
            cpr::Session* session;
            {
                std::lock_guard lock(shared->lock);
                auto& slot = shared->open[host];
                if (!slot) slot = std::make_unique<cpr::Session>();
                session = slot.get();
            }
            session->SetUrl(cpr::Url{request.url});
            cpr::Header header{{"User-Agent", user_agent}, {"Accept", request.accept.empty() ? "application/json" : request.accept}};
            if (!request.token.empty()) header["Authorization"] = "Bearer " + request.token;
            if (!request.body.empty()) header["Content-Type"] = request.body.starts_with('{') ? "application/json" : "application/x-www-form-urlencoded";
            session->SetHeader(header);
            session->SetRedirect(cpr::Redirect{false});
            session->SetConnectTimeout(cpr::ConnectTimeout{5000});
            session->SetTimeout(cpr::Timeout{request.timeout_ms});
            session->SetProgressCallback(cpr::ProgressCallback{[&](auto, auto got, auto, auto, auto) { return !cancelled() && got < static_cast<decltype(got)>(largest_answer); }});
            if (!request.body.empty()) session->SetBody(cpr::Body{request.body});
            const auto r = request.head ? session->Head() : request.body.empty() ? session->Get() : session->Post();
            session->SetProgressCallback(cpr::ProgressCallback{[](auto, auto, auto, auto, auto) { return true; }});
            web_reply out;
            if (r.error) return out;
            out.status = r.status_code;
            out.text = r.text;
            if (const auto at = r.header.find("Retry-After"); at != r.header.end()) out.retry_after = std::atoi(at->second.c_str());
            if (const auto at = r.header.find("Location"); at != r.header.end()) out.location = at->second;
            if (const auto at = r.header.find(request.head ? "Content-Type" : "X-Relay-Reason"); at != r.header.end()) out.reason = at->second;
            return out;
        };
    }
}
