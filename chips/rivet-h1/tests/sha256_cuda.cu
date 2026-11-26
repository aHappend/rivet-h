#include <cuda_runtime.h>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#define CUDA(call) do { \
    const cudaError_t status = (call); \
    if (status != cudaSuccess) { \
        std::fprintf(stderr, "%s: %s\n", #call, cudaGetErrorString(status)); \
        std::exit(1); \
    } \
} while (0)

__device__ __constant__ uint32_t K[64] = {
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2,
};

__device__ __forceinline__ uint32_t rotr(uint32_t x, unsigned n) {
    return __funnelshift_r(x, x, n);
}

__global__ void hash_batch(const uint8_t *input, uint8_t *output, unsigned count, unsigned length) {
    unsigned row = blockIdx.x * blockDim.x + threadIdx.x;
    if (row >= count) return;
    input += size_t(row) * length;
    output += size_t(row) * 32;
    uint32_t H[8] = {0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
                     0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19};
    unsigned padded = (length + 72) & ~63U;
    for (unsigned base = 0; base < padded; base += 64) {
        uint32_t W[64];
        for (unsigned i = 0; i < 16; ++i) {
            uint32_t word = 0;
            for (unsigned j = 0; j < 4; ++j) {
                unsigned p = base + 4*i + j;
                unsigned value = 0;
                if (p < length) value = input[p];
                else if (p == length) value = 0x80;
                else if (p >= padded - 8) value = (uint64_t(length) * 8 >> ((padded-1-p)*8)) & 255;
                word = (word << 8) | value;
            }
            W[i] = word;
        }
        for (unsigned i = 16; i < 64; ++i) {
            uint32_t s = W[i-15], t = W[i-2];
            W[i] = W[i-16] + (rotr(s,7) ^ rotr(s,18) ^ (s >> 3)) + W[i-7]
                   + (rotr(t,17) ^ rotr(t,19) ^ (t >> 10));
        }
        uint32_t a=H[0], b=H[1], c=H[2], d=H[3], e=H[4], f=H[5], g=H[6], h=H[7];
        for (unsigned i = 0; i < 64; ++i) {
            uint32_t t1 = h + (rotr(e,6) ^ rotr(e,11) ^ rotr(e,25)) + ((e & f) ^ (~e & g)) + K[i] + W[i];
            uint32_t t2 = (rotr(a,2) ^ rotr(a,13) ^ rotr(a,22)) + ((a & b) ^ (a & c) ^ (b & c));
            h=g; g=f; f=e; e=d+t1; d=c; c=b; b=a; a=t1+t2;
        }
        H[0]+=a; H[1]+=b; H[2]+=c; H[3]+=d; H[4]+=e; H[5]+=f; H[6]+=g; H[7]+=h;
    }
    for (unsigned i = 0; i < 32; ++i) output[i] = uint8_t(H[i/4] >> (24 - 8*(i%4)));
}

int main(int argc, char **argv) {
    if (argc != 8) return 2;
    unsigned count = std::strtoul(argv[3], nullptr, 10), length = std::strtoul(argv[4], nullptr, 10);
    unsigned warmups = std::strtoul(argv[5], nullptr, 10), samples = std::strtoul(argv[6], nullptr, 10);
    if (count < 1 || count > 2048 || length > 8192 || warmups != 2 || samples != 7) return 2;
    int n, driver, runtime;
    CUDA(cudaGetDeviceCount(&n));
    if (n != 1) return 2;
    CUDA(cudaSetDevice(0));
    cudaDeviceProp property{};
    CUDA(cudaGetDeviceProperties(&property, 0));
    CUDA(cudaDriverGetVersion(&driver));
    CUDA(cudaRuntimeGetVersion(&runtime));
    char uuid[41] = "GPU-";
    unsigned pos = 4;
    for (unsigned i = 0; i < 16; ++i) {
        if (i == 4 || i == 6 || i == 8 || i == 10) uuid[pos++] = '-';
        std::snprintf(uuid+pos, sizeof(uuid)-pos, "%02x", static_cast<unsigned char>(property.uuid.bytes[i]));
        pos += 2;
    }
    if (std::strcmp(uuid, argv[7]) != 0) {
        std::fprintf(stderr, "admitted GPU=%s, enumerated GPU=%s\n", argv[7], uuid);
        return 2;
    }
    std::printf("%s\t%s\t%d.%d\t%d\t%d\t%d\n", uuid, property.name, property.major, property.minor,
                property.multiProcessorCount, driver, runtime);
    size_t input_bytes = size_t(count) * length, output_bytes = size_t(count) * 32;
    uint8_t *host_in, *host_out, *device_in, *device_out;
    CUDA(cudaMallocHost(&host_in, input_bytes ? input_bytes : 1));
    CUDA(cudaMallocHost(&host_out, output_bytes));
    CUDA(cudaMalloc(&device_in, input_bytes ? input_bytes : 1));
    CUDA(cudaMalloc(&device_out, output_bytes));
    FILE *in = std::fopen(argv[1], "rb"), *out = std::fopen(argv[2], "wb");
    if (!in || !out || std::fread(host_in, 1, input_bytes, in) != input_bytes ||
        std::fgetc(in) != EOF || std::ferror(in) || std::fclose(in)) return 2;
    cudaEvent_t start, finish;
    CUDA(cudaEventCreate(&start));
    CUDA(cudaEventCreate(&finish));
    if (input_bytes) CUDA(cudaMemcpy(device_in, host_in, input_bytes, cudaMemcpyHostToDevice));
    for (unsigned i = 0; i < warmups + samples; ++i) {
        CUDA(cudaEventRecord(start));
        hash_batch<<<(count+127)/128, 128>>>(device_in, device_out, count, length);
        CUDA(cudaGetLastError());
        CUDA(cudaEventRecord(finish));
        CUDA(cudaEventSynchronize(finish));
        float milliseconds;
        CUDA(cudaEventElapsedTime(&milliseconds, start, finish));
        CUDA(cudaMemcpy(host_out, device_out, output_bytes, cudaMemcpyDeviceToHost));
        if (std::fwrite(host_out, 1, output_bytes, out) != output_bytes) return 2;

        auto t0 = std::chrono::steady_clock::now();
        if (input_bytes) CUDA(cudaMemcpy(device_in, host_in, input_bytes, cudaMemcpyHostToDevice));
        hash_batch<<<(count+127)/128, 128>>>(device_in, device_out, count, length);
        CUDA(cudaGetLastError());
        CUDA(cudaMemcpy(host_out, device_out, output_bytes, cudaMemcpyDeviceToHost));
        std::chrono::duration<double> wall = std::chrono::steady_clock::now() - t0;
        if (std::fwrite(host_out, 1, output_bytes, out) != output_bytes) return 2;
        if (i >= warmups) std::printf("%.12g %.12g\n", milliseconds / 1000.0, wall.count());
    }
    if (std::fclose(out)) return 2;
    CUDA(cudaEventDestroy(start));
    CUDA(cudaEventDestroy(finish));
    CUDA(cudaFree(device_in));
    CUDA(cudaFree(device_out));
    CUDA(cudaFreeHost(host_in));
    CUDA(cudaFreeHost(host_out));
    return 0;
}
