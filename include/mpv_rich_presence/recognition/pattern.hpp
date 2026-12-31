// SPDX-License-Identifier: AGPL-3.0-or-later
// RX(pattern) or RX(pattern, true) for ignoring case: a regular expression written where it is used.
#pragma once

#include "mpv_rich_presence/recognition/text.hpp"

#define RX(...) ([]() -> const ::mpvrp::recognition::regex& { static const ::mpvrp::recognition::regex pattern(__VA_ARGS__); return pattern; }())
