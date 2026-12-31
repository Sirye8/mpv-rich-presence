// SPDX-License-Identifier: AGPL-3.0-or-later
// Unicode text and regular expressions for recognition. Everything is UTF-8; positions are bytes.
#pragma once

#include <atomic>
#include <functional>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace mpvrp::recognition
{
    // One match. Group 0 is the whole match; a group that took no part is "absent".
    class match
    {
    public:
        explicit operator bool() const { return !groups.empty(); }
        size_t start(size_t group = 0) const { return groups[group].first; }
        size_t end(size_t group = 0) const { return groups[group].second; }
        bool has(size_t group) const { return group < groups.size() && groups[group].first != std::string::npos; }
        std::string operator[](size_t group) const { return has(group) ? text.substr(start(group), end(group) - start(group)) : std::string{}; }
        std::string text;
        std::vector<std::pair<size_t, size_t>> groups;
    };

    // A regular expression with the behaviour of Python's re. It is compiled on first use and can be freed
    // again with release_all(), so an idle player keeps none of them. Use from one thread at a time.
    class regex
    {
    public:
        explicit regex(std::string pattern, bool ignore_case = false);
        ~regex();
        regex(const regex&) = delete;
        regex& operator=(const regex&) = delete;

        match search(std::string_view text, size_t from = 0) const;
        match prefix(std::string_view text) const;      // re.match
        match full(std::string_view text) const;        // re.fullmatch
        bool test(std::string_view text) const { return bool(search(text)); }
        std::vector<match> all(std::string_view text) const;
        std::vector<std::string> split(std::string_view text) const;
        std::string replace(std::string_view text, std::string_view with, int limit = 0) const;     // \1 and \2 work
        std::string replace(std::string_view text, const std::function<std::string(const match&)>& with) const;
        static void release_all();
    private:
        match run(std::string_view text, size_t from, unsigned options) const;
        std::string pattern;
        bool ignore_case;
        void* compile() const;
        mutable std::atomic<void*> code = nullptr;
    };

    // Replaces broken UTF-8 and cuts absurd lengths, so no later step meets either.
    std::string safe_text(std::string_view text, size_t most = 1024);

    std::u32string wide(std::string_view text);
    std::string narrow(std::u32string_view text);
    size_t length(std::string_view text);               // in characters
    bool is_ascii(std::string_view text);
    bool is_alpha(char32_t c);
    bool is_digit(char32_t c);
    bool is_word(char32_t c);                           // \w
    bool all_alpha(std::string_view text);              // str.isalpha
    bool all_alnum(std::string_view text);
    bool all_digits(std::string_view text);
    std::string lower(std::string_view text);
    std::string upper(std::string_view text);
    std::string casefold(std::string_view text);
    std::string nfc(std::string_view text);
    std::string nfkc(std::string_view text);
    std::vector<std::string> words(std::string_view text);                      // str.split()
    std::string join(const std::vector<std::string>& parts, std::string_view with = " ");
    std::string strip(std::string_view text, std::string_view characters);      // str.strip(characters)
    std::string first(std::string_view text, size_t characters);
    bool starts(std::string_view text, std::string_view with);
    std::string without_spaces(std::string text);

    // The form titles are compared in: no case, accents or punctuation, single spaces.
    std::string norm(std::string_view text);
}
