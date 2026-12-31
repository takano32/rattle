# AArch64 Backend (`aarch64` branch)

AArch64 (`aarch64-linux`) backend crates, pure AnTT verified bootstrap backend, and CLI/driver/linker target wiring for Rattle, targeting standalone static PIE (`ET_DYN`, `EM_AARCH64 = 183`) Linux executables.

## Crates

| Crate | Purpose |
|---|---|
| `encode/` | Fixed-width 32-bit A64 instruction AST and bit-exact little-endian encoder (ALU, `ADC`/`ADCS`/`SBC`/`SBCS`, `MADD`/`MSUB`/`SMADDL`/`SMSUBL`/`UMADDL`/`UMSUBL`, `BIC`/`BICS`/`ORN`/`EON`, `TBZ`/`TBNZ`, `LDP Q`/`STP Q`, `UMULH`/`SMULH`, `UDIV`/`SDIV`, `CLZ`/`RBIT`/`REV`, `UBFM`/`SBFM`/`BFM` (`UBFX`/`SBFX`/`BFI`/`BFXIL`), `EXTR`, `CRC32B/H/W/X`/`CRC32CB/H/W/X`, shifts/`RORV`, `CSEL`/`CSINC`/`CSINV`/`CSNEG`/`CCMP`/`CCMN`/`FCSEL`/`FCCMP`/`FCCMPE`, `CLS`/`REV16`/`REV32`, branches, `ADRP`/`ADR`, `BRK`, `DMB`/`DSB`/`ISB`/`CLREX`/`NOP`/`YIELD`/`SEV`/`SEVL`, Armv8.4-A FlagM `CFINV`/`SETF8`/`SETF16`, extended-register `ADD`/`ADDS`/`SUB`/`SUBS`, unsigned/signed loads `LDR`/`LDRSB`/`LDRSH`/`LDRSW` (imm, register-indexed `[Xn, Xm, LSL #s]`, unscaled `LDUR`/`STUR` + `Q`, pre/post-indexed `LDR`/`STR`/`LDP`/`STP` `X`/`Q`, non-temporal `LDNP`/`STNP`, and `PRFM`), 8/16/32/64-bit `LDAR`/`STLR`/`LDAXR`/`STLXR` + Armv8.1-A LSE `LDADDAL`/`LDCLRAL`/`LDEORAL`/`LDSETAL`/`LDSMAXAL`/`LDSMINAL`/`LDUMAXAL`/`LDUMINAL`/`SWPAL`/`CASAL`, `FMOV`, `FADD`/`FSUB`/`FMUL`/`FDIV`/`FMAX`/`FMIN`/`FMAXNM`/`FMINNM`, `FMADD`/`FMSUB`/`FNMADD`/`FNMSUB`/`FNMUL`, `FNEG`/`FABS`/`FSQRT`/`FRINTM`/`FRINTP`/`FRINTZ`/`FRINTA`, `FCMP`, `SCVTF`/`UCVTF`/`FCVTZS`/`FCVTZU`/`FCVT`/`FCVT{N,M,A,P}{S,U}` + fixed-point, 128-bit NEON `LDR Q`/`STR Q`/`ADD`/`SUB`/`MUL`/`NEG`/`ABS`/`AND`/`ORR`/`EOR`/`FADD`/`FSUB`/`FMUL`/`FDIV`/`FNEG`/`FABS`/`FSQRT`/`DUP`/`ADDV`/`ADDP`/`UMAXV`/`UMINV`/`UMOV`/`CMEQ`/`CMGT`/`CMGE`/`CMHI`/`CMHS`/`FCMEQ`/`FCMGT`/`FCMGE`/`BSL`/`FMLA`/`FMLS`/`SMAX`/`SMIN`/`UMAX`/`UMIN`/`SSHL`/`USHL`/`CNT`/`RBIT`/`REV64`/`REV32`/`REV16`/`EXT`/`ZIP`/`UZP`/`TRN`/`TBL`/`SCVTF`/`UCVTF`/`FCVTZS`/`FCVTZU`/`SQADD`/`UQADD`/`SQSUB`/`UQSUB`/`MLA`/`MLS`/`FMAXNM`/`FMINNM`/`FMAX`/`FMIN`/`FRINTM`/`FRINTP`/`FRINTZ`/`FRINTA`/`INS`/`SMOV`/`FADDP`/`SXTL`/`UXTL`/`XTN`/`FCVTL`/`FCVTN`/`SQXTN`/`UQXTN`/`SQXTUN`/`SMULL`/`UMULL`/`BIC`/`ORN`/`MVN`/`SMAXV`/`SMINV`/`SHL`/`SSHR`/`USHR`/`SADDL`/`UADDL`/`SSUBL`/`USUBL`/`SABD`/`UABD`/`SABA`/`UABA`/`CLZ`/`CLS`/`SMLAL`/`UMLAL`/`SMLSL`/`UMLSL`/`SADDLP`/`UADDLP`/`SADALP`/`UADALP`/`SHADD`/`UHADD`/`SRHADD`/`URHADD`, Armv8-A Crypto `AESE`/`AESD`/`AESMC`/`AESIMC`/`PMULL`/`PMULL2`/`SHA256H`/`SHA256H2`/`SHA256SU0`/`SHA256SU1`, Armv8.2-A `SDOT`/`UDOT`, Armv8.3-A `FCADD`/`FCMLA`, `SQDMULH`/`SQRDMULH`, `SHA1C`/`SHA1P`/`SHA1M`/`SHA1H`/`SHA1SU0`/`SHA1SU1`, Armv8.2-A SHA-3 `EOR3`/`BCAX`/`RAX1`/`XAR`, Armv8.2-A SHA-512 `SHA512H`/`SHA512H2`/`SHA512SU0`/`SHA512SU1`, Armv8.6-A I8MM `SMMLA`/`UMMLA`/`USMMLA`/`USDOT`, Armv8.6-A BFloat16 `BFDOT`/`BFMMLA`/`BFMLALB`/`BFMLALT`/`BFCVTN`/`BFCVTN2`/`BFCVT`, Armv8.3-A `FJCVTZS`, Armv8.2-A FP16 `.8h` `FADD`/`FSUB`/`FMUL`/`FDIV`/`FMAXNM`/`FMINNM`/`FMLA`/`FMLS`/`FSQRT`/`FABS`/`FNEG`/`FCVTL`/`FCVTL2`/`FCVTN`/`FCVTN2`/`FCMEQ`/`FCMGT`/`FCMGE`/`FRINTM`/`FRINTP`/`FRINTZ`/`FRINTA`/`SCVTF`/`UCVTF`/`FCVTZS`/`FCVTZU`, Armv8.5-A `FRINT32Z`/`FRINT32X`/`FRINT64Z`/`FRINT64X`, Armv8.1-A RDMA `SQRDMLAH`/`SQRDMLSH`, Armv8.2-A FHM `FMLAL`/`FMLAL2`/`FMLSL`/`FMLSL2`, `SRSHR`/`URSHR`/`RSHRN`, `LD2`/`ST2`/`LD3`/`ST3`/`LD4`/`ST4`/`LD1R`/`TBX`/`BIT`/`BIF`/`SLI`/`SRI`/`SSRA`/`USRA`/`SRSRA`/`URSRA`/`FMAXP`/`FMINP`/`FMAXNMP`/`FMINNMP`/`FMAXV`/`FMINV`/`FMAXNMV`/`FMINNMV`/`FRECPE`/`FRSQRTE`/`FRECPS`/`FRSQRTS`/`FMULX`/`FABD` + by-element `MUL`/`MLA`/`MLS`/`FMUL`/`FMLA`/`FMLS`, `SQABS`/`SQNEG`/`SQDMULL`/`SQDMLAL`/`SQDMLSL`/`SRSHL`/`URSHL`/`SQSHL`/`UQSHL`/`CMTST`/`FACGE`/`FACGT`, `#0`/`#0.0` `CMEQ`/`CMGT`/`CMGE`/`CMLT`/`CMLE`/`FCMEQ`/`FCMGT`/`FCMGE`/`FCMLT`/`FCMLE`, `SQRSHL`/`UQRSHL`/`SQSHRN`/`UQSHRN`/`SQSHRUN`/`SQRSHRN`/`UQRSHRN`/`SQRSHRUN`, `MOVI`/`MVNI`/`FMOV`, `ADDHN`/`SUBHN`/`RADDHN`/`RSUBHN`, `SADDW`/`UADDW`/`SSUBW`/`USUBW`, `SMAXP`/`SMINP`/`UMAXP`/`UMINP`, `SADDLV`/`UADDLV`, `SUQADD`/`USQADD`, `SHSUB`/`UHSUB`, `SABDL`/`UABDL`/`SABAL`/`UABAL`, fixed-point `SCVTF`/`UCVTF`/`FCVTZS`/`FCVTZU`, `FCVT{N,M,A,P}{S,U}`, imm `SQSHL`/`UQSHL`/`SQSHLU`, `SSHLL`/`USHLL`/`SHLL`/`SHRN` (+ `2` upper-half), `XTN2`/`SQXTN2`/`UQXTN2`/`SQXTUN2`, `SMLAL2`/`UMLAL2`/`SMLSL2`/`UMLSL2`, `SMULL2`/`UMULL2`/`SADDL2`/`UADDL2`/`SSUBL2`/`USUBL2`/`SADDW2`/`UADDW2`/`SSUBW2`/`USUBW2`/`SABDL2`/`UABDL2`/`SABAL2`/`UABAL2`/`ADDHN2`/`SUBHN2`/`RADDHN2`/`RSUBHN2`/`SQDMULL2`/`SQDMLAL2`/`SQDMLSL2`, `RSHRN2`/`SQSHRN2`/`UQSHRN2`/`SQSHRUN2`/`SQRSHRN2`/`UQRSHRN2`/`SQRSHRUN2`, `SXTL2`/`UXTL2`/`FCVTL2`/`FCVTN2`/`FCVTXN`/`FCVTXN2`) |
| `assembler/` | Single-pass assembler with affine `Label`/`Unbound`, forward/backward branch & `ADR` fixups, `emit_imm64`, and Linux syscall helpers |
| `elf/` | AAELF64 relocation patching (`Branch26`, `AdrpPage21`, `AddLo12`, `Abs64`) and static PIE (`ET_DYN`, `DF_1_PIE`) ELF64 writer |
| `runtime/` | AAPCS64 Linux runtime helpers (`_start`, `report` via `pwritev2` with `-ENOSYS` `writev` fallback, `map_pages`, `unmap_pages`, `remap_pages`, `futex_wait`, `futex_wake`, `sched_yield`, `exit_group`) |
| `codegen/` | Baseline single-pass CFG IR → AArch64 static PIE compiler (`compile_program_pie`): 64/32-bit integer ALU/cmp/unary/sext/zext/rem/bitops/popcnt/select/mulh/rot/checked & saturating overflow/128-bit (`Add128`/`Sub128`/`Mul128`/`Shl128`/`LShr128`/`AShr128`/`Cmp128`), `Term::Switch`/`Unreachable`/`Trap`, 8/16/32/64-bit unsigned & signed loads/stores, stack `AddrOf` + dynamic `Alloca`, `MemSet`/`MemCopy`/`MemMove`/`MemCmp`, static `.data` + `DataAddr`/`FuncAddr` (`ADRP`+`ADD` relocs), direct/indirect AAPCS64 calls (`x0`..`x7` + stack args), 8/16/32/64-bit LL/SC atomics + `Fence` + bitwise RMW, and IEEE-754 `f64`/`f32` arithmetic/min/max/FMA/round/sqrt/unary/comparison/conversion |

## Pure AnTT Bootstrap Backend

`rattle/bootstrap/backend/aarch64/` (`RattleMiniAArch64`) provides:
- `Encode.antt`: pure AnTT A64 instruction encoder (`add`/`sub`/`subs`/`mul`/`movz`/`movk`/`csel`/`cbz`/`cbnz`/`b`/`b.cond`/`svc`)
- `Elf.antt`: pure AnTT `EM_AARCH64` static PIE ELF64 builder
- `Demo.antt`: minimal syscall PIE (`30 + 12 = 42`)
- `Compile.antt`: verified arithmetic + `if_zero` conditional-select + de Bruijn `let_in`/`var` expression compiler with zero-hole environment soundness (`compile_expr_sound`, `compile_closed_sound`) and register-frame (`compile_expr_preserves`) theorems (`sample_elf = 42`, `sample_if_elf = 42`, `sample_let_elf = 42`)
- `LoopDemo.antt`: fuel-bounded PC-based A64 VM with zero-hole soundness proof `sum_loop_sound` for all `n : ℕ` and executable `sum(1..9) = 45` PIE
- `BranchDemo.antt`: flag-aware A64 VM with zero-hole soundness proof `max_prog_sound` for all `a b : ℕ` (`CMP` + `CSEL CS`) and executable `max(17, 42) = 42` PIE

## Running the Test Suite

Runs natively on `aarch64` Linux, or automatically via `qemu-aarch64` on `x86_64` Linux (314 Rust PIE + 6 AnTT PIE = 320 AArch64 PIE binaries + 123836-instruction `objdump` round-trip encoding corpus):

```bash
./rattle/compiler/backend/aarch64/test.sh
```

To also run the pure AnTT proof checks (7 modules, 95 declarations) and `antt nf` PIE execution tests, set `ANTT` (or have `antt` on `PATH`):

```bash
ANTT=/path/to/antt ./rattle/compiler/backend/aarch64/test.sh
```

## Native `aarch64` Host Build (`antt` + Target Check)

On a native `aarch64` Linux machine (e.g., Arch Linux `aarch64` with `rustup` + `musl`):

```bash
# 1. Build native aarch64 antt (static musl or glibc)
cd rattle/bootstrap
TARGET=aarch64-unknown-linux-musl ./for-musl.sh

# 2. Verify RattleLanguage.Target.aarch64 and RattleMiniAArch64 proofs natively
antt check rattle/third_party/minirust/logic/semantics/language/src/Target.antt
ANTT=$(command -v antt) ./rattle/compiler/backend/aarch64/test.sh
```
