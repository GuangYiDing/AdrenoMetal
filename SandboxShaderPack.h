// SPDX-License-Identifier: MIT
#pragma once
// Crash-safe, multi-process/multi-thread 2-file shader cache pack matching Apple's
// Metal sandbox allowlist:
//   <DARWIN_USER_CACHE_DIR>[/<CFBundleIdentifier>]/com.apple.metal/<subdir>/
//     libraries.data       (append-only SHA-256-verified framed records)
//     libraries.list       (fast lookup index, atomically updated via libraries.list.tmp)
//
// Chromium's macOS gpu.sb, WebKit's GPU sandbox, and App Sandbox explicitly allow
// file-read*/file-write-create/file-write-data/file-write-unlink on:
//   ^<dir>/com\.apple\.metal/[^/]+/(libraries|functions)[0-9]*\.(data|list)(\.tmp)?$
// Using this exact 2-file contract gives strongly sandboxed GPU processes (Ego Lite,
// Google Chrome, Electron, WebKit) full persistent shader caching across restarts
// with zero sandbox violations and zero external daemons.

#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#include <array>
#include <cstdint>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

extern "C" int sandbox_check(pid_t pid, const char *operation, int type, ...);

namespace sandboxpack {

static constexpr uint32_t kDataMagic = 0x3150534Eu;   // "NSP1"
static constexpr uint32_t kIndexMagic = 0x3149534Eu;  // "NSI1"
static constexpr uint64_t kMaxDataBytes = 128ull << 20;
static constexpr uint32_t kMaxEntryBytes = 32u << 20;
static constexpr int kSandboxFilterPathNoReport = 1 | 0x40000000;

struct RecordHeader {
    uint32_t magic;
    uint32_t warningBytes;
    uint64_t metallibBytes;
    uint8_t key[32];
    uint8_t digest[32];
};
static_assert(sizeof(RecordHeader) == 80, "RecordHeader layout");

struct IndexHeader {
    uint32_t magic;
    uint32_t count;
    uint64_t dataBytes;
};
static_assert(sizeof(IndexHeader) == 16, "IndexHeader layout");

struct IndexEntry {
    uint8_t key[32];
    uint64_t offset;
    uint32_t warningBytes;
    uint32_t metallibBytes;
};
static_assert(sizeof(IndexEntry) == 48, "IndexEntry layout");

struct KeyHash {
    size_t operator()(const std::array<uint8_t, 32> &k) const noexcept {
        size_t h = 0;
        memcpy(&h, k.data(), sizeof h);
        return h;
    }
};

inline bool flockRetry(int fd, int op) {
    while (flock(fd, op) != 0) {
        if (errno == EINTR) continue;
        return false;
    }
    return true;
}

inline std::string canonicalDir(const std::string &raw) {
    if (raw.empty()) return {};
    char resolved[PATH_MAX];
    std::string out = realpath(raw.c_str(), resolved) ? std::string(resolved) : raw;
    while (out.size() > 1 && out.back() == '/') out.pop_back();
    return out;
}

// Walk up to the longest existing ancestor of `path` and canonicalize it via realpath().
// Required on macOS 27 because sandbox_check(SANDBOX_FILTER_PATH) always returns 1 on
// non-existent leaf paths and does not match uncanonicalized /var symlinks.
inline std::string canonicalExistingAncestor(const std::string &path) {
    if (path.empty()) return {};
    std::string cur = path;
    while (cur.size() > 1 && cur.back() == '/') cur.pop_back();
    for (;;) {
        struct stat st = {};
        if (stat(cur.c_str(), &st) == 0) {
            return canonicalDir(cur);
        }
        const size_t slash = cur.rfind('/');
        if (slash == std::string::npos || slash == 0) {
            return "/";
        }
        cur.resize(slash);
        while (cur.size() > 1 && cur.back() == '/') cur.pop_back();
    }
}

// True when this process's Seatbelt sandbox grants general file creation & writing in `path`
// (checked against its longest existing canonical ancestor without emitting a violation report).
// Processes with general cache access (WindowServer, iconservicesagent, non-sandboxed apps)
// return true; Chromium gpu.sb (which allows only directory creation + specific Metal filenames)
// returns false for loose-file dirs so it cleanly routes to findSandboxMetalCacheDir().
inline bool sandboxAllowsWrite(const std::string &path) {
    if (sandbox_check(getpid(), nullptr, 0) != 1) return true;
    const std::string anc = canonicalExistingAncestor(path);
    if (anc.empty()) return false;
    return sandbox_check(getpid(), "file-write-create", kSandboxFilterPathNoReport, anc.c_str()) == 0 &&
           sandbox_check(getpid(), "file-write-data", kSandboxFilterPathNoReport, anc.c_str()) == 0;
}

inline bool sandboxAllowsDirCreate(const std::string &existingDir) {
    if (sandbox_check(getpid(), nullptr, 0) != 1) return true;
    const std::string canon = canonicalDir(existingDir);
    if (canon.empty()) return false;
    return sandbox_check(getpid(), "file-write-create", kSandboxFilterPathNoReport, canon.c_str()) == 0;
}

inline std::string currentBundleIdentifier() {
    CFBundleRef bundle = CFBundleGetMainBundle();
    if (!bundle) return {};
    CFStringRef bid = CFBundleGetIdentifier(bundle);
    if (!bid) return {};
    char buf[256] = {};
    if (!CFStringGetCString(bid, buf, sizeof buf, kCFStringEncodingUTF8) || !buf[0]) return {};
    for (const char *p = buf; *p; ++p) {
        if (*p == '/' || *p == '\\') return {};
    }
    return std::string(buf);
}

// Find a sandbox-writable single-level subdirectory under com.apple.metal/ whose
// probeFile (e.g. "libraries.data" or "functions0.data") is writable without
// emitting Seatbelt violation reports.
inline std::string findSandboxMetalCacheDir(const char *subdir, const char *probeFile) {
    if (!subdir || !*subdir || !probeFile || !*probeFile) return {};
    char rawCache[PATH_MAX] = {};
    if (!confstr(_CS_DARWIN_USER_CACHE_DIR, rawCache, sizeof rawCache) || !rawCache[0]) return {};
    const std::string base = canonicalDir(rawCache);
    if (base.empty()) return {};

    std::vector<std::string> roots;
    const std::string bid = currentBundleIdentifier();
    if (!bid.empty()) roots.push_back(base + "/" + bid);
    roots.push_back(base);

    for (const std::string &root : roots) {
        const std::string metalDir = root + "/com.apple.metal";
        struct stat stCheck = {};
        if (stat(metalDir.c_str(), &stCheck) == 0 && S_ISDIR(stCheck.st_mode)) {
            if (!sandboxAllowsDirCreate(metalDir)) continue;
        } else if (stat(root.c_str(), &stCheck) == 0 && S_ISDIR(stCheck.st_mode)) {
            if (!sandboxAllowsDirCreate(root)) continue;
        } else {
            // Fresh container/profile: only try creating <root> when <base> permits directory creation.
            if (!sandboxAllowsDirCreate(base)) continue;
            (void)mkdir(root.c_str(), 0700);
        }
        const std::string leafDir = metalDir + "/" + subdir;
        const std::string probePath = leafDir + "/" + probeFile;
        (void)mkdir(metalDir.c_str(), 0700);
        (void)mkdir(leafDir.c_str(), 0700);
        struct stat st = {};
        if (stat(leafDir.c_str(), &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        const int fd = open(probePath.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        if (fd >= 0) {
            close(fd);
            return leafDir;
        }
    }
    return {};
}

// Return a sandbox-writable temporary directory for clang's -fmodules-cache-path.
inline std::string findModuleCacheDir() {
    char rawTmp[PATH_MAX] = {};
    if (confstr(_CS_DARWIN_USER_TEMP_DIR, rawTmp, sizeof rawTmp) && rawTmp[0]) {
        const std::string tmp = canonicalDir(rawTmp);
        if (!tmp.empty()) {
            const std::string tempItems = tmp + "/TemporaryItems";
            const std::string modDir = tempItems + "/m2v-msl";
            if (sandboxAllowsWrite(modDir)) {
                (void)mkdir(tempItems.c_str(), 0700);
                (void)mkdir(modDir.c_str(), 0700);
                struct stat st = {};
                if (stat(modDir.c_str(), &st) == 0 && S_ISDIR(st.st_mode) && access(modDir.c_str(), W_OK) == 0) {
                    return modDir;
                }
            }
            const std::string plain = tmp + "/m2v-msl";
            if (sandboxAllowsWrite(plain)) {
                (void)mkdir(plain.c_str(), 0700);
                struct stat st = {};
                if (stat(plain.c_str(), &st) == 0 && S_ISDIR(st.st_mode) && access(plain.c_str(), W_OK) == 0) {
                    return plain;
                }
            }
        }
    }
    return {};
}

class ShaderPackStore {
public:
    explicit ShaderPackStore(std::string dir, uint64_t maxBytes = kMaxDataBytes)
        : dir_(std::move(dir)),
          dataPath_(dir_ + "/libraries.data"),
          listPath_(dir_ + "/libraries.list"),
          listTmpPath_(dir_ + "/libraries.list.tmp"),
          maxBytes_(maxBytes) {}

    bool openAndLoad() {
        std::lock_guard<std::mutex> g(mu_);
        if (ready_) return true;
        if (dir_.empty()) return false;
        const int fd = open(dataPath_.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        if (fd < 0) return false;
        if (!flockRetry(fd, LOCK_SH)) {
            close(fd);
            return false;
        }
        struct stat st = {};
        const uint64_t fileLen = (fstat(fd, &st) == 0 && st.st_size > 0) ? (uint64_t)st.st_size : 0;
        const uint64_t indexedUpTo = loadIndexLocked(fileLen);
        if (indexedUpTo < fileLen) {
            scanTailLocked(fd, indexedUpTo, fileLen);
        }
        (void)flockRetry(fd, LOCK_UN);
        close(fd);
        ready_ = true;
        return true;
    }

    bool read(const uint8_t key[32], std::vector<uint8_t> &metallibOut, std::string &warningsOut) {
        std::array<uint8_t, 32> k;
        memcpy(k.data(), key, 32);

        IndexEntry ent = {};
        {
            std::lock_guard<std::mutex> g(mu_);
            if (!ready_) return false;
            auto it = index_.find(k);
            if (it == index_.end()) return false;
            ent = it->second;
        }
        if (ent.metallibBytes == 0 ||
            ent.warningBytes > kMaxEntryBytes ||
            ent.metallibBytes > kMaxEntryBytes - ent.warningBytes) {
            return false;
        }

        const int fd = open(dataPath_.c_str(), O_RDONLY | O_CLOEXEC);
        if (fd < 0) return false;

        RecordHeader hdr = {};
        const bool ok = preadAll(fd, &hdr, sizeof hdr, ent.offset) &&
                        hdr.magic == kDataMagic &&
                        memcmp(hdr.key, key, 32) == 0 &&
                        hdr.warningBytes == ent.warningBytes &&
                        hdr.metallibBytes == ent.metallibBytes;
        if (!ok) {
            close(fd);
            return false;
        }
        const size_t payloadLen = (size_t)hdr.warningBytes + (size_t)hdr.metallibBytes;
        std::vector<uint8_t> payload(payloadLen);
        const bool readOk = preadAll(fd, payload.data(), payloadLen, ent.offset + sizeof hdr);
        close(fd);
        if (!readOk) return false;

        uint8_t digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(payload.data(), (CC_LONG)payloadLen, digest);
        if (memcmp(digest, hdr.digest, sizeof digest) != 0) return false;

        if (hdr.warningBytes > 0) {
            warningsOut.assign(reinterpret_cast<const char *>(payload.data()), hdr.warningBytes);
        } else {
            warningsOut.clear();
        }
        metallibOut.assign(payload.begin() + hdr.warningBytes, payload.end());
        return true;
    }

    bool write(const uint8_t key[32], const uint8_t *metallib, size_t metallibLen, const char *warnings, size_t warningsLen) {
        if (!warnings) warningsLen = 0;
        if (!metallib || metallibLen == 0) return false;
        if (warningsLen > kMaxEntryBytes || metallibLen > kMaxEntryBytes - warningsLen) return false;

        std::array<uint8_t, 32> k;
        memcpy(k.data(), key, 32);

        std::lock_guard<std::mutex> g(mu_);
        if (!ready_) return false;
        if (index_.find(k) != index_.end()) return true;

        const int fd = open(dataPath_.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        if (fd < 0) return false;
        if (!flockRetry(fd, LOCK_EX)) {
            close(fd);
            return false;
        }

        struct stat st = {};
        const uint64_t curLen = (fstat(fd, &st) == 0 && st.st_size > 0) ? (uint64_t)st.st_size : 0;
        if (curLen > scannedBytes_) {
            scanTailLocked(fd, scannedBytes_, curLen);
        }
        // Heal any torn/corrupt tail left by an earlier SIGKILL/OOM crash before appending.
        uint64_t writeBase = curLen;
        if (scannedBytes_ < curLen) {
            if (ftruncate(fd, (off_t)scannedBytes_) != 0) {
                (void)flockRetry(fd, LOCK_UN);
                close(fd);
                return false;
            }
            writeBase = scannedBytes_;
        }
        if (index_.find(k) != index_.end()) {
            (void)flockRetry(fd, LOCK_UN);
            close(fd);
            return true;
        }

        const uint64_t recLen = (uint64_t)sizeof(RecordHeader) + (uint64_t)warningsLen + (uint64_t)metallibLen;
        if (writeBase > maxBytes_ || recLen > maxBytes_ - writeBase) {
            (void)flockRetry(fd, LOCK_UN);
            close(fd);
            return false;
        }

        RecordHeader hdr = {};
        hdr.magic = kDataMagic;
        hdr.warningBytes = (uint32_t)warningsLen;
        hdr.metallibBytes = (uint64_t)metallibLen;
        memcpy(hdr.key, key, 32);

        CC_SHA256_CTX ctx;
        CC_SHA256_Init(&ctx);
        if (warningsLen > 0) CC_SHA256_Update(&ctx, warnings, (CC_LONG)warningsLen);
        CC_SHA256_Update(&ctx, metallib, (CC_LONG)metallibLen);
        CC_SHA256_Final(hdr.digest, &ctx);

        const uint64_t offset = writeBase;
        bool ok = pwriteAll(fd, &hdr, sizeof hdr, offset);
        if (ok && warningsLen > 0) ok = pwriteAll(fd, warnings, warningsLen, offset + sizeof hdr);
        if (ok) ok = pwriteAll(fd, metallib, metallibLen, offset + sizeof hdr + warningsLen);

        if (!ok) {
            (void)ftruncate(fd, (off_t)writeBase);
            (void)flockRetry(fd, LOCK_UN);
            close(fd);
            return false;
        }

        IndexEntry ent = {};
        memcpy(ent.key, key, 32);
        ent.offset = offset;
        ent.warningBytes = (uint32_t)warningsLen;
        ent.metallibBytes = (uint32_t)metallibLen;
        index_[k] = ent;
        scannedBytes_ = offset + recLen;

        persistIndexLocked(scannedBytes_);
        (void)flockRetry(fd, LOCK_UN);
        close(fd);
        return true;
    }

    size_t entryCount() const {
        std::lock_guard<std::mutex> g(mu_);
        return index_.size();
    }

    const std::string &directory() const { return dir_; }

private:
    static bool preadAll(int fd, void *buf, size_t len, uint64_t off) {
        uint8_t *p = static_cast<uint8_t *>(buf);
        size_t done = 0;
        while (done < len) {
            ssize_t n = pread(fd, p + done, len - done, (off_t)(off + done));
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return false;
            done += (size_t)n;
        }
        return true;
    }

    static bool pwriteAll(int fd, const void *buf, size_t len, uint64_t off) {
        const uint8_t *p = static_cast<const uint8_t *>(buf);
        size_t done = 0;
        while (done < len) {
            ssize_t n = pwrite(fd, p + done, len - done, (off_t)(off + done));
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return false;
            done += (size_t)n;
        }
        return true;
    }

    uint64_t loadIndexLocked(uint64_t fileLen) {
        const int fd = open(listPath_.c_str(), O_RDONLY | O_CLOEXEC);
        if (fd < 0) return 0;
        struct stat st = {};
        if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(IndexHeader)) {
            close(fd);
            return 0;
        }
        IndexHeader ih = {};
        if (!preadAll(fd, &ih, sizeof ih, 0) || ih.magic != kIndexMagic || ih.dataBytes > fileLen) {
            close(fd);
            return 0;
        }
        const uint64_t expectedSize = sizeof(IndexHeader) + (uint64_t)ih.count * sizeof(IndexEntry);
        if ((uint64_t)st.st_size != expectedSize || ih.count > 65536) {
            close(fd);
            return 0;
        }
        std::vector<IndexEntry> entries(ih.count);
        if (ih.count > 0 && !preadAll(fd, entries.data(), entries.size() * sizeof(IndexEntry), sizeof ih)) {
            close(fd);
            return 0;
        }
        close(fd);
        index_.clear();
        index_.reserve(ih.count);
        for (const IndexEntry &e : entries) {
            if (e.metallibBytes == 0 ||
                e.warningBytes > kMaxEntryBytes ||
                e.metallibBytes > kMaxEntryBytes - e.warningBytes) {
                index_.clear();
                scannedBytes_ = 0;
                return 0;
            }
            const uint64_t recLen = (uint64_t)sizeof(RecordHeader) + (uint64_t)e.warningBytes + (uint64_t)e.metallibBytes;
            if (e.offset > fileLen || recLen > fileLen - e.offset) {
                index_.clear();
                scannedBytes_ = 0;
                return 0;
            }
            std::array<uint8_t, 32> k;
            memcpy(k.data(), e.key, 32);
            index_[k] = e;
        }
        scannedBytes_ = ih.dataBytes;
        return ih.dataBytes;
    }

    void scanTailLocked(int fd, uint64_t startOff, uint64_t fileLen) {
        uint64_t off = startOff;
        while (off <= fileLen && fileLen - off >= sizeof(RecordHeader)) {
            RecordHeader hdr = {};
            if (!preadAll(fd, &hdr, sizeof hdr, off)) break;
            if (hdr.magic != kDataMagic ||
                hdr.metallibBytes == 0 ||
                hdr.warningBytes > kMaxEntryBytes ||
                hdr.metallibBytes > (uint64_t)(kMaxEntryBytes - hdr.warningBytes)) {
                break;
            }
            const uint64_t recLen = (uint64_t)sizeof(RecordHeader) + (uint64_t)hdr.warningBytes + hdr.metallibBytes;
            if (recLen > fileLen - off) break;
            std::array<uint8_t, 32> k;
            memcpy(k.data(), hdr.key, 32);
            IndexEntry ent = {};
            memcpy(ent.key, hdr.key, 32);
            ent.offset = off;
            ent.warningBytes = hdr.warningBytes;
            ent.metallibBytes = (uint32_t)hdr.metallibBytes;
            index_[k] = ent;
            off += recLen;
        }
        scannedBytes_ = off;
    }

    void persistIndexLocked(uint64_t dataBytes) {
        IndexHeader ih = {};
        ih.magic = kIndexMagic;
        ih.count = (uint32_t)index_.size();
        ih.dataBytes = dataBytes;

        std::vector<uint8_t> buf;
        buf.resize(sizeof(IndexHeader) + index_.size() * sizeof(IndexEntry));
        memcpy(buf.data(), &ih, sizeof ih);
        size_t pos = sizeof ih;
        for (const auto &kv : index_) {
            memcpy(buf.data() + pos, &kv.second, sizeof(IndexEntry));
            pos += sizeof(IndexEntry);
        }

        const int fd = open(listTmpPath_.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (fd < 0) return;
        const bool ok = pwriteAll(fd, buf.data(), buf.size(), 0);
        close(fd);
        if (!ok || rename(listTmpPath_.c_str(), listPath_.c_str()) != 0) {
            unlink(listTmpPath_.c_str());
        }
    }

    std::string dir_;
    std::string dataPath_;
    std::string listPath_;
    std::string listTmpPath_;
    uint64_t maxBytes_;
    mutable std::mutex mu_;
    bool ready_ = false;
    uint64_t scannedBytes_ = 0;
    std::unordered_map<std::array<uint8_t, 32>, IndexEntry, KeyHash> index_;
};

}  // namespace sandboxpack
