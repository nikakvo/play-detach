// Host test of the detach core in src/zygisk/main.cpp, called by tests/run.sh.
// tests/run.sh copies the list parser (parseList, isDetached, countEntries) and
// the binder check (ParcelReader, maybeDetach) with the constants and globals
// they use out of the real main.cpp into detach_functions.inc (no Android
// headers needed) and builds this file with the host compiler: native_detach
// Prints "ok <name>" / "FAIL <name>".

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <string>
#include <vector>

namespace {
#include "detach_functions.inc"
}  // namespace

static int fails = 0;

static void check(const char* name, bool good) {
    printf("%s %s\n", good ? "ok" : "FAIL", name);
    if (!good) fails++;
}

// The list as the companion sends it: parsed in place, kept until the next load
static std::string g_text;
static void loadList(const std::string& text) {
    free(g_pkgs);
    g_pkgs = nullptr;
    g_pkgCount = 0;
    g_text = text;
    parseList(g_text.data(), g_text.size());
}

static bool listed(const char* name) {
    std::u16string s;
    for (const char* p = name; *p; p++) s.push_back(static_cast<char16_t>(*p));
    return isDetached(s.data(), static_cast<uint32_t>(s.size()));
}

// A parcel as Parcel::writeInterfaceToken + writeString16 lay it out
struct Parcel {
    std::vector<uint8_t> b;
    void u32(uint32_t v) {
        uint8_t x[4];
        memcpy(x, &v, 4);
        b.insert(b.end(), x, x + 4);
    }
    void str16(const char* s, int32_t len = -2) {
        size_t n = strlen(s);
        u32(static_cast<uint32_t>(len == -2 ? static_cast<int32_t>(n) : len));
        if (len == -1) return;  // null string: no characters
        for (size_t i = 0; i <= n; i++) {
            char16_t c = i < n ? static_cast<char16_t>(s[i]) : 0;
            uint8_t x[2];
            memcpy(x, &c, 2);
            b.insert(b.end(), x, x + 2);
        }
        while (b.size() % 4) b.push_back(0);
    }
};

// Header of an IPackageManager call: API 30+ (SYST marker) or API 29
static Parcel header(int api, const char* desc = "android.content.pm.IPackageManager") {
    Parcel p;
    p.u32(0);           // strict mode policy
    p.u32(0xffffffff);  // work source uid
    if (api >= 30) p.u32(kSystHeader);
    p.str16(desc);
    return p;
}

// Runs maybeDetach on the parcel the way the API level sets it up; returns
// the first character of the package name afterwards (0 = blanked)
static char16_t run(Parcel p, int api, size_t pkgAt, size_t cut = 0) {
    g_headerWords = api >= 30 ? 3 : 2;
    g_checkSyst = api >= 30;
    RawParcel raw{0, p.b.data(), p.b.size() - cut};
    maybeDetach(&raw);
    char16_t c;
    memcpy(&c, p.b.data() + pkgAt, 2);
    return c;
}

static bool blanked(int api, const char* pkg, const char* desc = "android.content.pm.IPackageManager") {
    Parcel p = header(api, desc);
    size_t at = p.b.size() + 4;
    p.str16(pkg);
    p.u32(0);  // userId
    return run(p, api, at) == 0;
}


int main() {
    loadList("# comment\n  com.example.app  \r\ncom.example.two\n\ncom example.bad\ncom.ex;ample\n" +
             std::string(256, 'a') + "\n" + std::string(255, 'b') + "\nlast.no.newline");
    check("list: names with spaces, CR and no final newline are read", listed("com.example.app") && listed("last.no.newline"));
    check("list: comments, blank lines and invalid names are skipped", g_pkgCount == 4 && !listed("com example.bad"));
    check("list: a name over 255 characters is skipped, 255 is read", !listed(std::string(256, 'a').c_str()) &&
                                                                          listed(std::string(255, 'b').c_str()));
    check("list: a prefix or a longer name does not match", !listed("com.example") && !listed("com.example.apps"));

    std::string big;
    for (int i = 0; i < 2100; i++) big += "p" + std::to_string(i) + "\n";
    loadList(big);
    check("list: at most 2048 names are read", g_pkgCount == 2048 && listed("p2047") && !listed("p2048"));
    // countEntries counts every non-blank, non-comment line, also invalid names
    // (a deliberate non-change: it only feeds the status file)
    const char cnt[] = "# c\n a\n\n\t\r\nb c\n#x\nd";
    check("countEntries: lines that are not blank or comments", countEntries(cnt, sizeof(cnt) - 1) == 3);

    loadList("com.example.app\n");
    check("parcel API 30+: a detached app is blanked", blanked(30, "com.example.app"));
    check("parcel API 29: a detached app is blanked", blanked(29, "com.example.app"));
    check("parcel: an app not on the list is left alone", !blanked(30, "com.example.other"));
    check("parcel: another interface is left alone", !blanked(30, "com.example.app", "android.content.pm.IPackageInstaller"));
    {
        // API 30+ without the SYST marker (an API 29 layout) is not touched
        Parcel p = header(29);
        size_t at = p.b.size() + 4;
        p.str16("com.example.app");
        check("parcel API 30+: no SYST marker, left alone", run(p, 30, at) != 0);
        // the API 30+ layout with another word where the marker belongs
        Parcel q = header(30);
        memset(q.b.data() + 8, 0, 4);
        at = q.b.size() + 4;
        q.str16("com.example.app");
        check("parcel API 30+: a wrong marker word, left alone", run(q, 30, at) != 0);
    }
    {
        // cut in the middle of the package name: never read past the end
        Parcel p = header(30);
        size_t at = p.b.size() + 4;
        p.str16("com.example.app");
        check("parcel: cut short inside the name, left alone", run(p, 30, at, 6) != 0);
    }
    {
        Parcel p = header(30);
        size_t at = p.b.size() + 4;
        p.str16("com.example.app", 5000);
        check("parcel: name length over 4096, left alone", run(p, 30, at) != 0);
    }
    {
        Parcel p = header(30);
        p.str16("", -1);
        RawParcel raw{0, p.b.data(), p.b.size()};
        g_headerWords = 3;
        g_checkSyst = true;
        maybeDetach(&raw);
        check("parcel: a null package name is passed through", true);
    }
    {
        Parcel p = header(30);
        p.u32(0);  // empty package name
        p.u32(0);
        RawParcel raw{0, p.b.data(), p.b.size()};
        maybeDetach(&raw);
        RawParcel none{0, nullptr, 0};
        maybeDetach(&none);
        maybeDetach(nullptr);
        check("parcel: empty name, no data and no parcel are passed through", true);
    }
    free(g_pkgs);
    return fails ? 1 : 0;
}
