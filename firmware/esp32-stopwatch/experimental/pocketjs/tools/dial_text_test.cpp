// c++ -std=c++17 -Wall -Wextra tools/dial_text_test.cpp -o .build/dial_text_test && .build/dial_text_test
#include "../native/ohmydive_dial/src/dial_text.h"
#include <cstdio>

static int failures = 0;
static void check(const char* name, const std::string& got, const std::string& want)
{
    if (got == want) return;
    ++failures;
    std::printf("FAIL %s: got \"%s\", want \"%s\"\n", name, got.c_str(), want.c_str());
}

int main()
{
    using ohmydive::fit_line;
    check("empty", fit_line("", 10), "");
    check("ascii fits", fit_line("abcdefghij", 10), "abcdefghij");
    check("ascii cut", fit_line("abcdefghijk", 10), "abcdefgh…");
    check("cjk fits", fit_line("一二三四五", 10), "一二三四五");
    check("cjk cut", fit_line("一二三四五六", 10), "一二三四…");
    check("mixed cut", fit_line("a一二三四五", 10), "a一二三…");
    check("control", fit_line("a\nb", 10), "a b");
    check("emoji dropped", fit_line("好😀的", 10), "好的");
    check("truncated utf8", fit_line(std::string("好\xE5\xA5"), 10), "好");
    check("stray byte", fit_line(std::string("a\x80") + "b", 10), "ab");
    std::printf(failures ? "%d failed\n" : "dial_text: all passed\n", failures);
    return failures != 0;
}
