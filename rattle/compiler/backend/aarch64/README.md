# AArch64 Backend (WIP — `aarch64` branch)

Experimental AArch64 (`aarch64-linux`) backend crates for Rattle, targeting standalone static PIE (`ET_DYN`, `EM_AARCH64 = 183`) Linux executables.

## Crates

| Crate | Purpose |
|---|---|
| `encode/` | Fixed-width 32-bit A64 instruction AST and bit-exact little-endian encoder |
| `assembler/` | Single-pass assembler with affine `Label`/`Unbound`, forward/backward branch & `ADR` fixups, `emit_imm64`, and Linux syscall helpers |
| `elf/` | AAELF64 relocation patching (`Branch26`, `AdrpPage21`, `AddLo12`, `Abs64`) and static PIE (`ET_DYN`, `DF_1_PIE`) ELF64 writer |
| `runtime/` | AAPCS64 Linux runtime helpers (`_start`, `report` via `pwritev2` with `-ENOSYS` `writev` fallback, `map_pages`, `unmap_pages`, `remap_pages`, `futex_wait`, `futex_wake`, `sched_yield`, `exit_group`) |
| `codegen/` | Baseline single-pass CFG IR → AArch64 static PIE compiler (`compile_program_pie`) |

## Pure AnTT Bootstrap Backend

`rattle/bootstrap/backend/aarch64/` (`RattleMiniAArch64`) provides a pure AnTT A64 encoder (`Encode.antt`), static PIE ELF64 builder (`Elf.antt`), minimal syscall demo (`Demo.antt`), and a verified arithmetic expression compiler (`Compile.antt`) with zero-hole soundness (`compile_expr_sound`) and register-frame (`compile_expr_preserves`) theorems.

## Running the Test Suite

Runs natively on `aarch64` Linux, or automatically via `qemu-aarch64` on `x86_64` Linux:

```bash
./rattle/compiler/backend/aarch64/test.sh
```

To also run the pure AnTT proof checks and `antt nf` PIE execution tests, set `ANTT` (or have `antt` on `PATH`):

```bash
ANTT=/path/to/antt ./rattle/compiler/backend/aarch64/test.sh
```
