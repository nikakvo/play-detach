// Host test of the companion in src/zygisk/main.cpp, called by tests/run.sh.
// tests/run.sh copies readAll, writeAll, countEntries, writeStatus, the uid
// check and companionHandler out of the real main.cpp into
// companion_functions.inc (no Android headers needed) and builds this file
// with the host compiler: native_companion <scratch folder>
// In that folder: "list" stands for detach.list, "status" for the status
// file, "store" for the Play Store's data folder (owned by the test's uid).
// A process sends its uid and reads the answer over a socket pair.
// Prints "ok <name>" / "FAIL <name>".

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <string>

#define LOGE(...) fprintf(stderr, __VA_ARGS__)

namespace {
constexpr char kListPath[] = "list";
constexpr char kStatusPath[] = "status";
constexpr char kStoreData[] = "store";
constexpr size_t kMaxListBytes = 64 * 1024;
#include "companion_functions.inc"
}  // namespace

static int fails = 0;

static void check(const char* name, bool good) {
    printf("%s %s\n", good ? "ok" : "FAIL", name);
    if (!good) fails++;
}

// One companion call from a process with this uid: the list it was sent
// ("" for size 0, "?" when the answer could not be read)
static std::string ask(uint32_t uid) {
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) return "?";
    std::string got = "?";
    uint32_t size = 0;
    if (write(sv[0], &uid, sizeof(uid)) == static_cast<ssize_t>(sizeof(uid))) {
        companionHandler(sv[1]);
        close(sv[1]);
        if (read(sv[0], &size, sizeof(size)) == static_cast<ssize_t>(sizeof(size)) && size <= kMaxListBytes) {
            std::string buf(size, '\0');
            size_t have = 0;
            while (have < size) {
                ssize_t n = read(sv[0], &buf[have], size - have);
                if (n <= 0) break;
                have += static_cast<size_t>(n);
            }
            if (have == size) got = buf;
        }
    } else {
        close(sv[1]);
    }
    close(sv[0]);
    return got;
}

static bool statusThere() {
    struct stat st;
    return stat(kStatusPath, &st) == 0;
}

int main(int argc, char** argv) {
    if (argc < 2 || chdir(argv[1]) != 0) return 2;
    alarm(20);  // a protocol slip fails the test instead of hanging it
    const std::string list = "com.example.a\ncom.example.b\n";
    FILE* f = fopen(kListPath, "w");
    if (!f) return 2;
    fputs(list.c_str(), f);
    fclose(f);
    mkdir(kStoreData, 0700);
    const uint32_t me = static_cast<uint32_t>(getuid());

    unlink(kStatusPath);
    std::string got = ask(me + 1);
    check("another app's process with the Play Store's name gets no list", got == "");
    check("another app's process with the Play Store's name writes no status", !statusThere());

    got = ask(me);
    check("the Play Store's process gets the list", got == list);
    check("the Play Store's process writes the status", statusThere());

    unlink(kStatusPath);
    got = ask(me + 100000);
    check("the Play Store of another user gets the list", got == list);

    rmdir(kStoreData);
    unlink(kStatusPath);
    got = ask(me + 1);
    check("Play Store uid unknown: the list is sent as before", got == list);
    check("Play Store uid unknown: the status is written as before", statusThere());
    return fails ? 1 : 0;
}
