// SPDX-License-Identifier: MIT
// Host unit test (ASan+UBSan) for SandboxShaderPack.h
#import <Foundation/Foundation.h>
#include "../SandboxShaderPack.h"

#include <assert.h>
#include <dirent.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>

#include <atomic>
#include <set>
#include <string>
#include <vector>

static void makeKey(uint32_t id, uint8_t out[32]) {
    CC_SHA256(&id, sizeof id, out);
}

static void assertOnlyAllowedFiles(const std::string &dir) {
    DIR *dp = opendir(dir.c_str());
    assert(dp != nullptr);
    std::set<std::string> allowed = {".", "..", "libraries.data", "libraries.list", "libraries.list.tmp"};
    struct dirent *ent = nullptr;
    while ((ent = readdir(dp)) != nullptr) {
        std::string name(ent->d_name);
        if (allowed.find(name) == allowed.end()) {
            fprintf(stderr, "UNEXPECTED FILE IN SANDBOX PACK DIR: %s\n", name.c_str());
            closedir(dp);
            assert(false);
        }
    }
    closedir(dp);
}

struct ThreadCtx {
    sandboxpack::ShaderPackStore *store;
    int tid;
    std::atomic<int> *failures;
};

static void *concurrentWriter(void *arg) {
    ThreadCtx *ctx = static_cast<ThreadCtx *>(arg);
    for (int i = 0; i < 20; ++i) {
        // Overlap half the keys across threads to stress duplicate write deduplication.
        const uint32_t keyId = (i % 2 == 0) ? (uint32_t)(1000 + i) : (uint32_t)(2000 + ctx->tid * 100 + i);
        uint8_t key[32];
        makeKey(keyId, key);
        std::vector<uint8_t> payload(256 + (keyId % 512), (uint8_t)(keyId & 0xFF));
        std::string warn = (i % 3 == 0) ? ("warn-" + std::to_string(keyId)) : "";
        if (!ctx->store->write(key, payload.data(), payload.size(), warn.data(), warn.size())) {
            ctx->failures->fetch_add(1);
            continue;
        }
        std::vector<uint8_t> got;
        std::string gotWarn;
        if (!ctx->store->read(key, got, gotWarn) || got != payload || gotWarn != warn) {
            ctx->failures->fetch_add(1);
        }
    }
    return nullptr;
}

int main(void) {
    char tmpl[] = "/tmp/opd_sandbox_pack_test_XXXXXX";
    char *dir = mkdtemp(tmpl);
    assert(dir != nullptr);
    std::string dirStr(dir);

    // 1. Write & read round-trip + persistence across reopen
    {
        sandboxpack::ShaderPackStore store(dirStr);
        assert(store.openAndLoad());
        for (uint32_t i = 0; i < 12; ++i) {
            uint8_t key[32];
            makeKey(i, key);
            std::vector<uint8_t> data(128 + i * 37, (uint8_t)(0xA0 + i));
            std::string warn = (i % 2 == 0) ? ("warning #" + std::to_string(i)) : "";
            assert(store.write(key, data.data(), data.size(), warn.data(), warn.size()));
        }
        assert(store.entryCount() == 12);
        assertOnlyAllowedFiles(dirStr);
    }

    // Reopen fresh instance (simulates process quit & relaunch)
    {
        sandboxpack::ShaderPackStore store(dirStr);
        assert(store.openAndLoad());
        assert(store.entryCount() == 12);
        for (uint32_t i = 0; i < 12; ++i) {
            uint8_t key[32];
            makeKey(i, key);
            std::vector<uint8_t> got;
            std::string gotWarn;
            assert(store.read(key, got, gotWarn));
            std::vector<uint8_t> expected(128 + i * 37, (uint8_t)(0xA0 + i));
            std::string expectedWarn = (i % 2 == 0) ? ("warning #" + std::to_string(i)) : "";
            assert(got == expected);
            assert(gotWarn == expectedWarn);
        }
    }

    // 2. Delete libraries.list -> must auto-rebuild from libraries.data
    assert(unlink((dirStr + "/libraries.list").c_str()) == 0);
    {
        sandboxpack::ShaderPackStore store(dirStr);
        assert(store.openAndLoad());
        assert(store.entryCount() == 12);
        uint8_t key[32];
        makeKey(7, key);
        std::vector<uint8_t> got;
        std::string gotWarn;
        assert(store.read(key, got, gotWarn));
        assert(got.size() == 128 + 7 * 37);
    }

    // 3. 8-thread concurrent write + read stress
    {
        sandboxpack::ShaderPackStore store(dirStr);
        assert(store.openAndLoad());
        std::atomic<int> failures{0};
        pthread_t th[8];
        ThreadCtx ctx[8];
        for (int t = 0; t < 8; ++t) {
            ctx[t] = {&store, t, &failures};
            assert(pthread_create(&th[t], nullptr, concurrentWriter, &ctx[t]) == 0);
        }
        for (int t = 0; t < 8; ++t) pthread_join(th[t], nullptr);
        assert(failures.load() == 0);
        assertOnlyAllowedFiles(dirStr);
    }

    // 4. Truncated/corrupt tail recovery + SHA-256 tamper rejection
    {
        int fd = open((dirStr + "/libraries.data").c_str(), O_RDWR | O_APPEND);
        assert(fd >= 0);
        const char garbage[23] = "partial-torn-write-123";
        assert(write(fd, garbage, sizeof garbage) == sizeof garbage);
        close(fd);
        // Remove list so reopen scans full data including torn tail
        unlink((dirStr + "/libraries.list").c_str());

        sandboxpack::ShaderPackStore store(dirStr);
        assert(store.openAndLoad());
        uint8_t key[32];
        makeKey(5, key);
        std::vector<uint8_t> got;
        std::string gotWarn;
        assert(store.read(key, got, gotWarn));
    }

    // Flip 1 byte in record #0 payload -> SHA-256 must reject it!
    {
        int fd = open((dirStr + "/libraries.data").c_str(), O_RDWR);
        assert(fd >= 0);
        uint8_t b = 0;
        assert(pread(fd, &b, 1, sizeof(sandboxpack::RecordHeader) + 2) == 1);
        b ^= 0xFF;
        assert(pwrite(fd, &b, 1, sizeof(sandboxpack::RecordHeader) + 2) == 1);
        close(fd);

        sandboxpack::ShaderPackStore store(dirStr);
        assert(store.openAndLoad());
        uint8_t key0[32], key1[32];
        makeKey(0, key0);
        makeKey(1, key1);
        std::vector<uint8_t> got;
        std::string gotWarn;
        assert(!store.read(key0, got, gotWarn));  // corrupted -> MUST reject
        assert(store.read(key1, got, gotWarn));   // intact -> MUST pass
    }

    // 5. Size cap enforcement
    {
        char capTmpl[] = "/tmp/opd_sandbox_pack_cap_XXXXXX";
        char *capDir = mkdtemp(capTmpl);
        assert(capDir != nullptr);
        sandboxpack::ShaderPackStore smallStore(capDir, 1024);
        assert(smallStore.openAndLoad());
        uint8_t k1[32], k2[32];
        makeKey(101, k1);
        makeKey(102, k2);
        std::vector<uint8_t> chunk(600, 0x42);
        assert(smallStore.write(k1, chunk.data(), chunk.size(), nullptr, 0));
        assert(!smallStore.write(k2, chunk.data(), chunk.size(), nullptr, 0));  // exceeds 1024B cap
        unlink((std::string(capDir) + "/libraries.data").c_str());
        unlink((std::string(capDir) + "/libraries.list").c_str());
        rmdir(capDir);
    }

    // 6. Post-torn-tail write MUST heal (truncate) garbage tail and survive reopen without libraries.list!
    {
        char healTmpl[] = "/tmp/opd_sandbox_pack_heal_XXXXXX";
        char *healDir = mkdtemp(healTmpl);
        assert(healDir != nullptr);
        std::string hdir(healDir);
        uint8_t kPre[32], kPost[32];
        makeKey(7001, kPre);
        makeKey(7002, kPost);
        std::vector<uint8_t> dPre(300, 0x11), dPost(450, 0x22);
        {
            sandboxpack::ShaderPackStore s(hdir);
            assert(s.openAndLoad());
            assert(s.write(kPre, dPre.data(), dPre.size(), nullptr, 0));
        }
        // Simulate SIGKILL mid-write leaving 37 bytes of torn garbage at EOF
        int fd = open((hdir + "/libraries.data").c_str(), O_RDWR | O_APPEND);
        assert(fd >= 0);
        const char garbage[37] = "torn-mid-record-crash-garbage-123456";
        assert(write(fd, garbage, sizeof garbage) == sizeof garbage);
        close(fd);
        unlink((hdir + "/libraries.list").c_str());

        // Reopen, write new key kPost (must truncate garbage before appending!)
        {
            sandboxpack::ShaderPackStore s(hdir);
            assert(s.openAndLoad());
            assert(s.write(kPost, dPost.data(), dPost.size(), "post-heal", 9));
        }
        // Delete libraries.list again -> reopen MUST scan libraries.data and find BOTH kPre and kPost!
        unlink((hdir + "/libraries.list").c_str());
        {
            sandboxpack::ShaderPackStore s(hdir);
            assert(s.openAndLoad());
            assert(s.entryCount() == 2);
            std::vector<uint8_t> g1, g2;
            std::string w1, w2;
            assert(s.read(kPre, g1, w1) && g1 == dPre);
            assert(s.read(kPost, g2, w2) && g2 == dPost && w2 == "post-heal");
        }
        assertOnlyAllowedFiles(hdir);
        unlink((hdir + "/libraries.data").c_str());
        unlink((hdir + "/libraries.list").c_str());
        rmdir(hdir.c_str());
    }

    // 7. Integer-overflow corrupt RecordHeader & IndexEntry rejection
    {
        char ovfTmpl[] = "/tmp/opd_sandbox_pack_ovf_XXXXXX";
        char *ovfDir = mkdtemp(ovfTmpl);
        assert(ovfDir != nullptr);
        std::string odir(ovfDir);
        sandboxpack::RecordHeader badHdr = {};
        badHdr.magic = sandboxpack::kDataMagic;
        badHdr.warningBytes = 16;
        badHdr.metallibBytes = UINT64_MAX - 8;  // would wrap if added naively!
        int fd = open((odir + "/libraries.data").c_str(), O_RDWR | O_CREAT | O_TRUNC, 0600);
        assert(fd >= 0);
        assert(write(fd, &badHdr, sizeof badHdr) == sizeof badHdr);
        close(fd);

        sandboxpack::IndexHeader badIh = {sandboxpack::kIndexMagic, 1, sizeof badHdr};
        sandboxpack::IndexEntry badEnt = {};
        badEnt.offset = UINT64_MAX - 16;  // would wrap if added naively!
        badEnt.warningBytes = 4;
        badEnt.metallibBytes = 32;
        fd = open((odir + "/libraries.list").c_str(), O_RDWR | O_CREAT | O_TRUNC, 0600);
        assert(fd >= 0);
        assert(write(fd, &badIh, sizeof badIh) == sizeof badIh);
        assert(write(fd, &badEnt, sizeof badEnt) == sizeof badEnt);
        close(fd);

        sandboxpack::ShaderPackStore s(odir);
        assert(s.openAndLoad());
        assert(s.entryCount() == 0);
        // Writing a valid key after corrupt RecordHeader+IndexEntry must heal (truncate to 0) and survive reopen.
        uint8_t kGood[32];
        makeKey(8001, kGood);
        std::vector<uint8_t> dGood(128, 0x5A);
        assert(s.write(kGood, dGood.data(), dGood.size(), nullptr, 0));
        unlink((odir + "/libraries.list").c_str());
        sandboxpack::ShaderPackStore s2(odir);
        assert(s2.openAndLoad());
        assert(s2.entryCount() == 1);
        std::vector<uint8_t> gotGood;
        std::string wGood;
        assert(s2.read(kGood, gotGood, wGood) && gotGood == dGood);
        unlink((odir + "/libraries.data").c_str());
        unlink((odir + "/libraries.list").c_str());
        rmdir(odir.c_str());
    }

    // 8. Multi-process fork() concurrent writer stress (4 child processes)
    {
        char mpTmpl[] = "/tmp/opd_sandbox_pack_mp_XXXXXX";
        char *mpDir = mkdtemp(mpTmpl);
        assert(mpDir != nullptr);
        std::string mdir(mpDir);
        pid_t kids[4];
        for (int p = 0; p < 4; ++p) {
            pid_t pid = fork();
            assert(pid >= 0);
            if (pid == 0) {
                sandboxpack::ShaderPackStore s(mdir);
                if (!s.openAndLoad()) _exit(10);
                for (int i = 0; i < 15; ++i) {
                    uint32_t id = (i % 3 == 0) ? (uint32_t)(9000 + i) : (uint32_t)(9100 + p * 50 + i);
                    uint8_t k[32];
                    makeKey(id, k);
                    std::vector<uint8_t> buf(192 + (id % 256), (uint8_t)(id & 0xFF));
                    if (!s.write(k, buf.data(), buf.size(), nullptr, 0)) _exit(11);
                }
                _exit(0);
            }
            kids[p] = pid;
        }
        for (int p = 0; p < 4; ++p) {
            int st = 0;
            assert(waitpid(kids[p], &st, 0) == kids[p]);
            assert(WIFEXITED(st) && WEXITSTATUS(st) == 0);
        }
        unlink((mdir + "/libraries.list").c_str());
        sandboxpack::ShaderPackStore verify(mdir);
        assert(verify.openAndLoad());
        for (int p = 0; p < 4; ++p) {
            for (int i = 0; i < 15; ++i) {
                uint32_t id = (i % 3 == 0) ? (uint32_t)(9000 + i) : (uint32_t)(9100 + p * 50 + i);
                uint8_t k[32];
                makeKey(id, k);
                std::vector<uint8_t> got;
                std::string w;
                std::vector<uint8_t> exp(192 + (id % 256), (uint8_t)(id & 0xFF));
                assert(verify.read(k, got, w) && got == exp);
            }
        }
        assertOnlyAllowedFiles(mdir);
        unlink((mdir + "/libraries.data").c_str());
        unlink((mdir + "/libraries.list").c_str());
        rmdir(mdir.c_str());
    }

    // Cleanup
    unlink((dirStr + "/libraries.data").c_str());
    unlink((dirStr + "/libraries.list").c_str());
    rmdir(dirStr.c_str());
    printf("PASS: sandbox_shader_pack_test (8/8 suites, ASan+UBSan, 8T+4proc, torn-tail heal, u64-ovf, SHA256, allowlist)\n");
    return 0;
}
