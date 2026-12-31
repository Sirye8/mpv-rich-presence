// SPDX-License-Identifier: AGPL-3.0-or-later
#include "mpv_rich_presence/recognition/text.hpp"

#define PCRE2_CODE_UNIT_WIDTH 8
#include <pcre2.h>
#include <utf8proc.h>

#include <algorithm>
#include <atomic>
#include <cstdlib>
#include <mutex>
#include <stdexcept>
#include <unordered_set>

namespace mpvrp::recognition
{
    namespace
    {
        // Never destroyed: patterns in other files may outlive this one when the plugin unloads.
        auto& compiled_mutex = *new std::mutex;
        auto& compiled = *new std::unordered_set<std::atomic<void*>*>;

        char32_t next(std::string_view text, size_t& at)
        {
            utf8proc_int32_t c = 0;
            const auto size = utf8proc_iterate(reinterpret_cast<const utf8proc_uint8_t*>(text.data()) + at,
                static_cast<utf8proc_ssize_t>(text.size() - at), &c);
            if (size <= 0) { ++at; return U'\uFFFD'; }
            at += static_cast<size_t>(size);
            return static_cast<char32_t>(c);
        }

        void put(std::string& out, char32_t c)
        {
            if (c < 0x80) { out += static_cast<char>(c); return; }
            utf8proc_uint8_t bytes[4];
            const auto size = utf8proc_encode_char(static_cast<utf8proc_int32_t>(c), bytes);
            out.append(reinterpret_cast<const char*>(bytes), static_cast<size_t>(size));
        }

        std::string mapped(std::string_view text, int options)
        {
            utf8proc_uint8_t* result = nullptr;
            const auto size = utf8proc_map(reinterpret_cast<const utf8proc_uint8_t*>(text.data()),
                static_cast<utf8proc_ssize_t>(text.size()), &result, static_cast<utf8proc_option_t>(options));
            if (size < 0) return std::string(text);
            std::string out(reinterpret_cast<char*>(result), static_cast<size_t>(size));
            std::free(result);
            return out;
        }

        bool is_space(char32_t c)
        {
            if (c < 0x80) return c == ' ' || (c >= 9 && c <= 13) || (c >= 28 && c <= 31);
            return c == 0x85 || utf8proc_category(static_cast<utf8proc_int32_t>(c)) == UTF8PROC_CATEGORY_ZS || c == 0x2028 || c == 0x2029;
        }
    }

    // Regular expressions

    regex::regex(std::string pattern_, bool ignore_case_) : pattern(std::move(pattern_)), ignore_case(ignore_case_) {}

    regex::~regex()
    {
        std::lock_guard lock(compiled_mutex);
        compiled.erase(&code);
        if (auto* old = code.load()) pcre2_code_free(static_cast<pcre2_code*>(old));
    }

    void regex::release_all()
    {
        std::lock_guard lock(compiled_mutex);
        for (auto* slot : compiled) pcre2_code_free(static_cast<pcre2_code*>(slot->exchange(nullptr)));
        compiled.clear();
    }

    void* regex::compile() const
    {
        std::lock_guard lock(compiled_mutex);
        if (auto* ready = code.load()) return ready;
        int error = 0;
        PCRE2_SIZE offset = 0;
        auto* context = pcre2_compile_context_create(nullptr);
        pcre2_set_newline(context, PCRE2_NEWLINE_LF);
        auto* made = pcre2_compile(reinterpret_cast<PCRE2_SPTR>(pattern.data()), pattern.size(),
            PCRE2_UTF | PCRE2_UCP | PCRE2_NO_UTF_CHECK | (ignore_case ? PCRE2_CASELESS : 0), &error, &offset, context);
        pcre2_compile_context_free(context);
        if (!made)
        {
            PCRE2_UCHAR message[160];
            pcre2_get_error_message(error, message, sizeof(message));
            throw std::logic_error("Bad pattern at " + std::to_string(offset) + ": " + reinterpret_cast<char*>(message) + " in " + pattern);
        }
        code.store(made, std::memory_order_release);
        compiled.insert(&code);
        return made;
    }

    match regex::run(std::string_view text, size_t from, unsigned options) const
    {
        match result;
        if (from > text.size()) return result;
        const auto* program = static_cast<const pcre2_code*>(code.load(std::memory_order_acquire));
        if (!program) program = static_cast<const pcre2_code*>(compile());
        // One per thread, so a match costs no memory of its own.
        struct workspace
        {
            pcre2_match_data* data = pcre2_match_data_create(64, nullptr);
            pcre2_match_context* limits = pcre2_match_context_create(nullptr);
            workspace() { pcre2_set_match_limit(limits, 400000); }        // a hostile name gives up instead of hanging
            ~workspace() { pcre2_match_context_free(limits); pcre2_match_data_free(data); }
        };
        thread_local workspace work;
        const int count = pcre2_match(program, reinterpret_cast<PCRE2_SPTR>(text.data()), text.size(), from,
            options | PCRE2_NO_UTF_CHECK, work.data, work.limits);
        if (count > 0)
        {
            const auto* places = pcre2_get_ovector_pointer(work.data);
            uint32_t total = 0;
            pcre2_pattern_info(program, PCRE2_INFO_CAPTURECOUNT, &total);
            ++total;
            result.text = text;
            result.groups.reserve(total);
            for (uint32_t i = 0; i < total; ++i)
                result.groups.emplace_back(places[2 * i] == PCRE2_UNSET || static_cast<int>(i) >= count ? std::string::npos : places[2 * i], places[2 * i + 1]);
        }
        return result;
    }

    match regex::search(std::string_view text, size_t from) const { return run(text, from, 0); }
    match regex::prefix(std::string_view text) const { return run(text, 0, PCRE2_ANCHORED); }
    match regex::full(std::string_view text) const { return run(text, 0, PCRE2_ANCHORED | PCRE2_ENDANCHORED); }

    std::vector<match> regex::all(std::string_view text) const
    {
        std::vector<match> out;
        size_t at = 0;
        unsigned options = 0;
        while (auto found = run(text, at, options))
        {
            at = found.end();
            // After an empty match the next one must take something, or start later. Python does the same.
            options = found.start() == found.end() ? PCRE2_NOTEMPTY_ATSTART : 0;
            out.push_back(std::move(found));
        }
        return out;
    }

    std::vector<std::string> regex::split(std::string_view text) const
    {
        std::vector<std::string> out;
        size_t at = 0;
        for (const auto& found : all(text))
        {
            out.emplace_back(text.substr(at, found.start() - at));
            at = found.end();
        }
        out.emplace_back(text.substr(at));
        return out;
    }

    std::string regex::replace(std::string_view text, const std::function<std::string(const match&)>& with) const
    {
        std::string out;
        size_t at = 0;
        for (const auto& found : all(text))
        {
            out += text.substr(at, found.start() - at);
            out += with(found);
            at = found.end();
        }
        return out += text.substr(at);
    }

    std::string regex::replace(std::string_view text, std::string_view with, int limit) const
    {
        std::string out;
        size_t at = 0;
        int done = 0;
        for (const auto& found : all(text))
        {
            if (limit && done++ == limit) break;
            out += text.substr(at, found.start() - at);
            for (size_t i = 0; i < with.size(); ++i)
            {
                if (with[i] == '\\' && i + 1 < with.size() && with[i + 1] >= '0' && with[i + 1] <= '9') out += found[static_cast<size_t>(with[++i] - '0')];
                else out += with[i];
            }
            at = found.end();
        }
        return out += text.substr(at);
    }

    // Unicode

    std::string safe_text(std::string_view text, size_t most)
    {
        std::string out;
        size_t count = 0;
        for (size_t at = 0; at < text.size() && count < most; ++count) put(out, next(text, at));
        return out;
    }

    std::u32string wide(std::string_view text)
    {
        std::u32string out;
        out.reserve(text.size());
        for (size_t at = 0; at < text.size();) out += next(text, at);
        return out;
    }

    std::string narrow(std::u32string_view text)
    {
        std::string out;
        for (const auto c : text) put(out, c);
        return out;
    }

    size_t length(std::string_view text)
    {
        return static_cast<size_t>(std::count_if(text.begin(), text.end(), [](char c) { return (c & 0xC0) != 0x80; }));
    }

    bool is_ascii(std::string_view text)
    {
        return std::all_of(text.begin(), text.end(), [](char c) { return static_cast<unsigned char>(c) < 0x80; });
    }

    bool is_alpha(char32_t c)
    {
        if (c < 0x80) return (c | 32) >= 'a' && (c | 32) <= 'z';
        const auto category = utf8proc_category(static_cast<utf8proc_int32_t>(c));
        return category >= UTF8PROC_CATEGORY_LU && category <= UTF8PROC_CATEGORY_LO;
    }

    bool is_digit(char32_t c)
    {
        if (c < 0x80) return c >= '0' && c <= '9';
        return utf8proc_category(static_cast<utf8proc_int32_t>(c)) == UTF8PROC_CATEGORY_ND;
    }

    bool is_word(char32_t c)
    {
        if (c < 0x80) return is_alpha(c) || is_digit(c) || c == '_';
        const auto category = utf8proc_category(static_cast<utf8proc_int32_t>(c));
        return is_alpha(c) || (category >= UTF8PROC_CATEGORY_ND && category <= UTF8PROC_CATEGORY_NO);
    }

    static bool every(std::string_view text, bool (*test)(char32_t))
    {
        if (text.empty()) return false;
        for (size_t at = 0; at < text.size();) if (!test(next(text, at))) return false;
        return true;
    }

    bool all_alpha(std::string_view text) { return every(text, is_alpha); }
    bool all_digits(std::string_view text) { return every(text, is_digit); }
    bool all_alnum(std::string_view text) { return every(text, [](char32_t c) { return c != '_' && is_word(c); }); }

    std::string lower(std::string_view text)
    {
        std::string out;
        for (size_t at = 0; at < text.size();) put(out, static_cast<char32_t>(utf8proc_tolower(static_cast<utf8proc_int32_t>(next(text, at)))));
        return out;
    }

    std::string upper(std::string_view text)
    {
        std::string out;
        for (size_t at = 0; at < text.size();) put(out, static_cast<char32_t>(utf8proc_toupper(static_cast<utf8proc_int32_t>(next(text, at)))));
        return out;
    }

    std::string casefold(std::string_view text)
    {
        if (is_ascii(text)) return lower(text);
        return mapped(text, UTF8PROC_CASEFOLD);
    }

    std::string nfc(std::string_view text) { return is_ascii(text) ? std::string(text) : mapped(text, UTF8PROC_STABLE | UTF8PROC_COMPOSE); }
    std::string nfkc(std::string_view text) { return is_ascii(text) ? std::string(text) : mapped(text, UTF8PROC_STABLE | UTF8PROC_COMPOSE | UTF8PROC_COMPAT); }

    std::vector<std::string> words(std::string_view text)
    {
        std::vector<std::string> out;
        bool inside = false;
        for (size_t at = 0; at < text.size();)
        {
            const auto from = at;
            const auto c = next(text, at);
            if (is_space(c)) { inside = false; continue; }
            if (!inside) { out.emplace_back(); inside = true; }
            out.back() += text.substr(from, at - from);
        }
        return out;
    }

    std::string join(const std::vector<std::string>& parts, std::string_view with)
    {
        std::string out;
        for (size_t i = 0; i < parts.size(); ++i) { if (i) out += with; out += parts[i]; }
        return out;
    }

    std::string strip(std::string_view text, std::string_view characters)
    {
        const auto drop = wide(characters);
        const auto all = wide(text);
        size_t from = 0, to = all.size();
        while (from < to && drop.find(all[from]) != std::u32string::npos) ++from;
        while (to > from && drop.find(all[to - 1]) != std::u32string::npos) --to;
        return narrow(std::u32string_view(all).substr(from, to - from));
    }

    std::string first(std::string_view text, size_t characters)
    {
        size_t at = 0;
        while (characters-- && at < text.size()) next(text, at);
        return std::string(text.substr(0, at));
    }

    bool starts(std::string_view text, std::string_view with) { return text.starts_with(with); }

    std::string without_spaces(std::string text)
    {
        std::erase(text, ' ');
        return text;
    }

    // Letters that Unicode does not take apart on its own.
    static const char* spelled(char32_t c)
    {
        switch (c)
        {
        case U'×': return " x ";
        case U'½': return " 1/2";
        case U'♭': return " flat ";
        case U'æ': case U'Æ': return "ae";
        case U'œ': case U'Œ': return "oe";
        case U'ø': return "o";
        case U'Ø': return "O";
        case U'đ': return "d";
        case U'Đ': return "D";
        case U'ł': return "l";
        case U'Ł': return "L";
        case U'ð': return "d";
        case U'þ': return "th";
        case U'☆': case U'★': return " ";
        default: return nullptr;
        }
    }

    std::string norm(std::string_view text)
    {
        // Compatibility forms apart, then accents off.
        std::u32string plain;
        for (size_t at = 0; at < text.size();)
        {
            const auto c = next(text, at);
            if (c < 0x80) { plain += c; continue; }
            if (const auto* other = spelled(c)) { for (; *other; ++other) plain += static_cast<char32_t>(*other); continue; }
            utf8proc_int32_t parts[32];
            int last = 0;
            const auto count = utf8proc_decompose_char(static_cast<utf8proc_int32_t>(c), parts, 32,
                static_cast<utf8proc_option_t>(UTF8PROC_DECOMPOSE | UTF8PROC_COMPAT), &last);
            for (utf8proc_ssize_t i = 0; i < count && i < 32; ++i) plain += static_cast<char32_t>(parts[i]);
        }
        // "&" and a "+" between words mean "and".
        std::u32string joined;
        for (size_t i = 0; i < plain.size(); ++i)
        {
            const bool plus = plain[i] == '+' && i >= 2 && plain[i - 1] == ' ' && is_word(plain[i - 2])
                && i + 2 < plain.size() && plain[i + 1] == ' ' && is_word(plain[i + 2]);
            if (plain[i] == '&' || plus) joined += U" and ";
            else if (plain[i] < 0x80 || utf8proc_get_property(static_cast<utf8proc_int32_t>(plain[i]))->combining_class == 0) joined += plain[i];
        }
        const auto folded = wide(casefold(narrow(joined)));
        std::string out;
        bool gap = false;
        for (size_t i = 0; i < folded.size(); ++i)
        {
            const auto c = folded[i];
            if ((c == '\'' || c == U'’' || c == '`' || c == U'´') && i && is_word(folded[i - 1]) && i + 1 < folded.size() && is_word(folded[i + 1])) continue;
            if (!is_word(c) || c == '_') { gap = true; continue; }
            if (gap && !out.empty()) out += ' ';
            gap = false;
            put(out, c);
        }
        return out;
    }
}
