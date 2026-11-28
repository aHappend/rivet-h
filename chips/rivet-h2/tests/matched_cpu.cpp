#include <algorithm>
#include <array>
#include <chrono>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

// Stable public libcrypto.so.3 EVP ABI; execution hosts ship the runtime, not the SDK headers.
extern "C" {
struct evp_md_ctx_st;
struct evp_md_st;
struct engine_st;
evp_md_ctx_st* EVP_MD_CTX_new();
void EVP_MD_CTX_free(evp_md_ctx_st*);
const evp_md_st* EVP_sha256();
int EVP_DigestInit_ex(evp_md_ctx_st*, const evp_md_st*, engine_st*);
int EVP_MD_CTX_copy_ex(evp_md_ctx_st*, const evp_md_ctx_st*);
int EVP_DigestUpdate(evp_md_ctx_st*, const void*, size_t);
int EVP_DigestFinal_ex(evp_md_ctx_st*, unsigned char*, unsigned int*);
const char* OpenSSL_version(int);
}

using Byte = unsigned char;
using Digest = std::array<Byte, 32>;
using Context = std::unique_ptr<evp_md_ctx_st, decltype(&EVP_MD_CTX_free)>;
using Clock = std::chrono::steady_clock;

struct Job { std::string id; int key; std::vector<Byte> data; };
struct Chunk { unsigned job, start, size; bool first, last; };

static void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

static std::vector<Byte> decode(const std::string& value) {
    if (value == "-") return {};
    check(value.find_first_not_of("0123456789abcdef") == std::string::npos && value.size() % 2 == 0,
          "invalid corpus hex");
    std::vector<Byte> bytes;
    for (size_t i = 0; i < value.size(); i += 2)
        bytes.push_back(static_cast<Byte>(std::stoul(value.substr(i, 2), nullptr, 16)));
    return bytes;
}

static Context make_context() {
    Context ctx(EVP_MD_CTX_new(), EVP_MD_CTX_free);
    check(bool(ctx), "EVP_MD_CTX_new failed");
    return ctx;
}
static void initialize(Context& ctx) {
    check(EVP_DigestInit_ex(ctx.get(), EVP_sha256(), nullptr) == 1, "EVP_DigestInit_ex failed");
}
static void copy(Context& dst, const Context& src) {
    check(EVP_MD_CTX_copy_ex(dst.get(), src.get()) == 1, "EVP_MD_CTX_copy_ex failed");
}
static void update(Context& ctx, const void* ptr, size_t count) {
    check(count == 0 || EVP_DigestUpdate(ctx.get(), ptr, count) == 1, "EVP_DigestUpdate failed");
}
static Digest finalize(Context& ctx) {
    Digest digest;
    unsigned int length = 0;
    check(EVP_DigestFinal_ex(ctx.get(), digest.data(), &length) == 1 && length == digest.size(),
          "EVP_DigestFinal_ex failed");
    return digest;
}
static std::array<Context, 2> seed(const std::vector<Byte>& key) {
    std::array<Byte, 64> block{};
    if (key.size() > block.size()) {
        auto tmp = make_context();
        initialize(tmp);
        update(tmp, key.data(), key.size());
        auto hashed = finalize(tmp);
        std::copy(hashed.begin(), hashed.end(), block.begin());
    } else {
        std::copy(key.begin(), key.end(), block.begin());
    }
    std::array<Context, 2> result{make_context(), make_context()};
    for (size_t j = 0; j < result.size(); ++j) {
        auto pad = block;
        for (auto& b : pad) b ^= (j == 0 ? 0x36 : 0x5c);
        initialize(result[j]);
        update(result[j], pad.data(), pad.size());
    }
    return result;
}

static std::vector<Digest> hash_batch(const std::vector<std::vector<Byte>>& keys,
                                     const std::vector<Job>& jobs,
                                     const std::vector<std::vector<Chunk>>& stages) {
    std::vector<std::array<Context, 2>> seeds;
    for (const auto& key : keys) seeds.emplace_back(seed(key));
    std::vector<Digest> out(jobs.size());
    std::vector<Context> saved;
    for (const auto& job : jobs) { (void)job; saved.emplace_back(make_context()); }
    auto active = make_context();
    for (const auto& stage : stages) {
        for (const auto& c : stage) {
            const auto& job = jobs.at(c.job);
            if (!c.first) copy(active, saved[c.job]);
            else if (job.key >= 0) copy(active, seeds.at(job.key)[0]);
            else initialize(active);
            if (c.size) update(active, job.data.data() + c.start, c.size);
            if (!c.last) copy(saved[c.job], active);
            else {
                auto result = finalize(active);
                if (job.key >= 0) {
                    copy(active, seeds.at(job.key)[1]);
                    update(active, result.data(), result.size());
                    result = finalize(active);
                }
                out[c.job] = result;
            }
        }
    }
    return out;
}

int main(int argc, char** argv) try {
    check(argc == 2, "usage: matched_cpu corpus");
    std::ifstream in(argv[1]);
    std::string magic;
    int warmup, samples, groups;
    check(bool(in >> magic >> warmup >> samples >> groups) && magic == "RVT1", "invalid corpus header");
    std::cout << "DEVICE " << OpenSSL_version(0) << '\n';
    for (int group = 0; group < groups; ++group) {
        std::string name, hex;
        unsigned nj, nk, ns;
        check(bool(in >> name >> nj >> nk >> ns), "missing group");
        std::vector<std::vector<Byte>> keys;
        std::vector<Job> jobs(nj);
        std::vector<std::vector<Chunk>> stages(ns);
        for (unsigned i = 0; i < nk; ++i) {
            check(bool(in >> hex), "missing key");
            keys.push_back(decode(hex));
        }
        for (auto& job : jobs) {
            check(bool(in >> job.id >> job.key >> hex) && job.key >= -1 && job.key < int(nk), "invalid job");
            job.data = decode(hex);
        }
        for (auto& stage : stages) {
            unsigned count;
            check(bool(in >> count), "missing stage");
            stage.resize(count);
            for (auto& c : stage) {
                check(bool(in >> c.job >> c.start >> c.size >> c.first >> c.last) && c.job < nj &&
                      size_t(c.start) + c.size <= jobs[c.job].data.size(), "invalid chunk");
            }
        }
        for (int rep = -warmup; rep < samples; ++rep) {
            const auto start = Clock::now();
            const auto out = hash_batch(keys, jobs, stages);
            const auto ns_elapsed = std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now() - start);
            if (rep >= 0) std::cout << "TIME " << name << ' ' << rep << " 0 " << ns_elapsed.count() << '\n';
            for (size_t j = 0; j < jobs.size(); ++j) {
                std::cout << "DIGEST " << name << ' ' << rep << ' ' << jobs[j].id << ' ';
                for (auto b : out[j]) std::cout << std::hex << std::setw(2) << std::setfill('0') << unsigned(b);
                std::cout << std::dec << '\n';
            }
        }
    }
    check(!(in >> magic), "trailing corpus data");
    return 0;
} catch (const std::exception& e) {
    std::cerr << "matched_cpu: " << e.what() << '\n';
    return 1;
}
