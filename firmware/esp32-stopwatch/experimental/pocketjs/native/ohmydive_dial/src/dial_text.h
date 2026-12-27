#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

namespace ohmydive {

/// One display line: control characters become spaces, code points outside the
/// BMP (emoji, not in the font atlas) are dropped, invalid UTF-8 is skipped and
/// text wider than `max_columns` ends in "…". ASCII counts 1 column, others 2.
inline std::string fit_line(const std::string& in, int max_columns)
{
    std::string out;
    size_t cut = 0; // length of `out` that still leaves room for the ellipsis
    int columns = 0;
    for (size_t i = 0; i < in.size();) {
        const uint8_t c = static_cast<uint8_t>(in[i]);
        size_t len = c < 0x80 ? 1 : (c >= 0xC2 && c < 0xE0) ? 2 : (c >= 0xE0 && c < 0xF0) ? 3 : (c >= 0xF0 && c < 0xF5) ? 4 : 0;
        bool valid = len != 0 && i + len <= in.size();
        for (size_t k = 1; valid && k < len; ++k) valid = (static_cast<uint8_t>(in[i + k]) & 0xC0) == 0x80;
        if (!valid) { ++i; continue; }
        if (len == 4) { i += len; continue; }
        const int width = len == 1 ? 1 : 2;
        if (columns + width > max_columns) {
            out.resize(cut);
            return out + "…";
        }
        if (len == 1 && (c < 0x20 || c == 0x7F)) out.push_back(' ');
        else out.append(in, i, len);
        columns += width;
        i += len;
        if (columns + 2 <= max_columns) cut = out.size();
    }
    return out;
}

} // namespace ohmydive
