#include <cuda_runtime.h>

#include <array>
#include <chrono>
#include <cstdlib>
#include <cstdint>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

using Byte = unsigned char;
using U32 = uint32_t;
using Clock = std::chrono::steady_clock;
struct Span { unsigned start, size; };
struct Job { Span data; int key; };
struct Chunk { unsigned job, start, size; bool first, last; };
struct Sha { U32 h[8]; Byte tail[64]; unsigned bytes; };
struct Key { Sha inner, outer; };

__device__ __constant__ U32 K[64] = {
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2,
};

__device__ U32 rotr(U32 v, int n) { return __funnelshift_r(v, v, n); }

__device__ Sha init() {
    return Sha{{0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
                0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19}, {}, 0};
}

__device__ void compress(Sha& s, const Byte* block) {
    U32 w[16];
    for (int j = 0; j < 16; ++j)
        w[j] = U32(block[4*j]) << 24 | U32(block[4*j+1]) << 16 | U32(block[4*j+2]) << 8 | block[4*j+3];
    U32 a=s.h[0], b=s.h[1], c=s.h[2], d=s.h[3], e=s.h[4], f=s.h[5], g=s.h[6], h=s.h[7];
    for (int i = 0; i < 64; ++i) {
        int j = i & 15;
        if (i >= 16) {
            U32 x = w[(i-15)&15], y = w[(i-2)&15];
            w[j] += (rotr(x,7)^rotr(x,18)^(x>>3)) + w[(i-7)&15] + (rotr(y,17)^rotr(y,19)^(y>>10));
        }
        U32 t = h + (rotr(e,6)^rotr(e,11)^rotr(e,25)) + ((e&f)^(~e&g)) + K[i] + w[j];
        U32 q = (rotr(a,2)^rotr(a,13)^rotr(a,22)) + ((a&b)^(a&c)^(b&c));
        h=g; g=f; f=e; e=d+t; d=c; c=b; b=a; a=t+q;
    }
    s.h[0]+=a; s.h[1]+=b; s.h[2]+=c; s.h[3]+=d;
    s.h[4]+=e; s.h[5]+=f; s.h[6]+=g; s.h[7]+=h;
}

__device__ void append(Sha& s, const Byte* input, unsigned bytes) {
    unsigned used = s.bytes & 63;
    s.bytes += bytes;
    if (used != 0) {
        while (used < 64 && bytes) { s.tail[used++] = *input++; --bytes; }
        if (used < 64) return;
        compress(s, s.tail);
    }
    while (bytes >= 64) { compress(s, input); input += 64; bytes -= 64; }
    for (unsigned i = 0; i < bytes; ++i) s.tail[i] = input[i];
}

__device__ void final(Sha& s, Byte* out) {
    unsigned p = s.bytes & 63;
    s.tail[p++] = 0x80;
    if (p > 56) {
        for (; p < 64; ++p) s.tail[p] = 0;
        compress(s, s.tail);
        p = 0;
    }
    for (; p < 56; ++p) s.tail[p] = 0;
    uint64_t bits = uint64_t(s.bytes) * 8;
    for (unsigned i = 0; i < 8; ++i) s.tail[63-i] = Byte(bits >> (8*i));
    compress(s, s.tail);
    for (unsigned i = 0; i < 32; ++i) out[i] = Byte(s.h[i/4] >> (24-8*(i%4)));
}

__global__ void load_keys(const Byte* data, const Span* keys, unsigned n, Key* seeds) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= n) return;
    Byte block[64] = {};
    Span k = keys[i];
    if (k.size > 64) {
        Sha hash = init(); append(hash, data + k.start, k.size); final(hash, block);
    } else {
        for (unsigned j = 0; j < k.size; ++j) block[j] = data[k.start+j];
    }
    for (auto& b : block) b ^= 0x36;
    Sha inner = init(); append(inner, block, 64);
    for (auto& b : block) b ^= 0x36 ^ 0x5c;
    Sha outer = init(); append(outer, block, 64);
    seeds[i] = Key{inner, outer};
}

__global__ void run_stage(const Byte* data, const Job* jobs, const Key* seeds,
                          const Chunk* chunks, unsigned n, Sha* saved, Byte* out) {
    unsigned i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= n) return;
    const Chunk c = chunks[i];
    const Job j = jobs[c.job];
    Sha state = !c.first ? saved[c.job] : (j.key < 0 ? init() : seeds[j.key].inner);
    append(state, data + j.data.start + c.start, c.size);
    if (!c.last) saved[c.job] = state;
    else if (j.key < 0) final(state, out + 32*c.job);
    else {
        Byte digest[32];
        final(state, digest);
        state = seeds[j.key].outer;
        append(state, digest, 32);
        final(state, out + 32*c.job);
    }
}

static void ck(cudaError_t result) {
    if (result != cudaSuccess) throw std::runtime_error(cudaGetErrorString(result));
}
static void require(bool valid, const char* reason) {
    if (!valid) throw std::runtime_error(reason);
}

template<class T> struct DeviceBuffer {
    T* p = nullptr;
    explicit DeviceBuffer(size_t n) { ck(cudaMalloc(&p, sizeof(T) * (n ? n : 1))); }
    DeviceBuffer(const DeviceBuffer&) = delete;
    ~DeviceBuffer() { cudaFree(p); }
    void upload(const std::vector<T>& src) {
        if (!src.empty()) ck(cudaMemcpy(p, src.data(), sizeof(T)*src.size(), cudaMemcpyHostToDevice));
    }
};

static Span decode(const std::string& hex, std::vector<Byte>& data) {
    require(data.size() < UINT32_MAX, "corpus bytes exceed device offsets");
    const auto offset = unsigned(data.size());
    if (hex == "-") return {offset, 0};
    require(hex.size() % 2 == 0 && hex.find_first_not_of("0123456789abcdef") == std::string::npos,
            "invalid corpus hex");
    for (size_t i = 0; i < hex.size(); i += 2)
        data.push_back(Byte(std::stoul(hex.substr(i, 2), nullptr, 16)));
    return {offset, unsigned(hex.size()/2)};
}

static void print_uuid() {
    int count = 0;
    ck(cudaGetDeviceCount(&count));
    require(count == 1, "exactly one leased CUDA device required");
    cudaDeviceProp property{};
    ck(cudaGetDeviceProperties(&property, 0));
    std::ostringstream uuid;
    uuid << "GPU-" << std::hex << std::setfill('0');
    for (int j = 0; j < 16; ++j) {
        if (j == 4 || j == 6 || j == 8 || j == 10) uuid << '-';
        uuid << std::setw(2) << unsigned(Byte(property.uuid.bytes[j]));
    }
    const char* bound = std::getenv("CUDA_VISIBLE_DEVICES");
    require(bound && uuid.str() == bound, "CUDA device UUID differs from Runtime lease");
    ck(cudaSetDevice(0));
    std::cout << "DEVICE " << uuid.str() << '\n';
}

int main(int argc, char** argv) try {
    require(argc == 2, "usage: matched_gpu corpus");
    std::ifstream in(argv[1]);
    std::string magic;
    int warmup, samples, groups;
    require(bool(in >> magic >> warmup >> samples >> groups) && magic == "RVT1", "invalid corpus header");
    print_uuid();
    cudaEvent_t start, stop;
    ck(cudaEventCreate(&start)); ck(cudaEventCreate(&stop));
    constexpr unsigned threads = 128;
    for (int group = 0; group < groups; ++group) {
        std::string name, hex;
        unsigned nj, nk, ns;
        require(bool(in >> name >> nj >> nk >> ns), "missing group");
        std::vector<Byte> data, outputs(size_t(nj)*32);
        std::vector<Span> keys(nk), stages(ns);
        std::vector<Job> jobs(nj);
        std::vector<std::string> ids(nj);
        std::vector<Chunk> chunks;
        for (auto& key : keys) { require(bool(in >> hex), "missing key"); key = decode(hex, data); }
        for (unsigned j = 0; j < nj; ++j) {
            require(bool(in >> ids[j] >> jobs[j].key >> hex) && jobs[j].key >= -1 && jobs[j].key < int(nk),
                    "invalid job");
            jobs[j].data = decode(hex, data);
        }
        for (auto& stage : stages) {
            unsigned n;
            require(bool(in >> n) && n > 0, "missing stage");
            stage = Span{unsigned(chunks.size()), n};
            for (unsigned j = 0; j < n; ++j) {
                Chunk c;
                require(bool(in >> c.job >> c.start >> c.size >> c.first >> c.last) && c.job < nj &&
                        size_t(c.start) + c.size <= jobs[c.job].data.size, "invalid chunk");
                chunks.push_back(c);
            }
        }
        DeviceBuffer<Byte> d_data(data.size()), d_output(outputs.size());
        DeviceBuffer<Span> d_keys(nk);
        DeviceBuffer<Job> d_jobs(nj);
        DeviceBuffer<Chunk> d_chunks(chunks.size());
        DeviceBuffer<Key> d_seeds(nk);
        DeviceBuffer<Sha> d_saved(nj);
        for (int rep = -warmup; rep < samples; ++rep) {
            const auto host_start = Clock::now();
            d_data.upload(data); d_jobs.upload(jobs); d_keys.upload(keys); d_chunks.upload(chunks);
            ck(cudaEventRecord(start));
            if (nk) load_keys<<<(nk+threads-1)/threads,threads>>>(d_data.p, d_keys.p, nk, d_seeds.p);
            for (const auto stage : stages)
                run_stage<<<(stage.size+threads-1)/threads,threads>>>(d_data.p, d_jobs.p, d_seeds.p,
                    d_chunks.p + stage.start, stage.size, d_saved.p, d_output.p);
            ck(cudaGetLastError());
            ck(cudaEventRecord(stop));
            ck(cudaMemcpy(outputs.data(), d_output.p, outputs.size(), cudaMemcpyDeviceToHost));
            const auto elapsed = std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now() - host_start);
            float ms = 0;
            ck(cudaEventElapsedTime(&ms, start, stop));
            if (rep >= 0) std::cout << "TIME " << name << ' ' << rep << ' ' << double(ms)*1e6 << ' '
                                    << elapsed.count() << '\n';
            for (unsigned j = 0; j < nj; ++j) {
                std::cout << "DIGEST " << name << ' ' << rep << ' ' << ids[j] << ' ';
                for (unsigned k = 0; k < 32; ++k)
                    std::cout << std::hex << std::setw(2) << std::setfill('0') << unsigned(outputs[32*j+k]);
                std::cout << std::dec << '\n';
            }
        }
    }
    require(!(in >> magic), "trailing corpus data");
    ck(cudaEventDestroy(start)); ck(cudaEventDestroy(stop));
    return 0;
} catch (const std::exception& e) {
    std::cerr << "matched_gpu: " << e.what() << '\n';
    return 1;
}
