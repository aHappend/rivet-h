<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="brand/logo-dark.svg">
    <img src="brand/logo.svg" width="420" alt="Vulcan">
  </picture>
  <h1>Rivet-H · Cryptographic SHA-256 Digest & Multi-Context HMAC Authentication Silicon</h1>
  <p><strong>Synthesizable 100 MHz+ FIPS 180-4 SHA-256 & RFC 2104 Context-Switched HMAC Engines · Intel Arria 10 GX HIL</strong></p>
  <p>
    <img src="https://img.shields.io/badge/Target_FPGA-Intel_Arria_10_GX_(10AX115N3F40E2SG)-0f766e?style=flat-square" alt="FPGA">
    <img src="https://img.shields.io/badge/Full--Shell_STA-4--Corner_100_MHz%2B_Closed-0f766e?style=flat-square" alt="STA">
    <img src="https://img.shields.io/badge/Physical_Board_HIL-PCIe_Gen3x8_%2B_DDR4-1d4ed8?style=flat-square" alt="HIL">
    <img src="https://img.shields.io/badge/Benchmarks-Matched_EPYC_CPU_%26_V100_GPU-334155?style=flat-square" alt="Benchmarks">
    <img src="https://img.shields.io/badge/License-MIT-64748b?style=flat-square" alt="License">
  </p>
  <p>
    <a href="https://github.com/aHappend/vulcan-showcase"><strong>Vulcan Showcase</strong></a> · <a href="https://github.com/aHappend/anvil-q">Anvil-Q (LLM)</a> · <a href="https://github.com/aHappend/anvil-e">Anvil-E (Embed)</a> · <a href="https://github.com/aHappend/anvil-en">Anvil-EN (Gemma)</a> · <a href="https://github.com/aHappend/anvil-d">Anvil-D (MLA/MoE)</a> · <a href="https://github.com/aHappend/anvil-qn">Anvil-QN (Qwen3)</a> · <a href="https://github.com/aHappend/bellows-l">Bellows-L</a> · <a href="https://github.com/aHappend/bellows-n">Bellows-N</a> · <a href="https://github.com/aHappend/billet-f">Billet-F</a> · <a href="https://github.com/aHappend/billet-t">Billet-T</a> · <a href="https://github.com/aHappend/crucible-g">Crucible-G</a> · <a href="https://github.com/aHappend/furnace-x">Furnace-X</a> · <a href="https://github.com/aHappend/hammer-v">Hammer-V</a> · <a href="https://github.com/aHappend/rivet-a">Rivet-A</a> · <a href="https://github.com/aHappend/rivet-h">Rivet-H</a> · <a href="https://github.com/aHappend/swage-s">Swage-S</a> · <a href="https://github.com/aHappend/sable">SABLE</a> · <a href="README.zh-CN.md"><strong>简体中文</strong></a>
  </p>
</div>

---

**Rivet-H** provides hardware message padding, 64-round FIPS 180-4 SHA-256 hashing (`RIVET-H1`), and RFC 2104 multi-context HMAC-SHA-256 authentication (`RIVET-H2`) inside the full PCIe Gen3x8 + DDR4-2133 Arria 10 GX shell.

## Vulcan 3.0 Full-Shell Silicon Signoff Matrix

All chips in `chips/` are synthesized, placed, routed, and timing-closed inside the **complete Intel Arria 10 GX PCIe Gen3x8 + DDR4-2133 platform shell** (`10AX115N3F40E2SG`, Quartus Prime Standard `17.1.0`) and executed bit-exact on physical board hardware (`board_hil`) alongside matched `AMD EPYC 7662` CPU and `NVIDIA Tesla V100` GPU baselines.

| Generation | Chip | Architecture & Verification Scope | Full-Shell 4-Corner STA | Whole-Shell Utilization (`10AX115`) | Physical Board HIL | Deliverables |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Gen-1 (v3.0)** | [**RIVET-H1**](chips/rivet-h1/README.md) | Streaming FIPS 180-4 SHA-256 digest engine · Hardware bit/length padder, 64-round message scheduler & CDC DDR4 bridge | **`126.57 MHz`** (`WNS +2.099 ns`)<br><sub>PCIe `276.70` · DDR4 `295.07 MHz`</sub> | `43,229 ALMs (10 %)`<br><sub>`1 DSPs` · `174 M20K`</sub> | **PASSED**<br><sub>PCIe Gen3x8 + DDR4</sub> | [**`REPORT.pdf`**](chips/rivet-h1/REPORT.pdf) · [RTL](chips/rivet-h1/rtl/) · [Evidence](chips/rivet-h1/evidence/) |
| **Gen-2 (v3.0)** | [**RIVET-H2**](chips/rivet-h2/README.md) | Streaming RFC 2104 HMAC-SHA-256 & multi-context message authenticator · Inner/outer key pad pipeline, context save/restore & DDR4 DMA | **`121.36 MHz`** (`WNS +1.760 ns`)<br><sub>PCIe `271.44` · DDR4 `292.74 MHz`</sub> | `46,520 ALMs (11 %)`<br><sub>`1 DSPs` · `199 M20K`</sub> | **PASSED**<br><sub>PCIe Gen3x8 + DDR4</sub> | [**`REPORT.pdf`**](chips/rivet-h2/REPORT.pdf) · [RTL](chips/rivet-h2/rtl/) · [Evidence](chips/rivet-h2/evidence/) |

## Engineering Report Visual Preview

### RIVET-H1 · Vulcan 3.0 Engineering Report Preview ([`chips/rivet-h1/REPORT.pdf`](chips/rivet-h1/REPORT.pdf))
<table>
  <tr>
    <td align="center" width="33%"><a href="chips/rivet-h1/REPORT.pdf"><img src="chips/rivet-h1/report_preview/page-1.png" width="100%" alt="RIVET-H1 Page 1"></a><br><sub><strong>Page 1 · Executive Summary &amp; Architecture</strong></sub></td>
    <td align="center" width="33%"><a href="chips/rivet-h1/REPORT.pdf"><img src="chips/rivet-h1/report_preview/page-2.png" width="100%" alt="RIVET-H1 Page 2"></a><br><sub><strong>Page 2 · Microarchitecture &amp; Verification</strong></sub></td>
    <td align="center" width="33%"><a href="chips/rivet-h1/REPORT.pdf"><img src="chips/rivet-h1/report_preview/page-3.png" width="100%" alt="RIVET-H1 Page 3"></a><br><sub><strong>Page 3 · Full-Shell STA, HIL &amp; Benchmarks</strong></sub></td>
  </tr>
</table>

### RIVET-H2 · Vulcan 3.0 Engineering Report Preview ([`chips/rivet-h2/REPORT.pdf`](chips/rivet-h2/REPORT.pdf))
<table>
  <tr>
    <td align="center" width="33%"><a href="chips/rivet-h2/REPORT.pdf"><img src="chips/rivet-h2/report_preview/page-1.png" width="100%" alt="RIVET-H2 Page 1"></a><br><sub><strong>Page 1 · Executive Summary &amp; Architecture</strong></sub></td>
    <td align="center" width="33%"><a href="chips/rivet-h2/REPORT.pdf"><img src="chips/rivet-h2/report_preview/page-2.png" width="100%" alt="RIVET-H2 Page 2"></a><br><sub><strong>Page 2 · Microarchitecture &amp; Verification</strong></sub></td>
    <td align="center" width="33%"><a href="chips/rivet-h2/REPORT.pdf"><img src="chips/rivet-h2/report_preview/page-3.png" width="100%" alt="RIVET-H2 Page 3"></a><br><sub><strong>Page 3 · Full-Shell STA, HIL &amp; Benchmarks</strong></sub></td>
  </tr>
</table>

## Repository Structure

```text
rivet-h/
├── README.md               # Formal English documentation
├── README.zh-CN.md         # Formal Simplified Chinese documentation
├── brand/                  # Light/dark vector identity assets
├── chips/
│   ├── rivet-h1/             # RIVET-H1 (RTL, tests, STA/HIL receipts, REPORT.pdf)
│   ├── rivet-h2/             # RIVET-H2 (RTL, tests, STA/HIL receipts, REPORT.pdf)
├── archive-v2/             # Pre-3.0 historical design snapshots
└── LICENSE                 # MIT License
```

---
<p align="center"><sub>Author: <strong>Sufeng Guo</strong> · <a href="https://github.com/aHappend/vulcan-showcase">Vulcan Silicon Showcase</a> · <a href="LICENSE">MIT License</a></sub></p>
