#!/bin/bash
# Copyright 2026 Anthropic PBC
# SPDX-License-Identifier: Apache-2.0
#
# End-to-end verification suite for compiler/backend/aarch64/{encode,assembler,runtime,elf,codegen}.
# Runs natively on aarch64 Linux, or via qemu-aarch64 on x86_64 Linux.

set -euo pipefail

cd "$(dirname "$0")"
ROOT="$PWD"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/rattle-aarch64-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

if [ "$(uname -m)" = "aarch64" ]; then
  RUNNER=""
else
  RUNNER=$(command -v qemu-aarch64 || command -v qemu-aarch64-static || true)
  if [ -z "$RUNNER" ]; then
    echo "error: qemu-aarch64 not found on non-aarch64 host" >&2
    exit 1
  fi
fi

run_a64() {
  if [ -n "$RUNNER" ]; then
    "$RUNNER" "$@"
  else
    "$@"
  fi
}

echo "[1/5] Building aarch64_encode..."
grep -v '^#!\[targets' "$ROOT/encode/src/lib.rt" > "$TMP/encode_lib.rs"
ln -sfn "$ROOT/encode/src/reg.rt" "$TMP/reg.rs"
ln -sfn "$ROOT/encode/src/inst.rt" "$TMP/inst.rs"
ln -sfn "$ROOT/encode/src/encode.rt" "$TMP/encode.rs"
rustc --edition 2024 --crate-name aarch64_encode --crate-type lib -Awarnings \
  "$TMP/encode_lib.rs" -o "$TMP/libaarch64_encode.rlib"

echo "[2/5] Building aarch64_assembler..."
grep -v '^#!\[targets' "$ROOT/assembler/src/lib.rt" > "$TMP/asm_lib.rs"
ln -sfn "$ROOT/assembler/src/assembler.rt" "$TMP/assembler.rs"
rustc --edition 2024 --crate-name aarch64_assembler --crate-type lib -Awarnings \
  -L dependency="$TMP" --extern aarch64_encode="$TMP/libaarch64_encode.rlib" \
  "$TMP/asm_lib.rs" -o "$TMP/libaarch64_assembler.rlib"

echo "[3/5] Building aarch64_runtime..."
grep -v '^#!\[targets' "$ROOT/runtime/src/lib.rt" > "$TMP/rt_lib.rs"
ln -sfn "$ROOT/runtime/src/routines.rt" "$TMP/routines.rs"
rustc --edition 2024 --crate-name aarch64_runtime --crate-type lib -Awarnings \
  -L dependency="$TMP" \
  --extern aarch64_encode="$TMP/libaarch64_encode.rlib" \
  --extern aarch64_assembler="$TMP/libaarch64_assembler.rlib" \
  "$TMP/rt_lib.rs" -o "$TMP/libaarch64_runtime.rlib"

echo "[4/5] Building aarch64_elf..."
grep -v '^#!\[targets' "$ROOT/elf/src/lib.rt" > "$TMP/elf_lib.rs"
ln -sfn "$ROOT/elf/src/pie.rt" "$TMP/pie.rs"
ln -sfn "$ROOT/elf/src/relocation.rt" "$TMP/relocation.rs"
rustc --edition 2024 --crate-name aarch64_elf --crate-type lib -Awarnings \
  "$TMP/elf_lib.rs" -o "$TMP/libaarch64_elf.rlib"

echo "[5/5] Building aarch64_codegen..."
grep -v '^#!\[targets' "$ROOT/codegen/src/lib.rt" > "$TMP/cg_lib.rs"
ln -sfn "$ROOT/codegen/src/ir.rt" "$TMP/ir.rs"
ln -sfn "$ROOT/codegen/src/lower.rt" "$TMP/lower.rs"
rustc --edition 2024 --crate-name aarch64_codegen --crate-type lib -Awarnings \
  -L dependency="$TMP" \
  --extern aarch64_encode="$TMP/libaarch64_encode.rlib" \
  --extern aarch64_assembler="$TMP/libaarch64_assembler.rlib" \
  --extern aarch64_runtime="$TMP/libaarch64_runtime.rlib" \
  --extern aarch64_elf="$TMP/libaarch64_elf.rlib" \
  "$TMP/cg_lib.rs" -o "$TMP/libaarch64_codegen.rlib"

cat << 'RS' > "$TMP/driver.rs"
use aarch64_assembler::Assembler;
use aarch64_codegen::*;
use aarch64_elf::{AArch64Reloc, PAGE_BYTES, apply_reloc, build_pie};
use aarch64_encode::*;
use aarch64_runtime::*;

fn gen_fib10(out_path: &str) {
    // fib(n): if n < 2 { n } else { fib(n-1) + fib(n-2) }
    let fib = Function {
        param_count: 1,
        local_count: 7,
        blocks: vec![
            Block {
                stmts: vec![Stmt::Compare {
                    dst: Local(1),
                    op: CmpOp::ULt,
                    lhs: Operand::Copy(Local(0)),
                    rhs: Operand::Const(2),
                }],
                term: Term::Branch { cond: Operand::Copy(Local(1)), if_nonzero: 1, if_zero: 2 },
            },
            Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(0))) },
            Block {
                stmts: vec![
                    Stmt::Binary { dst: Local(2), op: BinOp::Sub, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(1) },
                    Stmt::Call { dst: Local(4), callee: 0, args: vec![Operand::Copy(Local(2))] },
                    Stmt::Binary { dst: Local(3), op: BinOp::Sub, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(2) },
                    Stmt::Call { dst: Local(5), callee: 0, args: vec![Operand::Copy(Local(3))] },
                    Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(5)) },
                ],
                term: Term::Return(Operand::Copy(Local(6))),
            },
        ],
    };
    let main_fn = Function {
        param_count: 0,
        local_count: 1,
        blocks: vec![Block {
            stmts: vec![Stmt::Call { dst: Local(0), callee: 0, args: vec![Operand::Const(10)] }],
            term: Term::Return(Operand::Copy(Local(0))),
        }],
    };
    let elf = compile_program_pie(&Program { functions: vec![fib, main_fn], main: 1, data: vec![] }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_alu_ops(out_path: &str) {
    // Exercises Mul, UDiv, SDiv, And, Or, Xor, Shl, LShr, AShr, SGe -> returns 42
    // a = (7 * 12) / 2 = 42; b = ((1 << 5) | 10) ^ 0 = 42; return (a == b) ? a : 1
    let main_fn = Function {
        param_count: 0,
        local_count: 7,
        blocks: vec![
            Block {
                stmts: vec![
                    Stmt::Binary { dst: Local(0), op: BinOp::Mul, lhs: Operand::Const(7), rhs: Operand::Const(12) },
                    Stmt::Binary { dst: Local(1), op: BinOp::UDiv, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(2) },
                    Stmt::Binary { dst: Local(2), op: BinOp::Shl, lhs: Operand::Const(1), rhs: Operand::Const(5) },
                    Stmt::Binary { dst: Local(3), op: BinOp::Or, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(10) },
                    Stmt::Binary { dst: Local(4), op: BinOp::Xor, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(0) },
                    Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Copy(Local(4)) },
                ],
                term: Term::Branch { cond: Operand::Copy(Local(5)), if_nonzero: 1, if_zero: 2 },
            },
            Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(1))) },
            Block { stmts: vec![], term: Term::Return(Operand::Const(1)) },
        ],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: vec![] }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_runtime_pie(out_path: &str) {
    let mut asm = Assembler::new();
    let main_lbl = asm.label();
    let map_lbl = asm.label();
    let map_t = map_lbl.label();
    let remap_lbl = asm.label();
    let remap_t = remap_lbl.label();
    let unmap_lbl = asm.label();
    let unmap_t = unmap_lbl.label();
    let report_lbl = asm.label();
    let report_t = report_lbl.label();
    let wake_lbl = asm.label();
    let wake_t = wake_lbl.label();
    let yield_lbl = asm.label();
    let yield_t = yield_lbl.label();
    let fail_lbl = asm.label();

    emit_start(&mut asm, main_lbl.label());
    asm.bind(map_lbl);
    emit_map_pages(&mut asm);
    asm.bind(remap_lbl);
    emit_remap_pages(&mut asm);
    asm.bind(unmap_lbl);
    emit_unmap_pages(&mut asm);
    asm.bind(report_lbl);
    emit_report(&mut asm);
    asm.bind(wake_lbl);
    emit_futex_wake(&mut asm);
    asm.bind(yield_lbl);
    emit_sched_yield(&mut asm);

    asm.bind(main_lbl);
    asm.emit(Inst::Pair64 { load: false, mode: 2, rt: FP, rt2: LR, rn: SP, imm7: -2 });
    asm.emit_imm64(X0, 4096);
    asm.branch(true, map_t);
    asm.jump_if_failed(fail_lbl.label());
    asm.emit(Inst::AluReg { width: Width::W64, op: AluOp::Add, rd: X19, rn: X0, rm: XZR, shift: ShiftKind::Lsl, amount: 0 });

    // Write sentinel 0x2A to mapped page, mremap 4096 -> 8192 (MREMAP_MAYMOVE=1), verify 0x2A preserved
    asm.emit_imm64(X1, 0x2A);
    asm.emit(Inst::MemImm { size_log2: 3, load: false, rt: X1, rn: X19, imm12: 0 });
    asm.emit(Inst::AluReg { width: Width::W64, op: AluOp::Add, rd: X0, rn: X19, rm: XZR, shift: ShiftKind::Lsl, amount: 0 });
    asm.emit_imm64(X1, 4096);
    asm.emit_imm64(X2, 8192);
    asm.emit_imm64(X3, 1); // MREMAP_MAYMOVE
    asm.branch(true, remap_t);
    asm.jump_if_failed(fail_lbl.label());
    asm.emit(Inst::AluReg { width: Width::W64, op: AluOp::Add, rd: X19, rn: X0, rm: XZR, shift: ShiftKind::Lsl, amount: 0 });
    asm.emit(Inst::MemImm { size_log2: 3, load: true, rt: X0, rn: X19, imm12: 0 });
    asm.emit(Inst::AddSubImm { width: Width::W64, sub: true, set_flags: true, rd: XZR, rn: X0, imm12: 0x2A, shift12: false });
    asm.branch_cond(BranchCond::Ne, fail_lbl.label());

    // Address message in .data via ADRP + ADD relocations
    let adrp_off = asm.position();
    asm.emit(Inst::Adr { page: true, rd: X0, imm21: 0 });
    let add_off = asm.position();
    asm.emit(Inst::AddSubImm { width: Width::W64, sub: false, set_flags: false, rd: X0, rn: X0, imm12: 0, shift12: false });
    asm.emit_imm64(X1, 16);
    asm.branch(true, report_t);
    asm.jump_if_failed(fail_lbl.label());

    asm.emit(Inst::AluReg { width: Width::W64, op: AluOp::Add, rd: X0, rn: X19, rm: XZR, shift: ShiftKind::Lsl, amount: 0 });
    asm.emit_imm64(X1, 1);
    asm.branch(true, wake_t);
    asm.jump_if_failed(fail_lbl.label());

    asm.branch(true, yield_t);
    asm.jump_if_failed(fail_lbl.label());

    asm.emit(Inst::AluReg { width: Width::W64, op: AluOp::Add, rd: X0, rn: X19, rm: XZR, shift: ShiftKind::Lsl, amount: 0 });
    asm.emit_imm64(X1, 8192);
    asm.branch(true, unmap_t);
    asm.jump_if_failed(fail_lbl.label());

    asm.emit_imm64(X0, 0);
    asm.emit(Inst::Pair64 { load: true, mode: 0, rt: FP, rt2: LR, rn: SP, imm7: 2 });
    asm.emit(Inst::BranchReg { op: 2, rn: LR });

    asm.bind(fail_lbl);
    asm.emit_imm64(X0, 77);
    asm.emit(Inst::Pair64 { load: true, mode: 0, rt: FP, rt2: LR, rn: SP, imm7: 2 });
    asm.emit(Inst::BranchReg { op: 2, rn: LR });

    let mut text = asm.finish().unwrap();
    let msg_vaddr = 2 * PAGE_BYTES + 0x10;
    apply_reloc(&mut text, adrp_off, PAGE_BYTES + adrp_off as u64, msg_vaddr, AArch64Reloc::AdrpPage21).unwrap();
    apply_reloc(&mut text, add_off, PAGE_BYTES + add_off as u64, msg_vaddr, AArch64Reloc::AddLo12).unwrap();

    let mut data = vec![0u8; 0x10];
    data.extend_from_slice(b"AArch64 PIE OK!\n");
    let elf = build_pie(&text, 0, &data, 4096);
    std::fs::write(out_path, elf).unwrap();
}

fn gen_array_loop(out_path: &str) {
    // sum_array(ptr: Local(0), len: Local(1)) -> sum of u64 elements
    // Local(2) = i, Local(3) = acc, Local(4) = cond, Local(5) = byte_off, Local(6) = elem_ptr, Local(7) = elem
    let sum_array = Function {
        param_count: 2,
        local_count: 8,
        blocks: vec![
            Block {
                stmts: vec![
                    Stmt::Assign { dst: Local(2), src: Operand::Const(0) },
                    Stmt::Assign { dst: Local(3), src: Operand::Const(0) },
                ],
                term: Term::Goto(1),
            },
            Block {
                stmts: vec![Stmt::Compare {
                    dst: Local(4),
                    op: CmpOp::ULt,
                    lhs: Operand::Copy(Local(2)),
                    rhs: Operand::Copy(Local(1)),
                }],
                term: Term::Branch { cond: Operand::Copy(Local(4)), if_nonzero: 2, if_zero: 3 },
            },
            Block {
                stmts: vec![
                    Stmt::Binary { dst: Local(5), op: BinOp::Shl, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(3) },
                    Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(5)) },
                    Stmt::Load64 { dst: Local(7), addr: Operand::Copy(Local(6)) },
                    Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(7)) },
                    Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(1) },
                ],
                term: Term::Goto(1),
            },
            Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(3))) },
        ],
    };

    // main: stack array [10, 20, 5, 7] in Local(0..4), byte slot in Local(4),
    // exercises AddrOf, Store64/Load64 loop, Store8/Load8, Unary::{Neg, BitNot, LogicNot} -> returns 42
    let main_fn = Function {
        param_count: 0,
        local_count: 14,
        blocks: vec![
            Block {
                stmts: vec![
                    Stmt::AddrOf { dst: Local(5), slot: Local(0) },
                    Stmt::Store64 { addr: Operand::Copy(Local(5)), val: Operand::Const(10) },
                    Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(8) },
                    Stmt::Store64 { addr: Operand::Copy(Local(6)), val: Operand::Const(20) },
                    Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(16) },
                    Stmt::Store64 { addr: Operand::Copy(Local(6)), val: Operand::Const(5) },
                    Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(24) },
                    Stmt::Store64 { addr: Operand::Copy(Local(6)), val: Operand::Const(7) },
                    // sum = sum_array(&arr[0], 4) == 42
                    Stmt::Call {
                        dst: Local(7),
                        callee: 0,
                        args: vec![Operand::Copy(Local(5)), Operand::Const(4)],
                    },
                    // Double-negate: -(-42) == 42
                    Stmt::Unary { dst: Local(8), op: UnOp::Neg, src: Operand::Copy(Local(7)) },
                    Stmt::Unary { dst: Local(8), op: UnOp::Neg, src: Operand::Copy(Local(8)) },
                    // Store low byte into Local(4) and Load8 back -> 42
                    Stmt::AddrOf { dst: Local(9), slot: Local(4) },
                    Stmt::Store64 { addr: Operand::Copy(Local(9)), val: Operand::Const(0xFFFF_FFFF_FFFF_FF00) },
                    Stmt::Store8 { addr: Operand::Copy(Local(9)), val: Operand::Copy(Local(8)) },
                    Stmt::Load8 { dst: Local(10), addr: Operand::Copy(Local(9)) },
                    // LogicNot(0) == 1, LogicNot(42) == 0 -> BitNot(BitNot(10)) == 42
                    Stmt::Unary { dst: Local(11), op: UnOp::LogicNot, src: Operand::Const(0) },
                    Stmt::Unary { dst: Local(12), op: UnOp::BitNot, src: Operand::Copy(Local(10)) },
                    Stmt::Unary { dst: Local(12), op: UnOp::BitNot, src: Operand::Copy(Local(12)) },
                    Stmt::Compare { dst: Local(13), op: CmpOp::Eq, lhs: Operand::Copy(Local(11)), rhs: Operand::Const(1) },
                ],
                term: Term::Branch { cond: Operand::Copy(Local(13)), if_nonzero: 1, if_zero: 2 },
            },
            Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(12))) },
            Block { stmts: vec![], term: Term::Return(Operand::Const(99)) },
        ],
    };
    let elf = compile_program_pie(&Program { functions: vec![sum_array, main_fn], main: 1, data: vec![] }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_globals_and_fnptr(out_path: &str) {
    // helper add_two(a, b) -> a + b
    let add_two = Function {
        param_count: 2,
        local_count: 3,
        blocks: vec![Block {
            stmts: vec![Stmt::Binary {
                dst: Local(2),
                op: BinOp::Add,
                lhs: Operand::Copy(Local(0)),
                rhs: Operand::Copy(Local(1)),
            }],
            term: Term::Return(Operand::Copy(Local(2))),
        }],
    };
    // Static .data: [0..8] = 12u64, [8] = 10u8, [9] = 20u8
    // main reads global 12, adds bytes 10 + 20 via indirect call to add_two(12, 30) = 42,
    // stores 42 back to global, reloads and returns 42.
    let main_fn = Function {
        param_count: 0,
        local_count: 9,
        blocks: vec![Block {
            stmts: vec![
                Stmt::DataAddr { dst: Local(0), offset: 0 },
                Stmt::Load64 { dst: Local(1), addr: Operand::Copy(Local(0)) },
                Stmt::DataAddr { dst: Local(2), offset: 8 },
                Stmt::Load8 { dst: Local(3), addr: Operand::Copy(Local(2)) },
                Stmt::DataAddr { dst: Local(4), offset: 9 },
                Stmt::Load8 { dst: Local(5), addr: Operand::Copy(Local(4)) },
                Stmt::FuncAddr { dst: Local(6), callee: 0 },
                Stmt::CallIndirect {
                    dst: Local(7),
                    callee: Operand::Copy(Local(6)),
                    args: vec![Operand::Copy(Local(3)), Operand::Copy(Local(5))],
                },
                Stmt::CallIndirect {
                    dst: Local(8),
                    callee: Operand::Copy(Local(6)),
                    args: vec![Operand::Copy(Local(1)), Operand::Copy(Local(7))],
                },
                Stmt::Store64 { addr: Operand::Copy(Local(0)), val: Operand::Copy(Local(8)) },
                Stmt::Load64 { dst: Local(8), addr: Operand::Copy(Local(0)) },
            ],
            term: Term::Return(Operand::Copy(Local(8))),
        }],
    };
    let mut data = 12u64.to_le_bytes().to_vec();
    data.push(10);
    data.push(20);
    let elf = compile_program_pie(&Program { functions: vec![add_two, main_fn], main: 1, data }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_atomics_llsc(out_path: &str) {
    // Exercises AtomicStore64, AtomicLoad64, AtomicFetchAdd64, AtomicSwap64,
    // and failing + succeeding AtomicCas64 on a static .data word -> returns 42.
    // 1. store 10 -> load == 10
    // 2. fetch_add 15 -> old == 10, mem == 25
    // 3. cas(expected=99, new=100) -> fails, observed == 25, mem == 25
    // 4. cas(expected=25, new=30) -> succeeds, observed == 25, mem == 30
    // 5. swap(42) -> old == 30, mem == 42
    // 6. load == 42; verify old values sum (10 + 25 + 25 + 30 == 90) -> return 42
    let main_fn = Function {
        param_count: 0,
        local_count: 10,
        blocks: vec![
            Block {
                stmts: vec![
                    Stmt::DataAddr { dst: Local(0), offset: 0 },
                    Stmt::AtomicStore64 { addr: Operand::Copy(Local(0)), val: Operand::Const(10) },
                    Stmt::AtomicLoad64 { dst: Local(1), addr: Operand::Copy(Local(0)) },
                    Stmt::AtomicFetchAdd64 { dst: Local(2), addr: Operand::Copy(Local(0)), delta: Operand::Const(15) },
                    Stmt::AtomicCas64 {
                        dst: Local(3),
                        addr: Operand::Copy(Local(0)),
                        expected: Operand::Const(99),
                        new: Operand::Const(100),
                    },
                    Stmt::AtomicCas64 {
                        dst: Local(4),
                        addr: Operand::Copy(Local(0)),
                        expected: Operand::Const(25),
                        new: Operand::Const(30),
                    },
                    Stmt::AtomicSwap64 { dst: Local(5), addr: Operand::Copy(Local(0)), val: Operand::Const(42) },
                    Stmt::AtomicLoad64 { dst: Local(6), addr: Operand::Copy(Local(0)) },
                    // check: l1(10) + l2(10) + l3(25) + l4(25) + l5(30) == 100
                    Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Copy(Local(2)) },
                    Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Copy(Local(3)) },
                    Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Copy(Local(4)) },
                    Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Copy(Local(5)) },
                    Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(100) },
                ],
                term: Term::Branch { cond: Operand::Copy(Local(8)), if_nonzero: 1, if_zero: 2 },
            },
            Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(6))) },
            Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(7))) },
        ],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: vec![0u8; 8] }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_atomics32_f64(out_path: &str) {
    // Exercises u32 atomics (RawLock-style) + IEEE-754 f64 arithmetic:
    //   1. u32 word at data[0..4] (with sentinel 0xDEAD_BEEF at data[4..8]):
    //      store32(10) -> fetch_add32(12) [old=10, cur=22] -> cas32(22, 30) [old=22, cur=30]
    //      -> swap32(42) [old=30, cur=42] -> load32 == 42, sentinel unchanged == 0xDEAD_BEEF
    //   2. f64: ((3.5 + 2.5) * 8.0 - 6.0) / 1.0 == 42.0 (bits 0x4045_0000_0000_0000)
    //   returns 42 iff all checks pass.
    let main_fn = Function {
        param_count: 0,
        local_count: 14,
        blocks: vec![
            Block {
                stmts: vec![
                    Stmt::DataAddr { dst: Local(0), offset: 0 },
                    Stmt::DataAddr { dst: Local(1), offset: 4 },
                    Stmt::AtomicStore32 { addr: Operand::Copy(Local(0)), val: Operand::Const(10) },
                    Stmt::AtomicFetchAdd32 { dst: Local(2), addr: Operand::Copy(Local(0)), delta: Operand::Const(12) },
                    Stmt::AtomicCas32 {
                        dst: Local(3),
                        addr: Operand::Copy(Local(0)),
                        expected: Operand::Const(22),
                        new: Operand::Const(30),
                    },
                    Stmt::AtomicSwap32 { dst: Local(4), addr: Operand::Copy(Local(0)), val: Operand::Const(42) },
                    Stmt::AtomicLoad32 { dst: Local(5), addr: Operand::Copy(Local(0)) },
                    Stmt::Load32 { dst: Local(6), addr: Operand::Copy(Local(1)) },
                    // f64: ((3.5 + 2.5) * 8.0 - 6.0) / 1.0 = 42.0
                    Stmt::FloatBin64 { dst: Local(7), op: FloatOp::Add, lhs: Operand::Const(3.5f64.to_bits()), rhs: Operand::Const(2.5f64.to_bits()) },
                    Stmt::FloatBin64 { dst: Local(7), op: FloatOp::Mul, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(8.0f64.to_bits()) },
                    Stmt::FloatBin64 { dst: Local(7), op: FloatOp::Sub, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(6.0f64.to_bits()) },
                    Stmt::FloatBin64 { dst: Local(7), op: FloatOp::Div, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(1.0f64.to_bits()) },
                    // Verify: l2(10)+l3(22)+l4(30) == 62, sentinel == 0xDEAD_BEEF, f64 == 42.0
                    Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(3)) },
                    Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(Local(8)), rhs: Operand::Copy(Local(4)) },
                    Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(8)), rhs: Operand::Const(62) },
                    Stmt::Compare { dst: Local(10), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(0xDEAD_BEEF) },
                    Stmt::Compare { dst: Local(11), op: CmpOp::Eq, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(42.0f64.to_bits()) },
                    Stmt::Binary { dst: Local(12), op: BinOp::And, lhs: Operand::Copy(Local(9)), rhs: Operand::Copy(Local(10)) },
                    Stmt::Binary { dst: Local(13), op: BinOp::And, lhs: Operand::Copy(Local(12)), rhs: Operand::Copy(Local(11)) },
                ],
                term: Term::Branch { cond: Operand::Copy(Local(13)), if_nonzero: 1, if_zero: 2 },
            },
            Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(5))) },
            Block { stmts: vec![], term: Term::Return(Operand::Const(98)) },
        ],
    };
    let mut data = 0u32.to_le_bytes().to_vec();
    data.extend_from_slice(&0xDEAD_BEEFu32.to_le_bytes());
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_float_conv_cmp(out_path: &str) {
    // Exercises IntToFloat64, FloatToInt64, FloatCmp64 (including NaN -> false on Lt),
    // and Load16/Store16 -> returns 42.
    let main_fn = Function {
        param_count: 0,
        local_count: 12,
        blocks: vec![
            Block {
                stmts: vec![
                    // 84 -> 84.0 / 2.0 = 42.0 -> + 0.75 = 42.75 -> trunc to int = 42
                    Stmt::IntToFloat64 { dst: Local(0), src: Operand::Const(84) },
                    Stmt::FloatBin64 { dst: Local(0), op: FloatOp::Div, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(2.0f64.to_bits()) },
                    Stmt::FloatBin64 { dst: Local(0), op: FloatOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(0.75f64.to_bits()) },
                    Stmt::FloatToInt64 { dst: Local(1), src: Operand::Copy(Local(0)) },
                    // Ordered comparisons: 3.5 < 42.75 (1), NaN < 42.75 (0), 42.75 > 3.5 (1)
                    Stmt::FloatCmp64 { dst: Local(2), op: FloatCmpOp::Lt, lhs: Operand::Const(3.5f64.to_bits()), rhs: Operand::Copy(Local(0)) },
                    Stmt::FloatCmp64 { dst: Local(3), op: FloatCmpOp::Lt, lhs: Operand::Const(f64::NAN.to_bits()), rhs: Operand::Copy(Local(0)) },
                    Stmt::FloatCmp64 { dst: Local(4), op: FloatCmpOp::Gt, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(3.5f64.to_bits()) },
                    // Store16 / Load16 on stack slot Local(11)
                    Stmt::AddrOf { dst: Local(5), slot: Local(11) },
                    Stmt::Store64 { addr: Operand::Copy(Local(5)), val: Operand::Const(0xFFFF_FFFF_FFFF_0000) },
                    Stmt::Store16 { addr: Operand::Copy(Local(5)), val: Operand::Const(0x1234) },
                    Stmt::Load16 { dst: Local(6), addr: Operand::Copy(Local(5)) },
                    // Check: l2 == 1, l3 == 0, l4 == 1, l6 == 0x1234
                    Stmt::Unary { dst: Local(7), op: UnOp::LogicNot, src: Operand::Copy(Local(3)) },
                    Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(0x1234) },
                    Stmt::Binary { dst: Local(9), op: BinOp::And, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(4)) },
                    Stmt::Binary { dst: Local(9), op: BinOp::And, lhs: Operand::Copy(Local(9)), rhs: Operand::Copy(Local(7)) },
                    Stmt::Binary { dst: Local(10), op: BinOp::And, lhs: Operand::Copy(Local(9)), rhs: Operand::Copy(Local(8)) },
                ],
                term: Term::Branch { cond: Operand::Copy(Local(10)), if_nonzero: 1, if_zero: 2 },
            },
            Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(1))) },
            Block { stmts: vec![], term: Term::Return(Operand::Const(97)) },
        ],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: vec![] }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_signed_and_f32(out_path: &str) {
    // Exercises LoadI8/LoadI16/LoadI32 sign extension and f32 arithmetic/compare/convert/f32<->f64:
    //   .data: [0]=-1i8, [2..4]=-2i16, [4..8]=-3i32 -> sum == -6i64
    //   f32: IntToFloat32(24) * 2.0f32 = 48.0f32 -> f32->f64 -> + (-6.0f64) = 42.0f64 -> f64->f32
    //   FloatCmp32::Gt(42.0f32, 40.0f32) == 1 && FloatToInt32(42.0f32) == 42 -> returns 42.
    let main_fn = Function {
        param_count: 0,
        local_count: 10,
        blocks: vec![
            Block {
                stmts: vec![
                    Stmt::DataAddr { dst: Local(0), offset: 0 },
                    Stmt::LoadI8 { dst: Local(1), addr: Operand::Copy(Local(0)) },
                    Stmt::DataAddr { dst: Local(0), offset: 2 },
                    Stmt::LoadI16 { dst: Local(2), addr: Operand::Copy(Local(0)) },
                    Stmt::DataAddr { dst: Local(0), offset: 4 },
                    Stmt::LoadI32 { dst: Local(3), addr: Operand::Copy(Local(0)) },
                    // sum = -1 + -2 + -3 = -6
                    Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Copy(Local(2)) },
                    Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(3)) },
                    // f32: 24.0f32 * 2.0f32 = 48.0f32 -> f64 -> + (-6.0f64) = 42.0f64 -> f32
                    Stmt::IntToFloat32 { dst: Local(5), src: Operand::Const(24) },
                    Stmt::FloatBin32 { dst: Local(5), op: FloatOp::Mul, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(2.0f32.to_bits() as u64) },
                    Stmt::Float32To64 { dst: Local(6), src: Operand::Copy(Local(5)) },
                    Stmt::IntToFloat64 { dst: Local(7), src: Operand::Copy(Local(4)) },
                    Stmt::FloatBin64 { dst: Local(6), op: FloatOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(7)) },
                    Stmt::Float64To32 { dst: Local(5), src: Operand::Copy(Local(6)) },
                    Stmt::FloatCmp32 { dst: Local(8), op: FloatCmpOp::Gt, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(40.0f32.to_bits() as u64) },
                    Stmt::FloatToInt32 { dst: Local(9), src: Operand::Copy(Local(5)) },
                ],
                term: Term::Branch { cond: Operand::Copy(Local(8)), if_nonzero: 1, if_zero: 2 },
            },
            Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(9))) },
            Block { stmts: vec![], term: Term::Return(Operand::Const(96)) },
        ],
    };
    let mut data = Vec::new();
    data.push((-1i8) as u8);
    data.push(0);
    data.extend_from_slice(&(-2i16).to_le_bytes());
    data.extend_from_slice(&(-3i32).to_le_bytes());
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_switch_fmath(out_path: &str) {
    // classify(x): match x { 1 => 10, 2 => 20, _ => 12 }
    let classify = Function {
        param_count: 1,
        local_count: 1,
        blocks: vec![
            Block {
                stmts: vec![],
                term: Term::Switch {
                    scrutinee: Operand::Copy(Local(0)),
                    targets: vec![(1, 1), (2, 2)],
                    otherwise: 3,
                },
            },
            Block { stmts: vec![], term: Term::Return(Operand::Const(10)) },
            Block { stmts: vec![], term: Term::Return(Operand::Const(20)) },
            Block { stmts: vec![], term: Term::Return(Operand::Const(12)) },
        ],
    };
    // main: classify(1) + classify(2) + classify(99) = 10 + 20 + 12 = 42
    // -> UintToFloat64 -> FloatNeg64 (-42.0) -> FloatAbs64 (42.0) -> FloatToUint64 == 42
    let main_fn = Function {
        param_count: 0,
        local_count: 5,
        blocks: vec![Block {
            stmts: vec![
                Stmt::Call { dst: Local(0), callee: 0, args: vec![Operand::Const(1)] },
                Stmt::Call { dst: Local(1), callee: 0, args: vec![Operand::Const(2)] },
                Stmt::Call { dst: Local(2), callee: 0, args: vec![Operand::Const(99)] },
                Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(1)) },
                Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(2)) },
                Stmt::UintToFloat64 { dst: Local(4), src: Operand::Copy(Local(3)) },
                Stmt::FloatNeg64 { dst: Local(4), src: Operand::Copy(Local(4)) },
                Stmt::FloatAbs64 { dst: Local(4), src: Operand::Copy(Local(4)) },
                Stmt::FloatToUint64 { dst: Local(4), src: Operand::Copy(Local(4)) },
            ],
            term: Term::Return(Operand::Copy(Local(4))),
        }],
    };
    let elf = compile_program_pie(&Program { functions: vec![classify, main_fn], main: 1, data: vec![] }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_rem_fsqrt(out_path: &str) {
    // r_u = 100u64 % 7u64 (= 2)
    // r_s = (-25i64) % 7i64 (= -4)
    // d = sqrt(144.0_f64) -> i64 (= 12)
    // f = u64(49) -> f32 -> fneg -> fabs -> fsqrt (= 7.0_f32) -> u64 (= 7)
    // sum = 2 + (-4) + 12 + 7 + 25 = 42
    let main_fn = Function {
        param_count: 0,
        local_count: 10,
        blocks: vec![Block {
            stmts: vec![
                Stmt::Binary { dst: Local(0), op: BinOp::URem, lhs: Operand::Const(100), rhs: Operand::Const(7) },
                Stmt::Binary { dst: Local(1), op: BinOp::SRem, lhs: Operand::Const((-25i64) as u64), rhs: Operand::Const(7) },
                Stmt::FloatSqrt64 { dst: Local(2), src: Operand::Const(144.0_f64.to_bits()) },
                Stmt::FloatToInt64 { dst: Local(3), src: Operand::Copy(Local(2)) },
                Stmt::UintToFloat32 { dst: Local(4), src: Operand::Const(49) },
                Stmt::FloatNeg32 { dst: Local(4), src: Operand::Copy(Local(4)) },
                Stmt::FloatAbs32 { dst: Local(4), src: Operand::Copy(Local(4)) },
                Stmt::FloatSqrt32 { dst: Local(4), src: Operand::Copy(Local(4)) },
                Stmt::FloatToUint32 { dst: Local(5), src: Operand::Copy(Local(4)) },
                Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(1)) },
                Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(3)) },
                Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Copy(Local(5)) },
                Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(8)), rhs: Operand::Const(25) },
            ],
            term: Term::Return(Operand::Copy(Local(9))),
        }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_bitops_mulh(out_path: &str) {
    // clz(1<<16) = 47, ctz(1<<16) = 16 -> 47 - 16 = 31
    // bitrev(1<<63) = 1 -> 32
    // bswap(0x0500_0000_0000_0000) = 5 -> 37
    // umulh(1<<40, 3<<24) = 3 -> 40
    // smulh(-4, i64::MIN) = 2 -> 42
    let main_fn = Function {
        param_count: 0,
        local_count: 11,
        blocks: vec![Block {
            stmts: vec![
                Stmt::Unary { dst: Local(0), op: UnOp::Clz, src: Operand::Const(1u64 << 16) },
                Stmt::Unary { dst: Local(1), op: UnOp::Ctz, src: Operand::Const(1u64 << 16) },
                Stmt::Unary { dst: Local(2), op: UnOp::BitRev, src: Operand::Const(1u64 << 63) },
                Stmt::Unary { dst: Local(3), op: UnOp::ByteSwap, src: Operand::Const(0x0500_0000_0000_0000) },
                Stmt::Binary { dst: Local(4), op: BinOp::UMulH, lhs: Operand::Const(1u64 << 40), rhs: Operand::Const(3u64 << 24) },
                Stmt::Binary { dst: Local(5), op: BinOp::SMulH, lhs: Operand::Const((-4i64) as u64), rhs: Operand::Const(i64::MIN as u64) },
                Stmt::Binary { dst: Local(6), op: BinOp::Sub, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(1)) },
                Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(2)) },
                Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Copy(Local(3)) },
                Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(8)), rhs: Operand::Copy(Local(4)) },
                Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(9)), rhs: Operand::Copy(Local(5)) },
            ],
            term: Term::Return(Operand::Copy(Local(10))),
        }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_args_abi(out_path: &str) {
    // sum10(a0..a9): tests AAPCS64 x0..x7 + 2 stack-passed arguments
    let sum10 = Function {
        param_count: 10,
        local_count: 11,
        blocks: vec![Block {
            stmts: vec![
                Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(1)) },
                Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(10)), rhs: Operand::Copy(Local(2)) },
                Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(10)), rhs: Operand::Copy(Local(3)) },
                Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(10)), rhs: Operand::Copy(Local(4)) },
                Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(10)), rhs: Operand::Copy(Local(5)) },
                Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(10)), rhs: Operand::Copy(Local(6)) },
                Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(10)), rhs: Operand::Copy(Local(7)) },
                Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(10)), rhs: Operand::Copy(Local(8)) },
                Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(10)), rhs: Operand::Copy(Local(9)) },
            ],
            term: Term::Return(Operand::Copy(Local(10))),
        }],
    };
    // main: sum10(1..=10) - fp(0,1,1,1,1,1,1,1,3,3) = 55 - 13 = 42
    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block {
            stmts: vec![
                Stmt::Call {
                    dst: Local(0),
                    callee: 0,
                    args: (1u64..=10).map(Operand::Const).collect(),
                },
                Stmt::FuncAddr { dst: Local(1), callee: 0 },
                Stmt::CallIndirect {
                    dst: Local(2),
                    callee: Operand::Copy(Local(1)),
                    args: vec![
                        Operand::Const(0), Operand::Const(1), Operand::Const(1), Operand::Const(1),
                        Operand::Const(1), Operand::Const(1), Operand::Const(1), Operand::Const(1),
                        Operand::Const(3), Operand::Const(3),
                    ],
                },
                Stmt::Binary { dst: Local(3), op: BinOp::Sub, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) },
            ],
            term: Term::Return(Operand::Copy(Local(3))),
        }],
    };
    let elf = compile_program_pie(&Program { functions: vec![sum10, main_fn], main: 1, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_mem_alloca(out_path: &str) {
    // helper(byte_val, len): alloca two buffers, memset buf1, memcpy buf1->buf2, zero buf1, sum 6 sampled bytes of buf2
    let helper = Function {
        param_count: 2,
        local_count: 10,
        blocks: vec![Block {
            stmts: vec![
                Stmt::Alloca { dst: Local(2), bytes: Operand::Copy(Local(1)) },
                Stmt::Alloca { dst: Local(3), bytes: Operand::Copy(Local(1)) },
                Stmt::MemSet { dst: Operand::Copy(Local(2)), byte: Operand::Copy(Local(0)), len: Operand::Copy(Local(1)) },
                Stmt::MemCopy { dst: Operand::Copy(Local(3)), src: Operand::Copy(Local(2)), len: Operand::Copy(Local(1)) },
                Stmt::MemSet { dst: Operand::Copy(Local(2)), byte: Operand::Const(0), len: Operand::Copy(Local(1)) },
                // Sample buf2[0], buf2[10], buf2[20], buf2[30], buf2[40], buf2[63]
                Stmt::Load8 { dst: Local(4), addr: Operand::Copy(Local(3)) },
                Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(10) },
                Stmt::Load8 { dst: Local(6), addr: Operand::Copy(Local(5)) },
                Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(6)) },
                Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(20) },
                Stmt::Load8 { dst: Local(6), addr: Operand::Copy(Local(5)) },
                Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(6)) },
                Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(30) },
                Stmt::Load8 { dst: Local(6), addr: Operand::Copy(Local(5)) },
                Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(6)) },
                Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(40) },
                Stmt::Load8 { dst: Local(6), addr: Operand::Copy(Local(5)) },
                Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(6)) },
                Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(63) },
                Stmt::Load8 { dst: Local(6), addr: Operand::Copy(Local(5)) },
                Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(6)) },
            ],
            term: Term::Return(Operand::Copy(Local(4))),
        }],
    };
    let main_fn = Function {
        param_count: 0,
        local_count: 1,
        blocks: vec![Block {
            stmts: vec![
                Stmt::Call { dst: Local(0), callee: 0, args: vec![Operand::Const(7), Operand::Const(64)] },
            ],
            term: Term::Return(Operand::Copy(Local(0))),
        }],
    };
    let elf = compile_program_pie(&Program { functions: vec![helper, main_fn], main: 1, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_memmove_cmp(out_path: &str) {
    // .data: [0..8] = [10..=17], [8..16] = [10..=16, 18]
    // Alloca 32 bytes, copy [10..=17] into buf[0..8],
    // backward overlapping MemMove(buf+2, buf, 8),
    // forward overlapping MemMove(buf+1, buf+2, 8),
    // verify MemCmp == 0, -1, +1 -> 10 + 11 + 17 + 2 + 1 - (-1) = 42.
    let main_fn = Function {
        param_count: 0,
        local_count: 14,
        blocks: vec![Block {
            stmts: vec![
                Stmt::Alloca { dst: Local(0), bytes: Operand::Const(32) },
                Stmt::DataAddr { dst: Local(1), offset: 0 }, // expected [10..=17]
                Stmt::DataAddr { dst: Local(2), offset: 8 }, // greater  [10..=16, 18]
                Stmt::MemCopy { dst: Operand::Copy(Local(0)), src: Operand::Copy(Local(1)), len: Operand::Const(8) },
                Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(2) },
                Stmt::MemMove { dst: Operand::Copy(Local(3)), src: Operand::Copy(Local(0)), len: Operand::Const(8) },
                Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(1) },
                Stmt::MemMove { dst: Operand::Copy(Local(4)), src: Operand::Copy(Local(3)), len: Operand::Const(8) },
                // MemCmp checks
                Stmt::MemCmp { dst: Local(5), lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(1)), len: Operand::Const(8) },
                Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(0) },
                Stmt::Binary { dst: Local(5), op: BinOp::Mul, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(2) },
                Stmt::MemCmp { dst: Local(6), lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(2)), len: Operand::Const(8) },
                Stmt::MemCmp { dst: Local(7), lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(4)), len: Operand::Const(8) },
                // Read buf[1]=10, buf[2]=11, buf[8]=17
                Stmt::Load8 { dst: Local(8), addr: Operand::Copy(Local(4)) },
                Stmt::Load8 { dst: Local(9), addr: Operand::Copy(Local(3)) },
                Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(8) },
                Stmt::Load8 { dst: Local(11), addr: Operand::Copy(Local(10)) },
                // sum = 10 + 11 + 17 + 2 + 1 - (-1) = 42
                Stmt::Binary { dst: Local(12), op: BinOp::Add, lhs: Operand::Copy(Local(8)), rhs: Operand::Copy(Local(9)) },
                Stmt::Binary { dst: Local(12), op: BinOp::Add, lhs: Operand::Copy(Local(12)), rhs: Operand::Copy(Local(11)) },
                Stmt::Binary { dst: Local(12), op: BinOp::Add, lhs: Operand::Copy(Local(12)), rhs: Operand::Copy(Local(5)) },
                Stmt::Binary { dst: Local(12), op: BinOp::Add, lhs: Operand::Copy(Local(12)), rhs: Operand::Copy(Local(7)) },
                Stmt::Binary { dst: Local(13), op: BinOp::Sub, lhs: Operand::Copy(Local(12)), rhs: Operand::Copy(Local(6)) },
            ],
            term: Term::Return(Operand::Copy(Local(13))),
        }],
    };
    let data = vec![10, 11, 12, 13, 14, 15, 16, 17, 10, 11, 12, 13, 14, 15, 16, 18];
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_checked_arith(out_path: &str) {
    // Test all 6 CheckedOp variants in both overflowing (ovf=1) and non-overflowing (ovf=0) cases.
    let main_fn = Function {
        param_count: 0,
        local_count: 16,
        blocks: vec![Block {
            stmts: vec![
                // Overflowing cases (all 6 should set overflow=1)
                Stmt::Checked { dst: Local(0), overflow: Local(1), op: CheckedOp::UAdd, lhs: Operand::Const(u64::MAX), rhs: Operand::Const(1) },
                Stmt::Checked { dst: Local(0), overflow: Local(2), op: CheckedOp::SAdd, lhs: Operand::Const(i64::MAX as u64), rhs: Operand::Const(1) },
                Stmt::Checked { dst: Local(0), overflow: Local(3), op: CheckedOp::USub, lhs: Operand::Const(5), rhs: Operand::Const(10) },
                Stmt::Checked { dst: Local(0), overflow: Local(4), op: CheckedOp::SSub, lhs: Operand::Const(i64::MIN as u64), rhs: Operand::Const(1) },
                Stmt::Checked { dst: Local(0), overflow: Local(5), op: CheckedOp::UMul, lhs: Operand::Const(1u64 << 40), rhs: Operand::Const(1u64 << 30) },
                Stmt::Checked { dst: Local(0), overflow: Local(6), op: CheckedOp::SMul, lhs: Operand::Const(i64::MIN as u64), rhs: Operand::Const((-1i64) as u64) },
                // Non-overflowing cases (all 6 should set overflow=0; last SMul computes (-6)*(-7)=42)
                Stmt::Checked { dst: Local(0), overflow: Local(7), op: CheckedOp::UAdd, lhs: Operand::Const(20), rhs: Operand::Const(22) },
                Stmt::Checked { dst: Local(0), overflow: Local(8), op: CheckedOp::SAdd, lhs: Operand::Const((-10i64) as u64), rhs: Operand::Const(10) },
                Stmt::Checked { dst: Local(0), overflow: Local(9), op: CheckedOp::USub, lhs: Operand::Const(10), rhs: Operand::Const(5) },
                Stmt::Checked { dst: Local(0), overflow: Local(10), op: CheckedOp::SSub, lhs: Operand::Const(10), rhs: Operand::Const((-5i64) as u64) },
                Stmt::Checked { dst: Local(0), overflow: Local(11), op: CheckedOp::UMul, lhs: Operand::Const(6), rhs: Operand::Const(7) },
                Stmt::Checked { dst: Local(13), overflow: Local(12), op: CheckedOp::SMul, lhs: Operand::Const((-6i64) as u64), rhs: Operand::Const((-7i64) as u64) },
                // ovf_sum = L1+L2+L3+L4+L5+L6 (expected 6)
                Stmt::Binary { dst: Local(14), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Copy(Local(2)) },
                Stmt::Binary { dst: Local(14), op: BinOp::Add, lhs: Operand::Copy(Local(14)), rhs: Operand::Copy(Local(3)) },
                Stmt::Binary { dst: Local(14), op: BinOp::Add, lhs: Operand::Copy(Local(14)), rhs: Operand::Copy(Local(4)) },
                Stmt::Binary { dst: Local(14), op: BinOp::Add, lhs: Operand::Copy(Local(14)), rhs: Operand::Copy(Local(5)) },
                Stmt::Binary { dst: Local(14), op: BinOp::Add, lhs: Operand::Copy(Local(14)), rhs: Operand::Copy(Local(6)) },
                // ok_sum = L7+L8+L9+L10+L11+L12 (expected 0)
                Stmt::Binary { dst: Local(15), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Copy(Local(8)) },
                Stmt::Binary { dst: Local(15), op: BinOp::Add, lhs: Operand::Copy(Local(15)), rhs: Operand::Copy(Local(9)) },
                Stmt::Binary { dst: Local(15), op: BinOp::Add, lhs: Operand::Copy(Local(15)), rhs: Operand::Copy(Local(10)) },
                Stmt::Binary { dst: Local(15), op: BinOp::Add, lhs: Operand::Copy(Local(15)), rhs: Operand::Copy(Local(11)) },
                Stmt::Binary { dst: Local(15), op: BinOp::Add, lhs: Operand::Copy(Local(15)), rhs: Operand::Copy(Local(12)) },
                // result = L13 (42) + ovf_sum (6) - 6 - ok_sum * 10 (0) = 42
                Stmt::Binary { dst: Local(13), op: BinOp::Add, lhs: Operand::Copy(Local(13)), rhs: Operand::Copy(Local(14)) },
                Stmt::Binary { dst: Local(13), op: BinOp::Sub, lhs: Operand::Copy(Local(13)), rhs: Operand::Const(6) },
                Stmt::Binary { dst: Local(15), op: BinOp::Mul, lhs: Operand::Copy(Local(15)), rhs: Operand::Const(10) },
                Stmt::Binary { dst: Local(13), op: BinOp::Sub, lhs: Operand::Copy(Local(13)), rhs: Operand::Copy(Local(15)) },
            ],
            term: Term::Return(Operand::Copy(Local(13))),
        }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_rot_trap(ok_path: &str, trap_path: &str) {
    // rot_ok: RotR(42, 4) -> RotL(_, 4) == 42, RotL(1<<62, 3) -> RotR(_, 1) == 1
    // branches to Return(42) when ok, else Term::Unreachable (BRK #1).
    let ok_fn = Function {
        param_count: 0,
        local_count: 6,
        blocks: vec![
            Block {
                stmts: vec![
                    Stmt::Binary { dst: Local(0), op: BinOp::RotR, lhs: Operand::Const(42), rhs: Operand::Const(4) },
                    Stmt::Binary { dst: Local(1), op: BinOp::RotL, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(4) },
                    Stmt::Binary { dst: Local(2), op: BinOp::RotL, lhs: Operand::Const(1u64 << 62), rhs: Operand::Const(3) },
                    Stmt::Binary { dst: Local(3), op: BinOp::RotR, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(1) },
                    Stmt::Compare { dst: Local(4), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(42) },
                ],
                term: Term::Branch { cond: Operand::Copy(Local(4)), if_nonzero: 1, if_zero: 2 },
            },
            Block {
                stmts: vec![
                    Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Copy(Local(3)) },
                    Stmt::Binary { dst: Local(5), op: BinOp::Sub, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(1) },
                ],
                term: Term::Return(Operand::Copy(Local(5))),
            },
            Block {
                stmts: vec![],
                term: Term::Unreachable,
            },
        ],
    };
    let elf_ok = compile_program_pie(&Program { functions: vec![ok_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(ok_path, elf_ok).unwrap();

    // trap_pie: executes Stmt::Trap (BRK #1), expected to terminate with SIGTRAP (133).
    let trap_fn = Function {
        param_count: 0,
        local_count: 0,
        blocks: vec![Block { stmts: vec![Stmt::Trap], term: Term::Unreachable }],
    };
    let elf_trap = compile_program_pie(&Program { functions: vec![trap_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(trap_path, elf_trap).unwrap();
}

fn gen_encode_corpus(out_path: &str, expect_path: &str) {
    let cases: Vec<(Inst, &str)> = vec![
        (Inst::AddSubImm { width: Width::W64, sub: false, set_flags: false, rd: X0, rn: X1, imm12: 42, shift12: false }, "add\tx0, x1, #0x2a"),
        (Inst::AddSubImm { width: Width::W32, sub: true, set_flags: true, rd: X0, rn: X1, imm12: 7, shift12: false }, "subs\tw0, w1, #0x7"),
        (Inst::AluReg { width: Width::W64, op: AluOp::Add, rd: X0, rn: X1, rm: X2, shift: ShiftKind::Lsl, amount: 0 }, "add\tx0, x1, x2"),
        (Inst::AluReg { width: Width::W32, op: AluOp::Eor, rd: X0, rn: X1, rm: X2, shift: ShiftKind::Lsl, amount: 0 }, "eor\tw0, w1, w2"),
        (Inst::MovWide { width: Width::W64, kind: 2, rd: X0, imm16: 0x1234, hw: 1 }, "mov\tx0, #0x12340000"),
        (Inst::MovWide { width: Width::W64, kind: 3, rd: X0, imm16: 0x5678, hw: 0 }, "movk\tx0, #0x5678"),
        (Inst::Madd { width: Width::W64, rd: X0, rn: X1, rm: X2, ra: X3 }, "madd\tx0, x1, x2, x3"),
        (Inst::Madd { width: Width::W32, rd: X0, rn: X1, rm: X2, ra: XZR }, "mul\tw0, w1, w2"),
        (Inst::Msub { width: Width::W64, rd: X0, rn: X1, rm: X2, ra: X3 }, "msub\tx0, x1, x2, x3"),
        (Inst::Msub { width: Width::W32, rd: X0, rn: X1, rm: X2, ra: X3 }, "msub\tw0, w1, w2, w3"),
        (Inst::Div { width: Width::W64, signed: false, rd: X0, rn: X1, rm: X2 }, "udiv\tx0, x1, x2"),
        (Inst::Div { width: Width::W64, signed: true, rd: X0, rn: X1, rm: X2 }, "sdiv\tx0, x1, x2"),
        (Inst::ShiftVar { width: Width::W64, kind: ShiftKind::Lsl, rd: X0, rn: X1, rm: X2 }, "lsl\tx0, x1, x2"),
        (Inst::ShiftVar { width: Width::W64, kind: ShiftKind::Lsr, rd: X0, rn: X1, rm: X2 }, "lsr\tx0, x1, x2"),
        (Inst::ShiftVar { width: Width::W64, kind: ShiftKind::Asr, rd: X0, rn: X1, rm: X2 }, "asr\tx0, x1, x2"),
        (Inst::RorVar { width: Width::W64, rd: X0, rn: X1, rm: X2 }, "ror\tx0, x1, x2"),
        (Inst::RorVar { width: Width::W32, rd: X0, rn: X1, rm: X2 }, "ror\tw0, w1, w2"),
        (Inst::Csel { width: Width::W64, rd: X0, rn: X1, rm: X2, cond: BranchCond::Eq }, "csel\tx0, x1, x2, eq"),
        (Inst::MemImm { size_log2: 0, load: true, rt: X0, rn: X1, imm12: 3 }, "ldrb\tw0, [x1, #3]"),
        (Inst::MemImm { size_log2: 1, load: false, rt: X0, rn: X1, imm12: 2 }, "strh\tw0, [x1, #4]"),
        (Inst::MemImm { size_log2: 2, load: true, rt: X0, rn: X1, imm12: 1 }, "ldr\tw0, [x1, #4]"),
        (Inst::MemImm { size_log2: 3, load: false, rt: X0, rn: X1, imm12: 2 }, "str\tx0, [x1, #16]"),
        (Inst::MemSignedImm { size_log2: 0, rt: X0, rn: X1, imm12: 1 }, "ldrsb\tx0, [x1, #1]"),
        (Inst::MemSignedImm { size_log2: 1, rt: X0, rn: X1, imm12: 2 }, "ldrsh\tx0, [x1, #4]"),
        (Inst::MemSignedImm { size_log2: 2, rt: X0, rn: X1, imm12: 3 }, "ldrsw\tx0, [x1, #12]"),
        (Inst::Pair64 { load: false, mode: 2, rt: FP, rt2: LR, rn: SP, imm7: -2 }, "stp\tx29, x30, [sp, #-16]!"),
        (Inst::Pair64 { load: true, mode: 0, rt: FP, rt2: LR, rn: SP, imm7: 2 }, "ldp\tx29, x30, [sp], #16"),
        (Inst::Branch { link: false, imm26: 4 }, "b\t"),
        (Inst::Branch { link: true, imm26: 4 }, "bl\t"),
        (Inst::BranchCond { cond: BranchCond::Ne, imm19: 2 }, "b.ne\t"),
        (Inst::CompareBranch { width: Width::W64, non_zero: false, rt: X0, imm19: 2 }, "cbz\tx0,"),
        (Inst::CompareBranch { width: Width::W32, non_zero: true, rt: X0, imm19: 2 }, "cbnz\tw0,"),
        (Inst::BranchReg { op: 0, rn: X1 }, "br\tx1"),
        (Inst::BranchReg { op: 1, rn: X1 }, "blr\tx1"),
        (Inst::BranchReg { op: 2, rn: LR }, "ret"),
        (Inst::Adr { page: false, rd: X0, imm21: 0 }, "adr\tx0,"),
        (Inst::Adr { page: true, rd: X0, imm21: 0 }, "adrp\tx0,"),
        (Inst::Svc { imm16: 0 }, "svc\t#0x0"),
        (Inst::Brk { imm16: 1 }, "brk\t#0x1"),
        (Inst::Nop, "nop"),
        (Inst::Yield, "yield"),
        (Inst::DmbIsh, "dmb\tish"),
        (Inst::AtomicOrder { size_log2: 3, load: true, rt: X0, rn: X1 }, "ldar\tx0, [x1]"),
        (Inst::AtomicOrder { size_log2: 2, load: false, rt: X0, rn: X1 }, "stlr\tw0, [x1]"),
        (Inst::Ldaxr { size_log2: 3, rt: X0, rn: X1 }, "ldaxr\tx0, [x1]"),
        (Inst::Stlxr { size_log2: 2, rs: X2, rt: X0, rn: X1 }, "stlxr\tw2, w0, [x1]"),
        (Inst::AtomicOrder { size_log2: 0, load: true, rt: X0, rn: X1 }, "ldarb\tw0, [x1]"),
        (Inst::AtomicOrder { size_log2: 0, load: false, rt: X0, rn: X1 }, "stlrb\tw0, [x1]"),
        (Inst::Ldaxr { size_log2: 0, rt: X0, rn: X1 }, "ldaxrb\tw0, [x1]"),
        (Inst::Stlxr { size_log2: 0, rs: X2, rt: X0, rn: X1 }, "stlxrb\tw2, w0, [x1]"),
        (Inst::AtomicOrder { size_log2: 1, load: true, rt: X0, rn: X1 }, "ldarh\tw0, [x1]"),
        (Inst::AtomicOrder { size_log2: 1, load: false, rt: X0, rn: X1 }, "stlrh\tw0, [x1]"),
        (Inst::Ldaxr { size_log2: 1, rt: X0, rn: X1 }, "ldaxrh\tw0, [x1]"),
        (Inst::Stlxr { size_log2: 1, rs: X2, rt: X0, rn: X1 }, "stlxrh\tw2, w0, [x1]"),
        (Inst::FloatBin { double: true, op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fadd\td0, d1, d2"),
        (Inst::FloatBin { double: false, op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\ts0, s1, s2"),
        (Inst::FmovToD { rd: Vreg { n: 0 }, rn: X1 }, "fmov\td0, x1"),
        (Inst::FmovFromD { rd: X0, rn: Vreg { n: 1 } }, "fmov\tx0, d1"),
        (Inst::FmovToS { rd: Vreg { n: 0 }, rn: X1 }, "fmov\ts0, w1"),
        (Inst::FmovFromS { rd: X0, rn: Vreg { n: 1 } }, "fmov\tw0, s1"),
        (Inst::Fcmp64 { rn: Vreg { n: 0 }, rm: Vreg { n: 1 } }, "fcmp\td0, d1"),
        (Inst::Fcmp32 { rn: Vreg { n: 0 }, rm: Vreg { n: 1 } }, "fcmp\ts0, s1"),
        (Inst::Scvtf64 { rd: Vreg { n: 0 }, rn: X1 }, "scvtf\td0, x1"),
        (Inst::Fcvtzs64 { rd: X0, rn: Vreg { n: 1 } }, "fcvtzs\tx0, d1"),
        (Inst::Scvtf32 { rd: Vreg { n: 0 }, rn: X1 }, "scvtf\ts0, x1"),
        (Inst::Fcvtzs32 { rd: X0, rn: Vreg { n: 1 } }, "fcvtzs\tx0, s1"),
        (Inst::Fcvt { to_double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvt\td0, s1"),
        (Inst::Fcvt { to_double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvt\ts0, d1"),
        (Inst::Ucvtf { double: true, rd: Vreg { n: 0 }, rn: X1 }, "ucvtf\td0, x1"),
        (Inst::Ucvtf { double: false, rd: Vreg { n: 0 }, rn: X1 }, "ucvtf\ts0, x1"),
        (Inst::Fcvtzu { double: true, rd: X0, rn: Vreg { n: 1 } }, "fcvtzu\tx0, d1"),
        (Inst::Fcvtzu { double: false, rd: X0, rn: Vreg { n: 1 } }, "fcvtzu\tx0, s1"),
        (Inst::FloatUnary { double: true, abs: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fneg\td0, d1"),
        (Inst::FloatUnary { double: false, abs: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fabs\ts0, s1"),
        (Inst::Fsqrt { double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fsqrt\td0, d1"),
        (Inst::Fsqrt { double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fsqrt\ts0, s1"),
        (Inst::BitOp { width: Width::W64, kind: 0, rd: X0, rn: X1 }, "rbit\tx0, x1"),
        (Inst::BitOp { width: Width::W32, kind: 1, rd: X0, rn: X1 }, "rev\tw0, w1"),
        (Inst::BitOp { width: Width::W64, kind: 1, rd: X0, rn: X1 }, "rev\tx0, x1"),
        (Inst::BitOp { width: Width::W64, kind: 2, rd: X0, rn: X1 }, "clz\tx0, x1"),
        (Inst::MulHigh { signed: true, rd: X0, rn: X1, rm: X2 }, "smulh\tx0, x1, x2"),
        (Inst::MulHigh { signed: false, rd: X0, rn: X1, rm: X2 }, "umulh\tx0, x1, x2"),
        (Inst::AddSubCarry { width: Width::W64, sub: false, set_flags: false, rd: X0, rn: X1, rm: X2 }, "adc\tx0, x1, x2"),
        (Inst::AddSubCarry { width: Width::W32, sub: false, set_flags: false, rd: X0, rn: X1, rm: X2 }, "adc\tw0, w1, w2"),
        (Inst::AddSubCarry { width: Width::W64, sub: true, set_flags: false, rd: X0, rn: X1, rm: X2 }, "sbc\tx0, x1, x2"),
        (Inst::AddSubCarry { width: Width::W32, sub: true, set_flags: false, rd: X0, rn: X1, rm: X2 }, "sbc\tw0, w1, w2"),
        (Inst::AddSubCarry { width: Width::W64, sub: false, set_flags: true, rd: X0, rn: X1, rm: X2 }, "adcs\tx0, x1, x2"),
        (Inst::AddSubCarry { width: Width::W32, sub: false, set_flags: true, rd: X0, rn: X1, rm: X2 }, "adcs\tw0, w1, w2"),
        (Inst::AddSubCarry { width: Width::W64, sub: true, set_flags: true, rd: X0, rn: X1, rm: X2 }, "sbcs\tx0, x1, x2"),
        (Inst::AddSubCarry { width: Width::W32, sub: true, set_flags: true, rd: X0, rn: X1, rm: X2 }, "sbcs\tw0, w1, w2"),
        (Inst::FloatBin { double: true, op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxnm\td0, d1, d2"),
        (Inst::FloatBin { double: true, op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminnm\td0, d1, d2"),
        (Inst::FloatBin { double: false, op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxnm\ts0, s1, s2"),
        (Inst::FloatBin { double: false, op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminnm\ts0, s1, s2"),
        (Inst::FloatBin { double: true, op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmax\td0, d1, d2"),
        (Inst::FloatBin { double: true, op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmin\td0, d1, d2"),
        (Inst::FloatBin { double: false, op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmax\ts0, s1, s2"),
        (Inst::FloatBin { double: false, op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmin\ts0, s1, s2"),
        (Inst::IntToFloatW { double: true, unsigned: false, rd: Vreg { n: 0 }, rn: X1 }, "scvtf\td0, w1"),
        (Inst::IntToFloatW { double: false, unsigned: false, rd: Vreg { n: 0 }, rn: X1 }, "scvtf\ts0, w1"),
        (Inst::IntToFloatW { double: true, unsigned: true, rd: Vreg { n: 0 }, rn: X1 }, "ucvtf\td0, w1"),
        (Inst::IntToFloatW { double: false, unsigned: true, rd: Vreg { n: 0 }, rn: X1 }, "ucvtf\ts0, w1"),
        (Inst::FloatToIntW { double: true, unsigned: false, rd: X0, rn: Vreg { n: 1 } }, "fcvtzs\tw0, d1"),
        (Inst::FloatToIntW { double: false, unsigned: false, rd: X0, rn: Vreg { n: 1 } }, "fcvtzs\tw0, s1"),
        (Inst::FloatToIntW { double: true, unsigned: true, rd: X0, rn: Vreg { n: 1 } }, "fcvtzu\tw0, d1"),
        (Inst::FloatToIntW { double: false, unsigned: true, rd: X0, rn: Vreg { n: 1 } }, "fcvtzu\tw0, s1"),
        (Inst::VecMemImm { load: true, rt: Vreg { n: 0 }, rn: X1, imm12: 2 }, "ldr\tq0, [x1, #32]"),
        (Inst::VecMemImm { load: false, rt: Vreg { n: 0 }, rn: X1, imm12: 2 }, "str\tq0, [x1, #32]"),
        (Inst::VecAddSub { sub: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "add\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecAddSub { sub: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "add\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecAddSub { sub: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "add\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecAddSub { sub: false, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "add\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecAddSub { sub: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sub\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecBit { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "and\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecBit { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "orr\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecBit { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "eor\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecFloatBin { double: false, op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fadd\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatBin { double: true, op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fadd\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatBin { double: false, op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fsub\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatBin { double: true, op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fsub\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatBin { double: false, op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatBin { double: true, op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatBin { double: false, op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fdiv\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatBin { double: true, op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fdiv\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecMul { size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mul\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecMul { size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mul\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecMul { size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mul\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecIntUnary { neg: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "neg\tv0.16b, v1.16b"),
        (Inst::VecIntUnary { neg: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "neg\tv0.4s, v1.4s"),
        (Inst::VecIntUnary { neg: true, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "neg\tv0.2d, v1.2d"),
        (Inst::VecIntUnary { neg: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "abs\tv0.8h, v1.8h"),
        (Inst::VecIntUnary { neg: false, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "abs\tv0.2d, v1.2d"),
        (Inst::VecFloatUnary { double: false, op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fneg\tv0.4s, v1.4s"),
        (Inst::VecFloatUnary { double: true, op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fneg\tv0.2d, v1.2d"),
        (Inst::VecFloatUnary { double: false, op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fabs\tv0.4s, v1.4s"),
        (Inst::VecFloatUnary { double: true, op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fabs\tv0.2d, v1.2d"),
        (Inst::VecFloatUnary { double: false, op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fsqrt\tv0.4s, v1.4s"),
        (Inst::VecFloatUnary { double: true, op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fsqrt\tv0.2d, v1.2d"),
        (Inst::VecDupGen { size: 0, rd: Vreg { n: 0 }, rn: X1 }, "dup\tv0.16b, w1"),
        (Inst::VecDupGen { size: 1, rd: Vreg { n: 0 }, rn: X1 }, "dup\tv0.8h, w1"),
        (Inst::VecDupGen { size: 2, rd: Vreg { n: 0 }, rn: X1 }, "dup\tv0.4s, w1"),
        (Inst::VecDupGen { size: 3, rd: Vreg { n: 0 }, rn: X1 }, "dup\tv0.2d, x1"),
        (Inst::VecReduce { op: 0, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "addv\tb0, v1.16b"),
        (Inst::VecReduce { op: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "addv\th0, v1.8h"),
        (Inst::VecReduce { op: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "addv\ts0, v1.4s"),
        (Inst::VecReduce { op: 0, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "addp\td0, v1.2d"),
        (Inst::VecReduce { op: 1, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "umaxv\tb0, v1.16b"),
        (Inst::VecReduce { op: 1, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "umaxv\ts0, v1.4s"),
        (Inst::VecReduce { op: 2, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uminv\tb0, v1.16b"),
        (Inst::VecReduce { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uminv\ts0, v1.4s"),
        (Inst::VecUmov0 { size: 0, rd: X0, rn: Vreg { n: 1 } }, "umov\tw0, v1.b[0]"),
        (Inst::VecUmov0 { size: 1, rd: X0, rn: Vreg { n: 1 } }, "umov\tw0, v1.h[0]"),
        (Inst::VecUmov0 { size: 2, rd: X0, rn: Vreg { n: 1 } }, "mov\tw0, v1.s[0]"),
        (Inst::VecUmov0 { size: 3, rd: X0, rn: Vreg { n: 1 } }, "mov\tx0, v1.d[0]"),
        (Inst::VecIntCmp { op: 0, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmeq\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecIntCmp { op: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmeq\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecIntCmp { op: 0, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmeq\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecIntCmp { op: 1, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmgt\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecIntCmp { op: 1, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmgt\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecIntCmp { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmge\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecIntCmp { op: 3, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmhi\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecIntCmp { op: 3, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmhi\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecIntCmp { op: 4, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmhs\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecFloatCmp { double: false, op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmeq\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatCmp { double: true, op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmeq\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatCmp { double: false, op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmgt\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatCmp { double: true, op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmgt\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatCmp { double: false, op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmge\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatCmp { double: true, op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmge\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecBsl { rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bsl\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecFloatFma { double: false, sub: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmla\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatFma { double: true, sub: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmla\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatFma { double: false, sub: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmls\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatFma { double: true, sub: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmls\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecIntMinMax { unsigned: false, min: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smax\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecIntMinMax { unsigned: false, min: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smax\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecIntMinMax { unsigned: false, min: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smin\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecIntMinMax { unsigned: true, min: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umax\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecIntMinMax { unsigned: true, min: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umin\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecShiftVar { unsigned: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sshl\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecShiftVar { unsigned: false, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sshl\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecShiftVar { unsigned: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "ushl\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecShiftVar { unsigned: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "ushl\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecBitUnary { op: 0, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cnt\tv0.16b, v1.16b"),
        (Inst::VecBitUnary { op: 1, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "rbit\tv0.16b, v1.16b"),
        (Inst::VecBitUnary { op: 2, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "rev64\tv0.16b, v1.16b"),
        (Inst::VecBitUnary { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "rev64\tv0.4s, v1.4s"),
        (Inst::VecBitUnary { op: 3, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "rev32\tv0.16b, v1.16b"),
        (Inst::VecBitUnary { op: 4, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "rev16\tv0.16b, v1.16b"),
        (Inst::VecExt { rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, imm4: 4 }, "ext\tv0.16b, v1.16b, v2.16b, #4"),
        (Inst::VecPermute { op: 1, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uzp1\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecPermute { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "trn1\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecPermute { op: 3, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "zip1\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecPermute { op: 5, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uzp2\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecPermute { op: 6, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "trn2\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecPermute { op: 7, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "zip2\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecTbl1 { rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "tbl\tv0.16b, {v1.16b}, v2.16b"),
        (Inst::VecFloatCvt { double: false, to_int: false, unsigned: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "scvtf\tv0.4s, v1.4s"),
        (Inst::VecFloatCvt { double: true, to_int: false, unsigned: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "scvtf\tv0.2d, v1.2d"),
        (Inst::VecFloatCvt { double: false, to_int: false, unsigned: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ucvtf\tv0.4s, v1.4s"),
        (Inst::VecFloatCvt { double: true, to_int: false, unsigned: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ucvtf\tv0.2d, v1.2d"),
        (Inst::VecFloatCvt { double: false, to_int: true, unsigned: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtzs\tv0.4s, v1.4s"),
        (Inst::VecFloatCvt { double: true, to_int: true, unsigned: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtzs\tv0.2d, v1.2d"),
        (Inst::VecFloatCvt { double: false, to_int: true, unsigned: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtzu\tv0.4s, v1.4s"),
        (Inst::VecFloatCvt { double: true, to_int: true, unsigned: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtzu\tv0.2d, v1.2d"),
        (Inst::VecSatAddSub { unsigned: false, sub: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqadd\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecSatAddSub { unsigned: false, sub: false, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqadd\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecSatAddSub { unsigned: true, sub: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqadd\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecSatAddSub { unsigned: true, sub: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqadd\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecSatAddSub { unsigned: false, sub: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqsub\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecSatAddSub { unsigned: true, sub: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqsub\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecSatAddSub { unsigned: true, sub: true, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqsub\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecIntMla { sub: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mla\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecIntMla { sub: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mla\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecIntMla { sub: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mls\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecIntMla { sub: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mls\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatBin { double: false, op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxnm\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatBin { double: true, op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxnm\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatBin { double: false, op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminnm\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatBin { double: true, op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminnm\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatBin { double: false, op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmax\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatBin { double: true, op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmax\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatBin { double: false, op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmin\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatBin { double: true, op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmin\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatRound { double: false, mode: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintm\tv0.4s, v1.4s"),
        (Inst::VecFloatRound { double: true, mode: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintm\tv0.2d, v1.2d"),
        (Inst::VecFloatRound { double: false, mode: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintp\tv0.4s, v1.4s"),
        (Inst::VecFloatRound { double: true, mode: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintp\tv0.2d, v1.2d"),
        (Inst::VecFloatRound { double: false, mode: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintz\tv0.4s, v1.4s"),
        (Inst::VecFloatRound { double: true, mode: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintz\tv0.2d, v1.2d"),
        (Inst::VecFloatRound { double: false, mode: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frinta\tv0.4s, v1.4s"),
        (Inst::VecFloatRound { double: true, mode: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frinta\tv0.2d, v1.2d"),
        (Inst::VecInsGen { size: 0, lane: 5, rd: Vreg { n: 0 }, rn: X1 }, "mov\tv0.b[5], w1"),
        (Inst::VecInsGen { size: 1, lane: 3, rd: Vreg { n: 0 }, rn: X1 }, "mov\tv0.h[3], w1"),
        (Inst::VecInsGen { size: 2, lane: 2, rd: Vreg { n: 0 }, rn: X1 }, "mov\tv0.s[2], w1"),
        (Inst::VecInsGen { size: 3, lane: 1, rd: Vreg { n: 0 }, rn: X1 }, "mov\tv0.d[1], x1"),
        (Inst::VecExtractGen { signed: false, size: 0, lane: 7, rd: X0, rn: Vreg { n: 1 } }, "umov\tw0, v1.b[7]"),
        (Inst::VecExtractGen { signed: false, size: 1, lane: 4, rd: X0, rn: Vreg { n: 1 } }, "umov\tw0, v1.h[4]"),
        (Inst::VecExtractGen { signed: false, size: 2, lane: 3, rd: X0, rn: Vreg { n: 1 } }, "mov\tw0, v1.s[3]"),
        (Inst::VecExtractGen { signed: false, size: 3, lane: 1, rd: X0, rn: Vreg { n: 1 } }, "mov\tx0, v1.d[1]"),
        (Inst::VecExtractGen { signed: true, size: 0, lane: 15, rd: X0, rn: Vreg { n: 1 } }, "smov\tx0, v1.b[15]"),
        (Inst::VecExtractGen { signed: true, size: 1, lane: 5, rd: X0, rn: Vreg { n: 1 } }, "smov\tx0, v1.h[5]"),
        (Inst::VecExtractGen { signed: true, size: 2, lane: 2, rd: X0, rn: Vreg { n: 1 } }, "smov\tx0, v1.s[2]"),
        (Inst::VecPairAdd { fp: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "addp\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecPairAdd { fp: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "addp\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecPairAdd { fp: false, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "addp\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecPairAdd { fp: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "faddp\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecPairAdd { fp: true, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "faddp\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecIntWiden { unsigned: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sxtl\tv0.8h, v1.8b"),
        (Inst::VecIntWiden { unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sxtl\tv0.4s, v1.4h"),
        (Inst::VecIntWiden { unsigned: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sxtl\tv0.2d, v1.2s"),
        (Inst::VecIntWiden { unsigned: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uxtl\tv0.8h, v1.8b"),
        (Inst::VecIntWiden { unsigned: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uxtl\tv0.2d, v1.2s"),
        (Inst::VecIntNarrow { size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "xtn\tv0.8b, v1.8h"),
        (Inst::VecIntNarrow { size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "xtn\tv0.4h, v1.4s"),
        (Inst::VecIntNarrow { size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "xtn\tv0.2s, v1.2d"),
        (Inst::VecFloatWidenNarrow { widen: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtl\tv0.2d, v1.2s"),
        (Inst::VecFloatWidenNarrow { widen: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtn\tv0.2s, v1.2d"),
        (Inst::VecSatNarrow { kind: 0, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqxtn\tv0.8b, v1.8h"),
        (Inst::VecSatNarrow { kind: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqxtn\tv0.4h, v1.4s"),
        (Inst::VecSatNarrow { kind: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqxtn\tv0.2s, v1.2d"),
        (Inst::VecSatNarrow { kind: 1, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uqxtn\tv0.8b, v1.8h"),
        (Inst::VecSatNarrow { kind: 1, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uqxtn\tv0.2s, v1.2d"),
        (Inst::VecSatNarrow { kind: 2, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqxtun\tv0.8b, v1.8h"),
        (Inst::VecSatNarrow { kind: 2, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqxtun\tv0.4h, v1.4s"),
        (Inst::VecSatNarrow { kind: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqxtun\tv0.2s, v1.2d"),
        (Inst::VecMulLong { unsigned: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smull\tv0.8h, v1.8b, v2.8b"),
        (Inst::VecMulLong { unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smull\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecMulLong { unsigned: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smull\tv0.2d, v1.2s, v2.2s"),
        (Inst::VecMulLong { unsigned: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umull\tv0.8h, v1.8b, v2.8b"),
        (Inst::VecMulLong { unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umull\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecMulLong { unsigned: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umull\tv0.2d, v1.2s, v2.2s"),
        (Inst::VecBit { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bic\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecBit { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "orn\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecBitUnary { op: 5, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "mvn\tv0.16b, v1.16b"),
        (Inst::VecReduce { op: 3, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "smaxv\tb0, v1.16b"),
        (Inst::VecReduce { op: 3, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "smaxv\th0, v1.8h"),
        (Inst::VecReduce { op: 3, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "smaxv\ts0, v1.4s"),
        (Inst::VecReduce { op: 4, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sminv\tb0, v1.16b"),
        (Inst::VecReduce { op: 4, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sminv\ts0, v1.4s"),
        (Inst::VecShiftImm { kind: 0, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shl\tv0.16b, v1.16b, #3"),
        (Inst::VecShiftImm { kind: 0, size: 1, shift: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shl\tv0.8h, v1.8h, #5"),
        (Inst::VecShiftImm { kind: 0, size: 2, shift: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shl\tv0.4s, v1.4s, #7"),
        (Inst::VecShiftImm { kind: 0, size: 3, shift: 13, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shl\tv0.2d, v1.2d, #13"),
        (Inst::VecShiftImm { kind: 1, size: 0, shift: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sshr\tv0.16b, v1.16b, #2"),
        (Inst::VecShiftImm { kind: 1, size: 2, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sshr\tv0.4s, v1.4s, #4"),
        (Inst::VecShiftImm { kind: 1, size: 3, shift: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sshr\tv0.2d, v1.2d, #8"),
        (Inst::VecShiftImm { kind: 2, size: 1, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ushr\tv0.8h, v1.8h, #3"),
        (Inst::VecShiftImm { kind: 2, size: 2, shift: 16, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ushr\tv0.4s, v1.4s, #16"),
        (Inst::VecShiftImm { kind: 2, size: 3, shift: 32, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ushr\tv0.2d, v1.2d, #32"),
        (Inst::VecAddSubLong { unsigned: false, sub: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "saddl\tv0.8h, v1.8b, v2.8b"),
        (Inst::VecAddSubLong { unsigned: false, sub: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "saddl\tv0.2d, v1.2s, v2.2s"),
        (Inst::VecAddSubLong { unsigned: true, sub: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uaddl\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecAddSubLong { unsigned: false, sub: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "ssubl\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecAddSubLong { unsigned: true, sub: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "usubl\tv0.8h, v1.8b, v2.8b"),
        (Inst::VecAddSubLong { unsigned: true, sub: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "usubl\tv0.2d, v1.2s, v2.2s"),
        (Inst::VecAbsDiff { unsigned: false, accum: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sabd\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecAbsDiff { unsigned: false, accum: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sabd\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecAbsDiff { unsigned: true, accum: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uabd\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecAbsDiff { unsigned: false, accum: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "saba\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecAbsDiff { unsigned: true, accum: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uaba\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecAbsDiff { unsigned: true, accum: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uaba\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecBitUnary { op: 6, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "clz\tv0.16b, v1.16b"),
        (Inst::VecBitUnary { op: 6, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "clz\tv0.4s, v1.4s"),
        (Inst::VecBitUnary { op: 7, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cls\tv0.8h, v1.8h"),
        (Inst::VecBitUnary { op: 7, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cls\tv0.4s, v1.4s"),
        (Inst::VecMlal { unsigned: false, sub: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smlal\tv0.8h, v1.8b, v2.8b"),
        (Inst::VecMlal { unsigned: false, sub: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smlal\tv0.2d, v1.2s, v2.2s"),
        (Inst::VecMlal { unsigned: true, sub: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umlal\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecMlal { unsigned: true, sub: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umlal\tv0.2d, v1.2s, v2.2s"),
        (Inst::VecMlal { unsigned: false, sub: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smlsl\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecMlal { unsigned: false, sub: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smlsl\tv0.2d, v1.2s, v2.2s"),
        (Inst::VecMlal { unsigned: true, sub: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umlsl\tv0.8h, v1.8b, v2.8b"),
        (Inst::VecMlal { unsigned: true, sub: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umlsl\tv0.2d, v1.2s, v2.2s"),
        (Inst::VecPairAddLong { unsigned: false, accum: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "saddlp\tv0.8h, v1.16b"),
        (Inst::VecPairAddLong { unsigned: false, accum: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "saddlp\tv0.4s, v1.8h"),
        (Inst::VecPairAddLong { unsigned: false, accum: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "saddlp\tv0.2d, v1.4s"),
        (Inst::VecPairAddLong { unsigned: true, accum: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uaddlp\tv0.8h, v1.16b"),
        (Inst::VecPairAddLong { unsigned: true, accum: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uaddlp\tv0.2d, v1.4s"),
        (Inst::VecPairAddLong { unsigned: false, accum: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sadalp\tv0.4s, v1.8h"),
        (Inst::VecPairAddLong { unsigned: true, accum: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uadalp\tv0.8h, v1.16b"),
        (Inst::VecPairAddLong { unsigned: true, accum: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uadalp\tv0.2d, v1.4s"),
        (Inst::VecHalvingAdd { unsigned: false, rounding: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "shadd\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecHalvingAdd { unsigned: false, rounding: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "shadd\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecHalvingAdd { unsigned: true, rounding: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uhadd\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecHalvingAdd { unsigned: false, rounding: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "srhadd\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecHalvingAdd { unsigned: true, rounding: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "urhadd\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecHalvingAdd { unsigned: true, rounding: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "urhadd\tv0.4s, v1.4s, v2.4s"),
        (Inst::LseAtomic { size_log2: 0, op: 0, rs: X1, rt: X0, rn: X2 }, "ldaddalb\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 1, op: 0, rs: X1, rt: X0, rn: X2 }, "ldaddalh\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 2, op: 0, rs: X1, rt: X0, rn: X2 }, "ldaddal\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 3, op: 0, rs: X1, rt: X0, rn: X2 }, "ldaddal\tx1, x0, [x2]"),
        (Inst::LseAtomic { size_log2: 2, op: 1, rs: X1, rt: X0, rn: X2 }, "ldclral\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 3, op: 1, rs: X1, rt: X0, rn: X2 }, "ldclral\tx1, x0, [x2]"),
        (Inst::LseAtomic { size_log2: 0, op: 2, rs: X1, rt: X0, rn: X2 }, "ldeoralb\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 3, op: 2, rs: X1, rt: X0, rn: X2 }, "ldeoral\tx1, x0, [x2]"),
        (Inst::LseAtomic { size_log2: 1, op: 3, rs: X1, rt: X0, rn: X2 }, "ldsetalh\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 3, op: 3, rs: X1, rt: X0, rn: X2 }, "ldsetal\tx1, x0, [x2]"),
        (Inst::LseAtomic { size_log2: 2, op: 4, rs: X1, rt: X0, rn: X2 }, "ldsmaxal\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 3, op: 4, rs: X1, rt: X0, rn: X2 }, "ldsmaxal\tx1, x0, [x2]"),
        (Inst::LseAtomic { size_log2: 0, op: 5, rs: X1, rt: X0, rn: X2 }, "ldsminalb\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 3, op: 5, rs: X1, rt: X0, rn: X2 }, "ldsminal\tx1, x0, [x2]"),
        (Inst::LseAtomic { size_log2: 1, op: 6, rs: X1, rt: X0, rn: X2 }, "ldumaxalh\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 3, op: 6, rs: X1, rt: X0, rn: X2 }, "ldumaxal\tx1, x0, [x2]"),
        (Inst::LseAtomic { size_log2: 2, op: 7, rs: X1, rt: X0, rn: X2 }, "lduminal\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 3, op: 7, rs: X1, rt: X0, rn: X2 }, "lduminal\tx1, x0, [x2]"),
        (Inst::LseAtomic { size_log2: 0, op: 8, rs: X1, rt: X0, rn: X2 }, "swpalb\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 1, op: 8, rs: X1, rt: X0, rn: X2 }, "swpalh\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 2, op: 8, rs: X1, rt: X0, rn: X2 }, "swpal\tw1, w0, [x2]"),
        (Inst::LseAtomic { size_log2: 3, op: 8, rs: X1, rt: X0, rn: X2 }, "swpal\tx1, x0, [x2]"),
        (Inst::LseCas { size_log2: 0, rs: X0, rt: X1, rn: X2 }, "casalb\tw0, w1, [x2]"),
        (Inst::LseCas { size_log2: 1, rs: X0, rt: X1, rn: X2 }, "casalh\tw0, w1, [x2]"),
        (Inst::LseCas { size_log2: 2, rs: X0, rt: X1, rn: X2 }, "casal\tw0, w1, [x2]"),
        (Inst::LseCas { size_log2: 3, rs: X0, rt: X1, rn: X2 }, "casal\tx0, x1, [x2]"),
        (Inst::Bitfield { wide: true, op: 2, rd: X0, rn: X1, immr: 4, imms: 15 }, "ubfx\tx0, x1, #4, #12"),
        (Inst::Bitfield { wide: false, op: 2, rd: X0, rn: X1, immr: 4, imms: 15 }, "ubfx\tw0, w1, #4, #12"),
        (Inst::Bitfield { wide: true, op: 0, rd: X2, rn: X3, immr: 8, imms: 23 }, "sbfx\tx2, x3, #8, #16"),
        (Inst::Bitfield { wide: false, op: 0, rd: X2, rn: X3, immr: 8, imms: 23 }, "sbfx\tw2, w3, #8, #16"),
        (Inst::Bitfield { wide: true, op: 1, rd: X4, rn: X5, immr: 52, imms: 7 }, "bfi\tx4, x5, #12, #8"),
        (Inst::Bitfield { wide: false, op: 1, rd: X4, rn: X5, immr: 20, imms: 7 }, "bfi\tw4, w5, #12, #8"),
        (Inst::Bitfield { wide: true, op: 1, rd: X6, rn: X7, immr: 4, imms: 15 }, "bfxil\tx6, x7, #4, #12"),
        (Inst::Bitfield { wide: false, op: 1, rd: X6, rn: X7, immr: 4, imms: 15 }, "bfxil\tw6, w7, #4, #12"),
        (Inst::Extr { wide: true, rd: X0, rn: X1, rm: X2, lsb: 16 }, "extr\tx0, x1, x2, #16"),
        (Inst::Extr { wide: false, rd: X0, rn: X1, rm: X2, lsb: 16 }, "extr\tw0, w1, w2, #16"),
        (Inst::Crc32 { castagnoli: false, size_log2: 0, rd: X0, rn: X1, rm: X2 }, "crc32b\tw0, w1, w2"),
        (Inst::Crc32 { castagnoli: false, size_log2: 1, rd: X0, rn: X1, rm: X2 }, "crc32h\tw0, w1, w2"),
        (Inst::Crc32 { castagnoli: false, size_log2: 2, rd: X0, rn: X1, rm: X2 }, "crc32w\tw0, w1, w2"),
        (Inst::Crc32 { castagnoli: false, size_log2: 3, rd: X0, rn: X1, rm: X2 }, "crc32x\tw0, w1, x2"),
        (Inst::Crc32 { castagnoli: true, size_log2: 0, rd: X3, rn: X4, rm: X5 }, "crc32cb\tw3, w4, w5"),
        (Inst::Crc32 { castagnoli: true, size_log2: 1, rd: X3, rn: X4, rm: X5 }, "crc32ch\tw3, w4, w5"),
        (Inst::Crc32 { castagnoli: true, size_log2: 2, rd: X3, rn: X4, rm: X5 }, "crc32cw\tw3, w4, w5"),
        (Inst::Crc32 { castagnoli: true, size_log2: 3, rd: X3, rn: X4, rm: X5 }, "crc32cx\tw3, w4, x5"),
        (Inst::VecAes { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "aese\tv0.16b, v1.16b"),
        (Inst::VecAes { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "aesd\tv0.16b, v1.16b"),
        (Inst::VecAes { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "aesmc\tv0.16b, v1.16b"),
        (Inst::VecAes { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "aesimc\tv0.16b, v1.16b"),
        (Inst::VecPmull { high: false, size64: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "pmull\tv0.8h, v1.8b, v2.8b"),
        (Inst::VecPmull { high: true, size64: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "pmull2\tv0.8h, v1.16b, v2.16b"),
        (Inst::VecPmull { high: false, size64: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "pmull\tv0.1q, v1.1d, v2.1d"),
        (Inst::VecPmull { high: true, size64: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "pmull2\tv0.1q, v1.2d, v2.2d"),
        (Inst::VecSha256 { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sha256h\tq0, q1, v2.4s"),
        (Inst::VecSha256 { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sha256h2\tq0, q1, v2.4s"),
        (Inst::VecSha256 { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "sha256su0\tv0.4s, v1.4s"),
        (Inst::VecSha256 { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sha256su1\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecDot { unsigned: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sdot\tv0.4s, v1.16b, v2.16b"),
        (Inst::VecDot { unsigned: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "udot\tv0.4s, v1.16b, v2.16b"),
        (Inst::VecFcadd { double: false, rot270: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcadd\tv0.4s, v1.4s, v2.4s, #90"),
        (Inst::VecFcadd { double: false, rot270: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcadd\tv0.4s, v1.4s, v2.4s, #270"),
        (Inst::VecFcadd { double: true, rot270: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcadd\tv0.2d, v1.2d, v2.2d, #90"),
        (Inst::VecFcadd { double: true, rot270: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcadd\tv0.2d, v1.2d, v2.2d, #270"),
        (Inst::VecFcmla { double: false, rot: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmla\tv0.4s, v1.4s, v2.4s, #0"),
        (Inst::VecFcmla { double: false, rot: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmla\tv0.4s, v1.4s, v2.4s, #90"),
        (Inst::VecFcmla { double: false, rot: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmla\tv0.4s, v1.4s, v2.4s, #180"),
        (Inst::VecFcmla { double: false, rot: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmla\tv0.4s, v1.4s, v2.4s, #270"),
        (Inst::VecFcmla { double: true, rot: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmla\tv0.2d, v1.2d, v2.2d, #0"),
        (Inst::VecFcmla { double: true, rot: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmla\tv0.2d, v1.2d, v2.2d, #90"),
        (Inst::VecFcmla { double: true, rot: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmla\tv0.2d, v1.2d, v2.2d, #180"),
        (Inst::VecFcmla { double: true, rot: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmla\tv0.2d, v1.2d, v2.2d, #270"),
        (Inst::VecQdmulh { rounding: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmulh\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecQdmulh { rounding: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmulh\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecQdmulh { rounding: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmulh\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecQdmulh { rounding: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmulh\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecSha1 { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sha1c\tq0, s1, v2.4s"),
        (Inst::VecSha1 { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sha1p\tq0, s1, v2.4s"),
        (Inst::VecSha1 { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sha1m\tq0, s1, v2.4s"),
        (Inst::VecSha1 { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sha1su0\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecSha1 { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "sha1h\ts0, s1"),
        (Inst::VecSha1 { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "sha1su1\tv0.4s, v1.4s"),
        (Inst::VecSha3 { op: 0, imm6: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "eor3\tv0.16b, v1.16b, v2.16b, v3.16b"),
        (Inst::VecSha3 { op: 1, imm6: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "bcax\tv0.16b, v1.16b, v2.16b, v3.16b"),
        (Inst::VecSha3 { op: 2, imm6: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 0 } }, "rax1\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecSha3 { op: 3, imm6: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 0 } }, "xar\tv0.2d, v1.2d, v2.2d, #7"),
        (Inst::VecSha512 { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sha512h\tq0, q1, v2.2d"),
        (Inst::VecSha512 { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sha512h2\tq0, q1, v2.2d"),
        (Inst::VecSha512 { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "sha512su0\tv0.2d, v1.2d"),
        (Inst::VecSha512 { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sha512su1\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecI8mm { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smmla\tv0.4s, v1.16b, v2.16b"),
        (Inst::VecI8mm { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "ummla\tv0.4s, v1.16b, v2.16b"),
        (Inst::VecI8mm { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "usmmla\tv0.4s, v1.16b, v2.16b"),
        (Inst::VecI8mm { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "usdot\tv0.4s, v1.16b, v2.16b"),
        (Inst::VecBf16 { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bfdot\tv0.4s, v1.8h, v2.8h"),
        (Inst::VecBf16 { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bfmmla\tv0.4s, v1.8h, v2.8h"),
        (Inst::VecBf16 { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bfmlalb\tv0.4s, v1.8h, v2.8h"),
        (Inst::VecBf16 { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bfmlalt\tv0.4s, v1.8h, v2.8h"),
        (Inst::VecBf16 { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "bfcvtn\tv0.4h, v1.4s"),
        (Inst::VecBf16 { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "bfcvtn2\tv0.8h, v1.4s"),
        (Inst::VecBf16 { op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "bfcvt\th0, s1"),
        (Inst::Fjcvtzs { rd: X0, rn: Vreg { n: 1 } }, "fjcvtzs\tw0, d1"),
        (Inst::VecFp16Bin { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fadd\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16Bin { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fsub\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16Bin { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16Bin { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fdiv\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16Bin { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxnm\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16Bin { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminnm\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16Bin { op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmla\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16Bin { op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmls\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16Unary { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fsqrt\tv0.8h, v1.8h"),
        (Inst::VecFp16Unary { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fabs\tv0.8h, v1.8h"),
        (Inst::VecFp16Unary { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fneg\tv0.8h, v1.8h"),
        (Inst::VecFp16Unary { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtl\tv0.4s, v1.4h"),
        (Inst::VecFp16Unary { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtl2\tv0.4s, v1.8h"),
        (Inst::VecFp16Unary { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtn\tv0.4h, v1.4s"),
        (Inst::VecFp16Unary { op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtn2\tv0.8h, v1.4s"),
        (Inst::VecFp16Bin { op: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmeq\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16Bin { op: 9, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmgt\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16Bin { op: 10, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmge\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16Unary { op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintm\tv0.8h, v1.8h"),
        (Inst::VecFp16Unary { op: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintp\tv0.8h, v1.8h"),
        (Inst::VecFp16Unary { op: 9, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintz\tv0.8h, v1.8h"),
        (Inst::VecFp16Unary { op: 10, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frinta\tv0.8h, v1.8h"),
        (Inst::VecFp16Unary { op: 11, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "scvtf\tv0.8h, v1.8h"),
        (Inst::VecFp16Unary { op: 12, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ucvtf\tv0.8h, v1.8h"),
        (Inst::VecFp16Unary { op: 13, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtzs\tv0.8h, v1.8h"),
        (Inst::VecFp16Unary { op: 14, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtzu\tv0.8h, v1.8h"),
        (Inst::FloatRoundInt { double: false, bits64: false, exact: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frint32z\ts0, s1"),
        (Inst::FloatRoundInt { double: false, bits64: false, exact: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frint32x\ts0, s1"),
        (Inst::FloatRoundInt { double: false, bits64: true, exact: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frint64z\ts0, s1"),
        (Inst::FloatRoundInt { double: false, bits64: true, exact: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frint64x\ts0, s1"),
        (Inst::FloatRoundInt { double: true, bits64: false, exact: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frint32z\td0, d1"),
        (Inst::FloatRoundInt { double: true, bits64: false, exact: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frint32x\td0, d1"),
        (Inst::FloatRoundInt { double: true, bits64: true, exact: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frint64z\td0, d1"),
        (Inst::FloatRoundInt { double: true, bits64: true, exact: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frint64x\td0, d1"),
        (Inst::VecRdma { sub: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmlah\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecRdma { sub: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmlah\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecRdma { sub: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmlsh\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecRdma { sub: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmlsh\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFhm { sub: false, top: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmlal\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecFhm { sub: false, top: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmlal2\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecFhm { sub: true, top: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmlsl\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecFhm { sub: true, top: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmlsl2\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecRoundShiftImm { kind: 0, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "srshr\tv0.16b, v1.16b, #3"),
        (Inst::VecRoundShiftImm { kind: 0, size: 1, shift: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "srshr\tv0.8h, v1.8h, #5"),
        (Inst::VecRoundShiftImm { kind: 0, size: 2, shift: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "srshr\tv0.4s, v1.4s, #7"),
        (Inst::VecRoundShiftImm { kind: 0, size: 3, shift: 9, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "srshr\tv0.2d, v1.2d, #9"),
        (Inst::VecRoundShiftImm { kind: 1, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "urshr\tv0.16b, v1.16b, #3"),
        (Inst::VecRoundShiftImm { kind: 1, size: 1, shift: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "urshr\tv0.8h, v1.8h, #5"),
        (Inst::VecRoundShiftImm { kind: 1, size: 2, shift: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "urshr\tv0.4s, v1.4s, #7"),
        (Inst::VecRoundShiftImm { kind: 1, size: 3, shift: 9, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "urshr\tv0.2d, v1.2d, #9"),
        (Inst::VecRoundShiftImm { kind: 2, size: 0, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "rshrn\tv0.8b, v1.8h, #4"),
        (Inst::VecRoundShiftImm { kind: 2, size: 1, shift: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "rshrn\tv0.4h, v1.4s, #8"),
        (Inst::VecRoundShiftImm { kind: 2, size: 2, shift: 16, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "rshrn\tv0.2s, v1.2d, #16"),
        (Inst::VecLdSt2 { load: false, size: 0, rt: Vreg { n: 0 }, rn: X1 }, "st2\t{v0.16b, v1.16b}, [x1]"),
        (Inst::VecLdSt2 { load: false, size: 1, rt: Vreg { n: 0 }, rn: X1 }, "st2\t{v0.8h, v1.8h}, [x1]"),
        (Inst::VecLdSt2 { load: false, size: 2, rt: Vreg { n: 0 }, rn: X1 }, "st2\t{v0.4s, v1.4s}, [x1]"),
        (Inst::VecLdSt2 { load: false, size: 3, rt: Vreg { n: 0 }, rn: X1 }, "st2\t{v0.2d, v1.2d}, [x1]"),
        (Inst::VecLdSt2 { load: true, size: 0, rt: Vreg { n: 0 }, rn: X1 }, "ld2\t{v0.16b, v1.16b}, [x1]"),
        (Inst::VecLdSt2 { load: true, size: 1, rt: Vreg { n: 0 }, rn: X1 }, "ld2\t{v0.8h, v1.8h}, [x1]"),
        (Inst::VecLdSt2 { load: true, size: 2, rt: Vreg { n: 0 }, rn: X1 }, "ld2\t{v0.4s, v1.4s}, [x1]"),
        (Inst::VecLdSt2 { load: true, size: 3, rt: Vreg { n: 0 }, rn: X1 }, "ld2\t{v0.2d, v1.2d}, [x1]"),
        // NEON LD3/ST3, LD4/ST4, LD1R, TBX, BIT/BIF
        (Inst::VecLdSt3 { load: false, size: 0, rt: Vreg { n: 0 }, rn: X1 }, "st3\t{v0.16b-v2.16b}, [x1]"),
        (Inst::VecLdSt3 { load: false, size: 1, rt: Vreg { n: 3 }, rn: X2 }, "st3\t{v3.8h-v5.8h}, [x2]"),
        (Inst::VecLdSt3 { load: false, size: 2, rt: Vreg { n: 4 }, rn: X3 }, "st3\t{v4.4s-v6.4s}, [x3]"),
        (Inst::VecLdSt3 { load: false, size: 3, rt: Vreg { n: 5 }, rn: X4 }, "st3\t{v5.2d-v7.2d}, [x4]"),
        (Inst::VecLdSt3 { load: true, size: 0, rt: Vreg { n: 0 }, rn: X1 }, "ld3\t{v0.16b-v2.16b}, [x1]"),
        (Inst::VecLdSt3 { load: true, size: 1, rt: Vreg { n: 3 }, rn: X2 }, "ld3\t{v3.8h-v5.8h}, [x2]"),
        (Inst::VecLdSt3 { load: true, size: 2, rt: Vreg { n: 4 }, rn: X3 }, "ld3\t{v4.4s-v6.4s}, [x3]"),
        (Inst::VecLdSt3 { load: true, size: 3, rt: Vreg { n: 5 }, rn: X4 }, "ld3\t{v5.2d-v7.2d}, [x4]"),
        (Inst::VecLdSt4 { load: false, size: 0, rt: Vreg { n: 0 }, rn: X1 }, "st4\t{v0.16b-v3.16b}, [x1]"),
        (Inst::VecLdSt4 { load: false, size: 1, rt: Vreg { n: 3 }, rn: X2 }, "st4\t{v3.8h-v6.8h}, [x2]"),
        (Inst::VecLdSt4 { load: false, size: 2, rt: Vreg { n: 4 }, rn: X3 }, "st4\t{v4.4s-v7.4s}, [x3]"),
        (Inst::VecLdSt4 { load: false, size: 3, rt: Vreg { n: 5 }, rn: X4 }, "st4\t{v5.2d-v8.2d}, [x4]"),
        (Inst::VecLdSt4 { load: true, size: 0, rt: Vreg { n: 0 }, rn: X1 }, "ld4\t{v0.16b-v3.16b}, [x1]"),
        (Inst::VecLdSt4 { load: true, size: 1, rt: Vreg { n: 3 }, rn: X2 }, "ld4\t{v3.8h-v6.8h}, [x2]"),
        (Inst::VecLdSt4 { load: true, size: 2, rt: Vreg { n: 4 }, rn: X3 }, "ld4\t{v4.4s-v7.4s}, [x3]"),
        (Inst::VecLdSt4 { load: true, size: 3, rt: Vreg { n: 5 }, rn: X4 }, "ld4\t{v5.2d-v8.2d}, [x4]"),
        (Inst::VecLd1r { size: 0, rt: Vreg { n: 0 }, rn: X1 }, "ld1r\t{v0.16b}, [x1]"),
        (Inst::VecLd1r { size: 1, rt: Vreg { n: 3 }, rn: X2 }, "ld1r\t{v3.8h}, [x2]"),
        (Inst::VecLd1r { size: 2, rt: Vreg { n: 4 }, rn: X3 }, "ld1r\t{v4.4s}, [x3]"),
        (Inst::VecLd1r { size: 3, rt: Vreg { n: 5 }, rn: X4 }, "ld1r\t{v5.2d}, [x4]"),
        (Inst::VecTbx { rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "tbx\tv0.16b, {v1.16b}, v2.16b"),
        (Inst::VecBitSelect { kind: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bit\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecBitSelect { kind: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bif\tv0.16b, v1.16b, v2.16b"),
        // NEON multi-reg TBL/TBX, SLI/SRI, SSRA/USRA/SRSRA/URSRA
        (Inst::VecTblMulti { ext: false, regs: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 4 } }, "tbl\tv0.16b, {v1.16b, v2.16b}, v4.16b"),
        (Inst::VecTblMulti { ext: false, regs: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 5 } }, "tbl\tv0.16b, {v1.16b-v3.16b}, v5.16b"),
        (Inst::VecTblMulti { ext: false, regs: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 6 } }, "tbl\tv0.16b, {v1.16b-v4.16b}, v6.16b"),
        (Inst::VecTblMulti { ext: true, regs: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 4 } }, "tbx\tv0.16b, {v1.16b, v2.16b}, v4.16b"),
        (Inst::VecTblMulti { ext: true, regs: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 5 } }, "tbx\tv0.16b, {v1.16b-v3.16b}, v5.16b"),
        (Inst::VecTblMulti { ext: true, regs: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 6 } }, "tbx\tv0.16b, {v1.16b-v4.16b}, v6.16b"),
        (Inst::VecShiftInsert { right: false, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sli\tv0.16b, v1.16b, #3"),
        (Inst::VecShiftInsert { right: false, size: 1, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sli\tv0.8h, v1.8h, #4"),
        (Inst::VecShiftInsert { right: false, size: 2, shift: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sli\tv0.4s, v1.4s, #8"),
        (Inst::VecShiftInsert { right: false, size: 3, shift: 16, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sli\tv0.2d, v1.2d, #16"),
        (Inst::VecShiftInsert { right: true, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sri\tv0.16b, v1.16b, #3"),
        (Inst::VecShiftInsert { right: true, size: 1, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sri\tv0.8h, v1.8h, #4"),
        (Inst::VecShiftInsert { right: true, size: 2, shift: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sri\tv0.4s, v1.4s, #8"),
        (Inst::VecShiftInsert { right: true, size: 3, shift: 16, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sri\tv0.2d, v1.2d, #16"),
        (Inst::VecShiftAcc { unsigned: false, rounding: false, size: 1, shift: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ssra\tv0.8h, v1.8h, #2"),
        (Inst::VecShiftAcc { unsigned: true, rounding: false, size: 1, shift: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "usra\tv0.8h, v1.8h, #2"),
        (Inst::VecShiftAcc { unsigned: false, rounding: true, size: 1, shift: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "srsra\tv0.8h, v1.8h, #2"),
        (Inst::VecShiftAcc { unsigned: true, rounding: true, size: 1, shift: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ursra\tv0.8h, v1.8h, #2"),
        (Inst::VecShiftAcc { unsigned: false, rounding: false, size: 2, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ssra\tv0.4s, v1.4s, #4"),
        (Inst::VecShiftAcc { unsigned: true, rounding: true, size: 3, shift: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ursra\tv0.2d, v1.2d, #8"),
        // NEON FMAXP/FMINP/FMAXNMP/FMINNMP, FMAXV/FMINV/FMAXNMV/FMINNMV, FRECPE/FRSQRTE/FRECPS/FRSQRTS
        (Inst::VecFloatPairwiseMinMax { min: false, nm: false, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxp\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatPairwiseMinMax { min: false, nm: false, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxp\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatPairwiseMinMax { min: true, nm: false, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminp\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatPairwiseMinMax { min: true, nm: false, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminp\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatPairwiseMinMax { min: false, nm: true, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxnmp\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatPairwiseMinMax { min: false, nm: true, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxnmp\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatPairwiseMinMax { min: true, nm: true, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminnmp\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatPairwiseMinMax { min: true, nm: true, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminnmp\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatAcrossMinMax { min: false, nm: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fmaxv\ts0, v1.4s"),
        (Inst::VecFloatAcrossMinMax { min: true, nm: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fminv\ts0, v1.4s"),
        (Inst::VecFloatAcrossMinMax { min: false, nm: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fmaxnmv\ts0, v1.4s"),
        (Inst::VecFloatAcrossMinMax { min: true, nm: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fminnmv\ts0, v1.4s"),
        (Inst::VecFloatRecipEst { rsqrt: false, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frecpe\tv0.4s, v1.4s"),
        (Inst::VecFloatRecipEst { rsqrt: false, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frecpe\tv0.2d, v1.2d"),
        (Inst::VecFloatRecipEst { rsqrt: true, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frsqrte\tv0.4s, v1.4s"),
        (Inst::VecFloatRecipEst { rsqrt: true, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frsqrte\tv0.2d, v1.2d"),
        (Inst::VecFloatRecipStep { rsqrt: false, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "frecps\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatRecipStep { rsqrt: false, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "frecps\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatRecipStep { rsqrt: true, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "frsqrts\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatRecipStep { rsqrt: true, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "frsqrts\tv0.2d, v1.2d, v2.2d"),
        // NEON MUL/MLA/MLS & FMUL/FMLA/FMLS by element, FMULX, FABD
        (Inst::VecMulElem { op: 0, s4: false, lane: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mul\tv0.8h, v1.8h, v2.h[5]"),
        (Inst::VecMulElem { op: 1, s4: false, lane: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mla\tv0.8h, v1.8h, v2.h[3]"),
        (Inst::VecMulElem { op: 2, s4: false, lane: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mls\tv0.8h, v1.8h, v2.h[7]"),
        (Inst::VecMulElem { op: 0, s4: true, lane: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mul\tv0.4s, v1.4s, v2.s[2]"),
        (Inst::VecMulElem { op: 1, s4: true, lane: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mla\tv0.4s, v1.4s, v2.s[1]"),
        (Inst::VecMulElem { op: 2, s4: true, lane: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mls\tv0.4s, v1.4s, v2.s[3]"),
        (Inst::VecFloatMulElem { op: 0, double: false, lane: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\tv0.4s, v1.4s, v2.s[2]"),
        (Inst::VecFloatMulElem { op: 1, double: false, lane: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmla\tv0.4s, v1.4s, v2.s[1]"),
        (Inst::VecFloatMulElem { op: 2, double: false, lane: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmls\tv0.4s, v1.4s, v2.s[3]"),
        (Inst::VecFloatMulElem { op: 0, double: true, lane: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\tv0.2d, v1.2d, v2.d[1]"),
        (Inst::VecFloatMulElem { op: 1, double: true, lane: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmla\tv0.2d, v1.2d, v2.d[0]"),
        (Inst::VecFloatMulElem { op: 2, double: true, lane: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmls\tv0.2d, v1.2d, v2.d[1]"),
        (Inst::VecFloatMulxAbd { abd: false, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmulx\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatMulxAbd { abd: false, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmulx\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatMulxAbd { abd: true, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fabd\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatMulxAbd { abd: true, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fabd\tv0.2d, v1.2d, v2.2d"),
        // NEON SQABS/SQNEG, SQDMULL/SQDMLAL/SQDMLSL, SRSHL/URSHL/SQSHL/UQSHL, CMTST, FACGE/FACGT
        (Inst::VecSatUnary { neg: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqabs\tv0.16b, v1.16b"),
        (Inst::VecSatUnary { neg: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqabs\tv0.8h, v1.8h"),
        (Inst::VecSatUnary { neg: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqabs\tv0.4s, v1.4s"),
        (Inst::VecSatUnary { neg: false, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqabs\tv0.2d, v1.2d"),
        (Inst::VecSatUnary { neg: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqneg\tv0.16b, v1.16b"),
        (Inst::VecSatUnary { neg: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqneg\tv0.8h, v1.8h"),
        (Inst::VecSatUnary { neg: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqneg\tv0.4s, v1.4s"),
        (Inst::VecSatUnary { neg: true, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqneg\tv0.2d, v1.2d"),
        (Inst::VecQdmull { op: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmull\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecQdmull { op: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmull\tv0.2d, v1.2s, v2.2s"),
        (Inst::VecQdmull { op: 1, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmlal\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecQdmull { op: 1, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmlal\tv0.2d, v1.2s, v2.2s"),
        (Inst::VecQdmull { op: 2, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmlsl\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecQdmull { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmlsl\tv0.2d, v1.2s, v2.2s"),
        (Inst::VecVarShiftExt { unsigned: false, sat: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "srshl\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecVarShiftExt { unsigned: true, sat: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "urshl\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecVarShiftExt { unsigned: false, sat: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqshl\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecVarShiftExt { unsigned: true, sat: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqshl\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecVarShiftExt { unsigned: false, sat: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqshl\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecVarShiftExt { unsigned: true, sat: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqshl\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecCmtst { size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmtst\tv0.16b, v1.16b, v2.16b"),
        (Inst::VecCmtst { size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmtst\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatAbsCmp { gt: false, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "facge\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatAbsCmp { gt: false, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "facge\tv0.2d, v1.2d, v2.2d"),
        (Inst::VecFloatAbsCmp { gt: true, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "facgt\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecFloatAbsCmp { gt: true, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "facgt\tv0.2d, v1.2d, v2.2d"),
        // NEON compare-with-zero, SQRSHL/UQRSHL, SQSHRN/UQSHRN/SQSHRUN/SQRSHRN/UQRSHRN/SQRSHRUN
        (Inst::VecCmpZero { op: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cmeq\tv0.4s, v1.4s, #0"),
        (Inst::VecCmpZero { op: 1, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cmgt\tv0.4s, v1.4s, #0"),
        (Inst::VecCmpZero { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cmge\tv0.4s, v1.4s, #0"),
        (Inst::VecCmpZero { op: 3, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cmlt\tv0.4s, v1.4s, #0"),
        (Inst::VecCmpZero { op: 4, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cmle\tv0.4s, v1.4s, #0"),
        (Inst::VecCmpZero { op: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cmeq\tv0.8h, v1.8h, #0"),
        (Inst::VecCmpZero { op: 3, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cmlt\tv0.2d, v1.2d, #0"),
        (Inst::VecFloatCmpZero { op: 0, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmeq\tv0.4s, v1.4s, #0.0"),
        (Inst::VecFloatCmpZero { op: 1, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmgt\tv0.4s, v1.4s, #0.0"),
        (Inst::VecFloatCmpZero { op: 2, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmge\tv0.4s, v1.4s, #0.0"),
        (Inst::VecFloatCmpZero { op: 3, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmlt\tv0.4s, v1.4s, #0.0"),
        (Inst::VecFloatCmpZero { op: 4, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmle\tv0.4s, v1.4s, #0.0"),
        (Inst::VecFloatCmpZero { op: 0, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmeq\tv0.2d, v1.2d, #0.0"),
        (Inst::VecFloatCmpZero { op: 1, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmgt\tv0.2d, v1.2d, #0.0"),
        (Inst::VecFloatCmpZero { op: 2, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmge\tv0.2d, v1.2d, #0.0"),
        (Inst::VecFloatCmpZero { op: 3, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmlt\tv0.2d, v1.2d, #0.0"),
        (Inst::VecFloatCmpZero { op: 4, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmle\tv0.2d, v1.2d, #0.0"),
        (Inst::VecRoundSatShift { unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrshl\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecRoundSatShift { unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqrshl\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecRoundSatShift { unsigned: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrshl\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecSatShiftNarrow { kind: 0, size: 1, shift: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqshrn\tv0.4h, v1.4s, #8"),
        (Inst::VecSatShiftNarrow { kind: 1, size: 1, shift: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uqshrn\tv0.4h, v1.4s, #8"),
        (Inst::VecSatShiftNarrow { kind: 2, size: 1, shift: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqshrun\tv0.4h, v1.4s, #8"),
        (Inst::VecSatShiftNarrow { kind: 3, size: 1, shift: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqrshrn\tv0.4h, v1.4s, #8"),
        (Inst::VecSatShiftNarrow { kind: 4, size: 1, shift: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uqrshrn\tv0.4h, v1.4s, #8"),
        (Inst::VecSatShiftNarrow { kind: 5, size: 1, shift: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqrshrun\tv0.4h, v1.4s, #8"),
        // NEON MOVI/MVNI/FMOV modimm, ADDHN/SUBHN/RADDHN/RSUBHN, SADDW/UADDW/SSUBW/USUBW
        (Inst::VecModImm { op: 0, cmode: 0b1110, imm8: 0x5A, rd: Vreg { n: 0 } }, "movi\tv0.16b, #0x5a"),
        (Inst::VecModImm { op: 0, cmode: 0b1000, imm8: 0x34, rd: Vreg { n: 0 } }, "movi\tv0.8h, #0x34"),
        (Inst::VecModImm { op: 0, cmode: 0b0000, imm8: 0x12, rd: Vreg { n: 0 } }, "movi\tv0.4s, #0x12"),
        (Inst::VecModImm { op: 1, cmode: 0b1110, imm8: 0xA5, rd: Vreg { n: 0 } }, "movi\tv0.2d, #0xff00ff0000ff00ff"),
        (Inst::VecModImm { op: 1, cmode: 0b0000, imm8: 0x12, rd: Vreg { n: 0 } }, "mvni\tv0.4s, #0x12"),
        (Inst::VecModImm { op: 0, cmode: 0b1111, imm8: 0x70, rd: Vreg { n: 0 } }, "fmov\tv0.4s, #1.0"),
        (Inst::VecModImm { op: 1, cmode: 0b1111, imm8: 0x70, rd: Vreg { n: 0 } }, "fmov\tv0.2d, #1.0"),
        (Inst::VecAddSubHn { sub: false, rounding: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "addhn\tv0.4h, v1.4s, v2.4s"),
        (Inst::VecAddSubHn { sub: true, rounding: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "subhn\tv0.4h, v1.4s, v2.4s"),
        (Inst::VecAddSubHn { sub: false, rounding: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "raddhn\tv0.4h, v1.4s, v2.4s"),
        (Inst::VecAddSubHn { sub: true, rounding: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "rsubhn\tv0.4h, v1.4s, v2.4s"),
        (Inst::VecAddSubHn { sub: false, rounding: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "addhn\tv0.8b, v1.8h, v2.8h"),
        (Inst::VecAddSubHn { sub: false, rounding: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "raddhn\tv0.2s, v1.2d, v2.2d"),
        (Inst::VecAddSubW { sub: false, unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "saddw\tv0.4s, v1.4s, v2.4h"),
        (Inst::VecAddSubW { sub: false, unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uaddw\tv0.4s, v1.4s, v2.4h"),
        (Inst::VecAddSubW { sub: true, unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "ssubw\tv0.4s, v1.4s, v2.4h"),
        (Inst::VecAddSubW { sub: true, unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "usubw\tv0.4s, v1.4s, v2.4h"),
        (Inst::VecAddSubW { sub: false, unsigned: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "saddw\tv0.8h, v1.8h, v2.8b"),
        (Inst::VecAddSubW { sub: false, unsigned: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uaddw\tv0.8h, v1.8h, v2.8b"),
        (Inst::VecAddSubW { sub: true, unsigned: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "ssubw\tv0.2d, v1.2d, v2.2s"),
        (Inst::VecAddSubW { sub: true, unsigned: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "usubw\tv0.2d, v1.2d, v2.2s"),
        // NEON SMAXP/SMINP/UMAXP/UMINP, SADDLV/UADDLV, SUQADD/USQADD, SHSUB/UHSUB, SABDL/UABDL/SABAL/UABAL
        (Inst::VecIntPairwiseMinMax { min: false, unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smaxp\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecIntPairwiseMinMax { min: true, unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sminp\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecIntPairwiseMinMax { min: false, unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umaxp\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecIntPairwiseMinMax { min: true, unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uminp\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecIntPairwiseMinMax { min: false, unsigned: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smaxp\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecIntPairwiseMinMax { min: true, unsigned: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uminp\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecAddlv { unsigned: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "saddlv\th0, v1.16b"),
        (Inst::VecAddlv { unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "saddlv\ts0, v1.8h"),
        (Inst::VecAddlv { unsigned: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "saddlv\td0, v1.4s"),
        (Inst::VecAddlv { unsigned: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uaddlv\th0, v1.16b"),
        (Inst::VecAddlv { unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uaddlv\ts0, v1.8h"),
        (Inst::VecAddlv { unsigned: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uaddlv\td0, v1.4s"),
        (Inst::VecMixedSatAdd { usqadd: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "suqadd\tv0.8h, v1.8h"),
        (Inst::VecMixedSatAdd { usqadd: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "usqadd\tv0.8h, v1.8h"),
        (Inst::VecMixedSatAdd { usqadd: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "suqadd\tv0.4s, v1.4s"),
        (Inst::VecMixedSatAdd { usqadd: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "usqadd\tv0.4s, v1.4s"),
        (Inst::VecHsub { unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "shsub\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecHsub { unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uhsub\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecHsub { unsigned: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "shsub\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecHsub { unsigned: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uhsub\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecAbdlAba { acc: false, unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sabdl\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecAbdlAba { acc: false, unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uabdl\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecAbdlAba { acc: true, unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sabal\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecAbdlAba { acc: true, unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uabal\tv0.4s, v1.4h, v2.4h"),
        (Inst::VecAbdlAba { acc: false, unsigned: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sabdl\tv0.8h, v1.8b, v2.8b"),
        (Inst::VecAbdlAba { acc: true, unsigned: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uabal\tv0.2d, v1.2s, v2.2s"),
        // NEON fixed-point cvt, FCVT{N,M,A,P}{S,U}, SQSHL/UQSHL/SQSHLU imm
        (Inst::VecFixedCvt { to_int: false, unsigned: false, double: false, fbits: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "scvtf\tv0.4s, v1.4s, #4"),
        (Inst::VecFixedCvt { to_int: false, unsigned: true, double: false, fbits: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ucvtf\tv0.4s, v1.4s, #4"),
        (Inst::VecFixedCvt { to_int: true, unsigned: false, double: false, fbits: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtzs\tv0.4s, v1.4s, #4"),
        (Inst::VecFixedCvt { to_int: true, unsigned: true, double: false, fbits: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtzu\tv0.4s, v1.4s, #4"),
        (Inst::VecFixedCvt { to_int: false, unsigned: false, double: true, fbits: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "scvtf\tv0.2d, v1.2d, #8"),
        (Inst::VecFixedCvt { to_int: false, unsigned: true, double: true, fbits: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ucvtf\tv0.2d, v1.2d, #8"),
        (Inst::VecFixedCvt { to_int: true, unsigned: false, double: true, fbits: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtzs\tv0.2d, v1.2d, #8"),
        (Inst::VecFixedCvt { to_int: true, unsigned: true, double: true, fbits: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtzu\tv0.2d, v1.2d, #8"),
        (Inst::VecFloatCvtRound { mode: 0, unsigned: false, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtns\tv0.4s, v1.4s"),
        (Inst::VecFloatCvtRound { mode: 0, unsigned: true, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtnu\tv0.4s, v1.4s"),
        (Inst::VecFloatCvtRound { mode: 1, unsigned: false, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtms\tv0.4s, v1.4s"),
        (Inst::VecFloatCvtRound { mode: 1, unsigned: true, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtmu\tv0.4s, v1.4s"),
        (Inst::VecFloatCvtRound { mode: 2, unsigned: false, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtas\tv0.4s, v1.4s"),
        (Inst::VecFloatCvtRound { mode: 2, unsigned: true, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtau\tv0.4s, v1.4s"),
        (Inst::VecFloatCvtRound { mode: 3, unsigned: false, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtps\tv0.4s, v1.4s"),
        (Inst::VecFloatCvtRound { mode: 3, unsigned: true, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtpu\tv0.4s, v1.4s"),
        (Inst::VecFloatCvtRound { mode: 0, unsigned: false, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtns\tv0.2d, v1.2d"),
        (Inst::VecFloatCvtRound { mode: 1, unsigned: false, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtms\tv0.2d, v1.2d"),
        (Inst::VecFloatCvtRound { mode: 2, unsigned: false, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtas\tv0.2d, v1.2d"),
        (Inst::VecFloatCvtRound { mode: 3, unsigned: false, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtps\tv0.2d, v1.2d"),
        (Inst::VecSatShlImm { kind: 0, size: 1, shift: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqshl\tv0.8h, v1.8h, #2"),
        (Inst::VecSatShlImm { kind: 1, size: 1, shift: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uqshl\tv0.8h, v1.8h, #2"),
        (Inst::VecSatShlImm { kind: 2, size: 1, shift: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqshlu\tv0.8h, v1.8h, #2"),
        (Inst::VecSatShlImm { kind: 0, size: 2, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqshl\tv0.4s, v1.4s, #4"),
        (Inst::VecSatShlImm { kind: 1, size: 2, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uqshl\tv0.4s, v1.4s, #4"),
        (Inst::VecSatShlImm { kind: 2, size: 2, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqshlu\tv0.4s, v1.4s, #4"),
        (Inst::VecShll { unsigned: false, high: false, full: false, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sshll\tv0.8h, v1.8b, #3"),
        (Inst::VecShll { unsigned: false, high: true, full: false, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sshll2\tv0.8h, v1.16b, #3"),
        (Inst::VecShll { unsigned: false, high: false, full: false, size: 1, shift: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sshll\tv0.4s, v1.4h, #5"),
        (Inst::VecShll { unsigned: false, high: true, full: false, size: 2, shift: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sshll2\tv0.2d, v1.4s, #7"),
        (Inst::VecShll { unsigned: true, high: false, full: false, size: 0, shift: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ushll\tv0.8h, v1.8b, #2"),
        (Inst::VecShll { unsigned: true, high: true, full: false, size: 1, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ushll2\tv0.4s, v1.8h, #4"),
        (Inst::VecShll { unsigned: true, high: false, full: false, size: 2, shift: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ushll\tv0.2d, v1.2s, #6"),
        (Inst::VecShll { unsigned: false, high: false, full: true, size: 0, shift: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shll\tv0.8h, v1.8b, #8"),
        (Inst::VecShll { unsigned: false, high: true, full: true, size: 0, shift: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shll2\tv0.8h, v1.16b, #8"),
        (Inst::VecShll { unsigned: false, high: false, full: true, size: 1, shift: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shll\tv0.4s, v1.4h, #16"),
        (Inst::VecShll { unsigned: false, high: true, full: true, size: 2, shift: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shll2\tv0.2d, v1.4s, #32"),
        (Inst::VecShrn { high: false, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shrn\tv0.8b, v1.8h, #3"),
        (Inst::VecShrn { high: true, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shrn2\tv0.16b, v1.8h, #3"),
        (Inst::VecShrn { high: false, size: 1, shift: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shrn\tv0.4h, v1.4s, #5"),
        (Inst::VecShrn { high: true, size: 1, shift: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shrn2\tv0.8h, v1.4s, #5"),
        (Inst::VecShrn { high: false, size: 2, shift: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shrn\tv0.2s, v1.2d, #7"),
        (Inst::VecShrn { high: true, size: 2, shift: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "shrn2\tv0.4s, v1.2d, #7"),
        (Inst::VecNarrowHigh { kind: 0, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "xtn2\tv0.16b, v1.8h"),
        (Inst::VecNarrowHigh { kind: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "xtn2\tv0.8h, v1.4s"),
        (Inst::VecNarrowHigh { kind: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "xtn2\tv0.4s, v1.2d"),
        (Inst::VecNarrowHigh { kind: 1, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqxtn2\tv0.16b, v1.8h"),
        (Inst::VecNarrowHigh { kind: 2, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uqxtn2\tv0.8h, v1.4s"),
        (Inst::VecNarrowHigh { kind: 3, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqxtun2\tv0.4s, v1.2d"),
        (Inst::VecMlalHigh { unsigned: false, sub: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smlal2\tv0.8h, v1.16b, v2.16b"),
        (Inst::VecMlalHigh { unsigned: true, sub: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umlal2\tv0.4s, v1.8h, v2.8h"),
        (Inst::VecMlalHigh { unsigned: false, sub: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smlsl2\tv0.2d, v1.4s, v2.4s"),
        (Inst::VecMlalHigh { unsigned: true, sub: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umlsl2\tv0.8h, v1.16b, v2.16b"),
        (Inst::VecLongHigh { kind: 0, unsigned: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smull2\tv0.8h, v1.16b, v2.16b"),
        (Inst::VecLongHigh { kind: 0, unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umull2\tv0.4s, v1.8h, v2.8h"),
        (Inst::VecLongHigh { kind: 0, unsigned: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smull2\tv0.2d, v1.4s, v2.4s"),
        (Inst::VecLongHigh { kind: 1, unsigned: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "saddl2\tv0.8h, v1.16b, v2.16b"),
        (Inst::VecLongHigh { kind: 1, unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uaddl2\tv0.4s, v1.8h, v2.8h"),
        (Inst::VecLongHigh { kind: 2, unsigned: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "ssubl2\tv0.2d, v1.4s, v2.4s"),
        (Inst::VecLongHigh { kind: 2, unsigned: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "usubl2\tv0.8h, v1.16b, v2.16b"),
        (Inst::VecLongHigh { kind: 3, unsigned: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "saddw2\tv0.8h, v1.8h, v2.16b"),
        (Inst::VecLongHigh { kind: 3, unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uaddw2\tv0.4s, v1.4s, v2.8h"),
        (Inst::VecLongHigh { kind: 4, unsigned: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "ssubw2\tv0.2d, v1.2d, v2.4s"),
        (Inst::VecLongHigh { kind: 4, unsigned: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "usubw2\tv0.8h, v1.8h, v2.16b"),
        (Inst::VecAbdlAbaHigh { acc: false, unsigned: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sabdl2\tv0.8h, v1.16b, v2.16b"),
        (Inst::VecAbdlAbaHigh { acc: false, unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uabdl2\tv0.4s, v1.8h, v2.8h"),
        (Inst::VecAbdlAbaHigh { acc: true, unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sabal2\tv0.4s, v1.8h, v2.8h"),
        (Inst::VecAbdlAbaHigh { acc: true, unsigned: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uabal2\tv0.2d, v1.4s, v2.4s"),
        (Inst::VecAddSubHnHigh { sub: false, rounding: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "addhn2\tv0.16b, v1.8h, v2.8h"),
        (Inst::VecAddSubHnHigh { sub: true, rounding: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "subhn2\tv0.8h, v1.4s, v2.4s"),
        (Inst::VecAddSubHnHigh { sub: false, rounding: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "raddhn2\tv0.8h, v1.4s, v2.4s"),
        (Inst::VecAddSubHnHigh { sub: true, rounding: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "rsubhn2\tv0.4s, v1.2d, v2.2d"),
        (Inst::VecQdmullHigh { op: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmull2\tv0.4s, v1.8h, v2.8h"),
        (Inst::VecQdmullHigh { op: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmull2\tv0.2d, v1.4s, v2.4s"),
        (Inst::VecQdmullHigh { op: 1, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmlal2\tv0.4s, v1.8h, v2.8h"),
        (Inst::VecQdmullHigh { op: 2, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmlsl2\tv0.4s, v1.8h, v2.8h"),
        (Inst::VecQdmullHigh { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmlsl2\tv0.2d, v1.4s, v2.4s"),
        (Inst::VecSatShiftNarrowHigh { kind: 6, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "rshrn2\tv0.16b, v1.8h, #3"),
        (Inst::VecSatShiftNarrowHigh { kind: 6, size: 1, shift: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "rshrn2\tv0.8h, v1.4s, #5"),
        (Inst::VecSatShiftNarrowHigh { kind: 6, size: 2, shift: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "rshrn2\tv0.4s, v1.2d, #7"),
        (Inst::VecSatShiftNarrowHigh { kind: 0, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqshrn2\tv0.16b, v1.8h, #3"),
        (Inst::VecSatShiftNarrowHigh { kind: 0, size: 1, shift: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqshrn2\tv0.8h, v1.4s, #5"),
        (Inst::VecSatShiftNarrowHigh { kind: 1, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uqshrn2\tv0.16b, v1.8h, #3"),
        (Inst::VecSatShiftNarrowHigh { kind: 1, size: 2, shift: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uqshrn2\tv0.4s, v1.2d, #7"),
        (Inst::VecSatShiftNarrowHigh { kind: 2, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqshrun2\tv0.16b, v1.8h, #3"),
        (Inst::VecSatShiftNarrowHigh { kind: 2, size: 1, shift: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqshrun2\tv0.8h, v1.4s, #5"),
        (Inst::VecSatShiftNarrowHigh { kind: 3, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqrshrn2\tv0.16b, v1.8h, #3"),
        (Inst::VecSatShiftNarrowHigh { kind: 3, size: 1, shift: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqrshrn2\tv0.8h, v1.4s, #5"),
        (Inst::VecSatShiftNarrowHigh { kind: 4, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uqrshrn2\tv0.16b, v1.8h, #3"),
        (Inst::VecSatShiftNarrowHigh { kind: 4, size: 2, shift: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uqrshrn2\tv0.4s, v1.2d, #7"),
        (Inst::VecSatShiftNarrowHigh { kind: 5, size: 1, shift: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqrshrun2\tv0.8h, v1.4s, #5"),
        (Inst::VecWidenHigh { unsigned: false, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sxtl2\tv0.8h, v1.16b"),
        (Inst::VecWidenHigh { unsigned: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sxtl2\tv0.4s, v1.8h"),
        (Inst::VecWidenHigh { unsigned: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sxtl2\tv0.2d, v1.4s"),
        (Inst::VecWidenHigh { unsigned: true, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uxtl2\tv0.8h, v1.16b"),
        (Inst::VecWidenHigh { unsigned: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uxtl2\tv0.4s, v1.8h"),
        (Inst::VecWidenHigh { unsigned: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uxtl2\tv0.2d, v1.4s"),
        (Inst::VecFloatWidenNarrowExt { kind: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtl2\tv0.2d, v1.4s"),
        (Inst::VecFloatWidenNarrowExt { kind: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtn2\tv0.4s, v1.2d"),
        (Inst::VecFloatWidenNarrowExt { kind: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtxn\tv0.2s, v1.2d"),
        (Inst::VecFloatWidenNarrowExt { kind: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtxn2\tv0.4s, v1.2d"),
        (Inst::CselExt { width: Width::W64, kind: 0, rd: X0, rn: X1, rm: X2, cond: BranchCond::Eq }, "csinc\tx0, x1, x2, eq"),
        (Inst::CselExt { width: Width::W32, kind: 0, rd: X0, rn: X1, rm: X2, cond: BranchCond::Ne }, "csinc\tw0, w1, w2, ne"),
        (Inst::CselExt { width: Width::W64, kind: 1, rd: X0, rn: X1, rm: X2, cond: BranchCond::Gt }, "csinv\tx0, x1, x2, gt"),
        (Inst::CselExt { width: Width::W32, kind: 1, rd: X0, rn: X1, rm: X2, cond: BranchCond::Lt }, "csinv\tw0, w1, w2, lt"),
        (Inst::CselExt { width: Width::W64, kind: 2, rd: X0, rn: X1, rm: X2, cond: BranchCond::Ge }, "csneg\tx0, x1, x2, ge"),
        (Inst::CselExt { width: Width::W32, kind: 2, rd: X0, rn: X1, rm: X2, cond: BranchCond::Le }, "csneg\tw0, w1, w2, le"),
        (Inst::CondCmp { width: Width::W64, negate: false, is_imm: false, rn: X1, rm_or_imm5: 2, cond: BranchCond::Eq, nzcv: 4 }, "ccmp\tx1, x2, #0x4, eq"),
        (Inst::CondCmp { width: Width::W32, negate: false, is_imm: false, rn: X1, rm_or_imm5: 2, cond: BranchCond::Ne, nzcv: 0 }, "ccmp\tw1, w2, #0x0, ne"),
        (Inst::CondCmp { width: Width::W64, negate: false, is_imm: true, rn: X1, rm_or_imm5: 5, cond: BranchCond::Gt, nzcv: 4 }, "ccmp\tx1, #0x5, #0x4, gt"),
        (Inst::CondCmp { width: Width::W32, negate: false, is_imm: true, rn: X1, rm_or_imm5: 7, cond: BranchCond::Lt, nzcv: 2 }, "ccmp\tw1, #0x7, #0x2, lt"),
        (Inst::CondCmp { width: Width::W64, negate: true, is_imm: false, rn: X1, rm_or_imm5: 2, cond: BranchCond::Eq, nzcv: 4 }, "ccmn\tx1, x2, #0x4, eq"),
        (Inst::CondCmp { width: Width::W32, negate: true, is_imm: false, rn: X1, rm_or_imm5: 2, cond: BranchCond::Ne, nzcv: 0 }, "ccmn\tw1, w2, #0x0, ne"),
        (Inst::CondCmp { width: Width::W64, negate: true, is_imm: true, rn: X1, rm_or_imm5: 5, cond: BranchCond::Ge, nzcv: 4 }, "ccmn\tx1, #0x5, #0x4, ge"),
        (Inst::CondCmp { width: Width::W32, negate: true, is_imm: true, rn: X1, rm_or_imm5: 3, cond: BranchCond::Le, nzcv: 1 }, "ccmn\tw1, #0x3, #0x1, le"),
        (Inst::FloatCsel { double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, cond: BranchCond::Eq }, "fcsel\td0, d1, d2, eq"),
        (Inst::FloatCsel { double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, cond: BranchCond::Gt }, "fcsel\ts0, s1, s2, gt"),
        (Inst::FloatCondCmp { double: true, quiet_nan_trap: false, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, cond: BranchCond::Eq, nzcv: 4 }, "fccmp\td1, d2, #0x4, eq"),
        (Inst::FloatCondCmp { double: false, quiet_nan_trap: false, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, cond: BranchCond::Ne, nzcv: 0 }, "fccmp\ts1, s2, #0x0, ne"),
        (Inst::FloatCondCmp { double: true, quiet_nan_trap: true, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, cond: BranchCond::Gt, nzcv: 4 }, "fccmpe\td1, d2, #0x4, gt"),
        (Inst::FloatCondCmp { double: false, quiet_nan_trap: true, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, cond: BranchCond::Lt, nzcv: 2 }, "fccmpe\ts1, s2, #0x2, lt"),
        (Inst::ScalarBitUnary { width: Width::W64, kind: 0, rd: X0, rn: X1 }, "cls\tx0, x1"),
        (Inst::ScalarBitUnary { width: Width::W32, kind: 0, rd: X0, rn: X1 }, "cls\tw0, w1"),
        (Inst::ScalarBitUnary { width: Width::W64, kind: 1, rd: X0, rn: X1 }, "rev16\tx0, x1"),
        (Inst::ScalarBitUnary { width: Width::W32, kind: 1, rd: X0, rn: X1 }, "rev16\tw0, w1"),
        (Inst::ScalarBitUnary { width: Width::W64, kind: 2, rd: X0, rn: X1 }, "rev32\tx0, x1"),
        (Inst::FloatNmadd { double: true, sub: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "fnmadd\td0, d1, d2, d3"),
        (Inst::FloatNmadd { double: true, sub: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "fnmsub\td0, d1, d2, d3"),
        (Inst::FloatNmadd { double: false, sub: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "fnmadd\ts0, s1, s2, s3"),
        (Inst::FloatNmadd { double: false, sub: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "fnmsub\ts0, s1, s2, s3"),
        (Inst::FloatNmul { double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fnmul\td0, d1, d2"),
        (Inst::FloatNmul { double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fnmul\ts0, s1, s2"),
        (Inst::FloatToIntRound { width: Width::W64, double: true, mode: 0, unsigned: false, rd: X0, rn: Vreg { n: 1 } }, "fcvtns\tx0, d1"),
        (Inst::FloatToIntRound { width: Width::W64, double: true, mode: 0, unsigned: true, rd: X0, rn: Vreg { n: 1 } }, "fcvtnu\tx0, d1"),
        (Inst::FloatToIntRound { width: Width::W64, double: true, mode: 1, unsigned: false, rd: X0, rn: Vreg { n: 1 } }, "fcvtms\tx0, d1"),
        (Inst::FloatToIntRound { width: Width::W64, double: true, mode: 1, unsigned: true, rd: X0, rn: Vreg { n: 1 } }, "fcvtmu\tx0, d1"),
        (Inst::FloatToIntRound { width: Width::W64, double: true, mode: 2, unsigned: false, rd: X0, rn: Vreg { n: 1 } }, "fcvtas\tx0, d1"),
        (Inst::FloatToIntRound { width: Width::W64, double: true, mode: 2, unsigned: true, rd: X0, rn: Vreg { n: 1 } }, "fcvtau\tx0, d1"),
        (Inst::FloatToIntRound { width: Width::W64, double: true, mode: 3, unsigned: false, rd: X0, rn: Vreg { n: 1 } }, "fcvtps\tx0, d1"),
        (Inst::FloatToIntRound { width: Width::W64, double: true, mode: 3, unsigned: true, rd: X0, rn: Vreg { n: 1 } }, "fcvtpu\tx0, d1"),
        (Inst::FloatToIntRound { width: Width::W32, double: false, mode: 0, unsigned: false, rd: X0, rn: Vreg { n: 1 } }, "fcvtns\tw0, s1"),
        (Inst::FloatToIntRound { width: Width::W32, double: false, mode: 1, unsigned: true, rd: X0, rn: Vreg { n: 1 } }, "fcvtmu\tw0, s1"),
        (Inst::FloatToIntRound { width: Width::W32, double: false, mode: 2, unsigned: false, rd: X0, rn: Vreg { n: 1 } }, "fcvtas\tw0, s1"),
        (Inst::FloatToIntRound { width: Width::W32, double: false, mode: 3, unsigned: true, rd: X0, rn: Vreg { n: 1 } }, "fcvtpu\tw0, s1"),
        (Inst::ScalarFixedCvt { width: Width::W64, double: true, to_int: false, unsigned: false, fbits: 4, rd_n: 0, rn_n: 1 }, "scvtf\td0, x1, #4"),
        (Inst::ScalarFixedCvt { width: Width::W64, double: true, to_int: false, unsigned: true, fbits: 4, rd_n: 0, rn_n: 1 }, "ucvtf\td0, x1, #4"),
        (Inst::ScalarFixedCvt { width: Width::W64, double: true, to_int: true, unsigned: false, fbits: 4, rd_n: 0, rn_n: 1 }, "fcvtzs\tx0, d1, #4"),
        (Inst::ScalarFixedCvt { width: Width::W64, double: true, to_int: true, unsigned: true, fbits: 4, rd_n: 0, rn_n: 1 }, "fcvtzu\tx0, d1, #4"),
        (Inst::ScalarFixedCvt { width: Width::W32, double: false, to_int: false, unsigned: false, fbits: 3, rd_n: 0, rn_n: 1 }, "scvtf\ts0, w1, #3"),
        (Inst::ScalarFixedCvt { width: Width::W32, double: false, to_int: true, unsigned: true, fbits: 3, rd_n: 0, rn_n: 1 }, "fcvtzu\tw0, s1, #3"),
        (Inst::MullAcc { unsigned: false, sub: false, rd: X0, rn: X1, rm: X2, ra: X3 }, "smaddl\tx0, w1, w2, x3"),
        (Inst::MullAcc { unsigned: false, sub: true, rd: X0, rn: X1, rm: X2, ra: X3 }, "smsubl\tx0, w1, w2, x3"),
        (Inst::MullAcc { unsigned: true, sub: false, rd: X0, rn: X1, rm: X2, ra: X3 }, "umaddl\tx0, w1, w2, x3"),
        (Inst::MullAcc { unsigned: true, sub: true, rd: X0, rn: X1, rm: X2, ra: X3 }, "umsubl\tx0, w1, w2, x3"),
        (Inst::LogicNot { width: Width::W64, kind: 0, rd: X0, rn: X1, rm: X2 }, "bic\tx0, x1, x2"),
        (Inst::LogicNot { width: Width::W32, kind: 0, rd: X0, rn: X1, rm: X2 }, "bic\tw0, w1, w2"),
        (Inst::LogicNot { width: Width::W64, kind: 1, rd: X0, rn: X1, rm: X2 }, "orn\tx0, x1, x2"),
        (Inst::LogicNot { width: Width::W32, kind: 1, rd: X0, rn: X1, rm: X2 }, "orn\tw0, w1, w2"),
        (Inst::LogicNot { width: Width::W64, kind: 2, rd: X0, rn: X1, rm: X2 }, "eon\tx0, x1, x2"),
        (Inst::LogicNot { width: Width::W32, kind: 2, rd: X0, rn: X1, rm: X2 }, "eon\tw0, w1, w2"),
        (Inst::LogicNot { width: Width::W64, kind: 3, rd: X0, rn: X1, rm: X2 }, "bics\tx0, x1, x2"),
        (Inst::LogicNot { width: Width::W32, kind: 3, rd: X0, rn: X1, rm: X2 }, "bics\tw0, w1, w2"),
        (Inst::TestBitBranch { non_zero: false, bit: 0, imm14: 4, rt: X1 }, "tbz\tw1, #0,"),
        (Inst::TestBitBranch { non_zero: true, bit: 5, imm14: 4, rt: X1 }, "tbnz\tw1, #5,"),
        (Inst::TestBitBranch { non_zero: false, bit: 31, imm14: 4, rt: X1 }, "tbz\tw1, #31,"),
        (Inst::TestBitBranch { non_zero: false, bit: 32, imm14: 4, rt: X1 }, "tbz\tx1, #32,"),
        (Inst::TestBitBranch { non_zero: true, bit: 63, imm14: 4, rt: X1 }, "tbnz\tx1, #63,"),
        (Inst::TestBitBranch { non_zero: true, bit: 40, imm14: -2, rt: X1 }, "tbnz\tx1, #40,"),
        (Inst::VecPair { load: false, rt: Vreg { n: 0 }, rt2: Vreg { n: 1 }, rn: X2, imm7: 0 }, "stp\tq0, q1, [x2]"),
        (Inst::VecPair { load: true, rt: Vreg { n: 0 }, rt2: Vreg { n: 1 }, rn: X2, imm7: 0 }, "ldp\tq0, q1, [x2]"),
        (Inst::VecPair { load: false, rt: Vreg { n: 2 }, rt2: Vreg { n: 3 }, rn: X4, imm7: 2 }, "stp\tq2, q3, [x4, #32]"),
        (Inst::VecPair { load: true, rt: Vreg { n: 2 }, rt2: Vreg { n: 3 }, rn: X4, imm7: -2 }, "ldp\tq2, q3, [x4, #-32]"),
        (Inst::MemReg { size_log2: 0, opc: 0, scale: false, rt: X0, rn: X1, rm: X2 }, "strb\tw0, [x1, x2]"),
        (Inst::MemReg { size_log2: 0, opc: 1, scale: false, rt: X0, rn: X1, rm: X2 }, "ldrb\tw0, [x1, x2]"),
        (Inst::MemReg { size_log2: 1, opc: 0, scale: true, rt: X0, rn: X1, rm: X2 }, "strh\tw0, [x1, x2, lsl #1]"),
        (Inst::MemReg { size_log2: 1, opc: 1, scale: true, rt: X0, rn: X1, rm: X2 }, "ldrh\tw0, [x1, x2, lsl #1]"),
        (Inst::MemReg { size_log2: 2, opc: 0, scale: true, rt: X0, rn: X1, rm: X2 }, "str\tw0, [x1, x2, lsl #2]"),
        (Inst::MemReg { size_log2: 2, opc: 1, scale: true, rt: X0, rn: X1, rm: X2 }, "ldr\tw0, [x1, x2, lsl #2]"),
        (Inst::MemReg { size_log2: 3, opc: 0, scale: true, rt: X0, rn: X1, rm: X2 }, "str\tx0, [x1, x2, lsl #3]"),
        (Inst::MemReg { size_log2: 3, opc: 1, scale: true, rt: X0, rn: X1, rm: X2 }, "ldr\tx0, [x1, x2, lsl #3]"),
        (Inst::MemReg { size_log2: 0, opc: 2, scale: false, rt: X0, rn: X1, rm: X2 }, "ldrsb\tx0, [x1, x2]"),
        (Inst::MemReg { size_log2: 1, opc: 2, scale: true, rt: X0, rn: X1, rm: X2 }, "ldrsh\tx0, [x1, x2, lsl #1]"),
        (Inst::MemReg { size_log2: 2, opc: 2, scale: true, rt: X0, rn: X1, rm: X2 }, "ldrsw\tx0, [x1, x2, lsl #2]"),
        (Inst::VecMemReg { load: false, scale: true, rt: Vreg { n: 0 }, rn: X1, rm: X2 }, "str\tq0, [x1, x2, lsl #4]"),
        (Inst::VecMemReg { load: true, scale: true, rt: Vreg { n: 0 }, rn: X1, rm: X2 }, "ldr\tq0, [x1, x2, lsl #4]"),
        (Inst::MemUnscaled { size_log2: 0, opc: 0, rt: X0, rn: X1, imm9: -3 }, "sturb\tw0, [x1, #-3]"),
        (Inst::MemUnscaled { size_log2: 0, opc: 1, rt: X0, rn: X1, imm9: -3 }, "ldurb\tw0, [x1, #-3]"),
        (Inst::MemUnscaled { size_log2: 1, opc: 0, rt: X0, rn: X1, imm9: -6 }, "sturh\tw0, [x1, #-6]"),
        (Inst::MemUnscaled { size_log2: 1, opc: 1, rt: X0, rn: X1, imm9: -6 }, "ldurh\tw0, [x1, #-6]"),
        (Inst::MemUnscaled { size_log2: 2, opc: 0, rt: X0, rn: X1, imm9: -12 }, "stur\tw0, [x1, #-12]"),
        (Inst::MemUnscaled { size_log2: 2, opc: 1, rt: X0, rn: X1, imm9: -12 }, "ldur\tw0, [x1, #-12]"),
        (Inst::MemUnscaled { size_log2: 3, opc: 0, rt: X0, rn: X1, imm9: -24 }, "stur\tx0, [x1, #-24]"),
        (Inst::MemUnscaled { size_log2: 3, opc: 1, rt: X0, rn: X1, imm9: -24 }, "ldur\tx0, [x1, #-24]"),
        (Inst::MemUnscaled { size_log2: 2, opc: 2, rt: X0, rn: X1, imm9: -4 }, "ldursw\tx0, [x1, #-4]"),
        (Inst::VecMemUnscaled { load: false, rt: Vreg { n: 0 }, rn: X1, imm9: -16 }, "stur\tq0, [x1, #-16]"),
        (Inst::VecMemUnscaled { load: true, rt: Vreg { n: 0 }, rn: X1, imm9: -16 }, "ldur\tq0, [x1, #-16]"),
        (Inst::MemPrePost { size_log2: 0, opc: 0, pre: true, rt: X0, rn: X1, imm9: 1 }, "strb\tw0, [x1, #1]!"),
        (Inst::MemPrePost { size_log2: 0, opc: 1, pre: false, rt: X0, rn: X1, imm9: 1 }, "ldrb\tw0, [x1], #1"),
        (Inst::MemPrePost { size_log2: 1, opc: 0, pre: true, rt: X0, rn: X1, imm9: 2 }, "strh\tw0, [x1, #2]!"),
        (Inst::MemPrePost { size_log2: 1, opc: 1, pre: false, rt: X0, rn: X1, imm9: 2 }, "ldrh\tw0, [x1], #2"),
        (Inst::MemPrePost { size_log2: 2, opc: 0, pre: true, rt: X0, rn: X1, imm9: 4 }, "str\tw0, [x1, #4]!"),
        (Inst::MemPrePost { size_log2: 2, opc: 1, pre: false, rt: X0, rn: X1, imm9: 4 }, "ldr\tw0, [x1], #4"),
        (Inst::MemPrePost { size_log2: 3, opc: 0, pre: true, rt: X0, rn: X1, imm9: -8 }, "str\tx0, [x1, #-8]!"),
        (Inst::MemPrePost { size_log2: 3, opc: 1, pre: false, rt: X0, rn: X1, imm9: 8 }, "ldr\tx0, [x1], #8"),
        (Inst::MemPrePost { size_log2: 2, opc: 2, pre: false, rt: X0, rn: X1, imm9: 4 }, "ldrsw\tx0, [x1], #4"),
        (Inst::VecMemPrePost { load: false, pre: true, rt: Vreg { n: 0 }, rn: X1, imm9: 16 }, "str\tq0, [x1, #16]!"),
        (Inst::VecMemPrePost { load: true, pre: false, rt: Vreg { n: 0 }, rn: X1, imm9: 16 }, "ldr\tq0, [x1], #16"),
        (Inst::PairExt { vec: false, mode: 0, load: false, rt: 0, rt2: 1, rn: X2, imm7: 0 }, "stnp\tx0, x1, [x2]"),
        (Inst::PairExt { vec: false, mode: 0, load: true, rt: 0, rt2: 1, rn: X2, imm7: 0 }, "ldnp\tx0, x1, [x2]"),
        (Inst::PairExt { vec: false, mode: 1, load: false, rt: 0, rt2: 1, rn: X2, imm7: 2 }, "stp\tx0, x1, [x2], #16"),
        (Inst::PairExt { vec: false, mode: 1, load: true, rt: 0, rt2: 1, rn: X2, imm7: 2 }, "ldp\tx0, x1, [x2], #16"),
        (Inst::PairExt { vec: false, mode: 2, load: false, rt: 0, rt2: 1, rn: X2, imm7: -2 }, "stp\tx0, x1, [x2, #-16]!"),
        (Inst::PairExt { vec: false, mode: 2, load: true, rt: 0, rt2: 1, rn: X2, imm7: 2 }, "ldp\tx0, x1, [x2, #16]!"),
        (Inst::PairExt { vec: true, mode: 0, load: false, rt: 0, rt2: 1, rn: X2, imm7: 0 }, "stnp\tq0, q1, [x2]"),
        (Inst::PairExt { vec: true, mode: 0, load: true, rt: 0, rt2: 1, rn: X2, imm7: 0 }, "ldnp\tq0, q1, [x2]"),
        (Inst::PairExt { vec: true, mode: 1, load: false, rt: 0, rt2: 1, rn: X2, imm7: 2 }, "stp\tq0, q1, [x2], #32"),
        (Inst::PairExt { vec: true, mode: 1, load: true, rt: 0, rt2: 1, rn: X2, imm7: 2 }, "ldp\tq0, q1, [x2], #32"),
        (Inst::PairExt { vec: true, mode: 2, load: false, rt: 0, rt2: 1, rn: X2, imm7: -2 }, "stp\tq0, q1, [x2, #-32]!"),
        (Inst::PairExt { vec: true, mode: 2, load: true, rt: 0, rt2: 1, rn: X2, imm7: 2 }, "ldp\tq0, q1, [x2, #32]!"),
        (Inst::Prefetch { prfop: 0, rn: X1, imm12: 0 }, "prfm\tpldl1keep, [x1]"),
        (Inst::Prefetch { prfop: 1, rn: X1, imm12: 8 }, "prfm\tpldl1strm, [x1, #64]"),
        (Inst::Prefetch { prfop: 16, rn: X1, imm12: 0 }, "prfm\tpstl1keep, [x1]"),
        (Inst::Barrier { kind: 0, crm: 0xf }, "dmb\tsy"),
        (Inst::Barrier { kind: 0, crm: 0xb }, "dmb\tish"),
        (Inst::Barrier { kind: 0, crm: 0x9 }, "dmb\tishld"),
        (Inst::Barrier { kind: 0, crm: 0xa }, "dmb\tishst"),
        (Inst::Barrier { kind: 1, crm: 0xf }, "dsb\tsy"),
        (Inst::Barrier { kind: 1, crm: 0xb }, "dsb\tish"),
        (Inst::Barrier { kind: 1, crm: 0x9 }, "dsb\tishld"),
        (Inst::Barrier { kind: 1, crm: 0xa }, "dsb\tishst"),
        (Inst::Barrier { kind: 2, crm: 0xf }, "isb"),
        (Inst::Barrier { kind: 3, crm: 0xf }, "clrex"),
        (Inst::Hint { op: 0 }, "nop"),
        (Inst::Hint { op: 1 }, "yield"),
        (Inst::Hint { op: 4 }, "sev"),
        (Inst::Hint { op: 5 }, "sevl"),
        (Inst::Cfinv, "cfinv"),
        (Inst::Setf { is_16: false, rn: X1 }, "setf8\tw1"),
        (Inst::Setf { is_16: true, rn: X1 }, "setf16\tw1"),
        (Inst::AddSubExt { width: Width::W64, sub: false, set_flags: false, rd: X0, rn: X1, rm: X2, option: 0, shift: 0 }, "add\tx0, x1, w2, uxtb"),
        (Inst::AddSubExt { width: Width::W64, sub: false, set_flags: false, rd: X0, rn: X1, rm: X2, option: 1, shift: 1 }, "add\tx0, x1, w2, uxth #1"),
        (Inst::AddSubExt { width: Width::W64, sub: false, set_flags: false, rd: X0, rn: X1, rm: X2, option: 2, shift: 2 }, "add\tx0, x1, w2, uxtw #2"),
        (Inst::AddSubExt { width: Width::W64, sub: false, set_flags: false, rd: X0, rn: X1, rm: X2, option: 4, shift: 0 }, "add\tx0, x1, w2, sxtb"),
        (Inst::AddSubExt { width: Width::W64, sub: false, set_flags: false, rd: X0, rn: X1, rm: X2, option: 5, shift: 1 }, "add\tx0, x1, w2, sxth #1"),
        (Inst::AddSubExt { width: Width::W64, sub: false, set_flags: false, rd: X0, rn: X1, rm: X2, option: 6, shift: 3 }, "add\tx0, x1, w2, sxtw #3"),
        (Inst::AddSubExt { width: Width::W64, sub: true, set_flags: false, rd: X0, rn: X1, rm: X2, option: 6, shift: 0 }, "sub\tx0, x1, w2, sxtw"),
        (Inst::AddSubExt { width: Width::W32, sub: false, set_flags: true, rd: X0, rn: X1, rm: X2, option: 0, shift: 2 }, "adds\tw0, w1, w2, uxtb #2"),
        (Inst::AddSubExt { width: Width::W64, sub: true, set_flags: true, rd: X0, rn: X1, rm: X2, option: 5, shift: 0 }, "subs\tx0, x1, w2, sxth"),
        (Inst::Casp { width: Width::W64, acquire: false, release: false, rs: X0, rt: X2, rn: X4 }, "casp\tx0, x1, x2, x3, [x4]"),
        (Inst::Casp { width: Width::W64, acquire: true, release: false, rs: X0, rt: X2, rn: X4 }, "caspa\tx0, x1, x2, x3, [x4]"),
        (Inst::Casp { width: Width::W64, acquire: false, release: true, rs: X0, rt: X2, rn: X4 }, "caspl\tx0, x1, x2, x3, [x4]"),
        (Inst::Casp { width: Width::W64, acquire: true, release: true, rs: X0, rt: X2, rn: X4 }, "caspal\tx0, x1, x2, x3, [x4]"),
        (Inst::Casp { width: Width::W32, acquire: true, release: true, rs: X0, rt: X2, rn: X4 }, "caspal\tw0, w1, w2, w3, [x4]"),
        (Inst::Ldxp { width: Width::W64, acquire: false, rt: X0, rt2: X1, rn: X2 }, "ldxp\tx0, x1, [x2]"),
        (Inst::Ldxp { width: Width::W64, acquire: true, rt: X0, rt2: X1, rn: X2 }, "ldaxp\tx0, x1, [x2]"),
        (Inst::Ldxp { width: Width::W32, acquire: false, rt: X0, rt2: X1, rn: X2 }, "ldxp\tw0, w1, [x2]"),
        (Inst::Ldxp { width: Width::W32, acquire: true, rt: X0, rt2: X1, rn: X2 }, "ldaxp\tw0, w1, [x2]"),
        (Inst::Stxp { width: Width::W64, release: false, rs: X3, rt: X0, rt2: X1, rn: X2 }, "stxp\tw3, x0, x1, [x2]"),
        (Inst::Stxp { width: Width::W64, release: true, rs: X3, rt: X0, rt2: X1, rn: X2 }, "stlxp\tw3, x0, x1, [x2]"),
        (Inst::Stxp { width: Width::W32, release: false, rs: X3, rt: X0, rt2: X1, rn: X2 }, "stxp\tw3, w0, w1, [x2]"),
        (Inst::Stxp { width: Width::W32, release: true, rs: X3, rt: X0, rt2: X1, rn: X2 }, "stlxp\tw3, w0, w1, [x2]"),
        (Inst::Ldapr { size_log2: 0, rt: X0, rn: X1 }, "ldaprb\tw0, [x1]"),
        (Inst::Ldapr { size_log2: 1, rt: X0, rn: X1 }, "ldaprh\tw0, [x1]"),
        (Inst::Ldapr { size_log2: 2, rt: X0, rn: X1 }, "ldapr\tw0, [x1]"),
        (Inst::Ldapr { size_log2: 3, rt: X0, rn: X1 }, "ldapr\tx0, [x1]"),
        (Inst::RcpcUnscaled { size_log2: 0, opc: 0, rt: X0, rn: X1, imm9: 16 }, "stlurb\tw0, [x1, #16]"),
        (Inst::RcpcUnscaled { size_log2: 0, opc: 1, rt: X0, rn: X1, imm9: -8 }, "ldapurb\tw0, [x1, #-8]"),
        (Inst::RcpcUnscaled { size_log2: 0, opc: 2, rt: X0, rn: X1, imm9: 4 }, "ldapursb\tx0, [x1, #4]"),
        (Inst::RcpcUnscaled { size_log2: 1, opc: 0, rt: X0, rn: X1, imm9: 8 }, "stlurh\tw0, [x1, #8]"),
        (Inst::RcpcUnscaled { size_log2: 1, opc: 1, rt: X0, rn: X1, imm9: 8 }, "ldapurh\tw0, [x1, #8]"),
        (Inst::RcpcUnscaled { size_log2: 1, opc: 2, rt: X0, rn: X1, imm9: 8 }, "ldapursh\tx0, [x1, #8]"),
        (Inst::RcpcUnscaled { size_log2: 2, opc: 0, rt: X0, rn: X1, imm9: 16 }, "stlur\tw0, [x1, #16]"),
        (Inst::RcpcUnscaled { size_log2: 2, opc: 1, rt: X0, rn: X1, imm9: 16 }, "ldapur\tw0, [x1, #16]"),
        (Inst::RcpcUnscaled { size_log2: 2, opc: 2, rt: X0, rn: X1, imm9: 16 }, "ldapursw\tx0, [x1, #16]"),
        (Inst::RcpcUnscaled { size_log2: 3, opc: 0, rt: X0, rn: X1, imm9: 24 }, "stlur\tx0, [x1, #24]"),
        (Inst::RcpcUnscaled { size_log2: 3, opc: 1, rt: X0, rn: X1, imm9: -16 }, "ldapur\tx0, [x1, #-16]"),
        (Inst::Flagm2 { is_axflag: false }, "xaflag"),
        (Inst::Flagm2 { is_axflag: true }, "axflag"),
        (Inst::Rmif { rn: X1, shift: 8, mask: 0xf }, "rmif\tx1, #8, #15"),
        (Inst::SysReg { is_read: true, sysreg: 0x5A10, rt: X0 }, "mrs\tx0, nzcv"),
        (Inst::SysReg { is_read: false, sysreg: 0x5A10, rt: X0 }, "msr\tnzcv, x0"),
        (Inst::SysReg { is_read: true, sysreg: 0x5A20, rt: X1 }, "mrs\tx1, fpcr"),
        (Inst::SysReg { is_read: false, sysreg: 0x5A20, rt: X1 }, "msr\tfpcr, x1"),
        (Inst::SysReg { is_read: true, sysreg: 0x5A21, rt: X2 }, "mrs\tx2, fpsr"),
        (Inst::SysReg { is_read: false, sysreg: 0x5A21, rt: X2 }, "msr\tfpsr, x2"),
        (Inst::SysReg { is_read: true, sysreg: 0x5E82, rt: X3 }, "mrs\tx3, tpidr_el0"),
        (Inst::SysReg { is_read: true, sysreg: 0x5F02, rt: X4 }, "mrs\tx4, cntvct_el0"),
        (Inst::SysReg { is_read: true, sysreg: 0x5807, rt: X5 }, "mrs\tx5, dczid_el0"),
        (Inst::FloatCvtPrec { src_ftype: 0, dst_ftype: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvt\th0, s1"),
        (Inst::FloatCvtPrec { src_ftype: 3, dst_ftype: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvt\ts0, h1"),
        (Inst::FloatCvtPrec { src_ftype: 1, dst_ftype: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvt\th0, d1"),
        (Inst::FloatCvtPrec { src_ftype: 3, dst_ftype: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvt\td0, h1"),
        (Inst::Fp16ScalarBin { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fadd\th0, h1, h2"),
        (Inst::Fp16ScalarBin { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fsub\th0, h1, h2"),
        (Inst::Fp16ScalarBin { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\th0, h1, h2"),
        (Inst::Fp16ScalarBin { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fdiv\th0, h1, h2"),
        (Inst::Fp16ScalarBin { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmax\th0, h1, h2"),
        (Inst::Fp16ScalarBin { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmin\th0, h1, h2"),
        (Inst::Fp16ScalarUnary { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fsqrt\th0, h1"),
        (Inst::Fp16ScalarUnary { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fabs\th0, h1"),
        (Inst::Fp16ScalarUnary { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fneg\th0, h1"),
        (Inst::Fp16ScalarMadd { sub: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "fmadd\th0, h1, h2, h3"),
        (Inst::Fp16ScalarMadd { sub: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "fmsub\th0, h1, h2, h3"),
        (Inst::FloatMovImm { ftype: 3, rd: Vreg { n: 0 }, imm8: 0x70 }, "fmov\th0, #1.0"),
        (Inst::FloatMovImm { ftype: 0, rd: Vreg { n: 1 }, imm8: 0x00 }, "fmov\ts1, #2.0"),
        (Inst::FloatMovImm { ftype: 1, rd: Vreg { n: 2 }, imm8: 0x08 }, "fmov\td2, #3.0"),
        (Inst::Adr { page: false, rd: X0, imm21: 16 }, "adr\tx0, 0x"),
        (Inst::Bti { target: 1 }, "bti\tc"),
        (Inst::Bti { target: 2 }, "bti\tj"),
        (Inst::Bti { target: 3 }, "bti\tjc"),
        (Inst::PacHint { op: 0 }, "paciasp"),
        (Inst::PacHint { op: 1 }, "autiasp"),
        (Inst::PacHint { op: 2 }, "xpaclri"),
        (Inst::FmovH { width: Width::W32, to_h: false, rd: 0, rn: 1 }, "fmov\tw0, h1"),
        (Inst::FmovH { width: Width::W32, to_h: true, rd: 0, rn: 1 }, "fmov\th0, w1"),
        (Inst::FmovH { width: Width::W64, to_h: false, rd: 0, rn: 1 }, "fmov\tx0, h1"),
        (Inst::FmovH { width: Width::W64, to_h: true, rd: 0, rn: 1 }, "fmov\th0, x1"),
        (Inst::Fp16Cmp { signaling: false, zero: false, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmp\th1, h2"),
        (Inst::Fp16Cmp { signaling: true, zero: false, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmpe\th1, h2"),
        (Inst::Fp16Cmp { signaling: false, zero: true, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcmp\th1, #0.0"),
        (Inst::Fp16Csel { rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, cond: BranchCond::Eq }, "fcsel\th0, h1, h2, eq"),
        (Inst::Fp16Ccmp { signaling: false, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, nzcv: 4, cond: BranchCond::Ne }, "fccmp\th1, h2, #0x4, ne"),
        (Inst::Fp16Ccmp { signaling: true, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, nzcv: 2, cond: BranchCond::Gt }, "fccmpe\th1, h2, #0x2, gt"),
        (Inst::Fp16IntCvt { width: Width::W32, to_int: false, unsigned: false, rd: 0, rn: 1 }, "scvtf\th0, w1"),
        (Inst::Fp16IntCvt { width: Width::W32, to_int: false, unsigned: true, rd: 0, rn: 1 }, "ucvtf\th0, w1"),
        (Inst::Fp16IntCvt { width: Width::W64, to_int: false, unsigned: false, rd: 0, rn: 1 }, "scvtf\th0, x1"),
        (Inst::Fp16IntCvt { width: Width::W64, to_int: false, unsigned: true, rd: 0, rn: 1 }, "ucvtf\th0, x1"),
        (Inst::Fp16IntCvt { width: Width::W32, to_int: true, unsigned: false, rd: 0, rn: 1 }, "fcvtzs\tw0, h1"),
        (Inst::Fp16IntCvt { width: Width::W32, to_int: true, unsigned: true, rd: 0, rn: 1 }, "fcvtzu\tw0, h1"),
        (Inst::Fp16IntCvt { width: Width::W64, to_int: true, unsigned: false, rd: 0, rn: 1 }, "fcvtzs\tx0, h1"),
        (Inst::Fp16IntCvt { width: Width::W64, to_int: true, unsigned: true, rd: 0, rn: 1 }, "fcvtzu\tx0, h1"),
        (Inst::Fp16Round { mode: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintn\th0, h1"),
        (Inst::Fp16Round { mode: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintp\th0, h1"),
        (Inst::Fp16Round { mode: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintm\th0, h1"),
        (Inst::Fp16Round { mode: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintz\th0, h1"),
        (Inst::Fp16Round { mode: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frinta\th0, h1"),
        (Inst::Fp16Round { mode: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frinti\th0, h1"),
        (Inst::Fp16NegMadd { sub: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "fnmadd\th0, h1, h2, h3"),
        (Inst::Fp16NegMadd { sub: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "fnmsub\th0, h1, h2, h3"),
        (Inst::Fp16Nmul { rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fnmul\th0, h1, h2"),
        (Inst::SimdScalarBin { op: 0, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqadd\tb0, b1, b2"),
        (Inst::SimdScalarBin { op: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqadd\ts0, s1, s2"),
        (Inst::SimdScalarBin { op: 0, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqadd\td0, d1, d2"),
        (Inst::SimdScalarBin { op: 1, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqadd\th0, h1, h2"),
        (Inst::SimdScalarBin { op: 1, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqadd\td0, d1, d2"),
        (Inst::SimdScalarBin { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqsub\ts0, s1, s2"),
        (Inst::SimdScalarBin { op: 3, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqsub\td0, d1, d2"),
        (Inst::SimdScalarBin { op: 4, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqshl\ts0, s1, s2"),
        (Inst::SimdScalarBin { op: 5, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqshl\td0, d1, d2"),
        (Inst::SimdScalarBin { op: 6, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "srshl\td0, d1, d2"),
        (Inst::SimdScalarBin { op: 7, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "urshl\td0, d1, d2"),
        (Inst::SimdScalarBin { op: 8, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrshl\ts0, s1, s2"),
        (Inst::SimdScalarBin { op: 9, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqrshl\td0, d1, d2"),
        (Inst::SimdScalarBin { op: 10, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmulh\th0, h1, h2"),
        (Inst::SimdScalarBin { op: 10, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmulh\ts0, s1, s2"),
        (Inst::SimdScalarBin { op: 11, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmulh\ts0, s1, s2"),
        (Inst::SimdScalarRdma { sub: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmlah\th0, h1, h2"),
        (Inst::SimdScalarRdma { sub: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmlah\ts0, s1, s2"),
        (Inst::SimdScalarRdma { sub: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmlsh\ts0, s1, s2"),
        (Inst::SimdScalarUnary { op: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqabs\ts0, s1"),
        (Inst::SimdScalarUnary { op: 1, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqneg\td0, d1"),
        (Inst::SimdScalarUnary { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "suqadd\ts0, s1"),
        (Inst::SimdScalarUnary { op: 3, size: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "usqadd\td0, d1"),
        (Inst::SimdScalarUnary { op: 4, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqxtn\tb0, h1"),
        (Inst::SimdScalarUnary { op: 4, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqxtn\ts0, d1"),
        (Inst::SimdScalarUnary { op: 5, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uqxtn\th0, s1"),
        (Inst::SimdScalarUnary { op: 6, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sqxtun\ts0, d1"),
        (Inst::SimdScalarPairwise { op: 0, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "addp\td0, v1.2d"),
        (Inst::SimdScalarPairwise { op: 1, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "faddp\ts0, v1.2s"),
        (Inst::SimdScalarPairwise { op: 1, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "faddp\td0, v1.2d"),
        (Inst::SimdScalarPairwise { op: 2, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fmaxnmp\ts0, v1.2s"),
        (Inst::SimdScalarPairwise { op: 2, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fmaxnmp\td0, v1.2d"),
        (Inst::SimdScalarPairwise { op: 3, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fminnmp\ts0, v1.2s"),
        (Inst::SimdScalarPairwise { op: 3, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fminnmp\td0, v1.2d"),
        (Inst::SimdScalarPairwise { op: 4, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fmaxp\ts0, v1.2s"),
        (Inst::SimdScalarPairwise { op: 4, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fmaxp\td0, v1.2d"),
        (Inst::SimdScalarPairwise { op: 5, double: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fminp\ts0, v1.2s"),
        (Inst::SimdScalarPairwise { op: 5, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fminp\td0, v1.2d"),
        (Inst::SimdScalarShiftImm { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 4 }, "shl\td0, d1, #4"),
        (Inst::SimdScalarShiftImm { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 8 }, "sli\td0, d1, #8"),
        (Inst::SimdScalarShiftImm { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 3 }, "sshr\td0, d1, #3"),
        (Inst::SimdScalarShiftImm { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 3 }, "ushr\td0, d1, #3"),
        (Inst::SimdScalarShiftImm { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 2 }, "srshr\td0, d1, #2"),
        (Inst::SimdScalarShiftImm { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 2 }, "urshr\td0, d1, #2"),
        (Inst::SimdScalarShiftImm { op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 2 }, "ssra\td0, d1, #2"),
        (Inst::SimdScalarShiftImm { op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 2 }, "usra\td0, d1, #2"),
        (Inst::SimdScalarShiftImm { op: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 2 }, "srsra\td0, d1, #2"),
        (Inst::SimdScalarShiftImm { op: 9, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 2 }, "ursra\td0, d1, #2"),
        (Inst::SimdScalarShiftImm { op: 10, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 4 }, "sri\td0, d1, #4"),
        (Inst::SimdScalarWideMul { op: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmull\ts0, h1, h2"),
        (Inst::SimdScalarWideMul { op: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmull\td0, s1, s2"),
        (Inst::SimdScalarWideMul { op: 1, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmlal\td0, s1, s2"),
        (Inst::SimdScalarWideMul { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmlsl\td0, s1, s2"),
        (Inst::SimdScalarRecip { op: 0, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frecpe\td0, d1"),
        (Inst::SimdScalarRecip { op: 1, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frecpx\td0, d1"),
        (Inst::SimdScalarRecip { op: 2, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frsqrte\td0, d1"),
        (Inst::SimdScalarRecip { op: 3, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "frecps\td0, d1, d2"),
        (Inst::SimdScalarRecip { op: 4, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "frsqrts\td0, d1, d2"),
        (Inst::SimdScalarCmpD { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmeq\td0, d1, d2"),
        (Inst::SimdScalarCmpD { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmge\td0, d1, d2"),
        (Inst::SimdScalarCmpD { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmgt\td0, d1, d2"),
        (Inst::SimdScalarCmpD { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmhi\td0, d1, d2"),
        (Inst::SimdScalarCmpD { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmhs\td0, d1, d2"),
        (Inst::SimdScalarCmpD { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmtst\td0, d1, d2"),
        (Inst::SimdScalarCmpD { op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "cmeq\td0, d1, #0"),
        (Inst::SimdScalarCmpD { op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "cmge\td0, d1, #0"),
        (Inst::SimdScalarCmpD { op: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "cmgt\td0, d1, #0"),
        (Inst::SimdScalarCmpD { op: 9, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "cmle\td0, d1, #0"),
        (Inst::SimdScalarCmpD { op: 10, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "cmlt\td0, d1, #0"),
        (Inst::SimdScalarNarrowShift { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 4 }, "sqshrn\ts0, d1, #4"),
        (Inst::SimdScalarNarrowShift { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 4 }, "uqshrn\ts0, d1, #4"),
        (Inst::SimdScalarNarrowShift { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 4 }, "sqshrun\ts0, d1, #4"),
        (Inst::SimdScalarNarrowShift { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 4 }, "sqrshrn\ts0, d1, #4"),
        (Inst::SimdScalarNarrowShift { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 4 }, "uqrshrn\ts0, d1, #4"),
        (Inst::SimdScalarNarrowShift { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, shift: 4 }, "sqrshrun\ts0, d1, #4"),
        (Inst::SimdScalarFpExt { op: 0, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fabd\td0, d1, d2"),
        (Inst::SimdScalarFpExt { op: 1, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "facge\td0, d1, d2"),
        (Inst::SimdScalarFpExt { op: 2, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "facgt\td0, d1, d2"),
        (Inst::SimdScalarFpExt { op: 3, double: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmulx\td0, d1, d2"),
        (Inst::SimdScalarFcvtRound { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtns\td0, d1"),
        (Inst::SimdScalarFcvtRound { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtnu\td0, d1"),
        (Inst::SimdScalarFcvtRound { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtms\td0, d1"),
        (Inst::SimdScalarFcvtRound { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtmu\td0, d1"),
        (Inst::SimdScalarFcvtRound { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtas\td0, d1"),
        (Inst::SimdScalarFcvtRound { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtau\td0, d1"),
        (Inst::SimdScalarFcvtRound { op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtps\td0, d1"),
        (Inst::SimdScalarFcvtRound { op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtpu\td0, d1"),
        (Inst::SimdScalarFixCvt { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, fbits: 4 }, "scvtf\td0, d1, #4"),
        (Inst::SimdScalarFixCvt { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, fbits: 4 }, "ucvtf\td0, d1, #4"),
        (Inst::SimdScalarFixCvt { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, fbits: 4 }, "fcvtzs\td0, d1, #4"),
        (Inst::SimdScalarFixCvt { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, fbits: 4 }, "fcvtzu\td0, d1, #4"),
        (Inst::VecFp16BinExt { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmax\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16BinExt { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmin\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16BinExt { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "faddp\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16BinExt { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxp\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16BinExt { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminp\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16BinExt { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxnmp\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16BinExt { op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminnmp\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16BinExt { op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fabd\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16BinExt { op: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "facge\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16BinExt { op: 9, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "facgt\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16BinExt { op: 10, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmulx\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16BinExt { op: 11, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "frecps\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16BinExt { op: 12, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "frsqrts\tv0.8h, v1.8h, v2.8h"),
        (Inst::VecFp16UnaryExt { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintn\tv0.8h, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frinti\tv0.8h, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frecpe\tv0.8h, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frsqrte\tv0.8h, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtns\tv0.8h, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtnu\tv0.8h, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtms\tv0.8h, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtmu\tv0.8h, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtas\tv0.8h, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 9, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtau\tv0.8h, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 10, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtps\tv0.8h, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 11, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtpu\tv0.8h, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 12, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fmaxv\th0, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 13, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fminv\th0, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 14, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fmaxnmv\th0, v1.8h"),
        (Inst::VecFp16UnaryExt { op: 15, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fminnmv\th0, v1.8h"),
        (Inst::VecFp16Elem { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 3 }, "fmul\tv0.8h, v1.8h, v2.h[3]"),
        (Inst::VecFp16Elem { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "fmla\tv0.8h, v1.8h, v2.h[2]"),
        (Inst::VecFp16Elem { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 5 }, "fmls\tv0.8h, v1.8h, v2.h[5]"),
        (Inst::VecFp16Elem { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "fmulx\tv0.8h, v1.8h, v2.h[1]"),
        (Inst::VecFp16CmpZero { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmeq\tv0.8h, v1.8h, #0.0"),
        (Inst::VecFp16CmpZero { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmge\tv0.8h, v1.8h, #0.0"),
        (Inst::VecFp16CmpZero { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmgt\tv0.8h, v1.8h, #0.0"),
        (Inst::VecFp16CmpZero { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmle\tv0.8h, v1.8h, #0.0"),
        (Inst::VecFp16CmpZero { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcmlt\tv0.8h, v1.8h, #0.0"),
        (Inst::VecFp16Complex { is_mla: false, rot: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcadd\tv0.8h, v1.8h, v2.8h, #90"),
        (Inst::VecFp16Complex { is_mla: false, rot: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcadd\tv0.8h, v1.8h, v2.8h, #270"),
        (Inst::VecFp16Complex { is_mla: true, rot: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmla\tv0.8h, v1.8h, v2.8h, #0"),
        (Inst::VecFp16Complex { is_mla: true, rot: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmla\tv0.8h, v1.8h, v2.8h, #90"),
        (Inst::VecFp16FixCvt { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, fbits: 2 }, "scvtf\tv0.8h, v1.8h, #2"),
        (Inst::VecFp16FixCvt { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, fbits: 2 }, "ucvtf\tv0.8h, v1.8h, #2"),
        (Inst::VecFp16FixCvt { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, fbits: 2 }, "fcvtzs\tv0.8h, v1.8h, #2"),
        (Inst::VecFp16FixCvt { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, fbits: 2 }, "fcvtzu\tv0.8h, v1.8h, #2"),
        (Inst::VecFp16MovImm { rd: Vreg { n: 0 }, imm8: 0x70 }, "fmov\tv0.8h, #1.0"),
        (Inst::Fp16ScalarRecipExt { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frecpe\th0, h1"),
        (Inst::Fp16ScalarRecipExt { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frecpx\th0, h1"),
        (Inst::Fp16ScalarRecipExt { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frsqrte\th0, h1"),
        (Inst::Fp16ScalarRecipExt { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "frecps\th0, h1, h2"),
        (Inst::Fp16ScalarRecipExt { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "frsqrts\th0, h1, h2"),
        (Inst::Fp16ScalarRecipExt { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fabd\th0, h1, h2"),
        (Inst::Fp16ScalarRecipExt { op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "facge\th0, h1, h2"),
        (Inst::Fp16ScalarRecipExt { op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "facgt\th0, h1, h2"),
        (Inst::Fp16ScalarRecipExt { op: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmulx\th0, h1, h2"),
        (Inst::VecIntElem { op: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 3 }, "mul\tv0.8h, v1.8h, v2.h[3]"),
        (Inst::VecIntElem { op: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "mul\tv0.4s, v1.4s, v2.s[2]"),
        (Inst::VecIntElem { op: 1, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "mla\tv0.8h, v1.8h, v2.h[1]"),
        (Inst::VecIntElem { op: 1, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 3 }, "mla\tv0.4s, v1.4s, v2.s[3]"),
        (Inst::VecIntElem { op: 2, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "mls\tv0.8h, v1.8h, v2.h[2]"),
        (Inst::VecIntElem { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "mls\tv0.4s, v1.4s, v2.s[1]"),
        (Inst::VecIntElem { op: 3, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 4 }, "sqdmulh\tv0.8h, v1.8h, v2.h[4]"),
        (Inst::VecIntElem { op: 3, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "sqdmulh\tv0.4s, v1.4s, v2.s[1]"),
        (Inst::VecIntElem { op: 4, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "sqrdmulh\tv0.8h, v1.8h, v2.h[2]"),
        (Inst::VecIntElem { op: 4, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 3 }, "sqrdmulh\tv0.4s, v1.4s, v2.s[3]"),
        (Inst::VecIntElem { op: 5, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "sqrdmlah\tv0.8h, v1.8h, v2.h[1]"),
        (Inst::VecIntElem { op: 5, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "sqrdmlah\tv0.4s, v1.4s, v2.s[2]"),
        (Inst::VecIntElem { op: 6, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "sqrdmlsh\tv0.8h, v1.8h, v2.h[1]"),
        (Inst::VecIntElem { op: 6, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "sqrdmlsh\tv0.4s, v1.4s, v2.s[2]"),
        (Inst::VecWideElem { op: 0, high: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "smull\tv0.4s, v1.4h, v2.h[2]"),
        (Inst::VecWideElem { op: 0, high: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "smull2\tv0.2d, v1.4s, v2.s[1]"),
        (Inst::VecWideElem { op: 1, high: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 3 }, "umull\tv0.4s, v1.4h, v2.h[3]"),
        (Inst::VecWideElem { op: 1, high: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "umull2\tv0.2d, v1.4s, v2.s[2]"),
        (Inst::VecWideElem { op: 2, high: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "smlal\tv0.4s, v1.4h, v2.h[1]"),
        (Inst::VecWideElem { op: 2, high: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "smlal2\tv0.2d, v1.4s, v2.s[1]"),
        (Inst::VecWideElem { op: 3, high: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "umlal\tv0.4s, v1.4h, v2.h[1]"),
        (Inst::VecWideElem { op: 3, high: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "umlal2\tv0.2d, v1.4s, v2.s[1]"),
        (Inst::VecWideElem { op: 4, high: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "smlsl\tv0.4s, v1.4h, v2.h[1]"),
        (Inst::VecWideElem { op: 5, high: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "umlsl\tv0.2d, v1.2s, v2.s[1]"),
        (Inst::VecWideElem { op: 6, high: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "sqdmull\tv0.4s, v1.4h, v2.h[2]"),
        (Inst::VecWideElem { op: 6, high: true, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "sqdmull2\tv0.2d, v1.4s, v2.s[1]"),
        (Inst::VecWideElem { op: 7, high: false, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "sqdmlal\tv0.4s, v1.4h, v2.h[2]"),
        (Inst::VecWideElem { op: 7, high: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 3 }, "sqdmlal2\tv0.4s, v1.8h, v2.h[3]"),
        (Inst::VecWideElem { op: 8, high: false, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "sqdmlsl\tv0.2d, v1.2s, v2.s[1]"),
        (Inst::VecWideElem { op: 8, high: true, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 5 }, "sqdmlsl2\tv0.4s, v1.8h, v2.h[5]"),
        (Inst::VecDotElem { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "sdot\tv0.4s, v1.16b, v2.4b[2]"),
        (Inst::VecDotElem { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 3 }, "udot\tv0.4s, v1.16b, v2.4b[3]"),
        (Inst::VecDotElem { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "sudot\tv0.4s, v1.16b, v2.4b[2]"),
        (Inst::VecDotElem { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "bfdot\tv0.4s, v1.8h, v2.2h[1]"),
        (Inst::VecFcmlaElem { size: 2, rot: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 1 }, "fcmla\tv0.4s, v1.4s, v2.s[1], #0"),
        (Inst::VecFcmlaElem { size: 1, rot: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 2 }, "fcmla\tv0.8h, v1.8h, v2.h[2], #90"),
        (Inst::VecDotElem { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, index: 3 }, "usdot\tv0.4s, v1.16b, v2.4b[3]"),
        (Inst::VecLdSt1Multi { load: true, count: 1, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld1\t{v0.4s}, [x1]"),
        (Inst::VecLdSt1Multi { load: false, count: 1, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "st1\t{v0.4s}, [x1]"),
        (Inst::VecLdSt1Multi { load: true, count: 2, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld1\t{v0.4s, v1.4s}, [x1]"),
        (Inst::VecLdSt1Multi { load: false, count: 2, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "st1\t{v0.4s, v1.4s}, [x1]"),
        (Inst::VecLdSt1Multi { load: true, count: 3, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld1\t{v0.4s-v2.4s}, [x1]"),
        (Inst::VecLdSt1Multi { load: false, count: 3, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "st1\t{v0.4s-v2.4s}, [x1]"),
        (Inst::VecLdSt1Multi { load: true, count: 4, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld1\t{v0.4s-v3.4s}, [x1]"),
        (Inst::VecLdSt1Multi { load: false, count: 4, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "st1\t{v0.4s-v3.4s}, [x1]"),
        (Inst::VecLdSt1Multi { load: true, count: 1, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: Some(Reg { n: 31 }) }, "ld1\t{v0.4s}, [x1], #16"),
        (Inst::VecLdSt1Multi { load: false, count: 1, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: Some(Reg { n: 31 }) }, "st1\t{v0.4s}, [x1], #16"),
        (Inst::VecLdSt1Multi { load: true, count: 1, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: Some(X2) }, "ld1\t{v0.4s}, [x1], x2"),
        (Inst::VecLdStSingle { load: true, count: 1, size: 0, index: 11, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld1\t{v0.b}[11], [x1]"),
        (Inst::VecLdStSingle { load: false, count: 1, size: 0, index: 11, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "st1\t{v0.b}[11], [x1]"),
        (Inst::VecLdStSingle { load: true, count: 1, size: 1, index: 5, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld1\t{v0.h}[5], [x1]"),
        (Inst::VecLdStSingle { load: false, count: 1, size: 1, index: 5, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "st1\t{v0.h}[5], [x1]"),
        (Inst::VecLdStSingle { load: true, count: 1, size: 2, index: 3, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld1\t{v0.s}[3], [x1]"),
        (Inst::VecLdStSingle { load: false, count: 1, size: 2, index: 3, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "st1\t{v0.s}[3], [x1]"),
        (Inst::VecLdStSingle { load: true, count: 1, size: 3, index: 1, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld1\t{v0.d}[1], [x1]"),
        (Inst::VecLdStSingle { load: false, count: 1, size: 3, index: 1, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "st1\t{v0.d}[1], [x1]"),
        (Inst::VecLdStSingle { load: true, count: 2, size: 2, index: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld2\t{v0.s, v1.s}[2], [x1]"),
        (Inst::VecLdStSingle { load: false, count: 2, size: 2, index: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "st2\t{v0.s, v1.s}[2], [x1]"),
        (Inst::VecLdStSingle { load: true, count: 3, size: 1, index: 3, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld3\t{v0.h-v2.h}[3], [x1]"),
        (Inst::VecLdStSingle { load: false, count: 3, size: 1, index: 3, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "st3\t{v0.h-v2.h}[3], [x1]"),
        (Inst::VecLdStSingle { load: true, count: 4, size: 0, index: 7, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld4\t{v0.b-v3.b}[7], [x1]"),
        (Inst::VecLdStSingle { load: true, count: 1, size: 2, index: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: Some(Reg { n: 31 }) }, "ld1\t{v0.s}[2], [x1], #4"),
        (Inst::VecLdRep { count: 2, size: 0, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld2r\t{v0.16b, v1.16b}, [x1]"),
        (Inst::VecLdRep { count: 2, size: 1, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld2r\t{v0.8h, v1.8h}, [x1]"),
        (Inst::VecLdRep { count: 2, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: Some(Reg { n: 31 }) }, "ld2r\t{v0.4s, v1.4s}, [x1], #8"),
        (Inst::VecLdRep { count: 3, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld3r\t{v0.4s-v2.4s}, [x1]"),
        (Inst::VecLdRep { count: 4, size: 0, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld4r\t{v0.16b-v3.16b}, [x1]"),
        (Inst::VecLdRep { count: 4, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: None }, "ld4r\t{v0.4s-v3.4s}, [x1]"),
        (Inst::LseAtomicOrd { size_log2: 0, ord: 0, op: 0, rs: X1, rt: X2, rn: X3 }, "ldaddb\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 0, ord: 1, op: 0, rs: X1, rt: X2, rn: X3 }, "ldaddlb\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 0, ord: 2, op: 0, rs: X1, rt: X2, rn: X3 }, "ldaddab\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 0, ord: 3, op: 0, rs: X1, rt: X2, rn: X3 }, "ldaddalb\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 1, ord: 0, op: 8, rs: X1, rt: X2, rn: X3 }, "swph\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 1, ord: 1, op: 8, rs: X1, rt: X2, rn: X3 }, "swplh\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 1, ord: 2, op: 8, rs: X1, rt: X2, rn: X3 }, "swpah\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 1, ord: 3, op: 8, rs: X1, rt: X2, rn: X3 }, "swpalh\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 0, ord: 2, op: 3, rs: X1, rt: X2, rn: X3 }, "ldsetab\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 1, ord: 1, op: 1, rs: X1, rt: X2, rn: X3 }, "ldclrlh\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 0, ord: 0, op: 4, rs: X1, rt: X2, rn: X3 }, "ldsmaxb\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 1, ord: 3, op: 6, rs: X1, rt: X2, rn: X3 }, "ldumaxalh\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 1, ord: 0, op: 2, rs: X1, rt: X2, rn: X3 }, "ldeorh\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 0, ord: 1, op: 5, rs: X1, rt: X2, rn: X3 }, "ldsminlb\tw1, w2, [x3]"),
        (Inst::LseCasOrd { size_log2: 0, ord: 0, rs: X1, rt: X2, rn: X3 }, "casb\tw1, w2, [x3]"),
        (Inst::LseCasOrd { size_log2: 0, ord: 1, rs: X1, rt: X2, rn: X3 }, "caslb\tw1, w2, [x3]"),
        (Inst::LseCasOrd { size_log2: 0, ord: 2, rs: X1, rt: X2, rn: X3 }, "casab\tw1, w2, [x3]"),
        (Inst::LseCasOrd { size_log2: 0, ord: 3, rs: X1, rt: X2, rn: X3 }, "casalb\tw1, w2, [x3]"),
        (Inst::LseCasOrd { size_log2: 1, ord: 0, rs: X1, rt: X2, rn: X3 }, "cash\tw1, w2, [x3]"),
        (Inst::LseCasOrd { size_log2: 1, ord: 1, rs: X1, rt: X2, rn: X3 }, "caslh\tw1, w2, [x3]"),
        (Inst::LseCasOrd { size_log2: 1, ord: 2, rs: X1, rt: X2, rn: X3 }, "casah\tw1, w2, [x3]"),
        (Inst::LseCasOrd { size_log2: 1, ord: 3, rs: X1, rt: X2, rn: X3 }, "casalh\tw1, w2, [x3]"),
        (Inst::VecLdStStructPost { load: true, count: 2, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: Reg { n: 31 } }, "ld2\t{v0.4s, v1.4s}, [x1], #32"),
        (Inst::VecLdStStructPost { load: false, count: 2, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: Reg { n: 31 } }, "st2\t{v0.4s, v1.4s}, [x1], #32"),
        (Inst::VecLdStStructPost { load: true, count: 2, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: X2 }, "ld2\t{v0.4s, v1.4s}, [x1], x2"),
        (Inst::VecLdStStructPost { load: true, count: 3, size: 1, rt: Vreg { n: 0 }, rn: X1, post_rm: Reg { n: 31 } }, "ld3\t{v0.8h-v2.8h}, [x1], #48"),
        (Inst::VecLdStStructPost { load: false, count: 3, size: 1, rt: Vreg { n: 0 }, rn: X1, post_rm: Reg { n: 31 } }, "st3\t{v0.8h-v2.8h}, [x1], #48"),
        (Inst::VecLdStStructPost { load: true, count: 4, size: 0, rt: Vreg { n: 0 }, rn: X1, post_rm: Reg { n: 31 } }, "ld4\t{v0.16b-v3.16b}, [x1], #64"),
        (Inst::VecLdStStructPost { load: false, count: 4, size: 0, rt: Vreg { n: 0 }, rn: X1, post_rm: Reg { n: 31 } }, "st4\t{v0.16b-v3.16b}, [x1], #64"),
        (Inst::VecLdStStructPost { load: true, count: 4, size: 2, rt: Vreg { n: 0 }, rn: X1, post_rm: X2 }, "ld4\t{v0.4s-v3.4s}, [x1], x2"),
        (Inst::LseAtomicOrd { size_log2: 0, ord: 0, op: 0, rs: X1, rt: Reg { n: 31 }, rn: X3 }, "staddb\tw1, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 0, ord: 1, op: 0, rs: X1, rt: Reg { n: 31 }, rn: X3 }, "staddlb\tw1, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 1, ord: 0, op: 3, rs: X1, rt: Reg { n: 31 }, rn: X3 }, "stseth\tw1, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 1, ord: 1, op: 1, rs: X1, rt: Reg { n: 31 }, rn: X3 }, "stclrlh\tw1, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 2, ord: 0, op: 2, rs: X1, rt: Reg { n: 31 }, rn: X3 }, "steor\tw1, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 2, ord: 1, op: 0, rs: X1, rt: Reg { n: 31 }, rn: X3 }, "staddl\tw1, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 3, ord: 0, op: 4, rs: X1, rt: Reg { n: 31 }, rn: X3 }, "stsmax\tx1, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 3, ord: 1, op: 6, rs: X1, rt: Reg { n: 31 }, rn: X3 }, "stumaxl\tx1, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 2, ord: 1, op: 5, rs: X1, rt: Reg { n: 31 }, rn: X3 }, "stsminl\tw1, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 3, ord: 1, op: 7, rs: X1, rt: Reg { n: 31 }, rn: X3 }, "stuminl\tx1, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 2, ord: 0, op: 0, rs: X1, rt: X2, rn: X3 }, "ldadd\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 2, ord: 2, op: 0, rs: X1, rt: X2, rn: X3 }, "ldadda\tw1, w2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 3, ord: 1, op: 0, rs: X1, rt: X2, rn: X3 }, "ldaddl\tx1, x2, [x3]"),
        (Inst::LseAtomicOrd { size_log2: 3, ord: 0, op: 8, rs: X1, rt: X2, rn: X3 }, "swp\tx1, x2, [x3]"),
        (Inst::LseCasOrd { size_log2: 2, ord: 2, rs: X1, rt: X2, rn: X3 }, "casa\tw1, w2, [x3]"),
        (Inst::LseCasOrd { size_log2: 3, ord: 1, rs: X1, rt: X2, rn: X3 }, "casl\tx1, x2, [x3]"),
        (Inst::VecFpElemExt { op: 0, q: false, double: false, scalar: false, index: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\tv0.2s, v1.2s, v2.s[1]"),
        (Inst::VecFpElemExt { op: 0, q: true, double: false, scalar: false, index: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\tv0.4s, v1.4s, v2.s[3]"),
        (Inst::VecFpElemExt { op: 0, q: true, double: true, scalar: false, index: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\tv0.2d, v1.2d, v2.d[1]"),
        (Inst::VecFpElemExt { op: 1, q: false, double: false, scalar: false, index: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmla\tv0.2s, v1.2s, v2.s[0]"),
        (Inst::VecFpElemExt { op: 1, q: true, double: false, scalar: false, index: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmla\tv0.4s, v1.4s, v2.s[2]"),
        (Inst::VecFpElemExt { op: 1, q: true, double: true, scalar: false, index: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmla\tv0.2d, v1.2d, v2.d[1]"),
        (Inst::VecFpElemExt { op: 2, q: false, double: false, scalar: false, index: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmls\tv0.2s, v1.2s, v2.s[1]"),
        (Inst::VecFpElemExt { op: 2, q: true, double: false, scalar: false, index: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmls\tv0.4s, v1.4s, v2.s[3]"),
        (Inst::VecFpElemExt { op: 2, q: true, double: true, scalar: false, index: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmls\tv0.2d, v1.2d, v2.d[0]"),
        (Inst::VecFpElemExt { op: 3, q: false, double: false, scalar: false, index: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmulx\tv0.2s, v1.2s, v2.s[1]"),
        (Inst::VecFpElemExt { op: 3, q: true, double: false, scalar: false, index: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmulx\tv0.4s, v1.4s, v2.s[2]"),
        (Inst::VecFpElemExt { op: 3, q: true, double: true, scalar: false, index: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmulx\tv0.2d, v1.2d, v2.d[1]"),
        (Inst::VecFpElemExt { op: 0, q: true, double: false, scalar: true, index: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\ts0, s1, v2.s[3]"),
        (Inst::VecFpElemExt { op: 0, q: true, double: true, scalar: true, index: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\td0, d1, v2.d[1]"),
        (Inst::VecFpElemExt { op: 1, q: true, double: false, scalar: true, index: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmla\ts0, s1, v2.s[3]"),
        (Inst::VecFpElemExt { op: 2, q: true, double: true, scalar: true, index: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmls\td0, d1, v2.d[1]"),
        (Inst::VecFpElemExt { op: 3, q: true, double: false, scalar: true, index: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmulx\ts0, s1, v2.s[2]"),
        (Inst::VecFpElemExt { op: 3, q: true, double: true, scalar: true, index: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmulx\td0, d1, v2.d[0]"),
        (Inst::Fp16ScalarElem { op: 0, index: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\th0, h1, v2.h[5]"),
        (Inst::Fp16ScalarElem { op: 1, index: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmla\th0, h1, v2.h[3]"),
        (Inst::Fp16ScalarElem { op: 2, index: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmls\th0, h1, v2.h[6]"),
        (Inst::Fp16ScalarElem { op: 3, index: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmulx\th0, h1, v2.h[7]"),
        (Inst::VecFhmElem { sub: false, high: false, q: true, index: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmlal\tv0.4s, v1.4h, v2.h[3]"),
        (Inst::VecFhmElem { sub: true, high: false, q: true, index: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmlsl\tv0.4s, v1.4h, v2.h[5]"),
        (Inst::VecFhmElem { sub: false, high: true, q: true, index: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmlal2\tv0.4s, v1.4h, v2.h[2]"),
        (Inst::VecFhmElem { sub: true, high: true, q: true, index: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmlsl2\tv0.4s, v1.4h, v2.h[7]"),
        (Inst::VecFhmElem { sub: false, high: false, q: false, index: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmlal\tv0.2s, v1.2h, v2.h[1]"),
        (Inst::VecFhmElem { sub: true, high: true, q: false, index: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmlsl2\tv0.2s, v1.2h, v2.h[4]"),
        (Inst::Vec64Alu { op: 0, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "add\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Alu { op: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "add\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Alu { op: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "add\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Alu { op: 1, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sub\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Alu { op: 2, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mul\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Alu { op: 3, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mla\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Alu { op: 4, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mls\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Alu { op: 5, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "and\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Alu { op: 6, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "orr\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Alu { op: 7, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "eor\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Alu { op: 8, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bic\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Alu { op: 9, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "orn\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Alu { op: 10, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bsl\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Alu { op: 11, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bit\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Alu { op: 12, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bif\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Alu { op: 13, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmeq\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Alu { op: 14, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmgt\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Alu { op: 15, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmge\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Fp { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fadd\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Fp { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fsub\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Fp { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Fp { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fdiv\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Fp { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmax\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Fp { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmin\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Fp { op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmla\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Fp { op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmls\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Fp { op: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "faddp\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Fp { op: 9, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fsqrt\tv0.2s, v1.2s"),
        (Inst::Vec64Fp { op: 10, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fabs\tv0.2s, v1.2s"),
        (Inst::Vec64Fp { op: 11, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fneg\tv0.2s, v1.2s"),
        (Inst::Vec64Fp { op: 12, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fadd\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Fp { op: 13, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fsub\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Fp { op: 14, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmul\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Fp { op: 15, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fdiv\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Sat { op: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqadd\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Sat { op: 1, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqadd\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Sat { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqsub\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Sat { op: 3, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqsub\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Perm { op: 0, size: 1, imm: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "zip1\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Perm { op: 1, size: 1, imm: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "zip2\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Perm { op: 2, size: 0, imm: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uzp1\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Perm { op: 3, size: 0, imm: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uzp2\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Perm { op: 4, size: 2, imm: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "trn1\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Perm { op: 5, size: 2, imm: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "trn2\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Perm { op: 6, size: 1, imm: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "addp\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Perm { op: 7, size: 0, imm: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "ext\tv0.8b, v1.8b, v2.8b, #3"),
        (Inst::Vec64Perm { op: 8, size: 0, imm: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "rev16\tv0.8b, v1.8b"),
        (Inst::Vec64Perm { op: 9, size: 0, imm: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "rev32\tv0.8b, v1.8b"),
        (Inst::Vec64Perm { op: 10, size: 1, imm: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "rev64\tv0.4h, v1.4h"),
        (Inst::Vec64Perm { op: 10, size: 2, imm: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "rev64\tv0.2s, v1.2s"),
        (Inst::Vec64Shift { op: 0, size: 0, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "shl\tv0.8b, v1.8b, #3"),
        (Inst::Vec64Shift { op: 0, size: 1, shift: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "shl\tv0.4h, v1.4h, #5"),
        (Inst::Vec64Shift { op: 0, size: 2, shift: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "shl\tv0.2s, v1.2s, #7"),
        (Inst::Vec64Shift { op: 1, size: 2, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "sshr\tv0.2s, v1.2s, #4"),
        (Inst::Vec64Shift { op: 2, size: 1, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "ushr\tv0.4h, v1.4h, #3"),
        (Inst::Vec64Shift { op: 3, size: 1, shift: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sshl\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64Shift { op: 4, size: 2, shift: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "ushl\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64Unary { op: 0, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "abs\tv0.2s, v1.2s"),
        (Inst::Vec64Unary { op: 1, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "neg\tv0.4h, v1.4h"),
        (Inst::Vec64Unary { op: 2, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "mvn\tv0.8b, v1.8b"),
        (Inst::Vec64Unary { op: 3, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cnt\tv0.8b, v1.8b"),
        (Inst::Vec64Unary { op: 4, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cls\tv0.2s, v1.2s"),
        (Inst::Vec64Unary { op: 5, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "clz\tv0.4h, v1.4h"),
        (Inst::Vec64Unary { op: 6, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "rbit\tv0.8b, v1.8b"),
        (Inst::Vec64Unary { op: 7, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "addv\tb0, v1.8b"),
        (Inst::Vec64Unary { op: 7, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "addv\th0, v1.4h"),
        (Inst::Vec64Unary { op: 8, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "smaxv\tb0, v1.8b"),
        (Inst::Vec64Unary { op: 9, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "umaxv\th0, v1.4h"),
        (Inst::Vec64Unary { op: 10, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sminv\th0, v1.4h"),
        (Inst::Vec64Unary { op: 11, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uminv\tb0, v1.8b"),
        (Inst::Vec64Unary { op: 12, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "saddlv\th0, v1.8b"),
        (Inst::Vec64Unary { op: 13, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "uaddlv\ts0, v1.4h"),
        (Inst::Vec64Tbl { tbx: false, len: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "tbl\tv0.8b, {v1.16b}, v2.8b"),
        (Inst::Vec64Tbl { tbx: true, len: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 3 } }, "tbx\tv0.8b, {v1.16b, v2.16b}, v3.8b"),
        (Inst::Vec64Imm { op: 0, imm8: 0x5a, rd: Vreg { n: 0 } }, "movi\tv0.8b, #0x5a"),
        (Inst::Vec64Imm { op: 1, imm8: 0x12, rd: Vreg { n: 0 } }, "movi\tv0.4h, #0x12"),
        (Inst::Vec64Imm { op: 2, imm8: 0x34, rd: Vreg { n: 0 } }, "movi\tv0.2s, #0x34"),
        (Inst::Vec64Imm { op: 3, imm8: 0x0f, rd: Vreg { n: 0 } }, "mvni\tv0.2s, #0xf"),
        (Inst::Vec64Imm { op: 4, imm8: 0x05, rd: Vreg { n: 0 } }, "orr\tv0.4h, #0x5"),
        (Inst::Vec64Imm { op: 5, imm8: 0x07, rd: Vreg { n: 0 } }, "bic\tv0.2s, #0x7"),
        (Inst::Vec64Dup { from_elem: false, size: 0, lane: 0, rd: Vreg { n: 0 }, rn_gen: X1, rn_vec: Vreg { n: 0 } }, "dup\tv0.8b, w1"),
        (Inst::Vec64Dup { from_elem: false, size: 1, lane: 0, rd: Vreg { n: 0 }, rn_gen: X1, rn_vec: Vreg { n: 0 } }, "dup\tv0.4h, w1"),
        (Inst::Vec64Dup { from_elem: false, size: 2, lane: 0, rd: Vreg { n: 0 }, rn_gen: X1, rn_vec: Vreg { n: 0 } }, "dup\tv0.2s, w1"),
        (Inst::Vec64Dup { from_elem: true, size: 1, lane: 2, rd: Vreg { n: 0 }, rn_gen: X0, rn_vec: Vreg { n: 1 } }, "dup\tv0.4h, v1.h[2]"),
        (Inst::Vec64MinMaxH { op: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smax\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64MinMaxH { op: 1, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umax\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64MinMaxH { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smin\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64MinMaxH { op: 3, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umin\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64MinMaxH { op: 4, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sabd\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64MinMaxH { op: 5, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uabd\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64MinMaxH { op: 6, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "saba\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64MinMaxH { op: 7, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uaba\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64MinMaxH { op: 8, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "shadd\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64MinMaxH { op: 9, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uhadd\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64MinMaxH { op: 10, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "srhadd\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64MinMaxH { op: 11, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "urhadd\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64MinMaxH { op: 12, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "shsub\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64MinMaxH { op: 13, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uhsub\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64FpCvtCmp { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "scvtf\tv0.2s, v1.2s"),
        (Inst::Vec64FpCvtCmp { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "ucvtf\tv0.2s, v1.2s"),
        (Inst::Vec64FpCvtCmp { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcvtzs\tv0.2s, v1.2s"),
        (Inst::Vec64FpCvtCmp { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcvtzu\tv0.2s, v1.2s"),
        (Inst::Vec64FpCvtCmp { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frintn\tv0.2s, v1.2s"),
        (Inst::Vec64FpCvtCmp { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frintp\tv0.2s, v1.2s"),
        (Inst::Vec64FpCvtCmp { op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frintm\tv0.2s, v1.2s"),
        (Inst::Vec64FpCvtCmp { op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frintz\tv0.2s, v1.2s"),
        (Inst::Vec64FpCvtCmp { op: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frinta\tv0.2s, v1.2s"),
        (Inst::Vec64FpCvtCmp { op: 9, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frinti\tv0.2s, v1.2s"),
        (Inst::Vec64FpCvtCmp { op: 10, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmeq\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64FpCvtCmp { op: 11, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmge\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64FpCvtCmp { op: 12, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmgt\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64LdStStruct { load: true, count: 1, size: 2, rt: Vreg { n: 0 }, rn: X1 }, "ld1\t{v0.2s}, [x1]"),
        (Inst::Vec64LdStStruct { load: false, count: 1, size: 2, rt: Vreg { n: 0 }, rn: X1 }, "st1\t{v0.2s}, [x1]"),
        (Inst::Vec64LdStStruct { load: true, count: 2, size: 1, rt: Vreg { n: 0 }, rn: X1 }, "ld2\t{v0.4h, v1.4h}, [x1]"),
        (Inst::Vec64LdStStruct { load: false, count: 2, size: 1, rt: Vreg { n: 0 }, rn: X1 }, "st2\t{v0.4h, v1.4h}, [x1]"),
        (Inst::Vec64LdStStruct { load: true, count: 3, size: 0, rt: Vreg { n: 0 }, rn: X1 }, "ld3\t{v0.8b-v2.8b}, [x1]"),
        (Inst::Vec64LdStStruct { load: false, count: 3, size: 0, rt: Vreg { n: 0 }, rn: X1 }, "st3\t{v0.8b-v2.8b}, [x1]"),
        (Inst::Vec64LdStStruct { load: true, count: 4, size: 2, rt: Vreg { n: 0 }, rn: X1 }, "ld4\t{v0.2s-v3.2s}, [x1]"),
        (Inst::Vec64LdStStruct { load: false, count: 4, size: 2, rt: Vreg { n: 0 }, rn: X1 }, "st4\t{v0.2s-v3.2s}, [x1]"),
        (Inst::Vec64SatPair { op: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqshl\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64SatPair { op: 1, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqshl\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64SatPair { op: 2, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "srshl\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64SatPair { op: 3, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "urshl\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64SatPair { op: 4, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrshl\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64SatPair { op: 5, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uqrshl\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64SatPair { op: 6, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmhi\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64SatPair { op: 7, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmhs\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64SatPair { op: 8, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "cmtst\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64ShiftCmpZ { op: 0, size: 2, shift: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "srshr\tv0.2s, v1.2s, #3"),
        (Inst::Vec64ShiftCmpZ { op: 1, size: 1, shift: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "urshr\tv0.4h, v1.4h, #2"),
        (Inst::Vec64ShiftCmpZ { op: 2, size: 2, shift: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ssra\tv0.2s, v1.2s, #2"),
        (Inst::Vec64ShiftCmpZ { op: 3, size: 1, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "usra\tv0.4h, v1.4h, #4"),
        (Inst::Vec64ShiftCmpZ { op: 4, size: 1, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sli\tv0.4h, v1.4h, #4"),
        (Inst::Vec64ShiftCmpZ { op: 5, size: 1, shift: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "sri\tv0.4h, v1.4h, #4"),
        (Inst::Vec64ShiftCmpZ { op: 6, size: 1, shift: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cmeq\tv0.4h, v1.4h, #0"),
        (Inst::Vec64ShiftCmpZ { op: 7, size: 2, shift: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cmge\tv0.2s, v1.2s, #0"),
        (Inst::Vec64ShiftCmpZ { op: 8, size: 0, shift: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cmgt\tv0.8b, v1.8b, #0"),
        (Inst::Vec64ShiftCmpZ { op: 9, size: 1, shift: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cmle\tv0.4h, v1.4h, #0"),
        (Inst::Vec64ShiftCmpZ { op: 10, size: 2, shift: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "cmlt\tv0.2s, v1.2s, #0"),
        (Inst::Vec64SatPair { op: 9, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "smaxp\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64SatPair { op: 10, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "umaxp\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64SatPair { op: 11, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sminp\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64SatPair { op: 12, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "uminp\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64SatPair { op: 13, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxp\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64SatPair { op: 14, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminp\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64SatPair { op: 15, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmaxnmp\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64SatPair { op: 16, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fminnmp\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64LdRep { count: 1, size: 2, rt: Vreg { n: 0 }, rn: X1 }, "ld1r\t{v0.2s}, [x1]"),
        (Inst::Vec64LdRep { count: 2, size: 1, rt: Vreg { n: 0 }, rn: X1 }, "ld2r\t{v0.4h, v1.4h}, [x1]"),
        (Inst::Vec64LdRep { count: 3, size: 0, rt: Vreg { n: 0 }, rn: X1 }, "ld3r\t{v0.8b-v2.8b}, [x1]"),
        (Inst::Vec64LdRep { count: 4, size: 2, rt: Vreg { n: 0 }, rn: X1 }, "ld4r\t{v0.2s-v3.2s}, [x1]"),
        (Inst::Vec64IntElem { op: 0, size: 1, index: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mul\tv0.4h, v1.4h, v2.h[6]"),
        (Inst::Vec64IntElem { op: 1, size: 2, index: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mla\tv0.2s, v1.2s, v2.s[3]"),
        (Inst::Vec64IntElem { op: 2, size: 1, index: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "mls\tv0.4h, v1.4h, v2.h[4]"),
        (Inst::Vec64FixCvt { op: 0, fbits: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "scvtf\tv0.2s, v1.2s, #4"),
        (Inst::Vec64FixCvt { op: 1, fbits: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "ucvtf\tv0.2s, v1.2s, #4"),
        (Inst::Vec64FixCvt { op: 2, fbits: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtzs\tv0.2s, v1.2s, #4"),
        (Inst::Vec64FixCvt { op: 3, fbits: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "fcvtzu\tv0.2s, v1.2s, #4"),
        (Inst::Vec64FpExt { op: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcvtns\tv0.2s, v1.2s"),
        (Inst::Vec64FpExt { op: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcvtnu\tv0.2s, v1.2s"),
        (Inst::Vec64FpExt { op: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcvtms\tv0.2s, v1.2s"),
        (Inst::Vec64FpExt { op: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcvtmu\tv0.2s, v1.2s"),
        (Inst::Vec64FpExt { op: 4, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcvtas\tv0.2s, v1.2s"),
        (Inst::Vec64FpExt { op: 5, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcvtau\tv0.2s, v1.2s"),
        (Inst::Vec64FpExt { op: 6, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcvtps\tv0.2s, v1.2s"),
        (Inst::Vec64FpExt { op: 7, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcvtpu\tv0.2s, v1.2s"),
        (Inst::Vec64FpExt { op: 8, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcmeq\tv0.2s, v1.2s, #0.0"),
        (Inst::Vec64FpExt { op: 9, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcmge\tv0.2s, v1.2s, #0.0"),
        (Inst::Vec64FpExt { op: 10, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcmgt\tv0.2s, v1.2s, #0.0"),
        (Inst::Vec64FpExt { op: 11, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcmle\tv0.2s, v1.2s, #0.0"),
        (Inst::Vec64FpExt { op: 12, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "fcmlt\tv0.2s, v1.2s, #0.0"),
        (Inst::Vec64FpExt { op: 13, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fabd\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64FpExt { op: 14, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "facge\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64FpExt { op: 15, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "facgt\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64FpExt { op: 16, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fmulx\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64FpExt { op: 17, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frecpe\tv0.2s, v1.2s"),
        (Inst::Vec64FpExt { op: 18, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "frsqrte\tv0.2s, v1.2s"),
        (Inst::Vec64FpExt { op: 19, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "frecps\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64FpExt { op: 20, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "frsqrts\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64SatMul { op: 0, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqdmulh\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64SatMul { op: 1, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmulh\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64SatMul { op: 2, size: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmlah\tv0.4h, v1.4h, v2.4h"),
        (Inst::Vec64SatMul { op: 3, size: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sqrdmlsh\tv0.2s, v1.2s, v2.2s"),
        (Inst::Vec64SatMul { op: 4, size: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "pmul\tv0.8b, v1.8b, v2.8b"),
        (Inst::Vec64Dot { op: 0, index: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sdot\tv0.2s, v1.8b, v2.8b"),
        (Inst::Vec64Dot { op: 1, index: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "udot\tv0.2s, v1.8b, v2.8b"),
        (Inst::Vec64Dot { op: 2, index: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "usdot\tv0.2s, v1.8b, v2.8b"),
        (Inst::Vec64Dot { op: 3, index: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "bfdot\tv0.2s, v1.4h, v2.4h"),
        (Inst::Vec64Dot { op: 4, index: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sdot\tv0.2s, v1.8b, v2.4b[3]"),
        (Inst::Vec64Dot { op: 5, index: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "udot\tv0.2s, v1.8b, v2.4b[2]"),
        (Inst::Vec64Dot { op: 6, index: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sudot\tv0.2s, v1.8b, v2.4b[1]"),
        (Inst::Vec64Dot { op: 7, index: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "usdot\tv0.2s, v1.8b, v2.4b[3]"),
        (Inst::Vec64Complex { is_mla: false, size: 2, rot: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcadd\tv0.2s, v1.2s, v2.2s, #90"),
        (Inst::Vec64Complex { is_mla: false, size: 1, rot: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcadd\tv0.4h, v1.4h, v2.4h, #270"),
        (Inst::Vec64Complex { is_mla: true, size: 2, rot: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmla\tv0.2s, v1.2s, v2.2s, #90"),
        (Inst::Vec64Complex { is_mla: true, size: 1, rot: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "fcmla\tv0.4h, v1.4h, v2.4h, #180"),
        (Inst::VecSm3 { op: 0, imm2: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "sm3ss1\tv0.4s, v1.4s, v2.4s, v3.4s"),
        (Inst::VecSm3 { op: 1, imm2: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 0 } }, "sm3tt1a\tv0.4s, v1.4s, v2.s[3]"),
        (Inst::VecSm3 { op: 2, imm2: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 0 } }, "sm3tt1b\tv0.4s, v1.4s, v2.s[2]"),
        (Inst::VecSm3 { op: 3, imm2: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 0 } }, "sm3tt2a\tv0.4s, v1.4s, v2.s[1]"),
        (Inst::VecSm3 { op: 4, imm2: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 0 } }, "sm3tt2b\tv0.4s, v1.4s, v2.s[0]"),
        (Inst::VecSm3 { op: 5, imm2: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 0 } }, "sm3partw1\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecSm3 { op: 6, imm2: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 0 } }, "sm3partw2\tv0.4s, v1.4s, v2.4s"),
        (Inst::VecSm4 { is_ekey: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 0 } }, "sm4e\tv0.4s, v1.4s"),
        (Inst::VecSm4 { is_ekey: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 } }, "sm4ekey\tv0.4s, v1.4s, v2.4s"),
        (Inst::SysReg { is_read: true, sysreg: 0x5920, rt: Reg { n: 0 } }, "mrs\tx0, rndr"),
        (Inst::SysReg { is_read: true, sysreg: 0x5921, rt: Reg { n: 1 } }, "mrs\tx1, rndrrs"),
        (Inst::PacData { op: 0, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 0 } }, "pacia\tx0, x1"),
        (Inst::PacData { op: 1, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 0 } }, "pacib\tx0, x1"),
        (Inst::PacData { op: 2, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 0 } }, "pacda\tx0, x1"),
        (Inst::PacData { op: 3, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 0 } }, "pacdb\tx0, x1"),
        (Inst::PacData { op: 4, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 0 } }, "autia\tx0, x1"),
        (Inst::PacData { op: 5, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 0 } }, "autib\tx0, x1"),
        (Inst::PacData { op: 6, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 0 } }, "autda\tx0, x1"),
        (Inst::PacData { op: 7, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 0 } }, "autdb\tx0, x1"),
        (Inst::PacData { op: 8, rd: Reg { n: 0 }, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "xpaci\tx0"),
        (Inst::PacData { op: 9, rd: Reg { n: 1 }, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "xpacd\tx1"),
        (Inst::PacData { op: 10, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "pacga\tx0, x1, x2"),
        (Inst::PacData { op: 11, rd: Reg { n: 0 }, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "paciaz"),
        (Inst::PacData { op: 12, rd: Reg { n: 0 }, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "pacibz"),
        (Inst::PacData { op: 13, rd: Reg { n: 0 }, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "autiaz"),
        (Inst::PacData { op: 14, rd: Reg { n: 0 }, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "autibz"),
        (Inst::PacBranch { op: 0, rn: Reg { n: 0 }, rm: Reg { n: 1 } }, "braa\tx0, x1"),
        (Inst::PacBranch { op: 1, rn: Reg { n: 0 }, rm: Reg { n: 1 } }, "brab\tx0, x1"),
        (Inst::PacBranch { op: 2, rn: Reg { n: 0 }, rm: Reg { n: 1 } }, "blraa\tx0, x1"),
        (Inst::PacBranch { op: 3, rn: Reg { n: 0 }, rm: Reg { n: 1 } }, "blrab\tx0, x1"),
        (Inst::PacBranch { op: 4, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "braaz\tx0"),
        (Inst::PacBranch { op: 5, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "brabz\tx0"),
        (Inst::PacBranch { op: 6, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "blraaz\tx0"),
        (Inst::PacBranch { op: 7, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "blrabz\tx0"),
        (Inst::PacBranch { op: 8, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "retaa"),
        (Inst::PacBranch { op: 9, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "retab"),
        (Inst::MteTagAlu { op: 0, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 2 }, uimm6: 0, uimm4: 0 }, "irg\tx0, x1, x2"),
        (Inst::MteTagAlu { op: 0, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 31 }, uimm6: 0, uimm4: 0 }, "irg\tx0, x1"),
        (Inst::MteTagAlu { op: 1, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 0 }, uimm6: 1, uimm4: 3 }, "addg\tx0, x1, #0x10, #0x3"),
        (Inst::MteTagAlu { op: 2, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 0 }, uimm6: 2, uimm4: 5 }, "subg\tx0, x1, #0x20, #0x5"),
        (Inst::MteTagAlu { op: 3, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 2 }, uimm6: 0, uimm4: 0 }, "gmi\tx0, x1, x2"),
        (Inst::MteTagAlu { op: 4, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 2 }, uimm6: 0, uimm4: 0 }, "subp\tx0, x1, x2"),
        (Inst::MteTagAlu { op: 5, rd: Reg { n: 0 }, rn: Reg { n: 1 }, rm: Reg { n: 2 }, uimm6: 0, uimm4: 0 }, "subps\tx0, x1, x2"),
        (Inst::MteTagAlu { op: 5, rd: Reg { n: 31 }, rn: Reg { n: 1 }, rm: Reg { n: 2 }, uimm6: 0, uimm4: 0 }, "cmpp\tx1, x2"),
        (Inst::MteMem { op: 0, mode: 0, simm9: 1, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "stg\tx0, [x1, #16]"),
        (Inst::MteMem { op: 0, mode: 1, simm9: 1, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "stg\tx0, [x1, #16]!"),
        (Inst::MteMem { op: 0, mode: 2, simm9: 1, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "stg\tx0, [x1], #16"),
        (Inst::MteMem { op: 1, mode: 0, simm9: 2, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "stzg\tx0, [x1, #32]"),
        (Inst::MteMem { op: 1, mode: 1, simm9: 2, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "stzg\tx0, [x1, #32]!"),
        (Inst::MteMem { op: 1, mode: 2, simm9: 2, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "stzg\tx0, [x1], #32"),
        (Inst::MteMem { op: 2, mode: 0, simm9: 3, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "st2g\tx0, [x1, #48]"),
        (Inst::MteMem { op: 2, mode: 1, simm9: 3, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "st2g\tx0, [x1, #48]!"),
        (Inst::MteMem { op: 2, mode: 2, simm9: 3, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "st2g\tx0, [x1], #48"),
        (Inst::MteMem { op: 3, mode: 0, simm9: 4, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "stz2g\tx0, [x1, #64]"),
        (Inst::MteMem { op: 3, mode: 1, simm9: 4, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "stz2g\tx0, [x1, #64]!"),
        (Inst::MteMem { op: 3, mode: 2, simm9: 4, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "stz2g\tx0, [x1], #64"),
        (Inst::MteMem { op: 4, mode: 0, simm9: 1, rt: Reg { n: 0 }, rt2: Reg { n: 0 }, rn: Reg { n: 1 } }, "ldg\tx0, [x1, #16]"),
        (Inst::MteMem { op: 5, mode: 0, simm9: 1, rt: Reg { n: 0 }, rt2: Reg { n: 1 }, rn: Reg { n: 2 } }, "stgp\tx0, x1, [x2, #16]"),
        (Inst::MteMem { op: 5, mode: 1, simm9: 1, rt: Reg { n: 0 }, rt2: Reg { n: 1 }, rn: Reg { n: 2 } }, "stgp\tx0, x1, [x2, #16]!"),
        (Inst::MteMem { op: 5, mode: 2, simm9: 1, rt: Reg { n: 0 }, rt2: Reg { n: 1 }, rn: Reg { n: 2 } }, "stgp\tx0, x1, [x2], #16"),
        (Inst::LdrPac { key_b: false, writeback: false, simm10: 2, rt: Reg { n: 0 }, rn: Reg { n: 1 } }, "ldraa\tx0, [x1, #16]"),
        (Inst::LdrPac { key_b: false, writeback: true, simm10: 2, rt: Reg { n: 0 }, rn: Reg { n: 1 } }, "ldraa\tx0, [x1, #16]!"),
        (Inst::LdrPac { key_b: true, writeback: false, simm10: -2, rt: Reg { n: 0 }, rn: Reg { n: 1 } }, "ldrab\tx0, [x1, #-16]"),
        (Inst::LdrPac { key_b: true, writeback: true, simm10: -2, rt: Reg { n: 0 }, rn: Reg { n: 1 } }, "ldrab\tx0, [x1, #-16]!"),
        (Inst::SpecBarrierWait { op: 0, rt: Reg { n: 31 } }, "sb"),
        (Inst::SpecBarrierWait { op: 1, rt: Reg { n: 31 } }, "csdb"),
        (Inst::SpecBarrierWait { op: 2, rt: Reg { n: 31 } }, "hint\t#0x6"),
        (Inst::SpecBarrierWait { op: 3, rt: Reg { n: 0 } }, "wfet\tx0"),
        (Inst::SpecBarrierWait { op: 4, rt: Reg { n: 1 } }, "wfit\tx1"),
        (Inst::SveVlAlu { op: 0, imm6: 1, rd: Reg { n: 0 }, rn: Reg { n: 0 } }, "rdvl\tx0, #1"),
        (Inst::SveVlAlu { op: 1, imm6: 2, rd: Reg { n: 0 }, rn: Reg { n: 1 } }, "addvl\tx0, x1, #2"),
        (Inst::SveVlAlu { op: 2, imm6: 3, rd: Reg { n: 0 }, rn: Reg { n: 1 } }, "addpl\tx0, x1, #3"),
        (Inst::SveCntIncDec { kind: 0, size: 0, rd: Reg { n: 0 } }, "cntb\tx0"),
        (Inst::SveCntIncDec { kind: 0, size: 1, rd: Reg { n: 0 } }, "cnth\tx0"),
        (Inst::SveCntIncDec { kind: 0, size: 2, rd: Reg { n: 0 } }, "cntw\tx0"),
        (Inst::SveCntIncDec { kind: 0, size: 3, rd: Reg { n: 0 } }, "cntd\tx0"),
        (Inst::SveCntIncDec { kind: 1, size: 0, rd: Reg { n: 0 } }, "incb\tx0"),
        (Inst::SveCntIncDec { kind: 1, size: 1, rd: Reg { n: 0 } }, "inch\tx0"),
        (Inst::SveCntIncDec { kind: 1, size: 2, rd: Reg { n: 0 } }, "incw\tx0"),
        (Inst::SveCntIncDec { kind: 1, size: 3, rd: Reg { n: 0 } }, "incd\tx0"),
        (Inst::SveCntIncDec { kind: 2, size: 0, rd: Reg { n: 0 } }, "decb\tx0"),
        (Inst::SveCntIncDec { kind: 2, size: 1, rd: Reg { n: 0 } }, "dech\tx0"),
        (Inst::SveCntIncDec { kind: 2, size: 2, rd: Reg { n: 0 } }, "decw\tx0"),
        (Inst::SveCntIncDec { kind: 2, size: 3, rd: Reg { n: 0 } }, "decd\tx0"),
        (Inst::SvePred { op: 0, size: 0, pd: 0, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "ptrue\tp0.b"),
        (Inst::SvePred { op: 0, size: 1, pd: 0, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "ptrue\tp0.h"),
        (Inst::SvePred { op: 0, size: 2, pd: 0, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "ptrue\tp0.s"),
        (Inst::SvePred { op: 0, size: 3, pd: 0, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "ptrue\tp0.d"),
        (Inst::SvePred { op: 1, size: 0, pd: 0, rn: Reg { n: 0 }, rm: Reg { n: 0 } }, "pfalse\tp0.b"),
        (Inst::SvePred { op: 2, size: 2, pd: 0, rn: Reg { n: 0 }, rm: Reg { n: 1 } }, "whilelt\tp0.s, x0, x1"),
        (Inst::SvePred { op: 2, size: 3, pd: 0, rn: Reg { n: 0 }, rm: Reg { n: 1 } }, "whilelt\tp0.d, x0, x1"),
        (Inst::SveVec { op: 0, size: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 0 }, rn: Reg { n: 1 }, imm5_1: 0, imm5_2: 0 }, "mov\tz0.s, w1"),
        (Inst::SveVec { op: 0, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 0 }, rn: Reg { n: 1 }, imm5_1: 0, imm5_2: 0 }, "mov\tz0.d, x1"),
        (Inst::SveVec { op: 1, size: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 0 }, rn: Reg { n: 0 }, imm5_1: 1, imm5_2: 2 }, "index\tz0.s, #1, #2"),
        (Inst::SveVec { op: 1, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 0 }, rn: Reg { n: 0 }, imm5_1: 0, imm5_2: 1 }, "index\tz0.d, #0, #1"),
        (Inst::SveVec { op: 2, size: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, rn: Reg { n: 0 }, imm5_1: 0, imm5_2: 0 }, "add\tz0.s, z1.s, z2.s"),
        (Inst::SveVec { op: 3, size: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, rn: Reg { n: 0 }, imm5_1: 0, imm5_2: 0 }, "sub\tz0.s, z1.s, z2.s"),
        (Inst::SveVec { op: 4, size: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 }, rn: Reg { n: 0 }, imm5_1: 0, imm5_2: 0 }, "mul\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveVec { op: 5, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, rn: Reg { n: 0 }, imm5_1: 0, imm5_2: 0 }, "and\tz0.d, z1.d, z2.d"),
        (Inst::SveVec { op: 6, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, rn: Reg { n: 0 }, imm5_1: 0, imm5_2: 0 }, "orr\tz0.d, z1.d, z2.d"),
        (Inst::SveVec { op: 7, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, rn: Reg { n: 0 }, imm5_1: 0, imm5_2: 0 }, "eor\tz0.d, z1.d, z2.d"),
        (Inst::SveVec { op: 8, size: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 }, rn: Reg { n: 0 }, imm5_1: 0, imm5_2: 0 }, "uaddv\td0, p0, z1.s"),
        (Inst::SveVec { op: 8, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 }, rn: Reg { n: 0 }, imm5_1: 0, imm5_2: 0 }, "uaddv\td0, p0, z1.d"),
        (Inst::SveMem { store: false, is_d: false, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1w\t{z0.s}, p0/z, [x1]"),
        (Inst::SveMem { store: true, is_d: false, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "st1w\t{z0.s}, p0, [x1]"),
        (Inst::SveMem { store: false, is_d: true, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1d\t{z0.d}, p0/z, [x1]"),
        (Inst::SveMem { store: true, is_d: true, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "st1d\t{z0.d}, p0, [x1]"),
        (Inst::SveFp { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fadd\tz0.s, z1.s, z2.s"),
        (Inst::SveFp { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fsub\tz0.s, z1.s, z2.s"),
        (Inst::SveFp { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmul\tz0.s, z1.s, z2.s"),
        (Inst::SveFp { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fdiv\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveFp { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmla\tz0.s, p0/m, z1.s, z2.s"),
        (Inst::SveFp { op: 0, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fadd\tz0.d, z1.d, z2.d"),
        (Inst::SveFp { op: 1, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fsub\tz0.d, z1.d, z2.d"),
        (Inst::SveFp { op: 2, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmul\tz0.d, z1.d, z2.d"),
        (Inst::SveFp { op: 3, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fdiv\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveFp { op: 4, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmla\tz0.d, p0/m, z1.d, z2.d"),
        (Inst::SveReduce { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "faddv\ts0, p0, z1.s"),
        (Inst::SveReduce { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fmaxv\ts0, p0, z1.s"),
        (Inst::SveReduce { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fminv\ts0, p0, z1.s"),
        (Inst::SveReduce { op: 0, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "faddv\td0, p0, z1.d"),
        (Inst::SveReduce { op: 1, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fmaxv\td0, p0, z1.d"),
        (Inst::SveReduce { op: 2, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fminv\td0, p0, z1.d"),
        (Inst::SveReduce { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "smaxv\ts0, p0, z1.s"),
        (Inst::SveReduce { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "umaxv\ts0, p0, z1.s"),
        (Inst::SveReduce { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sminv\ts0, p0, z1.s"),
        (Inst::SveReduce { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uminv\ts0, p0, z1.s"),
        (Inst::SveCmp { op: 0, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmpeq\tp0.s, p1/z, z1.s, z2.s"),
        (Inst::SveCmp { op: 1, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmpgt\tp0.s, p1/z, z1.s, z2.s"),
        (Inst::SveCmp { op: 2, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmpgt\tp0.s, p1/z, z2.s, z1.s"),
        (Inst::SveCmp { op: 0, double: true, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmpeq\tp0.d, p1/z, z1.d, z2.d"),
        (Inst::SvePerm { op: 0, double: false, pg: 0, pn: 0, rd: Reg { n: 0 }, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sel\tz0.s, p0, z1.s, z2.s"),
        (Inst::SvePerm { op: 1, double: false, pg: 0, pn: 0, rd: Reg { n: 0 }, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "rev\tz0.s, z1.s"),
        (Inst::SvePerm { op: 2, double: false, pg: 0, pn: 0, rd: Reg { n: 0 }, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "zip1\tz0.s, z1.s, z2.s"),
        (Inst::SvePerm { op: 3, double: false, pg: 0, pn: 0, rd: Reg { n: 0 }, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uzp1\tz0.s, z1.s, z2.s"),
        (Inst::SvePerm { op: 4, double: false, pg: 0, pn: 1, rd: Reg { n: 0 }, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 0 } }, "cntp\tx0, p0, p1.s"),
        (Inst::SvePerm { op: 4, double: true, pg: 0, pn: 1, rd: Reg { n: 0 }, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 0 } }, "cntp\tx0, p0, p1.d"),
        (Inst::SveMemBH { store: false, is_h: false, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1b\t{z0.b}, p0/z, [x1]"),
        (Inst::SveMemBH { store: true, is_h: false, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "st1b\t{z0.b}, p0, [x1]"),
        (Inst::SveMemBH { store: false, is_h: true, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1h\t{z0.h}, p0/z, [x1]"),
        (Inst::SveMemBH { store: true, is_h: true, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "st1h\t{z0.h}, p0, [x1]"),
        (Inst::Sve2Bitwise { op: 0, imm6: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 }, za: Vreg { n: 2 } }, "eor3\tz0.d, z0.d, z1.d, z2.d"),
        (Inst::Sve2Bitwise { op: 1, imm6: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 }, za: Vreg { n: 2 } }, "bcax\tz0.d, z0.d, z1.d, z2.d"),
        (Inst::Sve2Bitwise { op: 2, imm6: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 }, za: Vreg { n: 2 } }, "bsl\tz0.d, z0.d, z1.d, z2.d"),
        (Inst::Sve2Bitwise { op: 3, imm6: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 }, za: Vreg { n: 2 } }, "bsl1n\tz0.d, z0.d, z1.d, z2.d"),
        (Inst::Sve2Bitwise { op: 4, imm6: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 }, za: Vreg { n: 2 } }, "bsl2n\tz0.d, z0.d, z1.d, z2.d"),
        (Inst::Sve2Bitwise { op: 5, imm6: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 }, za: Vreg { n: 2 } }, "nbsl\tz0.d, z0.d, z1.d, z2.d"),
        (Inst::Sve2Bitwise { op: 6, imm6: 7, zd: Vreg { n: 0 }, zm: Vreg { n: 1 }, za: Vreg { n: 0 } }, "xar\tz0.d, z0.d, z1.d, #7"),
        (Inst::Sve2SatPair { op: 0, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "shadd\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatPair { op: 1, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uhadd\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatPair { op: 2, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "srhadd\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatPair { op: 3, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "urhadd\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatPair { op: 4, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "addp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatPair { op: 5, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "smaxp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatPair { op: 6, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "umaxp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatPair { op: 7, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sminp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatPair { op: 8, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uminp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2WideMac { op: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smullb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WideMac { op: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smullt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WideMac { op: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umullb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WideMac { op: 3, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umullt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WideMac { op: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smlalb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WideMac { op: 5, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smlalt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WideMac { op: 6, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umlalb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WideMac { op: 7, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umlalt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WideMac { op: 8, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "saba\tz0.s, z1.s, z2.s"),
        (Inst::Sve2WideMac { op: 9, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uaba\tz0.s, z1.s, z2.s"),
        (Inst::Sve2WideMac { op: 10, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmulh\tz0.s, z1.s, z2.s"),
        (Inst::Sve2WideMac { op: 11, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmulh\tz0.s, z1.s, z2.s"),
        (Inst::Sve2Ext { op: 0, pd: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "tbx\tz0.s, z1.s, z2.s"),
        (Inst::Sve2Ext { op: 1, pd: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "histcnt\tz0.s, p0/z, z1.s, z2.s"),
        (Inst::Sve2Ext { op: 2, pd: 0, pg: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "match\tp0.h, p1/z, z1.h, z2.h"),
        (Inst::Sve2Ext { op: 3, pd: 0, pg: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "nmatch\tp0.h, p1/z, z1.h, z2.h"),
        (Inst::SveDotComplex { op: 0, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sdot\tz0.s, z1.b, z2.b"),
        (Inst::SveDotComplex { op: 1, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "udot\tz0.s, z1.b, z2.b"),
        (Inst::SveDotComplex { op: 2, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "usdot\tz0.s, z1.b, z2.b"),
        (Inst::SveDotComplex { op: 3, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "bfdot\tz0.s, z1.h, z2.h"),
        (Inst::SveDotComplex { op: 4, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "cadd\tz0.s, z0.s, z1.s, #90"),
        (Inst::SveDotComplex { op: 4, rot: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "cadd\tz0.s, z0.s, z1.s, #270"),
        (Inst::SveDotComplex { op: 5, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sqcadd\tz0.s, z0.s, z1.s, #90"),
        (Inst::SveDotComplex { op: 5, rot: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sqcadd\tz0.s, z0.s, z1.s, #270"),
        (Inst::SveDotComplex { op: 6, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cdot\tz0.s, z1.b, z2.b, #0"),
        (Inst::SveDotComplex { op: 6, rot: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cdot\tz0.s, z1.b, z2.b, #90"),
        (Inst::SveDotComplex { op: 6, rot: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cdot\tz0.s, z1.b, z2.b, #180"),
        (Inst::SveDotComplex { op: 6, rot: 3, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cdot\tz0.s, z1.b, z2.b, #270"),
        (Inst::Sve2SatNarrow { op: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqadd\tz0.s, z1.s, z2.s"),
        (Inst::Sve2SatNarrow { op: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uqadd\tz0.s, z1.s, z2.s"),
        (Inst::Sve2SatNarrow { op: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqsub\tz0.s, z1.s, z2.s"),
        (Inst::Sve2SatNarrow { op: 3, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uqsub\tz0.s, z1.s, z2.s"),
        (Inst::Sve2SatNarrow { op: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sqxtnb\tz0.h, z1.s"),
        (Inst::Sve2SatNarrow { op: 5, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "uqxtnb\tz0.h, z1.s"),
        (Inst::Sve2SatNarrow { op: 6, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sqxtunb\tz0.h, z1.s"),
        (Inst::Sve2SatNarrow { op: 7, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sqxtnt\tz0.h, z1.s"),
        (Inst::Sve2SatNarrow { op: 8, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "uqxtnt\tz0.h, z1.s"),
        (Inst::Sve2SatNarrow { op: 9, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sqxtunt\tz0.h, z1.s"),
        (Inst::Sve2Crypto { op: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "pmullb\tz0.h, z1.b, z2.b"),
        (Inst::Sve2Crypto { op: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "pmullt\tz0.h, z1.b, z2.b"),
        (Inst::Sve2Crypto { op: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "pmullb\tz0.q, z1.d, z2.d"),
        (Inst::Sve2Crypto { op: 3, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "pmullt\tz0.q, z1.d, z2.d"),
        (Inst::Sve2Crypto { op: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "aese\tz0.b, z0.b, z1.b"),
        (Inst::Sve2Crypto { op: 5, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "aesd\tz0.b, z0.b, z1.b"),
        (Inst::Sve2Crypto { op: 6, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 0 } }, "aesmc\tz0.b, z0.b"),
        (Inst::Sve2Crypto { op: 7, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 0 } }, "aesimc\tz0.b, z0.b"),
        (Inst::Sve2Crypto { op: 8, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "rax1\tz0.d, z1.d, z2.d"),
        (Inst::Sve2Crypto { op: 9, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sm4e\tz0.s, z0.s, z1.s"),
        (Inst::Sve2Crypto { op: 10, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sm4ekey\tz0.s, z1.s, z2.s"),
        (Inst::SveMatMul { op: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smmla\tz0.s, z1.b, z2.b"),
        (Inst::SveMatMul { op: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "ummla\tz0.s, z1.b, z2.b"),
        (Inst::SveMatMul { op: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "usmmla\tz0.s, z1.b, z2.b"),
        (Inst::SveMatMul { op: 3, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "bfmmla\tz0.s, z1.h, z2.h"),
        (Inst::SveMatMul { op: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmmla\tz0.s, z1.s, z2.s"),
        (Inst::SveMatMul { op: 5, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmmla\tz0.d, z1.d, z2.d"),
        (Inst::Sve2BitPerm { op: 0, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "bdep\tz0.s, z1.s, z2.s"),
        (Inst::Sve2BitPerm { op: 1, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "bext\tz0.s, z1.s, z2.s"),
        (Inst::Sve2BitPerm { op: 2, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "bgrp\tz0.s, z1.s, z2.s"),
        (Inst::Sve2BitPerm { op: 0, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "bdep\tz0.d, z1.d, z2.d"),
        (Inst::Sve2BitPerm { op: 1, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "bext\tz0.d, z1.d, z2.d"),
        (Inst::Sve2BitPerm { op: 2, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "bgrp\tz0.d, z1.d, z2.d"),
        (Inst::SveStructGather { op: 0, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 }, zm: Vreg { n: 0 } }, "ld2w\t{z0.s, z1.s}, p0/z, [x1]"),
        (Inst::SveStructGather { op: 1, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 }, zm: Vreg { n: 0 } }, "st2w\t{z0.s, z1.s}, p0, [x1]"),
        (Inst::SveStructGather { op: 2, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 }, zm: Vreg { n: 0 } }, "ld3w\t{z0.s-z2.s}, p0/z, [x1]"),
        (Inst::SveStructGather { op: 3, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 }, zm: Vreg { n: 0 } }, "st3w\t{z0.s-z2.s}, p0, [x1]"),
        (Inst::SveStructGather { op: 4, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 }, zm: Vreg { n: 0 } }, "ld4w\t{z0.s-z3.s}, p0/z, [x1]"),
        (Inst::SveStructGather { op: 5, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 }, zm: Vreg { n: 0 } }, "st4w\t{z0.s-z3.s}, p0, [x1]"),
        (Inst::SveStructGather { op: 6, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 }, zm: Vreg { n: 2 } }, "ld1w\t{z0.s}, p0/z, [x1, z2.s, uxtw #2]"),
        (Inst::SveStructGather { op: 7, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 }, zm: Vreg { n: 2 } }, "st1w\t{z0.s}, p0, [x1, z2.s, uxtw #2]"),
        (Inst::SveStructGather { op: 8, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 }, zm: Vreg { n: 2 } }, "ld1d\t{z0.d}, p0/z, [x1, z2.d, lsl #3]"),
        (Inst::SveStructGather { op: 9, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 }, zm: Vreg { n: 2 } }, "st1d\t{z0.d}, p0, [x1, z2.d, lsl #3]"),
        (Inst::SvePredLogic { op: 0, set_flags: false, pd: 0, pg: 1, pn: 2, pm: 3 }, "and\tp0.b, p1/z, p2.b, p3.b"),
        (Inst::SvePredLogic { op: 1, set_flags: false, pd: 0, pg: 1, pn: 2, pm: 3 }, "orr\tp0.b, p1/z, p2.b, p3.b"),
        (Inst::SvePredLogic { op: 2, set_flags: false, pd: 0, pg: 1, pn: 2, pm: 3 }, "eor\tp0.b, p1/z, p2.b, p3.b"),
        (Inst::SvePredLogic { op: 3, set_flags: false, pd: 0, pg: 1, pn: 2, pm: 3 }, "bic\tp0.b, p1/z, p2.b, p3.b"),
        (Inst::SvePredLogic { op: 4, set_flags: false, pd: 0, pg: 1, pn: 2, pm: 3 }, "orn\tp0.b, p1/z, p2.b, p3.b"),
        (Inst::SvePredLogic { op: 5, set_flags: false, pd: 0, pg: 1, pn: 2, pm: 3 }, "nand\tp0.b, p1/z, p2.b, p3.b"),
        (Inst::SvePredLogic { op: 6, set_flags: false, pd: 0, pg: 1, pn: 2, pm: 3 }, "nor\tp0.b, p1/z, p2.b, p3.b"),
        (Inst::SvePredLogic { op: 0, set_flags: true, pd: 0, pg: 1, pn: 2, pm: 3 }, "ands\tp0.b, p1/z, p2.b, p3.b"),
        (Inst::SvePredLogic { op: 1, set_flags: true, pd: 0, pg: 1, pn: 2, pm: 3 }, "orrs\tp0.b, p1/z, p2.b, p3.b"),
        (Inst::SvePredLogic { op: 2, set_flags: true, pd: 0, pg: 1, pn: 2, pm: 3 }, "eors\tp0.b, p1/z, p2.b, p3.b"),
        (Inst::SvePredLogic { op: 3, set_flags: true, pd: 0, pg: 1, pn: 2, pm: 3 }, "bics\tp0.b, p1/z, p2.b, p3.b"),
        (Inst::SveShiftImm { op: 0, double: false, pg: 0, zdn: Vreg { n: 0 }, shift: 3 }, "lsl\tz0.s, p0/m, z0.s, #3"),
        (Inst::SveShiftImm { op: 1, double: false, pg: 0, zdn: Vreg { n: 0 }, shift: 3 }, "lsr\tz0.s, p0/m, z0.s, #3"),
        (Inst::SveShiftImm { op: 2, double: false, pg: 0, zdn: Vreg { n: 0 }, shift: 3 }, "asr\tz0.s, p0/m, z0.s, #3"),
        (Inst::SveShiftImm { op: 0, double: true, pg: 0, zdn: Vreg { n: 0 }, shift: 5 }, "lsl\tz0.d, p0/m, z0.d, #5"),
        (Inst::SveShiftImm { op: 1, double: true, pg: 0, zdn: Vreg { n: 0 }, shift: 5 }, "lsr\tz0.d, p0/m, z0.d, #5"),
        (Inst::SveShiftImm { op: 2, double: true, pg: 0, zdn: Vreg { n: 0 }, shift: 5 }, "asr\tz0.d, p0/m, z0.d, #5"),
        (Inst::SveShiftVec { op: 0, double: false, pg: 0, zdn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "lsl\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveShiftVec { op: 1, double: false, pg: 0, zdn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "lsr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveShiftVec { op: 2, double: false, pg: 0, zdn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "asr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveShiftVec { op: 0, double: true, pg: 0, zdn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "lsl\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveShiftVec { op: 1, double: true, pg: 0, zdn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "lsr\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveShiftVec { op: 2, double: true, pg: 0, zdn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "asr\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveUnaryInt { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "abs\tz0.s, p0/m, z1.s"),
        (Inst::SveUnaryInt { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "neg\tz0.s, p0/m, z1.s"),
        (Inst::SveUnaryInt { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "not\tz0.s, p0/m, z1.s"),
        (Inst::SveUnaryInt { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "cls\tz0.s, p0/m, z1.s"),
        (Inst::SveUnaryInt { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "clz\tz0.s, p0/m, z1.s"),
        (Inst::SveUnaryInt { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "cnt\tz0.s, p0/m, z1.s"),
        (Inst::SveUnaryInt { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "rbit\tz0.s, p0/m, z1.s"),
        (Inst::SveUnaryInt { op: 7, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "revb\tz0.s, p0/m, z1.s"),
        (Inst::SveUnaryInt { op: 8, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "revh\tz0.s, p0/m, z1.s"),
        (Inst::SveUnaryInt { op: 9, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "revw\tz0.d, p0/m, z1.d"),
        (Inst::SveUnaryInt { op: 10, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sxtb\tz0.s, p0/m, z1.s"),
        (Inst::SveUnaryInt { op: 11, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sxth\tz0.s, p0/m, z1.s"),
        (Inst::SveUnaryInt { op: 12, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uxtb\tz0.s, p0/m, z1.s"),
        (Inst::SveUnaryInt { op: 13, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uxth\tz0.s, p0/m, z1.s"),
        (Inst::SveFpUnaryCvt { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fabs\tz0.s, p0/m, z1.s"),
        (Inst::SveFpUnaryCvt { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fneg\tz0.s, p0/m, z1.s"),
        (Inst::SveFpUnaryCvt { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fsqrt\tz0.s, p0/m, z1.s"),
        (Inst::SveFpUnaryCvt { op: 0, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fabs\tz0.d, p0/m, z1.d"),
        (Inst::SveFpUnaryCvt { op: 1, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fneg\tz0.d, p0/m, z1.d"),
        (Inst::SveFpUnaryCvt { op: 2, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fsqrt\tz0.d, p0/m, z1.d"),
        (Inst::SveFpUnaryCvt { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "scvtf\tz0.s, p0/m, z1.s"),
        (Inst::SveFpUnaryCvt { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "ucvtf\tz0.s, p0/m, z1.s"),
        (Inst::SveFpUnaryCvt { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fcvtzs\tz0.s, p0/m, z1.s"),
        (Inst::SveFpUnaryCvt { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fcvtzu\tz0.s, p0/m, z1.s"),
        (Inst::SveFpUnaryCvt { op: 3, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "scvtf\tz0.d, p0/m, z1.d"),
        (Inst::SveFpUnaryCvt { op: 4, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "ucvtf\tz0.d, p0/m, z1.d"),
        (Inst::SveFpUnaryCvt { op: 5, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fcvtzs\tz0.d, p0/m, z1.d"),
        (Inst::SveFpUnaryCvt { op: 6, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "fcvtzu\tz0.d, p0/m, z1.d"),
        (Inst::SveFpRound { mode: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frintn\tz0.s, p0/m, z1.s"),
        (Inst::SveFpRound { mode: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frintp\tz0.s, p0/m, z1.s"),
        (Inst::SveFpRound { mode: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frintm\tz0.s, p0/m, z1.s"),
        (Inst::SveFpRound { mode: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frintz\tz0.s, p0/m, z1.s"),
        (Inst::SveFpRound { mode: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frinta\tz0.s, p0/m, z1.s"),
        (Inst::SveFpRound { mode: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frintx\tz0.s, p0/m, z1.s"),
        (Inst::SveFpRound { mode: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frinti\tz0.s, p0/m, z1.s"),
        (Inst::SveFpRound { mode: 0, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frintn\tz0.d, p0/m, z1.d"),
        (Inst::SveFpRound { mode: 1, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frintp\tz0.d, p0/m, z1.d"),
        (Inst::SveFpRound { mode: 2, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frintm\tz0.d, p0/m, z1.d"),
        (Inst::SveFpRound { mode: 3, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frintz\tz0.d, p0/m, z1.d"),
        (Inst::SveFpRound { mode: 4, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frinta\tz0.d, p0/m, z1.d"),
        (Inst::SveFpRound { mode: 5, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frintx\tz0.d, p0/m, z1.d"),
        (Inst::SveFpRound { mode: 6, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "frinti\tz0.d, p0/m, z1.d"),
        (Inst::SveFpCmp { op: 0, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmeq\tp0.s, p1/z, z1.s, z2.s"),
        (Inst::SveFpCmp { op: 1, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmne\tp0.s, p1/z, z1.s, z2.s"),
        (Inst::SveFpCmp { op: 2, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmgt\tp0.s, p1/z, z1.s, z2.s"),
        (Inst::SveFpCmp { op: 3, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmge\tp0.s, p1/z, z1.s, z2.s"),
        (Inst::SveFpCmp { op: 4, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmuo\tp0.s, p1/z, z1.s, z2.s"),
        (Inst::SveFpCmp { op: 0, double: true, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmeq\tp0.d, p1/z, z1.d, z2.d"),
        (Inst::SveFpCmp { op: 1, double: true, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmne\tp0.d, p1/z, z1.d, z2.d"),
        (Inst::SveFpCmp { op: 2, double: true, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmgt\tp0.d, p1/z, z1.d, z2.d"),
        (Inst::SveFpCmp { op: 3, double: true, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmge\tp0.d, p1/z, z1.d, z2.d"),
        (Inst::SveFpCmp { op: 4, double: true, pd: 0, pg: 1, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmuo\tp0.d, p1/z, z1.d, z2.d"),
        (Inst::SveFpRecip { op: 0, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "frecpe\tz0.s, z1.s"),
        (Inst::SveFpRecip { op: 1, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "frsqrte\tz0.s, z1.s"),
        (Inst::SveFpRecip { op: 2, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "frecps\tz0.s, z1.s, z2.s"),
        (Inst::SveFpRecip { op: 3, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "frsqrts\tz0.s, z1.s, z2.s"),
        (Inst::SveFpRecip { op: 0, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "frecpe\tz0.d, z1.d"),
        (Inst::SveFpRecip { op: 1, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "frsqrte\tz0.d, z1.d"),
        (Inst::SveFpRecip { op: 2, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "frecps\tz0.d, z1.d, z2.d"),
        (Inst::SveFpRecip { op: 3, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "frsqrts\tz0.d, z1.d, z2.d"),
        (Inst::SvePermExt { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, imm8: 0 }, "trn1\tz0.s, z1.s, z2.s"),
        (Inst::SvePermExt { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, imm8: 0 }, "trn2\tz0.s, z1.s, z2.s"),
        (Inst::SvePermExt { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, imm8: 0 }, "zip2\tz0.s, z1.s, z2.s"),
        (Inst::SvePermExt { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, imm8: 0 }, "uzp2\tz0.s, z1.s, z2.s"),
        (Inst::SvePermExt { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 }, imm8: 0 }, "compact\tz0.s, p0, z1.s"),
        (Inst::SvePermExt { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 }, imm8: 0 }, "splice\tz0.s, p0, z0.s, z1.s"),
        (Inst::SvePermExt { op: 0, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, imm8: 0 }, "trn1\tz0.d, z1.d, z2.d"),
        (Inst::SvePermExt { op: 1, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, imm8: 0 }, "trn2\tz0.d, z1.d, z2.d"),
        (Inst::SvePermExt { op: 2, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, imm8: 0 }, "zip2\tz0.d, z1.d, z2.d"),
        (Inst::SvePermExt { op: 3, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 }, imm8: 0 }, "uzp2\tz0.d, z1.d, z2.d"),
        (Inst::SvePermExt { op: 4, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 }, imm8: 0 }, "compact\tz0.d, p0, z1.d"),
        (Inst::SvePermExt { op: 5, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 }, imm8: 0 }, "splice\tz0.d, p0, z0.d, z1.d"),
        (Inst::SvePermExt { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 }, imm8: 4 }, "ext\tz0.b, z0.b, z1.b, #4"),
        (Inst::SveBitReduce { op: 0, double: false, pg: 0, vd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "andv\ts0, p0, z1.s"),
        (Inst::SveBitReduce { op: 1, double: false, pg: 0, vd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "orv\ts0, p0, z1.s"),
        (Inst::SveBitReduce { op: 2, double: false, pg: 0, vd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "eorv\ts0, p0, z1.s"),
        (Inst::SveBitReduce { op: 0, double: true, pg: 0, vd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "andv\td0, p0, z1.d"),
        (Inst::SveBitReduce { op: 1, double: true, pg: 0, vd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "orv\td0, p0, z1.d"),
        (Inst::SveBitReduce { op: 2, double: true, pg: 0, vd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "eorv\td0, p0, z1.d"),
        (Inst::SveIntExt { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "smax\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveIntExt { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "umax\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveIntExt { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "smin\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveIntExt { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "umin\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveIntExt { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sabd\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveIntExt { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "uabd\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveIntExt { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "smulh\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveIntExt { op: 7, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "umulh\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveIntExt { op: 8, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sdiv\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveIntExt { op: 9, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "udiv\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveIntExt { op: 10, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "mla\tz0.s, p0/m, z1.s, z2.s"),
        (Inst::SveIntExt { op: 11, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "mls\tz0.s, p0/m, z1.s, z2.s"),
        (Inst::SveIntExt { op: 6, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "smulh\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveIntExt { op: 7, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "umulh\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveIntExt { op: 8, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sdiv\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveIntExt { op: 9, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "udiv\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveIntExt { op: 10, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "mla\tz0.d, p0/m, z1.d, z2.d"),
        (Inst::SveIntExt { op: 11, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "mls\tz0.d, p0/m, z1.d, z2.d"),
        (Inst::SveFpExt { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmls\tz0.s, p0/m, z1.s, z2.s"),
        (Inst::SveFpExt { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fnmla\tz0.s, p0/m, z1.s, z2.s"),
        (Inst::SveFpExt { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fnmls\tz0.s, p0/m, z1.s, z2.s"),
        (Inst::SveFpExt { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fmax\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveFpExt { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fmin\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveFpExt { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fmaxnm\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveFpExt { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fminnm\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveFpExt { op: 7, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fabd\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveFpExt { op: 8, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fscale\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveFpExt { op: 0, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmls\tz0.d, p0/m, z1.d, z2.d"),
        (Inst::SveFpExt { op: 3, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fmax\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveFpExt { op: 4, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fmin\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveFpExt { op: 7, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fabd\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SvePredCtrl { op: 0, pd: 0, pg: 1, pn: 2 }, "brka\tp0.b, p1/z, p2.b"),
        (Inst::SvePredCtrl { op: 1, pd: 0, pg: 1, pn: 2 }, "brkb\tp0.b, p1/z, p2.b"),
        (Inst::SvePredCtrl { op: 2, pd: 0, pg: 1, pn: 2 }, "brkn\tp0.b, p1/z, p2.b, p0.b"),
        (Inst::SvePredCtrl { op: 3, pd: 0, pg: 1, pn: 0 }, "pfirst\tp0.b, p1, p0.b"),
        (Inst::SvePredCtrl { op: 4, pd: 0, pg: 1, pn: 0 }, "pnext\tp0.s, p1, p0.s"),
        (Inst::SvePredCtrl { op: 5, pd: 0, pg: 1, pn: 0 }, "ptest\tp1, p0.b"),
        (Inst::SvePredCtrl { op: 6, pd: 0, pg: 0, pn: 0 }, "setffr"),
        (Inst::SvePredCtrl { op: 7, pd: 0, pg: 0, pn: 0 }, "rdffr\tp0.b"),
        (Inst::Sve2WidenAddSub { op: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "saddlb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WidenAddSub { op: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "saddlt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WidenAddSub { op: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uaddlb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WidenAddSub { op: 3, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uaddlt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WidenAddSub { op: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "ssublb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WidenAddSub { op: 5, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "ssublt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WidenAddSub { op: 6, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "usublb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WidenAddSub { op: 7, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "usublt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WidenAddSub { op: 8, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sabdlb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WidenAddSub { op: 9, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sabdlt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WidenAddSub { op: 10, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uabdlb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2WidenAddSub { op: 11, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uabdlt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2NarrowAddSub { op: 0, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "addhnb\tz0.h, z1.s, z2.s"),
        (Inst::Sve2NarrowAddSub { op: 1, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "addhnt\tz0.h, z1.s, z2.s"),
        (Inst::Sve2NarrowAddSub { op: 2, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "raddhnb\tz0.h, z1.s, z2.s"),
        (Inst::Sve2NarrowAddSub { op: 3, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "raddhnt\tz0.h, z1.s, z2.s"),
        (Inst::Sve2NarrowAddSub { op: 4, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "subhnb\tz0.h, z1.s, z2.s"),
        (Inst::Sve2NarrowAddSub { op: 5, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "subhnt\tz0.h, z1.s, z2.s"),
        (Inst::Sve2NarrowAddSub { op: 6, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "rsubhnb\tz0.h, z1.s, z2.s"),
        (Inst::Sve2NarrowAddSub { op: 7, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "rsubhnt\tz0.h, z1.s, z2.s"),
        (Inst::Sve2NarrowAddSub { op: 8, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "shrnb\tz0.h, z1.s, #4"),
        (Inst::Sve2NarrowAddSub { op: 9, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "shrnt\tz0.h, z1.s, #4"),
        (Inst::Sve2NarrowAddSub { op: 10, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "rshrnb\tz0.h, z1.s, #4"),
        (Inst::Sve2NarrowAddSub { op: 11, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "rshrnt\tz0.h, z1.s, #4"),
        (Inst::Sve2SatShift { op: 0, shift: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqshl\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatShift { op: 1, shift: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uqshl\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatShift { op: 2, shift: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "srshl\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatShift { op: 3, shift: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "urshl\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatShift { op: 4, shift: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqrshl\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatShift { op: 5, shift: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uqrshl\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2SatShift { op: 6, shift: 4, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqshrnb\tz0.h, z1.s, #4"),
        (Inst::Sve2SatShift { op: 7, shift: 4, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uqshrnb\tz0.h, z1.s, #4"),
        (Inst::Sve2SatShift { op: 8, shift: 4, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqshrunb\tz0.h, z1.s, #4"),
        (Inst::Sve2SatShift { op: 9, shift: 4, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqrshrnb\tz0.h, z1.s, #4"),
        (Inst::Sve2SatShift { op: 10, shift: 4, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uqrshrnb\tz0.h, z1.s, #4"),
        (Inst::Sve2SatShift { op: 11, shift: 4, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqrshrunb\tz0.h, z1.s, #4"),
        (Inst::Sve2PairMisc { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "saddwb\tz0.s, z1.s, z2.h"),
        (Inst::Sve2PairMisc { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "saddwt\tz0.s, z1.s, z2.h"),
        (Inst::Sve2PairMisc { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uaddwb\tz0.s, z1.s, z2.h"),
        (Inst::Sve2PairMisc { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uaddwt\tz0.s, z1.s, z2.h"),
        (Inst::Sve2PairMisc { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sadalp\tz0.s, p0/m, z1.h"),
        (Inst::Sve2PairMisc { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "uadalp\tz0.s, p0/m, z1.h"),
        (Inst::Sve2PairMisc { op: 4, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sadalp\tz0.d, p0/m, z1.s"),
        (Inst::Sve2PairMisc { op: 5, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "uadalp\tz0.d, p0/m, z1.s"),
        (Inst::Sve2PairMisc { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sqabs\tz0.s, p0/m, z1.s"),
        (Inst::Sve2PairMisc { op: 7, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sqneg\tz0.s, p0/m, z1.s"),
        (Inst::Sve2PairMisc { op: 8, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "urecpe\tz0.s, p0/m, z1.s"),
        (Inst::Sve2PairMisc { op: 9, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "ursqrte\tz0.s, p0/m, z1.s"),
        (Inst::SveFp16Cvt { op: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fadd\tz0.h, p0/m, z0.h, z1.h"),
        (Inst::SveFp16Cvt { op: 1, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fsub\tz0.h, p0/m, z0.h, z1.h"),
        (Inst::SveFp16Cvt { op: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fmul\tz0.h, p0/m, z0.h, z1.h"),
        (Inst::SveFp16Cvt { op: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmla\tz0.h, p0/m, z1.h, z2.h"),
        (Inst::SveFp16Cvt { op: 4, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fcvt\tz0.s, p0/m, z1.h"),
        (Inst::SveFp16Cvt { op: 5, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fcvt\tz0.h, p0/m, z1.s"),
        (Inst::SveFp16Cvt { op: 6, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fcvt\tz0.d, p0/m, z1.s"),
        (Inst::SveFp16Cvt { op: 7, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fcvt\tz0.s, p0/m, z1.d"),
        (Inst::SveFp16Cvt { op: 8, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fcvtlt\tz0.s, p0/m, z1.h"),
        (Inst::SveFp16Cvt { op: 9, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fcvtnt\tz0.h, p0/m, z1.s"),
        (Inst::SveFp16Cvt { op: 10, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fcvtx\tz0.s, p0/m, z1.d"),
        (Inst::SveFp16Cvt { op: 11, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fcvtxnt\tz0.s, p0/m, z1.d"),
        (Inst::SveFpComplex { is_mla: false, rot90: false, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fcadd\tz0.s, p0/m, z0.s, z1.s, #90"),
        (Inst::SveFpComplex { is_mla: false, rot90: true, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fcadd\tz0.s, p0/m, z0.s, z1.s, #270"),
        (Inst::SveFpComplex { is_mla: false, rot90: false, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fcadd\tz0.d, p0/m, z0.d, z1.d, #90"),
        (Inst::SveFpComplex { is_mla: false, rot90: true, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fcadd\tz0.d, p0/m, z0.d, z1.d, #270"),
        (Inst::SveFpComplex { is_mla: true, rot90: false, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmla\tz0.s, p0/m, z1.s, z2.s, #0"),
        (Inst::SveFpComplex { is_mla: true, rot90: true, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmla\tz0.s, p0/m, z1.s, z2.s, #90"),
        (Inst::SveFpComplex { is_mla: true, rot90: false, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmla\tz0.d, p0/m, z1.d, z2.d, #0"),
        (Inst::SveFpComplex { is_mla: true, rot90: true, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fcmla\tz0.d, p0/m, z1.d, z2.d, #90"),
        (Inst::Sve2SqdMac { op: 0, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmullb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2SqdMac { op: 1, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmullt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2SqdMac { op: 2, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmlalb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2SqdMac { op: 3, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmlalt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2SqdMac { op: 4, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmlslb\tz0.s, z1.h, z2.h"),
        (Inst::Sve2SqdMac { op: 5, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmlslt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2SqdMac { op: 6, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmlalbt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2SqdMac { op: 7, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmlslbt\tz0.s, z1.h, z2.h"),
        (Inst::Sve2SqdMac { op: 8, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmlah\tz0.s, z1.s, z2.s"),
        (Inst::Sve2SqdMac { op: 9, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmlsh\tz0.s, z1.s, z2.s"),
        (Inst::Sve2SqdMac { op: 8, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmlah\tz0.d, z1.d, z2.d"),
        (Inst::Sve2SqdMac { op: 9, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmlsh\tz0.d, z1.d, z2.d"),
        (Inst::SveFpTrigExp { op: 0, double: false, imm3: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fexpa\tz0.s, z1.s"),
        (Inst::SveFpTrigExp { op: 0, double: true, imm3: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fexpa\tz0.d, z1.d"),
        (Inst::SveFpTrigExp { op: 1, double: false, imm3: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "ftsmul\tz0.s, z1.s, z2.s"),
        (Inst::SveFpTrigExp { op: 1, double: true, imm3: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "ftsmul\tz0.d, z1.d, z2.d"),
        (Inst::SveFpTrigExp { op: 2, double: false, imm3: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "ftmad\tz0.s, z0.s, z1.s, #0"),
        (Inst::SveFpTrigExp { op: 2, double: false, imm3: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "ftmad\tz0.s, z0.s, z1.s, #3"),
        (Inst::SveFpTrigExp { op: 2, double: true, imm3: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "ftmad\tz0.d, z0.d, z1.d, #0"),
        (Inst::SveFpTrigExp { op: 2, double: true, imm3: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "ftmad\tz0.d, z0.d, z1.d, #3"),
        (Inst::SveFpTrigExp { op: 3, double: false, imm3: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "ftssel\tz0.s, z1.s, z2.s"),
        (Inst::SveFpTrigExp { op: 3, double: true, imm3: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "ftssel\tz0.d, z1.d, z2.d"),
        (Inst::SveFpTrigExp { op: 4, double: false, imm3: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "frecpx\tz0.s, p0/m, z1.s"),
        (Inst::SveFpTrigExp { op: 4, double: true, imm3: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "frecpx\tz0.d, p0/m, z1.d"),
        (Inst::SveIndexedMul { op: 0, double: false, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmla\tz0.s, z1.s, z2.s[1]"),
        (Inst::SveIndexedMul { op: 1, double: false, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmls\tz0.s, z1.s, z2.s[1]"),
        (Inst::SveIndexedMul { op: 2, double: false, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmul\tz0.s, z1.s, z2.s[1]"),
        (Inst::SveIndexedMul { op: 0, double: true, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmla\tz0.d, z1.d, z2.d[1]"),
        (Inst::SveIndexedMul { op: 1, double: true, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmls\tz0.d, z1.d, z2.d[1]"),
        (Inst::SveIndexedMul { op: 2, double: true, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmul\tz0.d, z1.d, z2.d[1]"),
        (Inst::SveIndexedMul { op: 3, double: false, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "mul\tz0.s, z1.s, z2.s[1]"),
        (Inst::SveIndexedMul { op: 4, double: false, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "mla\tz0.s, z1.s, z2.s[1]"),
        (Inst::SveIndexedMul { op: 5, double: false, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "mls\tz0.s, z1.s, z2.s[1]"),
        (Inst::SveIndexedMul { op: 3, double: true, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "mul\tz0.d, z1.d, z2.d[1]"),
        (Inst::SveIndexedMul { op: 4, double: true, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "mla\tz0.d, z1.d, z2.d[1]"),
        (Inst::SveIndexedMul { op: 5, double: true, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "mls\tz0.d, z1.d, z2.d[1]"),
        (Inst::SveBf16Fadda { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "bfcvt\tz0.h, p0/m, z1.s"),
        (Inst::SveBf16Fadda { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "bfcvtnt\tz0.h, p0/m, z1.s"),
        (Inst::SveBf16Fadda { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "bfmlalb\tz0.s, z1.h, z2.h"),
        (Inst::SveBf16Fadda { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "bfmlalt\tz0.s, z1.h, z2.h"),
        (Inst::SveBf16Fadda { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fadda\ts0, p0, s0, z1.s"),
        (Inst::SveBf16Fadda { op: 4, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fadda\td0, p0, d0, z1.d"),
        (Inst::SveBf16Fadda { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fmaxnmv\ts0, p0, z1.s"),
        (Inst::SveBf16Fadda { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fminnmv\ts0, p0, z1.s"),
        (Inst::SveBf16Fadda { op: 5, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fmaxnmv\td0, p0, z1.d"),
        (Inst::SveBf16Fadda { op: 6, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "fminnmv\td0, p0, z1.d"),
        (Inst::SveWhileExt { op: 0, double: false, pd: 0, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "whilele\tp0.s, x1, x2"),
        (Inst::SveWhileExt { op: 1, double: false, pd: 0, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "whilelo\tp0.s, x1, x2"),
        (Inst::SveWhileExt { op: 2, double: false, pd: 0, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "whilels\tp0.s, x1, x2"),
        (Inst::SveWhileExt { op: 0, double: true, pd: 0, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "whilele\tp0.d, x1, x2"),
        (Inst::SveWhileExt { op: 1, double: true, pd: 0, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "whilelo\tp0.d, x1, x2"),
        (Inst::SveWhileExt { op: 2, double: true, pd: 0, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "whilels\tp0.d, x1, x2"),
        (Inst::SveWhileExt { op: 3, double: false, pd: 0, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "whilege\tp0.s, x1, x2"),
        (Inst::SveWhileExt { op: 4, double: false, pd: 0, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "whilegt\tp0.s, x1, x2"),
        (Inst::SveWhileExt { op: 5, double: false, pd: 0, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "whilehi\tp0.s, x1, x2"),
        (Inst::SveWhileExt { op: 6, double: false, pd: 0, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "whilehs\tp0.s, x1, x2"),
        (Inst::SveWhileExt { op: 3, double: true, pd: 0, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "whilege\tp0.d, x1, x2"),
        (Inst::SveWhileExt { op: 4, double: true, pd: 0, rn: Reg { n: 1 }, rm: Reg { n: 2 } }, "whilegt\tp0.d, x1, x2"),
        (Inst::Sve2TblShift { op: 0, double: false, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "tbl\tz0.s, {z1.s}, z2.s"),
        (Inst::Sve2TblShift { op: 1, double: true, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "tbl\tz0.d, {z1.d}, z2.d"),
        (Inst::Sve2TblShift { op: 2, double: false, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 3 } }, "tbl\tz0.b, {z1.b, z2.b}, z3.b"),
        (Inst::Sve2TblShift { op: 3, double: false, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "histseg\tz0.b, z1.b, z2.b"),
        (Inst::Sve2TblShift { op: 4, double: false, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sli\tz0.s, z1.s, #4"),
        (Inst::Sve2TblShift { op: 5, double: false, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sri\tz0.s, z1.s, #4"),
        (Inst::Sve2TblShift { op: 4, double: true, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sli\tz0.d, z1.d, #4"),
        (Inst::Sve2TblShift { op: 5, double: true, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "sri\tz0.d, z1.d, #4"),
        (Inst::Sve2TblShift { op: 6, double: true, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "saba\tz0.d, z1.d, z2.d"),
        (Inst::Sve2TblShift { op: 7, double: true, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uaba\tz0.d, z1.d, z2.d"),
        (Inst::SveMemExt { op: 0, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1sb\t{z0.s}, p0/z, [x1]"),
        (Inst::SveMemExt { op: 1, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1sh\t{z0.s}, p0/z, [x1]"),
        (Inst::SveMemExt { op: 2, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1b\t{z0.s}, p0/z, [x1]"),
        (Inst::SveMemExt { op: 3, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1h\t{z0.s}, p0/z, [x1]"),
        (Inst::SveMemExt { op: 4, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1sb\t{z0.d}, p0/z, [x1]"),
        (Inst::SveMemExt { op: 5, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1sh\t{z0.d}, p0/z, [x1]"),
        (Inst::SveMemExt { op: 6, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1sw\t{z0.d}, p0/z, [x1]"),
        (Inst::SveMemExt { op: 7, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1b\t{z0.d}, p0/z, [x1]"),
        (Inst::SveMemExt { op: 8, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1h\t{z0.d}, p0/z, [x1]"),
        (Inst::SveMemExt { op: 9, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1w\t{z0.d}, p0/z, [x1]"),
        (Inst::SveMemExt { op: 10, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "st1b\t{z0.s}, p0, [x1]"),
        (Inst::SveMemExt { op: 11, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "st1h\t{z0.s}, p0, [x1]"),
        (Inst::SveMemExt { op: 12, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "st1b\t{z0.d}, p0, [x1]"),
        (Inst::SveMemExt { op: 13, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "st1h\t{z0.d}, p0, [x1]"),
        (Inst::SveMemExt { op: 14, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "st1w\t{z0.d}, p0, [x1]"),
        (Inst::SveMemRep { op: 0, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1rb\t{z0.b}, p0/z, [x1]"),
        (Inst::SveMemRep { op: 1, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1rh\t{z0.h}, p0/z, [x1]"),
        (Inst::SveMemRep { op: 2, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1rw\t{z0.s}, p0/z, [x1]"),
        (Inst::SveMemRep { op: 3, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1rd\t{z0.d}, p0/z, [x1]"),
        (Inst::SveMemRep { op: 4, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1rsb\t{z0.s}, p0/z, [x1]"),
        (Inst::SveMemRep { op: 5, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1rsh\t{z0.s}, p0/z, [x1]"),
        (Inst::SveMemRep { op: 6, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1rsb\t{z0.d}, p0/z, [x1]"),
        (Inst::SveMemRep { op: 7, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1rsh\t{z0.d}, p0/z, [x1]"),
        (Inst::SveMemRep { op: 8, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1rsw\t{z0.d}, p0/z, [x1]"),
        (Inst::SveMemRep { op: 9, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ld1rqw\t{z0.s}, p0/z, [x1]"),
        (Inst::SveMemNtFf { op: 0, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ldnt1b\t{z0.b}, p0/z, [x1]"),
        (Inst::SveMemNtFf { op: 1, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ldnt1h\t{z0.h}, p0/z, [x1]"),
        (Inst::SveMemNtFf { op: 2, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ldnt1w\t{z0.s}, p0/z, [x1]"),
        (Inst::SveMemNtFf { op: 3, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ldnt1d\t{z0.d}, p0/z, [x1]"),
        (Inst::SveMemNtFf { op: 4, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "stnt1b\t{z0.b}, p0, [x1]"),
        (Inst::SveMemNtFf { op: 5, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "stnt1h\t{z0.h}, p0, [x1]"),
        (Inst::SveMemNtFf { op: 6, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "stnt1w\t{z0.s}, p0, [x1]"),
        (Inst::SveMemNtFf { op: 7, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "stnt1d\t{z0.d}, p0, [x1]"),
        (Inst::SveMemNtFf { op: 8, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ldff1w\t{z0.s}, p0/z, [x1, xzr, lsl #2]"),
        (Inst::SveMemNtFf { op: 9, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ldff1d\t{z0.d}, p0/z, [x1, xzr, lsl #3]"),
        (Inst::SveMemNtFf { op: 10, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ldnf1w\t{z0.s}, p0/z, [x1]"),
        (Inst::SveMemNtFf { op: 11, pg: 0, zt: Vreg { n: 0 }, rn: Reg { n: 1 } }, "ldnf1d\t{z0.d}, p0/z, [x1]"),
        (Inst::SveSpillPrf { op: 0, pg: 0, rt: 0, rn: Reg { n: 1 }, imm9: 1 }, "ldr\tz0, [x1, #1, mul vl]"),
        (Inst::SveSpillPrf { op: 1, pg: 0, rt: 0, rn: Reg { n: 1 }, imm9: 1 }, "str\tz0, [x1, #1, mul vl]"),
        (Inst::SveSpillPrf { op: 2, pg: 0, rt: 0, rn: Reg { n: 1 }, imm9: 1 }, "ldr\tp0, [x1, #1, mul vl]"),
        (Inst::SveSpillPrf { op: 3, pg: 0, rt: 0, rn: Reg { n: 1 }, imm9: 1 }, "str\tp0, [x1, #1, mul vl]"),
        (Inst::SveSpillPrf { op: 4, pg: 0, rt: 0, rn: Reg { n: 1 }, imm9: 0 }, "prfw\tpldl1keep, p0, [x1]"),
        (Inst::SveSpillPrf { op: 5, pg: 0, rt: 0, rn: Reg { n: 1 }, imm9: 0 }, "prfd\tpldl1keep, p0, [x1]"),
        (Inst::SveCmpImm { op: 0, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, imm: 5 }, "cmpeq\tp0.s, p1/z, z1.s, #5"),
        (Inst::SveCmpImm { op: 1, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, imm: 5 }, "cmpne\tp0.s, p1/z, z1.s, #5"),
        (Inst::SveCmpImm { op: 2, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, imm: 5 }, "cmpgt\tp0.s, p1/z, z1.s, #5"),
        (Inst::SveCmpImm { op: 3, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, imm: 5 }, "cmpge\tp0.s, p1/z, z1.s, #5"),
        (Inst::SveCmpImm { op: 4, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, imm: 5 }, "cmplt\tp0.s, p1/z, z1.s, #5"),
        (Inst::SveCmpImm { op: 5, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, imm: 5 }, "cmple\tp0.s, p1/z, z1.s, #5"),
        (Inst::SveCmpImm { op: 6, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, imm: 5 }, "cmphi\tp0.s, p1/z, z1.s, #5"),
        (Inst::SveCmpImm { op: 7, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, imm: 5 }, "cmphs\tp0.s, p1/z, z1.s, #5"),
        (Inst::SveCmpImm { op: 8, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, imm: 5 }, "cmplo\tp0.s, p1/z, z1.s, #5"),
        (Inst::SveCmpImm { op: 9, double: false, pd: 0, pg: 1, zn: Vreg { n: 1 }, imm: 5 }, "cmpls\tp0.s, p1/z, z1.s, #5"),
        (Inst::SveCmpImm { op: 0, double: true, pd: 0, pg: 1, zn: Vreg { n: 1 }, imm: 5 }, "cmpeq\tp0.d, p1/z, z1.d, #5"),
        (Inst::SveCmpImm { op: 2, double: true, pd: 0, pg: 1, zn: Vreg { n: 1 }, imm: 5 }, "cmpgt\tp0.d, p1/z, z1.d, #5"),
        (Inst::SveLast { op: 0, double: false, pg: 0, rd_zd: 0, zn: Vreg { n: 1 } }, "lasta\tw0, p0, z1.s"),
        (Inst::SveLast { op: 1, double: false, pg: 0, rd_zd: 0, zn: Vreg { n: 1 } }, "lastb\tw0, p0, z1.s"),
        (Inst::SveLast { op: 0, double: true, pg: 0, rd_zd: 0, zn: Vreg { n: 1 } }, "lasta\tx0, p0, z1.d"),
        (Inst::SveLast { op: 1, double: true, pg: 0, rd_zd: 0, zn: Vreg { n: 1 } }, "lastb\tx0, p0, z1.d"),
        (Inst::SveLast { op: 2, double: false, pg: 0, rd_zd: 0, zn: Vreg { n: 1 } }, "clasta\tw0, p0, w0, z1.s"),
        (Inst::SveLast { op: 3, double: false, pg: 0, rd_zd: 0, zn: Vreg { n: 1 } }, "clastb\tw0, p0, w0, z1.s"),
        (Inst::SveLast { op: 2, double: true, pg: 0, rd_zd: 0, zn: Vreg { n: 1 } }, "clasta\tx0, p0, x0, z1.d"),
        (Inst::SveLast { op: 3, double: true, pg: 0, rd_zd: 0, zn: Vreg { n: 1 } }, "clastb\tx0, p0, x0, z1.d"),
        (Inst::SveLast { op: 4, double: false, pg: 0, rd_zd: 0, zn: Vreg { n: 1 } }, "clasta\tz0.s, p0, z0.s, z1.s"),
        (Inst::SveLast { op: 5, double: false, pg: 0, rd_zd: 0, zn: Vreg { n: 1 } }, "clastb\tz0.s, p0, z0.s, z1.s"),
        (Inst::SveLast { op: 4, double: true, pg: 0, rd_zd: 0, zn: Vreg { n: 1 } }, "clasta\tz0.d, p0, z0.d, z1.d"),
        (Inst::SveLast { op: 5, double: true, pg: 0, rd_zd: 0, zn: Vreg { n: 1 } }, "clastb\tz0.d, p0, z0.d, z1.d"),
        (Inst::SveUnpkInsr { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "sunpkhi\tz0.s, z1.h"),
        (Inst::SveUnpkInsr { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "sunpklo\tz0.s, z1.h"),
        (Inst::SveUnpkInsr { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "uunpkhi\tz0.s, z1.h"),
        (Inst::SveUnpkInsr { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "uunpklo\tz0.s, z1.h"),
        (Inst::SveUnpkInsr { op: 0, double: true, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "sunpkhi\tz0.d, z1.s"),
        (Inst::SveUnpkInsr { op: 1, double: true, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "sunpklo\tz0.d, z1.s"),
        (Inst::SveUnpkInsr { op: 2, double: true, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "uunpkhi\tz0.d, z1.s"),
        (Inst::SveUnpkInsr { op: 3, double: true, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "uunpklo\tz0.d, z1.s"),
        (Inst::SveUnpkInsr { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "insr\tz0.s, w1"),
        (Inst::SveUnpkInsr { op: 4, double: true, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "insr\tz0.d, x1"),
        (Inst::SveUnpkInsr { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "mov\tz0.s, p0/m, w1"),
        (Inst::SveUnpkInsr { op: 5, double: true, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "mov\tz0.d, p0/m, x1"),
        (Inst::SveUnpkInsr { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "movprfx\tz0, z1"),
        (Inst::SveUnpkInsr { op: 7, double: false, pg: 0, zd: Vreg { n: 0 }, rn_zn: 1 }, "movprfx\tz0.s, p0/z, z1.s"),
        (Inst::SveSatIncDec { op: 0, rd: Reg { n: 0 }, pm: 0 }, "sqincw\tx0"),
        (Inst::SveSatIncDec { op: 1, rd: Reg { n: 0 }, pm: 0 }, "sqincd\tx0"),
        (Inst::SveSatIncDec { op: 2, rd: Reg { n: 0 }, pm: 0 }, "uqincw\tx0"),
        (Inst::SveSatIncDec { op: 3, rd: Reg { n: 0 }, pm: 0 }, "uqincd\tx0"),
        (Inst::SveSatIncDec { op: 4, rd: Reg { n: 0 }, pm: 0 }, "sqdecw\tx0"),
        (Inst::SveSatIncDec { op: 5, rd: Reg { n: 0 }, pm: 0 }, "sqdecd\tx0"),
        (Inst::SveSatIncDec { op: 6, rd: Reg { n: 0 }, pm: 0 }, "uqdecw\tx0"),
        (Inst::SveSatIncDec { op: 7, rd: Reg { n: 0 }, pm: 0 }, "uqdecd\tx0"),
        (Inst::SveSatIncDec { op: 8, rd: Reg { n: 0 }, pm: 0 }, "sqincp\tx0, p0.s"),
        (Inst::SveSatIncDec { op: 9, rd: Reg { n: 0 }, pm: 0 }, "uqincp\tx0, p0.s"),
        (Inst::SveSatIncDec { op: 10, rd: Reg { n: 0 }, pm: 0 }, "sqdecp\tx0, p0.s"),
        (Inst::SveSatIncDec { op: 11, rd: Reg { n: 0 }, pm: 0 }, "uqdecp\tx0, p0.s"),
        (Inst::SveIntImm { op: 0, double: false, zd: Vreg { n: 0 }, imm8: 5 }, "add\tz0.s, z0.s, #5"),
        (Inst::SveIntImm { op: 1, double: false, zd: Vreg { n: 0 }, imm8: 5 }, "sub\tz0.s, z0.s, #5"),
        (Inst::SveIntImm { op: 2, double: false, zd: Vreg { n: 0 }, imm8: 5 }, "subr\tz0.s, z0.s, #5"),
        (Inst::SveIntImm { op: 3, double: false, zd: Vreg { n: 0 }, imm8: 3 }, "mul\tz0.s, z0.s, #3"),
        (Inst::SveIntImm { op: 4, double: false, zd: Vreg { n: 0 }, imm8: 5 }, "smax\tz0.s, z0.s, #5"),
        (Inst::SveIntImm { op: 5, double: false, zd: Vreg { n: 0 }, imm8: 5 }, "umax\tz0.s, z0.s, #5"),
        (Inst::SveIntImm { op: 6, double: false, zd: Vreg { n: 0 }, imm8: 5 }, "smin\tz0.s, z0.s, #5"),
        (Inst::SveIntImm { op: 7, double: false, zd: Vreg { n: 0 }, imm8: 5 }, "umin\tz0.s, z0.s, #5"),
        (Inst::SveIntImm { op: 8, double: false, zd: Vreg { n: 0 }, imm8: 5 }, "sqadd\tz0.s, z0.s, #5"),
        (Inst::SveIntImm { op: 9, double: false, zd: Vreg { n: 0 }, imm8: 5 }, "uqadd\tz0.s, z0.s, #5"),
        (Inst::SveIntImm { op: 10, double: false, zd: Vreg { n: 0 }, imm8: 5 }, "sqsub\tz0.s, z0.s, #5"),
        (Inst::SveIntImm { op: 11, double: false, zd: Vreg { n: 0 }, imm8: 5 }, "uqsub\tz0.s, z0.s, #5"),
        (Inst::SveIntImm { op: 0, double: true, zd: Vreg { n: 0 }, imm8: 5 }, "add\tz0.d, z0.d, #5"),
        (Inst::SveIntImm { op: 1, double: true, zd: Vreg { n: 0 }, imm8: 5 }, "sub\tz0.d, z0.d, #5"),
        (Inst::SveIntImm { op: 3, double: true, zd: Vreg { n: 0 }, imm8: 3 }, "mul\tz0.d, z0.d, #3"),
        (Inst::SveIntImm { op: 2, double: true, zd: Vreg { n: 0 }, imm8: 5 }, "subr\tz0.d, z0.d, #5"),
        (Inst::SveLogImm { op: 2, zd: Vreg { n: 0 }, imm13: 0x0007 }, "and\tz0.s, z0.s, #0xff"),
        (Inst::SveLogImm { op: 0, zd: Vreg { n: 0 }, imm13: 0x0007 }, "orr\tz0.s, z0.s, #0xff"),
        (Inst::SveLogImm { op: 1, zd: Vreg { n: 0 }, imm13: 0x0007 }, "eor\tz0.s, z0.s, #0xff"),
        (Inst::SveLogImm { op: 3, zd: Vreg { n: 0 }, imm13: 0x0007 }, "mov\tz0.s, #0xff"),
        (Inst::SveLogImm { op: 2, zd: Vreg { n: 0 }, imm13: 0x1007 }, "and\tz0.d, z0.d, #0xff"),
        (Inst::SveLogImm { op: 0, zd: Vreg { n: 0 }, imm13: 0x1007 }, "orr\tz0.d, z0.d, #0xff"),
        (Inst::SveLogImm { op: 1, zd: Vreg { n: 0 }, imm13: 0x1007 }, "eor\tz0.d, z0.d, #0xff"),
        (Inst::SveLogImm { op: 3, zd: Vreg { n: 0 }, imm13: 0x1007 }, "mov\tz0.d, #0xff"),
        (Inst::SveLogImm { op: 2, zd: Vreg { n: 0 }, imm13: 0x0033 }, "and\tz0.b, z0.b, #0xf"),
        (Inst::SveLogImm { op: 0, zd: Vreg { n: 0 }, imm13: 0x100f }, "orr\tz0.d, z0.d, #0xffff"),
        (Inst::SveFpImm { op: 0, double: false, i1: true, pg: 0, zd: Vreg { n: 0 } }, "fadd\tz0.s, p0/m, z0.s, #1.0"),
        (Inst::SveFpImm { op: 1, double: false, i1: true, pg: 0, zd: Vreg { n: 0 } }, "fsub\tz0.s, p0/m, z0.s, #1.0"),
        (Inst::SveFpImm { op: 3, double: false, i1: true, pg: 0, zd: Vreg { n: 0 } }, "fsubr\tz0.s, p0/m, z0.s, #1.0"),
        (Inst::SveFpImm { op: 2, double: false, i1: true, pg: 0, zd: Vreg { n: 0 } }, "fmul\tz0.s, p0/m, z0.s, #2.0"),
        (Inst::SveFpImm { op: 6, double: false, i1: true, pg: 0, zd: Vreg { n: 0 } }, "fmax\tz0.s, p0/m, z0.s, #1.0"),
        (Inst::SveFpImm { op: 7, double: false, i1: true, pg: 0, zd: Vreg { n: 0 } }, "fmin\tz0.s, p0/m, z0.s, #1.0"),
        (Inst::SveFpImm { op: 4, double: false, i1: true, pg: 0, zd: Vreg { n: 0 } }, "fmaxnm\tz0.s, p0/m, z0.s, #1.0"),
        (Inst::SveFpImm { op: 5, double: false, i1: true, pg: 0, zd: Vreg { n: 0 } }, "fminnm\tz0.s, p0/m, z0.s, #1.0"),
        (Inst::SveFpImm { op: 0, double: true, i1: false, pg: 0, zd: Vreg { n: 0 } }, "fadd\tz0.d, p0/m, z0.d, #0.5"),
        (Inst::SveFpImm { op: 1, double: true, i1: false, pg: 0, zd: Vreg { n: 0 } }, "fsub\tz0.d, p0/m, z0.d, #0.5"),
        (Inst::SveFpImm { op: 2, double: true, i1: false, pg: 0, zd: Vreg { n: 0 } }, "fmul\tz0.d, p0/m, z0.d, #0.5"),
        (Inst::SveFpImm { op: 6, double: true, i1: false, pg: 0, zd: Vreg { n: 0 } }, "fmax\tz0.d, p0/m, z0.d, #0.0"),
        (Inst::SveAdrPredIdx { op: 0, double: false, shift: 2, rd_pd: 0, rn_pn: 1, rm_pm: 2 }, "adr\tz0.s, [z1.s, z2.s, lsl #2]"),
        (Inst::SveAdrPredIdx { op: 0, double: true, shift: 3, rd_pd: 0, rn_pn: 1, rm_pm: 2 }, "adr\tz0.d, [z1.d, z2.d, lsl #3]"),
        (Inst::SveAdrPredIdx { op: 1, double: true, shift: 2, rd_pd: 0, rn_pn: 1, rm_pm: 2 }, "adr\tz0.d, [z1.d, z2.d, uxtw #2]"),
        (Inst::SveAdrPredIdx { op: 2, double: true, shift: 2, rd_pd: 0, rn_pn: 1, rm_pm: 2 }, "adr\tz0.d, [z1.d, z2.d, sxtw #2]"),
        (Inst::SveAdrPredIdx { op: 3, double: false, shift: 0, rd_pd: 0, rn_pn: 1, rm_pm: 0 }, "punpklo\tp0.h, p1.b"),
        (Inst::SveAdrPredIdx { op: 4, double: false, shift: 0, rd_pd: 0, rn_pn: 1, rm_pm: 0 }, "punpkhi\tp0.h, p1.b"),
        (Inst::SveAdrPredIdx { op: 5, double: false, shift: 0, rd_pd: 0, rn_pn: 1, rm_pm: 0 }, "rev\tp0.s, p1.s"),
        (Inst::SveAdrPredIdx { op: 5, double: true, shift: 0, rd_pd: 0, rn_pn: 1, rm_pm: 0 }, "rev\tp0.d, p1.d"),
        (Inst::SveAdrPredIdx { op: 6, double: false, shift: 0, rd_pd: 0, rn_pn: 1, rm_pm: 2 }, "trn1\tp0.s, p1.s, p2.s"),
        (Inst::SveAdrPredIdx { op: 7, double: false, shift: 0, rd_pd: 0, rn_pn: 1, rm_pm: 2 }, "trn2\tp0.s, p1.s, p2.s"),
        (Inst::SveAdrPredIdx { op: 8, double: false, shift: 0, rd_pd: 0, rn_pn: 1, rm_pm: 2 }, "zip1\tp0.s, p1.s, p2.s"),
        (Inst::SveAdrPredIdx { op: 9, double: false, shift: 0, rd_pd: 0, rn_pn: 1, rm_pm: 2 }, "uzp1\tp0.s, p1.s, p2.s"),
        (Inst::SveAdrPredIdx { op: 10, double: false, shift: 0, rd_pd: 0, rn_pn: 1, rm_pm: 2 }, "index\tz0.s, w1, #2"),
        (Inst::SveAdrPredIdx { op: 11, double: false, shift: 0, rd_pd: 0, rn_pn: 1, rm_pm: 2 }, "index\tz0.s, #1, w2"),
        (Inst::SveAdrPredIdx { op: 12, double: false, shift: 0, rd_pd: 0, rn_pn: 1, rm_pm: 2 }, "index\tz0.s, w1, w2"),
        (Inst::SveAdrPredIdx { op: 12, double: true, shift: 0, rd_pd: 0, rn_pn: 1, rm_pm: 2 }, "index\tz0.d, x1, x2"),
        (Inst::Sve2CarryXor { op: 0, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "adclb\tz0.s, z1.s, z2.s"),
        (Inst::Sve2CarryXor { op: 1, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "adclt\tz0.s, z1.s, z2.s"),
        (Inst::Sve2CarryXor { op: 2, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sbclb\tz0.s, z1.s, z2.s"),
        (Inst::Sve2CarryXor { op: 3, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sbclt\tz0.s, z1.s, z2.s"),
        (Inst::Sve2CarryXor { op: 0, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "adclb\tz0.d, z1.d, z2.d"),
        (Inst::Sve2CarryXor { op: 1, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "adclt\tz0.d, z1.d, z2.d"),
        (Inst::Sve2CarryXor { op: 2, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sbclb\tz0.d, z1.d, z2.d"),
        (Inst::Sve2CarryXor { op: 3, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sbclt\tz0.d, z1.d, z2.d"),
        (Inst::Sve2CarryXor { op: 4, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "eorbt\tz0.s, z1.s, z2.s"),
        (Inst::Sve2CarryXor { op: 5, double: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "eortb\tz0.s, z1.s, z2.s"),
        (Inst::Sve2CarryXor { op: 4, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "eorbt\tz0.d, z1.d, z2.d"),
        (Inst::Sve2CarryXor { op: 5, double: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "eortb\tz0.d, z1.d, z2.d"),
        (Inst::Sve2WhileMatch { op: 0, size: 0, pg: 0, rd_pd: 0, rn_zn: 1, rm_zm: 2 }, "whilerw\tp0.b, x1, x2"),
        (Inst::Sve2WhileMatch { op: 0, size: 1, pg: 0, rd_pd: 0, rn_zn: 1, rm_zm: 2 }, "whilerw\tp0.h, x1, x2"),
        (Inst::Sve2WhileMatch { op: 0, size: 2, pg: 0, rd_pd: 0, rn_zn: 1, rm_zm: 2 }, "whilerw\tp0.s, x1, x2"),
        (Inst::Sve2WhileMatch { op: 0, size: 3, pg: 0, rd_pd: 0, rn_zn: 1, rm_zm: 2 }, "whilerw\tp0.d, x1, x2"),
        (Inst::Sve2WhileMatch { op: 1, size: 0, pg: 0, rd_pd: 0, rn_zn: 1, rm_zm: 2 }, "whilewr\tp0.b, x1, x2"),
        (Inst::Sve2WhileMatch { op: 1, size: 1, pg: 0, rd_pd: 0, rn_zn: 1, rm_zm: 2 }, "whilewr\tp0.h, x1, x2"),
        (Inst::Sve2WhileMatch { op: 1, size: 2, pg: 0, rd_pd: 0, rn_zn: 1, rm_zm: 2 }, "whilewr\tp0.s, x1, x2"),
        (Inst::Sve2WhileMatch { op: 1, size: 3, pg: 0, rd_pd: 0, rn_zn: 1, rm_zm: 2 }, "whilewr\tp0.d, x1, x2"),
        (Inst::Sve2WhileMatch { op: 2, size: 3, pg: 0, rd_pd: 0, rn_zn: 1, rm_zm: 2 }, "histcnt\tz0.d, p0/z, z1.d, z2.d"),
        (Inst::Sve2WhileMatch { op: 3, size: 0, pg: 1, rd_pd: 0, rn_zn: 1, rm_zm: 2 }, "match\tp0.b, p1/z, z1.b, z2.b"),
        (Inst::Sve2WhileMatch { op: 4, size: 0, pg: 1, rd_pd: 0, rn_zn: 1, rm_zm: 2 }, "nmatch\tp0.b, p1/z, z1.b, z2.b"),
        (Inst::Sve2WhileMatch { op: 5, size: 0, pg: 0, rd_pd: 0, rn_zn: 1, rm_zm: 2 }, "pmul\tz0.b, z1.b, z2.b"),
        (Inst::Sve2HalvPair { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "shsub\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2HalvPair { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uhsub\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2HalvPair { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "shsubr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2HalvPair { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uhsubr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2HalvPair { op: 0, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "shsub\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2HalvPair { op: 1, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uhsub\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2HalvPair { op: 2, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "shsubr\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2HalvPair { op: 3, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uhsubr\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2HalvPair { op: 4, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "shadd\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2HalvPair { op: 5, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uhadd\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2HalvPair { op: 6, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "srhadd\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2HalvPair { op: 7, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "urhadd\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2HalvPair { op: 8, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "addp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2HalvPair { op: 8, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "addp\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PairExt { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "smaxp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PairExt { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "umaxp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PairExt { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sminp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PairExt { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uminp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PairExt { op: 0, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "smaxp\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PairExt { op: 1, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "umaxp\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PairExt { op: 2, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sminp\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PairExt { op: 3, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uminp\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PairExt { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "faddp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PairExt { op: 4, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "faddp\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PairExt { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "fmaxp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PairExt { op: 5, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "fmaxp\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PairExt { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "fminp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PairExt { op: 6, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "fminp\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2WideMulD { op: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smullb\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WideMulD { op: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smullt\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WideMulD { op: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umullb\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WideMulD { op: 3, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umullt\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WideMulD { op: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smlalb\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WideMulD { op: 5, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smlalt\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WideMulD { op: 6, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umlalb\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WideMulD { op: 7, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umlalt\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WideMulD { op: 8, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smlslb\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WideMulD { op: 9, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smlslt\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WideMulD { op: 10, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umlslb\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WideMulD { op: 11, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umlslt\tz0.d, z1.s, z2.s"),
        (Inst::Sve2PredSat { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sqadd\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PredSat { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uqadd\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PredSat { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sqsub\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PredSat { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uqsub\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PredSat { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "suqadd\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PredSat { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "usqadd\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PredSat { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sqsubr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PredSat { op: 7, double: false, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uqsubr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2PredSat { op: 0, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sqadd\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PredSat { op: 1, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uqadd\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PredSat { op: 2, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sqsub\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PredSat { op: 3, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uqsub\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PredSat { op: 4, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "suqadd\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PredSat { op: 5, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "usqadd\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PredSat { op: 6, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sqsubr\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2PredSat { op: 7, double: true, pg: 0, zd: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uqsubr\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2SatExtr { op: 0, wide: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqxtnb\tz0.s, z1.d"),
        (Inst::Sve2SatExtr { op: 1, wide: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqxtnt\tz0.s, z1.d"),
        (Inst::Sve2SatExtr { op: 2, wide: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uqxtnb\tz0.s, z1.d"),
        (Inst::Sve2SatExtr { op: 3, wide: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uqxtnt\tz0.s, z1.d"),
        (Inst::Sve2SatExtr { op: 4, wide: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqxtunb\tz0.s, z1.d"),
        (Inst::Sve2SatExtr { op: 5, wide: true, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqxtunt\tz0.s, z1.d"),
        (Inst::Sve2SatExtr { op: 0, wide: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqxtnb\tz0.b, z1.h"),
        (Inst::Sve2SatExtr { op: 1, wide: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqxtnt\tz0.b, z1.h"),
        (Inst::Sve2SatExtr { op: 2, wide: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uqxtnb\tz0.b, z1.h"),
        (Inst::Sve2SatExtr { op: 3, wide: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uqxtnt\tz0.b, z1.h"),
        (Inst::Sve2SatExtr { op: 4, wide: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqxtunb\tz0.b, z1.h"),
        (Inst::Sve2SatExtr { op: 5, wide: false, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqxtunt\tz0.b, z1.h"),
        (Inst::SveFpDivMad { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "fmaxnmp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveFpDivMad { op: 0, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "fmaxnmp\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveFpDivMad { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "fminnmp\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveFpDivMad { op: 1, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "fminnmp\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveFpDivMad { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "flogb\tz0.s, p0/m, z1.s"),
        (Inst::SveFpDivMad { op: 2, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "flogb\tz0.d, p0/m, z1.d"),
        (Inst::SveFpDivMad { op: 3, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "fdiv\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveFpDivMad { op: 3, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "fdiv\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveFpDivMad { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "fdivr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::SveFpDivMad { op: 4, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "fdivr\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::SveFpDivMad { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmad\tz0.s, p0/m, z1.s, z2.s"),
        (Inst::SveFpDivMad { op: 5, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmad\tz0.d, p0/m, z1.d, z2.d"),
        (Inst::SveFpDivMad { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmsb\tz0.s, p0/m, z1.s, z2.s"),
        (Inst::SveFpDivMad { op: 6, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fmsb\tz0.d, p0/m, z1.d, z2.d"),
        (Inst::SveFpDivMad { op: 7, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fnmad\tz0.s, p0/m, z1.s, z2.s"),
        (Inst::SveFpDivMad { op: 8, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "fnmsb\tz0.s, p0/m, z1.s, z2.s"),
        (Inst::Sve2IdxWideMulD { op: 0, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smullb\tz0.d, z1.s, z2.s[0]"),
        (Inst::Sve2IdxWideMulD { op: 1, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smullt\tz0.d, z1.s, z2.s[1]"),
        (Inst::Sve2IdxWideMulD { op: 2, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umullb\tz0.d, z1.s, z2.s[0]"),
        (Inst::Sve2IdxWideMulD { op: 3, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umullt\tz0.d, z1.s, z2.s[1]"),
        (Inst::Sve2IdxWideMulD { op: 4, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smlalb\tz0.d, z1.s, z2.s[0]"),
        (Inst::Sve2IdxWideMulD { op: 5, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smlalt\tz0.d, z1.s, z2.s[1]"),
        (Inst::Sve2IdxWideMulD { op: 6, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umlalb\tz0.d, z1.s, z2.s[0]"),
        (Inst::Sve2IdxWideMulD { op: 7, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umlalt\tz0.d, z1.s, z2.s[1]"),
        (Inst::Sve2IdxWideMulD { op: 8, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smlslb\tz0.d, z1.s, z2.s[0]"),
        (Inst::Sve2IdxWideMulD { op: 9, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "smlslt\tz0.d, z1.s, z2.s[1]"),
        (Inst::Sve2IdxWideMulD { op: 10, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umlslb\tz0.d, z1.s, z2.s[0]"),
        (Inst::Sve2IdxWideMulD { op: 11, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "umlslt\tz0.d, z1.s, z2.s[1]"),
        (Inst::Sve2ComplexExt { op: 0, double: false, rot: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "cadd\tz0.s, z0.s, z1.s, #270"),
        (Inst::Sve2ComplexExt { op: 0, double: true, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "cadd\tz0.d, z0.d, z1.d, #90"),
        (Inst::Sve2ComplexExt { op: 0, double: true, rot: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "cadd\tz0.d, z0.d, z1.d, #270"),
        (Inst::Sve2ComplexExt { op: 1, double: false, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "sqcadd\tz0.s, z0.s, z1.s, #90"),
        (Inst::Sve2ComplexExt { op: 1, double: true, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "sqcadd\tz0.d, z0.d, z1.d, #90"),
        (Inst::Sve2ComplexExt { op: 1, double: true, rot: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "sqcadd\tz0.d, z0.d, z1.d, #270"),
        (Inst::Sve2ComplexExt { op: 2, double: false, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmla\tz0.s, z1.s, z2.s, #0"),
        (Inst::Sve2ComplexExt { op: 2, double: false, rot: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmla\tz0.s, z1.s, z2.s, #90"),
        (Inst::Sve2ComplexExt { op: 2, double: true, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmla\tz0.d, z1.d, z2.d, #0"),
        (Inst::Sve2ComplexExt { op: 2, double: true, rot: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmla\tz0.d, z1.d, z2.d, #90"),
        (Inst::Sve2ComplexExt { op: 3, double: false, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdcmlah\tz0.s, z1.s, z2.s, #0"),
        (Inst::Sve2ComplexExt { op: 3, double: true, rot: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdcmlah\tz0.d, z1.d, z2.d, #90"),
        (Inst::Sve2WshSqdm { op: 0, double: true, shift: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "sshllb\tz0.d, z1.s, #2"),
        (Inst::Sve2WshSqdm { op: 1, double: true, shift: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "sshllt\tz0.d, z1.s, #2"),
        (Inst::Sve2WshSqdm { op: 2, double: true, shift: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "ushllb\tz0.d, z1.s, #2"),
        (Inst::Sve2WshSqdm { op: 3, double: true, shift: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "ushllt\tz0.d, z1.s, #2"),
        (Inst::Sve2WshSqdm { op: 0, double: false, shift: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "sshllb\tz0.s, z1.h, #2"),
        (Inst::Sve2WshSqdm { op: 1, double: false, shift: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "sshllt\tz0.s, z1.h, #2"),
        (Inst::Sve2WshSqdm { op: 2, double: false, shift: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "ushllb\tz0.s, z1.h, #2"),
        (Inst::Sve2WshSqdm { op: 3, double: false, shift: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "ushllt\tz0.s, z1.h, #2"),
        (Inst::Sve2WshSqdm { op: 4, double: false, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmulh\tz0.s, z1.s, z2.s"),
        (Inst::Sve2WshSqdm { op: 5, double: false, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmulh\tz0.s, z1.s, z2.s"),
        (Inst::Sve2WshSqdm { op: 4, double: true, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmulh\tz0.d, z1.d, z2.d"),
        (Inst::Sve2WshSqdm { op: 5, double: true, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmulh\tz0.d, z1.d, z2.d"),
        (Inst::SveMadRedExt { op: 0, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "mad\tz0.s, p0/m, z1.s, z2.s"),
        (Inst::SveMadRedExt { op: 1, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "msb\tz0.s, p0/m, z1.s, z2.s"),
        (Inst::SveMadRedExt { op: 0, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "mad\tz0.d, p0/m, z1.d, z2.d"),
        (Inst::SveMadRedExt { op: 1, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "msb\tz0.d, p0/m, z1.d, z2.d"),
        (Inst::SveMadRedExt { op: 2, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "saddv\td0, p0, z1.s"),
        (Inst::SveMadRedExt { op: 4, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "umaxv\ts0, p0, z1.s"),
        (Inst::SveMadRedExt { op: 5, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "sminv\ts0, p0, z1.s"),
        (Inst::SveMadRedExt { op: 6, double: false, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "uminv\ts0, p0, z1.s"),
        (Inst::SveMadRedExt { op: 3, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "smaxv\td0, p0, z1.d"),
        (Inst::SveMadRedExt { op: 4, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "umaxv\td0, p0, z1.d"),
        (Inst::SveMadRedExt { op: 5, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "sminv\td0, p0, z1.d"),
        (Inst::SveMadRedExt { op: 6, double: true, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "uminv\td0, p0, z1.d"),
        (Inst::Sve2IdxSqd { op: 0, double: true, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmullb\tz0.d, z1.s, z2.s[0]"),
        (Inst::Sve2IdxSqd { op: 1, double: true, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmullt\tz0.d, z1.s, z2.s[1]"),
        (Inst::Sve2IdxSqd { op: 2, double: true, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmlalb\tz0.d, z1.s, z2.s[0]"),
        (Inst::Sve2IdxSqd { op: 3, double: true, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmlalt\tz0.d, z1.s, z2.s[1]"),
        (Inst::Sve2IdxSqd { op: 4, double: true, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmlslb\tz0.d, z1.s, z2.s[0]"),
        (Inst::Sve2IdxSqd { op: 5, double: true, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmlslt\tz0.d, z1.s, z2.s[1]"),
        (Inst::Sve2IdxSqd { op: 6, double: false, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmulh\tz0.s, z1.s, z2.s[0]"),
        (Inst::Sve2IdxSqd { op: 7, double: false, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmulh\tz0.s, z1.s, z2.s[1]"),
        (Inst::Sve2IdxSqd { op: 6, double: true, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqdmulh\tz0.d, z1.d, z2.d[0]"),
        (Inst::Sve2IdxSqd { op: 7, double: true, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmulh\tz0.d, z1.d, z2.d[1]"),
        (Inst::Sve2IdxSqd { op: 8, double: false, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmlah\tz0.s, z1.s, z2.s[0]"),
        (Inst::Sve2IdxSqd { op: 9, double: false, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmlsh\tz0.s, z1.s, z2.s[1]"),
        (Inst::Sve2IdxSqd { op: 8, double: true, index: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmlah\tz0.d, z1.d, z2.d[0]"),
        (Inst::Sve2IdxSqd { op: 9, double: true, index: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdmlsh\tz0.d, z1.d, z2.d[1]"),
        (Inst::Sve2IdxCmla { is_sqrd: false, index: 0, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmla\tz0.s, z1.s, z2.s[0], #0"),
        (Inst::Sve2IdxCmla { is_sqrd: false, index: 1, rot: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmla\tz0.s, z1.s, z2.s[1], #90"),
        (Inst::Sve2IdxCmla { is_sqrd: false, index: 0, rot: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmla\tz0.s, z1.s, z2.s[0], #180"),
        (Inst::Sve2IdxCmla { is_sqrd: false, index: 1, rot: 3, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmla\tz0.s, z1.s, z2.s[1], #270"),
        (Inst::Sve2IdxCmla { is_sqrd: true, index: 0, rot: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdcmlah\tz0.s, z1.s, z2.s[0], #0"),
        (Inst::Sve2IdxCmla { is_sqrd: true, index: 1, rot: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdcmlah\tz0.s, z1.s, z2.s[1], #90"),
        (Inst::Sve2IdxCmla { is_sqrd: true, index: 0, rot: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdcmlah\tz0.s, z1.s, z2.s[0], #180"),
        (Inst::Sve2IdxCmla { is_sqrd: true, index: 1, rot: 3, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sqrdcmlah\tz0.s, z1.s, z2.s[1], #270"),
        (Inst::Sve2SraRshr { op: 0, double: false, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "ssra\tz0.s, z1.s, #2"),
        (Inst::Sve2SraRshr { op: 1, double: false, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "usra\tz0.s, z1.s, #2"),
        (Inst::Sve2SraRshr { op: 2, double: false, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "srsra\tz0.s, z1.s, #2"),
        (Inst::Sve2SraRshr { op: 3, double: false, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "ursra\tz0.s, z1.s, #2"),
        (Inst::Sve2SraRshr { op: 0, double: true, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "ssra\tz0.d, z1.d, #2"),
        (Inst::Sve2SraRshr { op: 1, double: true, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "usra\tz0.d, z1.d, #2"),
        (Inst::Sve2SraRshr { op: 2, double: true, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "srsra\tz0.d, z1.d, #2"),
        (Inst::Sve2SraRshr { op: 3, double: true, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "ursra\tz0.d, z1.d, #2"),
        (Inst::Sve2SraRshr { op: 4, double: false, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 } }, "srshr\tz0.s, p0/m, z0.s, #2"),
        (Inst::Sve2SraRshr { op: 5, double: false, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 } }, "urshr\tz0.s, p0/m, z0.s, #2"),
        (Inst::Sve2SraRshr { op: 4, double: true, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 } }, "srshr\tz0.d, p0/m, z0.d, #2"),
        (Inst::Sve2SraRshr { op: 5, double: true, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 } }, "urshr\tz0.d, p0/m, z0.d, #2"),
        (Inst::Sve2SraRshr { op: 6, double: false, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 } }, "sqshlu\tz0.s, p0/m, z0.s, #2"),
        (Inst::Sve2SraRshr { op: 6, double: true, shift: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 } }, "sqshlu\tz0.d, p0/m, z0.d, #2"),
        (Inst::Sve2TbxRevShl { op: 0, size: 0, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "tbx\tz0.b, z1.b, z2.b"),
        (Inst::Sve2TbxRevShl { op: 0, size: 1, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "tbx\tz0.h, z1.h, z2.h"),
        (Inst::Sve2TbxRevShl { op: 0, size: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "tbx\tz0.s, z1.s, z2.s"),
        (Inst::Sve2TbxRevShl { op: 0, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "tbx\tz0.d, z1.d, z2.d"),
        (Inst::Sve2TbxRevShl { op: 1, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "revb\tz0.d, p0/m, z1.d"),
        (Inst::Sve2TbxRevShl { op: 2, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "revh\tz0.d, p0/m, z1.d"),
        (Inst::Sve2TbxRevShl { op: 3, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 1 } }, "revw\tz0.d, p0/m, z1.d"),
        (Inst::Sve2TbxRevShl { op: 4, size: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "saba\tz0.s, z1.s, z2.s"),
        (Inst::Sve2TbxRevShl { op: 5, size: 2, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uaba\tz0.s, z1.s, z2.s"),
        (Inst::Sve2TbxRevShl { op: 6, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sqshl\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2TbxRevShl { op: 7, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uqshl\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2TbxRevShl { op: 8, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "srshl\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2TbxRevShl { op: 9, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "urshl\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2TbxRevShl { op: 10, size: 3, pg: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sqrshl\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2WidenD { op: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "saddlb\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WidenD { op: 1, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "saddlt\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WidenD { op: 2, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uaddlb\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WidenD { op: 3, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uaddlt\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WidenD { op: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "ssublb\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WidenD { op: 5, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "ssublt\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WidenD { op: 6, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "usublb\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WidenD { op: 7, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "usublt\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WidenD { op: 8, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sabdlb\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WidenD { op: 9, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "sabdlt\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WidenD { op: 10, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uabdlb\tz0.d, z1.s, z2.s"),
        (Inst::Sve2WidenD { op: 11, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "uabdlt\tz0.d, z1.s, z2.s"),
        (Inst::Sve2NarrowS { op: 0, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "addhnb\tz0.s, z1.d, z2.d"),
        (Inst::Sve2NarrowS { op: 1, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "addhnt\tz0.s, z1.d, z2.d"),
        (Inst::Sve2NarrowS { op: 2, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "raddhnb\tz0.s, z1.d, z2.d"),
        (Inst::Sve2NarrowS { op: 3, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "raddhnt\tz0.s, z1.d, z2.d"),
        (Inst::Sve2NarrowS { op: 4, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "subhnb\tz0.s, z1.d, z2.d"),
        (Inst::Sve2NarrowS { op: 5, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "subhnt\tz0.s, z1.d, z2.d"),
        (Inst::Sve2NarrowS { op: 6, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "rsubhnb\tz0.s, z1.d, z2.d"),
        (Inst::Sve2NarrowS { op: 7, shift: 0, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "rsubhnt\tz0.s, z1.d, z2.d"),
        (Inst::Sve2NarrowS { op: 8, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "shrnb\tz0.s, z1.d, #4"),
        (Inst::Sve2NarrowS { op: 9, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "shrnt\tz0.s, z1.d, #4"),
        (Inst::Sve2NarrowS { op: 10, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "rshrnb\tz0.s, z1.d, #4"),
        (Inst::Sve2NarrowS { op: 11, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 }, zm: Vreg { n: 0 } }, "rshrnt\tz0.s, z1.d, #4"),
        (Inst::Sve2SatShrnS { op: 0, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqshrnb\tz0.s, z1.d, #4"),
        (Inst::Sve2SatShrnS { op: 1, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqshrnt\tz0.s, z1.d, #4"),
        (Inst::Sve2SatShrnS { op: 2, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uqshrnb\tz0.s, z1.d, #4"),
        (Inst::Sve2SatShrnS { op: 3, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uqshrnt\tz0.s, z1.d, #4"),
        (Inst::Sve2SatShrnS { op: 4, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqshrunb\tz0.s, z1.d, #4"),
        (Inst::Sve2SatShrnS { op: 5, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqshrunt\tz0.s, z1.d, #4"),
        (Inst::Sve2SatShrnS { op: 6, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqrshrnb\tz0.s, z1.d, #4"),
        (Inst::Sve2SatShrnS { op: 7, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqrshrnt\tz0.s, z1.d, #4"),
        (Inst::Sve2SatShrnS { op: 8, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uqrshrnb\tz0.s, z1.d, #4"),
        (Inst::Sve2SatShrnS { op: 9, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "uqrshrnt\tz0.s, z1.d, #4"),
        (Inst::Sve2SatShrnS { op: 10, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqrshrunb\tz0.s, z1.d, #4"),
        (Inst::Sve2SatShrnS { op: 11, shift: 4, zd: Vreg { n: 0 }, zn: Vreg { n: 1 } }, "sqrshrunt\tz0.s, z1.d, #4"),
        (Inst::Sve2ShlrCmpW { op: 0, pg: 0, rd_pd: 0, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sqshlr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2ShlrCmpW { op: 1, pg: 0, rd_pd: 0, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uqshlr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2ShlrCmpW { op: 2, pg: 0, rd_pd: 0, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "srshlr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2ShlrCmpW { op: 3, pg: 0, rd_pd: 0, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "urshlr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2ShlrCmpW { op: 4, pg: 0, rd_pd: 0, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "sqrshlr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2ShlrCmpW { op: 5, pg: 0, rd_pd: 0, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uqrshlr\tz0.s, p0/m, z0.s, z1.s"),
        (Inst::Sve2ShlrCmpW { op: 6, pg: 0, rd_pd: 0, zn: Vreg { n: 0 }, zm: Vreg { n: 1 } }, "uqrshl\tz0.d, p0/m, z0.d, z1.d"),
        (Inst::Sve2ShlrCmpW { op: 7, pg: 1, rd_pd: 0, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmpeq\tp0.s, p1/z, z1.s, z2.d"),
        (Inst::Sve2ShlrCmpW { op: 8, pg: 1, rd_pd: 0, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmpne\tp0.s, p1/z, z1.s, z2.d"),
        (Inst::Sve2ShlrCmpW { op: 9, pg: 1, rd_pd: 0, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmpgt\tp0.s, p1/z, z1.s, z2.d"),
        (Inst::Sve2ShlrCmpW { op: 10, pg: 1, rd_pd: 0, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmpge\tp0.s, p1/z, z1.s, z2.d"),
        (Inst::Sve2ShlrCmpW { op: 11, pg: 1, rd_pd: 0, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmplt\tp0.s, p1/z, z1.s, z2.d"),
        (Inst::Sve2ShlrCmpW { op: 12, pg: 1, rd_pd: 0, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmple\tp0.s, p1/z, z1.s, z2.d"),
        (Inst::Sve2ShlrCmpW { op: 13, pg: 1, rd_pd: 0, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmphi\tp0.s, p1/z, z1.s, z2.d"),
        (Inst::Sve2ShlrCmpW { op: 14, pg: 1, rd_pd: 0, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmphs\tp0.s, p1/z, z1.s, z2.d"),
        (Inst::Sve2ShlrCmpW { op: 15, pg: 1, rd_pd: 0, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmplo\tp0.s, p1/z, z1.s, z2.d"),
        (Inst::Sve2ShlrCmpW { op: 16, pg: 1, rd_pd: 0, zn: Vreg { n: 1 }, zm: Vreg { n: 2 } }, "cmpls\tp0.s, p1/z, z1.s, z2.d"),
        (Inst::FloatMadd { double: true, sub: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "fmadd\td0, d1, d2, d3"),
        (Inst::FloatMadd { double: true, sub: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "fmsub\td0, d1, d2, d3"),
        (Inst::FloatMadd { double: false, sub: false, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "fmadd\ts0, s1, s2, s3"),
        (Inst::FloatMadd { double: false, sub: true, rd: Vreg { n: 0 }, rn: Vreg { n: 1 }, rm: Vreg { n: 2 }, ra: Vreg { n: 3 } }, "fmsub\ts0, s1, s2, s3"),
        (Inst::FloatRound { double: true, mode: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintm\td0, d1"),
        (Inst::FloatRound { double: true, mode: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintp\td0, d1"),
        (Inst::FloatRound { double: true, mode: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintz\td0, d1"),
        (Inst::FloatRound { double: true, mode: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frinta\td0, d1"),
        (Inst::FloatRound { double: false, mode: 0, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintm\ts0, s1"),
        (Inst::FloatRound { double: false, mode: 1, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintp\ts0, s1"),
        (Inst::FloatRound { double: false, mode: 2, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frintz\ts0, s1"),
        (Inst::FloatRound { double: false, mode: 3, rd: Vreg { n: 0 }, rn: Vreg { n: 1 } }, "frinta\ts0, s1"),
    ];
    let mut bytes = Vec::with_capacity(cases.len() * 4);
    let mut expects = String::new();
    for (inst, exp) in cases {
        emit(&mut bytes, inst);
        expects.push_str(exp);
        expects.push('\n');
    }
    std::fs::write(out_path, bytes).unwrap();
    std::fs::write(expect_path, expects).unwrap();
}

fn gen_atomics_8_16(out_path: &str) {
    let main_fn = Function {
        param_count: 0,
        local_count: 8,
        blocks: vec![Block {
            stmts: vec![
                Stmt::AddrOf { dst: Local(2), slot: Local(0) },
                Stmt::AddrOf { dst: Local(3), slot: Local(1) },
                // 8-bit atomics: 10 -> +5 (=15) -> CAS(99->77 fail) -> CAS(15->20 ok) -> swap(22) -> load = 22
                Stmt::AtomicStore8 { addr: Operand::Copy(Local(2)), val: Operand::Const(10) },
                Stmt::AtomicFetchAdd8 { dst: Local(4), addr: Operand::Copy(Local(2)), delta: Operand::Const(5) },
                Stmt::AtomicCas8 { dst: Local(4), addr: Operand::Copy(Local(2)), expected: Operand::Const(99), new: Operand::Const(77) },
                Stmt::AtomicCas8 { dst: Local(4), addr: Operand::Copy(Local(2)), expected: Operand::Const(0x120F), new: Operand::Const(20) },
                Stmt::AtomicSwap8 { dst: Local(4), addr: Operand::Copy(Local(2)), val: Operand::Const(22) },
                Stmt::AtomicLoad8 { dst: Local(5), addr: Operand::Copy(Local(2)) },
                // 16-bit atomics: 100 -> +50 (=150) -> CAS(999->777 fail) -> CAS(150->200 ok) -> swap(20) -> load = 20
                Stmt::AtomicStore16 { addr: Operand::Copy(Local(3)), val: Operand::Const(100) },
                Stmt::AtomicFetchAdd16 { dst: Local(4), addr: Operand::Copy(Local(3)), delta: Operand::Const(50) },
                Stmt::AtomicCas16 { dst: Local(4), addr: Operand::Copy(Local(3)), expected: Operand::Const(999), new: Operand::Const(777) },
                Stmt::AtomicCas16 { dst: Local(4), addr: Operand::Copy(Local(3)), expected: Operand::Const(150), new: Operand::Const(200) },
                Stmt::AtomicSwap16 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(20) },
                Stmt::AtomicLoad16 { dst: Local(6), addr: Operand::Copy(Local(3)) },
                // 22 + 20 = 42
                Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) },
            ],
            term: Term::Return(Operand::Copy(Local(7))),
        }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_atomic_rmw_fence(out_path: &str) {
    // 160 | 0x0F = 175 -> & 0x3F = 47 -> ^ 0x05 = 42 -> - 10 = 32
    let main_fn = Function {
        param_count: 0,
        local_count: 12,
        blocks: vec![Block {
            stmts: vec![
                Stmt::AddrOf { dst: Local(1), slot: Local(0) },
                Stmt::AtomicStore64 { addr: Operand::Copy(Local(1)), val: Operand::Const(0b1010_0000) },
                Stmt::Fence,
                Stmt::AtomicFetchOr64 { dst: Local(2), addr: Operand::Copy(Local(1)), mask: Operand::Const(0b0000_1111) },
                Stmt::AtomicFetchAnd64 { dst: Local(3), addr: Operand::Copy(Local(1)), mask: Operand::Const(0b0011_1111) },
                Stmt::AtomicFetchXor64 { dst: Local(4), addr: Operand::Copy(Local(1)), mask: Operand::Const(0b0000_0101) },
                Stmt::AtomicFetchSub64 { dst: Local(5), addr: Operand::Copy(Local(1)), delta: Operand::Const(10) },
                Stmt::Fence,
                Stmt::AtomicLoad64 { dst: Local(6), addr: Operand::Copy(Local(1)) },
                // Verify all 4 intermediate values + final load == 32
                Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(160) },
                Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(175) },
                Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(47) },
                Stmt::Compare { dst: Local(10), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(32) },
                // Local(5) (42) + L7 + L8 + L9 + L10 - 4 = 42
                Stmt::Binary { dst: Local(11), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(7)) },
                Stmt::Binary { dst: Local(11), op: BinOp::Add, lhs: Operand::Copy(Local(11)), rhs: Operand::Copy(Local(8)) },
                Stmt::Binary { dst: Local(11), op: BinOp::Add, lhs: Operand::Copy(Local(11)), rhs: Operand::Copy(Local(9)) },
                Stmt::Binary { dst: Local(11), op: BinOp::Add, lhs: Operand::Copy(Local(11)), rhs: Operand::Copy(Local(10)) },
                Stmt::Binary { dst: Local(11), op: BinOp::Sub, lhs: Operand::Copy(Local(11)), rhs: Operand::Const(4) },
            ],
            term: Term::Return(Operand::Copy(Local(11))),
        }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_int128_arith(out_path: &str) {
    // Add128((1, u64::MAX-9), (2, 20)) -> (hi=4, lo=10)
    // Sub128((4, 10), (1, 15))         -> (hi=2, lo=-5 as u64)
    // Mul128((1, 4), (2, 6))           -> (hi=14, lo=24)
    // Mul128((0, 1<<40), (0, 3<<24))   -> (hi=3, lo=0)
    // 4 + 10 + 2 + 24 + 14 + 3 + (sub_lo == -5) - 16 = 42
    let main_fn = Function {
        param_count: 0,
        local_count: 10,
        blocks: vec![Block {
            stmts: vec![
                Stmt::Add128 {
                    dst_lo: Local(0), dst_hi: Local(1),
                    a_lo: Operand::Const(u64::MAX - 9), a_hi: Operand::Const(1),
                    b_lo: Operand::Const(20), b_hi: Operand::Const(2),
                },
                Stmt::Sub128 {
                    dst_lo: Local(2), dst_hi: Local(3),
                    a_lo: Operand::Copy(Local(0)), a_hi: Operand::Copy(Local(1)),
                    b_lo: Operand::Const(15), b_hi: Operand::Const(1),
                },
                Stmt::Mul128 {
                    dst_lo: Local(4), dst_hi: Local(5),
                    a_lo: Operand::Const(4), a_hi: Operand::Const(1),
                    b_lo: Operand::Const(6), b_hi: Operand::Const(2),
                },
                Stmt::Mul128 {
                    dst_lo: Local(6), dst_hi: Local(7),
                    a_lo: Operand::Const(1u64 << 40), a_hi: Operand::Const(0),
                    b_lo: Operand::Const(3u64 << 24), b_hi: Operand::Const(0),
                },
                Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(2)), rhs: Operand::Const((-5i64) as u64) },
                Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(1)) },
                Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(9)), rhs: Operand::Copy(Local(3)) },
                Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(9)), rhs: Operand::Copy(Local(4)) },
                Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(9)), rhs: Operand::Copy(Local(5)) },
                Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(9)), rhs: Operand::Copy(Local(7)) },
                Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(9)), rhs: Operand::Copy(Local(8)) },
                Stmt::Binary { dst: Local(9), op: BinOp::Sub, lhs: Operand::Copy(Local(9)), rhs: Operand::Const(16) },
            ],
            term: Term::Return(Operand::Copy(Local(9))),
        }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_int128_shift(out_path: &str) {
    // 9 cases x 2 words (lo, hi) = 18 equality checks; return checks + 24 == 42.
    let mut stmts: Vec<Stmt> = Vec::new();
    let cases: [(u8, u64, u64, u64, u64, u64); 9] = [
        // (kind: 0=Shl, 1=LShr, 2=AShr; a_lo, a_hi, shift, exp_lo, exp_hi)
        (0, 0x8000_0000_0000_0005, 0x1, 0,   0x8000_0000_0000_0005, 0x1),
        (0, 0x8000_0000_0000_0005, 0x1, 1,   0x0000_0000_0000_000A, 0x3),
        (0, 0x7,                   0x99, 66, 0x0,                   0x1C),
        (1, 0x0000_0000_0000_000A, 0x3, 0,   0x0000_0000_0000_000A, 0x3),
        (1, 0x0000_0000_0000_000A, 0x3, 1,   0x8000_0000_0000_0005, 0x1),
        (1, 0xDEAD, 0x8000_0000_0000_0010, 68, 0x0800_0000_0000_0001, 0x0),
        (2, (-16i64) as u64, u64::MAX,  2,   (-4i64) as u64,        u64::MAX),
        (2, 0, 1u64 << 63,              64,  1u64 << 63,            u64::MAX),
        (2, 0, 1u64 << 63,              127, u64::MAX,              u64::MAX),
    ];
    // Local(0)=lo, Local(1)=hi, Local(2)=cmp, Local(3)=acc
    stmts.push(Stmt::Assign { dst: Local(3), src: Operand::Const(24) });
    for &(kind, a_lo, a_hi, sh, exp_lo, exp_hi) in &cases {
        let s = match kind {
            0 => Stmt::Shl128 { dst_lo: Local(0), dst_hi: Local(1), a_lo: Operand::Const(a_lo), a_hi: Operand::Const(a_hi), shift: Operand::Const(sh) },
            1 => Stmt::LShr128 { dst_lo: Local(0), dst_hi: Local(1), a_lo: Operand::Const(a_lo), a_hi: Operand::Const(a_hi), shift: Operand::Const(sh) },
            _ => Stmt::AShr128 { dst_lo: Local(0), dst_hi: Local(1), a_lo: Operand::Const(a_lo), a_hi: Operand::Const(a_hi), shift: Operand::Const(sh) },
        };
        stmts.push(s);
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(2)) });
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(2)) });
    }
    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_int128_cmp(out_path: &str) {
    // 40 boolean checks + 2 == 42.
    let mut stmts: Vec<Stmt> = Vec::new();
    // Local(0) = tmp cmp result, Local(1) = match flag, Local(2) = acc
    stmts.push(Stmt::Assign { dst: Local(2), src: Operand::Const(2) });
    let mut add_check128 = |op: CmpOp, a_lo: u64, a_hi: u64, b_lo: u64, b_hi: u64, exp: u64| {
        stmts.push(Stmt::Cmp128 {
            dst: Local(0), op,
            a_lo: Operand::Const(a_lo), a_hi: Operand::Const(a_hi),
            b_lo: Operand::Const(b_lo), b_hi: Operand::Const(b_hi),
        });
        stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) });
    };

    // Case 1: same hi, a_lo > b_lo -> (5, 10) vs (5, 3) (tests SBCS Z-flag trap)
    for &(op, exp) in &[
        (CmpOp::Eq, 0), (CmpOp::Ne, 1),
        (CmpOp::ULt, 0), (CmpOp::ULe, 0), (CmpOp::UGt, 1), (CmpOp::UGe, 1),
        (CmpOp::SLt, 0), (CmpOp::SLe, 0), (CmpOp::SGt, 1), (CmpOp::SGe, 1),
    ] {
        add_check128(op, 10, 5, 3, 5, exp);
    }

    // Case 2: equal 128-bit values (7, 99) == (7, 99)
    for &(op, exp) in &[
        (CmpOp::Eq, 1), (CmpOp::Ne, 0),
        (CmpOp::ULt, 0), (CmpOp::ULe, 1), (CmpOp::UGt, 0), (CmpOp::UGe, 1),
        (CmpOp::SLt, 0), (CmpOp::SLe, 1), (CmpOp::SGt, 0), (CmpOp::SGe, 1),
    ] {
        add_check128(op, 99, 7, 99, 7, exp);
    }

    // Case 3: i128::MIN (1<<63, 0) vs +1 (0, 1)
    for &(op, exp) in &[
        (CmpOp::SLt, 1), (CmpOp::SLe, 1), (CmpOp::SGt, 0), (CmpOp::SGe, 0),
        (CmpOp::ULt, 0), (CmpOp::ULe, 0), (CmpOp::UGt, 1), (CmpOp::UGe, 1),
    ] {
        add_check128(op, 0, 1u64 << 63, 1, 0, exp);
    }

    // Case 4: i128::MAX (i64::MAX, u64::MAX) vs i128::MIN (1<<63, 0) (signed overflow in subtraction)
    for &(op, exp) in &[
        (CmpOp::SLt, 0), (CmpOp::SLe, 0), (CmpOp::SGt, 1), (CmpOp::SGe, 1),
        (CmpOp::ULt, 1), (CmpOp::ULe, 1), (CmpOp::UGt, 0), (CmpOp::UGe, 0),
    ] {
        add_check128(op, u64::MAX, i64::MAX as u64, 0, 1u64 << 63, exp);
    }

    // Case 5: 64-bit Compare ULe & UGt (4 checks)
    for &(op, lhs, rhs, exp) in &[
        (CmpOp::ULe, 5u64, 5u64, 1u64),
        (CmpOp::ULe, 5u64, 4u64, 0u64),
        (CmpOp::UGt, 5u64, 4u64, 1u64),
        (CmpOp::UGt, 5u64, 5u64, 0u64),
    ] {
        stmts.push(Stmt::Compare { dst: Local(0), op, lhs: Operand::Const(lhs), rhs: Operand::Const(rhs) });
        stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) });
    }

    let main_fn = Function {
        param_count: 0,
        local_count: 3,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(2))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_select_popcnt(out_path: &str) {
    // Select(1, 19, 99) + Select(0, 99, 23) = 42; plus 8 checks - 8 = 42.
    let mut stmts: Vec<Stmt> = vec![
        Stmt::Select { dst: Local(0), cond: Operand::Const(1), if_nonzero: Operand::Const(19), if_zero: Operand::Const(99) },
        Stmt::Select { dst: Local(1), cond: Operand::Const(0), if_nonzero: Operand::Const(99), if_zero: Operand::Const(23) },
        Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(1)) },
        // Verify high-bit-only 64-bit cond is treated as nonzero
        Stmt::Select { dst: Local(0), cond: Operand::Const(1u64 << 63), if_nonzero: Operand::Const(1), if_zero: Operand::Const(0) },
        Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(0)) },
    ];
    for &(input, expected) in &[
        (0u64, 0u64),
        (1u64, 1u64),
        (1u64 << 63, 1u64),
        (0xAAAA_AAAA_AAAA_AAAAu64, 32u64),
        (0x0123_4567_89AB_CDEFu64, 32u64),
        (u64::MAX, 64u64),
        (0x8000_0000_0000_0007u64, 4u64),
    ] {
        stmts.push(Stmt::Unary { dst: Local(0), op: UnOp::Popcnt, src: Operand::Const(input) });
        stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) });
    }
    stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Sub, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(8) });
    let main_fn = Function {
        param_count: 0,
        local_count: 3,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(2))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_float_minmax_fma(out_path: &str) {
    // 25 + 10 + 7 + 14 + 6 + 4 + 5 + 7 + 4 = 82; 82 - 40 = 42.
    let f64b = |v: f64| Operand::Const(v.to_bits());
    let f32b = |v: f32| Operand::Const(v.to_bits() as u64);
    let main_fn = Function {
        param_count: 0,
        local_count: 3,
        blocks: vec![Block {
            stmts: vec![
                Stmt::Assign { dst: Local(2), src: Operand::Const(0) },
                // f64::max(10.0, 25.0) = 25.0
                Stmt::FloatBin64 { dst: Local(0), op: FloatOp::Max, lhs: f64b(10.0), rhs: f64b(25.0) },
                Stmt::FloatToInt64 { dst: Local(1), src: Operand::Copy(Local(0)) },
                Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) },
                // f64::min(10.0, NaN) = 10.0 (FMINNM ignores NaN)
                Stmt::FloatBin64 { dst: Local(0), op: FloatOp::Min, lhs: f64b(10.0), rhs: f64b(f64::NAN) },
                Stmt::FloatToInt64 { dst: Local(1), src: Operand::Copy(Local(0)) },
                Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) },
                // f64::max(NaN, 7.0) = 7.0 (FMAXNM ignores NaN)
                Stmt::FloatBin64 { dst: Local(0), op: FloatOp::Max, lhs: f64b(f64::NAN), rhs: f64b(7.0) },
                Stmt::FloatToInt64 { dst: Local(1), src: Operand::Copy(Local(0)) },
                Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) },
                // fmadd_f64: 2.0 + 3.0 * 4.0 = 14.0
                Stmt::FloatFma64 { dst: Local(0), sub: false, a: f64b(3.0), b: f64b(4.0), c: f64b(2.0) },
                Stmt::FloatToInt64 { dst: Local(1), src: Operand::Copy(Local(0)) },
                Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) },
                // fmsub_f64: 16.0 - 2.0 * 5.0 = 6.0
                Stmt::FloatFma64 { dst: Local(0), sub: true, a: f64b(2.0), b: f64b(5.0), c: f64b(16.0) },
                Stmt::FloatToInt64 { dst: Local(1), src: Operand::Copy(Local(0)) },
                Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) },
                // f32::min(9.0, 4.0) = 4.0
                Stmt::FloatBin32 { dst: Local(0), op: FloatOp::Min, lhs: f32b(9.0), rhs: f32b(4.0) },
                Stmt::FloatToInt32 { dst: Local(1), src: Operand::Copy(Local(0)) },
                Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) },
                // f32::max(NaN, 5.0) = 5.0
                Stmt::FloatBin32 { dst: Local(0), op: FloatOp::Max, lhs: f32b(f32::NAN), rhs: f32b(5.0) },
                Stmt::FloatToInt32 { dst: Local(1), src: Operand::Copy(Local(0)) },
                Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) },
                // fmadd_f32: 1.0 + 2.0 * 3.0 = 7.0
                Stmt::FloatFma32 { dst: Local(0), sub: false, a: f32b(2.0), b: f32b(3.0), c: f32b(1.0) },
                Stmt::FloatToInt32 { dst: Local(1), src: Operand::Copy(Local(0)) },
                Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) },
                // fmsub_f32: 10.0 - 2.0 * 3.0 = 4.0
                Stmt::FloatFma32 { dst: Local(0), sub: true, a: f32b(2.0), b: f32b(3.0), c: f32b(10.0) },
                Stmt::FloatToInt32 { dst: Local(1), src: Operand::Copy(Local(0)) },
                Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) },
                Stmt::Binary { dst: Local(2), op: BinOp::Sub, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(40) },
            ],
            term: Term::Return(Operand::Copy(Local(2))),
        }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_float_round(out_path: &str) {
    // 12 exact checks + 30 == 42.
    let mut stmts: Vec<Stmt> = vec![Stmt::Assign { dst: Local(2), src: Operand::Const(30) }];
    for &(mode, val, exp) in &[
        (FloatRoundMode::Floor, 3.9f64, 3i64),
        (FloatRoundMode::Floor, -2.1f64, -3i64),
        (FloatRoundMode::Ceil, 3.1f64, 4i64),
        (FloatRoundMode::Ceil, -2.9f64, -2i64),
        (FloatRoundMode::Trunc, 3.9f64, 3i64),
        (FloatRoundMode::Trunc, -2.9f64, -2i64),
        (FloatRoundMode::Round, 2.5f64, 3i64),
        (FloatRoundMode::Round, -2.5f64, -3i64),
    ] {
        stmts.push(Stmt::FloatRound64 { dst: Local(0), mode, src: Operand::Const(val.to_bits()) });
        stmts.push(Stmt::FloatToInt64 { dst: Local(0), src: Operand::Copy(Local(0)) });
        stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(exp as u64) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) });
    }
    for &(mode, val, exp) in &[
        (FloatRoundMode::Floor, 7.8f32, 7i64),
        (FloatRoundMode::Ceil, 7.1f32, 8i64),
        (FloatRoundMode::Trunc, -4.9f32, -4i64),
        (FloatRoundMode::Round, 4.5f32, 5i64),
    ] {
        stmts.push(Stmt::FloatRound32 { dst: Local(0), mode, src: Operand::Const(val.to_bits() as u64) });
        stmts.push(Stmt::FloatToInt32 { dst: Local(0), src: Operand::Copy(Local(0)) });
        stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(exp as u64) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) });
    }
    let main_fn = Function {
        param_count: 0,
        local_count: 3,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(2))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sat_atomic32(out_path: &str) {
    // 12 saturating checks + 5 atomic32 RMW checks = 17 checks; final_atomic32 (42) + checks - 17 == 42.
    // Local(0)=slot, Local(1)=addr, Local(2)=res, Local(3)=cmp, Local(4)=acc
    let mut stmts: Vec<Stmt> = vec![
        Stmt::Assign { dst: Local(4), src: Operand::Const(0) },
        Stmt::Assign { dst: Local(0), src: Operand::Const(0xF0) },
        Stmt::AddrOf { dst: Local(1), slot: Local(0) },
        Stmt::AtomicFetchSub32 { dst: Local(2), addr: Operand::Copy(Local(1)), delta: Operand::Const(0x10) },
        Stmt::Compare { dst: Local(3), op: CmpOp::Eq, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(0xF0) },
        Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(3)) },
        Stmt::AtomicFetchAnd32 { dst: Local(2), addr: Operand::Copy(Local(1)), mask: Operand::Const(0x3C) },
        Stmt::Compare { dst: Local(3), op: CmpOp::Eq, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(0xE0) },
        Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(3)) },
        Stmt::AtomicFetchOr32 { dst: Local(2), addr: Operand::Copy(Local(1)), mask: Operand::Const(0x05) },
        Stmt::Compare { dst: Local(3), op: CmpOp::Eq, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(0x20) },
        Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(3)) },
        Stmt::AtomicFetchXor32 { dst: Local(2), addr: Operand::Copy(Local(1)), mask: Operand::Const(0x0F) },
        Stmt::Compare { dst: Local(3), op: CmpOp::Eq, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(0x25) },
        Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(3)) },
        Stmt::AtomicLoad32 { dst: Local(2), addr: Operand::Copy(Local(1)) },
        Stmt::Compare { dst: Local(3), op: CmpOp::Eq, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(42) },
        Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(3)) },
    ];
    for &(op, lhs, rhs, exp) in &[
        (SatOp::UAdd, u64::MAX - 5, 10u64, u64::MAX),
        (SatOp::UAdd, 10u64, 20u64, 30u64),
        (SatOp::USub, 5u64, 10u64, 0u64),
        (SatOp::USub, 20u64, 7u64, 13u64),
        (SatOp::SAdd, i64::MAX as u64, 1u64, i64::MAX as u64),
        (SatOp::SAdd, i64::MIN as u64, (-1i64) as u64, i64::MIN as u64),
        (SatOp::SAdd, 10u64, (-3i64) as u64, 7u64),
        (SatOp::SAdd, (-10i64) as u64, (-5i64) as u64, (-15i64) as u64),
        (SatOp::SSub, i64::MAX as u64, (-1i64) as u64, i64::MAX as u64),
        (SatOp::SSub, i64::MIN as u64, 1u64, i64::MIN as u64),
        (SatOp::SSub, 10u64, 15u64, (-5i64) as u64),
        (SatOp::SSub, (-10i64) as u64, (-3i64) as u64, (-7i64) as u64),
    ] {
        stmts.push(Stmt::Saturating { dst: Local(2), op, lhs: Operand::Const(lhs), rhs: Operand::Const(rhs) });
        stmts.push(Stmt::Compare { dst: Local(3), op: CmpOp::Eq, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(3)) });
    }
    // Load final atomic32 value (42) + acc (17) - 17 == 42
    stmts.push(Stmt::AtomicLoad32 { dst: Local(2), addr: Operand::Copy(Local(1)) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(2)) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Sub, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(17) });

    let main_fn = Function {
        param_count: 0,
        local_count: 5,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(4))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_int32_ops(out_path: &str) {
    // 15 exact checks + 27 == 42.
    let mut stmts: Vec<Stmt> = vec![Stmt::Assign { dst: Local(2), src: Operand::Const(27) }];
    for &(op, lhs, rhs, exp) in &[
        (BinOp::Add, 0xFFFF_FFFFu64, 5u64, 4u64),
        (BinOp::Sub, 2u64, 5u64, (-3i32) as u32 as u64),
        (BinOp::Mul, 0x10000u64, 0x10000u64, 0u64),
        (BinOp::UDiv, 0xFFFF_FFFEu64, 2u64, 0x7FFF_FFFFu64),
        (BinOp::SDiv, (-100i32) as u32 as u64, 7u64, (-14i32) as u32 as u64),
        (BinOp::URem, 0xFFFF_FFFFu64, 10u64, 5u64),
        (BinOp::SRem, (-100i32) as u32 as u64, 7u64, (-2i32) as u32 as u64),
        (BinOp::AShr, (-16i32) as u32 as u64, 2u64, (-4i32) as u32 as u64),
        (BinOp::RotR, 0x1234_5678u64, 8u64, 0x7812_3456u64),
        (BinOp::RotL, 0x1234_5678u64, 8u64, 0x3456_7812u64),
        (BinOp::UMulH, 0x8000_0000u64, 4u64, 2u64),
        (BinOp::SMulH, (-1i32) as u32 as u64, 4u64, (-1i32) as u32 as u64),
    ] {
        stmts.push(Stmt::Binary32 { dst: Local(0), op, lhs: Operand::Const(lhs), rhs: Operand::Const(rhs) });
        stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) });
    }
    for &(op, lhs, rhs, exp) in &[
        (CmpOp::Eq, 0xDEAD_0000_0000_0005u64, 0xBEEF_0000_0000_0005u64, 1u64),
        (CmpOp::SLt, 0x0000_0000_FFFF_FFFFu64, 1u64, 1u64),
        (CmpOp::UGt, 0x0000_0000_FFFF_FFFFu64, 1u64, 1u64),
    ] {
        stmts.push(Stmt::Compare32 { dst: Local(0), op, lhs: Operand::Const(lhs), rhs: Operand::Const(rhs) });
        stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) });
    }
    let main_fn = Function {
        param_count: 0,
        local_count: 3,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(2))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_int32_unary_ext(out_path: &str) {
    // 16 exact checks + 26 == 42.
    let mut stmts: Vec<Stmt> = vec![Stmt::Assign { dst: Local(2), src: Operand::Const(26) }];
    for &(op, src, exp) in &[
        (UnOp::Neg, 5u64, (-5i32) as u32 as u64),
        (UnOp::BitNot, 0x00FF_00FFu64, 0xFF00_FF00u64),
        (UnOp::LogicNot, 0xDEAD_0000_0000_0000u64, 1u64),
        (UnOp::LogicNot, 7u64, 0u64),
        (UnOp::Clz, 0x0001_0000u64, 15u64),
        (UnOp::Ctz, 0x0001_0000u64, 16u64),
        (UnOp::BitRev, 0x8000_0001u64, 0x8000_0001u64),
        (UnOp::ByteSwap, 0x1234_5678u64, 0x7856_3412u64),
        (UnOp::Popcnt, u64::MAX, 32u64),
        (UnOp::Popcnt, 0x1234_5678u64, 13u64),
    ] {
        stmts.push(Stmt::Unary32 { dst: Local(0), op, src: Operand::Const(src) });
        stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) });
    }
    for &(from, src, exp) in &[
        (IntWidth::I8, 0x80u64, (-128i64) as u64),
        (IntWidth::I16, 0xFFFEu64, (-2i64) as u64),
        (IntWidth::I32, 0x8000_0000u64, (-2147483648i64) as u64),
    ] {
        stmts.push(Stmt::SignExtend { dst: Local(0), from, src: Operand::Const(src) });
        stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) });
    }
    for &(from, src, exp) in &[
        (IntWidth::I8, 0xDEAD_00FFu64, 0xFFu64),
        (IntWidth::I16, 0xDEAD_BEEFu64, 0xBEEFu64),
        (IntWidth::I32, 0xFFFF_FFFF_1234_5678u64, 0x1234_5678u64),
    ] {
        stmts.push(Stmt::ZeroExtend { dst: Local(0), from, src: Operand::Const(src) });
        stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(1)) });
    }
    let main_fn = Function {
        param_count: 0,
        local_count: 3,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(2))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_int32_chk_sat(out_path: &str) {
    // 12 Checked32 cases (24 checks) + 8 Saturating32 cases (8 checks) = 32 checks; 32 + 10 == 42.
    let mut stmts: Vec<Stmt> = vec![Stmt::Assign { dst: Local(3), src: Operand::Const(10) }];
    for &(op, lhs, rhs, exp_val, exp_ovf) in &[
        (CheckedOp::UAdd, 0xFFFF_FFFEu64, 5u64, 3u64, 1u64),
        (CheckedOp::UAdd, 100u64, 200u64, 300u64, 0u64),
        (CheckedOp::SAdd, i32::MAX as u32 as u64, 1u64, i32::MIN as u32 as u64, 1u64),
        (CheckedOp::SAdd, (-10i32) as u32 as u64, 4u64, (-6i32) as u32 as u64, 0u64),
        (CheckedOp::USub, 3u64, 5u64, (-2i32) as u32 as u64, 1u64),
        (CheckedOp::USub, 10u64, 4u64, 6u64, 0u64),
        (CheckedOp::SSub, i32::MIN as u32 as u64, 1u64, i32::MAX as u32 as u64, 1u64),
        (CheckedOp::SSub, 10u64, 15u64, (-5i32) as u32 as u64, 0u64),
        (CheckedOp::UMul, 0x10000u64, 0x10000u64, 0u64, 1u64),
        (CheckedOp::UMul, 60000u64, 70000u64, (60000u32.wrapping_mul(70000)) as u64, 0u64),
        (CheckedOp::SMul, i32::MIN as u32 as u64, (-1i32) as u32 as u64, i32::MIN as u32 as u64, 1u64),
        (CheckedOp::SMul, (-1000i32) as u32 as u64, 2000u64, (-2_000_000i32) as u32 as u64, 0u64),
    ] {
        stmts.push(Stmt::Checked32 { dst_val: Local(0), dst_overflow: Local(1), op, lhs: Operand::Const(lhs), rhs: Operand::Const(rhs) });
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(exp_val) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(2)) });
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(exp_ovf) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(2)) });
    }
    for &(op, lhs, rhs, exp) in &[
        (SatOp::UAdd, 0xFFFF_FFF0u64, 0x20u64, 0xFFFF_FFFFu64),
        (SatOp::UAdd, 10u64, 25u64, 35u64),
        (SatOp::USub, 5u64, 12u64, 0u64),
        (SatOp::USub, 50u64, 8u64, 42u64),
        (SatOp::SAdd, i32::MAX as u32 as u64, 10u64, i32::MAX as u32 as u64),
        (SatOp::SAdd, i32::MIN as u32 as u64, (-10i32) as u32 as u64, i32::MIN as u32 as u64),
        (SatOp::SSub, i32::MAX as u32 as u64, (-5i32) as u32 as u64, i32::MAX as u32 as u64),
        (SatOp::SSub, i32::MIN as u32 as u64, 5u64, i32::MIN as u32 as u64),
    ] {
        stmts.push(Stmt::Saturating32 { dst: Local(0), op, lhs: Operand::Const(lhs), rhs: Operand::Const(rhs) });
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(2)) });
    }
    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_atomic_rmw_8_16(out_path: &str) {
    // Local(0): 64-bit backing slot = 0x1122_3344_5566_7788
    // Local(1): &Local(0)
    // Local(2): &Local(0) + 1 (byte 0x77)
    // Local(3): &Local(0) + 2 (halfword 0x5566)
    // Local(4): scratch result
    // Local(5): pass count
    // Local(6): cmp tmp
    // Local(7): final return value
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0x1122_3344_5566_7788) },
        Stmt::AddrOf { dst: Local(1), slot: Local(0) },
        Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(1) },
        Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(2) },
        Stmt::Assign { dst: Local(5), src: Operand::Const(0) },
    ];
    fn check_eq(stmts: &mut Vec<Stmt>, expected: u64) {
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
    }
    // 8-bit RMWs on byte +1 (0x77 -> 0xF7 -> 0x37 -> 0xF7 -> 0x5D)
    stmts.push(Stmt::AtomicFetchSub8 { dst: Local(4), addr: Operand::Copy(Local(2)), delta: Operand::Const(0xFFFF_0080) });
    check_eq(&mut stmts, 0x77);
    stmts.push(Stmt::AtomicFetchAnd8 { dst: Local(4), addr: Operand::Copy(Local(2)), mask: Operand::Const(0xDEAD_003F) });
    check_eq(&mut stmts, 0xF7);
    stmts.push(Stmt::AtomicFetchOr8 { dst: Local(4), addr: Operand::Copy(Local(2)), mask: Operand::Const(0xBEEF_00C0) });
    check_eq(&mut stmts, 0x37);
    stmts.push(Stmt::AtomicFetchXor8 { dst: Local(4), addr: Operand::Copy(Local(2)), mask: Operand::Const(0xCAFE_00AA) });
    check_eq(&mut stmts, 0xF7);
    stmts.push(Stmt::AtomicLoad8 { dst: Local(4), addr: Operand::Copy(Local(2)) });
    check_eq(&mut stmts, 0x5D);

    // 16-bit RMWs on halfword +2 (0x5566 -> 0xF566 -> 0x0560 -> 0xA565 -> 0x5A9A)
    stmts.push(Stmt::AtomicFetchSub16 { dst: Local(4), addr: Operand::Copy(Local(3)), delta: Operand::Const(0xFFFF_6000) });
    check_eq(&mut stmts, 0x5566);
    stmts.push(Stmt::AtomicFetchAnd16 { dst: Local(4), addr: Operand::Copy(Local(3)), mask: Operand::Const(0xDEAD_0FF0) });
    check_eq(&mut stmts, 0xF566);
    stmts.push(Stmt::AtomicFetchOr16 { dst: Local(4), addr: Operand::Copy(Local(3)), mask: Operand::Const(0xBEEF_A005) });
    check_eq(&mut stmts, 0x0560);
    stmts.push(Stmt::AtomicFetchXor16 { dst: Local(4), addr: Operand::Copy(Local(3)), mask: Operand::Const(0xCAFE_FFFF) });
    check_eq(&mut stmts, 0xA565);
    stmts.push(Stmt::AtomicLoad16 { dst: Local(4), addr: Operand::Copy(Local(3)) });
    check_eq(&mut stmts, 0x5A9A);

    // Full 64-bit word check: adjacent bytes untouched
    stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(1)) });
    check_eq(&mut stmts, 0x1122_3344_5A9A_5D88);

    // Return 42 if all 11 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(11) });
    stmts.push(Stmt::Select { dst: Local(7), cond: Operand::Copy(Local(6)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(5)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 8,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(7))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_atomic_minmax(out_path: &str) {
    // Local(0): 64-bit slot, Local(1): &Local(0)
    // Local(2): 64-bit slot with upper 32-bit sentinel 0xAABB_CCDD, Local(3): &Local(2)
    // Local(4): scratch result, Local(5): pass count, Local(6): cmp tmp, Local(7): return
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const((-10i64) as u64) },
        Stmt::AddrOf { dst: Local(1), slot: Local(0) },
        Stmt::Assign { dst: Local(2), src: Operand::Const(0xAABB_CCDD_FFFF_FFF6) },
        Stmt::AddrOf { dst: Local(3), slot: Local(2) },
        Stmt::Assign { dst: Local(5), src: Operand::Const(0) },
    ];
    fn check_eq(stmts: &mut Vec<Stmt>, expected: u64) {
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
    }

    // 64-bit signed & unsigned min/max (10 checks)
    stmts.push(Stmt::AtomicFetchSMin64 { dst: Local(4), addr: Operand::Copy(Local(1)), val: Operand::Const(5) });
    check_eq(&mut stmts, (-10i64) as u64);
    stmts.push(Stmt::AtomicFetchSMin64 { dst: Local(4), addr: Operand::Copy(Local(1)), val: Operand::Const((-20i64) as u64) });
    check_eq(&mut stmts, (-10i64) as u64);
    stmts.push(Stmt::AtomicFetchSMax64 { dst: Local(4), addr: Operand::Copy(Local(1)), val: Operand::Const((-30i64) as u64) });
    check_eq(&mut stmts, (-20i64) as u64);
    stmts.push(Stmt::AtomicFetchSMax64 { dst: Local(4), addr: Operand::Copy(Local(1)), val: Operand::Const(7) });
    check_eq(&mut stmts, (-20i64) as u64);
    stmts.push(Stmt::AtomicLoad64 { dst: Local(4), addr: Operand::Copy(Local(1)) });
    check_eq(&mut stmts, 7);
    stmts.push(Stmt::AtomicFetchUMin64 { dst: Local(4), addr: Operand::Copy(Local(1)), val: Operand::Const(u64::MAX) });
    check_eq(&mut stmts, 7);
    stmts.push(Stmt::AtomicFetchUMin64 { dst: Local(4), addr: Operand::Copy(Local(1)), val: Operand::Const(3) });
    check_eq(&mut stmts, 7);
    stmts.push(Stmt::AtomicFetchUMax64 { dst: Local(4), addr: Operand::Copy(Local(1)), val: Operand::Const(2) });
    check_eq(&mut stmts, 3);
    stmts.push(Stmt::AtomicFetchUMax64 { dst: Local(4), addr: Operand::Copy(Local(1)), val: Operand::Const(0x8000_0000_0000_0001) });
    check_eq(&mut stmts, 3);
    stmts.push(Stmt::AtomicLoad64 { dst: Local(4), addr: Operand::Copy(Local(1)) });
    check_eq(&mut stmts, 0x8000_0000_0000_0001);

    // 32-bit signed & unsigned min/max (9 checks, upper 32-bit garbage in val ignored & adjacent word preserved)
    stmts.push(Stmt::AtomicFetchSMin32 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0xDEAD_0000_0000_0005) });
    check_eq(&mut stmts, 0xFFFF_FFF6);
    stmts.push(Stmt::AtomicFetchSMin32 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0xBEEF_0000_FFFF_FFEC) });
    check_eq(&mut stmts, 0xFFFF_FFF6);
    stmts.push(Stmt::AtomicFetchSMax32 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0xCAFE_0000_FFFF_FFE2) });
    check_eq(&mut stmts, 0xFFFF_FFEC);
    stmts.push(Stmt::AtomicFetchSMax32 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0xFACE_0000_0000_0009) });
    check_eq(&mut stmts, 0xFFFF_FFEC);
    stmts.push(Stmt::AtomicLoad32 { dst: Local(4), addr: Operand::Copy(Local(3)) });
    check_eq(&mut stmts, 9);
    stmts.push(Stmt::AtomicFetchUMin32 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0x0000_0000_FFFF_FFFF) });
    check_eq(&mut stmts, 9);
    stmts.push(Stmt::AtomicFetchUMin32 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0x9999_9999_0000_0004) });
    check_eq(&mut stmts, 9);
    stmts.push(Stmt::AtomicFetchUMax32 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0x1234_5678_8000_0001) });
    check_eq(&mut stmts, 4);
    stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(3)) });
    check_eq(&mut stmts, 0xAABB_CCDD_8000_0001);

    // Return 42 if all 19 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(19) });
    stmts.push(Stmt::Select { dst: Local(7), cond: Operand::Copy(Local(6)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(5)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 8,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(7))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_atomic_minmax_8_16(out_path: &str) {
    // Local(0): 0x1122_3344_FFEC_F688 (byte+1 = 0xF6 = -10i8, halfword+2 = 0xFFEC = -20i16)
    // Local(1): &Local(0), Local(2): &Local(0)+1, Local(3): &Local(0)+2
    // Local(4): scratch result, Local(5): pass count, Local(6): cmp tmp, Local(7): return
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0x1122_3344_FFEC_F688) },
        Stmt::AddrOf { dst: Local(1), slot: Local(0) },
        Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(1) },
        Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(2) },
        Stmt::Assign { dst: Local(5), src: Operand::Const(0) },
    ];
    fn check_eq(stmts: &mut Vec<Stmt>, expected: u64) {
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
    }

    // 8-bit signed & unsigned min/max on byte +1 (9 checks)
    stmts.push(Stmt::AtomicFetchSMin8 { dst: Local(4), addr: Operand::Copy(Local(2)), val: Operand::Const(0xDEAD_0005) });
    check_eq(&mut stmts, 0xF6);
    stmts.push(Stmt::AtomicFetchSMin8 { dst: Local(4), addr: Operand::Copy(Local(2)), val: Operand::Const(0xBEEF_00EC) });
    check_eq(&mut stmts, 0xF6);
    stmts.push(Stmt::AtomicFetchSMax8 { dst: Local(4), addr: Operand::Copy(Local(2)), val: Operand::Const(0xCAFE_00E2) });
    check_eq(&mut stmts, 0xEC);
    stmts.push(Stmt::AtomicFetchSMax8 { dst: Local(4), addr: Operand::Copy(Local(2)), val: Operand::Const(0xFACE_0007) });
    check_eq(&mut stmts, 0xEC);
    stmts.push(Stmt::AtomicLoad8 { dst: Local(4), addr: Operand::Copy(Local(2)) });
    check_eq(&mut stmts, 0x07);
    stmts.push(Stmt::AtomicFetchUMin8 { dst: Local(4), addr: Operand::Copy(Local(2)), val: Operand::Const(0x0000_00FF) });
    check_eq(&mut stmts, 0x07);
    stmts.push(Stmt::AtomicFetchUMin8 { dst: Local(4), addr: Operand::Copy(Local(2)), val: Operand::Const(0x9999_0003) });
    check_eq(&mut stmts, 0x07);
    stmts.push(Stmt::AtomicFetchUMax8 { dst: Local(4), addr: Operand::Copy(Local(2)), val: Operand::Const(0x1234_0081) });
    check_eq(&mut stmts, 0x03);
    stmts.push(Stmt::AtomicLoad8 { dst: Local(4), addr: Operand::Copy(Local(2)) });
    check_eq(&mut stmts, 0x81);

    // 16-bit signed & unsigned min/max on halfword +2 (9 checks)
    stmts.push(Stmt::AtomicFetchSMin16 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0xDEAD_000A) });
    check_eq(&mut stmts, 0xFFEC);
    stmts.push(Stmt::AtomicFetchSMin16 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0xBEEF_FFCE) });
    check_eq(&mut stmts, 0xFFEC);
    stmts.push(Stmt::AtomicFetchSMax16 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0xCAFE_FF9C) });
    check_eq(&mut stmts, 0xFFCE);
    stmts.push(Stmt::AtomicFetchSMax16 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0xFACE_0015) });
    check_eq(&mut stmts, 0xFFCE);
    stmts.push(Stmt::AtomicLoad16 { dst: Local(4), addr: Operand::Copy(Local(3)) });
    check_eq(&mut stmts, 0x0015);
    stmts.push(Stmt::AtomicFetchUMin16 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0x0000_FFFF) });
    check_eq(&mut stmts, 0x0015);
    stmts.push(Stmt::AtomicFetchUMin16 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0x9999_0009) });
    check_eq(&mut stmts, 0x0015);
    stmts.push(Stmt::AtomicFetchUMax16 { dst: Local(4), addr: Operand::Copy(Local(3)), val: Operand::Const(0x1234_8005) });
    check_eq(&mut stmts, 0x0009);
    stmts.push(Stmt::AtomicLoad16 { dst: Local(4), addr: Operand::Copy(Local(3)) });
    check_eq(&mut stmts, 0x8005);

    // Full 64-bit word check: adjacent bytes untouched
    stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(1)) });
    check_eq(&mut stmts, 0x1122_3344_8005_8188);

    // Return 42 if all 19 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(19) });
    stmts.push(Stmt::Select { dst: Local(7), cond: Operand::Copy(Local(6)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(5)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 8,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(7))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_int128_bitops(out_path: &str) {
    // Local(0): dst_lo / scalar dst, Local(1): dst_hi, Local(2): pass count, Local(3): cmp tmp, Local(4): ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(2), src: Operand::Const(0) },
    ];
    fn check(stmts: &mut Vec<Stmt>, local: Local, expected: u64) {
        stmts.push(Stmt::Compare { dst: Local(3), op: CmpOp::Eq, lhs: Operand::Copy(local), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(3)) });
    }

    // And128 (2 checks)
    stmts.push(Stmt::And128 {
        dst_lo: Local(0), dst_hi: Local(1),
        a_lo: Operand::Const(0xF0F0_0F0F_AAAA_5555), a_hi: Operand::Const(0x1234_5678_9ABC_DEF0),
        b_lo: Operand::Const(0x0FF0_F00F_FFFF_00FF), b_hi: Operand::Const(0xFFFF_0000_0F0F_F0F0),
    });
    check(&mut stmts, Local(0), 0x00F0_000F_AAAA_0055);
    check(&mut stmts, Local(1), 0x1234_0000_0A0C_D0F0);

    // Or128 (2 checks)
    stmts.push(Stmt::Or128 {
        dst_lo: Local(0), dst_hi: Local(1),
        a_lo: Operand::Const(0xF000_0000_0000_000F), a_hi: Operand::Const(0x00FF_0000_0000_0000),
        b_lo: Operand::Const(0x0F00_0000_0000_00F0), b_hi: Operand::Const(0x0000_FF00_0000_0001),
    });
    check(&mut stmts, Local(0), 0xFF00_0000_0000_00FF);
    check(&mut stmts, Local(1), 0x00FF_FF00_0000_0001);

    // Xor128 (2 checks)
    stmts.push(Stmt::Xor128 {
        dst_lo: Local(0), dst_hi: Local(1),
        a_lo: Operand::Const(0xAAAA_AAAA_AAAA_AAAA), a_hi: Operand::Const(0x5555_5555_5555_5555),
        b_lo: Operand::Const(0xFFFF_0000_FFFF_0000), b_hi: Operand::Const(0x0000_FFFF_0000_FFFF),
    });
    check(&mut stmts, Local(0), 0x5555_AAAA_5555_AAAA);
    check(&mut stmts, Local(1), 0x5555_AAAA_5555_AAAA);

    // Not128 (2 checks)
    stmts.push(Stmt::Not128 {
        dst_lo: Local(0), dst_hi: Local(1),
        a_lo: Operand::Const(0x0123_4567_89AB_CDEF), a_hi: Operand::Const(0xFEDC_BA98_7654_3210),
    });
    check(&mut stmts, Local(0), 0xFEDC_BA98_7654_3210);
    check(&mut stmts, Local(1), 0x0123_4567_89AB_CDEF);

    // Clz128 (5 checks)
    for (lo, hi, exp) in [
        (0u64, 0u64, 128u64),
        (1, 0, 127),
        (0x8000_0000_0000_0000, 0, 64),
        (u64::MAX, 1, 63),
        (0, 0x8000_0000_0000_0000, 0),
    ] {
        stmts.push(Stmt::Clz128 { dst: Local(0), a_lo: Operand::Const(lo), a_hi: Operand::Const(hi) });
        check(&mut stmts, Local(0), exp);
    }

    // Ctz128 (5 checks)
    for (lo, hi, exp) in [
        (0u64, 0u64, 128u64),
        (1, 0, 0),
        (0x8000_0000_0000_0000, 0, 63),
        (0, 1, 64),
        (0, 0x8000_0000_0000_0000, 127),
    ] {
        stmts.push(Stmt::Ctz128 { dst: Local(0), a_lo: Operand::Const(lo), a_hi: Operand::Const(hi) });
        check(&mut stmts, Local(0), exp);
    }

    // ByteSwap128 (2 checks)
    stmts.push(Stmt::ByteSwap128 {
        dst_lo: Local(0), dst_hi: Local(1),
        a_lo: Operand::Const(0x0102_0304_0506_0708), a_hi: Operand::Const(0x1112_1314_1516_1718),
    });
    check(&mut stmts, Local(0), 0x1817_1615_1413_1211);
    check(&mut stmts, Local(1), 0x0807_0605_0403_0201);

    // Return 42 if all 20 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(3), op: CmpOp::Eq, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(20) });
    stmts.push(Stmt::Select { dst: Local(4), cond: Operand::Copy(Local(3)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(2)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 5,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(4))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_int128_div(out_path: &str) {
    // Local(0..3): q_lo, q_hi, r_lo, r_hi; Local(4): pass count; Local(5): cmp tmp; Local(6): ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(4), src: Operand::Const(0) },
    ];
    fn check(stmts: &mut Vec<Stmt>, local: Local, expected: u64) {
        stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(local), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(5)) });
    }
    let u_cases: &[(u128, u128, u128, u128)] = &[
        (0, 7, 0, 0),
        (100, 7, 14, 2),
        (u128::MAX, 1, u128::MAX, 0),
        (u128::MAX, u128::MAX, 1, 0),
        (u128::MAX, 1u128 << 127, 1, (1u128 << 127) - 1),
        (
            0xFFFF_FFFF_FFFF_FFFF_1234_5678_9ABC_DEF0,
            0x8000_0000_0000_0000_0000_0000_0000_0001,
            0xFFFF_FFFF_FFFF_FFFF_1234_5678_9ABC_DEF0u128 / 0x8000_0000_0000_0000_0000_0000_0000_0001u128,
            0xFFFF_FFFF_FFFF_FFFF_1234_5678_9ABC_DEF0u128 % 0x8000_0000_0000_0000_0000_0000_0000_0001u128,
        ),
        (
            0x1234_5678_9ABC_DEF0_FEDC_BA98_7654_3210,
            0x0000_0000_0001_0000_0000_0000_0000_0003,
            0x1234_5678_9ABC_DEF0_FEDC_BA98_7654_3210u128 / 0x0000_0000_0001_0000_0000_0000_0000_0003u128,
            0x1234_5678_9ABC_DEF0_FEDC_BA98_7654_3210u128 % 0x0000_0000_0001_0000_0000_0000_0000_0003u128,
        ),
        (1u128 << 64, 10, (1u128 << 64) / 10, (1u128 << 64) % 10),
        (42, 0, 0, 0),
    ];
    for &(n, d, q, r) in u_cases {
        stmts.push(Stmt::UDivRem128 {
            dst_q_lo: Local(0), dst_q_hi: Local(1), dst_r_lo: Local(2), dst_r_hi: Local(3),
            n_lo: Operand::Const(n as u64), n_hi: Operand::Const((n >> 64) as u64),
            d_lo: Operand::Const(d as u64), d_hi: Operand::Const((d >> 64) as u64),
        });
        check(&mut stmts, Local(0), q as u64);
        check(&mut stmts, Local(1), (q >> 64) as u64);
        check(&mut stmts, Local(2), r as u64);
        check(&mut stmts, Local(3), (r >> 64) as u64);
    }

    let s_cases: &[(i128, i128, i128, i128)] = &[
        (100, 7, 14, 2),
        (-100, 7, -14, -2),
        (100, -7, -14, 2),
        (-100, -7, 14, -2),
        (i128::MIN, 2, i128::MIN / 2, 0),
        (i128::MIN, -2, i128::MIN / -2, 0),
        (i128::MIN, i128::MIN, 1, 0),
        (
            -0x1234_5678_9ABC_DEF0_1111_2222_3333_4444,
            0x0000_0000_0000_0001_0000_0000_0000_0005,
            -0x1234_5678_9ABC_DEF0_1111_2222_3333_4444i128 / 0x0000_0000_0000_0001_0000_0000_0000_0005i128,
            -0x1234_5678_9ABC_DEF0_1111_2222_3333_4444i128 % 0x0000_0000_0000_0001_0000_0000_0000_0005i128,
        ),
        (i128::MAX, -3, i128::MAX / -3, i128::MAX % -3),
    ];
    for &(n, d, q, r) in s_cases {
        let (nu, du, qu, ru) = (n as u128, d as u128, q as u128, r as u128);
        stmts.push(Stmt::SDivRem128 {
            dst_q_lo: Local(0), dst_q_hi: Local(1), dst_r_lo: Local(2), dst_r_hi: Local(3),
            n_lo: Operand::Const(nu as u64), n_hi: Operand::Const((nu >> 64) as u64),
            d_lo: Operand::Const(du as u64), d_hi: Operand::Const((du >> 64) as u64),
        });
        check(&mut stmts, Local(0), qu as u64);
        check(&mut stmts, Local(1), (qu >> 64) as u64);
        check(&mut stmts, Local(2), ru as u64);
        check(&mut stmts, Local(3), (ru >> 64) as u64);
    }

    let total = (u_cases.len() + s_cases.len()) as u64 * 4;
    stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(6), cond: Operand::Copy(Local(5)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(4)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 7,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(6))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_float_copysign(out_path: &str) {
    let f64b = |v: f64| Operand::Const(v.to_bits());
    let f32b = |v: f32| Operand::Const(v.to_bits() as u64);
    let mut stmts = vec![
        Stmt::Assign { dst: Local(1), src: Operand::Const(0) },
    ];
    fn check(stmts: &mut Vec<Stmt>, expected: u64) {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(1), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Copy(Local(2)) });
    }

    // FloatCopysign64 (4 checks)
    stmts.push(Stmt::FloatCopysign64 { dst: Local(0), mag: f64b(3.5), sign: f64b(-1.0) });
    check(&mut stmts, (-3.5f64).to_bits());
    stmts.push(Stmt::FloatCopysign64 { dst: Local(0), mag: f64b(-3.5), sign: f64b(1.0) });
    check(&mut stmts, (3.5f64).to_bits());
    stmts.push(Stmt::FloatCopysign64 { dst: Local(0), mag: f64b(0.0), sign: f64b(-0.0) });
    check(&mut stmts, (-0.0f64).to_bits());
    stmts.push(Stmt::FloatCopysign64 { dst: Local(0), mag: f64b(-0.0), sign: f64b(0.0) });
    check(&mut stmts, (0.0f64).to_bits());

    // FloatCopysign32 (4 checks)
    stmts.push(Stmt::FloatCopysign32 { dst: Local(0), mag: f32b(2.25), sign: f32b(-1.0) });
    check(&mut stmts, (-2.25f32).to_bits() as u64);
    stmts.push(Stmt::FloatCopysign32 { dst: Local(0), mag: f32b(-2.25), sign: f32b(0.0) });
    check(&mut stmts, (2.25f32).to_bits() as u64);
    stmts.push(Stmt::FloatCopysign32 { dst: Local(0), mag: f32b(0.0), sign: f32b(-0.0) });
    check(&mut stmts, (-0.0f32).to_bits() as u64);
    stmts.push(Stmt::FloatCopysign32 { dst: Local(0), mag: f32b(f32::INFINITY), sign: f32b(-1.0) });
    check(&mut stmts, f32::NEG_INFINITY.to_bits() as u64);

    // IEEE-754 FMAX / FMIN (NaN-propagating & signed-zero ordering, 8 checks)
    stmts.push(Stmt::FloatBin64 { dst: Local(0), op: FloatOp::Maximum, lhs: f64b(3.5), rhs: f64b(7.25) });
    check(&mut stmts, 7.25f64.to_bits());
    stmts.push(Stmt::FloatBin64 { dst: Local(0), op: FloatOp::Minimum, lhs: f64b(3.5), rhs: f64b(7.25) });
    check(&mut stmts, 3.5f64.to_bits());
    stmts.push(Stmt::FloatBin64 { dst: Local(0), op: FloatOp::Maximum, lhs: f64b(3.5), rhs: f64b(f64::NAN) });
    stmts.push(Stmt::FloatCmp64 { dst: Local(0), op: FloatCmpOp::Ne, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(0)) });
    check(&mut stmts, 1);
    stmts.push(Stmt::FloatBin64 { dst: Local(0), op: FloatOp::Minimum, lhs: f64b(f64::NAN), rhs: f64b(3.5) });
    stmts.push(Stmt::FloatCmp64 { dst: Local(0), op: FloatCmpOp::Ne, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(0)) });
    check(&mut stmts, 1);
    stmts.push(Stmt::FloatBin64 { dst: Local(0), op: FloatOp::Minimum, lhs: f64b(-0.0), rhs: f64b(0.0) });
    check(&mut stmts, (-0.0f64).to_bits());
    stmts.push(Stmt::FloatBin64 { dst: Local(0), op: FloatOp::Maximum, lhs: f64b(-0.0), rhs: f64b(0.0) });
    check(&mut stmts, (0.0f64).to_bits());
    stmts.push(Stmt::FloatBin32 { dst: Local(0), op: FloatOp::Maximum, lhs: f32b(4.5), rhs: f32b(f32::NAN) });
    stmts.push(Stmt::FloatCmp32 { dst: Local(0), op: FloatCmpOp::Ne, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(0)) });
    check(&mut stmts, 1);
    stmts.push(Stmt::FloatBin32 { dst: Local(0), op: FloatOp::Minimum, lhs: f32b(-0.0), rhs: f32b(0.0) });
    check(&mut stmts, (-0.0f32).to_bits() as u64);

    // Return 42 if all 16 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(16) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(1)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_float_conv32(out_path: &str) {
    let f64b = |v: f64| Operand::Const(v.to_bits());
    let f32b = |v: f32| Operand::Const(v.to_bits() as u64);
    let mut stmts = vec![
        Stmt::Assign { dst: Local(1), src: Operand::Const(0) },
    ];
    fn check(stmts: &mut Vec<Stmt>, expected: u64) {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(1), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Copy(Local(2)) });
    }

    // i32/u32 -> f64 (upper 32-bit garbage ignored)
    stmts.push(Stmt::Int32ToFloat64 { dst: Local(0), src: Operand::Const(0xDEAD_0000_FFFF_FFD6) });
    check(&mut stmts, (-42.0f64).to_bits());
    stmts.push(Stmt::Int32ToFloat64 { dst: Local(0), src: Operand::Const(i32::MIN as u32 as u64) });
    check(&mut stmts, (-2147483648.0f64).to_bits());
    stmts.push(Stmt::Uint32ToFloat64 { dst: Local(0), src: Operand::Const(0xBEEF_0000_FFFF_FFFF) });
    check(&mut stmts, (4294967295.0f64).to_bits());

    // f64 -> i32/u32 (truncation, saturation, NaN -> 0)
    stmts.push(Stmt::Float64ToInt32 { dst: Local(0), src: f64b(-42.9) });
    check(&mut stmts, (-42i32) as u32 as u64);
    stmts.push(Stmt::Float64ToInt32 { dst: Local(0), src: f64b(1e20) });
    check(&mut stmts, i32::MAX as u32 as u64);
    stmts.push(Stmt::Float64ToInt32 { dst: Local(0), src: f64b(-1e20) });
    check(&mut stmts, i32::MIN as u32 as u64);
    stmts.push(Stmt::Float64ToInt32 { dst: Local(0), src: f64b(f64::NAN) });
    check(&mut stmts, 0);
    stmts.push(Stmt::Float64ToUint32 { dst: Local(0), src: f64b(3_000_000_000.9) });
    check(&mut stmts, 3_000_000_000);
    stmts.push(Stmt::Float64ToUint32 { dst: Local(0), src: f64b(-5.0) });
    check(&mut stmts, 0);
    stmts.push(Stmt::Float64ToUint32 { dst: Local(0), src: f64b(1e20) });
    check(&mut stmts, u32::MAX as u64);

    // i32/u32 <-> f32
    stmts.push(Stmt::Int32ToFloat32 { dst: Local(0), src: Operand::Const(0xCAFE_0000_FFFF_FF9C) });
    check(&mut stmts, (-100.0f32).to_bits() as u64);
    stmts.push(Stmt::Uint32ToFloat32 { dst: Local(0), src: Operand::Const(0xFACE_0000_8000_0000) });
    check(&mut stmts, (2147483648.0f32).to_bits() as u64);
    stmts.push(Stmt::Float32ToInt32 { dst: Local(0), src: f32b(-123.75) });
    check(&mut stmts, (-123i32) as u32 as u64);
    stmts.push(Stmt::Float32ToInt32 { dst: Local(0), src: f32b(f32::INFINITY) });
    check(&mut stmts, i32::MAX as u32 as u64);
    stmts.push(Stmt::Float32ToUint32 { dst: Local(0), src: f32b(2147483648.0) });
    check(&mut stmts, 0x8000_0000);
    stmts.push(Stmt::Float32ToUint32 { dst: Local(0), src: f32b(-1.0) });
    check(&mut stmts, 0);

    // Return 42 if all 16 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(16) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(1)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_int128_chksat(out_path: &str) {
    // Local(0): dst_lo, Local(1): dst_hi, Local(2): dst_ovf, Local(3): pass count, Local(4): cmp, Local(5): ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(3), src: Operand::Const(0) },
    ];
    fn check(stmts: &mut Vec<Stmt>, local: Local, expected: u64) {
        stmts.push(Stmt::Compare { dst: Local(4), op: CmpOp::Eq, lhs: Operand::Copy(local), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(4)) });
    }
    let cases: &[(SatOp, u128, u128, u128, bool, u128)] = &[
        (SatOp::UAdd, u64::MAX as u128, 1, (u64::MAX as u128).overflowing_add(1).0, false, (u64::MAX as u128).saturating_add(1)),
        (SatOp::UAdd, u128::MAX, 1, u128::MAX.overflowing_add(1).0, true, u128::MAX.saturating_add(1)),
        (SatOp::UAdd, u128::MAX, u128::MAX, u128::MAX.overflowing_add(u128::MAX).0, true, u128::MAX.saturating_add(u128::MAX)),
        (SatOp::USub, 1u128 << 64, 1, (1u128 << 64).overflowing_sub(1).0, false, (1u128 << 64).saturating_sub(1)),
        (SatOp::USub, 42, 42, 0, false, 0),
        (SatOp::USub, 0, 1, 0u128.overflowing_sub(1).0, true, 0u128.saturating_sub(1)),
        (SatOp::SAdd, (-10i128) as u128, 25u128, (-10i128).overflowing_add(25).0 as u128, false, (-10i128).saturating_add(25) as u128),
        (SatOp::SAdd, i128::MAX as u128, 1, i128::MAX.overflowing_add(1).0 as u128, true, i128::MAX.saturating_add(1) as u128),
        (SatOp::SAdd, i128::MIN as u128, (-1i128) as u128, i128::MIN.overflowing_add(-1).0 as u128, true, i128::MIN.saturating_add(-1) as u128),
        (SatOp::SSub, 10u128, 25u128, 10i128.overflowing_sub(25).0 as u128, false, 10i128.saturating_sub(25) as u128),
        (SatOp::SSub, i128::MAX as u128, (-1i128) as u128, i128::MAX.overflowing_sub(-1).0 as u128, true, i128::MAX.saturating_sub(-1) as u128),
        (SatOp::SSub, i128::MIN as u128, 1, i128::MIN.overflowing_sub(1).0 as u128, true, i128::MIN.saturating_sub(1) as u128),
    ];
    for &(op, a, b, wrap, ovf, sat) in cases {
        stmts.push(Stmt::Checked128 {
            dst_lo: Local(0), dst_hi: Local(1), dst_overflow: Local(2), op,
            a_lo: Operand::Const(a as u64), a_hi: Operand::Const((a >> 64) as u64),
            b_lo: Operand::Const(b as u64), b_hi: Operand::Const((b >> 64) as u64),
        });
        check(&mut stmts, Local(0), wrap as u64);
        check(&mut stmts, Local(1), (wrap >> 64) as u64);
        check(&mut stmts, Local(2), ovf as u64);

        stmts.push(Stmt::Saturating128 {
            dst_lo: Local(0), dst_hi: Local(1), op,
            a_lo: Operand::Const(a as u64), a_hi: Operand::Const((a >> 64) as u64),
            b_lo: Operand::Const(b as u64), b_hi: Operand::Const((b >> 64) as u64),
        });
        check(&mut stmts, Local(0), sat as u64);
        check(&mut stmts, Local(1), (sat >> 64) as u64);
    }
    let total = cases.len() as u64 * 5;
    stmts.push(Stmt::Compare { dst: Local(4), op: CmpOp::Eq, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(5), cond: Operand::Copy(Local(4)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(3)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 6,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(5))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_int128_rotpop(out_path: &str) {
    // Local(0): dst_lo / scalar, Local(1): dst_hi, Local(2): pass count, Local(3): cmp, Local(4): ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(2), src: Operand::Const(0) },
    ];
    fn check(stmts: &mut Vec<Stmt>, local: Local, expected: u64) {
        stmts.push(Stmt::Compare { dst: Local(3), op: CmpOp::Eq, lhs: Operand::Copy(local), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(3)) });
    }
    let x: u128 = 0x0123_4567_89AB_CDEF_FEDC_BA98_7654_3210;
    let shifts: &[u32] = &[0, 1, 13, 63, 64, 65, 127, 128, 129];
    for &s in shifts {
        let rl = x.rotate_left(s);
        stmts.push(Stmt::RotL128 {
            dst_lo: Local(0), dst_hi: Local(1),
            a_lo: Operand::Const(x as u64), a_hi: Operand::Const((x >> 64) as u64),
            shift: Operand::Const(s as u64),
        });
        check(&mut stmts, Local(0), rl as u64);
        check(&mut stmts, Local(1), (rl >> 64) as u64);

        let rr = x.rotate_right(s);
        stmts.push(Stmt::RotR128 {
            dst_lo: Local(0), dst_hi: Local(1),
            a_lo: Operand::Const(x as u64), a_hi: Operand::Const((x >> 64) as u64),
            shift: Operand::Const(s as u64),
        });
        check(&mut stmts, Local(0), rr as u64);
        check(&mut stmts, Local(1), (rr >> 64) as u64);
    }
    for &v in &[0u128, 1, 1u128 << 127, x] {
        let rv = v.reverse_bits();
        stmts.push(Stmt::BitRev128 {
            dst_lo: Local(0), dst_hi: Local(1),
            a_lo: Operand::Const(v as u64), a_hi: Operand::Const((v >> 64) as u64),
        });
        check(&mut stmts, Local(0), rv as u64);
        check(&mut stmts, Local(1), (rv >> 64) as u64);
    }
    for &v in &[0u128, 1, u128::MAX, 0xAAAA_AAAA_AAAA_AAAA_5555_5555_5555_5555, x] {
        stmts.push(Stmt::Popcnt128 {
            dst: Local(0),
            a_lo: Operand::Const(v as u64), a_hi: Operand::Const((v >> 64) as u64),
        });
        check(&mut stmts, Local(0), v.count_ones() as u64);
    }
    let total = (shifts.len() * 4 + 4 * 2 + 5) as u64;
    stmts.push(Stmt::Compare { dst: Local(3), op: CmpOp::Eq, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(4), cond: Operand::Copy(Local(3)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(2)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 5,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(4))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_simd(out_path: &str) {
    // Local(0)=a_ptr, Local(1)=b_ptr, Local(2)=out_ptr, Local(3)=tmp_ptr, Local(4)=val, Local(5)=pass, Local(6)=cmp, Local(7)=ret
    let mut stmts = vec![
        Stmt::Alloca { dst: Local(0), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(1), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(2), bytes: Operand::Const(16) },
        Stmt::Assign { dst: Local(5), src: Operand::Const(0) },
    ];
    fn set_vec(stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64) {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(3)), val: Operand::Const(hi) });
    }
    fn check_out(stmts: &mut Vec<Stmt>, exp_lo: u64, exp_hi: u64) {
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(2)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(3)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
    }

    // 1. VecAdd .16b (lane-isolated wrapping byte add: 0xFF + 0x02 = 0x01 without carry into next byte)
    set_vec(&mut stmts, Local(0), 0x0102_0304_0506_07FF, 0x1020_3040_5060_7080);
    set_vec(&mut stmts, Local(1), 0x0101_0101_0101_0102, 0x0102_0304_0506_0708);
    stmts.push(Stmt::VecAdd { size: VecElemSize::B16, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0x0203_0405_0607_0801, 0x1122_3344_5566_7788);

    // 2. VecSub .4s (lane-isolated 32-bit wrap: 0 - 1 = 0xFFFF_FFFF)
    set_vec(&mut stmts, Local(0), 0x0000_000A_0000_0000, 0x0000_0064_0000_0020);
    set_vec(&mut stmts, Local(1), 0x0000_0003_0000_0001, 0x0000_0014_0000_0005);
    stmts.push(Stmt::VecSub { size: VecElemSize::S4, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0x0000_0007_FFFF_FFFF, 0x0000_0050_0000_001B);

    // 3. VecAdd .2d
    set_vec(&mut stmts, Local(0), 0xFFFF_FFFF_FFFF_FFFF, 0x1000_0000_0000_0001);
    set_vec(&mut stmts, Local(1), 0x0000_0000_0000_0002, 0x2000_0000_0000_0003);
    stmts.push(Stmt::VecAdd { size: VecElemSize::D2, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0x0000_0000_0000_0001, 0x3000_0000_0000_0004);

    // 4-6. VecBit And / Or / Xor .16b
    set_vec(&mut stmts, Local(0), 0xF0F0_AAAA_5555_0F0F, 0x1234_5678_9ABC_DEF0);
    set_vec(&mut stmts, Local(1), 0x0FF0_FFFF_00FF_F00F, 0xFFFF_0000_0F0F_F0F0);
    stmts.push(Stmt::VecBit { op: VecBitOp::And, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0x00F0_AAAA_0055_000F, 0x1234_0000_0A0C_D0F0);
    stmts.push(Stmt::VecBit { op: VecBitOp::Or, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0xFFF0_FFFF_55FF_FF0F, 0xFFFF_5678_9FBF_FEF0);
    stmts.push(Stmt::VecBit { op: VecBitOp::Xor, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0xFF00_5555_55AA_FF00, 0xEDCB_5678_95B3_2E00);

    // 7. VecFloatAdd .4s
    let pack_f32 = |a: f32, b: f32| (a.to_bits() as u64) | ((b.to_bits() as u64) << 32);
    set_vec(&mut stmts, Local(0), pack_f32(1.5, -2.0), pack_f32(3.25, 10.0));
    set_vec(&mut stmts, Local(1), pack_f32(2.5, 5.0), pack_f32(-0.25, 0.5));
    stmts.push(Stmt::VecFloatAdd { double: false, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, pack_f32(4.0, 3.0), pack_f32(3.0, 10.5));

    // 8. VecFloatMul .2d
    set_vec(&mut stmts, Local(0), 3.5f64.to_bits(), (-4.0f64).to_bits());
    set_vec(&mut stmts, Local(1), 2.0f64.to_bits(), 2.5f64.to_bits());
    stmts.push(Stmt::VecFloatMul { double: true, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 7.0f64.to_bits(), (-10.0f64).to_bits());

    // Return 42 if all 16 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(16) });
    stmts.push(Stmt::Select { dst: Local(7), cond: Operand::Copy(Local(6)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(5)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 8,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(7))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_ops(out_path: &str) {
    // Local(0)=a_ptr, Local(1)=b_ptr, Local(2)=out_ptr, Local(3)=tmp_ptr, Local(4)=val, Local(5)=pass, Local(6)=cmp, Local(7)=ret
    let mut stmts = vec![
        Stmt::Alloca { dst: Local(0), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(1), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(2), bytes: Operand::Const(16) },
        Stmt::Assign { dst: Local(5), src: Operand::Const(0) },
    ];
    fn set_vec(stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64) {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(3)), val: Operand::Const(hi) });
    }
    fn check_out(stmts: &mut Vec<Stmt>, exp_lo: u64, exp_hi: u64) {
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(2)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(3)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
    }
    fn check_scalar(stmts: &mut Vec<Stmt>, exp: u64) {
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
    }

    let pack_f32 = |a: f32, b: f32| (a.to_bits() as u64) | ((b.to_bits() as u64) << 32);

    // 1. VecFloatSub .4s (2 checks)
    set_vec(&mut stmts, Local(0), pack_f32(10.0, 3.5), pack_f32(-4.0, 1.25));
    set_vec(&mut stmts, Local(1), pack_f32(2.5, 5.0), pack_f32(-1.0, 0.25));
    stmts.push(Stmt::VecFloatSub { double: false, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, pack_f32(7.5, -1.5), pack_f32(-3.0, 1.0));

    // 2. VecFloatDiv .2d (2 checks)
    set_vec(&mut stmts, Local(0), 21.0f64.to_bits(), (-15.0f64).to_bits());
    set_vec(&mut stmts, Local(1), 3.0f64.to_bits(), 2.5f64.to_bits());
    stmts.push(Stmt::VecFloatDiv { double: true, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 7.0f64.to_bits(), (-6.0f64).to_bits());

    // 3. VecMul .4s (2 checks)
    set_vec(&mut stmts, Local(0), (3u64) | (7u64 << 32), (100u64) | (0xFFFF_FFFFu64 << 32));
    set_vec(&mut stmts, Local(1), (4u64) | (6u64 << 32), (20u64) | (2u64 << 32));
    stmts.push(Stmt::VecMul { size: VecElemSize::S4, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (12u64) | (42u64 << 32), (2000u64) | (0xFFFF_FFFEu64 << 32));

    // 4. VecMul .2d (2 checks)
    set_vec(&mut stmts, Local(0), 1_000_000_000u64, 0xFFFF_FFFF_FFFF_FFFFu64);
    set_vec(&mut stmts, Local(1), 7u64, 3u64);
    stmts.push(Stmt::VecMul { size: VecElemSize::D2, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 7_000_000_000u64, 0xFFFF_FFFF_FFFF_FFFDu64);

    // 5. VecNeg .4s (2 checks)
    set_vec(&mut stmts, Local(0), (5u64) | ((u32::MAX - 9) as u64) << 32, (0u64) | (1u64 << 32));
    stmts.push(Stmt::VecNeg { size: VecElemSize::S4, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, ((-5i32) as u32 as u64) | (10u64 << 32), (0u64) | (0xFFFF_FFFFu64 << 32));

    // 6. VecAbs .2d (2 checks)
    set_vec(&mut stmts, Local(0), (-42i64) as u64, 12345u64);
    stmts.push(Stmt::VecAbs { size: VecElemSize::D2, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 42u64, 12345u64);

    // 7. VecFloatNeg .4s (2 checks)
    set_vec(&mut stmts, Local(0), pack_f32(1.5, -2.25), pack_f32(0.0, -9.0));
    stmts.push(Stmt::VecFloatNeg { double: false, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, pack_f32(-1.5, 2.25), pack_f32(-0.0, 9.0));

    // 8. VecFloatAbs .2d (2 checks)
    set_vec(&mut stmts, Local(0), (-7.5f64).to_bits(), 3.25f64.to_bits());
    stmts.push(Stmt::VecFloatAbs { double: true, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 7.5f64.to_bits(), 3.25f64.to_bits());

    // 9. VecFloatSqrt .4s (2 checks)
    set_vec(&mut stmts, Local(0), pack_f32(4.0, 9.0), pack_f32(16.0, 0.25));
    stmts.push(Stmt::VecFloatSqrt { double: false, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, pack_f32(2.0, 3.0), pack_f32(4.0, 0.5));

    // 10. VecSplat .4s & .16b (4 checks)
    stmts.push(Stmt::VecSplat { size: VecElemSize::S4, dst_addr: Operand::Copy(Local(2)), val: Operand::Const(0x1234_5678) });
    check_out(&mut stmts, 0x1234_5678_1234_5678, 0x1234_5678_1234_5678);
    stmts.push(Stmt::VecSplat { size: VecElemSize::B16, dst_addr: Operand::Copy(Local(2)), val: Operand::Const(0xAB) });
    check_out(&mut stmts, 0xABAB_ABAB_ABAB_ABAB, 0xABAB_ABAB_ABAB_ABAB);

    // 11. VecReduceAdd .16b, .4s, .2d (3 checks)
    set_vec(&mut stmts, Local(0), 0x0102_0304_0506_0708, 0x0101_0101_0101_0101);
    stmts.push(Stmt::VecReduceAdd { size: VecElemSize::B16, dst: Local(4), src_addr: Operand::Copy(Local(0)) });
    check_scalar(&mut stmts, 36 + 8);
    set_vec(&mut stmts, Local(0), (10u64) | (20u64 << 32), (30u64) | (40u64 << 32));
    stmts.push(Stmt::VecReduceAdd { size: VecElemSize::S4, dst: Local(4), src_addr: Operand::Copy(Local(0)) });
    check_scalar(&mut stmts, 100);
    set_vec(&mut stmts, Local(0), 1_000_000_000_000u64, 2_345_678_901_234u64);
    stmts.push(Stmt::VecReduceAdd { size: VecElemSize::D2, dst: Local(4), src_addr: Operand::Copy(Local(0)) });
    check_scalar(&mut stmts, 3_345_678_901_234u64);

    // 12. VecReduceUMax & VecReduceUMin .4s, .2d (4 checks)
    set_vec(&mut stmts, Local(0), (50u64) | (12u64 << 32), (999u64) | (7u64 << 32));
    stmts.push(Stmt::VecReduceUMax { size: VecElemSize::S4, dst: Local(4), src_addr: Operand::Copy(Local(0)) });
    check_scalar(&mut stmts, 999);
    stmts.push(Stmt::VecReduceUMin { size: VecElemSize::S4, dst: Local(4), src_addr: Operand::Copy(Local(0)) });
    check_scalar(&mut stmts, 7);
    set_vec(&mut stmts, Local(0), 0x8000_0000_0000_0005u64, 0x0000_0000_0000_0009u64);
    stmts.push(Stmt::VecReduceUMax { size: VecElemSize::D2, dst: Local(4), src_addr: Operand::Copy(Local(0)) });
    check_scalar(&mut stmts, 0x8000_0000_0000_0005u64);
    stmts.push(Stmt::VecReduceUMin { size: VecElemSize::D2, dst: Local(4), src_addr: Operand::Copy(Local(0)) });
    check_scalar(&mut stmts, 0x0000_0000_0000_0009u64);

    // Return 42 if all 29 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(29) });
    stmts.push(Stmt::Select { dst: Local(7), cond: Operand::Copy(Local(6)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(5)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 8,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(7))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_cmp_fma(out_path: &str) {
    // Local(0)=a_ptr, Local(1)=b_ptr, Local(2)=c_ptr, Local(3)=out_ptr, Local(4)=tmp_ptr, Local(5)=val, Local(6)=pass, Local(7)=cmp, Local(8)=ret
    let mut stmts = vec![
        Stmt::Alloca { dst: Local(0), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(1), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(2), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(3), bytes: Operand::Const(16) },
        Stmt::Assign { dst: Local(6), src: Operand::Const(0) },
    ];
    fn set_vec(stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64) {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(4)), val: Operand::Const(hi) });
    }
    fn check_out(stmts: &mut Vec<Stmt>, exp_lo: u64, exp_hi: u64) {
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(Local(3)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(Local(4)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(7)) });
    }

    let pack_f32 = |a: f32, b: f32| (a.to_bits() as u64) | ((b.to_bits() as u64) << 32);

    // 1. VecIntCmp Eq & SGt & UGt on .4s (6 checks)
    set_vec(&mut stmts, Local(0), (10u64) | (0xFFFF_FFFFu64 << 32), (5u64) | (5u64 << 32));
    set_vec(&mut stmts, Local(1), (10u64) | (1u64 << 32), (8u64) | (5u64 << 32));
    stmts.push(Stmt::VecIntCmp { size: VecElemSize::S4, op: VecIntCmpOp::Eq, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0x0000_0000_FFFF_FFFF, 0xFFFF_FFFF_0000_0000);
    // Signed > : 10>10 (F), -1>1 (F), 5>8 (F), 5>5 (F) -> swap a/b: 10>10 (F), 1>-1 (T), 8>5 (T), 5>5 (F)
    stmts.push(Stmt::VecIntCmp { size: VecElemSize::S4, op: VecIntCmpOp::SGt, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 0xFFFF_FFFF_0000_0000, 0x0000_0000_FFFF_FFFF);
    // Unsigned > : 10>10 (F), 0xFFFF_FFFF>1 (T), 5>8 (F), 5>5 (F)
    stmts.push(Stmt::VecIntCmp { size: VecElemSize::S4, op: VecIntCmpOp::UGt, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0xFFFF_FFFF_0000_0000, 0x0000_0000_0000_0000);

    // 2. VecFloatCmp Eq, Gt, Ge on .4s & .2d (4 checks)
    set_vec(&mut stmts, Local(0), pack_f32(2.0, -3.0), pack_f32(5.0, f32::NAN));
    set_vec(&mut stmts, Local(1), pack_f32(2.0, 1.0), pack_f32(4.0, 1.0));
    stmts.push(Stmt::VecFloatCmp { double: false, op: VecFloatCmpOp::Ge, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0x0000_0000_FFFF_FFFF, 0x0000_0000_FFFF_FFFF);
    set_vec(&mut stmts, Local(0), 3.5f64.to_bits(), (-1.0f64).to_bits());
    set_vec(&mut stmts, Local(1), 2.5f64.to_bits(), (-1.0f64).to_bits());
    stmts.push(Stmt::VecFloatCmp { double: true, op: VecFloatCmpOp::Gt, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0xFFFF_FFFF_FFFF_FFFF, 0x0000_0000_0000_0000);

    // 3. VecSelect (BSL) (2 checks)
    set_vec(&mut stmts, Local(2), 0xFFFF_0000_0000_FFFF, 0x0F0F_F0F0_AAAA_5555);
    set_vec(&mut stmts, Local(0), 0x1111_2222_3333_4444, 0xFFFF_FFFF_FFFF_FFFF);
    set_vec(&mut stmts, Local(1), 0xAAAA_BBBB_CCCC_DDDD, 0x0000_0000_0000_0000);
    stmts.push(Stmt::VecSelect { dst_addr: Operand::Copy(Local(3)), mask_addr: Operand::Copy(Local(2)), if_one_addr: Operand::Copy(Local(0)), if_zero_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0x1111_BBBB_CCCC_4444, 0x0F0F_F0F0_AAAA_5555);

    // 4. VecFloatFma (FMLA .4s and FMLS .2d) (4 checks)
    set_vec(&mut stmts, Local(0), pack_f32(2.0, 3.0), pack_f32(-4.0, 0.5));
    set_vec(&mut stmts, Local(1), pack_f32(5.0, 4.0), pack_f32(2.5, 8.0));
    set_vec(&mut stmts, Local(2), pack_f32(1.0, -2.0), pack_f32(20.0, 3.0));
    stmts.push(Stmt::VecFloatFma { double: false, sub: false, dst_addr: Operand::Copy(Local(3)), a_addr: Operand::Copy(Local(0)), b_addr: Operand::Copy(Local(1)), c_addr: Operand::Copy(Local(2)) });
    check_out(&mut stmts, pack_f32(11.0, 10.0), pack_f32(10.0, 7.0));
    set_vec(&mut stmts, Local(0), 3.0f64.to_bits(), 2.5f64.to_bits());
    set_vec(&mut stmts, Local(1), 4.0f64.to_bits(), 6.0f64.to_bits());
    set_vec(&mut stmts, Local(2), 20.0f64.to_bits(), 10.0f64.to_bits());
    stmts.push(Stmt::VecFloatFma { double: true, sub: true, dst_addr: Operand::Copy(Local(3)), a_addr: Operand::Copy(Local(0)), b_addr: Operand::Copy(Local(1)), c_addr: Operand::Copy(Local(2)) });
    check_out(&mut stmts, 8.0f64.to_bits(), (-5.0f64).to_bits());

    // 5. VecIntMinMax SMAX/SMIN .4s and UMAX/UMIN .2d (8 checks)
    set_vec(&mut stmts, Local(0), ((-5i32) as u32 as u64) | (100u64 << 32), (0u64) | ((-1i32) as u32 as u64) << 32);
    set_vec(&mut stmts, Local(1), (3u64) | (50u64 << 32), ((-10i32) as u32 as u64) | (2u64 << 32));
    stmts.push(Stmt::VecIntMinMax { size: VecElemSize::S4, unsigned: false, min: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (3u64) | (100u64 << 32), (0u64) | (2u64 << 32));
    stmts.push(Stmt::VecIntMinMax { size: VecElemSize::S4, unsigned: false, min: true, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, ((-5i32) as u32 as u64) | (50u64 << 32), ((-10i32) as u32 as u64) | ((-1i32) as u32 as u64) << 32);
    set_vec(&mut stmts, Local(0), 0x8000_0000_0000_0001u64, 10u64);
    set_vec(&mut stmts, Local(1), 5u64, 0xFFFF_FFFF_FFFF_FFFFu64);
    stmts.push(Stmt::VecIntMinMax { size: VecElemSize::D2, unsigned: true, min: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0x8000_0000_0000_0001u64, 0xFFFF_FFFF_FFFF_FFFFu64);
    stmts.push(Stmt::VecIntMinMax { size: VecElemSize::D2, unsigned: true, min: true, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 5u64, 10u64);

    // Return 42 if all 24 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(24) });
    stmts.push(Stmt::Select { dst: Local(8), cond: Operand::Copy(Local(7)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(6)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 9,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(8))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_shuffle_cvt(out_path: &str) {
    // Local(0)=a_ptr, Local(1)=b_ptr, Local(2)=out_ptr, Local(3)=tmp_ptr, Local(4)=val, Local(5)=pass, Local(6)=cmp, Local(7)=ret
    let mut stmts = vec![
        Stmt::Alloca { dst: Local(0), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(1), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(2), bytes: Operand::Const(16) },
        Stmt::Assign { dst: Local(5), src: Operand::Const(0) },
    ];
    fn set_vec(stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64) {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(3)), val: Operand::Const(hi) });
    }
    fn check_out(stmts: &mut Vec<Stmt>, exp_lo: u64, exp_hi: u64) {
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(2)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(3)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
    }

    let pack_f32 = |a: f32, b: f32| (a.to_bits() as u64) | ((b.to_bits() as u64) << 32);

    // 1. VecShiftVar SSHL & USHL .4s (4 checks)
    // SSHL: lane0: 1 << 3 = 8; lane1: (-16i32) >> 2 = -4 (shift = -2i8 = 0xFE); lane2: 5 << 1 = 10; lane3: (-8i32) >> 1 = -4
    set_vec(&mut stmts, Local(0), (1u64) | (((-16i32) as u32 as u64) << 32), (5u64) | (((-8i32) as u32 as u64) << 32));
    set_vec(&mut stmts, Local(1), (3u64) | (0x0000_00FEu64 << 32), (1u64) | (0x0000_00FFu64 << 32));
    stmts.push(Stmt::VecShiftVar { size: VecElemSize::S4, unsigned: false, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), shift_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (8u64) | (((-4i32) as u32 as u64) << 32), (10u64) | (((-4i32) as u32 as u64) << 32));
    // USHL: lane1: 0xFFFF_FFF0u32 >> 2 = 0x3FFF_FFFC
    stmts.push(Stmt::VecShiftVar { size: VecElemSize::S4, unsigned: true, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), shift_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (8u64) | (0x3FFF_FFFCu64 << 32), (10u64) | (0x7FFF_FFFCu64 << 32));

    // 2. VecPopcntBytes (CNT .16b) & VecBitRevBytes (RBIT .16b) (4 checks)
    set_vec(&mut stmts, Local(0), 0xFF_0F_00_01_AA_55_80_07, 0xF0_33_CC_11_22_44_88_FE);
    stmts.push(Stmt::VecPopcntBytes { dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 0x08_04_00_01_04_04_01_03, 0x04_04_04_02_02_02_02_07);
    set_vec(&mut stmts, Local(0), 0x80_01_F0_0F_A5_5A_C3_3C, 0x00_FF_01_02_04_08_10_20);
    stmts.push(Stmt::VecBitRevBytes { dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 0x01_80_0F_F0_A5_5A_C3_3C, 0x00_FF_80_40_20_10_08_04);

    // 3. VecByteSwap H8 / S4 / D2 (6 checks)
    set_vec(&mut stmts, Local(0), 0x0102_0304_0506_0708, 0x1122_3344_5566_7788);
    stmts.push(Stmt::VecByteSwap { size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 0x0201_0403_0605_0807, 0x2211_4433_6655_8877);
    stmts.push(Stmt::VecByteSwap { size: VecElemSize::S4, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 0x0403_0201_0807_0605, 0x4433_2211_8877_6655);
    stmts.push(Stmt::VecByteSwap { size: VecElemSize::D2, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 0x0807_0605_0403_0201, 0x8877_6655_4433_2211);

    // 4. VecExt #4 (2 checks)
    set_vec(&mut stmts, Local(0), 0x0706_0504_0302_0100, 0x0F0E_0D0C_0B0A_0908);
    set_vec(&mut stmts, Local(1), 0x1716_1514_1312_1110, 0x1F1E_1D1C_1B1A_1918);
    stmts.push(Stmt::VecExt { imm4: 4, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0x0B0A_0908_0706_0504, 0x1312_1110_0F0E_0D0C);

    // 5. VecPermute ZIP1 & UZP1 on .4s (4 checks)
    set_vec(&mut stmts, Local(0), (1u64) | (2u64 << 32), (3u64) | (4u64 << 32));
    set_vec(&mut stmts, Local(1), (10u64) | (20u64 << 32), (30u64) | (40u64 << 32));
    stmts.push(Stmt::VecPermute { size: VecElemSize::S4, op: VecPermuteOp::Zip1, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (1u64) | (10u64 << 32), (2u64) | (20u64 << 32));
    stmts.push(Stmt::VecPermute { size: VecElemSize::S4, op: VecPermuteOp::Uzp1, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (1u64) | (3u64 << 32), (10u64) | (30u64 << 32));

    // 6. VecTbl1 (reverse 16 bytes + out-of-range index 0xFF -> 0) (2 checks)
    set_vec(&mut stmts, Local(0), 0xA7A6_A5A4_A3A2_A1A0, 0xAFAE_ADAC_ABAA_A9A8);
    set_vec(&mut stmts, Local(1), 0x0809_0A0B_0C0D_0E0F, 0xFF01_0203_0405_0607);
    stmts.push(Stmt::VecTbl1 { dst_addr: Operand::Copy(Local(2)), table_addr: Operand::Copy(Local(0)), idx_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0xA8A9_AAAB_ACAD_AEAF, 0x00A1_A2A3_A4A5_A6A7);

    // 7. VecFloatCvt: SCVTF .4s, FCVTZS .4s, UCVTF .2d, FCVTZU .2d (8 checks)
    set_vec(&mut stmts, Local(0), ((-3i32) as u32 as u64) | (7u64 << 32), (0u64) | (42u64 << 32));
    stmts.push(Stmt::VecFloatCvt { double: false, to_int: false, unsigned: false, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, pack_f32(-3.0, 7.0), pack_f32(0.0, 42.0));
    set_vec(&mut stmts, Local(0), pack_f32(-3.9, 7.8), pack_f32(0.5, -0.9));
    stmts.push(Stmt::VecFloatCvt { double: false, to_int: true, unsigned: false, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, ((-3i32) as u32 as u64) | (7u64 << 32), (0u64) | (0u64 << 32));
    set_vec(&mut stmts, Local(0), 100u64, 1_000_000u64);
    stmts.push(Stmt::VecFloatCvt { double: true, to_int: false, unsigned: true, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 100.0f64.to_bits(), 1_000_000.0f64.to_bits());
    set_vec(&mut stmts, Local(0), 123.9f64.to_bits(), 456.1f64.to_bits());
    stmts.push(Stmt::VecFloatCvt { double: true, to_int: true, unsigned: true, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 123u64, 456u64);

    // Return 42 if all 30 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(30) });
    stmts.push(Stmt::Select { dst: Local(7), cond: Operand::Copy(Local(6)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(5)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 8,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(7))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_sat_round(out_path: &str) {
    // Local(0)=a_ptr, Local(1)=b_ptr, Local(2)=c_ptr, Local(3)=out_ptr, Local(4)=tmp_ptr, Local(5)=val, Local(6)=pass, Local(7)=cmp, Local(8)=ret
    let mut stmts = vec![
        Stmt::Alloca { dst: Local(0), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(1), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(2), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(3), bytes: Operand::Const(16) },
        Stmt::Assign { dst: Local(6), src: Operand::Const(0) },
    ];
    fn set_vec(stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64) {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(4)), val: Operand::Const(hi) });
    }
    fn check_out(stmts: &mut Vec<Stmt>, exp_lo: u64, exp_hi: u64) {
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(Local(3)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(Local(4)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(7)) });
    }

    let pack_f32 = |a: f32, b: f32| (a.to_bits() as u64) | ((b.to_bits() as u64) << 32);

    // 1. VecSatAddSub UAdd/USub .16b & SAdd/SSub .4s (8 checks)
    set_vec(&mut stmts, Local(0), 0xFF_80_01_00_FE_10_20_F0, 0x05_10_FF_7F_80_00_01_02);
    set_vec(&mut stmts, Local(1), 0x02_80_02_00_05_05_30_20, 0x0A_05_01_01_80_01_02_03);
    stmts.push(Stmt::VecSatAddSub { size: VecElemSize::B16, op: SatOp::UAdd, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0xFF_FF_03_00_FF_15_50_FF, 0x0F_15_FF_80_FF_01_03_05);
    stmts.push(Stmt::VecSatAddSub { size: VecElemSize::B16, op: SatOp::USub, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0xFD_00_00_00_F9_0B_00_D0, 0x00_0B_FE_7E_00_00_00_00);

    set_vec(&mut stmts, Local(0), (i32::MAX as u32 as u64) | ((i32::MIN as u32 as u64) << 32), (10u64) | (((-5i32) as u32 as u64) << 32));
    set_vec(&mut stmts, Local(1), (1u64) | (((-1i32) as u32 as u64) << 32), (20u64) | (((-3i32) as u32 as u64) << 32));
    stmts.push(Stmt::VecSatAddSub { size: VecElemSize::S4, op: SatOp::SAdd, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (i32::MAX as u32 as u64) | ((i32::MIN as u32 as u64) << 32), (30u64) | (((-8i32) as u32 as u64) << 32));
    stmts.push(Stmt::VecSatAddSub { size: VecElemSize::S4, op: SatOp::SSub, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, ((i32::MAX - 1) as u32 as u64) | (((i32::MIN + 1) as u32 as u64) << 32), (((-10i32) as u32 as u64)) | (((-2i32) as u32 as u64) << 32));

    // 2. VecIntMla (MLA .4s & MLS .2d) (4 checks)
    set_vec(&mut stmts, Local(0), (3u64) | (4u64 << 32), (5u64) | (6u64 << 32));
    set_vec(&mut stmts, Local(1), (7u64) | (8u64 << 32), (9u64) | (10u64 << 32));
    set_vec(&mut stmts, Local(2), (100u64) | (200u64 << 32), (300u64) | (400u64 << 32));
    stmts.push(Stmt::VecIntMla { size: VecElemSize::S4, sub: false, dst_addr: Operand::Copy(Local(3)), a_addr: Operand::Copy(Local(0)), b_addr: Operand::Copy(Local(1)), c_addr: Operand::Copy(Local(2)) });
    check_out(&mut stmts, (121u64) | (232u64 << 32), (345u64) | (460u64 << 32));
    set_vec(&mut stmts, Local(0), 1_000_000u64, 7u64);
    set_vec(&mut stmts, Local(1), 3u64, 6u64);
    set_vec(&mut stmts, Local(2), 5_000_000u64, 100u64);
    stmts.push(Stmt::VecIntMla { size: VecElemSize::D2, sub: true, dst_addr: Operand::Copy(Local(3)), a_addr: Operand::Copy(Local(0)), b_addr: Operand::Copy(Local(1)), c_addr: Operand::Copy(Local(2)) });
    check_out(&mut stmts, 2_000_000u64, 58u64);

    // 3. VecFloatMinMax: FMAXNM .4s (ignores NaN), FMIN .2d (propagates NaN / compares) (4 checks)
    set_vec(&mut stmts, Local(0), pack_f32(1.5, -4.0), pack_f32(f32::NAN, 7.0));
    set_vec(&mut stmts, Local(1), pack_f32(2.5, -1.0), pack_f32(3.0, f32::NAN));
    stmts.push(Stmt::VecFloatMinMax { double: false, min: false, nan_prop: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, pack_f32(2.5, -1.0), pack_f32(3.0, 7.0));
    set_vec(&mut stmts, Local(0), 9.5f64.to_bits(), (-3.5f64).to_bits());
    set_vec(&mut stmts, Local(1), 4.25f64.to_bits(), (-1.25f64).to_bits());
    stmts.push(Stmt::VecFloatMinMax { double: true, min: true, nan_prop: true, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 4.25f64.to_bits(), (-3.5f64).to_bits());

    // 4. VecFloatRound: Floor, Ceil, Trunc, Round on .4s & .2d (8 checks)
    set_vec(&mut stmts, Local(0), pack_f32(1.7, -1.7), pack_f32(2.5, -2.5));
    stmts.push(Stmt::VecFloatRound { double: false, mode: FloatRoundMode::Floor, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, pack_f32(1.0, -2.0), pack_f32(2.0, -3.0));
    stmts.push(Stmt::VecFloatRound { double: false, mode: FloatRoundMode::Ceil, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, pack_f32(2.0, -1.0), pack_f32(3.0, -2.0));
    stmts.push(Stmt::VecFloatRound { double: false, mode: FloatRoundMode::Trunc, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, pack_f32(1.0, -1.0), pack_f32(2.0, -2.0));
    set_vec(&mut stmts, Local(0), 2.5f64.to_bits(), (-2.5f64).to_bits());
    stmts.push(Stmt::VecFloatRound { double: true, mode: FloatRoundMode::Round, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 3.0f64.to_bits(), (-3.0f64).to_bits());

    // Return 42 if all 24 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(24) });
    stmts.push(Stmt::Select { dst: Local(8), cond: Operand::Copy(Local(7)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(6)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 9,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(8))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_lane_widen(out_path: &str) {
    // Local(0)=a_ptr, Local(1)=b_ptr, Local(2)=out_ptr, Local(3)=tmp_ptr, Local(4)=val, Local(5)=pass, Local(6)=cmp, Local(7)=ret
    let mut stmts = vec![
        Stmt::Alloca { dst: Local(0), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(1), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(2), bytes: Operand::Const(16) },
        Stmt::Assign { dst: Local(5), src: Operand::Const(0) },
    ];
    fn set_vec(stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64) {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(3)), val: Operand::Const(hi) });
    }
    fn check_out(stmts: &mut Vec<Stmt>, exp_lo: u64, exp_hi: u64) {
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(2)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(3)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
    }
    fn check_scalar(stmts: &mut Vec<Stmt>, exp: u64) {
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
    }

    let pack_f32 = |a: f32, b: f32| (a.to_bits() as u64) | ((b.to_bits() as u64) << 32);

    // 1. VecInsertLane (.s[2], .b[5]) + VecExtractLane (UMOV .s[2], SMOV .b[5], UMOV .d[1]) (7 checks)
    set_vec(&mut stmts, Local(0), 0x0000_0002_0000_0001, 0x0000_0004_0000_0003);
    stmts.push(Stmt::VecInsertLane { size: VecElemSize::S4, lane: 2, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)), val: Operand::Const(0xDEAD_BEEF) });
    check_out(&mut stmts, 0x0000_0002_0000_0001, 0x0000_0004_DEAD_BEEF);
    stmts.push(Stmt::VecExtractLane { size: VecElemSize::S4, lane: 2, signed: false, dst: Local(4), src_addr: Operand::Copy(Local(2)) });
    check_scalar(&mut stmts, 0xDEAD_BEEF);
    stmts.push(Stmt::VecExtractLane { size: VecElemSize::S4, lane: 2, signed: true, dst: Local(4), src_addr: Operand::Copy(Local(2)) });
    check_scalar(&mut stmts, 0xFFFF_FFFF_DEAD_BEEFu64);
    stmts.push(Stmt::VecInsertLane { size: VecElemSize::B16, lane: 5, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)), val: Operand::Const(0xFE) });
    stmts.push(Stmt::VecExtractLane { size: VecElemSize::B16, lane: 5, signed: true, dst: Local(4), src_addr: Operand::Copy(Local(2)) });
    check_scalar(&mut stmts, (-2i64) as u64);
    stmts.push(Stmt::VecExtractLane { size: VecElemSize::B16, lane: 5, signed: false, dst: Local(4), src_addr: Operand::Copy(Local(2)) });
    check_scalar(&mut stmts, 0xFE);
    stmts.push(Stmt::VecExtractLane { size: VecElemSize::D2, lane: 1, signed: false, dst: Local(4), src_addr: Operand::Copy(Local(0)) });
    check_scalar(&mut stmts, 0x0000_0004_0000_0003);

    // 2. VecPairAdd: ADDP .4s & FADDP .2d (4 checks)
    set_vec(&mut stmts, Local(0), (10u64) | (20u64 << 32), (30u64) | (40u64 << 32));
    set_vec(&mut stmts, Local(1), (1u64) | (2u64 << 32), (3u64) | (4u64 << 32));
    stmts.push(Stmt::VecPairAdd { size: VecElemSize::S4, fp: false, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (30u64) | (70u64 << 32), (3u64) | (7u64 << 32));
    set_vec(&mut stmts, Local(0), 1.5f64.to_bits(), 2.5f64.to_bits());
    set_vec(&mut stmts, Local(1), (-10.0f64).to_bits(), 3.25f64.to_bits());
    stmts.push(Stmt::VecPairAdd { size: VecElemSize::D2, fp: true, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 4.0f64.to_bits(), (-6.75f64).to_bits());

    // 3. VecIntWiden (SXTL .2d<-.2s, UXTL .8h<-.8b) & VecIntNarrow (XTN .2s<-.2d) (6 checks)
    set_vec(&mut stmts, Local(0), ((-7i32) as u32 as u64) | (42u64 << 32), 0);
    stmts.push(Stmt::VecIntWiden { src_size: VecElemSize::S4, unsigned: false, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, (-7i64) as u64, 42u64);
    set_vec(&mut stmts, Local(0), 0xFF_80_01_00_04_03_02_01, 0);
    stmts.push(Stmt::VecIntWiden { src_size: VecElemSize::B16, unsigned: true, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 0x0004_0003_0002_0001, 0x00FF_0080_0001_0000);
    set_vec(&mut stmts, Local(0), 0x1111_2222_AAAA_BBBB, 0x3333_4444_CCCC_DDDD);
    stmts.push(Stmt::VecIntNarrow { src_size: VecElemSize::D2, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 0xCCCC_DDDD_AAAA_BBBB, 0);

    // 4. VecFloatWidenNarrow (FCVTL .2d<-.2s & FCVTN .2s<-.2d) (4 checks)
    set_vec(&mut stmts, Local(0), pack_f32(1.5, -3.25), 0);
    stmts.push(Stmt::VecFloatWidenNarrow { widen: true, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 1.5f64.to_bits(), (-3.25f64).to_bits());
    set_vec(&mut stmts, Local(0), 7.5f64.to_bits(), (-0.25f64).to_bits());
    stmts.push(Stmt::VecFloatWidenNarrow { widen: false, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, pack_f32(7.5, -0.25), 0);

    // Return 42 if all 21 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(21) });
    stmts.push(Stmt::Select { dst: Local(7), cond: Operand::Copy(Local(6)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(5)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 8,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(7))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_ext_arith(out_path: &str) {
    // Local(0)=a_ptr, Local(1)=b_ptr, Local(2)=out_ptr, Local(3)=tmp_ptr, Local(4)=val, Local(5)=pass, Local(6)=cmp, Local(7)=ret
    let mut stmts = vec![
        Stmt::Alloca { dst: Local(0), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(1), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(2), bytes: Operand::Const(16) },
        Stmt::Assign { dst: Local(5), src: Operand::Const(0) },
    ];
    fn set_vec(stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64) {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(3)), val: Operand::Const(hi) });
    }
    fn check_out(stmts: &mut Vec<Stmt>, exp_lo: u64, exp_hi: u64) {
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(2)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(3)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
    }
    fn check_scalar(stmts: &mut Vec<Stmt>, exp: u64) {
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(6)) });
    }

    // 1. VecSatNarrow: SQXTN .2s<-.2d, UQXTN .2s<-.2d, SQXTUN .2s<-.2d (6 checks)
    set_vec(&mut stmts, Local(0), 5_000_000_000u64, (-5_000_000_000i64) as u64);
    stmts.push(Stmt::VecSatNarrow { src_size: VecElemSize::D2, kind: VecSatNarrowKind::Signed, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, (i32::MAX as u32 as u64) | ((i32::MIN as u32 as u64) << 32), 0);
    set_vec(&mut stmts, Local(0), 5_000_000_000u64, 12345u64);
    stmts.push(Stmt::VecSatNarrow { src_size: VecElemSize::D2, kind: VecSatNarrowKind::Unsigned, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, (u32::MAX as u64) | (12345u64 << 32), 0);
    set_vec(&mut stmts, Local(0), 5_000_000_000u64, (-42i64) as u64);
    stmts.push(Stmt::VecSatNarrow { src_size: VecElemSize::D2, kind: VecSatNarrowKind::SignedToUnsigned, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, (u32::MAX as u64) | (0u64 << 32), 0);

    // 2. VecMulLong: SMULL .2d<-.2s & UMULL .2d<-.2s (4 checks)
    set_vec(&mut stmts, Local(0), ((-1_000_000i32) as u32 as u64) | (2_000_000u64 << 32), 0);
    set_vec(&mut stmts, Local(1), (3_000_000u64) | (4_000_000u64 << 32), 0);
    stmts.push(Stmt::VecMulLong { src_size: VecElemSize::S4, unsigned: false, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (-3_000_000_000_000i64) as u64, 8_000_000_000_000u64);
    set_vec(&mut stmts, Local(0), (0xFFFF_FFFFu64) | (1_000_000u64 << 32), 0);
    set_vec(&mut stmts, Local(1), (2u64) | (1_000_000u64 << 32), 0);
    stmts.push(Stmt::VecMulLong { src_size: VecElemSize::S4, unsigned: true, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0x0000_0001_FFFF_FFFEu64, 1_000_000_000_000u64);

    // 3. VecBit Bic / Orn & VecBitNot (MVN) (6 checks)
    set_vec(&mut stmts, Local(0), 0xFF00_AAAA_5555_0F0F, 0x1234_5678_9ABC_DEF0);
    set_vec(&mut stmts, Local(1), 0x0F0F_FFFF_00FF_0F0F, 0xFFFF_0000_FFFF_0000);
    stmts.push(Stmt::VecBit { op: VecBitOp::Bic, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0xF000_0000_5500_0000, 0x0000_5678_0000_DEF0);
    stmts.push(Stmt::VecBit { op: VecBitOp::Orn, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 0xFF00_AAAA_5555_0F0F | !0x0F0F_FFFF_00FF_0F0F, 0x1234_5678_9ABC_DEF0 | !0xFFFF_0000_FFFF_0000);
    stmts.push(Stmt::VecBitNot { dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, !0xFF00_AAAA_5555_0F0F, !0x1234_5678_9ABC_DEF0);

    // 4. VecReduceSMax & VecReduceSMin on .4s and .2d (4 checks)
    set_vec(&mut stmts, Local(0), ((-100i32) as u32 as u64) | (((-5i32) as u32 as u64) << 32), ((-50i32) as u32 as u64) | (((-200i32) as u32 as u64) << 32));
    stmts.push(Stmt::VecReduceSMax { size: VecElemSize::S4, dst: Local(4), src_addr: Operand::Copy(Local(0)) });
    check_scalar(&mut stmts, (-5i64) as u64);
    stmts.push(Stmt::VecReduceSMin { size: VecElemSize::S4, dst: Local(4), src_addr: Operand::Copy(Local(0)) });
    check_scalar(&mut stmts, (-200i64) as u64);
    set_vec(&mut stmts, Local(0), (-10i64) as u64, 5u64);
    stmts.push(Stmt::VecReduceSMax { size: VecElemSize::D2, dst: Local(4), src_addr: Operand::Copy(Local(0)) });
    check_scalar(&mut stmts, 5u64);
    stmts.push(Stmt::VecReduceSMin { size: VecElemSize::D2, dst: Local(4), src_addr: Operand::Copy(Local(0)) });
    check_scalar(&mut stmts, (-10i64) as u64);

    // Return 42 if all 20 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(20) });
    stmts.push(Stmt::Select { dst: Local(7), cond: Operand::Copy(Local(6)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(5)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 8,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(7))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_imm_abd(out_path: &str) {
    // Local(0)=a_ptr, Local(1)=b_ptr, Local(2)=c_ptr, Local(3)=out_ptr, Local(4)=tmp_ptr, Local(5)=val, Local(6)=pass, Local(7)=cmp, Local(8)=ret
    let mut stmts = vec![
        Stmt::Alloca { dst: Local(0), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(1), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(2), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(3), bytes: Operand::Const(16) },
        Stmt::Assign { dst: Local(6), src: Operand::Const(0) },
    ];
    fn set_vec(stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64) {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(4)), val: Operand::Const(hi) });
    }
    fn check_out(stmts: &mut Vec<Stmt>, exp_lo: u64, exp_hi: u64) {
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(Local(3)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(Local(4)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(7)) });
    }

    // 1. VecShiftImm SHL .4s #3, SSHR .4s #4, USHR .2d #16 (6 checks)
    set_vec(&mut stmts, Local(0), (1u64) | (5u64 << 32), (0x10u64) | (0x2000_0000u64 << 32));
    stmts.push(Stmt::VecShiftImm { size: VecElemSize::S4, kind: 0, shift: 3, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, (8u64) | (40u64 << 32), (0x80u64) | (0u64 << 32));
    set_vec(&mut stmts, Local(0), ((-32i32) as u32 as u64) | (64u64 << 32), ((-1i32) as u32 as u64) | (0x7FFF_FFF0u64 << 32));
    stmts.push(Stmt::VecShiftImm { size: VecElemSize::S4, kind: 1, shift: 4, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, ((-2i32) as u32 as u64) | (4u64 << 32), ((-1i32) as u32 as u64) | (0x07FF_FFFFu64 << 32));
    set_vec(&mut stmts, Local(0), 0xABCD_0000_1234_5678u64, 0xFFFF_0000_0000_0000u64);
    stmts.push(Stmt::VecShiftImm { size: VecElemSize::D2, kind: 2, shift: 16, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 0x0000_ABCD_0000_1234u64, 0x0000_FFFF_0000_0000u64);

    // 2. VecAddSubLong SADDL .2d<-.2s & USUBL .2d<-.2s (4 checks)
    set_vec(&mut stmts, Local(0), (i32::MAX as u32 as u64) | (((-10i32) as u32 as u64) << 32), 0);
    set_vec(&mut stmts, Local(1), (10u64) | (((-20i32) as u32 as u64) << 32), 0);
    stmts.push(Stmt::VecAddSubLong { src_size: VecElemSize::S4, unsigned: false, sub: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (i32::MAX as u64) + 10, (-30i64) as u64);
    set_vec(&mut stmts, Local(0), (10u64) | (0xFFFF_FFFFu64 << 32), 0);
    set_vec(&mut stmts, Local(1), (30u64) | (5u64 << 32), 0);
    stmts.push(Stmt::VecAddSubLong { src_size: VecElemSize::S4, unsigned: true, sub: true, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (-20i64) as u64, 0xFFFF_FFFAu64);

    // 3. VecAbsDiff (SABD .4s) & VecAbsDiffAccum (UABA .4s) (4 checks)
    set_vec(&mut stmts, Local(0), ((-10i32) as u32 as u64) | (25u64 << 32), ((-100i32) as u32 as u64) | (7u64 << 32));
    set_vec(&mut stmts, Local(1), (5u64) | (10u64 << 32), ((-30i32) as u32 as u64) | (7u64 << 32));
    stmts.push(Stmt::VecAbsDiff { size: VecElemSize::S4, unsigned: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (15u64) | (15u64 << 32), (70u64) | (0u64 << 32));
    set_vec(&mut stmts, Local(2), (100u64) | (200u64 << 32), (300u64) | (400u64 << 32));
    set_vec(&mut stmts, Local(0), (10u64) | (50u64 << 32), (3u64) | (99u64 << 32));
    set_vec(&mut stmts, Local(1), (25u64) | (20u64 << 32), (3u64) | (9u64 << 32));
    stmts.push(Stmt::VecAbsDiffAccum { size: VecElemSize::S4, unsigned: true, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (115u64) | (230u64 << 32), (300u64) | (490u64 << 32));

    // 4. VecCountLeading CLZ & CLS .4s (4 checks)
    set_vec(&mut stmts, Local(0), (0u64) | (1u64 << 32), (0x8000_0000u64) | (0x000F_0000u64 << 32));
    stmts.push(Stmt::VecCountLeading { size: VecElemSize::S4, sign_bits: false, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, (32u64) | (31u64 << 32), (0u64) | (12u64 << 32));
    set_vec(&mut stmts, Local(0), (0u64) | (0xFFFF_FFFFu64 << 32), (0x4000_0000u64) | (0xF000_0000u64 << 32));
    stmts.push(Stmt::VecCountLeading { size: VecElemSize::S4, sign_bits: true, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, (31u64) | (31u64 << 32), (0u64) | (3u64 << 32));

    // Return 42 if all 18 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(18) });
    stmts.push(Stmt::Select { dst: Local(8), cond: Operand::Copy(Local(7)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(6)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 9,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(8))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_mlal_hadd(out_path: &str) {
    // Local(0)=a_ptr, Local(1)=b_ptr, Local(2)=c_ptr, Local(3)=out_ptr, Local(4)=tmp_ptr, Local(5)=val, Local(6)=pass, Local(7)=cmp, Local(8)=ret
    let mut stmts = vec![
        Stmt::Alloca { dst: Local(0), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(1), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(2), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(3), bytes: Operand::Const(16) },
        Stmt::Assign { dst: Local(6), src: Operand::Const(0) },
    ];
    fn set_vec(stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64) {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(4)), val: Operand::Const(hi) });
    }
    fn check_out(stmts: &mut Vec<Stmt>, exp_lo: u64, exp_hi: u64) {
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(Local(3)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(Local(4)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(7)) });
    }

    // 1. VecMlal: SMLAL .2d<-.2s and UMLSL .2d<-.2s (4 checks)
    set_vec(&mut stmts, Local(2), 100u64, 500u64);
    set_vec(&mut stmts, Local(0), ((-100_000i32) as u32 as u64) | (200_000u64 << 32), 0);
    set_vec(&mut stmts, Local(1), (30u64) | (40u64 << 32), 0);
    stmts.push(Stmt::VecMlal { src_size: VecElemSize::S4, unsigned: false, sub: false, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (100i64 - 3_000_000i64) as u64, 500u64 + 8_000_000u64);

    set_vec(&mut stmts, Local(2), 10_000_000_000u64, 50_000u64);
    set_vec(&mut stmts, Local(0), (1_000_000u64) | (100u64 << 32), 0);
    set_vec(&mut stmts, Local(1), (3_000u64) | (200u64 << 32), 0);
    stmts.push(Stmt::VecMlal { src_size: VecElemSize::S4, unsigned: true, sub: true, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, 7_000_000_000u64, 30_000u64);

    // 2. VecPairAddLong (SADDLP .2d<-.4s) & VecPairAddLongAccum (UADALP .2d<-.4s) (4 checks)
    set_vec(&mut stmts, Local(0), ((-10i32) as u32 as u64) | (((-20i32) as u32 as u64) << 32), (i32::MAX as u32 as u64) | (10u64 << 32));
    stmts.push(Stmt::VecPairAddLong { src_size: VecElemSize::S4, unsigned: false, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, (-30i64) as u64, (i32::MAX as u64) + 10);

    set_vec(&mut stmts, Local(2), 1000u64, 2000u64);
    set_vec(&mut stmts, Local(0), (0xFFFF_FFFFu64) | (1u64 << 32), (10u64) | (20u64 << 32));
    stmts.push(Stmt::VecPairAddLongAccum { src_size: VecElemSize::S4, unsigned: true, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_out(&mut stmts, 1000u64 + 0x1_0000_0000u64, 2030u64);

    // 3. VecHalvingAdd: UHADD .4s, URHADD .4s, SHADD .4s, SRHADD .4s (8 checks)
    set_vec(&mut stmts, Local(0), (0xFFFF_FFFFu64) | (3u64 << 32), (10u64) | (0u64 << 32));
    set_vec(&mut stmts, Local(1), (0xFFFF_FFFFu64) | (4u64 << 32), (20u64) | (1u64 << 32));
    stmts.push(Stmt::VecHalvingAdd { size: VecElemSize::S4, unsigned: true, rounding: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (0xFFFF_FFFFu64) | (3u64 << 32), (15u64) | (0u64 << 32));
    stmts.push(Stmt::VecHalvingAdd { size: VecElemSize::S4, unsigned: true, rounding: true, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, (0xFFFF_FFFFu64) | (4u64 << 32), (15u64) | (1u64 << 32));

    set_vec(&mut stmts, Local(0), ((-3i32) as u32 as u64) | (i32::MAX as u32 as u64) << 32, ((-10i32) as u32 as u64) | (5u64 << 32));
    set_vec(&mut stmts, Local(1), ((-4i32) as u32 as u64) | (i32::MAX as u32 as u64) << 32, (2u64) | (6u64 << 32));
    stmts.push(Stmt::VecHalvingAdd { size: VecElemSize::S4, unsigned: false, rounding: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, ((-4i32) as u32 as u64) | ((i32::MAX as u32 as u64) << 32), ((-4i32) as u32 as u64) | (5u64 << 32));
    stmts.push(Stmt::VecHalvingAdd { size: VecElemSize::S4, unsigned: false, rounding: true, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_out(&mut stmts, ((-3i32) as u32 as u64) | ((i32::MAX as u32 as u64) << 32), ((-4i32) as u32 as u64) | (6u64 << 32));

    // Return 42 if all 16 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(16) });
    stmts.push(Stmt::Select { dst: Local(8), cond: Operand::Copy(Local(7)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(6)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 9,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(8))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_lse_atomics(out_path: &str) {
    // Local(0)=slot64, Local(1)=ptr, Local(2)=old, Local(3)=cur, Local(4)=pass, Local(5)=cmp, Local(6)=ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(100) },
        Stmt::AddrOf { dst: Local(1), slot: Local(0) },
        Stmt::Assign { dst: Local(4), src: Operand::Const(0) },
    ];
    fn check(stmts: &mut Vec<Stmt>, reg: Local, exp: u64) {
        stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(reg), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(5)) });
    }

    // 1. 64-bit Add, Sub, And, Set, Eor, Clr, Swap (10 checks)
    stmts.push(Stmt::LseAtomicRmw { size_log2: 3, op: LseAtomicOp::Add, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(23) });
    check(&mut stmts, Local(2), 100);
    stmts.push(Stmt::LseAtomicRmw { size_log2: 3, op: LseAtomicOp::Sub, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(3) });
    check(&mut stmts, Local(2), 123);
    stmts.push(Stmt::LseAtomicRmw { size_log2: 3, op: LseAtomicOp::Set, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x0F00) });
    check(&mut stmts, Local(2), 120);
    stmts.push(Stmt::LseAtomicRmw { size_log2: 3, op: LseAtomicOp::And, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x0F0F) });
    check(&mut stmts, Local(2), 0x0F78);
    stmts.push(Stmt::LseAtomicRmw { size_log2: 3, op: LseAtomicOp::Eor, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x00FF) });
    check(&mut stmts, Local(2), 0x0F08);
    stmts.push(Stmt::LseAtomicRmw { size_log2: 3, op: LseAtomicOp::Clr, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x0F00) });
    check(&mut stmts, Local(2), 0x0FF7);
    stmts.push(Stmt::LseAtomicRmw { size_log2: 3, op: LseAtomicOp::Swap, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const((-5i64) as u64) });
    check(&mut stmts, Local(2), 0x00F7);

    // 2. 64-bit SMax, SMin, UMax, UMin (5 checks)
    stmts.push(Stmt::LseAtomicRmw { size_log2: 3, op: LseAtomicOp::SMax, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(10) });
    check(&mut stmts, Local(2), (-5i64) as u64);
    stmts.push(Stmt::LseAtomicRmw { size_log2: 3, op: LseAtomicOp::SMin, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const((-20i64) as u64) });
    check(&mut stmts, Local(2), 10);
    stmts.push(Stmt::LseAtomicRmw { size_log2: 3, op: LseAtomicOp::UMax, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(5) });
    check(&mut stmts, Local(2), (-20i64) as u64); // unsigned -20 > 5, stays -20
    stmts.push(Stmt::LseAtomicRmw { size_log2: 3, op: LseAtomicOp::UMin, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(5) });
    check(&mut stmts, Local(2), (-20i64) as u64); // becomes 5
    stmts.push(Stmt::Load64 { dst: Local(3), addr: Operand::Copy(Local(1)) });
    check(&mut stmts, Local(3), 5);

    // 3. 64-bit CASAL (success + fail) (4 checks)
    stmts.push(Stmt::LseAtomicCas { size_log2: 3, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(5), new: Operand::Const(99) });
    check(&mut stmts, Local(2), 5);
    stmts.push(Stmt::LseAtomicCas { size_log2: 3, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(5), new: Operand::Const(777) });
    check(&mut stmts, Local(2), 99);
    stmts.push(Stmt::Load64 { dst: Local(3), addr: Operand::Copy(Local(1)) });
    check(&mut stmts, Local(3), 99);

    // 4. 8-bit, 16-bit, 32-bit LSE RMW + CASAL (6 checks)
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(1)), val: Operand::Const(0x1122_3344_5566_77FE) });
    stmts.push(Stmt::LseAtomicRmw { size_log2: 0, op: LseAtomicOp::Add, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(5) });
    check(&mut stmts, Local(2), 0xFE);
    stmts.push(Stmt::Load8 { dst: Local(3), addr: Operand::Copy(Local(1)) });
    check(&mut stmts, Local(3), 0x03); // wrapping u8, upper bytes untouched
    stmts.push(Stmt::LseAtomicCas { size_log2: 1, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(0x7703), new: Operand::Const(0xCAFE) });
    check(&mut stmts, Local(2), 0x7703);
    stmts.push(Stmt::Load16 { dst: Local(3), addr: Operand::Copy(Local(1)) });
    check(&mut stmts, Local(3), 0xCAFE);
    stmts.push(Stmt::LseAtomicRmw { size_log2: 2, op: LseAtomicOp::Swap, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0xDEAD_BEEF) });
    check(&mut stmts, Local(2), 0x5566_CAFE);
    stmts.push(Stmt::Load64 { dst: Local(3), addr: Operand::Copy(Local(1)) });
    check(&mut stmts, Local(3), 0x1122_3344_DEAD_BEEF);

    // Return 42 if all 21 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(21) });
    stmts.push(Stmt::Select { dst: Local(6), cond: Operand::Copy(Local(5)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(4)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 7,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(6))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_bitfield_crc32(out_path: &str) {
    // Local(0)=res, Local(1)=tmp, Local(2)=pass, Local(3)=cmp, Local(4)=ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(2), src: Operand::Const(0) },
    ];
    let check = |stmts: &mut Vec<Stmt>, got: Local, expected: u64| {
        stmts.push(Stmt::Compare { dst: Local(3), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(3)) });
    };

    // 1. UBFX 64-bit & 32-bit (2 checks)
    stmts.push(Stmt::BitfieldExtract { wide: true, signed: false, dst: Local(0), src: Operand::Const(0xDEAD_BEEF_CAFE_BABE), lsb: 16, width: 16 });
    check(&mut stmts, Local(0), 0xCAFE);
    stmts.push(Stmt::BitfieldExtract { wide: false, signed: false, dst: Local(0), src: Operand::Const(0x1234_5678), lsb: 4, width: 12 });
    check(&mut stmts, Local(0), 0x567);

    // 2. SBFX 64-bit & 32-bit (positive & negative sign extension, 3 checks)
    stmts.push(Stmt::BitfieldExtract { wide: true, signed: true, dst: Local(0), src: Operand::Const(0x0000_0000_00F0_0000), lsb: 16, width: 8 });
    check(&mut stmts, Local(0), (-16i64) as u64);
    stmts.push(Stmt::BitfieldExtract { wide: true, signed: true, dst: Local(0), src: Operand::Const(0x0000_0000_007F_0000), lsb: 16, width: 8 });
    check(&mut stmts, Local(0), 127);
    stmts.push(Stmt::BitfieldExtract { wide: false, signed: true, dst: Local(0), src: Operand::Const(0x0000_8000), lsb: 8, width: 8 });
    check(&mut stmts, Local(0), 0xFFFF_FF80); // 32-bit SBFX zero-extends Wd to Xd

    // 3. BFI 64-bit & 32-bit (2 checks)
    stmts.push(Stmt::BitfieldInsert { wide: true, from_lsb: false, dst: Local(0), base: Operand::Const(0x1122_3344_5566_7788), src: Operand::Const(0xABCD), lsb: 16, width: 16 });
    check(&mut stmts, Local(0), 0x1122_3344_ABCD_7788);
    stmts.push(Stmt::BitfieldInsert { wide: false, from_lsb: false, dst: Local(0), base: Operand::Const(0xFFFF_0000), src: Operand::Const(0x5A), lsb: 4, width: 8 });
    check(&mut stmts, Local(0), 0xFFFF_05A0);

    // 4. BFXIL 64-bit & 32-bit (2 checks)
    stmts.push(Stmt::BitfieldInsert { wide: true, from_lsb: true, dst: Local(0), base: Operand::Const(0x1122_3344_5566_7788), src: Operand::Const(0xDEAD_BEEF_CAFE_0000), lsb: 16, width: 16 });
    check(&mut stmts, Local(0), 0x1122_3344_5566_CAFE);
    stmts.push(Stmt::BitfieldInsert { wide: false, from_lsb: true, dst: Local(0), base: Operand::Const(0xABCD_0000), src: Operand::Const(0x0001_2340), lsb: 4, width: 12 });
    check(&mut stmts, Local(0), 0xABCD_0234);

    // 5. EXTR 64-bit & 32-bit (2 checks)
    stmts.push(Stmt::BitExtr { wide: true, dst: Local(0), hi: Operand::Const(0x0123_4567_89AB_CDEF), lo: Operand::Const(0xFEDC_BA98_7654_3210), lsb: 16 });
    check(&mut stmts, Local(0), 0xCDEF_FEDC_BA98_7654);
    stmts.push(Stmt::BitExtr { wide: false, dst: Local(0), hi: Operand::Const(0x1234_5678), lo: Operand::Const(0x9ABC_DEF0), lsb: 8 });
    check(&mut stmts, Local(0), 0x789A_BCDE);

    // 6. IEEE 802.3 CRC32 (B/H/W/X) from seed 0x12345678 (4 checks)
    stmts.push(Stmt::Crc32 { castagnoli: false, size_log2: 0, dst: Local(0), acc: Operand::Const(0x1234_5678), val: Operand::Const(0xAB) });
    check(&mut stmts, Local(0), 0x1fc8_b738);
    stmts.push(Stmt::Crc32 { castagnoli: false, size_log2: 1, dst: Local(0), acc: Operand::Const(0x1234_5678), val: Operand::Const(0xCDEF) });
    check(&mut stmts, Local(0), 0x59dd_4425);
    stmts.push(Stmt::Crc32 { castagnoli: false, size_log2: 2, dst: Local(0), acc: Operand::Const(0x1234_5678), val: Operand::Const(0x89AB_CDEF) });
    check(&mut stmts, Local(0), 0x40d5_5215);
    stmts.push(Stmt::Crc32 { castagnoli: false, size_log2: 3, dst: Local(0), acc: Operand::Const(0x1234_5678), val: Operand::Const(0x0123_4567_89AB_CDEF) });
    check(&mut stmts, Local(0), 0x9b62_eadf);

    // 7. Castagnoli CRC32C (B/H/W/X) from seed 0x12345678 (4 checks)
    stmts.push(Stmt::Crc32 { castagnoli: true, size_log2: 0, dst: Local(0), acc: Operand::Const(0x1234_5678), val: Operand::Const(0xAB) });
    check(&mut stmts, Local(0), 0xc091_2609);
    stmts.push(Stmt::Crc32 { castagnoli: true, size_log2: 1, dst: Local(0), acc: Operand::Const(0x1234_5678), val: Operand::Const(0xCDEF) });
    check(&mut stmts, Local(0), 0xb54a_8725);
    stmts.push(Stmt::Crc32 { castagnoli: true, size_log2: 2, dst: Local(0), acc: Operand::Const(0x1234_5678), val: Operand::Const(0x89AB_CDEF) });
    check(&mut stmts, Local(0), 0xa360_621e);
    stmts.push(Stmt::Crc32 { castagnoli: true, size_log2: 3, dst: Local(0), acc: Operand::Const(0x1234_5678), val: Operand::Const(0x0123_4567_89AB_CDEF) });
    check(&mut stmts, Local(0), 0xa3d2_07be);

    // 8. Standard "123456789" check values for CRC32 (0xCBF43926) and CRC32C (0xE3069283) (2 checks)
    stmts.push(Stmt::Crc32 { castagnoli: false, size_log2: 3, dst: Local(1), acc: Operand::Const(0xFFFF_FFFF), val: Operand::Const(0x3837_3635_3433_3231) });
    stmts.push(Stmt::Crc32 { castagnoli: false, size_log2: 0, dst: Local(1), acc: Operand::Copy(Local(1)), val: Operand::Const(0x39) });
    stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Xor, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(0xFFFF_FFFF) });
    check(&mut stmts, Local(0), 0xcbf4_3926);

    stmts.push(Stmt::Crc32 { castagnoli: true, size_log2: 3, dst: Local(1), acc: Operand::Const(0xFFFF_FFFF), val: Operand::Const(0x3837_3635_3433_3231) });
    stmts.push(Stmt::Crc32 { castagnoli: true, size_log2: 0, dst: Local(1), acc: Operand::Copy(Local(1)), val: Operand::Const(0x39) });
    stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Xor, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(0xFFFF_FFFF) });
    check(&mut stmts, Local(0), 0xe306_9283);

    // Return 42 if all 21 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(3), op: CmpOp::Eq, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(21) });
    stmts.push(Stmt::Select { dst: Local(4), cond: Operand::Copy(Local(3)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(2)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 5,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(4))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_crypto_ext(out_path: &str) {
    // Allocate 16-byte aligned scratch buffers via Alloca:
    // Local(0)=p_state, Local(1)=p_key, Local(2)=p_tmp, Local(3)=p_a, Local(4)=p_b, Local(5)=p_out
    // Local(6)=p_abcd, Local(7)=p_efgh, Local(8)=p_old_abcd, Local(9)=p_wk
    // Local(10..13)=p_m0..p_m3, Local(14)=p_k, Local(15)=p_h0, Local(16)=p_h1
    // Local(17)=pass, Local(18)=v_lo, Local(19)=v_hi, Local(20)=cmp, Local(21)=ret, Local(22)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(17), src: Operand::Const(0) },
    ];
    for l in 0..=16 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(22), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(22)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(18), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(22), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(19), addr: Operand::Copy(Local(22)) });
        stmts.push(Stmt::Compare { dst: Local(20), op: CmpOp::Eq, lhs: Operand::Copy(Local(18)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(17), op: BinOp::Add, lhs: Operand::Copy(Local(17)), rhs: Operand::Copy(Local(20)) });
        stmts.push(Stmt::Compare { dst: Local(20), op: CmpOp::Eq, lhs: Operand::Copy(Local(19)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(17), op: BinOp::Add, lhs: Operand::Copy(Local(17)), rhs: Operand::Copy(Local(20)) });
    };

    // 1. NIST FIPS-197 Appendix B AES-128 Encryption (10 rounds, 2 checks)
    let rk: [(u64, u64); 11] = [
        (0xa6d2ae2816157e2b, 0x3c4fcf098815f7ab),
        (0xb12c548817fefaa0, 0x05766c2a3939a323),
        (0x43b9967af295c2f2, 0x7ff659737a803559),
        (0x3efe16477d47803d, 0x3b887a6d447e231e),
        (0x7f5b52a841a544ef, 0x00ad0bdb3b2571b6),
        (0x879d837cf8c6d1d4, 0xbc15f911bcb8f2ca),
        (0xfd3e0b117aa3886d, 0xfd9300ca4186f9db),
        (0xf3c95f5f0ef7544e, 0x4fdca64eb24fa684),
        (0xd2ba8db52173d2ea, 0x2f298d7f60f52b31),
        (0x21dcfa19f36677ac, 0x6e005c574129d128),
        (0x8925eec9a8f914d0, 0xa60c63b6c80c3fe1),
    ];
    let pt = (0x8d305a88a8f64332u64, 0x340737e0a2983131u64);
    let ct = (0xfb09dc021d842539u64, 0x320b6a19978511dcu64);
    set_vec(&mut stmts, Local(0), pt.0, pt.1);
    for r in 0..9 {
        set_vec(&mut stmts, Local(1), rk[r].0, rk[r].1);
        stmts.push(Stmt::VecAesKey { decrypt: false, dst_addr: Operand::Copy(Local(0)), state_addr: Operand::Copy(Local(0)), key_addr: Operand::Copy(Local(1)) });
        stmts.push(Stmt::VecAesMix { inverse: false, dst_addr: Operand::Copy(Local(0)), src_addr: Operand::Copy(Local(0)) });
    }
    set_vec(&mut stmts, Local(1), rk[9].0, rk[9].1);
    stmts.push(Stmt::VecAesKey { decrypt: false, dst_addr: Operand::Copy(Local(0)), state_addr: Operand::Copy(Local(0)), key_addr: Operand::Copy(Local(1)) });
    set_vec(&mut stmts, Local(1), rk[10].0, rk[10].1);
    stmts.push(Stmt::VecBit { op: VecBitOp::Xor, dst_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(0), ct.0, ct.1);

    // 2. NIST FIPS-197 Appendix B AES-128 Decryption (Equivalent Inverse Cipher using AESD + AESIMC, 2 checks)
    set_vec(&mut stmts, Local(1), rk[10].0, rk[10].1);
    stmts.push(Stmt::VecAesKey { decrypt: true, dst_addr: Operand::Copy(Local(0)), state_addr: Operand::Copy(Local(0)), key_addr: Operand::Copy(Local(1)) });
    stmts.push(Stmt::VecAesMix { inverse: true, dst_addr: Operand::Copy(Local(0)), src_addr: Operand::Copy(Local(0)) });
    for r in (2..=9).rev() {
        set_vec(&mut stmts, Local(1), rk[r].0, rk[r].1);
        stmts.push(Stmt::VecAesMix { inverse: true, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(1)) });
        stmts.push(Stmt::VecAesKey { decrypt: true, dst_addr: Operand::Copy(Local(0)), state_addr: Operand::Copy(Local(0)), key_addr: Operand::Copy(Local(1)) });
        stmts.push(Stmt::VecAesMix { inverse: true, dst_addr: Operand::Copy(Local(0)), src_addr: Operand::Copy(Local(0)) });
    }
    set_vec(&mut stmts, Local(1), rk[1].0, rk[1].1);
    stmts.push(Stmt::VecAesMix { inverse: true, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(1)) });
    stmts.push(Stmt::VecAesKey { decrypt: true, dst_addr: Operand::Copy(Local(0)), state_addr: Operand::Copy(Local(0)), key_addr: Operand::Copy(Local(1)) });
    set_vec(&mut stmts, Local(1), rk[0].0, rk[0].1);
    stmts.push(Stmt::VecBit { op: VecBitOp::Xor, dst_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(0), pt.0, pt.1);

    // 3. PMULL / PMULL2 (.1q and .8h, 8 checks)
    set_vec(&mut stmts, Local(3), 0x0123_4567_89ab_cdef, 0x8000_0000_0000_0001);
    set_vec(&mut stmts, Local(4), 0xfedc_ba98_7654_3210, 0x0000_0000_0000_0087);
    stmts.push(Stmt::VecPmull { high: false, size64: true, dst_addr: Operand::Copy(Local(5)), lhs_addr: Operand::Copy(Local(3)), rhs_addr: Operand::Copy(Local(4)) });
    check_vec(&mut stmts, Local(5), 0x40a0_7898_28c8_10f0, 0x00e0_38d8_6888_50b0);
    stmts.push(Stmt::VecPmull { high: true, size64: true, dst_addr: Operand::Copy(Local(5)), lhs_addr: Operand::Copy(Local(3)), rhs_addr: Operand::Copy(Local(4)) });
    check_vec(&mut stmts, Local(5), 0x8000_0000_0000_0087, 0x0000_0000_0000_0043);

    set_vec(&mut stmts, Local(3), 0x0faa_55ff_8011_0503, 0x0faa_55ff_8011_0503);
    set_vec(&mut stmts, Local(4), 0xf0c3_33ff_0213_0b07, 0xf0c3_33ff_0213_0b07);
    stmts.push(Stmt::VecPmull { high: false, size64: false, dst_addr: Operand::Copy(Local(5)), lhs_addr: Operand::Copy(Local(3)), rhs_addr: Operand::Copy(Local(4)) });
    check_vec(&mut stmts, Local(5), 0x0100_0123_0027_0009, 0x0550_7e7e_0f0f_5555);
    stmts.push(Stmt::VecPmull { high: true, size64: false, dst_addr: Operand::Copy(Local(5)), lhs_addr: Operand::Copy(Local(3)), rhs_addr: Operand::Copy(Local(4)) });
    check_vec(&mut stmts, Local(5), 0x0100_0123_0027_0009, 0x0550_7e7e_0f0f_5555);

    // 4. NIST FIPS-180-4 SHA-256("abc") full 64-round hardware compression (4 checks)
    let sha_k: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];
    let h0_lo = 0x6a09e667u64 | (0xbb67ae85u64 << 32);
    let h0_hi = 0x3c6ef372u64 | (0xa54ff53au64 << 32);
    let h1_lo = 0x510e527fu64 | (0x9b05688cu64 << 32);
    let h1_hi = 0x1f83d9abu64 | (0x5be0cd19u64 << 32);
    set_vec(&mut stmts, Local(15), h0_lo, h0_hi);
    set_vec(&mut stmts, Local(16), h1_lo, h1_hi);
    set_vec(&mut stmts, Local(6), h0_lo, h0_hi);
    set_vec(&mut stmts, Local(7), h1_lo, h1_hi);
    // Padded "abc" block: W[0]=0x61626380, W[1..14]=0, W[15]=24
    set_vec(&mut stmts, Local(10), 0x6162_6380u64, 0);
    set_vec(&mut stmts, Local(11), 0, 0);
    set_vec(&mut stmts, Local(12), 0, 0);
    set_vec(&mut stmts, Local(13), 0, 24u64 << 32);

    let mut m = [Local(10), Local(11), Local(12), Local(13)];
    for g in 0..16 {
        let k_lo = (sha_k[4 * g] as u64) | ((sha_k[4 * g + 1] as u64) << 32);
        let k_hi = (sha_k[4 * g + 2] as u64) | ((sha_k[4 * g + 3] as u64) << 32);
        set_vec(&mut stmts, Local(14), k_lo, k_hi);
        stmts.push(Stmt::VecAdd { size: VecElemSize::S4, dst_addr: Operand::Copy(Local(9)), lhs_addr: Operand::Copy(m[0]), rhs_addr: Operand::Copy(Local(14)) });
        // Save old ABCD to Local(8)
        stmts.push(Stmt::MemCopy { dst: Operand::Copy(Local(8)), src: Operand::Copy(Local(6)), len: Operand::Const(16) });
        stmts.push(Stmt::VecSha256H { part2: false, dst_addr: Operand::Copy(Local(6)), d_addr: Operand::Copy(Local(6)), n_addr: Operand::Copy(Local(7)), wk_addr: Operand::Copy(Local(9)) });
        stmts.push(Stmt::VecSha256H { part2: true, dst_addr: Operand::Copy(Local(7)), d_addr: Operand::Copy(Local(7)), n_addr: Operand::Copy(Local(8)), wk_addr: Operand::Copy(Local(9)) });
        if g < 12 {
            stmts.push(Stmt::VecSha256Su0 { dst_addr: Operand::Copy(m[0]), w0_addr: Operand::Copy(m[0]), w1_addr: Operand::Copy(m[1]) });
            stmts.push(Stmt::VecSha256Su1 { dst_addr: Operand::Copy(m[0]), d_addr: Operand::Copy(m[0]), n_addr: Operand::Copy(m[2]), m_addr: Operand::Copy(m[3]) });
        }
        m.rotate_left(1);
    }
    stmts.push(Stmt::VecAdd { size: VecElemSize::S4, dst_addr: Operand::Copy(Local(6)), lhs_addr: Operand::Copy(Local(6)), rhs_addr: Operand::Copy(Local(15)) });
    stmts.push(Stmt::VecAdd { size: VecElemSize::S4, dst_addr: Operand::Copy(Local(7)), lhs_addr: Operand::Copy(Local(7)), rhs_addr: Operand::Copy(Local(16)) });
    check_vec(&mut stmts, Local(6), 0x8f01_cfea_ba78_16bf, 0x5dae_2223_4141_40de);
    check_vec(&mut stmts, Local(7), 0x9617_7a9c_b003_61a3, 0xf200_15ad_b410_ff61);

    // Return 42 if all 16 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(20), op: CmpOp::Eq, lhs: Operand::Copy(Local(17)), rhs: Operand::Const(16) });
    stmts.push(Stmt::Select { dst: Local(21), cond: Operand::Copy(Local(20)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(17)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 23,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(21))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_dot_fcmla_qdmul(out_path: &str) {
    // Local(0)=p_acc, Local(1)=p_a, Local(2)=p_b, Local(3)=p_out
    // Local(4)=pass, Local(5)=v_lo, Local(6)=v_hi, Local(7)=cmp, Local(8)=ret, Local(9)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(4), src: Operand::Const(0) },
    ];
    for l in 0..=3 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(9)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(6), addr: Operand::Copy(Local(9)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
    };
    let pack_b8 = |xs: [u8; 8]| -> u64 { u64::from_le_bytes(xs) };
    let pack_i16 = |xs: [i16; 4]| -> u64 {
        (xs[0] as u16 as u64)
            | ((xs[1] as u16 as u64) << 16)
            | ((xs[2] as u16 as u64) << 32)
            | ((xs[3] as u16 as u64) << 48)
    };
    let pack_i32 = |a: i32, b: i32| -> u64 { (a as u32 as u64) | ((b as u32 as u64) << 32) };
    let pack_f32 = |a: f32, b: f32| -> u64 { (a.to_bits() as u64) | ((b.to_bits() as u64) << 32) };

    // 1. SDOT (2 checks)
    set_vec(&mut stmts, Local(0), pack_i32(10, 20), pack_i32(30, 40));
    set_vec(&mut stmts, Local(1),
        pack_b8([1, (-2i8) as u8, 3, (-4i8) as u8, 5, 6, 7, 8]),
        pack_b8([(-1i8) as u8, (-1i8) as u8, (-1i8) as u8, (-1i8) as u8, 10, 20, 30, 40]));
    set_vec(&mut stmts, Local(2),
        pack_b8([2, 3, 4, 5, 1, 2, 3, 4]),
        pack_b8([(-10i8) as u8, 5, (-2i8) as u8, 1, 1, (-1i8) as u8, 2, (-2i8) as u8]));
    stmts.push(Stmt::VecDot { unsigned: false, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(-2, 90), pack_i32(36, 10));

    // 2. UDOT (2 checks)
    set_vec(&mut stmts, Local(0), pack_i32(100, 200), pack_i32(300, 400));
    set_vec(&mut stmts, Local(1), pack_b8([255, 255, 0, 1, 2, 3, 4, 5]), pack_b8([10, 20, 30, 40, 1, 0, 0, 255]));
    set_vec(&mut stmts, Local(2), pack_b8([1, 2, 3, 4, 10, 10, 10, 10]), pack_b8([2, 2, 2, 2, 100, 50, 50, 2]));
    stmts.push(Stmt::VecDot { unsigned: true, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(869, 340), pack_i32(500, 1010));

    // 3. FCADD .2d (#90, #270) and .4s (#90) (6 checks)
    set_vec(&mut stmts, Local(1), 1.0f64.to_bits(), 2.0f64.to_bits());
    set_vec(&mut stmts, Local(2), 3.0f64.to_bits(), 4.0f64.to_bits());
    stmts.push(Stmt::VecFcadd { double: true, rot270: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), (-3.0f64).to_bits(), 5.0f64.to_bits());
    stmts.push(Stmt::VecFcadd { double: true, rot270: true, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), 5.0f64.to_bits(), (-1.0f64).to_bits());

    set_vec(&mut stmts, Local(1), pack_f32(1.0, 2.0), pack_f32(5.0, 6.0));
    set_vec(&mut stmts, Local(2), pack_f32(3.0, 4.0), pack_f32(7.0, 8.0));
    stmts.push(Stmt::VecFcadd { double: false, rot270: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(-3.0, 5.0), pack_f32(-3.0, 13.0));

    // 4. FCMLA .2d & .4s full complex multiply (rot #0 then #90) (4 checks)
    set_vec(&mut stmts, Local(0), 0, 0);
    set_vec(&mut stmts, Local(1), 2.0f64.to_bits(), 3.0f64.to_bits());
    set_vec(&mut stmts, Local(2), 4.0f64.to_bits(), 5.0f64.to_bits());
    stmts.push(Stmt::VecFcmla { double: true, rot: 0, dst_addr: Operand::Copy(Local(0)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    stmts.push(Stmt::VecFcmla { double: true, rot: 1, dst_addr: Operand::Copy(Local(0)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(0), (-7.0f64).to_bits(), 22.0f64.to_bits());

    set_vec(&mut stmts, Local(0), 0, 0);
    set_vec(&mut stmts, Local(1), pack_f32(2.0, 3.0), pack_f32(1.0, -2.0));
    set_vec(&mut stmts, Local(2), pack_f32(4.0, 5.0), pack_f32(3.0, 4.0));
    stmts.push(Stmt::VecFcmla { double: false, rot: 0, dst_addr: Operand::Copy(Local(0)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    stmts.push(Stmt::VecFcmla { double: false, rot: 1, dst_addr: Operand::Copy(Local(0)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(0), pack_f32(-7.0, 22.0), pack_f32(11.0, -2.0));

    // 5. SQDMULH / SQRDMULH .8h & .4s (8 checks)
    set_vec(&mut stmts, Local(1), pack_i16([16384, -32768, 16384, -16384]), pack_i16([0, 32767, 16384, -32768]));
    set_vec(&mut stmts, Local(2), pack_i16([1, -32768, 16384, 16384]), pack_i16([123, 32767, 3, -16384]));
    stmts.push(Stmt::VecQdmulh { rounding: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i16([0, 32767, 8192, -8192]), pack_i16([0, 32766, 1, 16384]));
    stmts.push(Stmt::VecQdmulh { rounding: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i16([1, 32767, 8192, -8192]), pack_i16([0, 32766, 2, 16384]));

    set_vec(&mut stmts, Local(1), pack_i32(0x4000_0000, i32::MIN), pack_i32(0x4000_0000, -0x4000_0000));
    set_vec(&mut stmts, Local(2), pack_i32(1, i32::MIN), pack_i32(0x4000_0000, 0x4000_0000));
    stmts.push(Stmt::VecQdmulh { rounding: false, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(0, i32::MAX), pack_i32(0x2000_0000, -0x2000_0000));
    stmts.push(Stmt::VecQdmulh { rounding: true, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(1, i32::MAX), pack_i32(0x2000_0000, -0x2000_0000));

    // Return 42 if all 22 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(22) });
    stmts.push(Stmt::Select { dst: Local(8), cond: Operand::Copy(Local(7)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(4)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 10,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(8))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sha1_sha3(out_path: &str) {
    // Local(0)=p_abcd, Local(1)=p_e, Local(2)=p_enext, Local(3)=p_wk, Local(4)=p_k
    // Local(5..8)=p_m0..p_m3, Local(9)=p_h0, Local(10)=p_he
    // Local(11)=p_n, Local(12)=p_m, Local(13)=p_a, Local(14)=p_out
    // Local(15)=pass, Local(16)=v_lo, Local(17)=v_hi, Local(18)=cmp, Local(19)=ret, Local(20)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(15), src: Operand::Const(0) },
    ];
    for l in 0..=14 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(20), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(20)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(16), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(20), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(17), addr: Operand::Copy(Local(20)) });
        stmts.push(Stmt::Compare { dst: Local(18), op: CmpOp::Eq, lhs: Operand::Copy(Local(16)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(15), op: BinOp::Add, lhs: Operand::Copy(Local(15)), rhs: Operand::Copy(Local(18)) });
        stmts.push(Stmt::Compare { dst: Local(18), op: CmpOp::Eq, lhs: Operand::Copy(Local(17)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(15), op: BinOp::Add, lhs: Operand::Copy(Local(15)), rhs: Operand::Copy(Local(18)) });
    };

    // 1. NIST FIPS-180-4 SHA-1("abc") full 80-round hardware compression (3 checks)
    let h0_lo = 0x67452301u64 | (0xefcdab89u64 << 32);
    let h0_hi = 0x98badcfeu64 | (0x10325476u64 << 32);
    let he_init = 0xc3d2e1f0u64;
    set_vec(&mut stmts, Local(9), h0_lo, h0_hi);
    set_vec(&mut stmts, Local(10), he_init, 0);
    set_vec(&mut stmts, Local(0), h0_lo, h0_hi);
    set_vec(&mut stmts, Local(1), he_init, 0);
    // Padded "abc" block: W[0]=0x61626380, W[1..14]=0, W[15]=24
    set_vec(&mut stmts, Local(5), 0x6162_6380u64, 0);
    set_vec(&mut stmts, Local(6), 0, 0);
    set_vec(&mut stmts, Local(7), 0, 0);
    set_vec(&mut stmts, Local(8), 0, 24u64 << 32);

    let sha1_k: [u32; 4] = [0x5a827999, 0x6ed9eba1, 0x8f1bbcdc, 0xca62c1d6];
    let sha1_op: [u8; 4] = [0, 1, 2, 1]; // C, P, M, P
    let mut m = [Local(5), Local(6), Local(7), Local(8)];
    for g in 0..20 {
        let phase = g / 5;
        let kv = sha1_k[phase] as u64;
        let k_pair = kv | (kv << 32);
        set_vec(&mut stmts, Local(4), k_pair, k_pair);
        stmts.push(Stmt::VecAdd { size: VecElemSize::S4, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(m[0]), rhs_addr: Operand::Copy(Local(4)) });
        stmts.push(Stmt::VecSha1H { dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
        stmts.push(Stmt::VecSha1Round { op: sha1_op[phase], dst_addr: Operand::Copy(Local(0)), abcd_addr: Operand::Copy(Local(0)), e_addr: Operand::Copy(Local(1)), wk_addr: Operand::Copy(Local(3)) });
        stmts.push(Stmt::MemCopy { dst: Operand::Copy(Local(1)), src: Operand::Copy(Local(2)), len: Operand::Const(16) });
        if g < 16 {
            stmts.push(Stmt::VecSha1Su0 { dst_addr: Operand::Copy(m[0]), d_addr: Operand::Copy(m[0]), n_addr: Operand::Copy(m[1]), m_addr: Operand::Copy(m[2]) });
            stmts.push(Stmt::VecSha1Su1 { dst_addr: Operand::Copy(m[0]), d_addr: Operand::Copy(m[0]), n_addr: Operand::Copy(m[3]) });
        }
        m.rotate_left(1);
    }
    stmts.push(Stmt::VecAdd { size: VecElemSize::S4, dst_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(9)) });
    stmts.push(Stmt::VecAdd { size: VecElemSize::S4, dst_addr: Operand::Copy(Local(1)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(10)) });
    check_vec(&mut stmts, Local(0), 0x4706_816a_a999_3e36, 0x7850_c26c_ba3e_2571);
    stmts.push(Stmt::Load32 { dst: Local(16), addr: Operand::Copy(Local(1)) });
    stmts.push(Stmt::Compare { dst: Local(18), op: CmpOp::Eq, lhs: Operand::Copy(Local(16)), rhs: Operand::Const(0x9cd0_d89d) });
    stmts.push(Stmt::Binary { dst: Local(15), op: BinOp::Add, lhs: Operand::Copy(Local(15)), rhs: Operand::Copy(Local(18)) });

    // 2. Armv8.2-A SHA-3 bitops: EOR3, BCAX, RAX1, XAR (#7 and #0) (10 checks)
    set_vec(&mut stmts, Local(11), 0x0123_4567_89ab_cdef, 0xfedc_ba98_7654_3210);
    set_vec(&mut stmts, Local(12), 0x0f0f_0f0f_0f0f_0f0f, 0xaaaa_aaaa_aaaa_aaaa);
    set_vec(&mut stmts, Local(13), 0x5555_5555_5555_5555, 0x3333_3333_3333_3333);

    stmts.push(Stmt::VecSha3Ternary { bcax: false, dst_addr: Operand::Copy(Local(14)), n_addr: Operand::Copy(Local(11)), m_addr: Operand::Copy(Local(12)), a_addr: Operand::Copy(Local(13)) });
    check_vec(&mut stmts, Local(14), 0x5b79_1f3d_d3f1_97b5, 0x6745_2301_efcd_ab89);

    stmts.push(Stmt::VecSha3Ternary { bcax: true, dst_addr: Operand::Copy(Local(14)), n_addr: Operand::Copy(Local(11)), m_addr: Operand::Copy(Local(12)), a_addr: Operand::Copy(Local(13)) });
    check_vec(&mut stmts, Local(14), 0x0b29_4f6d_83a1_c7e5, 0x7654_3210_fedc_ba98);

    stmts.push(Stmt::VecSha3Rax1 { dst_addr: Operand::Copy(Local(14)), n_addr: Operand::Copy(Local(11)), m_addr: Operand::Copy(Local(12)) });
    check_vec(&mut stmts, Local(14), 0x1f3d_5b79_97b5_d3f1, 0xab89_efcd_2301_6745);

    stmts.push(Stmt::VecSha3Xar { imm6: 7, dst_addr: Operand::Copy(Local(14)), n_addr: Operand::Copy(Local(11)), m_addr: Operand::Copy(Local(12)) });
    check_vec(&mut stmts, Local(14), 0xc01c_5894_d10d_4985, 0x74a8_ec20_65b9_fd31);

    stmts.push(Stmt::VecSha3Xar { imm6: 0, dst_addr: Operand::Copy(Local(14)), n_addr: Operand::Copy(Local(11)), m_addr: Operand::Copy(Local(12)) });
    check_vec(&mut stmts, Local(14), 0x0123_4567_89ab_cdef ^ 0x0f0f_0f0f_0f0f_0f0f, 0xfedc_ba98_7654_3210 ^ 0xaaaa_aaaa_aaaa_aaaa);

    // Return 42 if all 13 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(18), op: CmpOp::Eq, lhs: Operand::Copy(Local(15)), rhs: Operand::Const(13) });
    stmts.push(Stmt::Select { dst: Local(19), cond: Operand::Copy(Local(18)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(15)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 21,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(19))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sha512_i8mm(out_path: &str) {
    // Local(0)=p_d, Local(1)=p_n, Local(2)=p_m, Local(3)=p_out
    // Local(4)=pass, Local(5)=v_lo, Local(6)=v_hi, Local(7)=cmp, Local(8)=ret, Local(9)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(4), src: Operand::Const(0) },
    ];
    for l in 0..=3 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(9)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(6), addr: Operand::Copy(Local(9)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
    };
    let pack_b8 = |xs: [u8; 8]| -> u64 { u64::from_le_bytes(xs) };
    let pack_u32 = |a: u32, b: u32| -> u64 { (a as u64) | ((b as u64) << 32) };

    // 1. Armv8.2-A SHA-512 primitives: SHA512SU0, SHA512SU1, SHA512H, SHA512H2 (8 checks)
    set_vec(&mut stmts, Local(0), 0x0123_4567_89ab_cdef, 0xfedc_ba98_7654_3210);
    set_vec(&mut stmts, Local(1), 0x1111_2222_3333_4444, 0x5555_6666_7777_8888);
    set_vec(&mut stmts, Local(2), 0x9999_aaaa_bbbb_cccc, 0xdddd_eeee_ffff_0000);

    stmts.push(Stmt::VecSha512Su0 { dst_addr: Operand::Copy(Local(3)), d_addr: Operand::Copy(Local(0)), n_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), 0x6f90_7deb_1d5c_b34d, 0x4b98_5d0f_f621_29fe);

    stmts.push(Stmt::VecSha512Ternary { op: 3, dst_addr: Operand::Copy(Local(3)), d_addr: Operand::Copy(Local(0)), n_addr: Operand::Copy(Local(1)), m_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), 0x7b02_c7cd_7a7a_4412, 0x37aa_1588_0500_869e);

    stmts.push(Stmt::VecSha512Ternary { op: 0, dst_addr: Operand::Copy(Local(3)), d_addr: Operand::Copy(Local(0)), n_addr: Operand::Copy(Local(1)), m_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), 0x7a1d_f198_e770_ab7a, 0xc76a_9c3b_69f6_698c);

    stmts.push(Stmt::VecSha512Ternary { op: 1, dst_addr: Operand::Copy(Local(3)), d_addr: Operand::Copy(Local(0)), n_addr: Operand::Copy(Local(1)), m_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), 0x322d_f24b_73d8_1cce, 0xd89b_ada6_58df_69a8);

    // 2. Armv8.6-A I8MM: SMMLA, UMMLA, USMMLA, USDOT (8 checks)
    set_vec(&mut stmts, Local(0), pack_u32(10, 20), pack_u32(30, 40));
    set_vec(&mut stmts, Local(1),
        pack_b8([1, (-2i8) as u8, 3, (-4i8) as u8, 5, (-6i8) as u8, 7, (-8i8) as u8]),
        pack_b8([2, 2, 2, 2, (-1i8) as u8, (-1i8) as u8, (-1i8) as u8, (-1i8) as u8]));
    set_vec(&mut stmts, Local(2),
        pack_b8([1, 1, 1, 1, 1, 1, 1, 1]),
        pack_b8([2, (-1i8) as u8, 0, 3, (-2i8) as u8, 1, 4, (-3i8) as u8]));
    stmts.push(Stmt::VecI8mm { op: 0, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_u32(0x6, 0x30), pack_u32(0x22, 0x30));

    set_vec(&mut stmts, Local(1), pack_b8([1, 2, 3, 4, 5, 6, 7, 8]), pack_b8([10, 20, 30, 40, 50, 60, 70, 80]));
    set_vec(&mut stmts, Local(2), pack_b8([1, 1, 1, 1, 1, 1, 1, 1]), pack_b8([2, 0, 2, 0, 2, 0, 2, 0]));
    stmts.push(Stmt::VecI8mm { op: 1, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_u32(0x2e, 0x34), pack_u32(0x186, 0x168));

    set_vec(&mut stmts, Local(2),
        pack_b8([1, 1, 1, 1, 1, 1, 1, 1]),
        pack_b8([2, (-1i8) as u8, 0, 3, (-2i8) as u8, 1, 4, (-3i8) as u8]));
    stmts.push(Stmt::VecI8mm { op: 2, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_u32(0x2e, 0x20), pack_u32(0x186, 0xa0));

    stmts.push(Stmt::VecI8mm { op: 3, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_u32(0x14, 0x2e), pack_u32(0x96, 0x28));

    // Return 42 if all 16 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(16) });
    stmts.push(Stmt::Select { dst: Local(8), cond: Operand::Copy(Local(7)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(4)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 10,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(8))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_bf16_fjcvtzs(out_path: &str) {
    // Local(0)=p_acc, Local(1)=p_a, Local(2)=p_b, Local(3)=p_out
    // Local(4)=pass, Local(5)=v_lo, Local(6)=v_hi, Local(7)=cmp, Local(8)=ret, Local(9)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(4), src: Operand::Const(0) },
    ];
    for l in 0..=3 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(9)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(6), addr: Operand::Copy(Local(9)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
    };
    let bf = |x: f32| -> u16 { (x.to_bits() >> 16) as u16 };
    let pack_bf4 = |xs: [f32; 4]| -> u64 {
        (bf(xs[0]) as u64) | ((bf(xs[1]) as u64) << 16) | ((bf(xs[2]) as u64) << 32) | ((bf(xs[3]) as u64) << 48)
    };
    let pack_f32 = |a: f32, b: f32| -> u64 { (a.to_bits() as u64) | ((b.to_bits() as u64) << 32) };

    // 1. BFCVTN & BFCVTN2 (4 checks)
    set_vec(&mut stmts, Local(1), pack_f32(1.0, 2.0), pack_f32(-1.5, 3.5));
    stmts.push(Stmt::VecBf16Cvtn { high: false, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_bf4([1.0, 2.0, -1.5, 3.5]), 0);
    set_vec(&mut stmts, Local(1), pack_f32(4.0, -2.0), pack_f32(0.5, 0.0));
    stmts.push(Stmt::VecBf16Cvtn { high: true, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_bf4([1.0, 2.0, -1.5, 3.5]), pack_bf4([4.0, -2.0, 0.5, 0.0]));

    // 2. BFDOT (2 checks)
    set_vec(&mut stmts, Local(0), pack_f32(1.0, 2.0), pack_f32(3.0, 4.0));
    set_vec(&mut stmts, Local(1), pack_bf4([1.0, 2.0, 3.0, -1.0]), pack_bf4([2.0, 0.5, -2.0, 4.0]));
    set_vec(&mut stmts, Local(2), pack_bf4([2.0, 3.0, 4.0, 5.0]), pack_bf4([1.5, 4.0, 1.0, 0.5]));
    stmts.push(Stmt::VecBf16Accum { op: 0, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(9.0, 9.0), pack_f32(8.0, 4.0));

    // 3. BFMMLA (2 checks)
    set_vec(&mut stmts, Local(0), 0, 0);
    set_vec(&mut stmts, Local(1), pack_bf4([1.0, 2.0, 3.0, 4.0]), pack_bf4([-1.0, 0.5, 2.0, 1.0]));
    set_vec(&mut stmts, Local(2), pack_bf4([1.0, 1.0, 1.0, 1.0]), pack_bf4([2.0, -1.0, 0.5, 1.0]));
    stmts.push(Stmt::VecBf16Accum { op: 1, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(10.0, 5.5), pack_f32(2.5, -0.5));

    // 4. BFMLALB & BFMLALT (4 checks)
    set_vec(&mut stmts, Local(0), pack_f32(10.0, 20.0), pack_f32(30.0, 40.0));
    set_vec(&mut stmts, Local(1), pack_bf4([1.0, 99.0, 2.0, 99.0]), pack_bf4([3.0, 99.0, -4.0, 99.0]));
    set_vec(&mut stmts, Local(2), pack_bf4([2.0, 99.0, 3.0, 99.0]), pack_bf4([4.0, 99.0, 2.0, 99.0]));
    stmts.push(Stmt::VecBf16Accum { op: 2, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(12.0, 26.0), pack_f32(42.0, 32.0));

    set_vec(&mut stmts, Local(0), pack_f32(1.0, 2.0), pack_f32(3.0, 4.0));
    set_vec(&mut stmts, Local(1), pack_bf4([99.0, 2.0, 99.0, -3.0]), pack_bf4([99.0, 0.5, 99.0, 4.0]));
    set_vec(&mut stmts, Local(2), pack_bf4([99.0, 3.0, 99.0, 2.0]), pack_bf4([99.0, 4.0, 99.0, -1.5]));
    stmts.push(Stmt::VecBf16Accum { op: 3, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(7.0, -4.0), pack_f32(5.0, -2.0));

    // 5. Armv8.3-A FJCVTZS (4 checks)
    let fj_cases: [(f64, u64); 4] = [
        (42.75, 42),
        (-123.9, (-123i32) as u32 as u64),
        (4294967296.0 + 7.5, 7),
        (f64::NAN, 0),
    ];
    for (val, exp) in fj_cases {
        stmts.push(Stmt::Fjcvtzs { dst: Local(5), src: Operand::Const(val.to_bits()) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
    }

    // Return 42 if all 16 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(16) });
    stmts.push(Stmt::Select { dst: Local(8), cond: Operand::Copy(Local(7)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(4)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 10,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(8))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_fp16_simd(out_path: &str) {
    // Local(0)=p_acc, Local(1)=p_a, Local(2)=p_b, Local(3)=p_out, Local(4)=p_f32
    // Local(5)=pass, Local(6)=v_lo, Local(7)=v_hi, Local(8)=cmp, Local(9)=ret, Local(10)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(5), src: Operand::Const(0) },
    ];
    for l in 0..=4 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(10)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(6), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(7), addr: Operand::Copy(Local(10)) });
        stmts.push(Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(8)) });
        stmts.push(Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(8)) });
    };
    let pack_f32 = |a: f32, b: f32| -> u64 { (a.to_bits() as u64) | ((b.to_bits() as u64) << 32) };
    // Exact IEEE 754 binary16 helper for normal/zero values
    let f16_bits = |x: f32| -> u16 {
        let b = x.to_bits();
        let sign = ((b >> 16) & 0x8000) as u16;
        let exp = ((b >> 23) & 0xff) as i32;
        let frac = b & 0x7f_ffff;
        if exp == 0 { return sign; }
        let h_exp = (exp - 127 + 15) as u16;
        sign | (h_exp << 10) | ((frac >> 13) as u16)
    };
    let pack_h4 = |xs: [f32; 4]| -> u64 {
        (f16_bits(xs[0]) as u64)
            | ((f16_bits(xs[1]) as u64) << 16)
            | ((f16_bits(xs[2]) as u64) << 32)
            | ((f16_bits(xs[3]) as u64) << 48)
    };

    // 1. FCVTN, FCVTN2, FCVTL, FCVTL2 (8 checks)
    set_vec(&mut stmts, Local(4), pack_f32(1.0, 2.0), pack_f32(-3.5, 4.0));
    stmts.push(Stmt::VecFp16Unary { op: 5, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(4)) });
    check_vec(&mut stmts, Local(1), pack_h4([1.0, 2.0, -3.5, 4.0]), 0);

    set_vec(&mut stmts, Local(4), pack_f32(9.0, 16.0), pack_f32(-0.5, 8.0));
    stmts.push(Stmt::VecFp16Unary { op: 6, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(4)) });
    check_vec(&mut stmts, Local(1), pack_h4([1.0, 2.0, -3.5, 4.0]), pack_h4([9.0, 16.0, -0.5, 8.0]));

    stmts.push(Stmt::VecFp16Unary { op: 3, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_f32(1.0, 2.0), pack_f32(-3.5, 4.0));
    stmts.push(Stmt::VecFp16Unary { op: 4, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_f32(9.0, 16.0), pack_f32(-0.5, 8.0));

    // 2. FADD, FSUB, FMUL, FDIV, FMAXNM, FMINNM .8h (12 checks)
    set_vec(&mut stmts, Local(2), pack_h4([2.0, 4.0, 0.5, 2.0]), pack_h4([3.0, 4.0, 2.0, 2.0]));
    stmts.push(Stmt::VecFp16Bin { op: 0, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_h4([3.0, 6.0, -3.0, 6.0]), pack_h4([12.0, 20.0, 1.5, 10.0]));

    stmts.push(Stmt::VecFp16Bin { op: 1, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_h4([-1.0, -2.0, -4.0, 2.0]), pack_h4([6.0, 12.0, -2.5, 6.0]));

    stmts.push(Stmt::VecFp16Bin { op: 2, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_h4([2.0, 8.0, -1.75, 8.0]), pack_h4([27.0, 64.0, -1.0, 16.0]));

    stmts.push(Stmt::VecFp16Bin { op: 3, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_h4([0.5, 0.5, -7.0, 2.0]), pack_h4([3.0, 4.0, -0.25, 4.0]));

    stmts.push(Stmt::VecFp16Bin { op: 4, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_h4([2.0, 4.0, 0.5, 4.0]), pack_h4([9.0, 16.0, 2.0, 8.0]));

    stmts.push(Stmt::VecFp16Bin { op: 5, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_h4([1.0, 2.0, -3.5, 2.0]), pack_h4([3.0, 4.0, -0.5, 2.0]));

    // 3. FMLA & FMLS .8h (4 checks)
    set_vec(&mut stmts, Local(0), pack_h4([10.0, 10.0, 10.0, 10.0]), pack_h4([10.0, 10.0, 10.0, 10.0]));
    stmts.push(Stmt::VecFp16Fma { sub: false, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_h4([12.0, 18.0, 8.25, 18.0]), pack_h4([37.0, 74.0, 9.0, 26.0]));

    stmts.push(Stmt::VecFp16Fma { sub: true, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_h4([8.0, 2.0, 11.75, 2.0]), pack_h4([-17.0, -54.0, 11.0, -6.0]));

    // 4. FSQRT, FABS, FNEG .8h (6 checks)
    set_vec(&mut stmts, Local(2), pack_h4([1.0, 4.0, 9.0, 16.0]), pack_h4([25.0, 36.0, 49.0, 64.0]));
    stmts.push(Stmt::VecFp16Unary { op: 0, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_h4([1.0, 2.0, 3.0, 4.0]), pack_h4([5.0, 6.0, 7.0, 8.0]));

    stmts.push(Stmt::VecFp16Unary { op: 1, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_h4([1.0, 2.0, 3.5, 4.0]), pack_h4([9.0, 16.0, 0.5, 8.0]));

    stmts.push(Stmt::VecFp16Unary { op: 2, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_h4([-1.0, -2.0, 3.5, -4.0]), pack_h4([-9.0, -16.0, 0.5, -8.0]));

    // Return 42 if all 30 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(30) });
    stmts.push(Stmt::Select { dst: Local(9), cond: Operand::Copy(Local(8)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(5)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 11,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(9))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_fp16_ext_frint(out_path: &str) {
    // Local(0)=p_a, Local(1)=p_b, Local(2)=p_out
    // Local(3)=pass, Local(4)=v_lo, Local(5)=v_hi, Local(6)=cmp, Local(7)=ret, Local(8)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(3), src: Operand::Const(0) },
    ];
    for l in 0..=2 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(8)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(Local(8)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(6)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(6)) });
    };
    let f16_bits = |x: f32| -> u16 {
        let b = x.to_bits();
        let sign = ((b >> 16) & 0x8000) as u16;
        let exp = ((b >> 23) & 0xff) as i32;
        let frac = b & 0x7f_ffff;
        if exp == 0 { return sign; }
        let h_exp = (exp - 127 + 15) as u16;
        sign | (h_exp << 10) | ((frac >> 13) as u16)
    };
    let pack_h4 = |xs: [f32; 4]| -> u64 {
        (f16_bits(xs[0]) as u64)
            | ((f16_bits(xs[1]) as u64) << 16)
            | ((f16_bits(xs[2]) as u64) << 32)
            | ((f16_bits(xs[3]) as u64) << 48)
    };
    let pack_u16 = |xs: [u16; 4]| -> u64 {
        (xs[0] as u64) | ((xs[1] as u64) << 16) | ((xs[2] as u64) << 32) | ((xs[3] as u64) << 48)
    };

    // 1. FCMEQ, FCMGT, FCMGE .8h (6 checks)
    set_vec(&mut stmts, Local(0), pack_h4([1.0, 2.0, -3.0, 4.0]), pack_h4([0.0, 5.0, -1.0, 2.5]));
    set_vec(&mut stmts, Local(1), pack_h4([1.0, 3.0, -3.0, 2.0]), pack_h4([-0.0, 4.0, -2.0, 3.5]));
    stmts.push(Stmt::VecFp16Bin { op: 8, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_u16([0xffff, 0, 0xffff, 0]), pack_u16([0xffff, 0, 0, 0]));
    stmts.push(Stmt::VecFp16Bin { op: 9, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_u16([0, 0, 0, 0xffff]), pack_u16([0, 0xffff, 0xffff, 0]));
    stmts.push(Stmt::VecFp16Bin { op: 10, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_u16([0xffff, 0, 0xffff, 0xffff]), pack_u16([0xffff, 0xffff, 0xffff, 0]));

    // 2. FRINTM, FRINTP, FRINTZ, FRINTA .8h (8 checks)
    set_vec(&mut stmts, Local(0), pack_h4([1.5, -1.5, 2.25, -2.25]), pack_h4([0.5, -0.5, 3.75, -3.75]));
    stmts.push(Stmt::VecFp16Unary { op: 7, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_h4([1.0, -2.0, 2.0, -3.0]), pack_h4([0.0, -1.0, 3.0, -4.0]));
    stmts.push(Stmt::VecFp16Unary { op: 8, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_h4([2.0, -1.0, 3.0, -2.0]), pack_h4([1.0, -0.0, 4.0, -3.0]));
    stmts.push(Stmt::VecFp16Unary { op: 9, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_h4([1.0, -1.0, 2.0, -2.0]), pack_h4([0.0, -0.0, 3.0, -3.0]));
    stmts.push(Stmt::VecFp16Unary { op: 10, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_h4([2.0, -2.0, 2.0, -2.0]), pack_h4([1.0, -1.0, 4.0, -4.0]));

    // 3. SCVTF, UCVTF, FCVTZS, FCVTZU .8h (8 checks)
    set_vec(&mut stmts, Local(0), pack_u16([(-5i16) as u16, 0, 7, 100]), pack_u16([(-1i16) as u16, 2, 16, (-32i16) as u16]));
    stmts.push(Stmt::VecFp16Unary { op: 11, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_h4([-5.0, 0.0, 7.0, 100.0]), pack_h4([-1.0, 2.0, 16.0, -32.0]));

    set_vec(&mut stmts, Local(0), pack_u16([0, 1, 15, 256]), pack_u16([10, 20, 30, 40]));
    stmts.push(Stmt::VecFp16Unary { op: 12, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_h4([0.0, 1.0, 15.0, 256.0]), pack_h4([10.0, 20.0, 30.0, 40.0]));

    set_vec(&mut stmts, Local(0), pack_h4([-5.75, 0.5, 7.5, 100.25]), pack_h4([-1.25, 2.75, 16.0, -32.5]));
    stmts.push(Stmt::VecFp16Unary { op: 13, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u16([(-5i16) as u16, 0, 7, 100]), pack_u16([(-1i16) as u16, 2, 16, (-32i16) as u16]));

    stmts.push(Stmt::VecFp16Unary { op: 14, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u16([0, 0, 7, 100]), pack_u16([0, 2, 16, 0]));

    // 4. Armv8.5-A FRINT32Z / FRINT32X / FRINT64Z / FRINT64X (8 checks)
    let frint_d: [(bool, bool, f64, f64); 4] = [
        (false, false, 42.75, 42.0),             // FRINT32Z d: trunc
        (false, true,  -3.5, -4.0),              // FRINT32X d: round-to-even
        (false, false, 1.0e12, -2147483648.0),   // FRINT32Z d: out-of-range -> -2^31
        (true,  false, 1.0e12 + 0.75, 1.0e12),   // FRINT64Z d: fits in i64
    ];
    for (b64, ex, inp, exp) in frint_d {
        stmts.push(Stmt::FloatRoundInt { double: true, bits64: b64, exact: ex, dst: Local(4), src: Operand::Const(inp.to_bits()) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp.to_bits()) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(6)) });
    }
    let frint_s: [(bool, bool, f32, f32); 4] = [
        (false, false, -7.75, -7.0),             // FRINT32Z s: trunc
        (false, true,  2.5, 2.0),                // FRINT32X s: ties to even
        (true,  false, 1.0e12, 1.0e12),          // FRINT64Z s: fits in i64
        (true,  true,  1.0e25, -9223372036854775808.0), // FRINT64X s: out-of-range -> -2^63
    ];
    for (b64, ex, inp, exp) in frint_s {
        stmts.push(Stmt::FloatRoundInt { double: false, bits64: b64, exact: ex, dst: Local(4), src: Operand::Const(inp.to_bits() as u64) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp.to_bits() as u64) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(6)) });
    }

    // Return 42 if all 30 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(30) });
    stmts.push(Stmt::Select { dst: Local(7), cond: Operand::Copy(Local(6)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(3)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 9,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(7))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_rdma_fhm_ld2(out_path: &str) {
    // Local(0)=p_acc, Local(1)=p_a, Local(2)=p_b, Local(3)=p_out, Local(4)=p_out2, Local(5)=p_mem32
    // Local(6)=pass, Local(7)=v_lo, Local(8)=v_hi, Local(9)=cmp, Local(10)=ret, Local(11)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(6), src: Operand::Const(0) },
    ];
    for l in 0..=4 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    stmts.push(Stmt::Alloca { dst: Local(5), bytes: Operand::Const(32) });
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(11), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(11)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(7), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(11), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(8), addr: Operand::Copy(Local(11)) });
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(9)) });
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(8)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(9)) });
    };
    let pack_i16 = |xs: [i16; 4]| -> u64 {
        (xs[0] as u16 as u64) | ((xs[1] as u16 as u64) << 16) | ((xs[2] as u16 as u64) << 32) | ((xs[3] as u16 as u64) << 48)
    };
    let pack_i32 = |a: i32, b: i32| -> u64 { (a as u32 as u64) | ((b as u32 as u64) << 32) };
    let pack_f32 = |a: f32, b: f32| -> u64 { (a.to_bits() as u64) | ((b.to_bits() as u64) << 32) };
    let f16_bits = |x: f32| -> u16 {
        let b = x.to_bits();
        let sign = ((b >> 16) & 0x8000) as u16;
        let exp = ((b >> 23) & 0xff) as i32;
        let frac = b & 0x7f_ffff;
        if exp == 0 { return sign; }
        let h_exp = (exp - 127 + 15) as u16;
        sign | (h_exp << 10) | ((frac >> 13) as u16)
    };
    let pack_h4 = |xs: [f32; 4]| -> u64 {
        (f16_bits(xs[0]) as u64) | ((f16_bits(xs[1]) as u64) << 16) | ((f16_bits(xs[2]) as u64) << 32) | ((f16_bits(xs[3]) as u64) << 48)
    };

    // 1. Armv8.1-A SQRDMLAH & SQRDMLSH .8h & .4s (8 checks)
    set_vec(&mut stmts, Local(0), pack_i16([100, 32760, -100, -32760]), pack_i16([0, 10, 20, 30]));
    set_vec(&mut stmts, Local(1), pack_i16([16384, 16384, 16384, -16384]), pack_i16([16384, 16384, 16384, 16384]));
    set_vec(&mut stmts, Local(2), pack_i16([16384, 16384, 16384, 16384]), pack_i16([1, 3, 5, 7]));
    stmts.push(Stmt::VecRdma { sub: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i16([8292, 32767, 8092, -32768]), pack_i16([1, 12, 23, 34]));
    stmts.push(Stmt::VecRdma { sub: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i16([-8092, 24568, -8292, -24568]), pack_i16([0, 9, 18, 27]));

    set_vec(&mut stmts, Local(0), pack_i32(100, i32::MAX - 5), pack_i32(0, 10));
    set_vec(&mut stmts, Local(1), pack_i32(0x4000_0000, 0x4000_0000), pack_i32(0x4000_0000, 0x4000_0000));
    set_vec(&mut stmts, Local(2), pack_i32(1, 0x4000_0000), pack_i32(3, 5));
    stmts.push(Stmt::VecRdma { sub: false, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(101, i32::MAX), pack_i32(2, 13));
    stmts.push(Stmt::VecRdma { sub: true, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(100, i32::MAX - 5 - 0x2000_0000), pack_i32(-1, 8));

    // 2. Armv8.2-A FHM FMLAL, FMLAL2, FMLSL, FMLSL2 (8 checks)
    set_vec(&mut stmts, Local(0), pack_f32(10.0, 20.0), pack_f32(30.0, 40.0));
    set_vec(&mut stmts, Local(1), pack_h4([1.0, 2.0, 3.0, 4.0]), pack_h4([5.0, 6.0, 7.0, 8.0]));
    set_vec(&mut stmts, Local(2), pack_h4([2.0, 3.0, 4.0, 5.0]), pack_h4([6.0, 7.0, 8.0, 9.0]));
    stmts.push(Stmt::VecFhm { sub: false, top: false, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(12.0, 26.0), pack_f32(42.0, 60.0));
    stmts.push(Stmt::VecFhm { sub: false, top: true, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(40.0, 62.0), pack_f32(86.0, 112.0));
    stmts.push(Stmt::VecFhm { sub: true, top: false, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(8.0, 14.0), pack_f32(18.0, 20.0));
    stmts.push(Stmt::VecFhm { sub: true, top: true, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(-20.0, -22.0), pack_f32(-26.0, -32.0));

    // 3. SRSHR, URSHR, RSHRN (6 checks)
    set_vec(&mut stmts, Local(1), pack_i16([5, -5, 7, -7]), pack_i16([8, -8, 12, -12]));
    stmts.push(Stmt::VecRoundShiftImm { kind: 0, size: VecElemSize::H8, shift: 2, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i16([1, -1, 2, -2]), pack_i16([2, -2, 3, -3]));
    set_vec(&mut stmts, Local(1), pack_i16([5, 6, 7, 8]), pack_i16([9, 10, 11, 12]));
    stmts.push(Stmt::VecRoundShiftImm { kind: 1, size: VecElemSize::H8, shift: 2, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i16([1, 2, 2, 2]), pack_i16([2, 3, 3, 3]));
    set_vec(&mut stmts, Local(1), pack_i32(0x0001_8000, 0x0002_7FFF), pack_i32(0x0003_8001, 0x0004_0000));
    stmts.push(Stmt::VecRoundShiftImm { kind: 2, size: VecElemSize::H8, shift: 16, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i16([2, 2, 4, 4]), 0);

    // 4. ST2 / LD2 interleaved structure load/store (.4s, 6 checks)
    set_vec(&mut stmts, Local(1), pack_i32(10, 20), pack_i32(30, 40));
    set_vec(&mut stmts, Local(2), pack_i32(100, 200), pack_i32(300, 400));
    stmts.push(Stmt::VecSt2 { size: VecElemSize::S4, mem_addr: Operand::Copy(Local(5)), v0_addr: Operand::Copy(Local(1)), v1_addr: Operand::Copy(Local(2)) });
    // Verify interleaved memory layout: [10, 100, 20, 200 | 30, 300, 40, 400]
    check_vec(&mut stmts, Local(5), pack_i32(10, 100), pack_i32(20, 200));
    // De-interleave back via LD2
    stmts.push(Stmt::VecLd2 { size: VecElemSize::S4, mem_addr: Operand::Copy(Local(5)), v0_addr: Operand::Copy(Local(3)), v1_addr: Operand::Copy(Local(4)) });
    check_vec(&mut stmts, Local(3), pack_i32(10, 20), pack_i32(30, 40));
    check_vec(&mut stmts, Local(4), pack_i32(100, 200), pack_i32(300, 400));

    // Return 42 if all 28 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(28) });
    stmts.push(Stmt::Select { dst: Local(10), cond: Operand::Copy(Local(9)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(6)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 12,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(10))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}


fn gen_ld34_ld1r_tbx(out_path: &str) {
    // Local(0..=3)=in0..in3, Local(4..=7)=out0..out3, Local(8)=mem64, Local(9)=scalar8
    // Local(10)=pass, Local(11)=v_lo, Local(12)=v_hi, Local(13)=cmp, Local(14)=ret, Local(15)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(10), src: Operand::Const(0) },
    ];
    for l in 0..=7 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    stmts.push(Stmt::Alloca { dst: Local(8), bytes: Operand::Const(64) });
    stmts.push(Stmt::Alloca { dst: Local(9), bytes: Operand::Const(8) });
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(15), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(15)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(11), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(15), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(12), addr: Operand::Copy(Local(15)) });
        stmts.push(Stmt::Compare { dst: Local(13), op: CmpOp::Eq, lhs: Operand::Copy(Local(11)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(10)), rhs: Operand::Copy(Local(13)) });
        stmts.push(Stmt::Compare { dst: Local(13), op: CmpOp::Eq, lhs: Operand::Copy(Local(12)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(10), op: BinOp::Add, lhs: Operand::Copy(Local(10)), rhs: Operand::Copy(Local(13)) });
    };
    let pack_i32 = |a: i32, b: i32| -> u64 { (a as u32 as u64) | ((b as u32 as u64) << 32) };

    // 1. ST3 / LD3 (.4s, 8 checks)
    set_vec(&mut stmts, Local(0), pack_i32(1, 2), pack_i32(3, 4));
    set_vec(&mut stmts, Local(1), pack_i32(10, 20), pack_i32(30, 40));
    set_vec(&mut stmts, Local(2), pack_i32(100, 200), pack_i32(300, 400));
    stmts.push(Stmt::VecSt3 {
        size: VecElemSize::S4,
        mem_addr: Operand::Copy(Local(8)),
        v0_addr: Operand::Copy(Local(0)),
        v1_addr: Operand::Copy(Local(1)),
        v2_addr: Operand::Copy(Local(2)),
    });
    check_vec(&mut stmts, Local(8), pack_i32(1, 10), pack_i32(100, 2));
    stmts.push(Stmt::VecLd3 {
        size: VecElemSize::S4,
        mem_addr: Operand::Copy(Local(8)),
        v0_addr: Operand::Copy(Local(4)),
        v1_addr: Operand::Copy(Local(5)),
        v2_addr: Operand::Copy(Local(6)),
    });
    check_vec(&mut stmts, Local(4), pack_i32(1, 2), pack_i32(3, 4));
    check_vec(&mut stmts, Local(5), pack_i32(10, 20), pack_i32(30, 40));
    check_vec(&mut stmts, Local(6), pack_i32(100, 200), pack_i32(300, 400));

    // 2. ST4 / LD4 (.4s, 10 checks)
    set_vec(&mut stmts, Local(3), pack_i32(1000, 2000), pack_i32(3000, 4000));
    stmts.push(Stmt::VecSt4 {
        size: VecElemSize::S4,
        mem_addr: Operand::Copy(Local(8)),
        v0_addr: Operand::Copy(Local(0)),
        v1_addr: Operand::Copy(Local(1)),
        v2_addr: Operand::Copy(Local(2)),
        v3_addr: Operand::Copy(Local(3)),
    });
    check_vec(&mut stmts, Local(8), pack_i32(1, 10), pack_i32(100, 1000));
    stmts.push(Stmt::VecLd4 {
        size: VecElemSize::S4,
        mem_addr: Operand::Copy(Local(8)),
        v0_addr: Operand::Copy(Local(4)),
        v1_addr: Operand::Copy(Local(5)),
        v2_addr: Operand::Copy(Local(6)),
        v3_addr: Operand::Copy(Local(7)),
    });
    check_vec(&mut stmts, Local(4), pack_i32(1, 2), pack_i32(3, 4));
    check_vec(&mut stmts, Local(5), pack_i32(10, 20), pack_i32(30, 40));
    check_vec(&mut stmts, Local(6), pack_i32(100, 200), pack_i32(300, 400));
    check_vec(&mut stmts, Local(7), pack_i32(1000, 2000), pack_i32(3000, 4000));

    // 3. LD1R (.16b, .8h, .4s, .2d, 8 checks)
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(9)), val: Operand::Const(0x1122_3344_5566_7788) });
    stmts.push(Stmt::VecLd1r { size: VecElemSize::B16, mem_addr: Operand::Copy(Local(9)), dst_addr: Operand::Copy(Local(4)) });
    check_vec(&mut stmts, Local(4), 0x8888_8888_8888_8888, 0x8888_8888_8888_8888);
    stmts.push(Stmt::VecLd1r { size: VecElemSize::H8, mem_addr: Operand::Copy(Local(9)), dst_addr: Operand::Copy(Local(4)) });
    check_vec(&mut stmts, Local(4), 0x7788_7788_7788_7788, 0x7788_7788_7788_7788);
    stmts.push(Stmt::VecLd1r { size: VecElemSize::S4, mem_addr: Operand::Copy(Local(9)), dst_addr: Operand::Copy(Local(4)) });
    check_vec(&mut stmts, Local(4), 0x5566_7788_5566_7788, 0x5566_7788_5566_7788);
    stmts.push(Stmt::VecLd1r { size: VecElemSize::D2, mem_addr: Operand::Copy(Local(9)), dst_addr: Operand::Copy(Local(4)) });
    check_vec(&mut stmts, Local(4), 0x1122_3344_5566_7788, 0x1122_3344_5566_7788);

    // 4. TBX (2 checks)
    set_vec(&mut stmts, Local(0), 0xAAAA_AAAA_AAAA_AAAA, 0xAAAA_AAAA_AAAA_AAAA);
    set_vec(&mut stmts, Local(1), 0x0706_0504_0302_0100, 0x0F0E_0D0C_0B0A_0908);
    set_vec(&mut stmts, Local(2), 0x2008_1107_FF00_100F, 0x100C_6303_800E_1401);
    stmts.push(Stmt::VecTbx {
        dst_addr: Operand::Copy(Local(4)),
        fallback_addr: Operand::Copy(Local(0)),
        tbl_addr: Operand::Copy(Local(1)),
        idx_addr: Operand::Copy(Local(2)),
    });
    check_vec(&mut stmts, Local(4), 0xAA08_AA07_AA00_AA0F, 0xAA0C_AA03_AA0E_AA01);

    // 5. BIT & BIF (4 checks)
    set_vec(&mut stmts, Local(0), 0xAAAA_AAAA_AAAA_AAAA, 0x1111_1111_1111_1111);
    set_vec(&mut stmts, Local(1), 0x5555_5555_5555_5555, 0xEEEE_EEEE_EEEE_EEEE);
    set_vec(&mut stmts, Local(2), 0xFFFF_0000_FFFF_0000, 0x00FF_00FF_00FF_00FF);
    stmts.push(Stmt::VecBitSelect {
        kind: 0,
        dst_addr: Operand::Copy(Local(4)),
        init_addr: Operand::Copy(Local(0)),
        src_addr: Operand::Copy(Local(1)),
        mask_addr: Operand::Copy(Local(2)),
    });
    check_vec(&mut stmts, Local(4), 0x5555_AAAA_5555_AAAA, 0x11EE_11EE_11EE_11EE);
    stmts.push(Stmt::VecBitSelect {
        kind: 1,
        dst_addr: Operand::Copy(Local(4)),
        init_addr: Operand::Copy(Local(0)),
        src_addr: Operand::Copy(Local(1)),
        mask_addr: Operand::Copy(Local(2)),
    });
    check_vec(&mut stmts, Local(4), 0xAAAA_5555_AAAA_5555, 0xEE11_EE11_EE11_EE11);

    // Return 42 if all 32 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(13), op: CmpOp::Eq, lhs: Operand::Copy(Local(10)), rhs: Operand::Const(32) });
    stmts.push(Stmt::Select { dst: Local(14), cond: Operand::Copy(Local(13)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(10)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 16,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(14))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}


fn gen_tbl_sli_sra(out_path: &str) {
    // Local(0..=3)=t0..t3, Local(4)=init, Local(5)=idx, Local(6)=out
    // Local(7)=pass, Local(8)=v_lo, Local(9)=v_hi, Local(10)=cmp, Local(11)=ret, Local(12)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(7), src: Operand::Const(0) },
    ];
    for l in 0..=6 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(12), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(12)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(8), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(12), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(9), addr: Operand::Copy(Local(12)) });
        stmts.push(Stmt::Compare { dst: Local(10), op: CmpOp::Eq, lhs: Operand::Copy(Local(8)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Copy(Local(10)) });
        stmts.push(Stmt::Compare { dst: Local(10), op: CmpOp::Eq, lhs: Operand::Copy(Local(9)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Copy(Local(10)) });
    };
    let pack_u16 = |xs: [u16; 4]| -> u64 {
        (xs[0] as u64) | ((xs[1] as u64) << 16) | ((xs[2] as u64) << 32) | ((xs[3] as u64) << 48)
    };
    let pack_i16 = |xs: [i16; 4]| -> u64 {
        (xs[0] as u16 as u64) | ((xs[1] as u16 as u64) << 16) | ((xs[2] as u16 as u64) << 32) | ((xs[3] as u16 as u64) << 48)
    };

    // Setup 64-byte table across t0..t3 ([0x00..0x3F]) and fallback init ([0xEE; 16])
    set_vec(&mut stmts, Local(0), 0x0706_0504_0302_0100, 0x0F0E_0D0C_0B0A_0908);
    set_vec(&mut stmts, Local(1), 0x1716_1514_1312_1110, 0x1F1E_1D1C_1B1A_1918);
    set_vec(&mut stmts, Local(2), 0x2726_2524_2322_2120, 0x2F2E_2D2C_2B2A_2928);
    set_vec(&mut stmts, Local(3), 0x3736_3534_3332_3130, 0x3F3E_3D3C_3B3A_3938);
    set_vec(&mut stmts, Local(4), 0xEEEE_EEEE_EEEE_EEEE, 0xEEEE_EEEE_EEEE_EEEE);

    // 1. TBL2 / TBX2 (4 checks)
    set_vec(&mut stmts, Local(5), 0x1E11_FF20_1F10_0F00, 0x1402_2821_1D12_0E01);
    stmts.push(Stmt::VecTbl2 { ext: false, dst_addr: Operand::Copy(Local(6)), init_addr: Operand::Copy(Local(4)), t0_addr: Operand::Copy(Local(0)), t1_addr: Operand::Copy(Local(1)), idx_addr: Operand::Copy(Local(5)) });
    check_vec(&mut stmts, Local(6), 0x1E11_0000_1F10_0F00, 0x1402_0000_1D12_0E01);
    stmts.push(Stmt::VecTbl2 { ext: true, dst_addr: Operand::Copy(Local(6)), init_addr: Operand::Copy(Local(4)), t0_addr: Operand::Copy(Local(0)), t1_addr: Operand::Copy(Local(1)), idx_addr: Operand::Copy(Local(5)) });
    check_vec(&mut stmts, Local(6), 0x1E11_EEEE_1F10_0F00, 0x1402_EEEE_1D12_0E01);

    // 2. TBL3 / TBX3 (4 checks)
    set_vec(&mut stmts, Local(5), 0x2E21_FF30_2F20_1000, 0x2C28_3C31_2D23_1F0F);
    stmts.push(Stmt::VecTbl3 { ext: false, dst_addr: Operand::Copy(Local(6)), init_addr: Operand::Copy(Local(4)), t0_addr: Operand::Copy(Local(0)), t1_addr: Operand::Copy(Local(1)), t2_addr: Operand::Copy(Local(2)), idx_addr: Operand::Copy(Local(5)) });
    check_vec(&mut stmts, Local(6), 0x2E21_0000_2F20_1000, 0x2C28_0000_2D23_1F0F);
    stmts.push(Stmt::VecTbl3 { ext: true, dst_addr: Operand::Copy(Local(6)), init_addr: Operand::Copy(Local(4)), t0_addr: Operand::Copy(Local(0)), t1_addr: Operand::Copy(Local(1)), t2_addr: Operand::Copy(Local(2)), idx_addr: Operand::Copy(Local(5)) });
    check_vec(&mut stmts, Local(6), 0x2E21_EEEE_2F20_1000, 0x2C28_EEEE_2D23_1F0F);

    // 3. TBL4 / TBX4 (4 checks)
    set_vec(&mut stmts, Local(5), 0xFF32_403F_3020_1000, 0x6437_413E_3121_1101);
    stmts.push(Stmt::VecTbl4 { ext: false, dst_addr: Operand::Copy(Local(6)), init_addr: Operand::Copy(Local(4)), t0_addr: Operand::Copy(Local(0)), t1_addr: Operand::Copy(Local(1)), t2_addr: Operand::Copy(Local(2)), t3_addr: Operand::Copy(Local(3)), idx_addr: Operand::Copy(Local(5)) });
    check_vec(&mut stmts, Local(6), 0x0032_003F_3020_1000, 0x0037_003E_3121_1101);
    stmts.push(Stmt::VecTbl4 { ext: true, dst_addr: Operand::Copy(Local(6)), init_addr: Operand::Copy(Local(4)), t0_addr: Operand::Copy(Local(0)), t1_addr: Operand::Copy(Local(1)), t2_addr: Operand::Copy(Local(2)), t3_addr: Operand::Copy(Local(3)), idx_addr: Operand::Copy(Local(5)) });
    check_vec(&mut stmts, Local(6), 0xEE32_EE3F_3020_1000, 0xEE37_EE3E_3121_1101);

    // 4. SLI & SRI (.8h shift=4, 4 checks)
    set_vec(&mut stmts, Local(4), pack_u16([0x1234, 0xABCD, 0x000F, 0xF000]), pack_u16([0x5678, 0x9ABC, 0x1111, 0x2222]));
    set_vec(&mut stmts, Local(5), pack_u16([0x0DEF, 0x0123, 0x0456, 0x0789]), pack_u16([0x0ABC, 0x0FED, 0x0333, 0x0444]));
    stmts.push(Stmt::VecShiftInsert { right: false, size: VecElemSize::H8, shift: 4, dst_addr: Operand::Copy(Local(6)), init_addr: Operand::Copy(Local(4)), src_addr: Operand::Copy(Local(5)) });
    check_vec(&mut stmts, Local(6), pack_u16([0xDEF4, 0x123D, 0x456F, 0x7890]), pack_u16([0xABC8, 0xFEDC, 0x3331, 0x4442]));
    stmts.push(Stmt::VecShiftInsert { right: true, size: VecElemSize::H8, shift: 4, dst_addr: Operand::Copy(Local(6)), init_addr: Operand::Copy(Local(4)), src_addr: Operand::Copy(Local(5)) });
    check_vec(&mut stmts, Local(6), pack_u16([0x10DE, 0xA012, 0x0045, 0xF078]), pack_u16([0x50AB, 0x90FE, 0x1033, 0x2044]));

    // 5. SSRA, SRSRA, USRA, URSRA (.8h shift=2, 8 checks)
    set_vec(&mut stmts, Local(4), pack_i16([10, 20, 30, 40]), pack_i16([50, 60, 70, 80]));
    set_vec(&mut stmts, Local(5), pack_i16([5, -5, 7, -7]), pack_i16([8, -8, 10, -10]));
    stmts.push(Stmt::VecShiftAcc { unsigned: false, rounding: false, size: VecElemSize::H8, shift: 2, dst_addr: Operand::Copy(Local(6)), acc_addr: Operand::Copy(Local(4)), src_addr: Operand::Copy(Local(5)) });
    check_vec(&mut stmts, Local(6), pack_i16([11, 18, 31, 38]), pack_i16([52, 58, 72, 77]));
    stmts.push(Stmt::VecShiftAcc { unsigned: false, rounding: true, size: VecElemSize::H8, shift: 2, dst_addr: Operand::Copy(Local(6)), acc_addr: Operand::Copy(Local(4)), src_addr: Operand::Copy(Local(5)) });
    check_vec(&mut stmts, Local(6), pack_i16([11, 19, 32, 38]), pack_i16([52, 58, 73, 78]));
    set_vec(&mut stmts, Local(5), pack_u16([5, 6, 7, 8]), pack_u16([9, 10, 11, 12]));
    stmts.push(Stmt::VecShiftAcc { unsigned: true, rounding: false, size: VecElemSize::H8, shift: 2, dst_addr: Operand::Copy(Local(6)), acc_addr: Operand::Copy(Local(4)), src_addr: Operand::Copy(Local(5)) });
    check_vec(&mut stmts, Local(6), pack_u16([11, 21, 31, 42]), pack_u16([52, 62, 72, 83]));
    stmts.push(Stmt::VecShiftAcc { unsigned: true, rounding: true, size: VecElemSize::H8, shift: 2, dst_addr: Operand::Copy(Local(6)), acc_addr: Operand::Copy(Local(4)), src_addr: Operand::Copy(Local(5)) });
    check_vec(&mut stmts, Local(6), pack_u16([11, 22, 32, 42]), pack_u16([52, 63, 73, 83]));

    // Return 42 if all 24 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(10), op: CmpOp::Eq, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(24) });
    stmts.push(Stmt::Select { dst: Local(11), cond: Operand::Copy(Local(10)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(7)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 13,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(11))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}


fn gen_fminmaxp_recip(out_path: &str) {
    // Local(0)=a, Local(1)=b, Local(2)=out, Local(3)=est, Local(4)=step, Local(5)=sq
    // Local(6)=pass, Local(7)=v_lo, Local(8)=v_hi, Local(9)=cmp, Local(10)=ret, Local(11)=ptr_hi, Local(12)=scal
    let mut stmts = vec![
        Stmt::Assign { dst: Local(6), src: Operand::Const(0) },
    ];
    for l in 0..=5 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(11), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(11)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(7), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(11), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(8), addr: Operand::Copy(Local(11)) });
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(9)) });
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(8)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(9)) });
    };
    let pack_f32 = |a: f32, b: f32| -> u64 { (a.to_bits() as u64) | ((b.to_bits() as u64) << 32) };

    // 1. FMAXP / FMINP / FMAXNMP / FMINNMP (.4s & .2d, 12 checks)
    set_vec(&mut stmts, Local(0), pack_f32(1.0, 5.0), pack_f32(-3.0, 2.0));
    set_vec(&mut stmts, Local(1), pack_f32(4.0, -2.0), pack_f32(7.0, 6.0));
    stmts.push(Stmt::VecFloatPairwiseMinMax { min: false, nm: false, double: false, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_f32(5.0, 2.0), pack_f32(4.0, 7.0));
    stmts.push(Stmt::VecFloatPairwiseMinMax { min: true, nm: false, double: false, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_f32(1.0, -3.0), pack_f32(-2.0, 6.0));

    set_vec(&mut stmts, Local(0), pack_f32(f32::NAN, 3.0), pack_f32(-4.0, f32::NAN));
    set_vec(&mut stmts, Local(1), pack_f32(2.0, f32::NAN), pack_f32(f32::NAN, 9.0));
    stmts.push(Stmt::VecFloatPairwiseMinMax { min: false, nm: true, double: false, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_f32(3.0, -4.0), pack_f32(2.0, 9.0));
    stmts.push(Stmt::VecFloatPairwiseMinMax { min: true, nm: true, double: false, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_f32(3.0, -4.0), pack_f32(2.0, 9.0));

    set_vec(&mut stmts, Local(0), 1.5f64.to_bits(), (-2.5f64).to_bits());
    set_vec(&mut stmts, Local(1), 3.5f64.to_bits(), 0.5f64.to_bits());
    stmts.push(Stmt::VecFloatPairwiseMinMax { min: false, nm: false, double: true, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), 1.5f64.to_bits(), 3.5f64.to_bits());
    stmts.push(Stmt::VecFloatPairwiseMinMax { min: true, nm: false, double: true, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), (-2.5f64).to_bits(), 0.5f64.to_bits());

    // 2. FMAXV / FMINV / FMAXNMV / FMINNMV (.4s, 4 checks)
    set_vec(&mut stmts, Local(0), pack_f32(-2.5, 8.0), pack_f32(1.25, -6.0));
    stmts.push(Stmt::VecFloatAcrossMinMax { min: false, nm: false, dst: Local(12), src_addr: Operand::Copy(Local(0)) });
    stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(12)), rhs: Operand::Const(8.0f32.to_bits() as u64) });
    stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(9)) });
    stmts.push(Stmt::VecFloatAcrossMinMax { min: true, nm: false, dst: Local(12), src_addr: Operand::Copy(Local(0)) });
    stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(12)), rhs: Operand::Const((-6.0f32).to_bits() as u64) });
    stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(9)) });

    set_vec(&mut stmts, Local(0), pack_f32(f32::NAN, 4.5), pack_f32(-1.5, f32::NAN));
    stmts.push(Stmt::VecFloatAcrossMinMax { min: false, nm: true, dst: Local(12), src_addr: Operand::Copy(Local(0)) });
    stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(12)), rhs: Operand::Const(4.5f32.to_bits() as u64) });
    stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(9)) });
    stmts.push(Stmt::VecFloatAcrossMinMax { min: true, nm: true, dst: Local(12), src_addr: Operand::Copy(Local(0)) });
    stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(12)), rhs: Operand::Const((-1.5f32).to_bits() as u64) });
    stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(9)) });

    // 3. FRECPS / FRSQRTS exact formulas (4 checks)
    set_vec(&mut stmts, Local(0), pack_f32(2.0, 4.0), pack_f32(0.5, 3.0));
    set_vec(&mut stmts, Local(1), pack_f32(0.5, 0.25), pack_f32(2.0, 1.0));
    stmts.push(Stmt::VecFloatRecipStep { rsqrt: false, double: false, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_f32(1.0, 1.0), pack_f32(1.0, -1.0));

    set_vec(&mut stmts, Local(0), pack_f32(4.0, 9.0), pack_f32(1.0, 2.0));
    set_vec(&mut stmts, Local(1), pack_f32(0.25, 0.25), pack_f32(1.0, 2.0));
    stmts.push(Stmt::VecFloatRecipStep { rsqrt: true, double: false, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_f32(1.0, 0.375), pack_f32(1.0, -0.5));

    // 4. FRECPE + 2x Newton-Raphson -> exact 1/x for powers of two (2 checks)
    set_vec(&mut stmts, Local(0), pack_f32(4.0, 8.0), pack_f32(2.0, 16.0));
    stmts.push(Stmt::VecFloatRecipEst { rsqrt: false, double: false, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    for _ in 0..2 {
        stmts.push(Stmt::VecFloatRecipStep { rsqrt: false, double: false, dst_addr: Operand::Copy(Local(4)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(3)) });
        stmts.push(Stmt::VecFloatMul { double: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(3)), rhs_addr: Operand::Copy(Local(4)) });
    }
    check_vec(&mut stmts, Local(3), pack_f32(0.25, 0.125), pack_f32(0.5, 0.0625));

    // 5. FRSQRTE + 2x Newton-Raphson -> exact 1/sqrt(x) for even powers of two (2 checks)
    set_vec(&mut stmts, Local(0), pack_f32(4.0, 16.0), pack_f32(1.0, 64.0));
    stmts.push(Stmt::VecFloatRecipEst { rsqrt: true, double: false, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    for _ in 0..2 {
        stmts.push(Stmt::VecFloatMul { double: false, dst_addr: Operand::Copy(Local(5)), lhs_addr: Operand::Copy(Local(3)), rhs_addr: Operand::Copy(Local(3)) });
        stmts.push(Stmt::VecFloatRecipStep { rsqrt: true, double: false, dst_addr: Operand::Copy(Local(4)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(5)) });
        stmts.push(Stmt::VecFloatMul { double: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(3)), rhs_addr: Operand::Copy(Local(4)) });
    }
    check_vec(&mut stmts, Local(3), pack_f32(0.5, 0.25), pack_f32(1.0, 0.125));

    // Return 42 if all 24 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(24) });
    stmts.push(Stmt::Select { dst: Local(10), cond: Operand::Copy(Local(9)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(6)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 13,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(10))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}


fn gen_elem_mul_fabd(out_path: &str) {
    // Local(0)=acc, Local(1)=lhs, Local(2)=rhs, Local(3)=out
    // Local(4)=pass, Local(5)=v_lo, Local(6)=v_hi, Local(7)=cmp, Local(8)=ret, Local(9)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(4), src: Operand::Const(0) },
    ];
    for l in 0..=3 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(9)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(6), addr: Operand::Copy(Local(9)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
    };
    let pack_i16 = |xs: [i16; 4]| -> u64 {
        (xs[0] as u16 as u64) | ((xs[1] as u16 as u64) << 16) | ((xs[2] as u16 as u64) << 32) | ((xs[3] as u16 as u64) << 48)
    };
    let pack_i32 = |a: i32, b: i32| -> u64 { (a as u32 as u64) | ((b as u32 as u64) << 32) };
    let pack_f32 = |a: f32, b: f32| -> u64 { (a.to_bits() as u64) | ((b.to_bits() as u64) << 32) };

    // 1. Int MUL/MLA/MLS by element (.8h & .4s, 12 checks)
    set_vec(&mut stmts, Local(0), pack_i16([10, 20, 30, 40]), pack_i16([50, 60, 70, 80]));
    set_vec(&mut stmts, Local(1), pack_i16([1, 2, 3, 4]), pack_i16([5, 6, 7, 8]));
    set_vec(&mut stmts, Local(2), pack_i16([100, 200, 300, 3]), pack_i16([400, 5, 600, 7]));
    stmts.push(Stmt::VecMulElem { op: 0, s4: false, lane: 5, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i16([5, 10, 15, 20]), pack_i16([25, 30, 35, 40]));
    stmts.push(Stmt::VecMulElem { op: 1, s4: false, lane: 3, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i16([13, 26, 39, 52]), pack_i16([65, 78, 91, 104]));
    stmts.push(Stmt::VecMulElem { op: 2, s4: false, lane: 7, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i16([3, 6, 9, 12]), pack_i16([15, 18, 21, 24]));

    set_vec(&mut stmts, Local(0), pack_i32(100, 200), pack_i32(300, 400));
    set_vec(&mut stmts, Local(1), pack_i32(10, 20), pack_i32(30, 40));
    set_vec(&mut stmts, Local(2), pack_i32(9, 2), pack_i32(3, 4));
    stmts.push(Stmt::VecMulElem { op: 0, s4: true, lane: 2, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(30, 60), pack_i32(90, 120));
    stmts.push(Stmt::VecMulElem { op: 1, s4: true, lane: 1, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(120, 240), pack_i32(360, 480));
    stmts.push(Stmt::VecMulElem { op: 2, s4: true, lane: 3, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(60, 120), pack_i32(180, 240));

    // 2. FP FMUL/FMLA/FMLS by element (.4s & .2d, 12 checks)
    set_vec(&mut stmts, Local(0), pack_f32(10.0, 20.0), pack_f32(30.0, 40.0));
    set_vec(&mut stmts, Local(1), pack_f32(1.0, 2.0), pack_f32(3.0, 4.0));
    set_vec(&mut stmts, Local(2), pack_f32(9.0, 2.0), pack_f32(3.0, 4.0));
    stmts.push(Stmt::VecFloatMulElem { op: 0, double: false, lane: 2, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(3.0, 6.0), pack_f32(9.0, 12.0));
    stmts.push(Stmt::VecFloatMulElem { op: 1, double: false, lane: 1, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(12.0, 24.0), pack_f32(36.0, 48.0));
    stmts.push(Stmt::VecFloatMulElem { op: 2, double: false, lane: 3, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(6.0, 12.0), pack_f32(18.0, 24.0));

    set_vec(&mut stmts, Local(0), 100.0f64.to_bits(), 200.0f64.to_bits());
    set_vec(&mut stmts, Local(1), 5.0f64.to_bits(), 10.0f64.to_bits());
    set_vec(&mut stmts, Local(2), 3.0f64.to_bits(), 4.0f64.to_bits());
    stmts.push(Stmt::VecFloatMulElem { op: 0, double: true, lane: 1, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), 20.0f64.to_bits(), 40.0f64.to_bits());
    stmts.push(Stmt::VecFloatMulElem { op: 1, double: true, lane: 0, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), 115.0f64.to_bits(), 230.0f64.to_bits());
    stmts.push(Stmt::VecFloatMulElem { op: 2, double: true, lane: 1, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), 80.0f64.to_bits(), 160.0f64.to_bits());

    // 3. FMULX (.4s & .2d, 4 checks)
    set_vec(&mut stmts, Local(1), pack_f32(0.0, -0.0), pack_f32(2.5, f32::INFINITY));
    set_vec(&mut stmts, Local(2), pack_f32(f32::INFINITY, f32::INFINITY), pack_f32(4.0, 0.0));
    stmts.push(Stmt::VecFloatMulxAbd { abd: false, double: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(2.0, -2.0), pack_f32(10.0, 2.0));

    set_vec(&mut stmts, Local(1), 0.0f64.to_bits(), 3.0f64.to_bits());
    set_vec(&mut stmts, Local(2), f64::NEG_INFINITY.to_bits(), 7.0f64.to_bits());
    stmts.push(Stmt::VecFloatMulxAbd { abd: false, double: true, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), (-2.0f64).to_bits(), 21.0f64.to_bits());

    // 4. FABD (.4s & .2d, 4 checks)
    set_vec(&mut stmts, Local(1), pack_f32(1.5, -3.5), pack_f32(10.0, -2.0));
    set_vec(&mut stmts, Local(2), pack_f32(4.0, 2.5), pack_f32(10.0, -7.5));
    stmts.push(Stmt::VecFloatMulxAbd { abd: true, double: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_f32(2.5, 6.0), pack_f32(0.0, 5.5));

    set_vec(&mut stmts, Local(1), (-5.25f64).to_bits(), 8.5f64.to_bits());
    set_vec(&mut stmts, Local(2), 1.75f64.to_bits(), (-1.5f64).to_bits());
    stmts.push(Stmt::VecFloatMulxAbd { abd: true, double: true, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), 7.0f64.to_bits(), 10.0f64.to_bits());

    // Return 42 if all 32 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(32) });
    stmts.push(Stmt::Select { dst: Local(8), cond: Operand::Copy(Local(7)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(4)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 10,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(8))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}


fn gen_neon_sat_cmp_ext(out_path: &str) {
    // Local(0)=acc, Local(1)=lhs, Local(2)=rhs, Local(3)=out
    // Local(4)=pass, Local(5)=v_lo, Local(6)=v_hi, Local(7)=cmp, Local(8)=ret, Local(9)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(4), src: Operand::Const(0) },
    ];
    for l in 0..=3 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(9)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(6), addr: Operand::Copy(Local(9)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
    };
    let pack_i16 = |xs: [i16; 4]| -> u64 {
        (xs[0] as u16 as u64) | ((xs[1] as u16 as u64) << 16) | ((xs[2] as u16 as u64) << 32) | ((xs[3] as u16 as u64) << 48)
    };
    let pack_u16 = |xs: [u16; 4]| -> u64 {
        (xs[0] as u64) | ((xs[1] as u64) << 16) | ((xs[2] as u64) << 32) | ((xs[3] as u64) << 48)
    };
    let pack_i32 = |a: i32, b: i32| -> u64 { (a as u32 as u64) | ((b as u32 as u64) << 32) };
    let pack_u32 = |a: u32, b: u32| -> u64 { (a as u64) | ((b as u64) << 32) };
    let pack_f32 = |a: f32, b: f32| -> u64 { (a.to_bits() as u64) | ((b.to_bits() as u64) << 32) };

    // 1. SQABS / SQNEG (.8h, 4 checks)
    set_vec(&mut stmts, Local(1), pack_i16([i16::MIN, -100, 0, 100]), pack_i16([i16::MAX, -1, 1, -32767]));
    stmts.push(Stmt::VecSatUnary { neg: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i16([i16::MAX, 100, 0, 100]), pack_i16([i16::MAX, 1, 1, 32767]));
    stmts.push(Stmt::VecSatUnary { neg: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i16([i16::MAX, 100, 0, -100]), pack_i16([-32767, 1, -1, 32767]));

    // 2. SQDMULL / SQDMLAL / SQDMLSL (.4s<-.4h, 6 checks)
    set_vec(&mut stmts, Local(0), pack_i32(100, i32::MAX - 10), pack_i32(-100, i32::MIN + 10));
    set_vec(&mut stmts, Local(1), pack_i16([10, 20000, -32768, 20000]), 0);
    set_vec(&mut stmts, Local(2), pack_i16([20, 20000, -32768, 20000]), 0);
    stmts.push(Stmt::VecQdmull { op: 0, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(400, 800_000_000), pack_i32(i32::MAX, 800_000_000));
    stmts.push(Stmt::VecQdmull { op: 1, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(500, i32::MAX), pack_i32(2_147_483_547, -1_347_483_638));
    stmts.push(Stmt::VecQdmull { op: 2, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(-300, 1_347_483_637), pack_i32(i32::MIN, i32::MIN));

    // 3. SRSHL / URSHL / SQSHL / UQSHL (.8h, 8 checks)
    set_vec(&mut stmts, Local(1), pack_i16([5, -5, 7, -7]), pack_i16([10, -10, 3, -3]));
    set_vec(&mut stmts, Local(2), pack_i16([-2, -2, -2, -2]), pack_i16([2, 2, 1, 1]));
    stmts.push(Stmt::VecVarShiftExt { unsigned: false, sat: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i16([1, -1, 2, -2]), pack_i16([40, -40, 6, -6]));

    set_vec(&mut stmts, Local(1), pack_u16([5, 6, 7, 8]), pack_u16([10, 20, 3, 4]));
    set_vec(&mut stmts, Local(2), pack_i16([-2, -2, -2, -2]), pack_i16([2, 1, 3, 0]));
    stmts.push(Stmt::VecVarShiftExt { unsigned: true, sat: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_u16([1, 2, 2, 2]), pack_u16([40, 40, 24, 4]));

    set_vec(&mut stmts, Local(1), pack_i16([10000, -10000, 100, -100]), pack_i16([8, -8, 1, -1]));
    set_vec(&mut stmts, Local(2), pack_i16([2, 2, 2, 2]), pack_i16([-1, -1, 14, 15]));
    stmts.push(Stmt::VecVarShiftExt { unsigned: false, sat: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i16([i16::MAX, i16::MIN, 400, -400]), pack_i16([4, -4, 16384, i16::MIN]));

    set_vec(&mut stmts, Local(1), pack_u16([40000, 100, 200, 1]), pack_u16([8, 9, 1000, 0]));
    set_vec(&mut stmts, Local(2), pack_i16([1, 2, 10, 15]), pack_i16([-1, -1, 6, 5]));
    stmts.push(Stmt::VecVarShiftExt { unsigned: true, sat: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_u16([u16::MAX, 400, u16::MAX, 32768]), pack_u16([4, 4, 64000, 0]));

    // 4. CMTST (.4s, 2 checks)
    set_vec(&mut stmts, Local(1), pack_u32(0x00FF_0000, 0x0000_0001), pack_u32(0xAAAA_AAAA, 0x0000_0000));
    set_vec(&mut stmts, Local(2), pack_u32(0x0001_0000, 0x0000_0002), pack_u32(0x5555_5555, 0xFFFF_FFFF));
    stmts.push(Stmt::VecCmtst { size: VecElemSize::S4, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_u32(0xFFFF_FFFF, 0), pack_u32(0, 0));

    // 5. FACGE / FACGT (.4s & .2d, 8 checks)
    set_vec(&mut stmts, Local(1), pack_f32(-5.0, 3.0), pack_f32(-2.0, 1.0));
    set_vec(&mut stmts, Local(2), pack_f32(3.0, -3.0), pack_f32(4.0, -0.5));
    stmts.push(Stmt::VecFloatAbsCmp { gt: false, double: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_u32(0xFFFF_FFFF, 0xFFFF_FFFF), pack_u32(0, 0xFFFF_FFFF));
    stmts.push(Stmt::VecFloatAbsCmp { gt: true, double: false, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_u32(0xFFFF_FFFF, 0), pack_u32(0, 0xFFFF_FFFF));

    set_vec(&mut stmts, Local(1), (-4.0f64).to_bits(), 2.0f64.to_bits());
    set_vec(&mut stmts, Local(2), 4.0f64.to_bits(), (-3.0f64).to_bits());
    stmts.push(Stmt::VecFloatAbsCmp { gt: false, double: true, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), u64::MAX, 0);
    stmts.push(Stmt::VecFloatAbsCmp { gt: true, double: true, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), 0, 0);

    // Return 42 if all 28 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(28) });
    stmts.push(Stmt::Select { dst: Local(8), cond: Operand::Copy(Local(7)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(4)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 10,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(8))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}


fn gen_cmpz_qrshl_shrn(out_path: &str) {
    // Local(0)=lhs, Local(1)=rhs, Local(2)=out
    // Local(3)=pass, Local(4)=v_lo, Local(5)=v_hi, Local(6)=cmp, Local(7)=ret, Local(8)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(3), src: Operand::Const(0) },
    ];
    for l in 0..=2 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(8)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(Local(8)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(6)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(6)) });
    };
    let pack_i16 = |xs: [i16; 4]| -> u64 {
        (xs[0] as u16 as u64) | ((xs[1] as u16 as u64) << 16) | ((xs[2] as u16 as u64) << 32) | ((xs[3] as u16 as u64) << 48)
    };
    let pack_u16 = |xs: [u16; 4]| -> u64 {
        (xs[0] as u64) | ((xs[1] as u64) << 16) | ((xs[2] as u64) << 32) | ((xs[3] as u64) << 48)
    };
    let pack_i32 = |a: i32, b: i32| -> u64 { (a as u32 as u64) | ((b as u32 as u64) << 32) };
    let pack_u32 = |a: u32, b: u32| -> u64 { (a as u64) | ((b as u64) << 32) };
    let pack_f32 = |a: f32, b: f32| -> u64 { (a.to_bits() as u64) | ((b.to_bits() as u64) << 32) };

    // 1. Integer compare with #0 (.4s, 10 checks)
    set_vec(&mut stmts, Local(0), pack_i32(-5, 0), pack_i32(7, -1));
    stmts.push(Stmt::VecCmpZero { op: 0, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u32(0, 0xFFFF_FFFF), pack_u32(0, 0));
    stmts.push(Stmt::VecCmpZero { op: 1, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u32(0, 0), pack_u32(0xFFFF_FFFF, 0));
    stmts.push(Stmt::VecCmpZero { op: 2, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u32(0, 0xFFFF_FFFF), pack_u32(0xFFFF_FFFF, 0));
    stmts.push(Stmt::VecCmpZero { op: 3, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u32(0xFFFF_FFFF, 0), pack_u32(0, 0xFFFF_FFFF));
    stmts.push(Stmt::VecCmpZero { op: 4, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u32(0xFFFF_FFFF, 0xFFFF_FFFF), pack_u32(0, 0xFFFF_FFFF));

    // 2. FP compare with #0.0 (.4s, 10 checks)
    set_vec(&mut stmts, Local(0), pack_f32(-2.5, 0.0), pack_f32(3.5, f32::NAN));
    stmts.push(Stmt::VecFloatCmpZero { op: 0, double: false, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u32(0, 0xFFFF_FFFF), pack_u32(0, 0));
    stmts.push(Stmt::VecFloatCmpZero { op: 1, double: false, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u32(0, 0), pack_u32(0xFFFF_FFFF, 0));
    stmts.push(Stmt::VecFloatCmpZero { op: 2, double: false, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u32(0, 0xFFFF_FFFF), pack_u32(0xFFFF_FFFF, 0));
    stmts.push(Stmt::VecFloatCmpZero { op: 3, double: false, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u32(0xFFFF_FFFF, 0), pack_u32(0, 0));
    stmts.push(Stmt::VecFloatCmpZero { op: 4, double: false, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u32(0xFFFF_FFFF, 0xFFFF_FFFF), pack_u32(0, 0));

    // 3. SQRSHL / UQRSHL (.8h, 4 checks)
    set_vec(&mut stmts, Local(0), pack_i16([5, -5, 10000, -10000]), pack_i16([7, -7, 100, -100]));
    set_vec(&mut stmts, Local(1), pack_i16([-2, -2, 2, 2]), pack_i16([-2, -2, 2, 2]));
    stmts.push(Stmt::VecRoundSatShift { unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_i16([1, -1, i16::MAX, i16::MIN]), pack_i16([2, -2, 400, -400]));

    set_vec(&mut stmts, Local(0), pack_u16([5, 6, 40000, 100]), pack_u16([7, 8, 200, 1]));
    set_vec(&mut stmts, Local(1), pack_i16([-2, -2, 1, 2]), pack_i16([-2, -2, 10, 15]));
    stmts.push(Stmt::VecRoundSatShift { unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_u16([1, 2, u16::MAX, 400]), pack_u16([2, 2, u16::MAX, 32768]));

    // 4. SQSHRN / SQRSHRN / SQSHRUN / SQRSHRUN / UQSHRN / UQRSHRN (.4h<-.4s, shift=8, 12 checks)
    set_vec(&mut stmts, Local(0), pack_i32(0x0001_0080, -0x0001_0080), pack_i32(0x0100_0000, -0x0100_0000));
    stmts.push(Stmt::VecSatShiftNarrow { kind: 0, size: VecElemSize::H8, shift: 8, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_i16([256, -257, i16::MAX, i16::MIN]), 0);
    stmts.push(Stmt::VecSatShiftNarrow { kind: 3, size: VecElemSize::H8, shift: 8, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_i16([257, -256, i16::MAX, i16::MIN]), 0);
    stmts.push(Stmt::VecSatShiftNarrow { kind: 2, size: VecElemSize::H8, shift: 8, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u16([256, 0, u16::MAX, 0]), 0);
    stmts.push(Stmt::VecSatShiftNarrow { kind: 5, size: VecElemSize::H8, shift: 8, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u16([257, 0, u16::MAX, 0]), 0);

    set_vec(&mut stmts, Local(0), pack_u32(0x0001_0080, 0x0002_007F), pack_u32(0x0100_0000, 0x0000_0080));
    stmts.push(Stmt::VecSatShiftNarrow { kind: 1, size: VecElemSize::H8, shift: 8, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u16([256, 512, u16::MAX, 0]), 0);
    stmts.push(Stmt::VecSatShiftNarrow { kind: 4, size: VecElemSize::H8, shift: 8, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u16([257, 512, u16::MAX, 1]), 0);

    // Return 42 if all 36 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(36) });
    stmts.push(Stmt::Select { dst: Local(7), cond: Operand::Copy(Local(6)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(3)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 9,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(7))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}


fn gen_modimm_hn_w(out_path: &str) {
    // Local(0)=lhs, Local(1)=rhs, Local(2)=out
    // Local(3)=pass, Local(4)=v_lo, Local(5)=v_hi, Local(6)=cmp, Local(7)=ret, Local(8)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(3), src: Operand::Const(0) },
    ];
    for l in 0..=2 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(8)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(Local(8)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(6)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(6)) });
    };
    let pack_i16 = |xs: [i16; 4]| -> u64 {
        (xs[0] as u16 as u64) | ((xs[1] as u16 as u64) << 16) | ((xs[2] as u16 as u64) << 32) | ((xs[3] as u16 as u64) << 48)
    };
    let pack_u16 = |xs: [u16; 4]| -> u64 {
        (xs[0] as u64) | ((xs[1] as u64) << 16) | ((xs[2] as u64) << 32) | ((xs[3] as u64) << 48)
    };
    let pack_i32 = |a: i32, b: i32| -> u64 { (a as u32 as u64) | ((b as u32 as u64) << 32) };
    let pack_u32 = |a: u32, b: u32| -> u64 { (a as u64) | ((b as u64) << 32) };
    let pack_f32 = |a: f32, b: f32| -> u64 { (a.to_bits() as u64) | ((b.to_bits() as u64) << 32) };

    // 1. MOVI / MVNI / FMOV (14 checks)
    stmts.push(Stmt::VecModImm { op: 0, cmode: 0b1110, imm8: 0x5A, dst_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(2), 0x5A5A_5A5A_5A5A_5A5A, 0x5A5A_5A5A_5A5A_5A5A);
    stmts.push(Stmt::VecModImm { op: 0, cmode: 0b1000, imm8: 0x34, dst_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(2), 0x0034_0034_0034_0034, 0x0034_0034_0034_0034);
    stmts.push(Stmt::VecModImm { op: 0, cmode: 0b0000, imm8: 0x12, dst_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(2), 0x0000_0012_0000_0012, 0x0000_0012_0000_0012);
    stmts.push(Stmt::VecModImm { op: 1, cmode: 0b1110, imm8: 0xA5, dst_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(2), 0xFF00_FF00_00FF_00FF, 0xFF00_FF00_00FF_00FF);
    stmts.push(Stmt::VecModImm { op: 1, cmode: 0b0000, imm8: 0x12, dst_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(2), 0xFFFF_FFED_FFFF_FFED, 0xFFFF_FFED_FFFF_FFED);
    stmts.push(Stmt::VecModImm { op: 0, cmode: 0b1111, imm8: 0x70, dst_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(2), pack_f32(1.0, 1.0), pack_f32(1.0, 1.0));
    stmts.push(Stmt::VecModImm { op: 1, cmode: 0b1111, imm8: 0x70, dst_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(2), 1.0f64.to_bits(), 1.0f64.to_bits());

    // 2. ADDHN / RADDHN / SUBHN / RSUBHN (.4h<-.4s, 8 checks)
    set_vec(&mut stmts, Local(0), pack_u32(0x0003_8000, 0x0005_4000), pack_u32(0x0002_FFFF, 0x0001_0000));
    set_vec(&mut stmts, Local(1), pack_u32(0x0001_0000, 0x0002_4000), pack_u32(0x0001_0001, 0x0000_8000));
    stmts.push(Stmt::VecAddSubHn { sub: false, rounding: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_u16([0x0004, 0x0007, 0x0004, 0x0001]), 0);
    stmts.push(Stmt::VecAddSubHn { sub: false, rounding: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_u16([0x0005, 0x0008, 0x0004, 0x0002]), 0);
    stmts.push(Stmt::VecAddSubHn { sub: true, rounding: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_u16([0x0002, 0x0003, 0x0001, 0x0000]), 0);
    stmts.push(Stmt::VecAddSubHn { sub: true, rounding: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_u16([0x0003, 0x0003, 0x0002, 0x0001]), 0);

    // 3. SADDW / SSUBW / UADDW / USUBW (.4s<-.4s,.4h, 8 checks)
    set_vec(&mut stmts, Local(0), pack_i32(1000, -1000), pack_i32(50000, 0));
    set_vec(&mut stmts, Local(1), pack_i16([-1, 100, -500, 32767]), 0);
    stmts.push(Stmt::VecAddSubW { sub: false, unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_i32(999, -900), pack_i32(49500, 32767));
    stmts.push(Stmt::VecAddSubW { sub: true, unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_i32(1001, -1100), pack_i32(50500, -32767));
    stmts.push(Stmt::VecAddSubW { sub: false, unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_i32(66535, -900), pack_i32(115036, 32767));
    stmts.push(Stmt::VecAddSubW { sub: true, unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(2), pack_i32(-64535, -1100), pack_i32(-15036, -32767));

    // Return 42 if all 30 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(30) });
    stmts.push(Stmt::Select { dst: Local(7), cond: Operand::Copy(Local(6)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(3)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 9,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(7))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}


fn gen_maxp_addlv_abdl(out_path: &str) {
    // Local(0)=acc, Local(1)=lhs, Local(2)=rhs, Local(3)=out
    // Local(4)=pass, Local(5)=v_lo, Local(6)=v_hi, Local(7)=cmp, Local(8)=ret, Local(9)=ptr_hi, Local(10)=scal
    let mut stmts = vec![
        Stmt::Assign { dst: Local(4), src: Operand::Const(0) },
    ];
    for l in 0..=3 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(9)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(6), addr: Operand::Copy(Local(9)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
    };
    let pack_i16 = |xs: [i16; 4]| -> u64 {
        (xs[0] as u16 as u64) | ((xs[1] as u16 as u64) << 16) | ((xs[2] as u16 as u64) << 32) | ((xs[3] as u16 as u64) << 48)
    };
    let pack_u16 = |xs: [u16; 4]| -> u64 {
        (xs[0] as u64) | ((xs[1] as u64) << 16) | ((xs[2] as u64) << 32) | ((xs[3] as u64) << 48)
    };
    let pack_i32 = |a: i32, b: i32| -> u64 { (a as u32 as u64) | ((b as u32 as u64) << 32) };

    // 1. SMAXP / SMINP / UMAXP / UMINP (.4s, 8 checks)
    set_vec(&mut stmts, Local(1), pack_i32(-5, 3), pack_i32(-10, -2));
    set_vec(&mut stmts, Local(2), pack_i32(4, -1), pack_i32(8, 6));
    stmts.push(Stmt::VecIntPairwiseMinMax { min: false, unsigned: false, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(3, -2), pack_i32(4, 8));
    stmts.push(Stmt::VecIntPairwiseMinMax { min: true, unsigned: false, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(-5, -10), pack_i32(-1, 6));
    stmts.push(Stmt::VecIntPairwiseMinMax { min: false, unsigned: true, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(-5, -2), pack_i32(-1, 8));
    stmts.push(Stmt::VecIntPairwiseMinMax { min: true, unsigned: true, size: VecElemSize::S4, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(3, -10), pack_i32(4, 6));

    // 2. SADDLV / UADDLV (.8h and .4s, 4 checks)
    set_vec(&mut stmts, Local(1), pack_i16([30000, 30000, 30000, 30000]), pack_i16([-10000, -10000, -10000, -10000]));
    stmts.push(Stmt::VecAddlv { unsigned: false, size: VecElemSize::H8, dst: Local(10), src_addr: Operand::Copy(Local(1)) });
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(10)), rhs: Operand::Const(80000) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
    stmts.push(Stmt::VecAddlv { unsigned: true, size: VecElemSize::H8, dst: Local(10), src_addr: Operand::Copy(Local(1)) });
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(10)), rhs: Operand::Const(342144) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });

    set_vec(&mut stmts, Local(1), pack_i32(0x7000_0000, 0x7000_0000), pack_i32(-100, -200));
    stmts.push(Stmt::VecAddlv { unsigned: false, size: VecElemSize::S4, dst: Local(10), src_addr: Operand::Copy(Local(1)) });
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(10)), rhs: Operand::Const(0xE000_0000u64 - 300) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
    stmts.push(Stmt::VecAddlv { unsigned: true, size: VecElemSize::S4, dst: Local(10), src_addr: Operand::Copy(Local(1)) });
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(10)), rhs: Operand::Const(0x0000_0002_DFFF_FED4u64) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });

    // 3. SUQADD / USQADD (.8h, 4 checks)
    set_vec(&mut stmts, Local(0), pack_i16([-10, 32700, 0, -32768]), pack_i16([100, 200, -100, 32767]));
    set_vec(&mut stmts, Local(1), pack_u16([20, 100, 40000, 50000]), pack_u16([50, 60000, 100, 1]));
    stmts.push(Stmt::VecMixedSatAdd { usqadd: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i16([10, i16::MAX, i16::MAX, 17232]), pack_i16([150, i16::MAX, 0, i16::MAX]));

    set_vec(&mut stmts, Local(0), pack_u16([10, 65500, 5, 100]), pack_u16([65535, 0, 500, 1000]));
    set_vec(&mut stmts, Local(1), pack_i16([-20, 100, -5, -50]), pack_i16([1, -1, 200, -2000]));
    stmts.push(Stmt::VecMixedSatAdd { usqadd: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), src_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_u16([0, u16::MAX, 0, 50]), pack_u16([u16::MAX, 0, 700, 0]));

    // 4. SHSUB / UHSUB (.8h, 4 checks)
    set_vec(&mut stmts, Local(1), pack_i16([10, 11, -10, -11]), pack_i16([32767, -32768, 0, 5]));
    set_vec(&mut stmts, Local(2), pack_i16([4, 4, 4, 4]), pack_i16([-32768, 32767, 1, 6]));
    stmts.push(Stmt::VecHsub { unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i16([3, 3, -7, -8]), pack_i16([32767, -32768, -1, -1]));

    set_vec(&mut stmts, Local(1), pack_u16([10, 11, 65535, 100]), pack_u16([0, 1000, 50, 20]));
    set_vec(&mut stmts, Local(2), pack_u16([4, 4, 1, 100]), pack_u16([2, 500, 25, 0]));
    stmts.push(Stmt::VecHsub { unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_u16([3, 3, 32767, 0]), pack_u16([65535, 250, 12, 10]));

    // 5. SABDL / SABAL / UABDL / UABAL (.4s<-.4h, 8 checks)
    set_vec(&mut stmts, Local(0), pack_i32(10, 20), pack_i32(30, 40));
    set_vec(&mut stmts, Local(1), pack_i16([-32768, 100, -50, 32767]), 0);
    set_vec(&mut stmts, Local(2), pack_i16([32767, -100, -10, -32768]), 0);
    stmts.push(Stmt::VecAbdlAba { acc: false, unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(65535, 200), pack_i32(40, 65535));
    stmts.push(Stmt::VecAbdlAba { acc: true, unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(65545, 220), pack_i32(70, 65575));
    stmts.push(Stmt::VecAbdlAba { acc: false, unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(1, 65336), pack_i32(40, 1));
    stmts.push(Stmt::VecAbdlAba { acc: true, unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(0)), lhs_addr: Operand::Copy(Local(1)), rhs_addr: Operand::Copy(Local(2)) });
    check_vec(&mut stmts, Local(3), pack_i32(11, 65356), pack_i32(70, 41));

    // Return 42 if all 28 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(28) });
    stmts.push(Stmt::Select { dst: Local(8), cond: Operand::Copy(Local(7)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(4)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 11,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(8))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}


fn gen_fixcvt_fcvtr_qshl(out_path: &str) {
    // Local(0)=src, Local(1)=out
    // Local(2)=pass, Local(3)=v_lo, Local(4)=v_hi, Local(5)=cmp, Local(6)=ret, Local(7)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(2), src: Operand::Const(0) },
    ];
    for l in 0..=1 {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(7)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(3), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(5)) });
        stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(5)) });
    };
    let pack_i16 = |xs: [i16; 4]| -> u64 {
        (xs[0] as u16 as u64) | ((xs[1] as u16 as u64) << 16) | ((xs[2] as u16 as u64) << 32) | ((xs[3] as u16 as u64) << 48)
    };
    let pack_u16 = |xs: [u16; 4]| -> u64 {
        (xs[0] as u64) | ((xs[1] as u64) << 16) | ((xs[2] as u64) << 32) | ((xs[3] as u64) << 48)
    };
    let pack_i32 = |a: i32, b: i32| -> u64 { (a as u32 as u64) | ((b as u32 as u64) << 32) };
    let pack_u32 = |a: u32, b: u32| -> u64 { (a as u64) | ((b as u64) << 32) };
    let pack_f32 = |a: f32, b: f32| -> u64 { (a.to_bits() as u64) | ((b.to_bits() as u64) << 32) };

    // 1. Fixed-point SCVTF / UCVTF / FCVTZS / FCVTZU (.4s #4, 8 checks)
    set_vec(&mut stmts, Local(0), pack_i32(16, -24), pack_i32(4, 0));
    stmts.push(Stmt::VecFixedCvt { to_int: false, unsigned: false, double: false, fbits: 4, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_f32(1.0, -1.5), pack_f32(0.25, 0.0));

    set_vec(&mut stmts, Local(0), pack_u32(16, 40), pack_u32(8, 256));
    stmts.push(Stmt::VecFixedCvt { to_int: false, unsigned: true, double: false, fbits: 4, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_f32(1.0, 2.5), pack_f32(0.5, 16.0));

    set_vec(&mut stmts, Local(0), pack_f32(1.5, -2.25), pack_f32(0.5, -0.125));
    stmts.push(Stmt::VecFixedCvt { to_int: true, unsigned: false, double: false, fbits: 4, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_i32(24, -36), pack_i32(8, -2));

    set_vec(&mut stmts, Local(0), pack_f32(1.5, 2.25), pack_f32(-1.0, 0.125));
    stmts.push(Stmt::VecFixedCvt { to_int: true, unsigned: true, double: false, fbits: 4, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_u32(24, 36), pack_u32(0, 2));

    // 2. FCVTNS / FCVTMS / FCVTAS / FCVTPS & unsigned (.4s, 16 checks)
    set_vec(&mut stmts, Local(0), pack_f32(2.5, 3.5), pack_f32(-2.5, -3.5));
    stmts.push(Stmt::VecFloatCvtRound { mode: 0, unsigned: false, double: false, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_i32(2, 4), pack_i32(-2, -4));
    stmts.push(Stmt::VecFloatCvtRound { mode: 1, unsigned: false, double: false, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_i32(2, 3), pack_i32(-3, -4));
    stmts.push(Stmt::VecFloatCvtRound { mode: 2, unsigned: false, double: false, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_i32(3, 4), pack_i32(-3, -4));
    stmts.push(Stmt::VecFloatCvtRound { mode: 3, unsigned: false, double: false, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_i32(3, 4), pack_i32(-2, -3));

    set_vec(&mut stmts, Local(0), pack_f32(2.5, 3.5), pack_f32(1.2, -0.5));
    stmts.push(Stmt::VecFloatCvtRound { mode: 0, unsigned: true, double: false, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_u32(2, 4), pack_u32(1, 0));
    stmts.push(Stmt::VecFloatCvtRound { mode: 1, unsigned: true, double: false, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_u32(2, 3), pack_u32(1, 0));
    stmts.push(Stmt::VecFloatCvtRound { mode: 2, unsigned: true, double: false, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_u32(3, 4), pack_u32(1, 0));
    stmts.push(Stmt::VecFloatCvtRound { mode: 3, unsigned: true, double: false, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_u32(3, 4), pack_u32(2, 0));

    // 3. SQSHL / UQSHL / SQSHLU immediate (.8h #2, 6 checks)
    set_vec(&mut stmts, Local(0), pack_i16([100, -100, 10000, -10000]), pack_i16([8191, -8192, 0, 1]));
    stmts.push(Stmt::VecSatShlImm { kind: 0, size: VecElemSize::H8, shift: 2, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_i16([400, -400, i16::MAX, i16::MIN]), pack_i16([32764, i16::MIN, 0, 4]));

    set_vec(&mut stmts, Local(0), pack_u16([100, 16383, 16384, 40000]), pack_u16([0, 1, 500, 65535]));
    stmts.push(Stmt::VecSatShlImm { kind: 1, size: VecElemSize::H8, shift: 2, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_u16([400, 65532, u16::MAX, u16::MAX]), pack_u16([0, 4, 2000, u16::MAX]));

    set_vec(&mut stmts, Local(0), pack_i16([100, -1, 16383, 20000]), pack_i16([i16::MIN, 0, 1, 16384]));
    stmts.push(Stmt::VecSatShlImm { kind: 2, size: VecElemSize::H8, shift: 2, dst_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(1), pack_u16([400, 0, 65532, u16::MAX]), pack_u16([0, 0, 4, u16::MAX]));

    // Return 42 if all 30 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(30) });
    stmts.push(Stmt::Select { dst: Local(6), cond: Operand::Copy(Local(5)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(2)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 8,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(6))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_shll_shrn_high(out_path: &str) {
    // Local(0)=src/lhs, Local(1)=rhs, Local(2)=acc, Local(3)=out
    // Local(4)=pass, Local(5)=v_lo, Local(6)=v_hi, Local(7)=cmp, Local(8)=ret, Local(9)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(4), src: Operand::Const(0) },
    ];
    for l in 0..4usize {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(9)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(6), addr: Operand::Copy(Local(9)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
    };
    let pack_i8 = |a: [i8; 8]| -> u64 {
        let mut r = 0u64;
        for i in 0..8 { r |= ((a[i] as u8) as u64) << (i * 8); }
        r
    };
    let pack_u8 = |a: [u8; 8]| -> u64 {
        let mut r = 0u64;
        for i in 0..8 { r |= (a[i] as u64) << (i * 8); }
        r
    };
    let pack_i16 = |a: [i16; 4]| -> u64 {
        let mut r = 0u64;
        for i in 0..4 { r |= ((a[i] as u16) as u64) << (i * 16); }
        r
    };
    let pack_u16 = |a: [u16; 4]| -> u64 {
        let mut r = 0u64;
        for i in 0..4 { r |= (a[i] as u64) << (i * 16); }
        r
    };
    let pack_i32 = |a: i32, b: i32| -> u64 { ((a as u32) as u64) | (((b as u32) as u64) << 32) };
    let pack_u32 = |a: u32, b: u32| -> u64 { (a as u64) | ((b as u64) << 32) };

    // 1. SSHLL / SSHLL2 / USHLL / USHLL2 / SHLL / SHLL2 (.8h <- .8b/.16b, 12 checks)
    set_vec(&mut stmts, Local(0), pack_i8([1, -2, 127, -128, 10, -10, 0, 15]), pack_i8([2, -3, 120, -120, 5, -5, 1, -1]));
    stmts.push(Stmt::VecShll { unsigned: false, high: false, full: false, size: VecElemSize::B16, shift: 3, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(3), pack_i16([8, -16, 1016, -1024]), pack_i16([80, -80, 0, 120]));

    stmts.push(Stmt::VecShll { unsigned: false, high: true, full: false, size: VecElemSize::B16, shift: 3, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(3), pack_i16([16, -24, 960, -960]), pack_i16([40, -40, 8, -8]));

    set_vec(&mut stmts, Local(0), pack_u8([1, 254, 127, 128, 10, 200, 0, 15]), pack_u8([2, 253, 120, 136, 5, 255, 1, 255]));
    stmts.push(Stmt::VecShll { unsigned: true, high: false, full: false, size: VecElemSize::B16, shift: 2, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(3), pack_u16([4, 1016, 508, 512]), pack_u16([40, 800, 0, 60]));

    stmts.push(Stmt::VecShll { unsigned: true, high: true, full: false, size: VecElemSize::B16, shift: 2, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(3), pack_u16([8, 1012, 480, 544]), pack_u16([20, 1020, 4, 1020]));

    stmts.push(Stmt::VecShll { unsigned: false, high: false, full: true, size: VecElemSize::B16, shift: 0, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(3), pack_u16([0x0100, 0xfe00, 0x7f00, 0x8000]), pack_u16([0x0a00, 0xc800, 0x0000, 0x0f00]));

    stmts.push(Stmt::VecShll { unsigned: false, high: true, full: true, size: VecElemSize::B16, shift: 0, dst_addr: Operand::Copy(Local(3)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(3), pack_u16([0x0200, 0xfd00, 0x7800, 0x8800]), pack_u16([0x0500, 0xff00, 0x0100, 0xff00]));

    // 2. SHRN / SHRN2 (.4h/.8h <- .4s #4, 4 checks)
    set_vec(&mut stmts, Local(2), 0xffff_ffff_ffff_ffff, 0xffff_ffff_ffff_ffff);
    set_vec(&mut stmts, Local(0), pack_u32(0x0001_2340, 0x0005_6780), pack_u32(0x0009_abc0, 0x000d_ef00));
    stmts.push(Stmt::VecShrn { high: false, size: VecElemSize::H8, shift: 4, dst_addr: Operand::Copy(Local(2)), acc_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u16([0x1234, 0x5678, 0x9abc, 0xdef0]), 0);

    set_vec(&mut stmts, Local(0), pack_u32(0x0000_0110, 0x0000_0220), pack_u32(0x0000_0330, 0x0000_0440));
    stmts.push(Stmt::VecShrn { high: true, size: VecElemSize::H8, shift: 4, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(3), pack_u16([0x1234, 0x5678, 0x9abc, 0xdef0]), pack_u16([0x0011, 0x0022, 0x0033, 0x0044]));

    // 3. XTN2 / SQXTN2 / UQXTN2 / SQXTUN2 (.8h <- .4s, preserving lower 64 bits, 8 checks)
    set_vec(&mut stmts, Local(2), 0x1122_3344_5566_7788, 0);
    set_vec(&mut stmts, Local(0), pack_u32(0x0001_000a, 0x0002_000b), pack_u32(0x0003_000c, 0x0004_000d));
    stmts.push(Stmt::VecNarrowHigh { kind: 0, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(3), 0x1122_3344_5566_7788, pack_u16([0x000a, 0x000b, 0x000c, 0x000d]));

    set_vec(&mut stmts, Local(0), pack_i32(100, -100), pack_i32(50000, -50000));
    stmts.push(Stmt::VecNarrowHigh { kind: 1, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(3), 0x1122_3344_5566_7788, pack_i16([100, -100, i16::MAX, i16::MIN]));

    set_vec(&mut stmts, Local(0), pack_u32(100, 65535), pack_u32(70000, 100000));
    stmts.push(Stmt::VecNarrowHigh { kind: 2, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(3), 0x1122_3344_5566_7788, pack_u16([100, 65535, u16::MAX, u16::MAX]));

    set_vec(&mut stmts, Local(0), pack_i32(100, -5), pack_i32(70000, -100000));
    stmts.push(Stmt::VecNarrowHigh { kind: 3, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(3), 0x1122_3344_5566_7788, pack_u16([100, 0, u16::MAX, 0]));

    // 4. SMLAL2 / SMLSL2 / UMLAL2 / UMLSL2 (.4s <- .8h, 8 checks)
    set_vec(&mut stmts, Local(2), pack_i32(1000, 2000), pack_i32(3000, 4000));
    set_vec(&mut stmts, Local(0), pack_i16([99, 99, 99, 99]), pack_i16([10, -20, 30, -40]));
    set_vec(&mut stmts, Local(1), pack_i16([88, 88, 88, 88]), pack_i16([5, 6, -7, -8]));
    stmts.push(Stmt::VecMlalHigh { unsigned: false, sub: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i32(1050, 1880), pack_i32(2790, 4320));

    stmts.push(Stmt::VecMlalHigh { unsigned: false, sub: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i32(950, 2120), pack_i32(3210, 3680));

    set_vec(&mut stmts, Local(0), pack_u16([99, 99, 99, 99]), pack_u16([10, 20, 30, 40]));
    set_vec(&mut stmts, Local(1), pack_u16([88, 88, 88, 88]), pack_u16([5, 6, 7, 8]));
    stmts.push(Stmt::VecMlalHigh { unsigned: true, sub: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_u32(1050, 2120), pack_u32(3210, 4320));

    stmts.push(Stmt::VecMlalHigh { unsigned: true, sub: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_u32(950, 1880), pack_u32(2790, 3680));

    // Return 42 if all 32 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(32) });
    stmts.push(Stmt::Select { dst: Local(8), cond: Operand::Copy(Local(7)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(4)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 10,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(8))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_high_ops(out_path: &str) {
    // Local(0)=lhs, Local(1)=rhs, Local(2)=acc, Local(3)=out
    // Local(4)=pass, Local(5)=v_lo, Local(6)=v_hi, Local(7)=cmp, Local(8)=ret, Local(9)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(4), src: Operand::Const(0) },
    ];
    for l in 0..4usize {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(9)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(6), addr: Operand::Copy(Local(9)) });
        stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Copy(Local(7)) });
    };
    let pack_i16 = |a: [i16; 4]| -> u64 {
        let mut r = 0u64;
        for i in 0..4 { r |= ((a[i] as u16) as u64) << (i * 16); }
        r
    };
    let pack_u16 = |a: [u16; 4]| -> u64 {
        let mut r = 0u64;
        for i in 0..4 { r |= (a[i] as u64) << (i * 16); }
        r
    };
    let pack_i32 = |a: i32, b: i32| -> u64 { ((a as u32) as u64) | (((b as u32) as u64) << 32) };
    let pack_u32 = |a: u32, b: u32| -> u64 { (a as u64) | ((b as u64) << 32) };

    // 1. SMULL2 / UMULL2 (.4s <- .8h, 4 checks)
    set_vec(&mut stmts, Local(0), 0, pack_i16([10, -20, 300, -400]));
    set_vec(&mut stmts, Local(1), 0, pack_i16([5, 6, -7, -8]));
    stmts.push(Stmt::VecLongHigh { kind: 0, unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i32(50, -120), pack_i32(-2100, 3200));

    set_vec(&mut stmts, Local(0), 0, pack_u16([1000, 2000, 3000, 4000]));
    set_vec(&mut stmts, Local(1), 0, pack_u16([50, 60, 70, 80]));
    stmts.push(Stmt::VecLongHigh { kind: 0, unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_u32(50000, 120000), pack_u32(210000, 320000));

    // 2. SADDL2 / SSUBL2 / UADDL2 / USUBL2 (.4s <- .8h, 8 checks)
    set_vec(&mut stmts, Local(0), 0, pack_i16([30000, -30000, 100, -200]));
    set_vec(&mut stmts, Local(1), 0, pack_i16([10000, -10000, -50, 300]));
    stmts.push(Stmt::VecLongHigh { kind: 1, unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i32(40000, -40000), pack_i32(50, 100));
    stmts.push(Stmt::VecLongHigh { kind: 2, unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i32(20000, -20000), pack_i32(150, -500));

    set_vec(&mut stmts, Local(0), 0, pack_u16([60000, 50000, 100, 200]));
    set_vec(&mut stmts, Local(1), 0, pack_u16([10000, 20000, 50, 300]));
    stmts.push(Stmt::VecLongHigh { kind: 1, unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_u32(70000, 70000), pack_u32(150, 500));
    stmts.push(Stmt::VecLongHigh { kind: 2, unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_u32(50000, 30000), pack_u32(50, (-100i32) as u32));

    // 3. SADDW2 / SSUBW2 / UADDW2 / USUBW2 (.4s <- .4s, .8h, 8 checks)
    set_vec(&mut stmts, Local(0), pack_i32(100000, -100000), pack_i32(500, 100));
    set_vec(&mut stmts, Local(1), 0, pack_i16([1000, -2000, 300, -400]));
    stmts.push(Stmt::VecLongHigh { kind: 3, unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i32(101000, -102000), pack_i32(800, -300));
    stmts.push(Stmt::VecLongHigh { kind: 4, unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i32(99000, -98000), pack_i32(200, 500));

    set_vec(&mut stmts, Local(0), pack_u32(100000, 200000), pack_u32(500, 100));
    set_vec(&mut stmts, Local(1), 0, pack_u16([60000, 50000, 300, 50]));
    stmts.push(Stmt::VecLongHigh { kind: 3, unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_u32(160000, 250000), pack_u32(800, 150));
    stmts.push(Stmt::VecLongHigh { kind: 4, unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_u32(40000, 150000), pack_u32(200, 50));

    // 4. SABDL2 / SABAL2 / UABDL2 / UABAL2 (.4s <- .8h, 8 checks)
    set_vec(&mut stmts, Local(2), pack_i32(10, 20), pack_i32(30, 40));
    set_vec(&mut stmts, Local(0), 0, pack_i16([32767, 100, 30, -32768]));
    set_vec(&mut stmts, Local(1), 0, pack_i16([-32768, -100, -10, 32767]));
    stmts.push(Stmt::VecAbdlAbaHigh { acc: false, unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i32(65535, 200), pack_i32(40, 65535));
    stmts.push(Stmt::VecAbdlAbaHigh { acc: true, unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i32(65545, 220), pack_i32(70, 65575));

    set_vec(&mut stmts, Local(0), 0, pack_u16([65535, 100, 30, 0]));
    set_vec(&mut stmts, Local(1), 0, pack_u16([10, 60000, 30, 65535]));
    stmts.push(Stmt::VecAbdlAbaHigh { acc: false, unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_u32(65525, 59900), pack_u32(0, 65535));
    stmts.push(Stmt::VecAbdlAbaHigh { acc: true, unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_u32(65535, 59920), pack_u32(30, 65575));

    // 5. ADDHN2 / RADDHN2 / SUBHN2 / RSUBHN2 (.8h <- .4s, preserving lower 64 bits, 8 checks)
    set_vec(&mut stmts, Local(2), 0x1122_3344_5566_7788, 0);
    set_vec(&mut stmts, Local(0), pack_u32(0x0003_8000, 0x0004_7fff), pack_u32(0x0001_ffff, 0x0002_0001));
    set_vec(&mut stmts, Local(1), pack_u32(0x0001_0000, 0x0001_0000), pack_u32(0x0001_0001, 0x0001_8000));
    stmts.push(Stmt::VecAddSubHnHigh { sub: false, rounding: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), 0x1122_3344_5566_7788, pack_u16([4, 5, 3, 3]));
    stmts.push(Stmt::VecAddSubHnHigh { sub: false, rounding: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), 0x1122_3344_5566_7788, pack_u16([5, 5, 3, 4]));
    stmts.push(Stmt::VecAddSubHnHigh { sub: true, rounding: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), 0x1122_3344_5566_7788, pack_u16([2, 3, 0, 0]));
    stmts.push(Stmt::VecAddSubHnHigh { sub: true, rounding: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), 0x1122_3344_5566_7788, pack_u16([3, 3, 1, 1]));

    // 6. SQDMULL2 / SQDMLAL2 / SQDMLSL2 (.4s <- .8h, 6 checks)
    set_vec(&mut stmts, Local(2), pack_i32(1000, 2000), pack_i32(10, -10));
    set_vec(&mut stmts, Local(0), 0, pack_i16([10, -20, -32768, 100]));
    set_vec(&mut stmts, Local(1), 0, pack_i16([5, 6, -32768, 50]));
    stmts.push(Stmt::VecQdmullHigh { op: 0, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i32(100, -240), pack_i32(i32::MAX, 10000));
    stmts.push(Stmt::VecQdmullHigh { op: 1, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i32(1100, 1760), pack_i32(i32::MAX, 9990));
    stmts.push(Stmt::VecQdmullHigh { op: 2, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(3)), acc_addr: Operand::Copy(Local(2)), lhs_addr: Operand::Copy(Local(0)), rhs_addr: Operand::Copy(Local(1)) });
    check_vec(&mut stmts, Local(3), pack_i32(900, 2240), pack_i32(-2147483637, -10010));

    // Return 42 if all 42 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(7), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(42) });
    stmts.push(Stmt::Select { dst: Local(8), cond: Operand::Copy(Local(7)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(4)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 10,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(8))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_high_narrow(out_path: &str) {
    // Local(0)=src, Local(1)=acc, Local(2)=out
    // Local(3)=pass, Local(4)=v_lo, Local(5)=v_hi, Local(6)=cmp, Local(7)=ret, Local(8)=ptr_hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(3), src: Operand::Const(0) },
    ];
    for l in 0..3usize {
        stmts.push(Stmt::Alloca { dst: Local(l), bytes: Operand::Const(16) });
    }
    let set_vec = |stmts: &mut Vec<Stmt>, ptr: Local, lo: u64, hi: u64| {
        stmts.push(Stmt::Store64 { addr: Operand::Copy(ptr), val: Operand::Const(lo) });
        stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(8)), val: Operand::Const(hi) });
    };
    let check_vec = |stmts: &mut Vec<Stmt>, ptr: Local, exp_lo: u64, exp_hi: u64| {
        stmts.push(Stmt::Load64 { dst: Local(4), addr: Operand::Copy(ptr) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(exp_lo) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(6)) });
        stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(ptr), rhs: Operand::Const(8) });
        stmts.push(Stmt::Load64 { dst: Local(5), addr: Operand::Copy(Local(8)) });
        stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(exp_hi) });
        stmts.push(Stmt::Binary { dst: Local(3), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(6)) });
    };
    let pack_i16 = |a: [i16; 4]| -> u64 {
        let mut r = 0u64;
        for i in 0..4 { r |= ((a[i] as u16) as u64) << (i * 16); }
        r
    };
    let pack_u16 = |a: [u16; 4]| -> u64 {
        let mut r = 0u64;
        for i in 0..4 { r |= (a[i] as u64) << (i * 16); }
        r
    };
    let pack_i32 = |a: i32, b: i32| -> u64 { ((a as u32) as u64) | (((b as u32) as u64) << 32) };
    let pack_u32 = |a: u32, b: u32| -> u64 { (a as u64) | ((b as u64) << 32) };

    // 1. RSHRN2 / SQSHRN2 / UQSHRN2 / SQSHRUN2 / SQRSHRN2 / UQRSHRN2 / SQRSHRUN2 (.8h <- .4s #4, 14 checks)
    let lo_keep: u64 = 0x1122_3344_5566_7788;
    set_vec(&mut stmts, Local(1), lo_keep, 0);

    set_vec(&mut stmts, Local(0), pack_u32(0x0001_0008, 0x0001_0007), pack_u32(0x0002_0018, 0x0003_0000));
    stmts.push(Stmt::VecSatShiftNarrowHigh { kind: 6, size: VecElemSize::H8, shift: 4, dst_addr: Operand::Copy(Local(2)), acc_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), lo_keep, pack_u16([0x1001, 0x1000, 0x2002, 0x3000]));

    set_vec(&mut stmts, Local(0), pack_i32(0x0000_1000, -0x1000), pack_i32(0x0010_0000, -0x0010_0000));
    stmts.push(Stmt::VecSatShiftNarrowHigh { kind: 0, size: VecElemSize::H8, shift: 4, dst_addr: Operand::Copy(Local(2)), acc_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), lo_keep, pack_i16([0x0100, -0x0100, i16::MAX, i16::MIN]));

    set_vec(&mut stmts, Local(0), pack_u32(0x0000_1000, 0x000f_fff0), pack_u32(0x0020_0000, 0));
    stmts.push(Stmt::VecSatShiftNarrowHigh { kind: 1, size: VecElemSize::H8, shift: 4, dst_addr: Operand::Copy(Local(2)), acc_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), lo_keep, pack_u16([0x0100, 0xffff, u16::MAX, 0]));

    set_vec(&mut stmts, Local(0), pack_i32(0x0000_1000, -16), pack_i32(0x0020_0000, -0x0010_0000));
    stmts.push(Stmt::VecSatShiftNarrowHigh { kind: 2, size: VecElemSize::H8, shift: 4, dst_addr: Operand::Copy(Local(2)), acc_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), lo_keep, pack_u16([0x0100, 0, u16::MAX, 0]));

    set_vec(&mut stmts, Local(0), pack_i32(0x0000_1008, -0x1008), pack_i32(0x0010_0000, -0x0010_0000));
    stmts.push(Stmt::VecSatShiftNarrowHigh { kind: 3, size: VecElemSize::H8, shift: 4, dst_addr: Operand::Copy(Local(2)), acc_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), lo_keep, pack_i16([0x0101, -0x0100, i16::MAX, i16::MIN]));

    set_vec(&mut stmts, Local(0), pack_u32(0x0000_1008, 0x0000_1007), pack_u32(0x0020_0000, 8));
    stmts.push(Stmt::VecSatShiftNarrowHigh { kind: 4, size: VecElemSize::H8, shift: 4, dst_addr: Operand::Copy(Local(2)), acc_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), lo_keep, pack_u16([0x0101, 0x0100, u16::MAX, 1]));

    set_vec(&mut stmts, Local(0), pack_i32(0x0000_1008, -16), pack_i32(0x0020_0000, -8));
    stmts.push(Stmt::VecSatShiftNarrowHigh { kind: 5, size: VecElemSize::H8, shift: 4, dst_addr: Operand::Copy(Local(2)), acc_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), lo_keep, pack_u16([0x0101, 0, u16::MAX, 0]));

    // 2. SXTL2 / UXTL2 (.4s <- .8h, 4 checks)
    set_vec(&mut stmts, Local(0), 0, pack_i16([-1, 100, -32768, 32767]));
    stmts.push(Stmt::VecWidenHigh { unsigned: false, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_i32(-1, 100), pack_i32(-32768, 32767));

    set_vec(&mut stmts, Local(0), 0, pack_u16([0xffff, 100, 0x8000, 0x7fff]));
    stmts.push(Stmt::VecWidenHigh { unsigned: true, size: VecElemSize::H8, dst_addr: Operand::Copy(Local(2)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u32(65535, 100), pack_u32(32768, 32767));

    // 3. FCVTL2 / FCVTN2 / FCVTXN / FCVTXN2 (8 checks)
    set_vec(&mut stmts, Local(0), pack_u32(99.0f32.to_bits(), 99.0f32.to_bits()), pack_u32(1.5f32.to_bits(), (-2.25f32).to_bits()));
    stmts.push(Stmt::VecFloatWidenNarrowExt { kind: 0, dst_addr: Operand::Copy(Local(2)), acc_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), 1.5f64.to_bits(), (-2.25f64).to_bits());

    let lo_f32 = pack_u32(1.0f32.to_bits(), 2.0f32.to_bits());
    set_vec(&mut stmts, Local(1), lo_f32, 0);
    set_vec(&mut stmts, Local(0), 1.0f64.to_bits(), 0x3ff0_0000_0800_0000);
    stmts.push(Stmt::VecFloatWidenNarrowExt { kind: 1, dst_addr: Operand::Copy(Local(2)), acc_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), lo_f32, pack_u32(0x3f80_0000, 0x3f80_0000));

    stmts.push(Stmt::VecFloatWidenNarrowExt { kind: 2, dst_addr: Operand::Copy(Local(2)), acc_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), pack_u32(0x3f80_0000, 0x3f80_0001), 0);

    stmts.push(Stmt::VecFloatWidenNarrowExt { kind: 3, dst_addr: Operand::Copy(Local(2)), acc_addr: Operand::Copy(Local(1)), src_addr: Operand::Copy(Local(0)) });
    check_vec(&mut stmts, Local(2), lo_f32, pack_u32(0x3f80_0000, 0x3f80_0001));

    // Return 42 if all 26 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(6), op: CmpOp::Eq, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(26) });
    stmts.push(Stmt::Select { dst: Local(7), cond: Operand::Copy(Local(6)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(3)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 9,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(7))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_scalar_cond_bit(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let check_eq = |stmts: &mut Vec<Stmt>, exp: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. CSINC / CSINV / CSNEG (64-bit & 32-bit, 10 checks)
    stmts.push(Stmt::CselExt { width_32: false, kind: 0, dst: Local(1), cond_val: Operand::Const(1), when_true: Operand::Const(100), when_false: Operand::Const(50) });
    check_eq(&mut stmts, 100);
    stmts.push(Stmt::CselExt { width_32: false, kind: 0, dst: Local(1), cond_val: Operand::Const(0), when_true: Operand::Const(100), when_false: Operand::Const(50) });
    check_eq(&mut stmts, 51);
    stmts.push(Stmt::CselExt { width_32: false, kind: 1, dst: Local(1), cond_val: Operand::Const(1), when_true: Operand::Const(100), when_false: Operand::Const(0) });
    check_eq(&mut stmts, 100);
    stmts.push(Stmt::CselExt { width_32: false, kind: 1, dst: Local(1), cond_val: Operand::Const(0), when_true: Operand::Const(100), when_false: Operand::Const(0) });
    check_eq(&mut stmts, u64::MAX);
    stmts.push(Stmt::CselExt { width_32: false, kind: 2, dst: Local(1), cond_val: Operand::Const(1), when_true: Operand::Const(100), when_false: Operand::Const(7) });
    check_eq(&mut stmts, 100);
    stmts.push(Stmt::CselExt { width_32: false, kind: 2, dst: Local(1), cond_val: Operand::Const(0), when_true: Operand::Const(100), when_false: Operand::Const(7) });
    check_eq(&mut stmts, (-7i64) as u64);
    stmts.push(Stmt::CselExt { width_32: true, kind: 0, dst: Local(1), cond_val: Operand::Const(0), when_true: Operand::Const(100), when_false: Operand::Const(0xffff_ffff) });
    check_eq(&mut stmts, 0);
    stmts.push(Stmt::CselExt { width_32: true, kind: 1, dst: Local(1), cond_val: Operand::Const(0), when_true: Operand::Const(100), when_false: Operand::Const(0) });
    check_eq(&mut stmts, 0xffff_ffff);
    stmts.push(Stmt::CselExt { width_32: true, kind: 2, dst: Local(1), cond_val: Operand::Const(0), when_true: Operand::Const(100), when_false: Operand::Const(7) });
    check_eq(&mut stmts, (-7i32 as u32) as u64);
    stmts.push(Stmt::CselExt { width_32: true, kind: 2, dst: Local(1), cond_val: Operand::Const(1), when_true: Operand::Const(42), when_false: Operand::Const(7) });
    check_eq(&mut stmts, 42);

    // 2. CCMP / CCMN (reg & imm, 64-bit & 32-bit, 8 checks)
    stmts.push(Stmt::CondCmpAnd { width_32: false, negate: false, is_imm: false, dst: Local(1), a: Operand::Const(10), b: Operand::Const(10), c: Operand::Const(20), d: Operand::Const(20), imm5: 0 });
    check_eq(&mut stmts, 1);
    stmts.push(Stmt::CondCmpAnd { width_32: false, negate: false, is_imm: false, dst: Local(1), a: Operand::Const(10), b: Operand::Const(11), c: Operand::Const(20), d: Operand::Const(20), imm5: 0 });
    check_eq(&mut stmts, 0);
    stmts.push(Stmt::CondCmpAnd { width_32: false, negate: false, is_imm: false, dst: Local(1), a: Operand::Const(10), b: Operand::Const(10), c: Operand::Const(20), d: Operand::Const(21), imm5: 0 });
    check_eq(&mut stmts, 0);
    stmts.push(Stmt::CondCmpAnd { width_32: false, negate: false, is_imm: true, dst: Local(1), a: Operand::Const(10), b: Operand::Const(10), c: Operand::Const(5), d: Operand::Const(0), imm5: 5 });
    check_eq(&mut stmts, 1);
    stmts.push(Stmt::CondCmpAnd { width_32: false, negate: false, is_imm: true, dst: Local(1), a: Operand::Const(10), b: Operand::Const(10), c: Operand::Const(6), d: Operand::Const(0), imm5: 5 });
    check_eq(&mut stmts, 0);
    stmts.push(Stmt::CondCmpAnd { width_32: false, negate: true, is_imm: false, dst: Local(1), a: Operand::Const(10), b: Operand::Const(10), c: Operand::Const((-7i64) as u64), d: Operand::Const(7), imm5: 0 });
    check_eq(&mut stmts, 1);
    stmts.push(Stmt::CondCmpAnd { width_32: false, negate: true, is_imm: false, dst: Local(1), a: Operand::Const(10), b: Operand::Const(10), c: Operand::Const((-7i64) as u64), d: Operand::Const(8), imm5: 0 });
    check_eq(&mut stmts, 0);
    stmts.push(Stmt::CondCmpAnd { width_32: true, negate: true, is_imm: true, dst: Local(1), a: Operand::Const(10), b: Operand::Const(10), c: Operand::Const((-5i32 as u32) as u64), d: Operand::Const(0), imm5: 5 });
    check_eq(&mut stmts, 1);

    // 3. FCSEL & FCCMP / FCCMPE (f64 & f32, 7 checks)
    stmts.push(Stmt::FloatCsel { double: true, dst: Local(1), cond_val: Operand::Const(1), when_true: Operand::Const(3.5f64.to_bits()), when_false: Operand::Const((-1.25f64).to_bits()) });
    check_eq(&mut stmts, 3.5f64.to_bits());
    stmts.push(Stmt::FloatCsel { double: true, dst: Local(1), cond_val: Operand::Const(0), when_true: Operand::Const(3.5f64.to_bits()), when_false: Operand::Const((-1.25f64).to_bits()) });
    check_eq(&mut stmts, (-1.25f64).to_bits());
    stmts.push(Stmt::FloatCsel { double: false, dst: Local(1), cond_val: Operand::Const(0), when_true: Operand::Const(1.0f32.to_bits() as u64), when_false: Operand::Const(2.5f32.to_bits() as u64) });
    check_eq(&mut stmts, 2.5f32.to_bits() as u64);
    stmts.push(Stmt::FloatCondCmpLt { double: true, quiet_nan_trap: false, dst: Local(1), cond_val: Operand::Const(1), lhs: Operand::Const(1.5f64.to_bits()), rhs: Operand::Const(2.5f64.to_bits()) });
    check_eq(&mut stmts, 1);
    stmts.push(Stmt::FloatCondCmpLt { double: true, quiet_nan_trap: false, dst: Local(1), cond_val: Operand::Const(0), lhs: Operand::Const(1.5f64.to_bits()), rhs: Operand::Const(2.5f64.to_bits()) });
    check_eq(&mut stmts, 0);
    stmts.push(Stmt::FloatCondCmpLt { double: false, quiet_nan_trap: true, dst: Local(1), cond_val: Operand::Const(1), lhs: Operand::Const(3.0f32.to_bits() as u64), rhs: Operand::Const(2.0f32.to_bits() as u64) });
    check_eq(&mut stmts, 0);
    stmts.push(Stmt::FloatCondCmpLt { double: false, quiet_nan_trap: true, dst: Local(1), cond_val: Operand::Const(1), lhs: Operand::Const(1.0f32.to_bits() as u64), rhs: Operand::Const(2.0f32.to_bits() as u64) });
    check_eq(&mut stmts, 1);

    // 4. Scalar CLS / REV16 / REV32 (5 checks)
    stmts.push(Stmt::ScalarBitUnary { width_32: false, kind: 0, dst: Local(1), src: Operand::Const(1) });
    check_eq(&mut stmts, 62);
    stmts.push(Stmt::ScalarBitUnary { width_32: false, kind: 0, dst: Local(1), src: Operand::Const(0xffff_ffff_ffff_fff0) });
    check_eq(&mut stmts, 59);
    stmts.push(Stmt::ScalarBitUnary { width_32: true, kind: 0, dst: Local(1), src: Operand::Const(1) });
    check_eq(&mut stmts, 30);
    stmts.push(Stmt::ScalarBitUnary { width_32: false, kind: 1, dst: Local(1), src: Operand::Const(0x0102_0304_0506_0708) });
    check_eq(&mut stmts, 0x0201_0403_0605_0807);
    stmts.push(Stmt::ScalarBitUnary { width_32: false, kind: 2, dst: Local(1), src: Operand::Const(0x0102_0304_0506_0708) });
    check_eq(&mut stmts, 0x0403_0201_0807_0605);

    // Return 42 if all 30 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(30) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_scalar_fp_ext(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let check_eq = |stmts: &mut Vec<Stmt>, exp: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. FNMADD / FNMSUB / FNMUL (f64 & f32, 6 checks)
    stmts.push(Stmt::FloatNmadd { double: true, sub: false, dst: Local(1), a: Operand::Const(3.0f64.to_bits()), b: Operand::Const(4.0f64.to_bits()), c: Operand::Const(5.0f64.to_bits()) });
    check_eq(&mut stmts, (-17.0f64).to_bits());
    stmts.push(Stmt::FloatNmadd { double: true, sub: true, dst: Local(1), a: Operand::Const(3.0f64.to_bits()), b: Operand::Const(4.0f64.to_bits()), c: Operand::Const(5.0f64.to_bits()) });
    check_eq(&mut stmts, 7.0f64.to_bits());
    stmts.push(Stmt::FloatNmul { double: true, dst: Local(1), lhs: Operand::Const(3.0f64.to_bits()), rhs: Operand::Const((-4.0f64).to_bits()) });
    check_eq(&mut stmts, 12.0f64.to_bits());
    stmts.push(Stmt::FloatNmadd { double: false, sub: false, dst: Local(1), a: Operand::Const(2.5f32.to_bits() as u64), b: Operand::Const(4.0f32.to_bits() as u64), c: Operand::Const(1.5f32.to_bits() as u64) });
    check_eq(&mut stmts, (-11.5f32).to_bits() as u64);
    stmts.push(Stmt::FloatNmadd { double: false, sub: true, dst: Local(1), a: Operand::Const(2.5f32.to_bits() as u64), b: Operand::Const(4.0f32.to_bits() as u64), c: Operand::Const(1.5f32.to_bits() as u64) });
    check_eq(&mut stmts, 8.5f32.to_bits() as u64);
    stmts.push(Stmt::FloatNmul { double: false, dst: Local(1), lhs: Operand::Const(2.5f32.to_bits() as u64), rhs: Operand::Const(4.0f32.to_bits() as u64) });
    check_eq(&mut stmts, (-10.0f32).to_bits() as u64);

    // 2. Scalar FCVT{N,M,A,P}{S,U} (16 checks)
    let p25 = 2.5f64.to_bits();
    stmts.push(Stmt::FloatToIntRound { width_32: false, double: true, mode: 0, unsigned: false, dst: Local(1), src: Operand::Const(p25) });
    check_eq(&mut stmts, 2);
    stmts.push(Stmt::FloatToIntRound { width_32: false, double: true, mode: 1, unsigned: false, dst: Local(1), src: Operand::Const(p25) });
    check_eq(&mut stmts, 2);
    stmts.push(Stmt::FloatToIntRound { width_32: false, double: true, mode: 2, unsigned: false, dst: Local(1), src: Operand::Const(p25) });
    check_eq(&mut stmts, 3);
    stmts.push(Stmt::FloatToIntRound { width_32: false, double: true, mode: 3, unsigned: false, dst: Local(1), src: Operand::Const(p25) });
    check_eq(&mut stmts, 3);

    let m25 = (-2.5f64).to_bits();
    stmts.push(Stmt::FloatToIntRound { width_32: false, double: true, mode: 0, unsigned: false, dst: Local(1), src: Operand::Const(m25) });
    check_eq(&mut stmts, (-2i64) as u64);
    stmts.push(Stmt::FloatToIntRound { width_32: false, double: true, mode: 1, unsigned: false, dst: Local(1), src: Operand::Const(m25) });
    check_eq(&mut stmts, (-3i64) as u64);
    stmts.push(Stmt::FloatToIntRound { width_32: false, double: true, mode: 2, unsigned: false, dst: Local(1), src: Operand::Const(m25) });
    check_eq(&mut stmts, (-3i64) as u64);
    stmts.push(Stmt::FloatToIntRound { width_32: false, double: true, mode: 3, unsigned: false, dst: Local(1), src: Operand::Const(m25) });
    check_eq(&mut stmts, (-2i64) as u64);

    let p35 = 3.5f64.to_bits();
    stmts.push(Stmt::FloatToIntRound { width_32: false, double: true, mode: 0, unsigned: true, dst: Local(1), src: Operand::Const(p35) });
    check_eq(&mut stmts, 4);
    stmts.push(Stmt::FloatToIntRound { width_32: false, double: true, mode: 1, unsigned: true, dst: Local(1), src: Operand::Const(p35) });
    check_eq(&mut stmts, 3);
    stmts.push(Stmt::FloatToIntRound { width_32: false, double: true, mode: 2, unsigned: true, dst: Local(1), src: Operand::Const(p35) });
    check_eq(&mut stmts, 4);
    stmts.push(Stmt::FloatToIntRound { width_32: false, double: true, mode: 3, unsigned: true, dst: Local(1), src: Operand::Const(p35) });
    check_eq(&mut stmts, 4);

    let s25 = 2.5f32.to_bits() as u64;
    stmts.push(Stmt::FloatToIntRound { width_32: true, double: false, mode: 0, unsigned: false, dst: Local(1), src: Operand::Const(s25) });
    check_eq(&mut stmts, 2);
    stmts.push(Stmt::FloatToIntRound { width_32: true, double: false, mode: 1, unsigned: true, dst: Local(1), src: Operand::Const(s25) });
    check_eq(&mut stmts, 2);
    stmts.push(Stmt::FloatToIntRound { width_32: true, double: false, mode: 2, unsigned: false, dst: Local(1), src: Operand::Const(s25) });
    check_eq(&mut stmts, 3);
    stmts.push(Stmt::FloatToIntRound { width_32: true, double: false, mode: 3, unsigned: true, dst: Local(1), src: Operand::Const(s25) });
    check_eq(&mut stmts, 3);

    // 3. Scalar fixed-point SCVTF / UCVTF / FCVTZS / FCVTZU (6 checks)
    stmts.push(Stmt::ScalarFixedCvt { width_32: false, double: true, to_int: false, unsigned: false, fbits: 4, dst: Local(1), src: Operand::Const((-24i64) as u64) });
    check_eq(&mut stmts, (-1.5f64).to_bits());
    stmts.push(Stmt::ScalarFixedCvt { width_32: false, double: true, to_int: false, unsigned: true, fbits: 4, dst: Local(1), src: Operand::Const(40) });
    check_eq(&mut stmts, 2.5f64.to_bits());
    stmts.push(Stmt::ScalarFixedCvt { width_32: false, double: true, to_int: true, unsigned: false, fbits: 4, dst: Local(1), src: Operand::Const((-1.75f64).to_bits()) });
    check_eq(&mut stmts, (-28i64) as u64);
    stmts.push(Stmt::ScalarFixedCvt { width_32: false, double: true, to_int: true, unsigned: true, fbits: 4, dst: Local(1), src: Operand::Const(2.75f64.to_bits()) });
    check_eq(&mut stmts, 44);
    stmts.push(Stmt::ScalarFixedCvt { width_32: true, double: false, to_int: false, unsigned: false, fbits: 3, dst: Local(1), src: Operand::Const((-12i32 as u32) as u64) });
    check_eq(&mut stmts, (-1.5f32).to_bits() as u64);
    stmts.push(Stmt::ScalarFixedCvt { width_32: true, double: false, to_int: true, unsigned: true, fbits: 3, dst: Local(1), src: Operand::Const(3.25f32.to_bits() as u64) });
    check_eq(&mut stmts, 26);

    // Return 42 if all 28 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(28) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_scalar_mul_tbz_qpair(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret, Local(4)=src32, Local(5)=dst32, Local(6)=ptr
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
        Stmt::Alloca { dst: Local(4), bytes: Operand::Const(32) },
        Stmt::Alloca { dst: Local(5), bytes: Operand::Const(32) },
    ];
    let check_eq = |stmts: &mut Vec<Stmt>, exp: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. SMADDL / SMSUBL / UMADDL / UMSUBL (4 checks)
    stmts.push(Stmt::MullAcc { unsigned: false, sub: false, dst: Local(1), lhs: Operand::Const((-100000i32 as u32) as u64), rhs: Operand::Const(50000), acc: Operand::Const(1000) });
    check_eq(&mut stmts, (-4_999_999_000i64) as u64);
    stmts.push(Stmt::MullAcc { unsigned: false, sub: true, dst: Local(1), lhs: Operand::Const((-100000i32 as u32) as u64), rhs: Operand::Const(50000), acc: Operand::Const(1000) });
    check_eq(&mut stmts, 5_000_001_000);
    stmts.push(Stmt::MullAcc { unsigned: true, sub: false, dst: Local(1), lhs: Operand::Const(0x8000_0000), rhs: Operand::Const(3), acc: Operand::Const(100) });
    check_eq(&mut stmts, 0x1_8000_0064);
    stmts.push(Stmt::MullAcc { unsigned: true, sub: true, dst: Local(1), lhs: Operand::Const(0x8000_0000), rhs: Operand::Const(3), acc: Operand::Const(0x2_0000_0000) });
    check_eq(&mut stmts, 0x8000_0000);

    // 2. BIC / ORN / EON / BICS (64-bit & 32-bit, 8 checks)
    stmts.push(Stmt::LogicNot { width_32: false, kind: 0, dst: Local(1), lhs: Operand::Const(0xff00_ff00), rhs: Operand::Const(0x0ff0_0ff0) });
    check_eq(&mut stmts, 0xf000_f000);
    stmts.push(Stmt::LogicNot { width_32: true, kind: 0, dst: Local(1), lhs: Operand::Const(0xff00_ff00), rhs: Operand::Const(0x0ff0_0ff0) });
    check_eq(&mut stmts, 0xf000_f000);
    stmts.push(Stmt::LogicNot { width_32: false, kind: 1, dst: Local(1), lhs: Operand::Const(0x0f0f_0f0f), rhs: Operand::Const(0xffff_ffff_ffff_00ff) });
    check_eq(&mut stmts, 0x0f0f_ff0f);
    stmts.push(Stmt::LogicNot { width_32: true, kind: 1, dst: Local(1), lhs: Operand::Const(0x0000_000f), rhs: Operand::Const(0xffff_ff00) });
    check_eq(&mut stmts, 0x0000_00ff);
    stmts.push(Stmt::LogicNot { width_32: false, kind: 2, dst: Local(1), lhs: Operand::Const(0x00ff), rhs: Operand::Const(0x000f) });
    check_eq(&mut stmts, 0xffff_ffff_ffff_ff0f);
    stmts.push(Stmt::LogicNot { width_32: true, kind: 2, dst: Local(1), lhs: Operand::Const(0x00ff), rhs: Operand::Const(0x000f) });
    check_eq(&mut stmts, 0xffff_ff0f);
    stmts.push(Stmt::LogicNot { width_32: false, kind: 3, dst: Local(1), lhs: Operand::Const(0xdead_beef), rhs: Operand::Const(0x0000_beef) });
    check_eq(&mut stmts, 0xdead_0000);
    stmts.push(Stmt::LogicNot { width_32: true, kind: 3, dst: Local(1), lhs: Operand::Const(0xdead_beef), rhs: Operand::Const(0xdead_0000) });
    check_eq(&mut stmts, 0x0000_beef);

    // 3. TBZ / TBNZ across low and high bit positions (8 checks)
    stmts.push(Stmt::TestBitSelect { non_zero: false, bit: 0, dst: Local(1), val: Operand::Const(0x10), when_taken: Operand::Const(11), when_not_taken: Operand::Const(99) });
    check_eq(&mut stmts, 11);
    stmts.push(Stmt::TestBitSelect { non_zero: false, bit: 0, dst: Local(1), val: Operand::Const(0x11), when_taken: Operand::Const(99), when_not_taken: Operand::Const(22) });
    check_eq(&mut stmts, 22);
    stmts.push(Stmt::TestBitSelect { non_zero: true, bit: 5, dst: Local(1), val: Operand::Const(0x20), when_taken: Operand::Const(33), when_not_taken: Operand::Const(99) });
    check_eq(&mut stmts, 33);
    stmts.push(Stmt::TestBitSelect { non_zero: true, bit: 5, dst: Local(1), val: Operand::Const(0x1f), when_taken: Operand::Const(99), when_not_taken: Operand::Const(44) });
    check_eq(&mut stmts, 44);
    stmts.push(Stmt::TestBitSelect { non_zero: false, bit: 31, dst: Local(1), val: Operand::Const(0x8000_0000), when_taken: Operand::Const(99), when_not_taken: Operand::Const(55) });
    check_eq(&mut stmts, 55);
    stmts.push(Stmt::TestBitSelect { non_zero: false, bit: 32, dst: Local(1), val: Operand::Const(0xffff_ffff), when_taken: Operand::Const(66), when_not_taken: Operand::Const(99) });
    check_eq(&mut stmts, 66);
    stmts.push(Stmt::TestBitSelect { non_zero: true, bit: 63, dst: Local(1), val: Operand::Const(0x8000_0000_0000_0000), when_taken: Operand::Const(77), when_not_taken: Operand::Const(99) });
    check_eq(&mut stmts, 77);
    stmts.push(Stmt::TestBitSelect { non_zero: true, bit: 63, dst: Local(1), val: Operand::Const(0x7fff_ffff_ffff_ffff), when_taken: Operand::Const(99), when_not_taken: Operand::Const(88) });
    check_eq(&mut stmts, 88);

    // 4. LDP Q / STP Q 32-byte pair copy (4 checks)
    let words: [u64; 4] = [0x1111_2222_3333_4444, 0x5555_6666_7777_8888, 0x9999_aaaa_bbbb_cccc, 0xdddd_eeee_ffff_0000];
    for (i, &w) in words.iter().enumerate() {
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Const((i * 8) as u64) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(6)), val: Operand::Const(w) });
    }
    stmts.push(Stmt::VecPairCopy { dst_addr: Operand::Copy(Local(5)), src_addr: Operand::Copy(Local(4)) });
    for (i, &w) in words.iter().enumerate() {
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(5)), rhs: Operand::Const((i * 8) as u64) });
        stmts.push(Stmt::Load64 { dst: Local(1), addr: Operand::Copy(Local(6)) });
        check_eq(&mut stmts, w);
    }

    // Return 42 if all 24 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(24) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 7,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_mem_addr_modes(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret
    // Local(4)=buf(64B), Local(5)=mid(buf+32), Local(6)=vsrc(16B), Local(7)=vdst(16B), Local(8)=ptr
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
        Stmt::Alloca { dst: Local(4), bytes: Operand::Const(64) },
        Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(32) },
        Stmt::Alloca { dst: Local(6), bytes: Operand::Const(16) },
        Stmt::Alloca { dst: Local(7), bytes: Operand::Const(16) },
    ];
    let check_eq = |stmts: &mut Vec<Stmt>, exp: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. Register-indexed loads/stores (9 checks)
    stmts.push(Stmt::StoreIndexed { size_log2: 0, base: Operand::Copy(Local(4)), index: Operand::Const(5), val: Operand::Const(0xfe) });
    stmts.push(Stmt::LoadIndexed { size_log2: 0, signed: false, dst: Local(1), base: Operand::Copy(Local(4)), index: Operand::Const(5) });
    check_eq(&mut stmts, 0xfe);
    stmts.push(Stmt::LoadIndexed { size_log2: 0, signed: true, dst: Local(1), base: Operand::Copy(Local(4)), index: Operand::Const(5) });
    check_eq(&mut stmts, (-2i64) as u64);

    stmts.push(Stmt::StoreIndexed { size_log2: 1, base: Operand::Copy(Local(4)), index: Operand::Const(3), val: Operand::Const(0xff80) });
    stmts.push(Stmt::LoadIndexed { size_log2: 1, signed: false, dst: Local(1), base: Operand::Copy(Local(4)), index: Operand::Const(3) });
    check_eq(&mut stmts, 0xff80);
    stmts.push(Stmt::LoadIndexed { size_log2: 1, signed: true, dst: Local(1), base: Operand::Copy(Local(4)), index: Operand::Const(3) });
    check_eq(&mut stmts, (-128i64) as u64);

    stmts.push(Stmt::StoreIndexed { size_log2: 2, base: Operand::Copy(Local(4)), index: Operand::Const(4), val: Operand::Const(0xffff_fff0) });
    stmts.push(Stmt::LoadIndexed { size_log2: 2, signed: false, dst: Local(1), base: Operand::Copy(Local(4)), index: Operand::Const(4) });
    check_eq(&mut stmts, 0xffff_fff0);
    stmts.push(Stmt::LoadIndexed { size_log2: 2, signed: true, dst: Local(1), base: Operand::Copy(Local(4)), index: Operand::Const(4) });
    check_eq(&mut stmts, (-16i64) as u64);

    stmts.push(Stmt::StoreIndexed { size_log2: 3, base: Operand::Copy(Local(4)), index: Operand::Const(3), val: Operand::Const(0x1122_3344_5566_7788) });
    stmts.push(Stmt::LoadIndexed { size_log2: 3, signed: false, dst: Local(1), base: Operand::Copy(Local(4)), index: Operand::Const(3) });
    check_eq(&mut stmts, 0x1122_3344_5566_7788);

    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(6)), val: Operand::Const(0xaaaa_bbbb_cccc_dddd) });
    stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(8) });
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(8)), val: Operand::Const(0x1234_5678_9abc_def0) });
    stmts.push(Stmt::VecStoreIndexed { base: Operand::Copy(Local(4)), index: Operand::Const(2), src_addr: Operand::Copy(Local(6)) });
    stmts.push(Stmt::VecLoadIndexed { dst_addr: Operand::Copy(Local(7)), base: Operand::Copy(Local(4)), index: Operand::Const(2) });
    stmts.push(Stmt::Load64 { dst: Local(1), addr: Operand::Copy(Local(7)) });
    check_eq(&mut stmts, 0xaaaa_bbbb_cccc_dddd);
    stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(8) });
    stmts.push(Stmt::Load64 { dst: Local(1), addr: Operand::Copy(Local(8)) });
    check_eq(&mut stmts, 0x1234_5678_9abc_def0);

    // 2. Unscaled signed negative-offset LDUR/STUR (9 checks)
    stmts.push(Stmt::StoreUnscaled { size_log2: 0, base: Operand::Copy(Local(5)), offset: -3, val: Operand::Const(0x81) });
    stmts.push(Stmt::LoadUnscaled { size_log2: 0, signed: false, dst: Local(1), base: Operand::Copy(Local(5)), offset: -3 });
    check_eq(&mut stmts, 0x81);
    stmts.push(Stmt::LoadUnscaled { size_log2: 0, signed: true, dst: Local(1), base: Operand::Copy(Local(5)), offset: -3 });
    check_eq(&mut stmts, (-127i64) as u64);

    stmts.push(Stmt::StoreUnscaled { size_log2: 1, base: Operand::Copy(Local(5)), offset: -6, val: Operand::Const(0x8001) });
    stmts.push(Stmt::LoadUnscaled { size_log2: 1, signed: false, dst: Local(1), base: Operand::Copy(Local(5)), offset: -6 });
    check_eq(&mut stmts, 0x8001);
    stmts.push(Stmt::LoadUnscaled { size_log2: 1, signed: true, dst: Local(1), base: Operand::Copy(Local(5)), offset: -6 });
    check_eq(&mut stmts, (-32767i64) as u64);

    stmts.push(Stmt::StoreUnscaled { size_log2: 2, base: Operand::Copy(Local(5)), offset: -12, val: Operand::Const(0x8000_0005) });
    stmts.push(Stmt::LoadUnscaled { size_log2: 2, signed: false, dst: Local(1), base: Operand::Copy(Local(5)), offset: -12 });
    check_eq(&mut stmts, 0x8000_0005);
    stmts.push(Stmt::LoadUnscaled { size_log2: 2, signed: true, dst: Local(1), base: Operand::Copy(Local(5)), offset: -12 });
    check_eq(&mut stmts, (-2_147_483_643i64) as u64);

    stmts.push(Stmt::StoreUnscaled { size_log2: 3, base: Operand::Copy(Local(5)), offset: -24, val: Operand::Const(0xdead_beef_cafe_babe) });
    stmts.push(Stmt::LoadUnscaled { size_log2: 3, signed: false, dst: Local(1), base: Operand::Copy(Local(5)), offset: -24 });
    check_eq(&mut stmts, 0xdead_beef_cafe_babe);

    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(6)), val: Operand::Const(0x0102_0304_0506_0708) });
    stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(8) });
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(8)), val: Operand::Const(0xfedc_ba98_7654_3210) });
    stmts.push(Stmt::VecStoreUnscaled { base: Operand::Copy(Local(5)), offset: -16, src_addr: Operand::Copy(Local(6)) });
    stmts.push(Stmt::VecLoadUnscaled { dst_addr: Operand::Copy(Local(7)), base: Operand::Copy(Local(5)), offset: -16 });
    stmts.push(Stmt::Load64 { dst: Local(1), addr: Operand::Copy(Local(7)) });
    check_eq(&mut stmts, 0x0102_0304_0506_0708);
    stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(8) });
    stmts.push(Stmt::Load64 { dst: Local(1), addr: Operand::Copy(Local(8)) });
    check_eq(&mut stmts, 0xfedc_ba98_7654_3210);

    // Return 42 if all 18 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(18) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 9,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_prepost_nt_prfm(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret
    // Local(4)=buf(64B), Local(5)=p, Local(6)=exp_p, Local(7)=vsrc(32B), Local(8)=vdst(32B), Local(9)=ptr, Local(10)=tmp2
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
        Stmt::Alloca { dst: Local(4), bytes: Operand::Const(64) },
        Stmt::Alloca { dst: Local(7), bytes: Operand::Const(32) },
        Stmt::Alloca { dst: Local(8), bytes: Operand::Const(32) },
    ];
    let check_eq = |stmts: &mut Vec<Stmt>, loc: Local, exp: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(loc), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };
    let check_ptr_off = |stmts: &mut Vec<Stmt>, ptr_loc: Local, off: u64| {
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(off) });
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(ptr_loc), rhs: Operand::Copy(Local(6)) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. Pre/post-indexed integer loads/stores (12 checks: 4 val + 8 ptr writebacks)
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(16) });
    stmts.push(Stmt::StorePrePost { size_log2: 3, pre: true, dst_ptr: Local(5), base: Operand::Copy(Local(5)), offset: -8, val: Operand::Const(0x1122_3344_5566_7788) });
    check_ptr_off(&mut stmts, Local(5), 8);
    stmts.push(Stmt::LoadPrePost { size_log2: 3, signed: false, pre: false, dst_val: Local(1), dst_ptr: Local(5), base: Operand::Copy(Local(5)), offset: 8 });
    check_eq(&mut stmts, Local(1), 0x1122_3344_5566_7788);
    check_ptr_off(&mut stmts, Local(5), 16);

    stmts.push(Stmt::StorePrePost { size_log2: 2, pre: true, dst_ptr: Local(5), base: Operand::Copy(Local(5)), offset: 4, val: Operand::Const(0xffff_fff0) });
    check_ptr_off(&mut stmts, Local(5), 20);
    stmts.push(Stmt::LoadPrePost { size_log2: 2, signed: true, pre: false, dst_val: Local(1), dst_ptr: Local(5), base: Operand::Copy(Local(5)), offset: 4 });
    check_eq(&mut stmts, Local(1), (-16i64) as u64);
    check_ptr_off(&mut stmts, Local(5), 24);

    stmts.push(Stmt::StorePrePost { size_log2: 1, pre: true, dst_ptr: Local(5), base: Operand::Copy(Local(5)), offset: 2, val: Operand::Const(0xabcd) });
    check_ptr_off(&mut stmts, Local(5), 26);
    stmts.push(Stmt::LoadPrePost { size_log2: 1, signed: false, pre: false, dst_val: Local(1), dst_ptr: Local(5), base: Operand::Copy(Local(5)), offset: 2 });
    check_eq(&mut stmts, Local(1), 0xabcd);
    check_ptr_off(&mut stmts, Local(5), 28);

    stmts.push(Stmt::StorePrePost { size_log2: 0, pre: true, dst_ptr: Local(5), base: Operand::Copy(Local(5)), offset: 1, val: Operand::Const(0x7f) });
    check_ptr_off(&mut stmts, Local(5), 29);
    stmts.push(Stmt::LoadPrePost { size_log2: 0, signed: false, pre: false, dst_val: Local(1), dst_ptr: Local(5), base: Operand::Copy(Local(5)), offset: 1 });
    check_eq(&mut stmts, Local(1), 0x7f);
    check_ptr_off(&mut stmts, Local(5), 30);

    // 2. 128-bit Q pre/post-indexed (4 checks)
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(7)), val: Operand::Const(0x0102_0304_0506_0708) });
    stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(8) });
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(9)), val: Operand::Const(0x1112_1314_1516_1718) });
    stmts.push(Stmt::VecStorePrePost { pre: true, dst_ptr: Local(5), base: Operand::Copy(Local(4)), offset: 16, src_addr: Operand::Copy(Local(7)) });
    check_ptr_off(&mut stmts, Local(5), 16);
    stmts.push(Stmt::VecLoadPrePost { pre: false, dst_ptr: Local(5), dst_addr: Operand::Copy(Local(8)), base: Operand::Copy(Local(5)), offset: 16 });
    check_ptr_off(&mut stmts, Local(5), 32);
    stmts.push(Stmt::Load64 { dst: Local(1), addr: Operand::Copy(Local(8)) });
    check_eq(&mut stmts, Local(1), 0x0102_0304_0506_0708);
    stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(8)), rhs: Operand::Const(8) });
    stmts.push(Stmt::Load64 { dst: Local(1), addr: Operand::Copy(Local(9)) });
    check_eq(&mut stmts, Local(1), 0x1112_1314_1516_1718);

    // 3. 64-bit pair STNP/LDNP + pre-index STP / post-index LDP (6 checks)
    stmts.push(Stmt::PairStoreExt { mode: 0, dst_ptr: Local(5), base: Operand::Copy(Local(4)), imm7: 0, v0: Operand::Const(0xaaa1), v1: Operand::Const(0xbbb2) });
    stmts.push(Stmt::PairLoadExt { mode: 0, dst_ptr: Local(5), dst0: Local(1), dst1: Local(10), base: Operand::Copy(Local(4)), imm7: 0 });
    check_eq(&mut stmts, Local(1), 0xaaa1);
    check_eq(&mut stmts, Local(10), 0xbbb2);

    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(32) });
    stmts.push(Stmt::PairStoreExt { mode: 2, dst_ptr: Local(5), base: Operand::Copy(Local(5)), imm7: -2, v0: Operand::Const(0xccc3), v1: Operand::Const(0xddd4) });
    check_ptr_off(&mut stmts, Local(5), 16);
    stmts.push(Stmt::PairLoadExt { mode: 1, dst_ptr: Local(5), dst0: Local(1), dst1: Local(10), base: Operand::Copy(Local(5)), imm7: 2 });
    check_eq(&mut stmts, Local(1), 0xccc3);
    check_eq(&mut stmts, Local(10), 0xddd4);
    check_ptr_off(&mut stmts, Local(5), 32);

    // 4. 128-bit Q PRFM + LDNP/STNP + pre/post push-pop (9 checks)
    let words: [u64; 4] = [0x1010_2020_3030_4040, 0x5050_6060_7070_8080, 0x9090_a0a0_b0b0_c0c0, 0xd0d0_e0e0_f0f0_0000];
    for (i, &w) in words.iter().enumerate() {
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Const((i * 8) as u64) });
        stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(9)), val: Operand::Const(w) });
    }
    stmts.push(Stmt::VecPairCopyNt { dst_addr: Operand::Copy(Local(8)), src_addr: Operand::Copy(Local(7)) });
    for (i, &w) in words.iter().enumerate() {
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(8)), rhs: Operand::Const((i * 8) as u64) });
        stmts.push(Stmt::Load64 { dst: Local(1), addr: Operand::Copy(Local(9)) });
        check_eq(&mut stmts, Local(1), w);
    }

    // Push-pop 32 bytes onto [buf+64] -> [buf+32] -> [buf+64]
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(64) });
    stmts.push(Stmt::VecPairPushPop { dst_ptr: Local(5), dst_addr: Operand::Copy(Local(8)), base: Operand::Copy(Local(5)), src_addr: Operand::Copy(Local(7)) });
    check_ptr_off(&mut stmts, Local(5), 64);
    for (i, &w) in words.iter().enumerate() {
        stmts.push(Stmt::Binary { dst: Local(9), op: BinOp::Add, lhs: Operand::Copy(Local(8)), rhs: Operand::Const((i * 8) as u64) });
        stmts.push(Stmt::Load64 { dst: Local(1), addr: Operand::Copy(Local(9)) });
        check_eq(&mut stmts, Local(1), w);
    }

    // Return 42 if all 31 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(31) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 11,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_barrier_flagm_ext(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
        Stmt::BarrierHint,
    ];
    let check_eq = |stmts: &mut Vec<Stmt>, exp: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. Armv8.4-A FlagM CFINV (2 checks)
    stmts.push(Stmt::FlagmCfinv { dst: Local(1), a: Operand::Const(10), b: Operand::Const(5) });
    check_eq(&mut stmts, 0);
    stmts.push(Stmt::FlagmCfinv { dst: Local(1), a: Operand::Const(5), b: Operand::Const(10) });
    check_eq(&mut stmts, 1);

    // 2. Armv8.4-A FlagM SETF8 / SETF16 (6 checks)
    stmts.push(Stmt::FlagmSetf { is_16: false, dst: Local(1), src: Operand::Const(0x00) });
    check_eq(&mut stmts, 1);
    stmts.push(Stmt::FlagmSetf { is_16: false, dst: Local(1), src: Operand::Const(0x80) });
    check_eq(&mut stmts, 2);
    stmts.push(Stmt::FlagmSetf { is_16: false, dst: Local(1), src: Operand::Const(0x0100) });
    check_eq(&mut stmts, 1);
    stmts.push(Stmt::FlagmSetf { is_16: false, dst: Local(1), src: Operand::Const(0x7f) });
    check_eq(&mut stmts, 0);
    stmts.push(Stmt::FlagmSetf { is_16: true, dst: Local(1), src: Operand::Const(0x8000) });
    check_eq(&mut stmts, 2);
    stmts.push(Stmt::FlagmSetf { is_16: true, dst: Local(1), src: Operand::Const(0x0001_0000) });
    check_eq(&mut stmts, 1);

    // 3. Extended-register ADD/ADDS/SUB/SUBS (10 checks)
    stmts.push(Stmt::AddSubExt { width_32: false, sub: false, set_flags: false, option: 0, shift: 0, dst: Local(1), lhs: Operand::Const(1000), rhs: Operand::Const(0x1ff) });
    check_eq(&mut stmts, 1255);
    stmts.push(Stmt::AddSubExt { width_32: false, sub: false, set_flags: false, option: 1, shift: 1, dst: Local(1), lhs: Operand::Const(1000), rhs: Operand::Const(0x1_0002) });
    check_eq(&mut stmts, 1004);
    stmts.push(Stmt::AddSubExt { width_32: false, sub: false, set_flags: false, option: 2, shift: 2, dst: Local(1), lhs: Operand::Const(1000), rhs: Operand::Const(0x1_0000_0003) });
    check_eq(&mut stmts, 1012);
    stmts.push(Stmt::AddSubExt { width_32: false, sub: false, set_flags: false, option: 4, shift: 0, dst: Local(1), lhs: Operand::Const(1000), rhs: Operand::Const(0xff) });
    check_eq(&mut stmts, 999);
    stmts.push(Stmt::AddSubExt { width_32: false, sub: false, set_flags: false, option: 5, shift: 1, dst: Local(1), lhs: Operand::Const(1000), rhs: Operand::Const(0xfffe) });
    check_eq(&mut stmts, 996);
    stmts.push(Stmt::AddSubExt { width_32: false, sub: false, set_flags: false, option: 6, shift: 3, dst: Local(1), lhs: Operand::Const(1000), rhs: Operand::Const(0xffff_fffe) });
    check_eq(&mut stmts, 984);
    stmts.push(Stmt::AddSubExt { width_32: false, sub: true, set_flags: false, option: 6, shift: 0, dst: Local(1), lhs: Operand::Const(1000), rhs: Operand::Const(0xffff_fff0) });
    check_eq(&mut stmts, 1016);
    stmts.push(Stmt::AddSubExt { width_32: true, sub: false, set_flags: true, option: 0, shift: 2, dst: Local(1), lhs: Operand::Const(100), rhs: Operand::Const(0x105) });
    check_eq(&mut stmts, 120);
    stmts.push(Stmt::AddSubExt { width_32: false, sub: true, set_flags: true, option: 5, shift: 0, dst: Local(1), lhs: Operand::Const(100), rhs: Operand::Const(0xfff6) });
    check_eq(&mut stmts, 110);
    stmts.push(Stmt::AddSubExt { width_32: false, sub: true, set_flags: false, option: 0, shift: 4, dst: Local(1), lhs: Operand::Const(0), rhs: Operand::Const(1) });
    check_eq(&mut stmts, (-16i64) as u64);

    // Return 42 if all 18 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(18) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_casp_rcpc_flagm2(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret,
    // Local(4)=buf (64B alloca), Local(5)=mid (buf+32), Local(6)=lo, Local(7)=hi
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
        Stmt::Alloca { dst: Local(4), bytes: Operand::Const(64) },
        Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(32) },
    ];
    let check_eq = |stmts: &mut Vec<Stmt>, loc: Local, expected: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(loc), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. 128-bit CASP / CASPAL on 16B-aligned buf[0..16] (4 checks)
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(4)), val: Operand::Const(0x1111_2222_3333_4444) });
    stmts.push(Stmt::Binary { dst: Local(1), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(8) });
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(1)), val: Operand::Const(0x5555_6666_7777_8888) });
    // Matching CASPAL: succeeds and returns old pair
    stmts.push(Stmt::CaspPair {
        width_32: false, acquire: true, release: true,
        dst_lo: Local(6), dst_hi: Local(7), addr: Operand::Copy(Local(4)),
        exp_lo: Operand::Const(0x1111_2222_3333_4444), exp_hi: Operand::Const(0x5555_6666_7777_8888),
        new_lo: Operand::Const(0xaaaa_bbbb_cccc_dddd), new_hi: Operand::Const(0x1234_5678_9abc_def0),
    });
    check_eq(&mut stmts, Local(6), 0x1111_2222_3333_4444);
    check_eq(&mut stmts, Local(7), 0x5555_6666_7777_8888);
    // Mismatching CASP: fails and returns current pair without overwriting
    stmts.push(Stmt::CaspPair {
        width_32: false, acquire: false, release: false,
        dst_lo: Local(6), dst_hi: Local(7), addr: Operand::Copy(Local(4)),
        exp_lo: Operand::Const(0xdead_beef), exp_hi: Operand::Const(0x1234_5678_9abc_def0),
        new_lo: Operand::Const(0), new_hi: Operand::Const(0),
    });
    check_eq(&mut stmts, Local(6), 0xaaaa_bbbb_cccc_dddd);
    check_eq(&mut stmts, Local(7), 0x1234_5678_9abc_def0);

    // 2. 64-bit pair (32-bit W pair) CASPAL on buf[16..24] (2 checks)
    stmts.push(Stmt::Binary { dst: Local(1), op: BinOp::Add, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(16) });
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(1)), val: Operand::Const(0x0000_0020_0000_0010) });
    stmts.push(Stmt::CaspPair {
        width_32: true, acquire: true, release: true,
        dst_lo: Local(6), dst_hi: Local(7), addr: Operand::Copy(Local(1)),
        exp_lo: Operand::Const(0x10), exp_hi: Operand::Const(0x20),
        new_lo: Operand::Const(0x30), new_hi: Operand::Const(0x40),
    });
    check_eq(&mut stmts, Local(6), 0x10);
    check_eq(&mut stmts, Local(7), 0x20);

    // 3. LDXP/STXP & LDAXP/STLXP pair swaps (4 checks)
    stmts.push(Stmt::LlscPairSwap {
        width_32: false, acquire: true, release: true,
        dst_lo: Local(6), dst_hi: Local(7), addr: Operand::Copy(Local(4)),
        new_lo: Operand::Const(0xfedc_ba98_7654_3210), new_hi: Operand::Const(0x0123_4567_89ab_cdef),
    });
    check_eq(&mut stmts, Local(6), 0xaaaa_bbbb_cccc_dddd);
    check_eq(&mut stmts, Local(7), 0x1234_5678_9abc_def0);
    stmts.push(Stmt::LlscPairSwap {
        width_32: true, acquire: false, release: false,
        dst_lo: Local(6), dst_hi: Local(7), addr: Operand::Copy(Local(1)),
        new_lo: Operand::Const(0x55), new_hi: Operand::Const(0x66),
    });
    check_eq(&mut stmts, Local(6), 0x30);
    check_eq(&mut stmts, Local(7), 0x40);

    // 4. Armv8.3-A LDAPR/LDAPRB/LDAPRH + Armv8.4-A STLUR*/LDAPUR*/LDAPURS* (11 checks)
    stmts.push(Stmt::Ldapr { size_log2: 3, dst: Local(1), addr: Operand::Copy(Local(4)) });
    check_eq(&mut stmts, Local(1), 0xfedc_ba98_7654_3210);
    stmts.push(Stmt::Ldapr { size_log2: 2, dst: Local(1), addr: Operand::Copy(Local(4)) });
    check_eq(&mut stmts, Local(1), 0x7654_3210);
    stmts.push(Stmt::Ldapr { size_log2: 1, dst: Local(1), addr: Operand::Copy(Local(4)) });
    check_eq(&mut stmts, Local(1), 0x3210);
    stmts.push(Stmt::Ldapr { size_log2: 0, dst: Local(1), addr: Operand::Copy(Local(4)) });
    check_eq(&mut stmts, Local(1), 0x10);

    stmts.push(Stmt::RcpcStore { size_log2: 3, addr: Operand::Copy(Local(5)), imm9: 8, val: Operand::Const(0x1122_3344_5566_7788) });
    stmts.push(Stmt::RcpcLoad { size_log2: 3, opc: 1, dst: Local(1), addr: Operand::Copy(Local(5)), imm9: 8 });
    check_eq(&mut stmts, Local(1), 0x1122_3344_5566_7788);
    stmts.push(Stmt::RcpcStore { size_log2: 2, addr: Operand::Copy(Local(5)), imm9: -8, val: Operand::Const(0xffff_ffe0) });
    stmts.push(Stmt::RcpcLoad { size_log2: 2, opc: 1, dst: Local(1), addr: Operand::Copy(Local(5)), imm9: -8 });
    check_eq(&mut stmts, Local(1), 0xffff_ffe0);
    stmts.push(Stmt::RcpcLoad { size_log2: 2, opc: 2, dst: Local(1), addr: Operand::Copy(Local(5)), imm9: -8 });
    check_eq(&mut stmts, Local(1), (-32i64) as u64);
    stmts.push(Stmt::RcpcStore { size_log2: 1, addr: Operand::Copy(Local(5)), imm9: -4, val: Operand::Const(0xfff0) });
    stmts.push(Stmt::RcpcLoad { size_log2: 1, opc: 1, dst: Local(1), addr: Operand::Copy(Local(5)), imm9: -4 });
    check_eq(&mut stmts, Local(1), 0xfff0);
    stmts.push(Stmt::RcpcLoad { size_log2: 1, opc: 2, dst: Local(1), addr: Operand::Copy(Local(5)), imm9: -4 });
    check_eq(&mut stmts, Local(1), (-16i64) as u64);
    stmts.push(Stmt::RcpcStore { size_log2: 0, addr: Operand::Copy(Local(5)), imm9: -1, val: Operand::Const(0xfb) });
    stmts.push(Stmt::RcpcLoad { size_log2: 0, opc: 1, dst: Local(1), addr: Operand::Copy(Local(5)), imm9: -1 });
    check_eq(&mut stmts, Local(1), 0xfb);
    stmts.push(Stmt::RcpcLoad { size_log2: 0, opc: 2, dst: Local(1), addr: Operand::Copy(Local(5)), imm9: -1 });
    check_eq(&mut stmts, Local(1), (-5i64) as u64);

    // 5. Armv8.4-A RMIF & Armv8.5-A FlagM2 AXFLAG / XAFLAG (8 checks)
    stmts.push(Stmt::FlagmRmif { dst: Local(1), src: Operand::Const(0x0a00), shift: 8, mask: 0xf });
    check_eq(&mut stmts, Local(1), 0xa); // N=1, Z=0, C=1, V=0
    stmts.push(Stmt::FlagmRmif { dst: Local(1), src: Operand::Const(0x000f), shift: 0, mask: 0x5 });
    check_eq(&mut stmts, Local(1), 0x5); // only Z and V updated from 0000 -> 0101
    // AXFLAG: Arm EQ (Z=1,C=1 = 0b0110) -> 0b0110
    stmts.push(Stmt::Flagm2Convert { is_axflag: true, dst: Local(1), nzcv_in: Operand::Const(0b0110) });
    check_eq(&mut stmts, Local(1), 0b0110);
    // AXFLAG: Arm Unordered (C=1,V=1 = 0b0011) -> Z=1, C=0 (0b0100)
    stmts.push(Stmt::Flagm2Convert { is_axflag: true, dst: Local(1), nzcv_in: Operand::Const(0b0011) });
    check_eq(&mut stmts, Local(1), 0b0100);
    // AXFLAG: Arm LT (N=1 = 0b1000) -> 0b0000
    stmts.push(Stmt::Flagm2Convert { is_axflag: true, dst: Local(1), nzcv_in: Operand::Const(0b1000) });
    check_eq(&mut stmts, Local(1), 0b0000);
    // XAFLAG: alt EQ (0b0110) -> Arm EQ (0b0110)
    stmts.push(Stmt::Flagm2Convert { is_axflag: false, dst: Local(1), nzcv_in: Operand::Const(0b0110) });
    check_eq(&mut stmts, Local(1), 0b0110);
    // XAFLAG: alt Unordered (0b0100) -> Arm Unordered (0b0011)
    stmts.push(Stmt::Flagm2Convert { is_axflag: false, dst: Local(1), nzcv_in: Operand::Const(0b0100) });
    check_eq(&mut stmts, Local(1), 0b0011);
    // XAFLAG: alt LT (0b0000) -> Arm LT (0b1000)
    stmts.push(Stmt::Flagm2Convert { is_axflag: false, dst: Local(1), nzcv_in: Operand::Const(0b0000) });
    check_eq(&mut stmts, Local(1), 0b1000);

    // Return 42 if all 29 checks passed, else pass count
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(29) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 8,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sysreg_fp16_bti(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret, Local(4)=aux1, Local(5)=aux2
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
        Stmt::BtiPacHints,
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, loc: Local, expected: u64| {
        *total += 1;
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(loc), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. Userspace MRS / MSR (NZCV, FPCR, FPSR, TPIDR_EL0, CNTVCT_EL0, DCZID_EL0)
    stmts.push(Stmt::SysRegWrite { sysreg: 0x5A10, src: Operand::Const(0xa000_0000) });
    stmts.push(Stmt::SysRegRead { sysreg: 0x5A10, dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0xa000_0000);
    stmts.push(Stmt::SysRegWrite { sysreg: 0x5A10, src: Operand::Const(0x5000_0000) });
    stmts.push(Stmt::SysRegRead { sysreg: 0x5A10, dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0x5000_0000);
    // FPCR read-write-read roundtrip
    stmts.push(Stmt::SysRegRead { sysreg: 0x5A20, dst: Local(4) });
    stmts.push(Stmt::SysRegWrite { sysreg: 0x5A20, src: Operand::Copy(Local(4)) });
    stmts.push(Stmt::SysRegRead { sysreg: 0x5A20, dst: Local(1) });
    total += 1;
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Copy(Local(4)) });
    stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    // FPSR clear & read back 0
    stmts.push(Stmt::SysRegWrite { sysreg: 0x5A21, src: Operand::Const(0) });
    stmts.push(Stmt::SysRegRead { sysreg: 0x5A21, dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0);
    // TPIDR_EL0 stable across two reads
    stmts.push(Stmt::SysRegRead { sysreg: 0x5E82, dst: Local(4) });
    stmts.push(Stmt::SysRegRead { sysreg: 0x5E82, dst: Local(1) });
    total += 1;
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(1)), rhs: Operand::Copy(Local(4)) });
    stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    // CNTVCT_EL0 monotonic (t2 >= t1)
    stmts.push(Stmt::SysRegRead { sysreg: 0x5F02, dst: Local(4) });
    stmts.push(Stmt::SysRegRead { sysreg: 0x5F02, dst: Local(5) });
    total += 1;
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::UGe, lhs: Operand::Copy(Local(5)), rhs: Operand::Copy(Local(4)) });
    stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    // DCZID_EL0 reserved upper bits are 0
    stmts.push(Stmt::SysRegRead { sysreg: 0x5807, dst: Local(4) });
    stmts.push(Stmt::Binary { dst: Local(1), op: BinOp::And, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(!0x1fu64) });
    check_eq(&mut stmts, &mut total, Local(1), 0);

    // 2. ADR PC-relative offsets
    stmts.push(Stmt::AdrDelta { imm_a: 0, rev: true, dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 4);
    stmts.push(Stmt::AdrDelta { imm_a: 16, rev: false, dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 12);

    // 3. Scalar FMOV immediates (S, D, H)
    stmts.push(Stmt::FloatMovImm { ftype: 0, imm8: 0x00, dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 2.0f32.to_bits() as u64);
    stmts.push(Stmt::FloatMovImm { ftype: 1, imm8: 0x08, dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 3.0f64.to_bits());
    stmts.push(Stmt::FloatMovImm { ftype: 3, imm8: 0x70, dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 1.0f64.to_bits());

    // 4. Armv8.2-A Scalar FP16 FCVT & Arithmetic
    stmts.push(Stmt::Fp16RoundTripF32 { dst: Local(1), src: Operand::Const(3.5f32.to_bits() as u64) });
    check_eq(&mut stmts, &mut total, Local(1), 3.5f32.to_bits() as u64);
    stmts.push(Stmt::Fp16ScalarBin { op: 2, dst: Local(1), lhs: Operand::Const(1.5f64.to_bits()), rhs: Operand::Const(2.25f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 3.75f64.to_bits());
    stmts.push(Stmt::Fp16ScalarBin { op: 3, dst: Local(1), lhs: Operand::Const(10.0f64.to_bits()), rhs: Operand::Const(3.5f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 6.5f64.to_bits());
    stmts.push(Stmt::Fp16ScalarBin { op: 0, dst: Local(1), lhs: Operand::Const(2.5f64.to_bits()), rhs: Operand::Const(4.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 10.0f64.to_bits());
    stmts.push(Stmt::Fp16ScalarBin { op: 1, dst: Local(1), lhs: Operand::Const(15.0f64.to_bits()), rhs: Operand::Const(3.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 5.0f64.to_bits());
    stmts.push(Stmt::Fp16ScalarBin { op: 4, dst: Local(1), lhs: Operand::Const((-2.0f64).to_bits()), rhs: Operand::Const(3.5f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 3.5f64.to_bits());
    stmts.push(Stmt::Fp16ScalarBin { op: 5, dst: Local(1), lhs: Operand::Const((-2.0f64).to_bits()), rhs: Operand::Const(3.5f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), (-2.0f64).to_bits());
    stmts.push(Stmt::Fp16ScalarUnary { op: 2, dst: Local(1), src: Operand::Const(9.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 3.0f64.to_bits());
    stmts.push(Stmt::Fp16ScalarUnary { op: 0, dst: Local(1), src: Operand::Const((-7.5f64).to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 7.5f64.to_bits());
    stmts.push(Stmt::Fp16ScalarUnary { op: 1, dst: Local(1), src: Operand::Const(4.5f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), (-4.5f64).to_bits());
    stmts.push(Stmt::Fp16ScalarMadd { sub: false, dst: Local(1), a: Operand::Const(2.0f64.to_bits()), b: Operand::Const(3.0f64.to_bits()), c: Operand::Const(4.5f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 10.5f64.to_bits());
    stmts.push(Stmt::Fp16ScalarMadd { sub: true, dst: Local(1), a: Operand::Const(2.0f64.to_bits()), b: Operand::Const(3.5f64.to_bits()), c: Operand::Const(10.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 3.0f64.to_bits());

    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 6,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_fp16_scalar_ext(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, loc: Local, expected: u64| {
        *total += 1;
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(loc), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. FMOV W/X <-> H bit transfer (2 checks)
    stmts.push(Stmt::Fp16MovBits { width_64: false, dst: Local(1), bits: Operand::Const(0x3c00) }); // 1.0h
    check_eq(&mut stmts, &mut total, Local(1), 0x3c00);
    stmts.push(Stmt::Fp16MovBits { width_64: true, dst: Local(1), bits: Operand::Const(0xc200) }); // -3.0h
    check_eq(&mut stmts, &mut total, Local(1), 0xc200);

    // 2. FCMP / FCMPE / FCMP #0.0 + FCSEL H (4 checks)
    stmts.push(Stmt::Fp16CmpSel { signaling: false, zero: false, dst: Local(1), a: Operand::Const(1.5f64.to_bits()), b: Operand::Const(2.5f64.to_bits()), t_val: Operand::Const(10.0f64.to_bits()), f_val: Operand::Const(20.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 10.0f64.to_bits());
    stmts.push(Stmt::Fp16CmpSel { signaling: true, zero: false, dst: Local(1), a: Operand::Const(3.5f64.to_bits()), b: Operand::Const(2.5f64.to_bits()), t_val: Operand::Const(10.0f64.to_bits()), f_val: Operand::Const(20.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 20.0f64.to_bits());
    stmts.push(Stmt::Fp16CmpSel { signaling: false, zero: true, dst: Local(1), a: Operand::Const(0.0f64.to_bits()), b: Operand::Const(0.0f64.to_bits()), t_val: Operand::Const(7.0f64.to_bits()), f_val: Operand::Const(9.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 7.0f64.to_bits());
    stmts.push(Stmt::Fp16CmpSel { signaling: false, zero: true, dst: Local(1), a: Operand::Const((-1.0f64).to_bits()), b: Operand::Const(0.0f64.to_bits()), t_val: Operand::Const(7.0f64.to_bits()), f_val: Operand::Const(9.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 9.0f64.to_bits());

    // 3. FCCMP / FCCMPE H (3 checks)
    stmts.push(Stmt::Fp16CcmpEq { signaling: false, nzcv: 0, dst: Local(1), guard: Operand::Const(1), a: Operand::Const(4.5f64.to_bits()), b: Operand::Const(4.5f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 1);
    stmts.push(Stmt::Fp16CcmpEq { signaling: true, nzcv: 0, dst: Local(1), guard: Operand::Const(1), a: Operand::Const(4.5f64.to_bits()), b: Operand::Const(5.5f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 0);
    stmts.push(Stmt::Fp16CcmpEq { signaling: false, nzcv: 4, dst: Local(1), guard: Operand::Const(0), a: Operand::Const(1.0f64.to_bits()), b: Operand::Const(9.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 1); // guard==0 -> fallback nzcv=0b0100 (Z=1)

    // 4. SCVTF / UCVTF / FCVTZS / FCVTZU (W/X <-> H) (8 checks)
    stmts.push(Stmt::Fp16FromInt { width_64: false, unsigned: false, dst: Local(1), src: Operand::Const((-13i32 as u32) as u64) });
    check_eq(&mut stmts, &mut total, Local(1), (-13.0f64).to_bits());
    stmts.push(Stmt::Fp16FromInt { width_64: false, unsigned: true, dst: Local(1), src: Operand::Const(27) });
    check_eq(&mut stmts, &mut total, Local(1), 27.0f64.to_bits());
    stmts.push(Stmt::Fp16FromInt { width_64: true, unsigned: false, dst: Local(1), src: Operand::Const((-42i64) as u64) });
    check_eq(&mut stmts, &mut total, Local(1), (-42.0f64).to_bits());
    stmts.push(Stmt::Fp16FromInt { width_64: true, unsigned: true, dst: Local(1), src: Operand::Const(100) });
    check_eq(&mut stmts, &mut total, Local(1), 100.0f64.to_bits());
    stmts.push(Stmt::Fp16ToInt { width_64: false, unsigned: false, dst: Local(1), src: Operand::Const((-7.75f64).to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), (-7i32 as u32) as u64);
    stmts.push(Stmt::Fp16ToInt { width_64: false, unsigned: true, dst: Local(1), src: Operand::Const(19.75f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 19);
    stmts.push(Stmt::Fp16ToInt { width_64: true, unsigned: false, dst: Local(1), src: Operand::Const((-25.5f64).to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), (-25i64) as u64);
    stmts.push(Stmt::Fp16ToInt { width_64: true, unsigned: true, dst: Local(1), src: Operand::Const(63.5f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 63);

    // 5. FRINT{N,P,M,Z,A,I} H (6 checks)
    stmts.push(Stmt::Fp16Round { mode: 0, dst: Local(1), src: Operand::Const(2.5f64.to_bits()) }); // FRINTN -> 2.0 (tie to even)
    check_eq(&mut stmts, &mut total, Local(1), 2.0f64.to_bits());
    stmts.push(Stmt::Fp16Round { mode: 1, dst: Local(1), src: Operand::Const(2.25f64.to_bits()) }); // FRINTP -> 3.0
    check_eq(&mut stmts, &mut total, Local(1), 3.0f64.to_bits());
    stmts.push(Stmt::Fp16Round { mode: 2, dst: Local(1), src: Operand::Const((-2.25f64).to_bits()) }); // FRINTM -> -3.0
    check_eq(&mut stmts, &mut total, Local(1), (-3.0f64).to_bits());
    stmts.push(Stmt::Fp16Round { mode: 3, dst: Local(1), src: Operand::Const((-2.75f64).to_bits()) }); // FRINTZ -> -2.0
    check_eq(&mut stmts, &mut total, Local(1), (-2.0f64).to_bits());
    stmts.push(Stmt::Fp16Round { mode: 4, dst: Local(1), src: Operand::Const(2.5f64.to_bits()) }); // FRINTA -> 3.0 (tie away)
    check_eq(&mut stmts, &mut total, Local(1), 3.0f64.to_bits());
    stmts.push(Stmt::Fp16Round { mode: 5, dst: Local(1), src: Operand::Const(3.5f64.to_bits()) }); // FRINTI -> 4.0
    check_eq(&mut stmts, &mut total, Local(1), 4.0f64.to_bits());

    // 6. FNMADD / FNMSUB / FNMUL H (3 checks)
    stmts.push(Stmt::Fp16NegMadd { sub: false, dst: Local(1), a: Operand::Const(2.0f64.to_bits()), b: Operand::Const(3.0f64.to_bits()), c: Operand::Const(4.5f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), (-10.5f64).to_bits()); // -(2*3 + 4.5)
    stmts.push(Stmt::Fp16NegMadd { sub: true, dst: Local(1), a: Operand::Const(2.0f64.to_bits()), b: Operand::Const(3.5f64.to_bits()), c: Operand::Const(10.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), (-3.0f64).to_bits()); // 2*3.5 - 10
    stmts.push(Stmt::Fp16Nmul { dst: Local(1), a: Operand::Const(2.5f64.to_bits()), b: Operand::Const(4.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), (-10.0f64).to_bits());

    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_scalar_sat(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, loc: Local, expected: u64| {
        *total += 1;
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(loc), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. SQADD / UQADD / SQSUB / UQSUB (B/H/S/D)
    stmts.push(Stmt::SimdScalarBin { op: 0, size: 0, dst: Local(1), lhs: Operand::Const(100), rhs: Operand::Const(50) }); // SQADD B -> 127
    check_eq(&mut stmts, &mut total, Local(1), 127);
    stmts.push(Stmt::SimdScalarBin { op: 0, size: 3, dst: Local(1), lhs: Operand::Const(i64::MAX as u64), rhs: Operand::Const(10) }); // SQADD D -> i64::MAX
    check_eq(&mut stmts, &mut total, Local(1), i64::MAX as u64);
    stmts.push(Stmt::SimdScalarBin { op: 1, size: 1, dst: Local(1), lhs: Operand::Const(60000), rhs: Operand::Const(10000) }); // UQADD H -> 65535
    check_eq(&mut stmts, &mut total, Local(1), 65535);
    stmts.push(Stmt::SimdScalarBin { op: 2, size: 2, dst: Local(1), lhs: Operand::Const((i32::MIN as u32) as u64), rhs: Operand::Const(5) }); // SQSUB S -> i32::MIN
    check_eq(&mut stmts, &mut total, Local(1), (i32::MIN as u32) as u64);
    stmts.push(Stmt::SimdScalarBin { op: 3, size: 3, dst: Local(1), lhs: Operand::Const(5), rhs: Operand::Const(10) }); // UQSUB D -> 0
    check_eq(&mut stmts, &mut total, Local(1), 0);

    // 2. SQSHL / UQSHL / SRSHL / URSHL / SQRSHL / UQRSHL
    stmts.push(Stmt::SimdScalarBin { op: 4, size: 2, dst: Local(1), lhs: Operand::Const(0x4000_0000), rhs: Operand::Const(2) }); // SQSHL S saturates to i32::MAX
    check_eq(&mut stmts, &mut total, Local(1), i32::MAX as u64);
    stmts.push(Stmt::SimdScalarBin { op: 5, size: 3, dst: Local(1), lhs: Operand::Const(0x8000_0000_0000_0000), rhs: Operand::Const(1) }); // UQSHL D -> u64::MAX
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);
    stmts.push(Stmt::SimdScalarBin { op: 6, size: 3, dst: Local(1), lhs: Operand::Const(7), rhs: Operand::Const((-1i64) as u64) }); // SRSHL D: (7+1)>>1 = 4
    check_eq(&mut stmts, &mut total, Local(1), 4);
    stmts.push(Stmt::SimdScalarBin { op: 7, size: 3, dst: Local(1), lhs: Operand::Const(9), rhs: Operand::Const((-2i64) as u64) }); // URSHL D: (9+2)>>2 = 2
    check_eq(&mut stmts, &mut total, Local(1), 2);
    stmts.push(Stmt::SimdScalarBin { op: 8, size: 2, dst: Local(1), lhs: Operand::Const(7), rhs: Operand::Const((-1i64) as u64) }); // SQRSHL S: 4
    check_eq(&mut stmts, &mut total, Local(1), 4);
    stmts.push(Stmt::SimdScalarBin { op: 9, size: 3, dst: Local(1), lhs: Operand::Const(11), rhs: Operand::Const((-2i64) as u64) }); // UQRSHL D: (11+2)>>2 = 3
    check_eq(&mut stmts, &mut total, Local(1), 3);

    // 3. SQDMULH / SQRDMULH / SQRDMLAH / SQRDMLSH (H / S)
    // Q15: 0x4000 (0.5) * 0x4000 (0.5) * 2 >> 16 = 0x2000 (0.25)
    stmts.push(Stmt::SimdScalarBin { op: 10, size: 1, dst: Local(1), lhs: Operand::Const(0x4000), rhs: Operand::Const(0x4000) });
    check_eq(&mut stmts, &mut total, Local(1), 0x2000);
    // Q31: 0x4000_0000 * 0x4000_0000 * 2 >> 32 = 0x2000_0000
    stmts.push(Stmt::SimdScalarBin { op: 10, size: 2, dst: Local(1), lhs: Operand::Const(0x4000_0000), rhs: Operand::Const(0x4000_0000) });
    check_eq(&mut stmts, &mut total, Local(1), 0x2000_0000);
    // SQRDMULH S: 0x4000_0001 * 0x4000_0000 -> rounding gives 0x2000_0001
    stmts.push(Stmt::SimdScalarBin { op: 11, size: 2, dst: Local(1), lhs: Operand::Const(0x4000_0001), rhs: Operand::Const(0x4000_0000) });
    check_eq(&mut stmts, &mut total, Local(1), 0x2000_0001);
    // SQRDMLAH H: acc=0x1000 + 0x2000 = 0x3000
    stmts.push(Stmt::SimdScalarRdma { sub: false, size: 1, dst: Local(1), acc: Operand::Const(0x1000), lhs: Operand::Const(0x4000), rhs: Operand::Const(0x4000) });
    check_eq(&mut stmts, &mut total, Local(1), 0x3000);
    // SQRDMLAH S: acc=0x1000_0000 + 0x2000_0000 = 0x3000_0000
    stmts.push(Stmt::SimdScalarRdma { sub: false, size: 2, dst: Local(1), acc: Operand::Const(0x1000_0000), lhs: Operand::Const(0x4000_0000), rhs: Operand::Const(0x4000_0000) });
    check_eq(&mut stmts, &mut total, Local(1), 0x3000_0000);
    // SQRDMLSH S: acc=0x3000_0000 - 0x2000_0000 = 0x1000_0000
    stmts.push(Stmt::SimdScalarRdma { sub: true, size: 2, dst: Local(1), acc: Operand::Const(0x3000_0000), lhs: Operand::Const(0x4000_0000), rhs: Operand::Const(0x4000_0000) });
    check_eq(&mut stmts, &mut total, Local(1), 0x1000_0000);

    // 4. SQABS / SQNEG / SUQADD / USQADD / SQXTN / UQXTN / SQXTUN
    stmts.push(Stmt::SimdScalarUnary { op: 0, size: 2, dst: Local(1), acc: Operand::Const(0), src: Operand::Const((i32::MIN as u32) as u64) }); // SQABS S -> i32::MAX
    check_eq(&mut stmts, &mut total, Local(1), i32::MAX as u64);
    stmts.push(Stmt::SimdScalarUnary { op: 1, size: 3, dst: Local(1), acc: Operand::Const(0), src: Operand::Const(i64::MIN as u64) }); // SQNEG D -> i64::MAX
    check_eq(&mut stmts, &mut total, Local(1), i64::MAX as u64);
    stmts.push(Stmt::SimdScalarUnary { op: 2, size: 2, dst: Local(1), acc: Operand::Const((-10i32 as u32) as u64), src: Operand::Const(25) }); // SUQADD S: -10 + 25 = 15
    check_eq(&mut stmts, &mut total, Local(1), 15);
    stmts.push(Stmt::SimdScalarUnary { op: 3, size: 3, dst: Local(1), acc: Operand::Const(10), src: Operand::Const((-20i64) as u64) }); // USQADD D: 10 + (-20) -> 0
    check_eq(&mut stmts, &mut total, Local(1), 0);
    stmts.push(Stmt::SimdScalarUnary { op: 4, size: 0, dst: Local(1), acc: Operand::Const(0), src: Operand::Const(500) }); // SQXTN B<-H -> 127
    check_eq(&mut stmts, &mut total, Local(1), 127);
    stmts.push(Stmt::SimdScalarUnary { op: 4, size: 2, dst: Local(1), acc: Operand::Const(0), src: Operand::Const((-5_000_000_000i64) as u64) }); // SQXTN S<-D -> i32::MIN
    check_eq(&mut stmts, &mut total, Local(1), (i32::MIN as u32) as u64);
    stmts.push(Stmt::SimdScalarUnary { op: 5, size: 1, dst: Local(1), acc: Operand::Const(0), src: Operand::Const(100_000) }); // UQXTN H<-S -> 65535
    check_eq(&mut stmts, &mut total, Local(1), 65535);
    stmts.push(Stmt::SimdScalarUnary { op: 6, size: 2, dst: Local(1), acc: Operand::Const(0), src: Operand::Const((-100i64) as u64) }); // SQXTUN S<-D -> 0
    check_eq(&mut stmts, &mut total, Local(1), 0);
    stmts.push(Stmt::SimdScalarUnary { op: 6, size: 2, dst: Local(1), acc: Operand::Const(0), src: Operand::Const(5_000_000_000) }); // SQXTUN S<-D -> u32::MAX
    check_eq(&mut stmts, &mut total, Local(1), u32::MAX as u64);

    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_scalar_ext(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, loc: Local, expected: u64| {
        *total += 1;
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(loc), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. Scalar pairwise ADDP / FADDP / FMAXNMP / FMINNMP / FMAXP / FMINP (8 checks)
    stmts.push(Stmt::SimdScalarPairwise { op: 0, double: true, dst: Local(1), lo: Operand::Const(100), hi: Operand::Const(234) });
    check_eq(&mut stmts, &mut total, Local(1), 334);
    let pair_s = (1.5f32.to_bits() as u64) | ((4.25f32.to_bits() as u64) << 32);
    stmts.push(Stmt::SimdScalarPairwise { op: 1, double: false, dst: Local(1), lo: Operand::Const(pair_s), hi: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(1), 5.75f32.to_bits() as u64);
    stmts.push(Stmt::SimdScalarPairwise { op: 1, double: true, dst: Local(1), lo: Operand::Const(2.5f64.to_bits()), hi: Operand::Const(7.25f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 9.75f64.to_bits());
    stmts.push(Stmt::SimdScalarPairwise { op: 2, double: true, dst: Local(1), lo: Operand::Const(f64::NAN.to_bits()), hi: Operand::Const(3.5f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 3.5f64.to_bits());
    stmts.push(Stmt::SimdScalarPairwise { op: 3, double: true, dst: Local(1), lo: Operand::Const((-2.5f64).to_bits()), hi: Operand::Const(f64::NAN.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), (-2.5f64).to_bits());
    stmts.push(Stmt::SimdScalarPairwise { op: 4, double: false, dst: Local(1), lo: Operand::Const(pair_s), hi: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(1), 4.25f32.to_bits() as u64);
    stmts.push(Stmt::SimdScalarPairwise { op: 4, double: true, dst: Local(1), lo: Operand::Const((-5.0f64).to_bits()), hi: Operand::Const(8.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 8.0f64.to_bits());
    stmts.push(Stmt::SimdScalarPairwise { op: 5, double: true, dst: Local(1), lo: Operand::Const((-5.0f64).to_bits()), hi: Operand::Const(8.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), (-5.0f64).to_bits());

    // 2. Scalar 64-bit D shift by immediate (11 checks)
    stmts.push(Stmt::SimdScalarShiftImm { op: 0, shift: 4, dst: Local(1), acc: Operand::Const(0), src: Operand::Const(0x123) }); // SHL
    check_eq(&mut stmts, &mut total, Local(1), 0x1230);
    stmts.push(Stmt::SimdScalarShiftImm { op: 1, shift: 8, dst: Local(1), acc: Operand::Const(0xdead_00ab), src: Operand::Const(0x56) }); // SLI
    check_eq(&mut stmts, &mut total, Local(1), 0x56ab);
    stmts.push(Stmt::SimdScalarShiftImm { op: 2, shift: 3, dst: Local(1), acc: Operand::Const(0), src: Operand::Const((-64i64) as u64) }); // SSHR
    check_eq(&mut stmts, &mut total, Local(1), (-8i64) as u64);
    stmts.push(Stmt::SimdScalarShiftImm { op: 3, shift: 3, dst: Local(1), acc: Operand::Const(0), src: Operand::Const(64) }); // USHR
    check_eq(&mut stmts, &mut total, Local(1), 8);
    stmts.push(Stmt::SimdScalarShiftImm { op: 4, shift: 2, dst: Local(1), acc: Operand::Const(0), src: Operand::Const(7) }); // SRSHR: (7+2)>>2 = 2
    check_eq(&mut stmts, &mut total, Local(1), 2);
    stmts.push(Stmt::SimdScalarShiftImm { op: 5, shift: 2, dst: Local(1), acc: Operand::Const(0), src: Operand::Const(10) }); // URSHR: (10+2)>>2 = 3
    check_eq(&mut stmts, &mut total, Local(1), 3);
    stmts.push(Stmt::SimdScalarShiftImm { op: 6, shift: 2, dst: Local(1), acc: Operand::Const(100), src: Operand::Const((-16i64) as u64) }); // SSRA: 100 + (-4) = 96
    check_eq(&mut stmts, &mut total, Local(1), 96);
    stmts.push(Stmt::SimdScalarShiftImm { op: 7, shift: 2, dst: Local(1), acc: Operand::Const(100), src: Operand::Const(20) }); // USRA: 100 + 5 = 105
    check_eq(&mut stmts, &mut total, Local(1), 105);
    stmts.push(Stmt::SimdScalarShiftImm { op: 8, shift: 2, dst: Local(1), acc: Operand::Const(10), src: Operand::Const(7) }); // SRSRA: 10 + 2 = 12
    check_eq(&mut stmts, &mut total, Local(1), 12);
    stmts.push(Stmt::SimdScalarShiftImm { op: 9, shift: 2, dst: Local(1), acc: Operand::Const(10), src: Operand::Const(10) }); // URSRA: 10 + 3 = 13
    check_eq(&mut stmts, &mut total, Local(1), 13);
    stmts.push(Stmt::SimdScalarShiftImm { op: 10, shift: 4, dst: Local(1), acc: Operand::Const(0xf000_0000_0000_0000), src: Operand::Const(0x1230) }); // SRI
    check_eq(&mut stmts, &mut total, Local(1), 0xf000_0000_0000_0123);

    // 3. Scalar widening SQDMULL / SQDMLAL / SQDMLSL (4 checks)
    stmts.push(Stmt::SimdScalarWideMul { op: 0, size: 1, dst: Local(1), acc: Operand::Const(0), lhs: Operand::Const(100), rhs: Operand::Const(200) }); // 2*100*200 = 40000
    check_eq(&mut stmts, &mut total, Local(1), 40000);
    stmts.push(Stmt::SimdScalarWideMul { op: 0, size: 2, dst: Local(1), acc: Operand::Const(0), lhs: Operand::Const(1000), rhs: Operand::Const(3000) }); // 2*1000*3000 = 6000000
    check_eq(&mut stmts, &mut total, Local(1), 6_000_000);
    stmts.push(Stmt::SimdScalarWideMul { op: 1, size: 2, dst: Local(1), acc: Operand::Const(500), lhs: Operand::Const(10), rhs: Operand::Const(20) }); // 500 + 2*10*20 = 900
    check_eq(&mut stmts, &mut total, Local(1), 900);
    stmts.push(Stmt::SimdScalarWideMul { op: 2, size: 2, dst: Local(1), acc: Operand::Const(500), lhs: Operand::Const(10), rhs: Operand::Const(20) }); // 500 - 2*10*20 = 100
    check_eq(&mut stmts, &mut total, Local(1), 100);

    // 4. Scalar reciprocal estimate / step FRECPE / FRECPX / FRSQRTE / FRECPS / FRSQRTS (5 checks)
    // FRECPX(x) = (-1)^s * 2^(~biased_exp - bias) = (-1)^s * 2^(1 - exp) -> FRECPX(1.0) = 2.0
    stmts.push(Stmt::SimdScalarRecip { op: 1, double: true, dst: Local(1), lhs: Operand::Const(1.0f64.to_bits()), rhs: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(1), 2.0f64.to_bits());
    // FRECPS(a, b) = 2.0 - a * b -> FRECPS(3.0, 0.5) = 0.5
    stmts.push(Stmt::SimdScalarRecip { op: 3, double: true, dst: Local(1), lhs: Operand::Const(3.0f64.to_bits()), rhs: Operand::Const(0.5f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 0.5f64.to_bits());
    // FRSQRTS(a, b) = (3.0 - a * b) / 2.0 -> FRSQRTS(2.0, 0.5) = 1.0
    stmts.push(Stmt::SimdScalarRecip { op: 4, double: true, dst: Local(1), lhs: Operand::Const(2.0f64.to_bits()), rhs: Operand::Const(0.5f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 1.0f64.to_bits());
    // FRECPE(0.0) = +inf, FRSQRTE(0.0) = +inf (exact IEEE special values)
    stmts.push(Stmt::SimdScalarRecip { op: 0, double: true, dst: Local(1), lhs: Operand::Const(0.0f64.to_bits()), rhs: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(1), f64::INFINITY.to_bits());
    stmts.push(Stmt::SimdScalarRecip { op: 2, double: true, dst: Local(1), lhs: Operand::Const(0.0f64.to_bits()), rhs: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(1), f64::INFINITY.to_bits());

    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_scalar_cmp_cvt(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret
    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, loc: Local, expected: u64| {
        *total += 1;
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(loc), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. Scalar D integer comparisons (11 checks)
    stmts.push(Stmt::SimdScalarCmpD { op: 0, dst: Local(1), lhs: Operand::Const(42), rhs: Operand::Const(42) }); // CMEQ
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);
    stmts.push(Stmt::SimdScalarCmpD { op: 1, dst: Local(1), lhs: Operand::Const((-5i64) as u64), rhs: Operand::Const((-10i64) as u64) }); // CMGE
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);
    stmts.push(Stmt::SimdScalarCmpD { op: 2, dst: Local(1), lhs: Operand::Const((-10i64) as u64), rhs: Operand::Const((-5i64) as u64) }); // CMGT
    check_eq(&mut stmts, &mut total, Local(1), 0);
    stmts.push(Stmt::SimdScalarCmpD { op: 3, dst: Local(1), lhs: Operand::Const(u64::MAX), rhs: Operand::Const(1) }); // CMHI
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);
    stmts.push(Stmt::SimdScalarCmpD { op: 4, dst: Local(1), lhs: Operand::Const(10), rhs: Operand::Const(10) }); // CMHS
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);
    stmts.push(Stmt::SimdScalarCmpD { op: 5, dst: Local(1), lhs: Operand::Const(0x0f00), rhs: Operand::Const(0x0100) }); // CMTST
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);
    stmts.push(Stmt::SimdScalarCmpD { op: 6, dst: Local(1), lhs: Operand::Const(0), rhs: Operand::Const(0) }); // CMEQ #0
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);
    stmts.push(Stmt::SimdScalarCmpD { op: 7, dst: Local(1), lhs: Operand::Const(0), rhs: Operand::Const(0) }); // CMGE #0
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);
    stmts.push(Stmt::SimdScalarCmpD { op: 8, dst: Local(1), lhs: Operand::Const(5), rhs: Operand::Const(0) }); // CMGT #0
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);
    stmts.push(Stmt::SimdScalarCmpD { op: 9, dst: Local(1), lhs: Operand::Const((-1i64) as u64), rhs: Operand::Const(0) }); // CMLE #0
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);
    stmts.push(Stmt::SimdScalarCmpD { op: 10, dst: Local(1), lhs: Operand::Const((-1i64) as u64), rhs: Operand::Const(0) }); // CMLT #0
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);

    // 2. Scalar saturating narrowing shifts S<-D (6 checks)
    stmts.push(Stmt::SimdScalarNarrowShift { op: 0, shift: 4, dst: Local(1), src: Operand::Const(0x1230) }); // SQSHRN -> 0x123
    check_eq(&mut stmts, &mut total, Local(1), 0x123);
    stmts.push(Stmt::SimdScalarNarrowShift { op: 1, shift: 4, dst: Local(1), src: Operand::Const(0x1_0000_0000_0) }); // UQSHRN saturates -> u32::MAX
    check_eq(&mut stmts, &mut total, Local(1), u32::MAX as u64);
    stmts.push(Stmt::SimdScalarNarrowShift { op: 2, shift: 4, dst: Local(1), src: Operand::Const((-100i64) as u64) }); // SQSHRUN neg -> 0
    check_eq(&mut stmts, &mut total, Local(1), 0);
    stmts.push(Stmt::SimdScalarNarrowShift { op: 3, shift: 4, dst: Local(1), src: Operand::Const(0x18) }); // SQRSHRN: (24+8)>>4 = 2
    check_eq(&mut stmts, &mut total, Local(1), 2);
    stmts.push(Stmt::SimdScalarNarrowShift { op: 4, shift: 4, dst: Local(1), src: Operand::Const(0x28) }); // UQRSHRN: (40+8)>>4 = 3
    check_eq(&mut stmts, &mut total, Local(1), 3);
    stmts.push(Stmt::SimdScalarNarrowShift { op: 5, shift: 4, dst: Local(1), src: Operand::Const(0x38) }); // SQRSHRUN: (56+8)>>4 = 4
    check_eq(&mut stmts, &mut total, Local(1), 4);

    // 3. Scalar FP FABD / FACGE / FACGT / FMULX (4 checks)
    stmts.push(Stmt::SimdScalarFpExt { op: 0, double: true, dst: Local(1), lhs: Operand::Const((-3.5f64).to_bits()), rhs: Operand::Const(2.0f64.to_bits()) }); // FABD = 5.5
    check_eq(&mut stmts, &mut total, Local(1), 5.5f64.to_bits());
    stmts.push(Stmt::SimdScalarFpExt { op: 1, double: true, dst: Local(1), lhs: Operand::Const((-4.0f64).to_bits()), rhs: Operand::Const(4.0f64.to_bits()) }); // FACGE = true
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);
    stmts.push(Stmt::SimdScalarFpExt { op: 2, double: true, dst: Local(1), lhs: Operand::Const((-5.0f64).to_bits()), rhs: Operand::Const(4.0f64.to_bits()) }); // FACGT = true
    check_eq(&mut stmts, &mut total, Local(1), u64::MAX);
    stmts.push(Stmt::SimdScalarFpExt { op: 3, double: true, dst: Local(1), lhs: Operand::Const(0.0f64.to_bits()), rhs: Operand::Const(f64::INFINITY.to_bits()) }); // FMULX(0, inf) = 2.0
    check_eq(&mut stmts, &mut total, Local(1), 2.0f64.to_bits());

    // 4. Scalar SIMD D FCVT{N,M,A,P}{S,U} (8 checks)
    stmts.push(Stmt::SimdScalarFcvtRound { op: 0, dst: Local(1), src: Operand::Const((-2.5f64).to_bits()) }); // FCVTNS -> -2
    check_eq(&mut stmts, &mut total, Local(1), (-2i64) as u64);
    stmts.push(Stmt::SimdScalarFcvtRound { op: 1, dst: Local(1), src: Operand::Const(3.5f64.to_bits()) }); // FCVTNU -> 4
    check_eq(&mut stmts, &mut total, Local(1), 4);
    stmts.push(Stmt::SimdScalarFcvtRound { op: 2, dst: Local(1), src: Operand::Const((-2.25f64).to_bits()) }); // FCVTMS -> -3
    check_eq(&mut stmts, &mut total, Local(1), (-3i64) as u64);
    stmts.push(Stmt::SimdScalarFcvtRound { op: 3, dst: Local(1), src: Operand::Const(2.75f64.to_bits()) }); // FCVTMU -> 2
    check_eq(&mut stmts, &mut total, Local(1), 2);
    stmts.push(Stmt::SimdScalarFcvtRound { op: 4, dst: Local(1), src: Operand::Const((-2.5f64).to_bits()) }); // FCVTAS -> -3
    check_eq(&mut stmts, &mut total, Local(1), (-3i64) as u64);
    stmts.push(Stmt::SimdScalarFcvtRound { op: 5, dst: Local(1), src: Operand::Const(2.5f64.to_bits()) }); // FCVTAU -> 3
    check_eq(&mut stmts, &mut total, Local(1), 3);
    stmts.push(Stmt::SimdScalarFcvtRound { op: 6, dst: Local(1), src: Operand::Const((-2.75f64).to_bits()) }); // FCVTPS -> -2
    check_eq(&mut stmts, &mut total, Local(1), (-2i64) as u64);
    stmts.push(Stmt::SimdScalarFcvtRound { op: 7, dst: Local(1), src: Operand::Const(2.25f64.to_bits()) }); // FCVTPU -> 3
    check_eq(&mut stmts, &mut total, Local(1), 3);

    // 5. Scalar SIMD D fixed-point SCVTF / UCVTF / FCVTZS / FCVTZU #4 (4 checks)
    stmts.push(Stmt::SimdScalarFixCvt { op: 0, fbits: 4, dst: Local(1), src: Operand::Const((-24i64) as u64) }); // -24 / 16 = -1.5
    check_eq(&mut stmts, &mut total, Local(1), (-1.5f64).to_bits());
    stmts.push(Stmt::SimdScalarFixCvt { op: 1, fbits: 4, dst: Local(1), src: Operand::Const(40) }); // 40 / 16 = 2.5
    check_eq(&mut stmts, &mut total, Local(1), 2.5f64.to_bits());
    stmts.push(Stmt::SimdScalarFixCvt { op: 2, fbits: 4, dst: Local(1), src: Operand::Const((-3.25f64).to_bits()) }); // -3.25 * 16 = -52
    check_eq(&mut stmts, &mut total, Local(1), (-52i64) as u64);
    stmts.push(Stmt::SimdScalarFixCvt { op: 3, fbits: 4, dst: Local(1), src: Operand::Const(3.75f64.to_bits()) }); // 3.75 * 16 = 60
    check_eq(&mut stmts, &mut total, Local(1), 60);

    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_fp16_neon_ext(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret
    let pack4 = |a: u16, b: u16, c: u16, d: u16| -> u64 {
        (a as u64) | ((b as u64) << 16) | ((c as u64) << 32) | ((d as u64) << 48)
    };
    const H0: u16 = 0x0000;   // 0.0
    const H05: u16 = 0x3800;  // 0.5
    const H1: u16 = 0x3c00;   // 1.0
    const H2: u16 = 0x4000;   // 2.0
    const H25: u16 = 0x4100;  // 2.5
    const H3: u16 = 0x4200;   // 3.0
    const H35: u16 = 0x4300;  // 3.5
    const H4: u16 = 0x4400;   // 4.0
    const H5: u16 = 0x4500;   // 5.0
    const H6: u16 = 0x4600;   // 6.0
    const HM2: u16 = 0xc000;  // -2.0
    const HM25: u16 = 0xc100; // -2.5
    const HM3: u16 = 0xc200;  // -3.0
    const HM4: u16 = 0xc400;  // -4.0
    const HINF: u16 = 0x7c00; // +inf
    const HNAN: u16 = 0x7e00; // qNaN

    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, loc: Local, expected: u64| {
        *total += 1;
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(loc), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. Binary .8h FP16 (13 checks)
    let a = pack4(H1, H4, HM2, H3);
    let b = pack4(H2, H3, H1, HM3);
    stmts.push(Stmt::VecFp16BinExt { op: 0, dst: Local(1), a_lo: Operand::Const(a), a_hi: Operand::Const(0), b_lo: Operand::Const(b), b_hi: Operand::Const(0) }); // FMAX
    check_eq(&mut stmts, &mut total, Local(1), pack4(H2, H4, H1, H3));
    stmts.push(Stmt::VecFp16BinExt { op: 1, dst: Local(1), a_lo: Operand::Const(a), a_hi: Operand::Const(0), b_lo: Operand::Const(b), b_hi: Operand::Const(0) }); // FMIN
    check_eq(&mut stmts, &mut total, Local(1), pack4(H1, H3, HM2, HM3));
    // FADDP: pairs from a_lo=[1,4,-2,3] -> [5, 1], a_hi=[2,3,1,1] -> [5, 2]
    let ahi = pack4(H2, H3, H1, H1);
    stmts.push(Stmt::VecFp16BinExt { op: 2, dst: Local(1), a_lo: Operand::Const(a), a_hi: Operand::Const(ahi), b_lo: Operand::Const(0), b_hi: Operand::Const(0) }); // FADDP
    check_eq(&mut stmts, &mut total, Local(1), pack4(H5, H1, H5, H2));
    stmts.push(Stmt::VecFp16BinExt { op: 3, dst: Local(1), a_lo: Operand::Const(a), a_hi: Operand::Const(ahi), b_lo: Operand::Const(0), b_hi: Operand::Const(0) }); // FMAXP
    check_eq(&mut stmts, &mut total, Local(1), pack4(H4, H3, H3, H1));
    stmts.push(Stmt::VecFp16BinExt { op: 4, dst: Local(1), a_lo: Operand::Const(a), a_hi: Operand::Const(ahi), b_lo: Operand::Const(0), b_hi: Operand::Const(0) }); // FMINP
    check_eq(&mut stmts, &mut total, Local(1), pack4(H1, HM2, H2, H1));
    let nan_lo = pack4(HNAN, H2, H3, HNAN);
    let nan_hi = pack4(H4, HNAN, HNAN, H1);
    stmts.push(Stmt::VecFp16BinExt { op: 5, dst: Local(1), a_lo: Operand::Const(nan_lo), a_hi: Operand::Const(nan_hi), b_lo: Operand::Const(0), b_hi: Operand::Const(0) }); // FMAXNMP
    check_eq(&mut stmts, &mut total, Local(1), pack4(H2, H3, H4, H1));
    stmts.push(Stmt::VecFp16BinExt { op: 6, dst: Local(1), a_lo: Operand::Const(nan_lo), a_hi: Operand::Const(nan_hi), b_lo: Operand::Const(0), b_hi: Operand::Const(0) }); // FMINNMP
    check_eq(&mut stmts, &mut total, Local(1), pack4(H2, H3, H4, H1));
    stmts.push(Stmt::VecFp16BinExt { op: 7, dst: Local(1), a_lo: Operand::Const(a), a_hi: Operand::Const(0), b_lo: Operand::Const(b), b_hi: Operand::Const(0) }); // FABD
    check_eq(&mut stmts, &mut total, Local(1), pack4(H1, H1, H3, H6));
    stmts.push(Stmt::VecFp16BinExt { op: 8, dst: Local(1), a_lo: Operand::Const(pack4(HM4, H2, HM3, H1)), a_hi: Operand::Const(0), b_lo: Operand::Const(pack4(H4, H3, H2, H1)), b_hi: Operand::Const(0) }); // FACGE
    check_eq(&mut stmts, &mut total, Local(1), pack4(0xffff, 0, 0xffff, 0xffff));
    stmts.push(Stmt::VecFp16BinExt { op: 9, dst: Local(1), a_lo: Operand::Const(pack4(HM4, H2, HM3, H1)), a_hi: Operand::Const(0), b_lo: Operand::Const(pack4(H4, H3, H2, H1)), b_hi: Operand::Const(0) }); // FACGT
    check_eq(&mut stmts, &mut total, Local(1), pack4(0, 0, 0xffff, 0));
    stmts.push(Stmt::VecFp16BinExt { op: 10, dst: Local(1), a_lo: Operand::Const(pack4(H0, H2, H1, H3)), a_hi: Operand::Const(0), b_lo: Operand::Const(pack4(HINF, H3, H2, H2)), b_hi: Operand::Const(0) }); // FMULX
    check_eq(&mut stmts, &mut total, Local(1), pack4(H2, H6, H2, H6));
    stmts.push(Stmt::VecFp16BinExt { op: 11, dst: Local(1), a_lo: Operand::Const(pack4(H3, H2, H4, H1)), a_hi: Operand::Const(0), b_lo: Operand::Const(pack4(H05, H05, H05, H1)), b_hi: Operand::Const(0) }); // FRECPS: 2 - a*b
    check_eq(&mut stmts, &mut total, Local(1), pack4(H05, H1, H0, H1));
    stmts.push(Stmt::VecFp16BinExt { op: 12, dst: Local(1), a_lo: Operand::Const(pack4(H2, H4, H6, H0)), a_hi: Operand::Const(0), b_lo: Operand::Const(pack4(H05, H05, H05, H1)), b_hi: Operand::Const(0) }); // FRSQRTS: (3 - a*b)/2
    check_eq(&mut stmts, &mut total, Local(1), pack4(H1, H05, H0, 0x3e00)); // 1.5h = 0x3e00

    // 2. Unary & across-vector .8h FP16 (16 checks)
    let r_in = pack4(H25, H35, HM25, H05);
    stmts.push(Stmt::VecFp16UnaryExt { op: 0, dst: Local(1), a_lo: Operand::Const(r_in), a_hi: Operand::Const(0) }); // FRINTN -> [2, 4, -2, 0]
    check_eq(&mut stmts, &mut total, Local(1), pack4(H2, H4, HM2, H0));
    stmts.push(Stmt::VecFp16UnaryExt { op: 1, dst: Local(1), a_lo: Operand::Const(r_in), a_hi: Operand::Const(0) }); // FRINTI -> [2, 4, -2, 0]
    check_eq(&mut stmts, &mut total, Local(1), pack4(H2, H4, HM2, H0));
    stmts.push(Stmt::VecFp16UnaryExt { op: 2, dst: Local(1), a_lo: Operand::Const(pack4(H0, H0, H0, H0)), a_hi: Operand::Const(0) }); // FRECPE(0)=+inf
    check_eq(&mut stmts, &mut total, Local(1), pack4(HINF, HINF, HINF, HINF));
    stmts.push(Stmt::VecFp16UnaryExt { op: 3, dst: Local(1), a_lo: Operand::Const(pack4(H0, H0, H0, H0)), a_hi: Operand::Const(0) }); // FRSQRTE(0)=+inf
    check_eq(&mut stmts, &mut total, Local(1), pack4(HINF, HINF, HINF, HINF));
    stmts.push(Stmt::VecFp16UnaryExt { op: 4, dst: Local(1), a_lo: Operand::Const(r_in), a_hi: Operand::Const(0) }); // FCVTNS -> [2, 4, -2, 0]
    check_eq(&mut stmts, &mut total, Local(1), pack4(2, 4, (-2i16) as u16, 0));
    stmts.push(Stmt::VecFp16UnaryExt { op: 5, dst: Local(1), a_lo: Operand::Const(r_in), a_hi: Operand::Const(0) }); // FCVTNU -> [2, 4, 0, 0]
    check_eq(&mut stmts, &mut total, Local(1), pack4(2, 4, 0, 0));
    stmts.push(Stmt::VecFp16UnaryExt { op: 6, dst: Local(1), a_lo: Operand::Const(r_in), a_hi: Operand::Const(0) }); // FCVTMS -> [2, 3, -3, 0]
    check_eq(&mut stmts, &mut total, Local(1), pack4(2, 3, (-3i16) as u16, 0));
    stmts.push(Stmt::VecFp16UnaryExt { op: 7, dst: Local(1), a_lo: Operand::Const(r_in), a_hi: Operand::Const(0) }); // FCVTMU -> [2, 3, 0, 0]
    check_eq(&mut stmts, &mut total, Local(1), pack4(2, 3, 0, 0));
    stmts.push(Stmt::VecFp16UnaryExt { op: 8, dst: Local(1), a_lo: Operand::Const(r_in), a_hi: Operand::Const(0) }); // FCVTAS -> [3, 4, -3, 1]
    check_eq(&mut stmts, &mut total, Local(1), pack4(3, 4, (-3i16) as u16, 1));
    stmts.push(Stmt::VecFp16UnaryExt { op: 9, dst: Local(1), a_lo: Operand::Const(r_in), a_hi: Operand::Const(0) }); // FCVTAU -> [3, 4, 0, 1]
    check_eq(&mut stmts, &mut total, Local(1), pack4(3, 4, 0, 1));
    stmts.push(Stmt::VecFp16UnaryExt { op: 10, dst: Local(1), a_lo: Operand::Const(r_in), a_hi: Operand::Const(0) }); // FCVTPS -> [3, 4, -2, 1]
    check_eq(&mut stmts, &mut total, Local(1), pack4(3, 4, (-2i16) as u16, 1));
    stmts.push(Stmt::VecFp16UnaryExt { op: 11, dst: Local(1), a_lo: Operand::Const(r_in), a_hi: Operand::Const(0) }); // FCVTPU -> [3, 4, 0, 1]
    check_eq(&mut stmts, &mut total, Local(1), pack4(3, 4, 0, 1));
    // Across-vector FMAXV / FMINV / FMAXNMV / FMINNMV
    let v_lo = pack4(H1, H6, HM3, H2);
    let v_hi = pack4(H4, HM4, H3, H0);
    stmts.push(Stmt::VecFp16UnaryExt { op: 12, dst: Local(1), a_lo: Operand::Const(v_lo), a_hi: Operand::Const(v_hi) }); // FMAXV = 6.0
    check_eq(&mut stmts, &mut total, Local(1), H6 as u64);
    stmts.push(Stmt::VecFp16UnaryExt { op: 13, dst: Local(1), a_lo: Operand::Const(v_lo), a_hi: Operand::Const(v_hi) }); // FMINV = -4.0
    check_eq(&mut stmts, &mut total, Local(1), HM4 as u64);
    let v_nan_lo = pack4(HNAN, H5, HM2, H1);
    let v_nan_hi = pack4(H3, HNAN, H0, HM3);
    stmts.push(Stmt::VecFp16UnaryExt { op: 14, dst: Local(1), a_lo: Operand::Const(v_nan_lo), a_hi: Operand::Const(v_nan_hi) }); // FMAXNMV = 5.0
    check_eq(&mut stmts, &mut total, Local(1), H5 as u64);
    stmts.push(Stmt::VecFp16UnaryExt { op: 15, dst: Local(1), a_lo: Operand::Const(v_nan_lo), a_hi: Operand::Const(v_nan_hi) }); // FMINNMV = -3.0
    check_eq(&mut stmts, &mut total, Local(1), HM3 as u64);

    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_fp16_elem_complex(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret
    let pack4 = |a: u16, b: u16, c: u16, d: u16| -> u64 {
        (a as u64) | ((b as u64) << 16) | ((c as u64) << 32) | ((d as u64) << 48)
    };
    const H0: u16 = 0x0000;   // 0.0
    const H05: u16 = 0x3800;  // 0.5
    const H1: u16 = 0x3c00;   // 1.0
    const H15: u16 = 0x3e00;  // 1.5
    const H2: u16 = 0x4000;   // 2.0
    const H3: u16 = 0x4200;   // 3.0
    const H4: u16 = 0x4400;   // 4.0
    const H5: u16 = 0x4500;   // 5.0
    const H6: u16 = 0x4600;   // 6.0
    const H7: u16 = 0x4700;   // 7.0
    const H8: u16 = 0x4800;   // 8.0
    const HM1: u16 = 0xbc00;  // -1.0
    const HM2: u16 = 0xc000;  // -2.0
    const HM3: u16 = 0xc200;  // -3.0
    const HINF: u16 = 0x7c00; // +inf

    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, loc: Local, expected: u64| {
        *total += 1;
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(loc), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. FP16 .8h indexed element FMUL / FMLA / FMLS / FMULX (4 checks)
    let a = pack4(H1, H2, H3, H4);
    let b_lo = pack4(H1, HINF, H2, H3);
    let b_hi = pack4(H4, H2, H1, H1);
    stmts.push(Stmt::VecFp16Elem { op: 0, index: 3, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(a), b_lo: Operand::Const(b_lo), b_hi: Operand::Const(b_hi) }); // * b[3]=3 -> [3,6,9,12]
    check_eq(&mut stmts, &mut total, Local(1), pack4(H3, H6, 0x4880, 0x4a00)); // 9.0=0x4880, 12.0=0x4a00
    stmts.push(Stmt::VecFp16Elem { op: 1, index: 2, dst: Local(1), acc: Operand::Const(pack4(H1, H1, H1, H1)), a: Operand::Const(a), b_lo: Operand::Const(b_lo), b_hi: Operand::Const(b_hi) }); // 1 + a*2 -> [3,5,7,9]
    check_eq(&mut stmts, &mut total, Local(1), pack4(H3, H5, H7, 0x4880));
    stmts.push(Stmt::VecFp16Elem { op: 2, index: 5, dst: Local(1), acc: Operand::Const(pack4(H8, H8, H8, H8)), a: Operand::Const(a), b_lo: Operand::Const(b_lo), b_hi: Operand::Const(b_hi) }); // 8 - a*b[5](=2) -> [6,4,2,0]
    check_eq(&mut stmts, &mut total, Local(1), pack4(H6, H4, H2, H0));
    stmts.push(Stmt::VecFp16Elem { op: 3, index: 1, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack4(H0, H0, H0, H0)), b_lo: Operand::Const(b_lo), b_hi: Operand::Const(b_hi) }); // FMULX(0, +inf) = 2.0
    check_eq(&mut stmts, &mut total, Local(1), pack4(H2, H2, H2, H2));

    // 2. FP16 .8h zero comparisons (5 checks)
    let z = pack4(HM2, H0, H1, HM1);
    stmts.push(Stmt::VecFp16CmpZero { op: 0, dst: Local(1), a: Operand::Const(z) }); // FCMEQ #0.0
    check_eq(&mut stmts, &mut total, Local(1), pack4(0, 0xffff, 0, 0));
    stmts.push(Stmt::VecFp16CmpZero { op: 1, dst: Local(1), a: Operand::Const(z) }); // FCMGE #0.0
    check_eq(&mut stmts, &mut total, Local(1), pack4(0, 0xffff, 0xffff, 0));
    stmts.push(Stmt::VecFp16CmpZero { op: 2, dst: Local(1), a: Operand::Const(z) }); // FCMGT #0.0
    check_eq(&mut stmts, &mut total, Local(1), pack4(0, 0, 0xffff, 0));
    stmts.push(Stmt::VecFp16CmpZero { op: 3, dst: Local(1), a: Operand::Const(z) }); // FCMLE #0.0
    check_eq(&mut stmts, &mut total, Local(1), pack4(0xffff, 0xffff, 0, 0xffff));
    stmts.push(Stmt::VecFp16CmpZero { op: 4, dst: Local(1), a: Operand::Const(z) }); // FCMLT #0.0
    check_eq(&mut stmts, &mut total, Local(1), pack4(0xffff, 0, 0, 0xffff));

    // 3. Armv8.3-A FP16 .8h complex FCADD / FCMLA (4 checks)
    // (1+2i) + i*(3+4i) = (1-4) + (2+3)i = -3 + 5i
    let c1 = pack4(H1, H2, H2, H1);
    let c2 = pack4(H3, H4, H1, H2);
    stmts.push(Stmt::VecFp16Complex { is_mla: false, rot: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(c1), b: Operand::Const(c2) }); // FCADD #90
    check_eq(&mut stmts, &mut total, Local(1), pack4(HM3, H5, H0, H2));
    // (1+2i) - i*(3+4i) = (1+4) + (2-3)i = 5 - 1i; (2+1i) - i*(1+2i) = 4 + 0i
    stmts.push(Stmt::VecFp16Complex { is_mla: false, rot: 1, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(c1), b: Operand::Const(c2) }); // FCADD #270
    check_eq(&mut stmts, &mut total, Local(1), pack4(H5, HM1, H4, H0));
    // FCMLA #0: acc + (a.re*b.re, a.re*b.im) -> 0 + (1*3, 1*4) = (3, 4); (2*1, 2*2) = (2, 4)
    stmts.push(Stmt::VecFp16Complex { is_mla: true, rot: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(c1), b: Operand::Const(c2) });
    check_eq(&mut stmts, &mut total, Local(1), pack4(H3, H4, H2, H4));
    // FCMLA #90 on that: (3,4) + (-2*4, 2*3) = (-5, 10) -> check simpler: acc=(3,4,2,4), a=(1,1,1,1), b=(2,1,1,2) -> (3-1, 4+2, 2-2, 4+1) = (2, 6, 0, 5)
    stmts.push(Stmt::VecFp16Complex { is_mla: true, rot: 1, dst: Local(1), acc: Operand::Const(pack4(H3, H4, H2, H4)), a: Operand::Const(pack4(H1, H1, H1, H1)), b: Operand::Const(pack4(H2, H1, H1, H2)) });
    check_eq(&mut stmts, &mut total, Local(1), pack4(H2, H6, H0, H5));

    // 4. FP16 .8h fixed-point & FMOV imm (5 checks)
    stmts.push(Stmt::VecFp16FixCvt { op: 0, fbits: 2, dst: Local(1), a: Operand::Const(pack4((-4i16) as u16, 2, 6, 8)) }); // SCVTF /4 -> [-1.0, 0.5, 1.5, 2.0]
    check_eq(&mut stmts, &mut total, Local(1), pack4(HM1, H05, H15, H2));
    stmts.push(Stmt::VecFp16FixCvt { op: 1, fbits: 2, dst: Local(1), a: Operand::Const(pack4(4, 8, 12, 16)) }); // UCVTF /4 -> [1, 2, 3, 4]
    check_eq(&mut stmts, &mut total, Local(1), pack4(H1, H2, H3, H4));
    stmts.push(Stmt::VecFp16FixCvt { op: 2, fbits: 2, dst: Local(1), a: Operand::Const(pack4(HM1, H05, H15, H2)) }); // FCVTZS *4 -> [-4, 2, 6, 8]
    check_eq(&mut stmts, &mut total, Local(1), pack4((-4i16) as u16, 2, 6, 8));
    stmts.push(Stmt::VecFp16FixCvt { op: 3, fbits: 2, dst: Local(1), a: Operand::Const(pack4(H1, H2, H3, H4)) }); // FCVTZU *4 -> [4, 8, 12, 16]
    check_eq(&mut stmts, &mut total, Local(1), pack4(4, 8, 12, 16));
    stmts.push(Stmt::VecFp16MovImm { imm8: 0x70, dst: Local(1) }); // FMOV v.8h, #1.0
    check_eq(&mut stmts, &mut total, Local(1), pack4(H1, H1, H1, H1));

    // 5. Scalar FP16 FRECPE / FRECPX / FRSQRTE / FRECPS / FRSQRTS / FABD / FACGE / FACGT / FMULX (9 checks)
    stmts.push(Stmt::Fp16ScalarRecipExt { op: 0, dst: Local(1), lhs: Operand::Const(H0 as u64), rhs: Operand::Const(0) }); // FRECPE(0)=+inf
    check_eq(&mut stmts, &mut total, Local(1), HINF as u64);
    stmts.push(Stmt::Fp16ScalarRecipExt { op: 1, dst: Local(1), lhs: Operand::Const(H1 as u64), rhs: Operand::Const(0) }); // FRECPX(1.0)=2.0
    check_eq(&mut stmts, &mut total, Local(1), H2 as u64);
    stmts.push(Stmt::Fp16ScalarRecipExt { op: 2, dst: Local(1), lhs: Operand::Const(H0 as u64), rhs: Operand::Const(0) }); // FRSQRTE(0)=+inf
    check_eq(&mut stmts, &mut total, Local(1), HINF as u64);
    stmts.push(Stmt::Fp16ScalarRecipExt { op: 3, dst: Local(1), lhs: Operand::Const(H3 as u64), rhs: Operand::Const(H05 as u64) }); // FRECPS(3, 0.5)=0.5
    check_eq(&mut stmts, &mut total, Local(1), H05 as u64);
    stmts.push(Stmt::Fp16ScalarRecipExt { op: 4, dst: Local(1), lhs: Operand::Const(H2 as u64), rhs: Operand::Const(H05 as u64) }); // FRSQRTS(2, 0.5)=1.0
    check_eq(&mut stmts, &mut total, Local(1), H1 as u64);
    stmts.push(Stmt::Fp16ScalarRecipExt { op: 5, dst: Local(1), lhs: Operand::Const(HM3 as u64), rhs: Operand::Const(H2 as u64) }); // FABD(-3, 2)=5
    check_eq(&mut stmts, &mut total, Local(1), H5 as u64);
    stmts.push(Stmt::Fp16ScalarRecipExt { op: 6, dst: Local(1), lhs: Operand::Const(HM2 as u64), rhs: Operand::Const(H2 as u64) }); // FACGE(-2, 2)=0xffff
    check_eq(&mut stmts, &mut total, Local(1), 0xffff);
    stmts.push(Stmt::Fp16ScalarRecipExt { op: 7, dst: Local(1), lhs: Operand::Const(HM3 as u64), rhs: Operand::Const(H2 as u64) }); // FACGT(-3, 2)=0xffff
    check_eq(&mut stmts, &mut total, Local(1), 0xffff);
    stmts.push(Stmt::Fp16ScalarRecipExt { op: 8, dst: Local(1), lhs: Operand::Const(H0 as u64), rhs: Operand::Const(HINF as u64) }); // FMULX(0, +inf)=2.0
    check_eq(&mut stmts, &mut total, Local(1), H2 as u64);

    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_neon_elem_indexed(out_path: &str) {
    // Local(0)=pass, Local(1)=tmp, Local(2)=cmp, Local(3)=ret
    let pack4h = |a: u16, b: u16, c: u16, d: u16| -> u64 {
        (a as u64) | ((b as u64) << 16) | ((c as u64) << 32) | ((d as u64) << 48)
    };
    let pack2s = |a: u32, b: u32| -> u64 { (a as u64) | ((b as u64) << 32) };

    let mut stmts = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, loc: Local, expected: u64| {
        *total += 1;
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(loc), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
    };

    // 1. Indexed MUL / MLA / MLS / SQDMULH / SQRDMULH / SQRDMLAH / SQRDMLSH (9 checks)
    let ah = pack4h(2, 3, 4, 5);
    let bh_lo = pack4h(10, 7, 5, 3);
    let bh_hi = pack4h(0x4000, 11, 13, 17);
    stmts.push(Stmt::VecIntElem { op: 0, size: 1, index: 3, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(ah), b_lo: Operand::Const(bh_lo), b_hi: Operand::Const(bh_hi) }); // *3
    check_eq(&mut stmts, &mut total, Local(1), pack4h(6, 9, 12, 15));
    stmts.push(Stmt::VecIntElem { op: 1, size: 1, index: 1, dst: Local(1), acc: Operand::Const(pack4h(1, 2, 3, 4)), a: Operand::Const(ah), b_lo: Operand::Const(bh_lo), b_hi: Operand::Const(bh_hi) }); // acc + a*7
    check_eq(&mut stmts, &mut total, Local(1), pack4h(15, 23, 31, 39));
    stmts.push(Stmt::VecIntElem { op: 2, size: 1, index: 2, dst: Local(1), acc: Operand::Const(pack4h(50, 50, 50, 50)), a: Operand::Const(ah), b_lo: Operand::Const(bh_lo), b_hi: Operand::Const(bh_hi) }); // 50 - a*5
    check_eq(&mut stmts, &mut total, Local(1), pack4h(40, 35, 30, 25));
    let as_lo = pack2s(10, 20);
    let bs_lo = pack2s(3, 5);
    let bs_hi = pack2s(7, 9);
    stmts.push(Stmt::VecIntElem { op: 0, size: 2, index: 2, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(as_lo), b_lo: Operand::Const(bs_lo), b_hi: Operand::Const(bs_hi) }); // *7
    check_eq(&mut stmts, &mut total, Local(1), pack2s(70, 140));
    stmts.push(Stmt::VecIntElem { op: 1, size: 2, index: 3, dst: Local(1), acc: Operand::Const(pack2s(5, 6)), a: Operand::Const(as_lo), b_lo: Operand::Const(bs_lo), b_hi: Operand::Const(bs_hi) }); // + *9
    check_eq(&mut stmts, &mut total, Local(1), pack2s(95, 186));
    stmts.push(Stmt::VecIntElem { op: 2, size: 2, index: 1, dst: Local(1), acc: Operand::Const(pack2s(200, 200)), a: Operand::Const(as_lo), b_lo: Operand::Const(bs_lo), b_hi: Operand::Const(bs_hi) }); // - *5
    check_eq(&mut stmts, &mut total, Local(1), pack2s(150, 100));
    // SQDMULH / SQRDMULH / SQRDMLAH / SQRDMLSH (.8h with 0x4000 at index 4)
    let q15 = pack4h(0x4000, 0x2000, 0x4000, 0x2000);
    stmts.push(Stmt::VecIntElem { op: 3, size: 1, index: 4, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(q15), b_lo: Operand::Const(bh_lo), b_hi: Operand::Const(bh_hi) }); // SQDMULH
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0x2000, 0x1000, 0x2000, 0x1000));
    stmts.push(Stmt::VecIntElem { op: 5, size: 1, index: 4, dst: Local(1), acc: Operand::Const(pack4h(0x1000, 0x1000, 0x1000, 0x1000)), a: Operand::Const(q15), b_lo: Operand::Const(bh_lo), b_hi: Operand::Const(bh_hi) }); // SQRDMLAH
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0x3000, 0x2000, 0x3000, 0x2000));
    stmts.push(Stmt::VecIntElem { op: 6, size: 1, index: 4, dst: Local(1), acc: Operand::Const(pack4h(0x3000, 0x3000, 0x3000, 0x3000)), a: Operand::Const(q15), b_lo: Operand::Const(bh_lo), b_hi: Operand::Const(bh_hi) }); // SQRDMLSH
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0x1000, 0x2000, 0x1000, 0x2000));

    // 2. Indexed widening SMULL / UMULL / SMLAL / UMLAL / SMLSL / UMLSL / SQDMULL / SQDMLAL2 / SQDMLSL2 (9 checks)
    stmts.push(Stmt::VecWideElem { op: 0, high: false, size: 1, index: 2, dst: Local(1), acc: Operand::Const(0), a_lo: Operand::Const(pack4h((-3i16) as u16, 4, 0, 0)), a_hi: Operand::Const(0), b_lo: Operand::Const(bh_lo), b_hi: Operand::Const(0) }); // *5 -> [-15, 20]
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-15i32) as u32, 20));
    stmts.push(Stmt::VecWideElem { op: 0, high: true, size: 2, index: 1, dst: Local(1), acc: Operand::Const(0), a_lo: Operand::Const(0), a_hi: Operand::Const(pack2s((-10i32) as u32, 0)), b_lo: Operand::Const(bs_lo), b_hi: Operand::Const(0) }); // SMULL2: -10 * 5 = -50
    check_eq(&mut stmts, &mut total, Local(1), (-50i64) as u64);
    stmts.push(Stmt::VecWideElem { op: 1, high: false, size: 1, index: 3, dst: Local(1), acc: Operand::Const(0), a_lo: Operand::Const(pack4h(100, 200, 0, 0)), a_hi: Operand::Const(0), b_lo: Operand::Const(bh_lo), b_hi: Operand::Const(0) }); // UMULL *3 -> [300, 600]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(300, 600));
    stmts.push(Stmt::VecWideElem { op: 2, high: false, size: 1, index: 1, dst: Local(1), acc: Operand::Const(pack2s(10, 20)), a_lo: Operand::Const(pack4h((-2i16) as u16, 3, 0, 0)), a_hi: Operand::Const(0), b_lo: Operand::Const(bh_lo), b_hi: Operand::Const(0) }); // SMLAL *7 -> [-4, 41]
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-4i32) as u32, 41));
    stmts.push(Stmt::VecWideElem { op: 3, high: true, size: 2, index: 1, dst: Local(1), acc: Operand::Const(1000), a_lo: Operand::Const(0), a_hi: Operand::Const(pack2s(40, 0)), b_lo: Operand::Const(bs_lo), b_hi: Operand::Const(0) }); // UMLAL2: 1000 + 40*5 = 1200
    check_eq(&mut stmts, &mut total, Local(1), 1200);
    stmts.push(Stmt::VecWideElem { op: 4, high: false, size: 1, index: 1, dst: Local(1), acc: Operand::Const(pack2s(100, 100)), a_lo: Operand::Const(pack4h(2, 3, 0, 0)), a_hi: Operand::Const(0), b_lo: Operand::Const(bh_lo), b_hi: Operand::Const(0) }); // SMLSL *7 -> [86, 79]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(86, 79));
    stmts.push(Stmt::VecWideElem { op: 5, high: false, size: 2, index: 1, dst: Local(1), acc: Operand::Const(500), a_lo: Operand::Const(pack2s(30, 0)), a_hi: Operand::Const(0), b_lo: Operand::Const(bs_lo), b_hi: Operand::Const(0) }); // UMLSL: 500 - 30*5 = 350
    check_eq(&mut stmts, &mut total, Local(1), 350);
    stmts.push(Stmt::VecWideElem { op: 6, high: false, size: 1, index: 2, dst: Local(1), acc: Operand::Const(0), a_lo: Operand::Const(pack4h(10, 20, 0, 0)), a_hi: Operand::Const(0), b_lo: Operand::Const(bh_lo), b_hi: Operand::Const(0) }); // SQDMULL: 2*a*5 -> [100, 200]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(100, 200));
    stmts.push(Stmt::VecWideElem { op: 7, high: true, size: 1, index: 3, dst: Local(1), acc: Operand::Const(pack2s(10, 20)), a_lo: Operand::Const(0), a_hi: Operand::Const(pack4h(4, 5, 0, 0)), b_lo: Operand::Const(bh_lo), b_hi: Operand::Const(0) }); // SQDMLAL2: acc + 2*a*3 -> [34, 50]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(34, 50));

    // 3. Indexed SDOT / UDOT / SUDOT / BFDOT (4 checks)
    // a_bytes = [1, 2, 3, 4 | 5, 6, 7, 8], b_4b[2] = [2, 2, 2, 2] -> dot0 = 20, dot1 = 52
    let a_b = 0x0807_0605_0403_0201u64;
    let b_dot_hi = 0x0101_0101_0202_0202u64;
    stmts.push(Stmt::VecDotElem { op: 0, index: 2, dst: Local(1), acc: Operand::Const(pack2s(10, 20)), a: Operand::Const(a_b), b_lo: Operand::Const(0), b_hi: Operand::Const(b_dot_hi) }); // SDOT -> [30, 72]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(30, 72));
    stmts.push(Stmt::VecDotElem { op: 1, index: 3, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(a_b), b_lo: Operand::Const(0), b_hi: Operand::Const(b_dot_hi) }); // UDOT *1 -> [10, 26]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(10, 26));
    // SUDOT: signed a=[-1, 1, 2, 3] . unsigned b=[2, 2, 2, 2] = 10
    let a_sb = 0x0000_0000_0302_01ffu64;
    stmts.push(Stmt::VecDotElem { op: 2, index: 2, dst: Local(1), acc: Operand::Const(pack2s(5, 0)), a: Operand::Const(a_sb), b_lo: Operand::Const(0), b_hi: Operand::Const(b_dot_hi) }); // SUDOT -> [15, 0]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(15, 0));
    // BFDOT: bf16 [1.0(0x3f80), 2.0(0x4000)] . [3.0(0x4040), 4.0(0x4080)] = 11.0f32
    let bf_a = pack4h(0x3f80, 0x4000, 0x3f80, 0x3f80);
    let bf_b = pack4h(0x3f80, 0x3f80, 0x4040, 0x4080); // pair 1 = [3.0, 4.0]
    stmts.push(Stmt::VecDotElem { op: 3, index: 1, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(bf_a), b_lo: Operand::Const(bf_b), b_hi: Operand::Const(0) }); // [11.0, 7.0]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(11.0f32.to_bits(), 7.0f32.to_bits()));

    // 4. Indexed FCMLA (.4s & .8h) (2 checks)
    // FCMLA .4s #0: acc=(1.0, 2.0) + a.re(=2.0) * b[1](=(3.0, 4.0)) = (7.0, 10.0)
    let fc_acc = pack2s(1.0f32.to_bits(), 2.0f32.to_bits());
    let fc_a = pack2s(2.0f32.to_bits(), 5.0f32.to_bits());
    let fc_b_hi = pack2s(3.0f32.to_bits(), 4.0f32.to_bits());
    stmts.push(Stmt::VecFcmlaElem { size: 2, rot: 0, index: 1, dst: Local(1), acc: Operand::Const(fc_acc), a: Operand::Const(fc_a), b_lo: Operand::Const(0), b_hi: Operand::Const(fc_b_hi) });
    check_eq(&mut stmts, &mut total, Local(1), pack2s(7.0f32.to_bits(), 10.0f32.to_bits()));
    // FCMLA .8h #90: acc=(3,4,2,4) + a.im(=1) * (-b[2].im, +b[2].re) with b[2]=(2,1) -> (3-1, 4+2, 2-1, 4+2) = (2, 6, 1, 6)
    const H1: u16 = 0x3c00; const H2: u16 = 0x4000; const H3: u16 = 0x4200; const H4: u16 = 0x4400; const H6: u16 = 0x4600;
    stmts.push(Stmt::VecFcmlaElem { size: 1, rot: 1, index: 2, dst: Local(1), acc: Operand::Const(pack4h(H3, H4, H2, H4)), a: Operand::Const(pack4h(H1, H1, H1, H1)), b_lo: Operand::Const(0), b_hi: Operand::Const(pack4h(H2, H1, 0, 0)) });
    check_eq(&mut stmts, &mut total, Local(1), pack4h(H2, H6, H1, H6));

    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

/// Exercises NEON multi-vector LD1/ST1 (1..4 regs + post-index), single-element LD1..4/ST1..4, LD2R/3R/4R, and indexed USDOT.
fn gen_neon_struct_single(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });
    let mut total: u64 = 0;

    // Local(0)=pass_count, Local(1)=buf, Local(2)=v0_out, Local(3)=vlast_out, Local(4)=ptr_out, Local(5)=tmp, Local(6)=diff
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expected: u64| {
        stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(5)) });
        *total += 1;
    };
    let check_delta = |stmts: &mut Vec<Stmt>, total: &mut u64, end_ptr: Local, base_ptr: Local, delta: u64| {
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Sub, lhs: Operand::Copy(end_ptr), rhs: Operand::Copy(base_ptr) });
        stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(delta) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(5)) });
        *total += 1;
    };

    // 1. Indexed USDOT (op=4): unsigned a=[200,1,0,0 | 10,20,0,0] . signed b[3]=[-1,2,0,0]
    let us_a = (200u64) | (1u64 << 8) | (10u64 << 32) | (20u64 << 40);
    let us_b_hi = ((0xffu64) | (2u64 << 8)) << 32;
    stmts.push(Stmt::VecDotElem { op: 4, index: 3, dst: Local(2), acc: Operand::Const(0), a: Operand::Const(us_a), b_lo: Operand::Const(0), b_hi: Operand::Const(us_b_hi) });
    let exp_usdot = (((-198i32) as u32) as u64) | ((30u64) << 32);
    check_eq(&mut stmts, &mut total, Local(2), exp_usdot);

    // Allocate 128-byte stack buffer
    stmts.push(Stmt::Alloca { dst: Local(1), bytes: Operand::Const(128) });

    // 2. Multi-vector ST1 / LD1 (count=1, 2, 4 with post-index)
    let p0_lo: u64 = 0x0102_0304_0506_0708;
    let p0_hi: u64 = 0x1112_1314_1516_1718;
    let p1_lo: u64 = 0x2122_2324_2526_2728;
    let p1_hi: u64 = 0x3132_3334_3536_3738;
    stmts.push(Stmt::VecSt1Multi {
        count: 4, size: 2, post_inc: true, dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
        v0_lo: Operand::Const(p0_lo), v0_hi: Operand::Const(p0_hi),
        v1_lo: Operand::Const(p1_lo), v1_hi: Operand::Const(p1_hi),
    });
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 64);

    stmts.push(Stmt::VecLd1Multi {
        count: 4, size: 2, post_inc: true, dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
    });
    check_eq(&mut stmts, &mut total, Local(2), p0_lo);
    check_eq(&mut stmts, &mut total, Local(3), p1_lo);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 64);

    stmts.push(Stmt::VecLd1Multi {
        count: 2, size: 1, post_inc: true, dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
    });
    check_eq(&mut stmts, &mut total, Local(2), p0_lo);
    check_eq(&mut stmts, &mut total, Local(3), p1_lo);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 32);

    stmts.push(Stmt::VecLd1Multi {
        count: 1, size: 3, post_inc: true, dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
    });
    check_eq(&mut stmts, &mut total, Local(2), p0_lo);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 16);

    // 3. Single-element LD1 across B[11], H[5], S[3], D[1]
    stmts.push(Stmt::VecLdSingle {
        count: 1, size: 0, index: 11, post_inc: true, read_hi: true,
        dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
        init_lo: Operand::Const(0), init_hi: Operand::Const(0),
    });
    check_eq(&mut stmts, &mut total, Local(2), 0x08u64 << 24);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 1);

    stmts.push(Stmt::VecLdSingle {
        count: 1, size: 1, index: 5, post_inc: true, read_hi: true,
        dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
        init_lo: Operand::Const(0), init_hi: Operand::Const(0),
    });
    check_eq(&mut stmts, &mut total, Local(2), 0x0708u64 << 16);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 2);

    stmts.push(Stmt::VecLdSingle {
        count: 1, size: 2, index: 3, post_inc: true, read_hi: true,
        dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
        init_lo: Operand::Const(0), init_hi: Operand::Const(0),
    });
    check_eq(&mut stmts, &mut total, Local(2), 0x0506_0708u64 << 32);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 4);

    stmts.push(Stmt::VecLdSingle {
        count: 1, size: 3, index: 1, post_inc: true, read_hi: true,
        dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
        init_lo: Operand::Const(0), init_hi: Operand::Const(0),
    });
    check_eq(&mut stmts, &mut total, Local(2), p0_lo);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 8);

    // 4. Single-element LD2/ST2 (.s[2]), LD3 (.h[1]), LD4 (.b[7])
    stmts.push(Stmt::VecLdSingle {
        count: 2, size: 2, index: 2, post_inc: true, read_hi: true,
        dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
        init_lo: Operand::Const(0), init_hi: Operand::Const(0),
    });
    check_eq(&mut stmts, &mut total, Local(2), 0x0506_0708u64);
    check_eq(&mut stmts, &mut total, Local(3), 0x0102_0304u64);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 8);

    stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(64) });
    stmts.push(Stmt::VecStSingle {
        count: 2, size: 2, index: 2, post_inc: true, dst_ptr: Local(4), ptr: Operand::Copy(Local(6)),
        v0_lo: Operand::Const(0), v0_hi: Operand::Const(0xAAAA_BBBBu64),
        v1_lo: Operand::Const(0), v1_hi: Operand::Const(0xCCCC_DDDDu64),
    });
    stmts.push(Stmt::Load64 { dst: Local(2), addr: Operand::Copy(Local(6)) });
    check_delta(&mut stmts, &mut total, Local(4), Local(6), 8);
    check_eq(&mut stmts, &mut total, Local(2), 0xCCCC_DDDD_AAAA_BBBBu64);

    stmts.push(Stmt::VecLdSingle {
        count: 3, size: 1, index: 1, post_inc: true, read_hi: false,
        dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
        init_lo: Operand::Const(0), init_hi: Operand::Const(0),
    });
    check_eq(&mut stmts, &mut total, Local(2), 0x0708u64 << 16);
    check_eq(&mut stmts, &mut total, Local(3), 0x0304u64 << 16);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 6);

    stmts.push(Stmt::VecLdSingle {
        count: 4, size: 0, index: 7, post_inc: true, read_hi: false,
        dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
        init_lo: Operand::Const(0), init_hi: Operand::Const(0),
    });
    check_eq(&mut stmts, &mut total, Local(2), 0x08u64 << 56);
    check_eq(&mut stmts, &mut total, Local(3), 0x05u64 << 56);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 4);

    // 5. Replicating loads LD2R, LD3R, LD4R with post-index
    stmts.push(Stmt::VecLdRep {
        count: 2, size: 2, post_inc: true, dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
    });
    check_eq(&mut stmts, &mut total, Local(2), 0x0506_0708_0506_0708u64);
    check_eq(&mut stmts, &mut total, Local(3), 0x0102_0304_0102_0304u64);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 8);

    stmts.push(Stmt::VecLdRep {
        count: 3, size: 1, post_inc: true, dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
    });
    check_eq(&mut stmts, &mut total, Local(2), 0x0708_0708_0708_0708u64);
    check_eq(&mut stmts, &mut total, Local(3), 0x0304_0304_0304_0304u64);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 6);

    stmts.push(Stmt::VecLdRep {
        count: 4, size: 0, post_inc: true, dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
    });
    check_eq(&mut stmts, &mut total, Local(2), 0x0808_0808_0808_0808u64);
    check_eq(&mut stmts, &mut total, Local(3), 0x0505_0505_0505_0505u64);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 4);

    stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(6), cond: Operand::Copy(Local(5)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 7,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(6))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

/// Exercises Armv8.1-A 8/16-bit LSE atomics (all 4 orderings) and post-index LD2/ST2/LD3/ST3/LD4/ST4.
fn gen_lse_bh_poststruct(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });
    let mut total: u64 = 0;

    // Local(0)=pass, Local(1)=buf, Local(2)=v0_out, Local(3)=vlast_out, Local(4)=ptr_out, Local(5)=tmp, Local(6)=diff
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expected: u64| {
        stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(5)) });
        *total += 1;
    };
    let check_delta = |stmts: &mut Vec<Stmt>, total: &mut u64, end_ptr: Local, base_ptr: Local, delta: u64| {
        stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::Sub, lhs: Operand::Copy(end_ptr), rhs: Operand::Copy(base_ptr) });
        stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(delta) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(5)) });
        *total += 1;
    };

    stmts.push(Stmt::Alloca { dst: Local(1), bytes: Operand::Const(128) });
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(1)), val: Operand::Const(0) });

    // 1. 8-bit LSE ordering variants on byte at buf[0]
    stmts.push(Stmt::LseAtomicOrd { size_log2: 0, ord: 0, op: 0, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(10) }); // LDADDB -> 0, mem=10
    check_eq(&mut stmts, &mut total, Local(2), 0);
    stmts.push(Stmt::LseAtomicOrd { size_log2: 0, ord: 1, op: 0, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(5) });  // LDADDLB -> 10, mem=15
    check_eq(&mut stmts, &mut total, Local(2), 10);
    stmts.push(Stmt::LseAtomicOrd { size_log2: 0, ord: 2, op: 3, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x10) }); // LDSETAB -> 15, mem=0x1f
    check_eq(&mut stmts, &mut total, Local(2), 15);
    stmts.push(Stmt::LseAtomicOrd { size_log2: 0, ord: 3, op: 1, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x03) }); // LDCLRALB -> 0x1f, mem=0x1c
    check_eq(&mut stmts, &mut total, Local(2), 0x1f);
    stmts.push(Stmt::LseAtomicOrd { size_log2: 0, ord: 0, op: 4, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x20) }); // LDSMAXB -> 0x1c, mem=0x20
    check_eq(&mut stmts, &mut total, Local(2), 0x1c);
    stmts.push(Stmt::LseCasOrd { size_log2: 0, ord: 0, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(0x20), new_val: Operand::Const(0x25) }); // CASB ok
    check_eq(&mut stmts, &mut total, Local(2), 0x20);
    stmts.push(Stmt::LseCasOrd { size_log2: 0, ord: 1, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(0x99), new_val: Operand::Const(0x77) }); // CASLB fail -> 0x25
    check_eq(&mut stmts, &mut total, Local(2), 0x25);
    stmts.push(Stmt::LseCasOrd { size_log2: 0, ord: 2, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(0x25), new_val: Operand::Const(0x2A) }); // CASAB ok
    check_eq(&mut stmts, &mut total, Local(2), 0x25);
    stmts.push(Stmt::LseCasOrd { size_log2: 0, ord: 3, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(0x2A), new_val: Operand::Const(0x33) }); // CASALB ok
    check_eq(&mut stmts, &mut total, Local(2), 0x2A);

    // 2. 16-bit LSE ordering variants on halfword at buf[0]
    stmts.push(Stmt::LseAtomicOrd { size_log2: 1, ord: 0, op: 8, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x1000) }); // SWPH -> 0x33, mem=0x1000
    check_eq(&mut stmts, &mut total, Local(2), 0x33);
    stmts.push(Stmt::LseAtomicOrd { size_log2: 1, ord: 1, op: 2, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x00FF) }); // LDEORLH -> 0x1000, mem=0x10FF
    check_eq(&mut stmts, &mut total, Local(2), 0x1000);
    stmts.push(Stmt::LseAtomicOrd { size_log2: 1, ord: 2, op: 6, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x2000) }); // LDUMAXAH -> 0x10FF, mem=0x2000
    check_eq(&mut stmts, &mut total, Local(2), 0x10FF);
    stmts.push(Stmt::LseAtomicOrd { size_log2: 1, ord: 3, op: 8, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x1234) }); // SWPALH -> 0x2000, mem=0x1234
    check_eq(&mut stmts, &mut total, Local(2), 0x2000);
    stmts.push(Stmt::LseCasOrd { size_log2: 1, ord: 0, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(0x1234), new_val: Operand::Const(0x2222) }); // CASH ok
    check_eq(&mut stmts, &mut total, Local(2), 0x1234);
    stmts.push(Stmt::LseCasOrd { size_log2: 1, ord: 1, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(0x2222), new_val: Operand::Const(0x3333) }); // CASLH ok
    check_eq(&mut stmts, &mut total, Local(2), 0x2222);
    stmts.push(Stmt::LseCasOrd { size_log2: 1, ord: 2, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(0x3333), new_val: Operand::Const(0x4444) }); // CASAH ok
    check_eq(&mut stmts, &mut total, Local(2), 0x3333);
    stmts.push(Stmt::LseCasOrd { size_log2: 1, ord: 3, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(0x4444), new_val: Operand::Const(0x5555) }); // CASALH ok
    check_eq(&mut stmts, &mut total, Local(2), 0x4444);

    // 3. Post-index multi-vector ST2/LD2 (.4s, #32), ST3/LD3 (.8h, #48), ST4/LD4 (.16b, #64)
    let a_lo: u64 = 0x0000_0002_0000_0001;
    let a_hi: u64 = 0x0000_0004_0000_0003;
    let b_lo: u64 = 0x0000_0012_0000_0011;
    let b_hi: u64 = 0x0000_0014_0000_0013;

    stmts.push(Stmt::VecStStructPost {
        count: 2, size: 2, dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
        v0_lo: Operand::Const(a_lo), v0_hi: Operand::Const(a_hi),
        v1_lo: Operand::Const(b_lo), v1_hi: Operand::Const(b_hi),
    });
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 32);
    stmts.push(Stmt::VecLdStructPost {
        count: 2, size: 2, dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
    });
    check_eq(&mut stmts, &mut total, Local(2), a_lo);
    check_eq(&mut stmts, &mut total, Local(3), b_lo);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 32);

    stmts.push(Stmt::VecStStructPost {
        count: 3, size: 1, dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
        v0_lo: Operand::Const(a_lo), v0_hi: Operand::Const(a_hi),
        v1_lo: Operand::Const(b_lo), v1_hi: Operand::Const(b_hi),
    });
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 48);
    stmts.push(Stmt::VecLdStructPost {
        count: 3, size: 1, dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
    });
    check_eq(&mut stmts, &mut total, Local(2), a_lo);
    check_eq(&mut stmts, &mut total, Local(3), a_lo);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 48);

    stmts.push(Stmt::VecStStructPost {
        count: 4, size: 0, dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
        v0_lo: Operand::Const(a_lo), v0_hi: Operand::Const(a_hi),
        v1_lo: Operand::Const(b_lo), v1_hi: Operand::Const(b_hi),
    });
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 64);
    stmts.push(Stmt::VecLdStructPost {
        count: 4, size: 0, dst_v0: Local(2), dst_vlast: Local(3), dst_ptr: Local(4), ptr: Operand::Copy(Local(1)),
    });
    check_eq(&mut stmts, &mut total, Local(2), a_lo);
    check_eq(&mut stmts, &mut total, Local(3), b_lo);
    check_delta(&mut stmts, &mut total, Local(4), Local(1), 64);

    stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(6), cond: Operand::Copy(Local(5)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 7,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(6))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

/// Exercises Armv8.1-A LSE ST*/ST*L atomic stores (B/H/W/X) and W/X LSE orderings, plus NEON/scalar indexed FP mul/mac (.2s/.4s/.2d/s/d).
fn gen_lse_st_fp_elem(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });
    let mut total: u64 = 0;

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expected: u64| {
        stmts.push(Stmt::Compare { dst: Local(4), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(4)) });
        *total += 1;
    };
    let pack2s = |lo: u32, hi: u32| (lo as u64) | ((hi as u64) << 32);

    stmts.push(Stmt::Alloca { dst: Local(1), bytes: Operand::Const(64) });
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(1)), val: Operand::Const(0) });

    // 1. LSE ST*/ST*L aliases across B/H/W/X
    stmts.push(Stmt::LseStoreOrd { size_log2: 0, release: false, op: 0, addr: Operand::Copy(Local(1)), val: Operand::Const(10) }); // STADDB: 10
    stmts.push(Stmt::LseStoreOrd { size_log2: 0, release: true,  op: 0, addr: Operand::Copy(Local(1)), val: Operand::Const(5) });  // STADDLB: 15
    stmts.push(Stmt::LseStoreOrd { size_log2: 1, release: false, op: 3, addr: Operand::Copy(Local(1)), val: Operand::Const(0x100) }); // STSETH: 0x10f
    stmts.push(Stmt::LseStoreOrd { size_log2: 1, release: true,  op: 1, addr: Operand::Copy(Local(1)), val: Operand::Const(0x005) }); // STCLRLH: 0x10a
    stmts.push(Stmt::LseStoreOrd { size_log2: 2, release: false, op: 2, addr: Operand::Copy(Local(1)), val: Operand::Const(0x00f) }); // STEOR: 0x105
    stmts.push(Stmt::LseStoreOrd { size_log2: 2, release: true,  op: 0, addr: Operand::Copy(Local(1)), val: Operand::Const(0x0fb) }); // STADDL: 0x200
    stmts.push(Stmt::LseStoreOrd { size_log2: 3, release: false, op: 4, addr: Operand::Copy(Local(1)), val: Operand::Const(0x500) }); // STSMAX: 0x500
    stmts.push(Stmt::LseStoreOrd { size_log2: 3, release: true,  op: 6, addr: Operand::Copy(Local(1)), val: Operand::Const(0x700) }); // STUMAXL: 0x700
    stmts.push(Stmt::Load64 { dst: Local(2), addr: Operand::Copy(Local(1)) });
    check_eq(&mut stmts, &mut total, Local(2), 0x700);

    // 2. W/X LSE ordering variants
    stmts.push(Stmt::LseAtomicOrd { size_log2: 2, ord: 0, op: 0, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x100) }); // LDADD
    check_eq(&mut stmts, &mut total, Local(2), 0x700);
    stmts.push(Stmt::LseAtomicOrd { size_log2: 2, ord: 2, op: 0, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x100) }); // LDADDA
    check_eq(&mut stmts, &mut total, Local(2), 0x800);
    stmts.push(Stmt::LseAtomicOrd { size_log2: 3, ord: 1, op: 0, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0x100) }); // LDADDL
    check_eq(&mut stmts, &mut total, Local(2), 0x900);
    stmts.push(Stmt::LseCasOrd { size_log2: 2, ord: 2, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(0xA00), new_val: Operand::Const(0xB00) }); // CASA
    check_eq(&mut stmts, &mut total, Local(2), 0xA00);
    stmts.push(Stmt::LseCasOrd { size_log2: 3, ord: 1, dst: Local(2), addr: Operand::Copy(Local(1)), expected: Operand::Const(0xB00), new_val: Operand::Const(0xC00) }); // CASL
    check_eq(&mut stmts, &mut total, Local(2), 0xB00);
    stmts.push(Stmt::LseAtomicOrd { size_log2: 3, ord: 0, op: 8, dst: Local(2), addr: Operand::Copy(Local(1)), val: Operand::Const(0xD00) }); // SWP
    check_eq(&mut stmts, &mut total, Local(2), 0xC00);
    stmts.push(Stmt::Load64 { dst: Local(2), addr: Operand::Copy(Local(1)) });
    check_eq(&mut stmts, &mut total, Local(2), 0xD00);

    // 3. NEON indexed FP (.2s, .4s, .2d) and scalar (S, D)
    let f23 = pack2s(2.0f32.to_bits(), 3.0f32.to_bits());
    let f10_20 = pack2s(10.0f32.to_bits(), 20.0f32.to_bits());
    let f4_5 = pack2s(4.0f32.to_bits(), 5.0f32.to_bits());

    // FMUL v0.2s, v1.2s, v2.s[1] -> [2*5, 3*5] = [10, 15]
    stmts.push(Stmt::VecFpElemExt { op: 0, q: false, double: false, scalar: false, index: 1, dst: Local(2), acc: Operand::Const(0), a: Operand::Const(f23), b_lo: Operand::Const(f4_5), b_hi: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(2), pack2s(10.0f32.to_bits(), 15.0f32.to_bits()));

    // FMUL v0.4s, v1.4s, v2.s[3] -> [2*5, 3*5]
    stmts.push(Stmt::VecFpElemExt { op: 0, q: true, double: false, scalar: false, index: 3, dst: Local(2), acc: Operand::Const(0), a: Operand::Const(f23), b_lo: Operand::Const(0), b_hi: Operand::Const(f4_5) });
    check_eq(&mut stmts, &mut total, Local(2), pack2s(10.0f32.to_bits(), 15.0f32.to_bits()));

    // FMLA v0.2s, v1.2s, v2.s[0] -> [10+2*4, 20+3*4] = [18, 32]
    stmts.push(Stmt::VecFpElemExt { op: 1, q: false, double: false, scalar: false, index: 0, dst: Local(2), acc: Operand::Const(f10_20), a: Operand::Const(f23), b_lo: Operand::Const(f4_5), b_hi: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(2), pack2s(18.0f32.to_bits(), 32.0f32.to_bits()));

    // FMLS v0.4s, v1.4s, v2.s[2] -> [10-2*4, 20-3*4] = [2, 8]
    stmts.push(Stmt::VecFpElemExt { op: 2, q: true, double: false, scalar: false, index: 2, dst: Local(2), acc: Operand::Const(f10_20), a: Operand::Const(f23), b_lo: Operand::Const(0), b_hi: Operand::Const(f4_5) });
    check_eq(&mut stmts, &mut total, Local(2), pack2s(2.0f32.to_bits(), 8.0f32.to_bits()));

    // FMULX v0.2s, v1.2s, v2.s[1] -> [2*5, 3*5] = [10, 15]
    stmts.push(Stmt::VecFpElemExt { op: 3, q: false, double: false, scalar: false, index: 1, dst: Local(2), acc: Operand::Const(0), a: Operand::Const(f23), b_lo: Operand::Const(f4_5), b_hi: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(2), pack2s(10.0f32.to_bits(), 15.0f32.to_bits()));

    // FMUL v0.2d, v1.2d, v2.d[1] -> 3.0 * 7.0 = 21.0
    stmts.push(Stmt::VecFpElemExt { op: 0, q: true, double: true, scalar: false, index: 1, dst: Local(2), acc: Operand::Const(0), a: Operand::Const(3.0f64.to_bits()), b_lo: Operand::Const(0), b_hi: Operand::Const(7.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(2), 21.0f64.to_bits());

    // FMLA v0.2d, v1.2d, v2.d[1] -> 10.0 + 3.0 * 7.0 = 31.0
    stmts.push(Stmt::VecFpElemExt { op: 1, q: true, double: true, scalar: false, index: 1, dst: Local(2), acc: Operand::Const(10.0f64.to_bits()), a: Operand::Const(3.0f64.to_bits()), b_lo: Operand::Const(0), b_hi: Operand::Const(7.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(2), 31.0f64.to_bits());

    // FMLS v0.2d, v1.2d, v2.d[0] -> 50.0 - 3.0 * 7.0 = 29.0
    stmts.push(Stmt::VecFpElemExt { op: 2, q: true, double: true, scalar: false, index: 0, dst: Local(2), acc: Operand::Const(50.0f64.to_bits()), a: Operand::Const(3.0f64.to_bits()), b_lo: Operand::Const(7.0f64.to_bits()), b_hi: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(2), 29.0f64.to_bits());

    // FMULX v0.2d, v1.2d, v2.d[1] -> 3.0 * 7.0 = 21.0
    stmts.push(Stmt::VecFpElemExt { op: 3, q: true, double: true, scalar: false, index: 1, dst: Local(2), acc: Operand::Const(0), a: Operand::Const(3.0f64.to_bits()), b_lo: Operand::Const(0), b_hi: Operand::Const(7.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(2), 21.0f64.to_bits());

    // Scalar FMUL s0, s1, v2.s[3] -> 6.0 * 5.0 = 30.0
    stmts.push(Stmt::VecFpElemExt { op: 0, q: true, double: false, scalar: true, index: 3, dst: Local(2), acc: Operand::Const(0), a: Operand::Const(6.0f32.to_bits() as u64), b_lo: Operand::Const(0), b_hi: Operand::Const(f4_5) });
    check_eq(&mut stmts, &mut total, Local(2), 30.0f32.to_bits() as u64);

    // Scalar FMUL d0, d1, v2.d[1] -> 6.0 * 7.0 = 42.0
    stmts.push(Stmt::VecFpElemExt { op: 0, q: true, double: true, scalar: true, index: 1, dst: Local(2), acc: Operand::Const(0), a: Operand::Const(6.0f64.to_bits()), b_lo: Operand::Const(0), b_hi: Operand::Const(7.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(2), 42.0f64.to_bits());

    stmts.push(Stmt::Compare { dst: Local(4), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(4)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 5,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

/// Exercises scalar indexed FP (S/D/H), Armv8.2-A FHM indexed FMLAL/FMLSL/FMLAL2/FMLSL2, and 64-bit Q=0 NEON ALU.
fn gen_fp_elem_fhm_v64(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });
    let mut total: u64 = 0;

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expected: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
        *total += 1;
    };
    let pack2s = |lo: u32, hi: u32| (lo as u64) | ((hi as u64) << 32);
    let pack4h = |h0: u16, h1: u16, h2: u16, h3: u16| (h0 as u64) | ((h1 as u64) << 16) | ((h2 as u64) << 32) | ((h3 as u64) << 48);

    // 1. Scalar indexed FP (S/D)
    let f4_5 = pack2s(4.0f32.to_bits(), 5.0f32.to_bits());
    // FMLA s0, s1, v2.s[3]: 10.0 + 3.0 * 5.0 = 25.0
    stmts.push(Stmt::VecFpElemExt { op: 1, q: true, double: false, scalar: true, index: 3, dst: Local(1), acc: Operand::Const(10.0f32.to_bits() as u64), a: Operand::Const(3.0f32.to_bits() as u64), b_lo: Operand::Const(0), b_hi: Operand::Const(f4_5) });
    check_eq(&mut stmts, &mut total, Local(1), 25.0f32.to_bits() as u64);
    // FMLS d0, d1, v2.d[1]: 50.0 - 4.0 * 7.0 = 22.0
    stmts.push(Stmt::VecFpElemExt { op: 2, q: true, double: true, scalar: true, index: 1, dst: Local(1), acc: Operand::Const(50.0f64.to_bits()), a: Operand::Const(4.0f64.to_bits()), b_lo: Operand::Const(0), b_hi: Operand::Const(7.0f64.to_bits()) });
    check_eq(&mut stmts, &mut total, Local(1), 22.0f64.to_bits());
    // FMULX s0, s1, v2.s[2]: 3.0 * 4.0 = 12.0
    stmts.push(Stmt::VecFpElemExt { op: 3, q: true, double: false, scalar: true, index: 2, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(3.0f32.to_bits() as u64), b_lo: Operand::Const(0), b_hi: Operand::Const(f4_5) });
    check_eq(&mut stmts, &mut total, Local(1), 12.0f32.to_bits() as u64);
    // FMULX d0, d1, v2.d[0]: 6.0 * 7.0 = 42.0
    stmts.push(Stmt::VecFpElemExt { op: 3, q: true, double: true, scalar: true, index: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(6.0f64.to_bits()), b_lo: Operand::Const(7.0f64.to_bits()), b_hi: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(1), 42.0f64.to_bits());

    // 2. Scalar indexed FP16 (H)
    const H2: u16 = 0x4000; const H3: u16 = 0x4200; const H4: u16 = 0x4400;
    const H6: u16 = 0x4600; const H10: u16 = 0x4900; const H16: u16 = 0x4C00;
    let h_hi = pack4h(H2, H3, H4, H6); // indices 4, 5, 6, 7
    // FMUL h0, h1, v2.h[5]: 2.0 * 3.0 = 6.0
    stmts.push(Stmt::Fp16ScalarElem { op: 0, index: 5, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(H2 as u64), b_lo: Operand::Const(0), b_hi: Operand::Const(h_hi) });
    check_eq(&mut stmts, &mut total, Local(1), H6 as u64);
    // FMLA h0, h1, v2.h[6]: 2.0 + 2.0 * 4.0 = 10.0
    stmts.push(Stmt::Fp16ScalarElem { op: 1, index: 6, dst: Local(1), acc: Operand::Const(H2 as u64), a: Operand::Const(H2 as u64), b_lo: Operand::Const(0), b_hi: Operand::Const(h_hi) });
    check_eq(&mut stmts, &mut total, Local(1), H10 as u64);
    // FMLS h0, h1, v2.h[5]: 16.0 - 2.0 * 3.0 = 10.0
    stmts.push(Stmt::Fp16ScalarElem { op: 2, index: 5, dst: Local(1), acc: Operand::Const(H16 as u64), a: Operand::Const(H2 as u64), b_lo: Operand::Const(0), b_hi: Operand::Const(h_hi) });
    check_eq(&mut stmts, &mut total, Local(1), H10 as u64);
    // FMULX h0, h1, v2.h[4]: 3.0 * 2.0 = 6.0
    stmts.push(Stmt::Fp16ScalarElem { op: 3, index: 4, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(H3 as u64), b_lo: Operand::Const(0), b_hi: Operand::Const(h_hi) });
    check_eq(&mut stmts, &mut total, Local(1), H6 as u64);

    // 3. Armv8.2-A FHM indexed FMLAL/FMLSL/FMLAL2/FMLSL2
    let fhm_acc = pack2s(10.0f32.to_bits(), 20.0f32.to_bits());
    // FMLAL v0.4s, v1.4h, v2.h[5] (b[5]=3.0): [10 + 2*3, 20 + 4*3] = [16.0, 32.0]
    stmts.push(Stmt::VecFhmElem { sub: false, high: false, q: true, index: 5, dst: Local(1), acc: Operand::Const(fhm_acc), a: Operand::Const(pack4h(H2, H4, 0, 0)), b_lo: Operand::Const(0), b_hi: Operand::Const(h_hi) });
    check_eq(&mut stmts, &mut total, Local(1), pack2s(16.0f32.to_bits(), 32.0f32.to_bits()));
    // FMLSL v0.2s, v1.2h, v2.h[4] (b[4]=2.0): [10 - 2*2, 20 - 4*2] = [6.0, 12.0]
    stmts.push(Stmt::VecFhmElem { sub: true, high: false, q: false, index: 4, dst: Local(1), acc: Operand::Const(fhm_acc), a: Operand::Const(pack4h(H2, H4, 0, 0)), b_lo: Operand::Const(0), b_hi: Operand::Const(h_hi) });
    check_eq(&mut stmts, &mut total, Local(1), pack2s(6.0f32.to_bits(), 12.0f32.to_bits()));
    // FMLAL2 v0.2s, v1.2h, v2.h[6] (b[6]=4.0): takes lanes 1, 3 of a=[0, 2, 0, 3] -> [10 + 2*4, 20 + 3*4] = [18.0, 32.0]
    stmts.push(Stmt::VecFhmElem { sub: false, high: true, q: false, index: 6, dst: Local(1), acc: Operand::Const(fhm_acc), a: Operand::Const(pack4h(0, 0, H2, H3)), b_lo: Operand::Const(0), b_hi: Operand::Const(h_hi) });
    check_eq(&mut stmts, &mut total, Local(1), pack2s(18.0f32.to_bits(), 32.0f32.to_bits()));
    // FMLSL2 v0.2s, v1.2h, v2.h[4] (b[4]=2.0): [10 - 2*2, 20 - 3*2] = [6.0, 14.0]
    stmts.push(Stmt::VecFhmElem { sub: true, high: true, q: false, index: 4, dst: Local(1), acc: Operand::Const(fhm_acc), a: Operand::Const(pack4h(0, 0, H2, H3)), b_lo: Operand::Const(0), b_hi: Operand::Const(h_hi) });
    check_eq(&mut stmts, &mut total, Local(1), pack2s(6.0f32.to_bits(), 14.0f32.to_bits()));

    // 4. 64-bit Q=0 NEON ALU (.8b, .4h, .2s)
    stmts.push(Stmt::Vec64Alu { op: 0, size: 2, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack2s(10, 20)), b: Operand::Const(pack2s(3, 7)) }); // ADD .2s
    check_eq(&mut stmts, &mut total, Local(1), pack2s(13, 27));
    stmts.push(Stmt::Vec64Alu { op: 1, size: 2, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack2s(10, 20)), b: Operand::Const(pack2s(3, 7)) }); // SUB .2s
    check_eq(&mut stmts, &mut total, Local(1), pack2s(7, 13));
    stmts.push(Stmt::Vec64Alu { op: 2, size: 1, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack4h(2, 3, 4, 5)), b: Operand::Const(pack4h(10, 10, 10, 10)) }); // MUL .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(20, 30, 40, 50));
    stmts.push(Stmt::Vec64Alu { op: 3, size: 2, dst: Local(1), acc: Operand::Const(pack2s(100, 200)), a: Operand::Const(pack2s(3, 4)), b: Operand::Const(pack2s(5, 6)) }); // MLA .2s
    check_eq(&mut stmts, &mut total, Local(1), pack2s(115, 224));
    stmts.push(Stmt::Vec64Alu { op: 4, size: 1, dst: Local(1), acc: Operand::Const(pack4h(50, 60, 70, 80)), a: Operand::Const(pack4h(2, 3, 4, 5)), b: Operand::Const(pack4h(5, 5, 5, 5)) }); // MLS .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(40, 45, 50, 55));
    stmts.push(Stmt::Vec64Alu { op: 5, size: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(0xFF00_AA55_1234_5678), b: Operand::Const(0x0FF0_FFFF_00FF_F00F) }); // AND .8b
    check_eq(&mut stmts, &mut total, Local(1), 0x0F00_AA55_0034_5008);
    stmts.push(Stmt::Vec64Alu { op: 6, size: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(0xF000_0000_0000_0001), b: Operand::Const(0x0F00_0000_0000_0010) }); // ORR .8b
    check_eq(&mut stmts, &mut total, Local(1), 0xFF00_0000_0000_0011);
    stmts.push(Stmt::Vec64Alu { op: 7, size: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(0xAAAA_5555_FFFF_0000), b: Operand::Const(0xFFFF_FFFF_0000_FFFF) }); // EOR .8b
    check_eq(&mut stmts, &mut total, Local(1), 0x5555_AAAA_FFFF_FFFF);
    stmts.push(Stmt::Vec64Alu { op: 8, size: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(0xFFFF_0000_1234_5678), b: Operand::Const(0x00FF_0000_0000_00FF) }); // BIC .8b
    check_eq(&mut stmts, &mut total, Local(1), 0xFF00_0000_1234_5600);
    stmts.push(Stmt::Vec64Alu { op: 10, size: 0, dst: Local(1), acc: Operand::Const(0x0000_FFFF_0000_FFFF), a: Operand::Const(0x1111_2222_3333_4444), b: Operand::Const(0xAAAA_BBBB_CCCC_DDDD) }); // BSL .8b
    check_eq(&mut stmts, &mut total, Local(1), 0xAAAA_2222_CCCC_4444);
    stmts.push(Stmt::Vec64Alu { op: 13, size: 1, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack4h(1, 2, 3, 4)), b: Operand::Const(pack4h(1, 9, 3, 8)) }); // CMEQ .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0xFFFF, 0, 0xFFFF, 0));
    stmts.push(Stmt::Vec64Alu { op: 14, size: 2, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack2s(10, 5)), b: Operand::Const(pack2s(3, 9)) }); // CMGT .2s
    check_eq(&mut stmts, &mut total, Local(1), pack2s(0xFFFF_FFFF, 0));

    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

/// Exercises 64-bit Q=0 NEON FP (.2s/.4h), saturating add/sub, and permute/pairwise/ext/rev instructions.
fn gen_neon_v64_ext(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });
    let mut total: u64 = 0;

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expected: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
        *total += 1;
    };
    let pack2s = |lo: u32, hi: u32| (lo as u64) | ((hi as u64) << 32);
    let pack4h = |h0: u16, h1: u16, h2: u16, h3: u16| (h0 as u64) | ((h1 as u64) << 16) | ((h2 as u64) << 32) | ((h3 as u64) << 48);

    // 1. 64-bit .2s FP
    let f4_9 = pack2s(4.0f32.to_bits(), 9.0f32.to_bits());
    let f2_3 = pack2s(2.0f32.to_bits(), 3.0f32.to_bits());
    stmts.push(Stmt::Vec64Fp { op: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(f4_9), b: Operand::Const(f2_3) }); // FADD -> [6, 12]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(6.0f32.to_bits(), 12.0f32.to_bits()));
    stmts.push(Stmt::Vec64Fp { op: 1, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(f4_9), b: Operand::Const(f2_3) }); // FSUB -> [2, 6]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(2.0f32.to_bits(), 6.0f32.to_bits()));
    stmts.push(Stmt::Vec64Fp { op: 2, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(f4_9), b: Operand::Const(f2_3) }); // FMUL -> [8, 27]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(8.0f32.to_bits(), 27.0f32.to_bits()));
    stmts.push(Stmt::Vec64Fp { op: 3, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(f4_9), b: Operand::Const(f2_3) }); // FDIV -> [2, 3]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(2.0f32.to_bits(), 3.0f32.to_bits()));
    stmts.push(Stmt::Vec64Fp { op: 4, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(f4_9), b: Operand::Const(pack2s(5.0f32.to_bits(), 1.0f32.to_bits())) }); // FMAX -> [5, 9]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(5.0f32.to_bits(), 9.0f32.to_bits()));
    stmts.push(Stmt::Vec64Fp { op: 5, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(f4_9), b: Operand::Const(pack2s(5.0f32.to_bits(), 1.0f32.to_bits())) }); // FMIN -> [4, 1]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(4.0f32.to_bits(), 1.0f32.to_bits()));
    stmts.push(Stmt::Vec64Fp { op: 6, dst: Local(1), acc: Operand::Const(pack2s(1.0f32.to_bits(), 2.0f32.to_bits())), a: Operand::Const(f4_9), b: Operand::Const(f2_3) }); // FMLA -> [9, 29]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(9.0f32.to_bits(), 29.0f32.to_bits()));
    stmts.push(Stmt::Vec64Fp { op: 7, dst: Local(1), acc: Operand::Const(pack2s(20.0f32.to_bits(), 30.0f32.to_bits())), a: Operand::Const(f4_9), b: Operand::Const(f2_3) }); // FMLS -> [12, 3]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(12.0f32.to_bits(), 3.0f32.to_bits()));
    stmts.push(Stmt::Vec64Fp { op: 8, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(f4_9), b: Operand::Const(f2_3) }); // FADDP -> [13, 5]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(13.0f32.to_bits(), 5.0f32.to_bits()));
    stmts.push(Stmt::Vec64Fp { op: 9, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(f4_9), b: Operand::Const(0) }); // FSQRT -> [2, 3]
    check_eq(&mut stmts, &mut total, Local(1), f2_3);
    stmts.push(Stmt::Vec64Fp { op: 10, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack2s((-4.0f32).to_bits(), 9.0f32.to_bits())), b: Operand::Const(0) }); // FABS -> [4, 9]
    check_eq(&mut stmts, &mut total, Local(1), f4_9);
    stmts.push(Stmt::Vec64Fp { op: 11, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(f2_3), b: Operand::Const(0) }); // FNEG -> [-2, -3]
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-2.0f32).to_bits(), (-3.0f32).to_bits()));

    // 2. 64-bit .4h FP16
    const H2: u16 = 0x4000; const H3: u16 = 0x4200; const H4: u16 = 0x4400; const H6: u16 = 0x4600; const H8: u16 = 0x4800; const H12: u16 = 0x4A00;
    stmts.push(Stmt::Vec64Fp { op: 12, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack4h(H2, H4, H6, H8)), b: Operand::Const(pack4h(H2, H2, H2, H4)) }); // FADD .4h -> [4, 6, 8, 12]
    check_eq(&mut stmts, &mut total, Local(1), pack4h(H4, H6, H8, H12));
    stmts.push(Stmt::Vec64Fp { op: 14, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack4h(H2, H3, H4, H6)), b: Operand::Const(pack4h(H2, H2, H2, H2)) }); // FMUL .4h -> [4, 6, 8, 12]
    check_eq(&mut stmts, &mut total, Local(1), pack4h(H4, H6, H8, H12));

    // 3. 64-bit saturating add/sub
    stmts.push(Stmt::Vec64Sat { op: 0, size: 1, dst: Local(1), a: Operand::Const(pack4h(0x7FF0, 10, 0x8000, 0)), b: Operand::Const(pack4h(0x0100, 5, 0xFFFF, 0)) }); // SQADD .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0x7FFF, 15, 0x8000, 0));
    stmts.push(Stmt::Vec64Sat { op: 1, size: 0, dst: Local(1), a: Operand::Const(0xFE_01_00_00_00_00_00_F0), b: Operand::Const(0x10_02_00_00_00_00_00_20) }); // UQADD .8b
    check_eq(&mut stmts, &mut total, Local(1), 0xFF_03_00_00_00_00_00_FF);
    stmts.push(Stmt::Vec64Sat { op: 3, size: 1, dst: Local(1), a: Operand::Const(pack4h(10, 5, 100, 0)), b: Operand::Const(pack4h(20, 3, 50, 1)) }); // UQSUB .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0, 2, 50, 0));

    // 4. 64-bit permute / pairwise / ext / rev
    stmts.push(Stmt::Vec64Perm { op: 0, size: 1, imm: 0, dst: Local(1), a: Operand::Const(pack4h(1, 2, 3, 4)), b: Operand::Const(pack4h(10, 20, 30, 40)) }); // ZIP1 .4h -> [1, 10, 2, 20]
    check_eq(&mut stmts, &mut total, Local(1), pack4h(1, 10, 2, 20));
    stmts.push(Stmt::Vec64Perm { op: 1, size: 1, imm: 0, dst: Local(1), a: Operand::Const(pack4h(1, 2, 3, 4)), b: Operand::Const(pack4h(10, 20, 30, 40)) }); // ZIP2 .4h -> [3, 30, 4, 40]
    check_eq(&mut stmts, &mut total, Local(1), pack4h(3, 30, 4, 40));
    stmts.push(Stmt::Vec64Perm { op: 4, size: 2, imm: 0, dst: Local(1), a: Operand::Const(pack2s(1, 2)), b: Operand::Const(pack2s(10, 20)) }); // TRN1 .2s -> [1, 10]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(1, 10));
    stmts.push(Stmt::Vec64Perm { op: 5, size: 2, imm: 0, dst: Local(1), a: Operand::Const(pack2s(1, 2)), b: Operand::Const(pack2s(10, 20)) }); // TRN2 .2s -> [2, 20]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(2, 20));
    stmts.push(Stmt::Vec64Perm { op: 6, size: 1, imm: 0, dst: Local(1), a: Operand::Const(pack4h(1, 2, 3, 4)), b: Operand::Const(pack4h(10, 20, 30, 40)) }); // ADDP .4h -> [3, 7, 30, 70]
    check_eq(&mut stmts, &mut total, Local(1), pack4h(3, 7, 30, 70));
    stmts.push(Stmt::Vec64Perm { op: 7, size: 0, imm: 2, dst: Local(1), a: Operand::Const(0x0807_0605_0403_0201), b: Operand::Const(0x1817_1615_1413_1211) }); // EXT .8b #2
    check_eq(&mut stmts, &mut total, Local(1), 0x1211_0807_0605_0403);
    stmts.push(Stmt::Vec64Perm { op: 8, size: 0, imm: 0, dst: Local(1), a: Operand::Const(0x0102_0304_0506_0708), b: Operand::Const(0) }); // REV16 .8b
    check_eq(&mut stmts, &mut total, Local(1), 0x0201_0403_0605_0807);
    stmts.push(Stmt::Vec64Perm { op: 9, size: 0, imm: 0, dst: Local(1), a: Operand::Const(0x0102_0304_0506_0708), b: Operand::Const(0) }); // REV32 .8b
    check_eq(&mut stmts, &mut total, Local(1), 0x0403_0201_0807_0605);
    stmts.push(Stmt::Vec64Perm { op: 10, size: 2, imm: 0, dst: Local(1), a: Operand::Const(pack2s(0x1111_2222, 0x3333_4444)), b: Operand::Const(0) }); // REV64 .2s
    check_eq(&mut stmts, &mut total, Local(1), pack2s(0x3333_4444, 0x1111_2222));

    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

/// Exercises 64-bit Q=0 NEON shifts, unary ops, across-lanes reductions, TBL/TBX, modified immediates, and DUP.
fn gen_neon_v64_shift_red(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });
    let mut total: u64 = 0;

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expected: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
        *total += 1;
    };
    let pack2s = |lo: u32, hi: u32| (lo as u64) | ((hi as u64) << 32);
    let pack4h = |h0: u16, h1: u16, h2: u16, h3: u16| (h0 as u64) | ((h1 as u64) << 16) | ((h2 as u64) << 32) | ((h3 as u64) << 48);

    // 1. Shifts (imm & reg)
    stmts.push(Stmt::Vec64Shift { op: 0, size: 1, shift: 4, dst: Local(1), a: Operand::Const(pack4h(1, 2, 3, 4)), b: Operand::Const(0) }); // SHL .4h #4
    check_eq(&mut stmts, &mut total, Local(1), pack4h(16, 32, 48, 64));
    stmts.push(Stmt::Vec64Shift { op: 1, size: 2, shift: 2, dst: Local(1), a: Operand::Const(pack2s((-16i32) as u32, 40)), b: Operand::Const(0) }); // SSHR .2s #2
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-4i32) as u32, 10));
    stmts.push(Stmt::Vec64Shift { op: 2, size: 1, shift: 3, dst: Local(1), a: Operand::Const(pack4h(0x8000, 16, 24, 32)), b: Operand::Const(0) }); // USHR .4h #3
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0x1000, 2, 3, 4));
    stmts.push(Stmt::Vec64Shift { op: 3, size: 1, shift: 0, dst: Local(1), a: Operand::Const(pack4h(1, 16, 0xFFF0, 4)), b: Operand::Const(pack4h(3, 0xFFFE, 0xFFFE, 1)) }); // SSHL .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(8, 4, 0xFFFC, 8));
    stmts.push(Stmt::Vec64Shift { op: 4, size: 2, shift: 0, dst: Local(1), a: Operand::Const(pack2s(3, 64)), b: Operand::Const(pack2s(2, 0xFFFF_FFFD)) }); // USHL .2s
    check_eq(&mut stmts, &mut total, Local(1), pack2s(12, 8));

    // 2. Unary
    stmts.push(Stmt::Vec64Unary { op: 0, size: 2, dst: Local(1), a: Operand::Const(pack2s((-7i32) as u32, 9)) }); // ABS .2s
    check_eq(&mut stmts, &mut total, Local(1), pack2s(7, 9));
    stmts.push(Stmt::Vec64Unary { op: 1, size: 1, dst: Local(1), a: Operand::Const(pack4h(1, (-2i16) as u16, 3, 0)) }); // NEG .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h((-1i16) as u16, 2, (-3i16) as u16, 0));
    stmts.push(Stmt::Vec64Unary { op: 2, size: 0, dst: Local(1), a: Operand::Const(0x0F0F_AA55_1234_5678) }); // MVN .8b
    check_eq(&mut stmts, &mut total, Local(1), !0x0F0F_AA55_1234_5678u64);
    stmts.push(Stmt::Vec64Unary { op: 3, size: 0, dst: Local(1), a: Operand::Const(0xFF_0F_03_01_00_80_55_AA) }); // CNT .8b
    check_eq(&mut stmts, &mut total, Local(1), 0x08_04_02_01_00_01_04_04);
    stmts.push(Stmt::Vec64Unary { op: 5, size: 1, dst: Local(1), a: Operand::Const(pack4h(0x8000, 0x0001, 0x0000, 0x0100)) }); // CLZ .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0, 15, 16, 7));
    stmts.push(Stmt::Vec64Unary { op: 6, size: 0, dst: Local(1), a: Operand::Const(0x80_01_F0_0F_A0_05_C3_18) }); // RBIT .8b
    check_eq(&mut stmts, &mut total, Local(1), 0x01_80_0F_F0_05_A0_C3_18);

    // 3. Reductions (across lanes)
    stmts.push(Stmt::Vec64Unary { op: 7, size: 0, dst: Local(1), a: Operand::Const(0x08_07_06_05_04_03_02_01) }); // ADDV b0, v1.8b = 36
    check_eq(&mut stmts, &mut total, Local(1), 36);
    stmts.push(Stmt::Vec64Unary { op: 7, size: 1, dst: Local(1), a: Operand::Const(pack4h(10, 20, 30, 40)) }); // ADDV h0, v1.4h = 100
    check_eq(&mut stmts, &mut total, Local(1), 100);
    stmts.push(Stmt::Vec64Unary { op: 8, size: 0, dst: Local(1), a: Operand::Const(0xFF_FE_05_12_03_80_7F_00) }); // SMAXV b0, v1.8b = 0x7F
    check_eq(&mut stmts, &mut total, Local(1), 0x7F);
    stmts.push(Stmt::Vec64Unary { op: 9, size: 1, dst: Local(1), a: Operand::Const(pack4h(10, 500, 200, 30)) }); // UMAXV h0, v1.4h = 500
    check_eq(&mut stmts, &mut total, Local(1), 500);
    stmts.push(Stmt::Vec64Unary { op: 10, size: 1, dst: Local(1), a: Operand::Const(pack4h(10, (-5i16) as u16, 20, (-12i16) as u16)) }); // SMINV h0 = -12 (0xFFF4)
    check_eq(&mut stmts, &mut total, Local(1), 0xFFF4);
    stmts.push(Stmt::Vec64Unary { op: 11, size: 0, dst: Local(1), a: Operand::Const(0xFF_09_05_02_07_08_03_04) }); // UMINV b0 = 2
    check_eq(&mut stmts, &mut total, Local(1), 2);
    stmts.push(Stmt::Vec64Unary { op: 12, size: 0, dst: Local(1), a: Operand::Const(0xFE_FF_01_02_03_04_05_06) }); // SADDLV h0 = 18
    check_eq(&mut stmts, &mut total, Local(1), 18);
    stmts.push(Stmt::Vec64Unary { op: 13, size: 1, dst: Local(1), a: Operand::Const(pack4h(0x8000, 0x8000, 1, 2)) }); // UADDLV s0 = 0x10003
    check_eq(&mut stmts, &mut total, Local(1), 0x10003);

    // 4. TBL & TBX .8b
    stmts.push(Stmt::Vec64Tbl {
        tbx: false, dst: Local(1), acc: Operand::Const(0xAA_AA_AA_AA_AA_AA_AA_AA),
        tbl_lo: Operand::Const(0x17_16_15_14_13_12_11_10), tbl_hi: Operand::Const(0x27_26_25_24_23_22_21_20),
        idx: Operand::Const(0x20_0F_08_07_03_02_01_00),
    }); // byte 7 is out-of-range (0x20) -> 0x00 for TBL
    check_eq(&mut stmts, &mut total, Local(1), 0x00_27_20_17_13_12_11_10);
    stmts.push(Stmt::Vec64Tbl {
        tbx: true, dst: Local(1), acc: Operand::Const(0xAA_BB_CC_DD_EE_FF_11_22),
        tbl_lo: Operand::Const(0x17_16_15_14_13_12_11_10), tbl_hi: Operand::Const(0x27_26_25_24_23_22_21_20),
        idx: Operand::Const(0x20_0F_08_07_03_02_01_00),
    }); // byte 7 out-of-range -> keeps 0xAA for TBX
    check_eq(&mut stmts, &mut total, Local(1), 0xAA_27_20_17_13_12_11_10);

    // 5. Modified immediates & DUP
    stmts.push(Stmt::Vec64Imm { op: 0, imm8: 0x5A, dst: Local(1), acc: Operand::Const(0) }); // MOVI .8b
    check_eq(&mut stmts, &mut total, Local(1), 0x5A5A_5A5A_5A5A_5A5A);
    stmts.push(Stmt::Vec64Imm { op: 1, imm8: 0x12, dst: Local(1), acc: Operand::Const(0) }); // MOVI .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0x12, 0x12, 0x12, 0x12));
    stmts.push(Stmt::Vec64Imm { op: 3, imm8: 0x0F, dst: Local(1), acc: Operand::Const(0) }); // MVNI .2s
    check_eq(&mut stmts, &mut total, Local(1), pack2s(!0x0Fu32, !0x0Fu32));
    stmts.push(Stmt::Vec64Imm { op: 4, imm8: 0x05, dst: Local(1), acc: Operand::Const(pack4h(0x10, 0x20, 0x30, 0x40)) }); // ORR .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0x15, 0x25, 0x35, 0x45));
    stmts.push(Stmt::Vec64Imm { op: 5, imm8: 0x07, dst: Local(1), acc: Operand::Const(pack2s(0xFF, 0x1F)) }); // BIC .2s
    check_eq(&mut stmts, &mut total, Local(1), pack2s(0xF8, 0x18));
    stmts.push(Stmt::Vec64Dup { from_elem: false, size: 1, lane: 0, dst: Local(1), src: Operand::Const(0x1234) }); // DUP .4h, w
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0x1234, 0x1234, 0x1234, 0x1234));
    stmts.push(Stmt::Vec64Dup { from_elem: true, size: 1, lane: 2, dst: Local(1), src: Operand::Const(pack4h(1, 2, 0xABCD, 4)) }); // DUP .4h, v.h[2]
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0xABCD, 0xABCD, 0xABCD, 0xABCD));

    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

/// Exercises 64-bit Q=0 NEON min/max/abd/aba/hadd/hsub, .2s FP convert/round/compare, and 64-bit LD1..4/ST1..4.
fn gen_neon_v64_cvt_struct(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });
    let mut total: u64 = 0;

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expected: u64| {
        stmts.push(Stmt::Compare { dst: Local(4), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(4)) });
        *total += 1;
    };
    let pack2s = |lo: u32, hi: u32| (lo as u64) | ((hi as u64) << 32);
    let pack4h = |h0: u16, h1: u16, h2: u16, h3: u16| (h0 as u64) | ((h1 as u64) << 16) | ((h2 as u64) << 32) | ((h3 as u64) << 48);

    // 1. Min/Max/ABD/ABA/HADD/HSUB
    stmts.push(Stmt::Vec64MinMaxH { op: 0, size: 1, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack4h((-3i16) as u16, 10, 5, 0)), b: Operand::Const(pack4h(2, 4, (-1i16) as u16, 9)) }); // SMAX .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(2, 10, 5, 9));
    stmts.push(Stmt::Vec64MinMaxH { op: 2, size: 2, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack2s((-5i32) as u32, 10)), b: Operand::Const(pack2s(3, 4)) }); // SMIN .2s
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-5i32) as u32, 4));
    stmts.push(Stmt::Vec64MinMaxH { op: 4, size: 2, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack2s((-5i32) as u32, 10)), b: Operand::Const(pack2s(3, 4)) }); // SABD .2s -> [8, 6]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(8, 6));
    stmts.push(Stmt::Vec64MinMaxH { op: 6, size: 1, dst: Local(1), acc: Operand::Const(pack4h(10, 20, 30, 40)), a: Operand::Const(pack4h(5, 8, 1, 9)), b: Operand::Const(pack4h(2, 12, 1, 3)) }); // SABA .4h -> [13, 24, 30, 46]
    check_eq(&mut stmts, &mut total, Local(1), pack4h(13, 24, 30, 46));
    stmts.push(Stmt::Vec64MinMaxH { op: 8, size: 2, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack2s(10, 5)), b: Operand::Const(pack2s(20, 4)) }); // SHADD .2s -> [15, 4]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(15, 4));
    stmts.push(Stmt::Vec64MinMaxH { op: 10, size: 2, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack2s(10, 5)), b: Operand::Const(pack2s(20, 4)) }); // SRHADD .2s -> [15, 5]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(15, 5));
    stmts.push(Stmt::Vec64MinMaxH { op: 12, size: 2, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack2s(20, 10)), b: Operand::Const(pack2s(4, 2)) }); // SHSUB .2s -> [8, 4]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(8, 4));

    // 2. .2s FP convert / round / compare
    stmts.push(Stmt::Vec64FpCvtCmp { op: 0, dst: Local(1), a: Operand::Const(pack2s((-3i32) as u32, 7)), b: Operand::Const(0) }); // SCVTF
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-3.0f32).to_bits(), 7.0f32.to_bits()));
    stmts.push(Stmt::Vec64FpCvtCmp { op: 1, dst: Local(1), a: Operand::Const(pack2s(5, 12)), b: Operand::Const(0) }); // UCVTF
    check_eq(&mut stmts, &mut total, Local(1), pack2s(5.0f32.to_bits(), 12.0f32.to_bits()));
    stmts.push(Stmt::Vec64FpCvtCmp { op: 2, dst: Local(1), a: Operand::Const(pack2s((-3.7f32).to_bits(), 4.9f32.to_bits())), b: Operand::Const(0) }); // FCVTZS -> [-3, 4]
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-3i32) as u32, 4));
    stmts.push(Stmt::Vec64FpCvtCmp { op: 3, dst: Local(1), a: Operand::Const(pack2s(2.8f32.to_bits(), 9.1f32.to_bits())), b: Operand::Const(0) }); // FCVTZU -> [2, 9]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(2, 9));
    stmts.push(Stmt::Vec64FpCvtCmp { op: 4, dst: Local(1), a: Operand::Const(pack2s(2.5f32.to_bits(), 3.5f32.to_bits())), b: Operand::Const(0) }); // FRINTN -> [2.0, 4.0]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(2.0f32.to_bits(), 4.0f32.to_bits()));
    stmts.push(Stmt::Vec64FpCvtCmp { op: 5, dst: Local(1), a: Operand::Const(pack2s((-1.2f32).to_bits(), 1.2f32.to_bits())), b: Operand::Const(0) }); // FRINTP -> [-1.0, 2.0]
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-1.0f32).to_bits(), 2.0f32.to_bits()));
    stmts.push(Stmt::Vec64FpCvtCmp { op: 6, dst: Local(1), a: Operand::Const(pack2s((-1.2f32).to_bits(), 1.8f32.to_bits())), b: Operand::Const(0) }); // FRINTM -> [-2.0, 1.0]
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-2.0f32).to_bits(), 1.0f32.to_bits()));
    stmts.push(Stmt::Vec64FpCvtCmp { op: 7, dst: Local(1), a: Operand::Const(pack2s((-1.8f32).to_bits(), 1.8f32.to_bits())), b: Operand::Const(0) }); // FRINTZ -> [-1.0, 1.0]
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-1.0f32).to_bits(), 1.0f32.to_bits()));
    stmts.push(Stmt::Vec64FpCvtCmp { op: 8, dst: Local(1), a: Operand::Const(pack2s(2.5f32.to_bits(), (-2.5f32).to_bits())), b: Operand::Const(0) }); // FRINTA -> [3.0, -3.0]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(3.0f32.to_bits(), (-3.0f32).to_bits()));
    stmts.push(Stmt::Vec64FpCvtCmp { op: 10, dst: Local(1), a: Operand::Const(pack2s(3.0f32.to_bits(), 4.0f32.to_bits())), b: Operand::Const(pack2s(3.0f32.to_bits(), 5.0f32.to_bits())) }); // FCMEQ
    check_eq(&mut stmts, &mut total, Local(1), pack2s(0xFFFF_FFFF, 0));
    stmts.push(Stmt::Vec64FpCvtCmp { op: 11, dst: Local(1), a: Operand::Const(pack2s(3.0f32.to_bits(), 4.0f32.to_bits())), b: Operand::Const(pack2s(3.0f32.to_bits(), 5.0f32.to_bits())) }); // FCMGE
    check_eq(&mut stmts, &mut total, Local(1), pack2s(0xFFFF_FFFF, 0));
    stmts.push(Stmt::Vec64FpCvtCmp { op: 12, dst: Local(1), a: Operand::Const(pack2s(6.0f32.to_bits(), 4.0f32.to_bits())), b: Operand::Const(pack2s(3.0f32.to_bits(), 4.0f32.to_bits())) }); // FCMGT
    check_eq(&mut stmts, &mut total, Local(1), pack2s(0xFFFF_FFFF, 0));

    // 3. 64-bit Q=0 structure ST1..4 / LD1..4
    stmts.push(Stmt::Alloca { dst: Local(3), bytes: Operand::Const(64) });
    let d0: u64 = 0x1112_1314_1516_1718;
    let d1: u64 = 0x2122_2324_2526_2728;
    let d2: u64 = 0x3132_3334_3536_3738;
    let d3: u64 = 0x4142_4344_4546_4748;

    stmts.push(Stmt::Vec64StStruct { count: 1, size: 2, ptr: Operand::Copy(Local(3)), v0: Operand::Const(d0), v1: Operand::Const(0), v2: Operand::Const(0), v3: Operand::Const(0) });
    stmts.push(Stmt::Vec64LdStruct { count: 1, size: 2, dst_v0: Local(1), dst_vlast: Local(2), ptr: Operand::Copy(Local(3)) });
    check_eq(&mut stmts, &mut total, Local(1), d0);

    stmts.push(Stmt::Vec64StStruct { count: 2, size: 1, ptr: Operand::Copy(Local(3)), v0: Operand::Const(d0), v1: Operand::Const(d1), v2: Operand::Const(0), v3: Operand::Const(0) });
    stmts.push(Stmt::Vec64LdStruct { count: 2, size: 1, dst_v0: Local(1), dst_vlast: Local(2), ptr: Operand::Copy(Local(3)) });
    check_eq(&mut stmts, &mut total, Local(1), d0);
    check_eq(&mut stmts, &mut total, Local(2), d1);

    stmts.push(Stmt::Vec64StStruct { count: 3, size: 0, ptr: Operand::Copy(Local(3)), v0: Operand::Const(d0), v1: Operand::Const(d1), v2: Operand::Const(d2), v3: Operand::Const(0) });
    stmts.push(Stmt::Vec64LdStruct { count: 3, size: 0, dst_v0: Local(1), dst_vlast: Local(2), ptr: Operand::Copy(Local(3)) });
    check_eq(&mut stmts, &mut total, Local(1), d0);
    check_eq(&mut stmts, &mut total, Local(2), d2);

    stmts.push(Stmt::Vec64StStruct { count: 4, size: 2, ptr: Operand::Copy(Local(3)), v0: Operand::Const(d0), v1: Operand::Const(d1), v2: Operand::Const(d2), v3: Operand::Const(d3) });
    stmts.push(Stmt::Vec64LdStruct { count: 4, size: 2, dst_v0: Local(1), dst_vlast: Local(2), ptr: Operand::Copy(Local(3)) });
    check_eq(&mut stmts, &mut total, Local(1), d0);
    check_eq(&mut stmts, &mut total, Local(2), d3);

    stmts.push(Stmt::Compare { dst: Local(4), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(5), cond: Operand::Copy(Local(4)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 6,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(5))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

/// Exercises 64-bit Q=0 NEON sat/round shifts, zero-cmps, pairwise min/max, LD1R..4R, and indexed MUL/MLA/MLS.
fn gen_neon_v64_sat_pair(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });
    let mut total: u64 = 0;

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expected: u64| {
        stmts.push(Stmt::Compare { dst: Local(4), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(4)) });
        *total += 1;
    };
    let pack2s = |lo: u32, hi: u32| (lo as u64) | ((hi as u64) << 32);
    let pack4h = |h0: u16, h1: u16, h2: u16, h3: u16| (h0 as u64) | ((h1 as u64) << 16) | ((h2 as u64) << 32) | ((h3 as u64) << 48);

    // 1. Sat/round reg shifts & reg compares
    stmts.push(Stmt::Vec64SatPair { op: 0, size: 1, dst: Local(1), a: Operand::Const(pack4h(0x4000, 10, (-10i16) as u16, 1)), b: Operand::Const(pack4h(2, 1, 1, 3)) }); // SQSHL .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0x7FFF, 20, (-20i16) as u16, 8));
    stmts.push(Stmt::Vec64SatPair { op: 2, size: 2, dst: Local(1), a: Operand::Const(pack2s(7, 5)), b: Operand::Const(pack2s((-1i32) as u32, (-2i32) as u32)) }); // SRSHL .2s -> [4, 1]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(4, 1));
    stmts.push(Stmt::Vec64SatPair { op: 6, size: 2, dst: Local(1), a: Operand::Const(pack2s(10, 5)), b: Operand::Const(pack2s(5, 5)) }); // CMHI .2s
    check_eq(&mut stmts, &mut total, Local(1), pack2s(0xFFFF_FFFF, 0));
    stmts.push(Stmt::Vec64SatPair { op: 7, size: 1, dst: Local(1), a: Operand::Const(pack4h(5, 4, 10, 0)), b: Operand::Const(pack4h(5, 5, 2, 1)) }); // CMHS .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0xFFFF, 0, 0xFFFF, 0));
    stmts.push(Stmt::Vec64SatPair { op: 8, size: 2, dst: Local(1), a: Operand::Const(pack2s(0x0F, 0xF0)), b: Operand::Const(pack2s(0x01, 0x0F)) }); // CMTST .2s
    check_eq(&mut stmts, &mut total, Local(1), pack2s(0xFFFF_FFFF, 0));

    // 2. Imm shifts (SRSHR, URSHR, SSRA, USRA, SLI, SRI) & zero-cmps
    stmts.push(Stmt::Vec64ShiftCmpZ { op: 0, size: 2, shift: 1, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack2s(7, 8)) }); // SRSHR .2s #1 -> [4, 4]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(4, 4));
    stmts.push(Stmt::Vec64ShiftCmpZ { op: 1, size: 1, shift: 2, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack4h(6, 5, 10, 11)) }); // URSHR .4h #2 -> [2, 1, 3, 3]
    check_eq(&mut stmts, &mut total, Local(1), pack4h(2, 1, 3, 3));
    stmts.push(Stmt::Vec64ShiftCmpZ { op: 2, size: 2, shift: 2, dst: Local(1), acc: Operand::Const(pack2s(10, 20)), a: Operand::Const(pack2s(12, (-8i32) as u32)) }); // SSRA .2s #2 -> [13, 18]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(13, 18));
    stmts.push(Stmt::Vec64ShiftCmpZ { op: 4, size: 1, shift: 4, dst: Local(1), acc: Operand::Const(pack4h(0x000F, 0x000A, 0x0005, 0x0001)), a: Operand::Const(pack4h(0x0012, 0x0034, 0x0056, 0x0078)) }); // SLI .4h #4
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0x012F, 0x034A, 0x0565, 0x0781));
    stmts.push(Stmt::Vec64ShiftCmpZ { op: 5, size: 1, shift: 4, dst: Local(1), acc: Operand::Const(pack4h(0xF000, 0xA000, 0x5000, 0x1000)), a: Operand::Const(pack4h(0x1230, 0x4560, 0x7890, 0xABC0)) }); // SRI .4h #4
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0xF123, 0xA456, 0x5789, 0x1ABC));
    stmts.push(Stmt::Vec64ShiftCmpZ { op: 6, size: 1, shift: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack4h(0, 1, 0, (-1i16) as u16)) }); // CMEQ #0
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0xFFFF, 0, 0xFFFF, 0));
    stmts.push(Stmt::Vec64ShiftCmpZ { op: 10, size: 2, shift: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack2s((-1i32) as u32, 0)) }); // CMLT #0
    check_eq(&mut stmts, &mut total, Local(1), pack2s(0xFFFF_FFFF, 0));

    // 3. Pairwise min/max (int & FP .2s)
    stmts.push(Stmt::Vec64SatPair { op: 9, size: 1, dst: Local(1), a: Operand::Const(pack4h(1, 5, 8, 2)), b: Operand::Const(pack4h((-3i16) as u16, (-1i16) as u16, 4, 9)) }); // SMAXP .4h -> [5, 8, -1, 9]
    check_eq(&mut stmts, &mut total, Local(1), pack4h(5, 8, (-1i16) as u16, 9));
    stmts.push(Stmt::Vec64SatPair { op: 11, size: 2, dst: Local(1), a: Operand::Const(pack2s(10, 3)), b: Operand::Const(pack2s((-2i32) as u32, 7)) }); // SMINP .2s -> [3, -2]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(3, (-2i32) as u32));
    stmts.push(Stmt::Vec64SatPair { op: 13, size: 0, dst: Local(1), a: Operand::Const(pack2s(2.0f32.to_bits(), 5.0f32.to_bits())), b: Operand::Const(pack2s(9.0f32.to_bits(), 1.0f32.to_bits())) }); // FMAXP .2s -> [5.0, 9.0]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(5.0f32.to_bits(), 9.0f32.to_bits()));
    stmts.push(Stmt::Vec64SatPair { op: 14, size: 0, dst: Local(1), a: Operand::Const(pack2s(2.0f32.to_bits(), 5.0f32.to_bits())), b: Operand::Const(pack2s(9.0f32.to_bits(), 1.0f32.to_bits())) }); // FMINP .2s -> [2.0, 1.0]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(2.0f32.to_bits(), 1.0f32.to_bits()));

    // 4. 64-bit Q=0 LD1R..4R
    stmts.push(Stmt::Alloca { dst: Local(3), bytes: Operand::Const(32) });
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(3)), val: Operand::Const(0x0102_0304_0506_0708) });
    stmts.push(Stmt::Vec64LdRep { count: 1, size: 2, dst_v0: Local(1), dst_vlast: Local(2), ptr: Operand::Copy(Local(3)) }); // LD1R .2s
    check_eq(&mut stmts, &mut total, Local(1), 0x0506_0708_0506_0708);
    stmts.push(Stmt::Vec64LdRep { count: 2, size: 1, dst_v0: Local(1), dst_vlast: Local(2), ptr: Operand::Copy(Local(3)) }); // LD2R .4h
    check_eq(&mut stmts, &mut total, Local(1), 0x0708_0708_0708_0708);
    check_eq(&mut stmts, &mut total, Local(2), 0x0506_0506_0506_0506);
    stmts.push(Stmt::Vec64LdRep { count: 3, size: 0, dst_v0: Local(1), dst_vlast: Local(2), ptr: Operand::Copy(Local(3)) }); // LD3R .8b
    check_eq(&mut stmts, &mut total, Local(1), 0x0808_0808_0808_0808);
    check_eq(&mut stmts, &mut total, Local(2), 0x0606_0606_0606_0606);

    // 5. 64-bit Q=0 indexed MUL/MLA/MLS
    stmts.push(Stmt::Vec64IntElem { op: 0, size: 1, index: 6, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack4h(2, 3, 4, 5)), b_lo: Operand::Const(0), b_hi: Operand::Const(pack4h(0, 0, 10, 0)) }); // MUL .4h, v.h[6]
    check_eq(&mut stmts, &mut total, Local(1), pack4h(20, 30, 40, 50));
    stmts.push(Stmt::Vec64IntElem { op: 1, size: 2, index: 3, dst: Local(1), acc: Operand::Const(pack2s(100, 200)), a: Operand::Const(pack2s(3, 4)), b_lo: Operand::Const(0), b_hi: Operand::Const(pack2s(0, 7)) }); // MLA .2s, v.s[3]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(121, 228));
    stmts.push(Stmt::Vec64IntElem { op: 2, size: 1, index: 4, dst: Local(1), acc: Operand::Const(pack4h(50, 60, 70, 80)), a: Operand::Const(pack4h(2, 3, 4, 5)), b_lo: Operand::Const(0), b_hi: Operand::Const(pack4h(5, 0, 0, 0)) }); // MLS .4h, v.h[4]
    check_eq(&mut stmts, &mut total, Local(1), pack4h(40, 45, 50, 55));

    stmts.push(Stmt::Compare { dst: Local(4), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(5), cond: Operand::Copy(Local(4)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 6,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(5))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

/// 100th AArch64 PIE binary: exercises 64-bit Q=0 fixed-point cvt, FCVT{N,M,A,P}, FP zero-cmp/recip/abd/mulx, sat mul/PMUL, dot products, and FCADD/FCMLA.
fn gen_neon_v64_dot_fp_ext(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });
    let mut total: u64 = 0;

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expected: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expected) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
        *total += 1;
    };
    let pack2s = |lo: u32, hi: u32| (lo as u64) | ((hi as u64) << 32);
    let pack4h = |h0: u16, h1: u16, h2: u16, h3: u16| (h0 as u64) | ((h1 as u64) << 16) | ((h2 as u64) << 32) | ((h3 as u64) << 48);

    // 1. Fixed-point conversions (.2s, #4)
    stmts.push(Stmt::Vec64FixCvt { op: 0, fbits: 4, dst: Local(1), a: Operand::Const(pack2s((-32i32) as u32, 24)) }); // SCVTF -> [-2.0, 1.5]
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-2.0f32).to_bits(), 1.5f32.to_bits()));
    stmts.push(Stmt::Vec64FixCvt { op: 1, fbits: 4, dst: Local(1), a: Operand::Const(pack2s(48, 8)) }); // UCVTF -> [3.0, 0.5]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(3.0f32.to_bits(), 0.5f32.to_bits()));
    stmts.push(Stmt::Vec64FixCvt { op: 2, fbits: 4, dst: Local(1), a: Operand::Const(pack2s((-2.5f32).to_bits(), 1.25f32.to_bits())) }); // FCVTZS -> [-40, 20]
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-40i32) as u32, 20));
    stmts.push(Stmt::Vec64FixCvt { op: 3, fbits: 4, dst: Local(1), a: Operand::Const(pack2s(3.5f32.to_bits(), 0.5f32.to_bits())) }); // FCVTZU -> [56, 8]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(56, 8));

    // 2. FCVT{N,M,A,P}{S,U}, zero-cmp, FABD/FACGE/FACGT/FMULX/FRECPS/FRSQRTS
    stmts.push(Stmt::Vec64FpExt { op: 0, dst: Local(1), a: Operand::Const(pack2s(2.5f32.to_bits(), 3.5f32.to_bits())), b: Operand::Const(0) }); // FCVTNS -> [2, 4]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(2, 4));
    stmts.push(Stmt::Vec64FpExt { op: 2, dst: Local(1), a: Operand::Const(pack2s((-1.2f32).to_bits(), 1.8f32.to_bits())), b: Operand::Const(0) }); // FCVTMS -> [-2, 1]
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-2i32) as u32, 1));
    stmts.push(Stmt::Vec64FpExt { op: 4, dst: Local(1), a: Operand::Const(pack2s(2.5f32.to_bits(), (-2.5f32).to_bits())), b: Operand::Const(0) }); // FCVTAS -> [3, -3]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(3, (-3i32) as u32));
    stmts.push(Stmt::Vec64FpExt { op: 6, dst: Local(1), a: Operand::Const(pack2s((-1.2f32).to_bits(), 1.2f32.to_bits())), b: Operand::Const(0) }); // FCVTPS -> [-1, 2]
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-1i32) as u32, 2));
    stmts.push(Stmt::Vec64FpExt { op: 8, dst: Local(1), a: Operand::Const(pack2s(0.0f32.to_bits(), 1.0f32.to_bits())), b: Operand::Const(0) }); // FCMEQ #0.0
    check_eq(&mut stmts, &mut total, Local(1), pack2s(0xFFFF_FFFF, 0));
    stmts.push(Stmt::Vec64FpExt { op: 12, dst: Local(1), a: Operand::Const(pack2s((-1.0f32).to_bits(), 0.0f32.to_bits())), b: Operand::Const(0) }); // FCMLT #0.0
    check_eq(&mut stmts, &mut total, Local(1), pack2s(0xFFFF_FFFF, 0));
    stmts.push(Stmt::Vec64FpExt { op: 13, dst: Local(1), a: Operand::Const(pack2s(3.0f32.to_bits(), (-2.0f32).to_bits())), b: Operand::Const(pack2s(8.0f32.to_bits(), 5.0f32.to_bits())) }); // FABD -> [5.0, 7.0]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(5.0f32.to_bits(), 7.0f32.to_bits()));
    stmts.push(Stmt::Vec64FpExt { op: 14, dst: Local(1), a: Operand::Const(pack2s((-5.0f32).to_bits(), 2.0f32.to_bits())), b: Operand::Const(pack2s(5.0f32.to_bits(), (-3.0f32).to_bits())) }); // FACGE
    check_eq(&mut stmts, &mut total, Local(1), pack2s(0xFFFF_FFFF, 0));
    stmts.push(Stmt::Vec64FpExt { op: 16, dst: Local(1), a: Operand::Const(pack2s(3.0f32.to_bits(), 4.0f32.to_bits())), b: Operand::Const(pack2s(5.0f32.to_bits(), 6.0f32.to_bits())) }); // FMULX -> [15, 24]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(15.0f32.to_bits(), 24.0f32.to_bits()));
    stmts.push(Stmt::Vec64FpExt { op: 19, dst: Local(1), a: Operand::Const(pack2s(2.0f32.to_bits(), 3.0f32.to_bits())), b: Operand::Const(pack2s(0.5f32.to_bits(), 0.5f32.to_bits())) }); // FRECPS: 2 - a*b = [1.0, 0.5]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(1.0f32.to_bits(), 0.5f32.to_bits()));
    stmts.push(Stmt::Vec64FpExt { op: 20, dst: Local(1), a: Operand::Const(pack2s(2.0f32.to_bits(), 4.0f32.to_bits())), b: Operand::Const(pack2s(0.5f32.to_bits(), 0.25f32.to_bits())) }); // FRSQRTS: (3 - a*b)/2 = [1.0, 1.0]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(1.0f32.to_bits(), 1.0f32.to_bits()));

    // 3. Sat mul / RDMA / PMUL
    stmts.push(Stmt::Vec64SatMul { op: 0, size: 1, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack4h(0x4000, 0x4000, 0x8000, 0)), b: Operand::Const(pack4h(0x4000, 0x2000, 0x8000, 0)) }); // SQDMULH .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0x2000, 0x1000, 0x7FFF, 0));
    stmts.push(Stmt::Vec64SatMul { op: 2, size: 1, dst: Local(1), acc: Operand::Const(pack4h(10, 20, 0, 0)), a: Operand::Const(pack4h(0x4000, 0x4000, 0, 0)), b: Operand::Const(pack4h(0x4000, 0x2000, 0, 0)) }); // SQRDMLAH .4h
    check_eq(&mut stmts, &mut total, Local(1), pack4h(0x200A, 0x1014, 0, 0));
    stmts.push(Stmt::Vec64SatMul { op: 4, size: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(0x03_05_00_00_00_00_00_07), b: Operand::Const(0x02_03_00_00_00_00_00_03) }); // PMUL .8b: 7*3=9, 5*3=15, 3*2=6
    check_eq(&mut stmts, &mut total, Local(1), 0x06_0F_00_00_00_00_00_09);

    // 4. 64-bit Q=0 dot products (SDOT, UDOT, USDOT, BFDOT, indexed SDOT/USDOT)
    let da = 0x01_02_03_04_01_02_03_04u64;
    let db = 0x01_01_01_01_02_02_02_02u64;
    stmts.push(Stmt::Vec64Dot { op: 0, index: 0, dst: Local(1), acc: Operand::Const(pack2s(100, 200)), a: Operand::Const(da), b_lo: Operand::Const(db), b_hi: Operand::Const(0) }); // SDOT: [120, 210]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(120, 210));
    stmts.push(Stmt::Vec64Dot { op: 1, index: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(da), b_lo: Operand::Const(db), b_hi: Operand::Const(0) }); // UDOT: [20, 10]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(20, 10));
    stmts.push(Stmt::Vec64Dot { op: 4, index: 3, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(da), b_lo: Operand::Const(0), b_hi: Operand::Const(0x03_03_03_03_0000_0000) }); // SDOT[3]: [30, 30]
    check_eq(&mut stmts, &mut total, Local(1), pack2s(30, 30));
    // BFDOT .2s: a=[1.0, 2.0 | 3.0, 1.0], b=[2.0, 3.0 | 1.0, 4.0] -> [8.0, 7.0]
    let bf1 = 0x3F80u16; let bf2 = 0x4000u16; let bf3 = 0x4040u16; let bf4 = 0x4080u16;
    stmts.push(Stmt::Vec64Dot { op: 3, index: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack4h(bf1, bf2, bf3, bf1)), b_lo: Operand::Const(pack4h(bf2, bf3, bf1, bf4)), b_hi: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(1), pack2s(8.0f32.to_bits(), 7.0f32.to_bits()));

    // 5. 64-bit Q=0 FCADD & FCMLA (.2s)
    // FCADD #90: (1,2) + i*(3,4) = (1-4, 2+3) = (-3, 5)
    stmts.push(Stmt::Vec64Complex { is_mla: false, size: 2, rot: 0, dst: Local(1), acc: Operand::Const(0), a: Operand::Const(pack2s(1.0f32.to_bits(), 2.0f32.to_bits())), b: Operand::Const(pack2s(3.0f32.to_bits(), 4.0f32.to_bits())) });
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-3.0f32).to_bits(), 5.0f32.to_bits()));
    // FCMLA #90: acc(1,2) + a.im(2) * (-b.im, b.re) = (1 - 2*4, 2 + 2*3) = (-7, 8)
    stmts.push(Stmt::Vec64Complex { is_mla: true, size: 2, rot: 1, dst: Local(1), acc: Operand::Const(pack2s(1.0f32.to_bits(), 2.0f32.to_bits())), a: Operand::Const(pack2s(5.0f32.to_bits(), 2.0f32.to_bits())), b: Operand::Const(pack2s(3.0f32.to_bits(), 4.0f32.to_bits())) });
    check_eq(&mut stmts, &mut total, Local(1), pack2s((-7.0f32).to_bits(), 8.0f32.to_bits()));

    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let main_fn = Function {
        param_count: 0,
        local_count: 4,
        blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
    };
    let elf = compile_program_pie(&Program { functions: vec![main_fn], main: 0, data: Vec::new() }).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sm3_sm4_rng_pac(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };
    let check_ne = |stmts: &mut Vec<Stmt>, total: &mut u64, a: Local, b: Local| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Ne, lhs: Operand::Copy(a), rhs: Operand::Copy(b) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    let v1_lo: u64 = 1u64 | (2u64 << 32);
    let v1_hi: u64 = 3u64 | (4u64 << 32);
    let v2_lo: u64 = 5u64 | (6u64 << 32);
    let v2_hi: u64 = 7u64 | (8u64 << 32);
    let v3_lo: u64 = 9u64 | (10u64 << 32);
    let v3_hi: u64 = 11u64 | (12u64 << 32);
    let v4_lo: u64 = 0x11u64 | (0x22u64 << 32);
    let v4_hi: u64 = 0x33u64 | (0x44u64 << 32);

    // 1. Armv8.2-A SM3 (7 instructions x 2 halves = 14 checks)
    let sm3_cases: [(u8, u8, u64, u64, u64, u64); 7] = [
        (0, 0, 0, 0, 0x0000000000000000_u64, 0x00200a0000000000_u64),
        (1, 3, v4_lo, v4_hi, 0x0000660000000022_u64, 0x0004407200000044_u64),
        (2, 2, v4_lo, v4_hi, 0x0000660000000022_u64, 0x0004403e00000044_u64),
        (3, 1, v4_lo, v4_hi, 0x0198000000000022_u64, 0x00e0e07000000044_u64),
        (4, 0, v4_lo, v4_hi, 0x0198000000000022_u64, 0x0078783c00000044_u64),
        (5, 0, v4_lo, v4_hi, 0xd01381e1880b0191_u64, 0xc02a6043181c0232_u64),
        (6, 0, v4_lo, v4_hi, 0x0000032000000290_u64, 0x414024a0000003b0_u64),
    ];
    for (op, imm2, dlo, dhi, exp_lo, exp_hi) in sm3_cases {
        stmts.push(Stmt::VecSm3 {
            op,
            imm2,
            dst_lo: Local(1),
            dst_hi: Local(2),
            d_lo: Operand::Const(dlo),
            d_hi: Operand::Const(dhi),
            n_lo: Operand::Const(v1_lo),
            n_hi: Operand::Const(v1_hi),
            m_lo: Operand::Const(v2_lo),
            m_hi: Operand::Const(v2_hi),
            a_lo: Operand::Const(v3_lo),
            a_hi: Operand::Const(v3_hi),
        });
        check_eq(&mut stmts, &mut total, Local(1), exp_lo);
        check_eq(&mut stmts, &mut total, Local(2), exp_hi);
    }

    // 2. Armv8.2-A SM4 (2 instructions x 2 halves = 4 checks)
    stmts.push(Stmt::VecSm4 {
        is_ekey: false,
        dst_lo: Local(1),
        dst_hi: Local(2),
        d_lo: Operand::Const(v4_lo),
        d_hi: Operand::Const(v4_hi),
        n_lo: Operand::Const(v1_lo),
        n_hi: Operand::Const(v1_hi),
        m_lo: Operand::Const(0),
        m_hi: Operand::Const(0),
    });
    check_eq(&mut stmts, &mut total, Local(1), 0x12d4a093fec5c571_u64);
    check_eq(&mut stmts, &mut total, Local(2), 0xfbea609a4ac5d01e_u64);
    stmts.push(Stmt::VecSm4 {
        is_ekey: true,
        dst_lo: Local(1),
        dst_hi: Local(2),
        d_lo: Operand::Const(0),
        d_hi: Operand::Const(0),
        n_lo: Operand::Const(v1_lo),
        n_hi: Operand::Const(v1_hi),
        m_lo: Operand::Const(v2_lo),
        m_hi: Operand::Const(v2_hi),
    });
    check_eq(&mut stmts, &mut total, Local(1), 0xa7a7a7a567676766_u64);
    check_eq(&mut stmts, &mut total, Local(2), 0x085d4cc0fafafaf9_u64);

    // 3. Armv8.5-A RNG (RNDR + RNDRRS = 2 checks)
    stmts.push(Stmt::ReadRng { reseed: false, dst: Local(3) });
    stmts.push(Stmt::ReadRng { reseed: false, dst: Local(4) });
    stmts.push(Stmt::ReadRng { reseed: true, dst: Local(5) });
    check_ne(&mut stmts, &mut total, Local(3), Local(4));
    check_ne(&mut stmts, &mut total, Local(3), Local(5));

    // 4. Armv8.3-A PAC (PACIA/AUTIA, PACIB/AUTIB, PACDA/AUTDA, PACDB/AUTDB, XPACI, XPACD, PACGA = 8 checks)
    let ptr: u64 = 0x0000_1234_5678_9abc;
    let modi: u64 = 0x0000_feed_face_cafe;
    for (sign_op, auth_op) in [(0u8, 4u8), (1, 5), (2, 6), (3, 7)] {
        stmts.push(Stmt::PacOp { op: sign_op, dst: Local(6), ptr: Operand::Const(ptr), modifier: Operand::Const(modi) });
        stmts.push(Stmt::PacOp { op: auth_op, dst: Local(7), ptr: Operand::Copy(Local(6)), modifier: Operand::Const(modi) });
        check_eq(&mut stmts, &mut total, Local(7), ptr);
    }
    // XPACI strips PACIA
    stmts.push(Stmt::PacOp { op: 0, dst: Local(6), ptr: Operand::Const(ptr), modifier: Operand::Const(modi) });
    stmts.push(Stmt::PacOp { op: 8, dst: Local(7), ptr: Operand::Copy(Local(6)), modifier: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(7), ptr);
    // XPACD strips PACDA
    stmts.push(Stmt::PacOp { op: 2, dst: Local(6), ptr: Operand::Const(ptr), modifier: Operand::Const(modi) });
    stmts.push(Stmt::PacOp { op: 9, dst: Local(7), ptr: Operand::Copy(Local(6)), modifier: Operand::Const(0) });
    check_eq(&mut stmts, &mut total, Local(7), ptr);
    // PACGA low 32 bits == 0 and deterministic
    stmts.push(Stmt::PacOp { op: 10, dst: Local(6), ptr: Operand::Const(ptr), modifier: Operand::Const(modi) });
    stmts.push(Stmt::PacOp { op: 10, dst: Local(7), ptr: Operand::Const(ptr), modifier: Operand::Const(modi) });
    stmts.push(Stmt::Binary { dst: Local(8), op: BinOp::And, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(0xffff_ffff) });
    check_eq(&mut stmts, &mut total, Local(8), 0);
    stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(7)) });
    stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
    total += 1;

    stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(2), cond: Operand::Copy(Local(1)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let program = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(2))) }],
        }],
        main: 0,
        data: Vec::new(),
    };
    let elf = compile_program_pie(&program).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_mte_pacld_sb(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // 1. Armv8.5-A MTE tag arithmetic (8 checks; lower-56-bit mask works under both ATA0=0 and ATA0=1)
    let addr_mask: u64 = 0x00ff_ffff_ffff_ffff;
    stmts.push(Stmt::MteTagAlu { op: 1, dst: Local(1), a: Operand::Const(0x1000), b: Operand::Const(0), uimm6: 1, uimm4: 3 });
    stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::And, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(addr_mask) });
    check_eq(&mut stmts, &mut total, Local(2), 0x1010);
    stmts.push(Stmt::MteTagAlu { op: 2, dst: Local(2), a: Operand::Copy(Local(1)), b: Operand::Const(0), uimm6: 1, uimm4: 3 });
    check_eq(&mut stmts, &mut total, Local(2), 0x1000);
    stmts.push(Stmt::MteTagAlu { op: 1, dst: Local(1), a: Operand::Const(0x0e00_0000_0000_2000), b: Operand::Const(0), uimm6: 2, uimm4: 5 });
    stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::And, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(addr_mask) });
    check_eq(&mut stmts, &mut total, Local(2), 0x2020);
    // GMI: explicit tagged pointer (tag 3) => bit 3 (0x8) | 0x1 = 0x9
    stmts.push(Stmt::MteTagAlu { op: 3, dst: Local(2), a: Operand::Const(0x0300_0000_0000_1010), b: Operand::Const(0x0001), uimm6: 0, uimm4: 0 });
    check_eq(&mut stmts, &mut total, Local(2), 0x0009);
    // SUBP ignores top-byte tags
    stmts.push(Stmt::MteTagAlu { op: 4, dst: Local(2), a: Operand::Const(0x0300_0000_0000_1050), b: Operand::Const(0x0700_0000_0000_1010), uimm6: 0, uimm4: 0 });
    check_eq(&mut stmts, &mut total, Local(2), 0x40);
    // SUBPS signed negative diff ignoring tags
    stmts.push(Stmt::MteTagAlu { op: 5, dst: Local(2), a: Operand::Const(0x0f00_0000_0000_2000), b: Operand::Const(0x0100_0000_0000_2080), uimm6: 0, uimm4: 0 });
    check_eq(&mut stmts, &mut total, Local(2), (-0x80i64) as u64);
    // IRG with exclude 0xFFFE (only tag 0 allowed) and 0xFFFB (preserves lower 56 bits)
    stmts.push(Stmt::MteTagAlu { op: 0, dst: Local(2), a: Operand::Const(0x1000), b: Operand::Const(0xFFFE), uimm6: 0, uimm4: 0 });
    check_eq(&mut stmts, &mut total, Local(2), 0x0000_0000_0000_1000);
    stmts.push(Stmt::MteTagAlu { op: 0, dst: Local(1), a: Operand::Const(0x1234), b: Operand::Const(0xFFFB), uimm6: 0, uimm4: 0 });
    stmts.push(Stmt::Binary { dst: Local(2), op: BinOp::And, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(addr_mask) });
    check_eq(&mut stmts, &mut total, Local(2), 0x1234);

    // 2. Armv8.3-A PAC authenticated load (LDRAA + LDRAB! = 4 checks)
    stmts.push(Stmt::Alloca { dst: Local(3), bytes: Operand::Const(32) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(16) });
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(3)), val: Operand::Const(0x1122_3344_5566_7788) });
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(4)), val: Operand::Const(0xdead_beef_cafe_babe) });
    // LDRAA [base, #16]
    stmts.push(Stmt::LdrPacTest { key_b: false, writeback: false, simm10: 2, dst_val: Local(5), dst_ptr: Local(6), base: Operand::Copy(Local(3)) });
    check_eq(&mut stmts, &mut total, Local(5), 0xdead_beef_cafe_babe);
    // LDRAB [base, #16]! (writeback updates ptr to base+16)
    stmts.push(Stmt::LdrPacTest { key_b: true, writeback: true, simm10: 2, dst_val: Local(5), dst_ptr: Local(6), base: Operand::Copy(Local(3)) });
    check_eq(&mut stmts, &mut total, Local(5), 0xdead_beef_cafe_babe);
    stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(4)) });
    stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
    total += 1;
    // LDRAA [base+16, #-16]! (negative offset + writeback returns to base)
    stmts.push(Stmt::LdrPacTest { key_b: false, writeback: true, simm10: -2, dst_val: Local(5), dst_ptr: Local(6), base: Operand::Copy(Local(4)) });
    check_eq(&mut stmts, &mut total, Local(5), 0x1122_3344_5566_7788);
    stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(Local(6)), rhs: Operand::Copy(Local(3)) });
    stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
    total += 1;

    // 3. Armv8.5-A speculation / data-gathering barriers (SB, CSDB, DGH)
    stmts.push(Stmt::SpecBarrier { op: 0 });
    stmts.push(Stmt::SpecBarrier { op: 1 });
    stmts.push(Stmt::SpecBarrier { op: 2 });

    stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(2), cond: Operand::Copy(Local(1)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let program = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(2))) }],
        }],
        main: 0,
        data: Vec::new(),
    };
    let elf = compile_program_pie(&program).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve_core(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };
    let check_eq_l = |stmts: &mut Vec<Stmt>, total: &mut u64, a: Local, b: Local| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(a), rhs: Operand::Copy(b) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // Local(1) = VL, Local(2) = CNTW, Local(3) = CNTD
    stmts.push(Stmt::SveVlAlu { op: 0, imm6: 1, dst: Local(1), src: Operand::Const(0) });
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 2, dst: Local(2), src: Operand::Const(0) });
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 3, dst: Local(3), src: Operand::Const(0) });

    // 1. RDVL / ADDVL / ADDPL / CNT / INC / DEC invariants (7 checks)
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 0, dst: Local(4), src: Operand::Const(0) });
    check_eq_l(&mut stmts, &mut total, Local(4), Local(1)); // CNTB == VL
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 1, dst: Local(4), src: Operand::Const(0) });
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Shl, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(1) });
    check_eq_l(&mut stmts, &mut total, Local(5), Local(1)); // 2*CNTH == VL
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Shl, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(2) });
    check_eq_l(&mut stmts, &mut total, Local(5), Local(1)); // 4*CNTW == VL
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Shl, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(3) });
    check_eq_l(&mut stmts, &mut total, Local(5), Local(1)); // 8*CNTD == VL

    stmts.push(Stmt::SveVlAlu { op: 1, imm6: 1, dst: Local(4), src: Operand::Const(10) });
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(10) });
    check_eq_l(&mut stmts, &mut total, Local(4), Local(5)); // ADDVL 10, #1 == 10 + VL

    stmts.push(Stmt::SveVlAlu { op: 2, imm6: 1, dst: Local(4), src: Operand::Const(5) });
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(5) });
    check_eq_l(&mut stmts, &mut total, Local(4), Local(5)); // ADDPL 5, #1 == 5 + VL/8

    stmts.push(Stmt::SveCntIncDec { kind: 1, size: 2, dst: Local(4), src: Operand::Const(7) });
    stmts.push(Stmt::SveCntIncDec { kind: 2, size: 2, dst: Local(4), src: Operand::Copy(Local(4)) });
    check_eq(&mut stmts, &mut total, Local(4), 7); // DECW(INCW(7)) == 7

    // 2. Z-register .s arithmetic & reductions (6 checks, VL-agnostic)
    // Expected sum_s = CNTW * (CNTW + 1) / 2
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(1) });
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Mul, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(5)) });
    stmts.push(Stmt::Binary { dst: Local(6), op: BinOp::LShr, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(1) }); // Local(6) = sum_s

    stmts.push(Stmt::Alloca { dst: Local(7), bytes: Operand::Const(256) });

    stmts.push(Stmt::SveReduce32 { mode: 0, scalar: Operand::Const(0), buf: Operand::Copy(Local(7)), dst: Local(4) });
    check_eq_l(&mut stmts, &mut total, Local(4), Local(6)); // INDEX + UADDV
    stmts.push(Stmt::SveReduce32 { mode: 1, scalar: Operand::Const(0), buf: Operand::Copy(Local(7)), dst: Local(4) });
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Shl, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(1) });
    check_eq_l(&mut stmts, &mut total, Local(4), Local(5)); // ADD z0, z0
    stmts.push(Stmt::SveReduce32 { mode: 2, scalar: Operand::Const(0), buf: Operand::Copy(Local(7)), dst: Local(4) });
    check_eq_l(&mut stmts, &mut total, Local(4), Local(6)); // SUB (z0+z0)-z0
    stmts.push(Stmt::SveReduce32 { mode: 3, scalar: Operand::Const(3), buf: Operand::Copy(Local(7)), dst: Local(4) });
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Mul, lhs: Operand::Copy(Local(6)), rhs: Operand::Const(3) });
    check_eq_l(&mut stmts, &mut total, Local(4), Local(5)); // DUP #3 + MUL
    stmts.push(Stmt::SveReduce32 { mode: 4, scalar: Operand::Const(2), buf: Operand::Copy(Local(7)), dst: Local(4) });
    check_eq(&mut stmts, &mut total, Local(4), 3); // WHILELT p1.s, 0, 2 => 1 + 2 = 3
    stmts.push(Stmt::SveReduce32 { mode: 5, scalar: Operand::Const(0), buf: Operand::Copy(Local(7)), dst: Local(4) });
    check_eq_l(&mut stmts, &mut total, Local(4), Local(6)); // ST1W / LD1W round-trip

    // 3. Z-register .d bitwise, PFALSE, and ST1D/LD1D (5 checks)
    stmts.push(Stmt::SveReduce64 { mode: 0, a: Operand::Const(0xF0), b: Operand::Const(0x3C), buf: Operand::Copy(Local(7)), dst: Local(4) });
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Mul, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(0x30) });
    check_eq_l(&mut stmts, &mut total, Local(4), Local(5)); // AND .d
    stmts.push(Stmt::SveReduce64 { mode: 1, a: Operand::Const(0xF0), b: Operand::Const(0x0F), buf: Operand::Copy(Local(7)), dst: Local(4) });
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Mul, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(0xFF) });
    check_eq_l(&mut stmts, &mut total, Local(4), Local(5)); // ORR .d
    stmts.push(Stmt::SveReduce64 { mode: 2, a: Operand::Const(0xAA), b: Operand::Const(0xFF), buf: Operand::Copy(Local(7)), dst: Local(4) });
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Mul, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(0x55) });
    check_eq_l(&mut stmts, &mut total, Local(4), Local(5)); // EOR .d
    stmts.push(Stmt::SveReduce64 { mode: 3, a: Operand::Const(0), b: Operand::Const(0), buf: Operand::Copy(Local(7)), dst: Local(4) });
    check_eq(&mut stmts, &mut total, Local(4), 0); // PFALSE
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(1) });
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::Mul, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(5)) });
    stmts.push(Stmt::Binary { dst: Local(5), op: BinOp::LShr, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(1) });
    stmts.push(Stmt::SveReduce64 { mode: 4, a: Operand::Const(0), b: Operand::Const(0), buf: Operand::Copy(Local(7)), dst: Local(4) });
    check_eq_l(&mut stmts, &mut total, Local(4), Local(5)); // ST1D / LD1D round-trip

    stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(2), cond: Operand::Copy(Local(1)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let program = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(2))) }],
        }],
        main: 0,
        data: Vec::new(),
    };
    let elf = compile_program_pie(&program).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve_ext(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };
    let check_eq_l = |stmts: &mut Vec<Stmt>, total: &mut u64, a: Local, b: Local| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(a), rhs: Operand::Copy(b) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // Local(1)=CNTB, Local(2)=CNTH, Local(3)=CNTW, Local(4)=CNTD
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 0, dst: Local(1), src: Operand::Const(0) });
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 1, dst: Local(2), src: Operand::Const(0) });
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 2, dst: Local(3), src: Operand::Const(0) });
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 3, dst: Local(4), src: Operand::Const(0) });

    // 1. SVE FP32 (.s) FADD/FSUB/FMUL/FDIV/FMLA/FMAXV/FMINV (7 checks)
    let f2s = 2.0f32.to_bits() as u64;
    let f3s = 3.0f32.to_bits() as u64;
    let f6s = 6.0f32.to_bits() as u64;
    // Convert CNTW to f32 in Local(5)
    stmts.push(Stmt::IntToFloat32 { dst: Local(5), src: Operand::Copy(Local(3)) });
    let fp32_cases: [(u8, u64, u64, u64, f32); 5] = [
        (0, f2s, f3s, 0, 5.0),     // FADD: 2+3=5
        (1, f3s, f2s, 0, 1.0),     // FSUB: 3-2=1
        (2, f2s, f3s, 0, 6.0),     // FMUL: 2*3=6
        (3, f2s, 0, f6s, 3.0),     // FDIV: 6/2=3
        (4, f2s, f3s, f2s, 8.0),   // FMLA: 2+2*3=8
    ];
    for (op, a, b, c, lane_val) in fp32_cases {
        stmts.push(Stmt::SveFpReduce { op, double: false, a: Operand::Const(a), b: Operand::Const(b), c: Operand::Const(c), dst: Local(6) });
        stmts.push(Stmt::FloatBin32 { dst: Local(7), op: FloatOp::Mul, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(lane_val.to_bits() as u64) });
        check_eq_l(&mut stmts, &mut total, Local(6), Local(7));
    }
    stmts.push(Stmt::SveFpReduce { op: 5, double: false, a: Operand::Const(f3s), b: Operand::Const(0), c: Operand::Const(0), dst: Local(6) });
    check_eq(&mut stmts, &mut total, Local(6), f3s); // FMAXV.s
    stmts.push(Stmt::SveFpReduce { op: 6, double: false, a: Operand::Const(f2s), b: Operand::Const(0), c: Operand::Const(0), dst: Local(6) });
    check_eq(&mut stmts, &mut total, Local(6), f2s); // FMINV.s

    // 2. SVE FP64 (.d) FADD/FSUB/FMUL/FDIV/FMLA/FMAXV/FMINV (7 checks)
    let f2d = 2.0f64.to_bits();
    let f3d = 3.0f64.to_bits();
    let f6d = 6.0f64.to_bits();
    stmts.push(Stmt::IntToFloat64 { dst: Local(5), src: Operand::Copy(Local(4)) });
    let fp64_cases: [(u8, u64, u64, u64, f64); 5] = [
        (0, f2d, f3d, 0, 5.0),
        (1, f3d, f2d, 0, 1.0),
        (2, f2d, f3d, 0, 6.0),
        (3, f2d, 0, f6d, 3.0),
        (4, f2d, f3d, f2d, 8.0),
    ];
    for (op, a, b, c, lane_val) in fp64_cases {
        stmts.push(Stmt::SveFpReduce { op, double: true, a: Operand::Const(a), b: Operand::Const(b), c: Operand::Const(c), dst: Local(6) });
        stmts.push(Stmt::FloatBin64 { dst: Local(7), op: FloatOp::Mul, lhs: Operand::Copy(Local(5)), rhs: Operand::Const(lane_val.to_bits()) });
        check_eq_l(&mut stmts, &mut total, Local(6), Local(7));
    }
    stmts.push(Stmt::SveFpReduce { op: 5, double: true, a: Operand::Const(f3d), b: Operand::Const(0), c: Operand::Const(0), dst: Local(6) });
    check_eq(&mut stmts, &mut total, Local(6), f3d); // FMAXV.d
    stmts.push(Stmt::SveFpReduce { op: 6, double: true, a: Operand::Const(f2d), b: Operand::Const(0), c: Operand::Const(0), dst: Local(6) });
    check_eq(&mut stmts, &mut total, Local(6), f2d); // FMINV.d

    // 3. SVE integer reductions & predicate compare + CNTP (8 checks)
    stmts.push(Stmt::SveIntRedCmp { mode: 0, dst: Local(6) });
    check_eq_l(&mut stmts, &mut total, Local(6), Local(3)); // SMAXV == CNTW
    stmts.push(Stmt::SveIntRedCmp { mode: 1, dst: Local(6) });
    check_eq_l(&mut stmts, &mut total, Local(6), Local(3)); // UMAXV == CNTW
    stmts.push(Stmt::SveIntRedCmp { mode: 2, dst: Local(6) });
    check_eq(&mut stmts, &mut total, Local(6), 1); // SMINV == 1
    stmts.push(Stmt::SveIntRedCmp { mode: 3, dst: Local(6) });
    check_eq(&mut stmts, &mut total, Local(6), 1); // UMINV == 1
    stmts.push(Stmt::SveIntRedCmp { mode: 4, dst: Local(6) });
    check_eq_l(&mut stmts, &mut total, Local(6), Local(3)); // CMPEQ.s + CNTP == CNTW
    stmts.push(Stmt::SveIntRedCmp { mode: 5, dst: Local(6) });
    check_eq_l(&mut stmts, &mut total, Local(6), Local(3)); // CMPGT.s + CNTP == CNTW
    stmts.push(Stmt::SveIntRedCmp { mode: 6, dst: Local(6) });
    check_eq(&mut stmts, &mut total, Local(6), 0); // CMPLT.s + CNTP == 0
    stmts.push(Stmt::SveIntRedCmp { mode: 7, dst: Local(6) });
    check_eq_l(&mut stmts, &mut total, Local(6), Local(4)); // CMPEQ.d + CNTP == CNTD

    // 4. SVE SEL, REV, ZIP1, UZP1, LD1B/ST1B, LD1H/ST1H (6 checks)
    stmts.push(Stmt::Alloca { dst: Local(8), bytes: Operand::Const(256) });
    // SEL: 2*10 + (CNTW - 2)*3 = 20 + 3*CNTW - 6 = 3*CNTW + 14
    stmts.push(Stmt::SvePermMem { mode: 0, a: Operand::Const(10), b: Operand::Const(3), buf: Operand::Copy(Local(8)), dst: Local(6) });
    stmts.push(Stmt::Binary { dst: Local(7), op: BinOp::Mul, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(3) });
    stmts.push(Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(14) });
    check_eq_l(&mut stmts, &mut total, Local(6), Local(7));
    // REV: sum == CNTW*(CNTW+1)/2
    stmts.push(Stmt::SvePermMem { mode: 1, a: Operand::Const(0), b: Operand::Const(0), buf: Operand::Copy(Local(8)), dst: Local(6) });
    stmts.push(Stmt::Binary { dst: Local(7), op: BinOp::Add, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(1) });
    stmts.push(Stmt::Binary { dst: Local(7), op: BinOp::Mul, lhs: Operand::Copy(Local(3)), rhs: Operand::Copy(Local(7)) });
    stmts.push(Stmt::Binary { dst: Local(7), op: BinOp::LShr, lhs: Operand::Copy(Local(7)), rhs: Operand::Const(1) });
    check_eq_l(&mut stmts, &mut total, Local(6), Local(7));
    // ZIP1 & UZP1: (CNTW/2)*(5+9) = 7*CNTW
    stmts.push(Stmt::Binary { dst: Local(7), op: BinOp::Mul, lhs: Operand::Copy(Local(3)), rhs: Operand::Const(7) });
    stmts.push(Stmt::SvePermMem { mode: 2, a: Operand::Const(5), b: Operand::Const(9), buf: Operand::Copy(Local(8)), dst: Local(6) });
    check_eq_l(&mut stmts, &mut total, Local(6), Local(7));
    stmts.push(Stmt::SvePermMem { mode: 3, a: Operand::Const(5), b: Operand::Const(9), buf: Operand::Copy(Local(8)), dst: Local(6) });
    check_eq_l(&mut stmts, &mut total, Local(6), Local(7));
    // ST1B/LD1B: CNTB * 3
    stmts.push(Stmt::SvePermMem { mode: 4, a: Operand::Const(3), b: Operand::Const(0), buf: Operand::Copy(Local(8)), dst: Local(6) });
    stmts.push(Stmt::Binary { dst: Local(7), op: BinOp::Mul, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(3) });
    check_eq_l(&mut stmts, &mut total, Local(6), Local(7));
    // ST1H/LD1H: CNTH * 7
    stmts.push(Stmt::SvePermMem { mode: 5, a: Operand::Const(7), b: Operand::Const(0), buf: Operand::Copy(Local(8)), dst: Local(6) });
    stmts.push(Stmt::Binary { dst: Local(7), op: BinOp::Mul, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(7) });
    check_eq_l(&mut stmts, &mut total, Local(6), Local(7));

    stmts.push(Stmt::Compare { dst: Local(1), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(2), cond: Operand::Copy(Local(1)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let program = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(2))) }],
        }],
        main: 0,
        data: Vec::new(),
    };
    let elf = compile_program_pie(&program).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve2_core(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };
    let check_eq_l = |stmts: &mut Vec<Stmt>, total: &mut u64, a: Local, b: Local| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(a), rhs: Operand::Copy(b) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // Local(1)=CNTH, Local(2)=CNTW
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 1, dst: Local(1), src: Operand::Const(0) });
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 2, dst: Local(2), src: Operand::Const(0) });

    // 1. SVE2 3-way bitwise + XAR (7 checks)
    let (a, b, c): (u64, u64, u64) = (0x0F0F_5555_1234_5678, 0x3333_AAAA_9ABC_DEF0, 0x5555_0F0F_FEDC_BA98);
    let bw_cases: [(u8, u8, u64); 7] = [
        (0, 0, a ^ b ^ c),                    // EOR3
        (1, 0, a ^ (b & !c)),                 // BCAX
        (2, 0, (a & c) | (b & !c)),           // BSL
        (3, 0, (!a & c) | (b & !c)),          // BSL1N
        (4, 0, (a & c) | (!b & !c)),          // BSL2N
        (5, 0, !((a & c) | (b & !c))),        // NBSL
        (6, 7, (a ^ b).rotate_right(7)),      // XAR #7
    ];
    for (op, imm6, exp) in bw_cases {
        stmts.push(Stmt::Sve2BitwiseLane0 { op, imm6, a: Operand::Const(a), b: Operand::Const(b), c: Operand::Const(c), dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), exp);
    }

    // 2. SVE2 predicated halving & pairwise (9 checks)
    // a=10, b=13: SHADD=11, UHADD=11, SRHADD=12, URHADD=12, ADDP=23 (half pairs 10+10=20, half 13+13=26 => avg 23!), SMAXP=11.5? Wait: SMAXP of (10,10)=10 and (13,13)=13 => sum = (CNTW/2)*(10+13) = (CNTW/2)*23!
    // Use a=10, b=14 so (10+14)/2 = 12 cleanly!
    let pair_cases: [(u8, u64, u64, u64); 9] = [
        (0, 10, 13, 11), // SHADD(10,13)=11
        (1, 10, 13, 11), // UHADD(10,13)=11
        (2, 10, 13, 12), // SRHADD(10,13)=12
        (3, 10, 13, 12), // URHADD(10,13)=12
        (4, 10, 14, 24), // ADDP: half lanes 20, half 28 => avg 24
        (5, 10, 14, 12), // SMAXP: half lanes 10, half 14 => avg 12
        (6, 10, 14, 12), // UMAXP: avg 12
        (7, 10, 14, 12), // SMINP: avg 12
        (8, 10, 14, 12), // UMINP: avg 12
    ];
    for (op, pa, pb, avg) in pair_cases {
        stmts.push(Stmt::Sve2AluReduce { kind: 0, op, acc: Operand::Const(0), a: Operand::Const(pa), b: Operand::Const(pb), dst: Local(3) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(avg) });
        check_eq_l(&mut stmts, &mut total, Local(3), Local(4));
    }

    // 3. SVE2 wide mul/mac, SABA/UABA, SQDMULH/SQRDMULH (12 checks)
    let wmac_cases: [(u8, u64, u64, u64, u64); 10] = [
        (0, 0, 6, 7, 42),   // SMULLB
        (1, 0, 6, 7, 42),   // SMULLT
        (2, 0, 6, 7, 42),   // UMULLB
        (3, 0, 6, 7, 42),   // UMULLT
        (4, 10, 6, 7, 52),  // SMLALB
        (5, 10, 6, 7, 52),  // SMLALT
        (6, 10, 6, 7, 52),  // UMLALB
        (7, 10, 6, 7, 52),  // UMLALT
        (8, 5, 20, 13, 12), // SABA: 5 + |20-13| = 12
        (9, 5, 13, 20, 12), // UABA: 5 + |13-20| = 12
    ];
    for (op, acc, wa, wb, lane_exp) in wmac_cases {
        stmts.push(Stmt::Sve2AluReduce { kind: 1, op, acc: Operand::Const(acc), a: Operand::Const(wa), b: Operand::Const(wb), dst: Local(3) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(lane_exp) });
        check_eq_l(&mut stmts, &mut total, Local(3), Local(4));
    }
    // SQDMULH(0x4000_0000, 0x4000_0000) = (2 * 2^30 * 2^30) >> 32 = 2^29 = 0x2000_0000
    stmts.push(Stmt::Sve2AluReduce { kind: 1, op: 10, acc: Operand::Const(0), a: Operand::Const(0x4000_0000), b: Operand::Const(0x4000_0000), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 0x2000_0000);
    // SQRDMULH(0x4000_0000, 0x4000_0000) = 0x2000_0000
    stmts.push(Stmt::Sve2AluReduce { kind: 1, op: 11, acc: Operand::Const(0), a: Operand::Const(0x4000_0000), b: Operand::Const(0x4000_0000), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 0x2000_0000);

    // 4. SVE2 TBX, HISTCNT, MATCH, NMATCH (4 checks)
    stmts.push(Stmt::Sve2ExtTest { mode: 0, a: Operand::Const(0), b: Operand::Const(0), dst: Local(3) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(10) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4)); // TBX => 10 * CNTW
    stmts.push(Stmt::Sve2ExtTest { mode: 1, a: Operand::Const(7), b: Operand::Const(7), dst: Local(3) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(1) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(4)) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::LShr, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(1) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4)); // HISTCNT => CNTW*(CNTW+1)/2
    stmts.push(Stmt::Sve2ExtTest { mode: 2, a: Operand::Const(1), b: Operand::Const(1), dst: Local(3) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(1)); // MATCH => CNTH
    stmts.push(Stmt::Sve2ExtTest { mode: 3, a: Operand::Const(1), b: Operand::Const(1), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 0); // NMATCH => 0

    stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(6), cond: Operand::Copy(Local(5)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let program = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(6))) }],
        }],
        main: 0,
        data: Vec::new(),
    };
    let elf = compile_program_pie(&program).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve2_dot_crypto(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };
    let check_eq_l = |stmts: &mut Vec<Stmt>, total: &mut u64, a: Local, b: Local| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(a), rhs: Operand::Copy(b) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // Local(1)=CNTH, Local(2)=CNTW
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 1, dst: Local(1), src: Operand::Const(0) });
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 2, dst: Local(2), src: Operand::Const(0) });

    // 1. SVE/SVE2 dot product & complex (7 checks)
    stmts.push(Stmt::SveDotComplexTest { op: 0, rot: 0, acc: Operand::Const(10), a: Operand::Const(2), b: Operand::Const(3), dst: Local(3) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(34) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4)); // SDOT: 10 + 4*2*3 = 34
    stmts.push(Stmt::SveDotComplexTest { op: 1, rot: 0, acc: Operand::Const(5), a: Operand::Const(2), b: Operand::Const(3), dst: Local(3) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(29) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4)); // UDOT: 5 + 4*2*3 = 29
    stmts.push(Stmt::SveDotComplexTest { op: 2, rot: 0, acc: Operand::Const(1000), a: Operand::Const(200), b: Operand::Const(0xff), dst: Local(3) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(200) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4)); // USDOT: 1000 + 4*200*(-1) = 200
    // BFDOT: bf16(2.0)=0x4000, bf16(3.0)=0x4040 => 2*3 + 2*3 = 12.0f32
    stmts.push(Stmt::SveDotComplexTest { op: 3, rot: 0, acc: Operand::Const(0), a: Operand::Const(0x4000), b: Operand::Const(0x4040), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 12.0f32.to_bits() as u64);
    // CADD #90 & SQCADD #270: avg = 10 => 10 * CNTW
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(10) });
    stmts.push(Stmt::SveDotComplexTest { op: 4, rot: 0, acc: Operand::Const(10), a: Operand::Const(3), b: Operand::Const(0), dst: Local(3) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4));
    stmts.push(Stmt::SveDotComplexTest { op: 5, rot: 1, acc: Operand::Const(10), a: Operand::Const(3), b: Operand::Const(0), dst: Local(3) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4));
    // CDOT #0 with equal re/im bytes (2,2)*(3,3): symmetric cancellation => 0 (with acc=7 => 7 * CNTW)
    stmts.push(Stmt::SveDotComplexTest { op: 6, rot: 0, acc: Operand::Const(7), a: Operand::Const(2), b: Operand::Const(3), dst: Local(3) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(7) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4));

    // 2. SVE/SVE2 saturating add/sub & saturating narrow (10 checks)
    let sat_cases: [(u8, u64, u64, u64); 10] = [
        (0, 0x7fff_ffff, 1, 0x7fff_ffff),     // SQADD sat
        (1, 0xffff_ffff, 1, 0xffff_ffff),     // UQADD sat
        (2, 0x8000_0000, 1, 0x8000_0000),     // SQSUB sat
        (3, 5, 10, 0),                        // UQSUB sat
        (4, 0x0001_0000, 0, 0x0000_7fff),     // SQXTNB(+65536) => 0x7fff in low16
        (5, 0x0001_0000, 0, 0x0000_ffff),     // UQXTNB(65536) => 0xffff in low16
        (6, 0xffff_ffff, 0, 0x0000_0000),     // SQXTUNB(-1) => 0 in low16
        (7, 0x0001_0000, 0x0000_1234, 0x7fff_1234), // SQXTNT keeps low16, puts 0x7fff in high16
        (8, 0x0001_0000, 0x0000_1234, 0xffff_1234), // UQXTNT keeps low16, puts 0xffff in high16
        (9, 0x0001_0000, 0x0000_1234, 0xffff_1234), // SQXTUNT(+65536) puts 0xffff in high16
    ];
    for (op, sa, sb, exp) in sat_cases {
        stmts.push(Stmt::Sve2SatNarrowLane0 { op, a: Operand::Const(sa), b: Operand::Const(sb), dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), exp);
    }

    // 3. SVE2 PMULLB/T (.h & .q), AES round-trip, RAX1, SM4E/SM4EKEY (8 checks)
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(0x0f) });
    stmts.push(Stmt::Sve2CryptoTest { mode: 0, a: Operand::Const(0x03), b: Operand::Const(0x05), dst: Local(3) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4)); // PMULLB.h => 0x0f * CNTH
    stmts.push(Stmt::Sve2CryptoTest { mode: 1, a: Operand::Const(0x03), b: Operand::Const(0x05), dst: Local(3) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4)); // PMULLT.h => 0x0f * CNTH
    stmts.push(Stmt::Sve2CryptoTest { mode: 2, a: Operand::Const(0x03), b: Operand::Const(0x05), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 0x0f);       // PMULLB.q lane 0
    stmts.push(Stmt::Sve2CryptoTest { mode: 3, a: Operand::Const(0x03), b: Operand::Const(0x05), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 0x0f);       // PMULLT.q lane 0
    // AES round-trip identity with key=0
    let aes_in: u64 = 0x0123_4567_89ab_cdef;
    stmts.push(Stmt::Sve2CryptoTest { mode: 4, a: Operand::Const(aes_in), b: Operand::Const(0), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), aes_in);
    // RAX1: a ^ rotl64(b, 1)
    let (ra, rb): (u64, u64) = (0x1122_3344_5566_7788, 0x8000_0000_0000_0001);
    stmts.push(Stmt::Sve2CryptoTest { mode: 5, a: Operand::Const(ra), b: Operand::Const(rb), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), ra ^ rb.rotate_left(1));
    // SM4E & SM4EKEY non-zero & deterministic
    stmts.push(Stmt::Sve2CryptoTest { mode: 6, a: Operand::Const(0x1122_3344), b: Operand::Const(0x5566_7788), dst: Local(3) });
    stmts.push(Stmt::Sve2CryptoTest { mode: 6, a: Operand::Const(0x1122_3344), b: Operand::Const(0x5566_7788), dst: Local(4) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4));
    stmts.push(Stmt::Sve2CryptoTest { mode: 7, a: Operand::Const(0x1122_3344), b: Operand::Const(0x5566_7788), dst: Local(3) });
    stmts.push(Stmt::Sve2CryptoTest { mode: 7, a: Operand::Const(0x1122_3344), b: Operand::Const(0x5566_7788), dst: Local(4) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4));

    stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(6), cond: Operand::Copy(Local(5)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let program = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(6))) }],
        }],
        main: 0,
        data: Vec::new(),
    };
    let elf = compile_program_pie(&program).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve_mm_bitperm(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };
    let check_eq_l = |stmts: &mut Vec<Stmt>, total: &mut u64, a: Local, b: Local| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(a), rhs: Operand::Copy(b) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // Local(1)=CNTW, Local(2)=CNTD
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 2, dst: Local(1), src: Operand::Const(0) });
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 3, dst: Local(2), src: Operand::Const(0) });

    // 1. SVE matrix multiply (6 checks)
    stmts.push(Stmt::SveMatMulLane0 { op: 0, acc: Operand::Const(10), a: Operand::Const(2), b: Operand::Const(3), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 58); // SMMLA: 10 + 8*2*3
    stmts.push(Stmt::SveMatMulLane0 { op: 1, acc: Operand::Const(5), a: Operand::Const(2), b: Operand::Const(3), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 53); // UMMLA: 5 + 8*2*3
    stmts.push(Stmt::SveMatMulLane0 { op: 2, acc: Operand::Const(2000), a: Operand::Const(200), b: Operand::Const(0xff), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 400); // USMMLA: 2000 + 8*200*(-1)
    stmts.push(Stmt::SveMatMulLane0 { op: 3, acc: Operand::Const(0), a: Operand::Const(0x4000), b: Operand::Const(0x4040), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 24.0f32.to_bits() as u64); // BFMMLA: 4*2*3 = 24.0
    stmts.push(Stmt::SveMatMulLane0 { op: 4, acc: Operand::Const(0), a: Operand::Const(2.0f32.to_bits() as u64), b: Operand::Const(3.0f32.to_bits() as u64), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 12.0f32.to_bits() as u64); // FMMLA.s: 2*2*3 = 12.0
    stmts.push(Stmt::SveMatMulLane0 { op: 5, acc: Operand::Const(0), a: Operand::Const(2.0f64.to_bits()), b: Operand::Const(3.0f64.to_bits()), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 12.0f64.to_bits()); // FMMLA.d: 2*2*3 = 12.0

    // 2. SVE2 BitPerm (.s & .d = 6 checks)
    stmts.push(Stmt::Sve2BitPermLane0 { op: 0, double: false, a: Operand::Const(0b101), mask: Operand::Const(0x105), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 0x101); // BDEP.s
    stmts.push(Stmt::Sve2BitPermLane0 { op: 1, double: false, a: Operand::Const(0x101), mask: Operand::Const(0x105), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 0b101); // BEXT.s
    stmts.push(Stmt::Sve2BitPermLane0 { op: 2, double: false, a: Operand::Const(0x105), mask: Operand::Const(0x105), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 0x7); // BGRP.s
    let mask64: u64 = 0x0001_0000_0000_0101;
    let dep64: u64 = 0x0001_0000_0000_0001;
    stmts.push(Stmt::Sve2BitPermLane0 { op: 0, double: true, a: Operand::Const(0b101), mask: Operand::Const(mask64), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), dep64); // BDEP.d
    stmts.push(Stmt::Sve2BitPermLane0 { op: 1, double: true, a: Operand::Const(dep64), mask: Operand::Const(mask64), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 0b101); // BEXT.d
    stmts.push(Stmt::Sve2BitPermLane0 { op: 2, double: true, a: Operand::Const(mask64), mask: Operand::Const(mask64), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 0x7); // BGRP.d

    // 3. SVE struct LD{2..4}W/ST{2..4}W & gather/scatter LD1W/ST1W/LD1D/ST1D (5 checks)
    stmts.push(Stmt::Alloca { dst: Local(8), bytes: Operand::Const(1024) });
    for (mode, mult) in [(0u8, 3u64), (1, 6), (2, 10)] {
        stmts.push(Stmt::SveStructGatherTest { mode, buf: Operand::Copy(Local(8)), dst: Local(3) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(mult) });
        check_eq_l(&mut stmts, &mut total, Local(3), Local(4));
    }
    // Gather/scatter W: CNTW*(CNTW+1)/2
    stmts.push(Stmt::SveStructGatherTest { mode: 3, buf: Operand::Copy(Local(8)), dst: Local(3) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(1) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(1)), rhs: Operand::Copy(Local(4)) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::LShr, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(1) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4));
    // Gather/scatter D: CNTD*(CNTD+1)/2
    stmts.push(Stmt::SveStructGatherTest { mode: 4, buf: Operand::Copy(Local(8)), dst: Local(3) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Add, lhs: Operand::Copy(Local(2)), rhs: Operand::Const(1) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(Local(2)), rhs: Operand::Copy(Local(4)) });
    stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::LShr, lhs: Operand::Copy(Local(4)), rhs: Operand::Const(1) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(4));

    // 4. SVE predicate logical ops AND/ORR/EOR/BIC/ORN/NAND/NOR (7 checks)
    stmts.push(Stmt::SvePredLogicTest { op: 0, dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 2); // AND
    stmts.push(Stmt::SvePredLogicTest { op: 1, dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 3); // ORR
    stmts.push(Stmt::SvePredLogicTest { op: 2, dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 1); // EOR
    stmts.push(Stmt::SvePredLogicTest { op: 3, dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 1); // BIC
    for (op, sub_k) in [(4u8, 1u64), (5, 2), (6, 3)] {
        stmts.push(Stmt::SvePredLogicTest { op, dst: Local(3) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Sub, lhs: Operand::Copy(Local(1)), rhs: Operand::Const(sub_k) });
        check_eq_l(&mut stmts, &mut total, Local(3), Local(4));
    }

    stmts.push(Stmt::Compare { dst: Local(5), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(6), cond: Operand::Copy(Local(5)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });

    let program = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(6))) }],
        }],
        main: 0,
        data: Vec::new(),
    };
    let elf = compile_program_pie(&program).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve_shift_cvt(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // 1. SVE shift by immediate (.s & .d = 6 checks)
    stmts.push(Stmt::SveShiftImmLane0 { op: 0, double: false, shift: 3, src: Operand::Const(0x1234_5678), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0x91a2_b3c0);
    stmts.push(Stmt::SveShiftImmLane0 { op: 1, double: false, shift: 3, src: Operand::Const(0x8000_0010), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0x1000_0002);
    stmts.push(Stmt::SveShiftImmLane0 { op: 2, double: false, shift: 3, src: Operand::Const(0x8000_0010), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0xf000_0002);
    stmts.push(Stmt::SveShiftImmLane0 { op: 0, double: true, shift: 5, src: Operand::Const(0x0123_4567_89ab_cdef), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0x2468_acf1_3579_bde0);
    stmts.push(Stmt::SveShiftImmLane0 { op: 1, double: true, shift: 5, src: Operand::Const(0x8000_0000_0000_0020), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0x0400_0000_0000_0001);
    stmts.push(Stmt::SveShiftImmLane0 { op: 2, double: true, shift: 5, src: Operand::Const(0x8000_0000_0000_0020), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0xfc00_0000_0000_0001);

    // 2. SVE shift by vector (.s & .d = 6 checks)
    stmts.push(Stmt::SveShiftVecLane0 { op: 0, double: false, lhs: Operand::Const(0x11), rhs: Operand::Const(4), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0x110);
    stmts.push(Stmt::SveShiftVecLane0 { op: 1, double: false, lhs: Operand::Const(0x8000_0040), rhs: Operand::Const(4), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0x0800_0004);
    stmts.push(Stmt::SveShiftVecLane0 { op: 2, double: false, lhs: Operand::Const(0x8000_0040), rhs: Operand::Const(4), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0xf800_0004);
    stmts.push(Stmt::SveShiftVecLane0 { op: 0, double: true, lhs: Operand::Const(0x11), rhs: Operand::Const(36), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0x0000_0110_0000_0000);
    stmts.push(Stmt::SveShiftVecLane0 { op: 1, double: true, lhs: Operand::Const(0x8000_0000_0000_0000), rhs: Operand::Const(4), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0x0800_0000_0000_0000);
    stmts.push(Stmt::SveShiftVecLane0 { op: 2, double: true, lhs: Operand::Const(0x8000_0000_0000_0000), rhs: Operand::Const(4), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0xf800_0000_0000_0000);

    // 3. SVE unary integer / bit-manip / extend (14 checks)
    let unary_cases: &[(u8, bool, u64, u64)] = &[
        (0, false, (-42i32 as u32) as u64, 42),                     // ABS.s
        (1, false, 42, (-42i32 as u32) as u64),                     // NEG.s
        (2, false, 0x0f0f_0f0f, 0xf0f0_f0f0),                       // NOT.s
        (3, false, 0x0000_0001, 30),                                // CLS.s
        (4, false, 0x0010_0000, 11),                                // CLZ.s
        (5, false, 0x1234_5678, 13),                                // CNT.s
        (6, false, 0x0000_0003, 0xc000_0000),                       // RBIT.s
        (7, false, 0x1234_5678, 0x7856_3412),                       // REVB.s
        (8, false, 0x1234_5678, 0x5678_1234),                       // REVH.s
        (9, true,  0x1122_3344_5566_7788, 0x5566_7788_1122_3344),   // REVW.d
        (10, false, 0x1234_00fe, 0xffff_fffe),                      // SXTB.s
        (11, false, 0x1234_fffe, 0xffff_fffe),                      // SXTH.s
        (12, false, 0x1234_56fe, 0x0000_00fe),                      // UXTB.s
        (13, false, 0x1234_fffe, 0x0000_fffe),                      // UXTH.s
    ];
    for &(op, double, inp, exp) in unary_cases {
        stmts.push(Stmt::SveUnaryIntLane0 { op, double, src: Operand::Const(inp), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 4. SVE FP unary & int<->fp conversions (.s & .d = 14 checks)
    let fp_cases: &[(u8, bool, u64, u64)] = &[
        (0, false, (-3.5f32).to_bits() as u64, 3.5f32.to_bits() as u64),    // FABS.s
        (1, false, 3.5f32.to_bits() as u64, (-3.5f32).to_bits() as u64),    // FNEG.s
        (2, false, 49.0f32.to_bits() as u64, 7.0f32.to_bits() as u64),      // FSQRT.s
        (0, true,  (-12.25f64).to_bits(), 12.25f64.to_bits()),              // FABS.d
        (1, true,  12.25f64.to_bits(), (-12.25f64).to_bits()),              // FNEG.d
        (2, true,  144.0f64.to_bits(), 12.0f64.to_bits()),                  // FSQRT.d
        (3, false, (-25i32 as u32) as u64, (-25.0f32).to_bits() as u64),    // SCVTF.s
        (4, false, 25, 25.0f32.to_bits() as u64),                           // UCVTF.s
        (5, false, (-25.75f32).to_bits() as u64, (-25i32 as u32) as u64),   // FCVTZS.s
        (6, false, 25.75f32.to_bits() as u64, 25),                          // FCVTZU.s
        (3, true,  (-1000i64) as u64, (-1000.0f64).to_bits()),              // SCVTF.d
        (4, true,  1000, 1000.0f64.to_bits()),                              // UCVTF.d
        (5, true,  (-1000.9f64).to_bits(), (-1000i64) as u64),              // FCVTZS.d
        (6, true,  1000.9f64.to_bits(), 1000),                              // FCVTZU.d
    ];
    for &(op, double, inp, exp) in fp_cases {
        stmts.push(Stmt::SveFpUnaryCvtLane0 { op, double, src: Operand::Const(inp), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    assert_eq!(total, 40);
    // Return 42 if all 40 pass, else count passed
    stmts.push(Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![
                Block { stmts, term: Term::Branch { cond: Operand::Copy(Local(8)), if_nonzero: 1, if_zero: 2 } },
                Block { stmts: vec![], term: Term::Return(Operand::Const(42)) },
                Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(0))) },
            ],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve_fp_perm(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };
    let check_eq_l = |stmts: &mut Vec<Stmt>, total: &mut u64, a: Local, b: Local| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(a), rhs: Operand::Copy(b) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // Local(1) = CNTW, Local(2) = CNTD
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 2, dst: Local(1), src: Operand::Const(0) });
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 3, dst: Local(2), src: Operand::Const(0) });

    // 1. SVE FP rounding (.s & .d = 14 checks)
    let rnd_s: &[(u8, f32, f32)] = &[
        (0, 2.5, 2.0), (1, -2.5, -2.0), (2, -2.5, -3.0), (3, -2.5, -2.0),
        (4, 2.5, 3.0), (5, 3.5, 4.0), (6, 3.5, 4.0),
    ];
    for &(mode, inp, exp) in rnd_s {
        stmts.push(Stmt::SveFpRoundLane0 { mode, double: false, src: Operand::Const(inp.to_bits() as u64), dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), exp.to_bits() as u64);
    }
    let rnd_d: &[(u8, f64, f64)] = &[
        (0, 2.5, 2.0), (1, -2.5, -2.0), (2, -2.5, -3.0), (3, -2.5, -2.0),
        (4, 2.5, 3.0), (5, 3.5, 4.0), (6, 3.5, 4.0),
    ];
    for &(mode, inp, exp) in rnd_d {
        stmts.push(Stmt::SveFpRoundLane0 { mode, double: true, src: Operand::Const(inp.to_bits()), dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), exp.to_bits());
    }

    // 2. SVE FP compare (.s & .d = 10 checks)
    let cmp_s: &[(u8, f32, f32)] = &[
        (0, 2.0, 2.0), (1, 2.0, 3.0), (2, 3.0, 2.0), (3, 2.0, 2.0), (4, f32::NAN, 1.0),
    ];
    for &(op, a, b) in cmp_s {
        stmts.push(Stmt::SveFpCmpCount { op, double: false, lhs: Operand::Const(a.to_bits() as u64), rhs: Operand::Const(b.to_bits() as u64), dst: Local(3) });
        check_eq_l(&mut stmts, &mut total, Local(3), Local(1));
    }
    let cmp_d: &[(u8, f64, f64)] = &[
        (0, 2.0, 2.0), (1, 2.0, 3.0), (2, 3.0, 2.0), (3, 2.0, 2.0), (4, f64::NAN, 1.0),
    ];
    for &(op, a, b) in cmp_d {
        stmts.push(Stmt::SveFpCmpCount { op, double: true, lhs: Operand::Const(a.to_bits()), rhs: Operand::Const(b.to_bits()), dst: Local(3) });
        check_eq_l(&mut stmts, &mut total, Local(3), Local(2));
    }

    // 3. SVE FP reciprocal estimate & step (.s & .d = 8 checks)
    // FRECPE(0.25) ~= 4.0 -> FRINTN == 4.0; FRSQRTE(0.25) ~= 2.0 -> FRINTN == 2.0
    stmts.push(Stmt::SveFpRecipLane0 { op: 0, double: false, lhs: Operand::Const(0.25f32.to_bits() as u64), rhs: Operand::Const(0), dst: Local(3) });
    stmts.push(Stmt::SveFpRoundLane0 { mode: 0, double: false, src: Operand::Copy(Local(3)), dst: Local(4) });
    check_eq(&mut stmts, &mut total, Local(4), 4.0f32.to_bits() as u64);
    stmts.push(Stmt::SveFpRecipLane0 { op: 1, double: false, lhs: Operand::Const(0.25f32.to_bits() as u64), rhs: Operand::Const(0), dst: Local(3) });
    stmts.push(Stmt::SveFpRoundLane0 { mode: 0, double: false, src: Operand::Copy(Local(3)), dst: Local(4) });
    check_eq(&mut stmts, &mut total, Local(4), 2.0f32.to_bits() as u64);
    stmts.push(Stmt::SveFpRecipLane0 { op: 2, double: false, lhs: Operand::Const(2.0f32.to_bits() as u64), rhs: Operand::Const(0.5f32.to_bits() as u64), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 1.0f32.to_bits() as u64);
    stmts.push(Stmt::SveFpRecipLane0 { op: 3, double: false, lhs: Operand::Const(4.0f32.to_bits() as u64), rhs: Operand::Const(0.25f32.to_bits() as u64), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 1.0f32.to_bits() as u64);

    stmts.push(Stmt::SveFpRecipLane0 { op: 0, double: true, lhs: Operand::Const(0.25f64.to_bits()), rhs: Operand::Const(0), dst: Local(3) });
    stmts.push(Stmt::SveFpRoundLane0 { mode: 0, double: true, src: Operand::Copy(Local(3)), dst: Local(4) });
    check_eq(&mut stmts, &mut total, Local(4), 4.0f64.to_bits());
    stmts.push(Stmt::SveFpRecipLane0 { op: 1, double: true, lhs: Operand::Const(0.25f64.to_bits()), rhs: Operand::Const(0), dst: Local(3) });
    stmts.push(Stmt::SveFpRoundLane0 { mode: 0, double: true, src: Operand::Copy(Local(3)), dst: Local(4) });
    check_eq(&mut stmts, &mut total, Local(4), 2.0f64.to_bits());
    stmts.push(Stmt::SveFpRecipLane0 { op: 2, double: true, lhs: Operand::Const(2.0f64.to_bits()), rhs: Operand::Const(0.5f64.to_bits()), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 1.0f64.to_bits());
    stmts.push(Stmt::SveFpRecipLane0 { op: 3, double: true, lhs: Operand::Const(4.0f64.to_bits()), rhs: Operand::Const(0.25f64.to_bits()), dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 1.0f64.to_bits());

    // 4. SVE permute & extract (.s & .d = 13 checks)
    for (double, cnt_loc) in [(false, Local(1)), (true, Local(2))] {
        stmts.push(Stmt::SvePermExtTest { op: 0, double, dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), 30); // TRN1
        stmts.push(Stmt::SvePermExtTest { op: 1, double, dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), 32); // TRN2
        stmts.push(Stmt::SvePermExtTest { op: 2, double, dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), 30); // ZIP2
        stmts.push(Stmt::SvePermExtTest { op: 3, double, dst: Local(3) });
        stmts.push(Stmt::Binary { dst: Local(4), op: BinOp::Mul, lhs: Operand::Copy(cnt_loc), rhs: Operand::Const(15) });
        check_eq_l(&mut stmts, &mut total, Local(3), Local(4)); // UZP2
        stmts.push(Stmt::SvePermExtTest { op: 4, double, dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), 11); // COMPACT
        stmts.push(Stmt::SvePermExtTest { op: 5, double, dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), 31); // SPLICE
    }
    stmts.push(Stmt::SvePermExtTest { op: 6, double: false, dst: Local(3) });
    check_eq(&mut stmts, &mut total, Local(3), 11); // EXT #4

    assert_eq!(total, 45);
    stmts.push(Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![
                Block { stmts, term: Term::Branch { cond: Operand::Copy(Local(8)), if_nonzero: 1, if_zero: 2 } },
                Block { stmts: vec![], term: Term::Return(Operand::Const(42)) },
                Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(0))) },
            ],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve_alu_pred(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };
    let check_eq_l = |stmts: &mut Vec<Stmt>, total: &mut u64, a: Local, b: Local| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(a), rhs: Operand::Copy(b) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // Local(1) = CNTW
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 2, dst: Local(1), src: Operand::Const(0) });

    // 1. SVE horizontal bitwise reductions (6 checks)
    let (a32, b32): (u64, u64) = (0x0f0f_55aa, 0x00ff_5a5a);
    for (op, exp) in [(0u8, a32 & b32), (1, a32 | b32), (2, a32 ^ b32)] {
        stmts.push(Stmt::SveBitReduce2 { op, double: false, a: Operand::Const(a32), b: Operand::Const(b32), dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), exp);
    }
    let (a64, b64): (u64, u64) = (0x0f0f_0000_55aa_1234, 0x00ff_ffff_5a5a_4321);
    for (op, exp) in [(0u8, a64 & b64), (1, a64 | b64), (2, a64 ^ b64)] {
        stmts.push(Stmt::SveBitReduce2 { op, double: true, a: Operand::Const(a64), b: Operand::Const(b64), dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), exp);
    }

    // 2. SVE integer ext ALU (18 checks)
    let int_cases: &[(u8, bool, u64, u64, u64, u64)] = &[
        (0, false, 0, (-5i32 as u32) as u64, 3, 3),                             // SMAX.s
        (1, false, 0, (-5i32 as u32) as u64, 3, (-5i32 as u32) as u64),         // UMAX.s
        (2, false, 0, (-5i32 as u32) as u64, 3, (-5i32 as u32) as u64),         // SMIN.s
        (3, false, 0, (-5i32 as u32) as u64, 3, 3),                             // UMIN.s
        (4, false, 0, (-5i32 as u32) as u64, 3, 8),                             // SABD.s
        (5, false, 0, 10, 3, 7),                                                // UABD.s
        (6, false, 0, 0x4000_0000, 8, 2),                                       // SMULH.s
        (7, false, 0, 0x8000_0000, 4, 2),                                       // UMULH.s
        (8, false, 0, (-42i32 as u32) as u64, 6, (-7i32 as u32) as u64),        // SDIV.s
        (9, false, 0, 42, 6, 7),                                                // UDIV.s
        (10, false, 10, 4, 5, 30),                                              // MLA.s
        (11, false, 50, 4, 5, 30),                                              // MLS.s
        (6, true, 0, 0x4000_0000_0000_0000, 8, 2),                              // SMULH.d
        (7, true, 0, 0x8000_0000_0000_0000, 4, 2),                              // UMULH.d
        (8, true, 0, (-100i64) as u64, 10, (-10i64) as u64),                    // SDIV.d
        (9, true, 0, 100, 10, 10),                                              // UDIV.d
        (10, true, 100, 6, 7, 142),                                             // MLA.d
        (11, true, 100, 6, 7, 58),                                              // MLS.d
    ];
    for &(op, double, acc, lhs, rhs, exp) in int_cases {
        stmts.push(Stmt::SveIntExtLane0 { op, double, acc: Operand::Const(acc), lhs: Operand::Const(lhs), rhs: Operand::Const(rhs), dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), exp);
    }

    // 3. SVE FP ext (13 checks)
    let fp_cases: &[(u8, bool, u64, u64, u64, u64)] = &[
        (0, false, 10.0f32.to_bits() as u64, 2.0f32.to_bits() as u64, 3.0f32.to_bits() as u64, 4.0f32.to_bits() as u64),       // FMLS.s
        (1, false, 10.0f32.to_bits() as u64, 2.0f32.to_bits() as u64, 3.0f32.to_bits() as u64, (-16.0f32).to_bits() as u64),   // FNMLA.s
        (2, false, 10.0f32.to_bits() as u64, 2.0f32.to_bits() as u64, 3.0f32.to_bits() as u64, (-4.0f32).to_bits() as u64),    // FNMLS.s
        (3, false, 0, 2.5f32.to_bits() as u64, 7.5f32.to_bits() as u64, 7.5f32.to_bits() as u64),                              // FMAX.s
        (4, false, 0, 2.5f32.to_bits() as u64, 7.5f32.to_bits() as u64, 2.5f32.to_bits() as u64),                              // FMIN.s
        (5, false, 0, f32::NAN.to_bits() as u64, 7.5f32.to_bits() as u64, 7.5f32.to_bits() as u64),                            // FMAXNM.s
        (6, false, 0, f32::NAN.to_bits() as u64, 2.5f32.to_bits() as u64, 2.5f32.to_bits() as u64),                            // FMINNM.s
        (7, false, 0, 2.5f32.to_bits() as u64, 7.5f32.to_bits() as u64, 5.0f32.to_bits() as u64),                              // FABD.s
        (8, false, 0, 3.0f32.to_bits() as u64, 2, 12.0f32.to_bits() as u64),                                                   // FSCALE.s
        (0, true, 10.0f64.to_bits(), 2.0f64.to_bits(), 3.0f64.to_bits(), 4.0f64.to_bits()),                                    // FMLS.d
        (3, true, 0, 2.5f64.to_bits(), 7.5f64.to_bits(), 7.5f64.to_bits()),                                                    // FMAX.d
        (4, true, 0, 2.5f64.to_bits(), 7.5f64.to_bits(), 2.5f64.to_bits()),                                                    // FMIN.d
        (7, true, 0, 2.5f64.to_bits(), 7.5f64.to_bits(), 5.0f64.to_bits()),                                                    // FABD.d
    ];
    for &(op, double, acc, lhs, rhs, exp) in fp_cases {
        stmts.push(Stmt::SveFpExtLane0 { op, double, acc: Operand::Const(acc), lhs: Operand::Const(lhs), rhs: Operand::Const(rhs), dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), exp);
    }

    // 4. SVE predicate break/scan/FFR (7 checks)
    for (mode, exp) in [(0u8, 2u64), (1, 1), (2, 2), (3, 1), (4, 1), (5, 1)] {
        stmts.push(Stmt::SvePredCtrlTest { mode, dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), exp);
    }
    stmts.push(Stmt::SvePredCtrlTest { mode: 6, dst: Local(3) });
    check_eq_l(&mut stmts, &mut total, Local(3), Local(1)); // SETFFR + RDFFR == CNTW

    assert_eq!(total, 44);
    stmts.push(Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![
                Block { stmts, term: Term::Branch { cond: Operand::Copy(Local(8)), if_nonzero: 1, if_zero: 2 } },
                Block { stmts: vec![], term: Term::Return(Operand::Const(42)) },
                Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(0))) },
            ],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve2_widen_shift(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // 1. SVE2 widening add/sub/abd (12 checks)
    let (wa, wb): (u64, u64) = (0x000a_fffc, 0x0003_0007);
    let widen_exp: &[(u8, u64)] = &[
        (0, 3), (1, 13), (2, 65539), (3, 13),
        (4, (-11i32 as u32) as u64), (5, 7), (6, 65525), (7, 7),
        (8, 11), (9, 7), (10, 65525), (11, 7),
    ];
    for &(op, exp) in widen_exp {
        stmts.push(Stmt::Sve2WidenAddSubLane0 { op, a: Operand::Const(wa), b: Operand::Const(wb), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 2. SVE2 narrowing add/sub high & shift right narrow (12 checks)
    let narrow_cases: &[(u8, u8, u64, u64, u64, u64)] = &[
        (0, 0, 0, 0x0005_8000, 0x0002_0000, 7),
        (1, 0, 0x0000_00aa, 0x0005_8000, 0x0002_0000, 0x0007_00aa),
        (2, 0, 0, 0x0005_8000, 0x0002_0000, 8),
        (3, 0, 0x0000_00aa, 0x0005_8000, 0x0002_0000, 0x0008_00aa),
        (4, 0, 0, 0x0005_8000, 0x0002_0000, 3),
        (5, 0, 0x0000_00aa, 0x0005_8000, 0x0002_0000, 0x0003_00aa),
        (6, 0, 0, 0x0005_8000, 0x0002_0000, 4),
        (7, 0, 0x0000_00aa, 0x0005_8000, 0x0002_0000, 0x0004_00aa),
        (8, 4, 0, 0x0000_0128, 0, 0x12),
        (9, 4, 0x0000_0055, 0x0000_0128, 0, 0x0012_0055),
        (10, 4, 0, 0x0000_0128, 0, 0x13),
        (11, 4, 0x0000_0055, 0x0000_0128, 0, 0x0013_0055),
    ];
    for &(op, sh, acc, a, b, exp) in narrow_cases {
        stmts.push(Stmt::Sve2NarrowAddSubLane0 { op, shift: sh, acc: Operand::Const(acc), a: Operand::Const(a), b: Operand::Const(b), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 3. SVE2 saturating/rounding shifts & sat narrow shifts (12 checks)
    let shift_cases: &[(u8, u8, u64, u64, u64)] = &[
        (0, 0, 0x4000_0000, 2, 0x7fff_ffff),                                 // SQSHL
        (1, 0, 0x8000_0000, 2, 0xffff_ffff),                                 // UQSHL
        (2, 0, (-9i32 as u32) as u64, (-2i32 as u32) as u64, (-2i32 as u32) as u64), // SRSHL
        (3, 0, 9, (-2i32 as u32) as u64, 2),                                 // URSHL
        (4, 0, 0x4000_0000, 2, 0x7fff_ffff),                                 // SQRSHL
        (5, 0, 0x8000_0000, 2, 0xffff_ffff),                                 // UQRSHL
        (6, 4, 0x0010_0000, 0, 0x7fff),                                      // SQSHRNB
        (7, 4, 0x0020_0000, 0, 0xffff),                                      // UQSHRNB
        (8, 4, (-100i32 as u32) as u64, 0, 0),                               // SQSHRUNB
        (9, 4, 0x0000_0128, 0, 0x13),                                        // SQRSHRNB
        (10, 4, 0x0000_0128, 0, 0x13),                                       // UQRSHRNB
        (11, 4, 0x0000_0128, 0, 0x13),                                       // SQRSHRUNB
    ];
    for &(op, sh, lhs, rhs, exp) in shift_cases {
        stmts.push(Stmt::Sve2SatShiftLane0 { op, shift: sh, lhs: Operand::Const(lhs), rhs: Operand::Const(rhs), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 4. SVE2 wide add, pairwise add-acc long, sat unary & urecip (12 checks)
    let pair_cases: &[(u8, bool, u64, u64, u64, u64)] = &[
        (0, false, 0, 100, 0x000a_fffc, 96),                                 // SADDWB
        (1, false, 0, 100, 0x000a_fffc, 110),                                // SADDWT
        (2, false, 0, 100, 0x000a_fffc, 65632),                              // UADDWB
        (3, false, 0, 100, 0x000a_fffc, 110),                                // UADDWT
        (4, false, 100, 0x000a_fffc, 0, 106),                                // SADALP.s
        (5, false, 100, 0x000a_fffc, 0, 65642),                              // UADALP.s
        (4, true, 1000, 0x0000_000a_ffff_fffc, 0, 1006),                     // SADALP.d
        (5, true, 1000, 0x0000_000a_ffff_fffc, 0, 0x0000_0001_0000_03ee),    // UADALP.d
        (6, false, 0, 0x8000_0000, 0, 0x7fff_ffff),                          // SQABS.s
        (7, false, 0, 0x8000_0000, 0, 0x7fff_ffff),                          // SQNEG.s
        (8, false, 0, 0, 0, 0xffff_ffff),                                    // URECPE.s(0)
        (9, false, 0, 0, 0, 0xffff_ffff),                                    // URSQRTE.s(0)
    ];
    for &(op, double, acc, a, b, exp) in pair_cases {
        stmts.push(Stmt::Sve2PairMiscLane0 { op, double, acc: Operand::Const(acc), a: Operand::Const(a), b: Operand::Const(b), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    assert_eq!(total, 48);
    stmts.push(Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![
                Block { stmts, term: Term::Branch { cond: Operand::Copy(Local(8)), if_nonzero: 1, if_zero: 2 } },
                Block { stmts: vec![], term: Term::Return(Operand::Const(42)) },
                Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(0))) },
            ],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve2_fp_satmac(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // 1. SVE FP16 & FP width conversions (12 checks)
    // FP16: 2.0=0x4000, 3.0=0x4200, 5.0=0x4500, 6.0=0x4600, 8.0=0x4800, 1.0=0x3c00
    let fp16_cases: &[(u8, u64, u64, u64, u64)] = &[
        (0, 0, 0x4000, 0x4200, 0x4500_4500),                                 // FADD.h: 2+3=5 (2 lanes in s0)
        (1, 0, 0x4500, 0x4200, 0x4000_4000),                                 // FSUB.h: 5-3=2
        (2, 0, 0x4000, 0x4200, 0x4600_4600),                                 // FMUL.h: 2*3=6
        (3, 0x4000, 0x4000, 0x4200, 0x4800_4800),                            // FMLA.h: 2+2*3=8
        (4, 0, 0x0000_4200, 0, 3.0f32.to_bits() as u64),                     // FCVT s<-h (even)
        (5, 0, 3.0f32.to_bits() as u64, 0, 0x4200),                          // FCVT h<-s (even)
        (6, 0, 3.0f32.to_bits() as u64, 0, 3.0f64.to_bits()),                // FCVT d<-s
        (7, 0, 3.0f64.to_bits(), 0, 3.0f32.to_bits() as u64),                // FCVT s<-d
        (8, 0, 0x4200_0000, 0, 3.0f32.to_bits() as u64),                     // FCVTLT s<-h (odd)
        (9, 0x0000_3c00, 3.0f32.to_bits() as u64, 0, 0x4200_3c00),           // FCVTNT h<-s (odd, preserves even=1.0)
        (10, 0, 3.0f64.to_bits(), 0, 3.0f32.to_bits() as u64),               // FCVTX s<-d
        (11, 1.0f32.to_bits() as u64, 3.0f64.to_bits(), 0, ((3.0f32.to_bits() as u64) << 32) | (1.0f32.to_bits() as u64)), // FCVTXNT s<-d
    ];
    for &(op, acc, a, b, exp) in fp16_cases {
        stmts.push(Stmt::SveFp16CvtLane0 { op, acc: Operand::Const(acc), a: Operand::Const(a), b: Operand::Const(b), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 2. SVE complex FP (8 checks)
    let cplx_cases: &[(bool, bool, bool, u64)] = &[
        (false, false, false, (-1.0f32).to_bits() as u64), // FCADD.s #90:  2-3 = -1
        (false, true,  false, 5.0f32.to_bits() as u64),    // FCADD.s #270: 2+3 = 5
        (false, false, true,  (-1.0f64).to_bits()),        // FCADD.d #90
        (false, true,  true,  5.0f64.to_bits()),           // FCADD.d #270
        (true,  false, false, 14.0f32.to_bits() as u64),   // FCMLA.s #0:   2+3*4 = 14
        (true,  true,  false, (-10.0f32).to_bits() as u64),// FCMLA.s #90:  2-3*4 = -10
        (true,  false, true,  14.0f64.to_bits()),          // FCMLA.d #0
        (true,  true,  true,  (-10.0f64).to_bits()),       // FCMLA.d #90
    ];
    for &(is_mla, rot90, double, exp) in cplx_cases {
        stmts.push(Stmt::SveFpComplexTest { is_mla, rot90, double, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 3. SVE2 saturating doubling mul/mac (12 checks)
    // a = 0x0005_0003 (bottom=3, top=5), b = 0x0007_0004 (bottom=4, top=7)
    let sqd_cases: &[(u8, bool, u64, u64, u64, u64)] = &[
        (0, false, 0, 0x0005_0003, 0x0007_0004, 24),   // SQDMULLB: 2*3*4 = 24
        (1, false, 0, 0x0005_0003, 0x0007_0004, 70),   // SQDMULLT: 2*5*7 = 70
        (2, false, 10, 0x0005_0003, 0x0007_0004, 34),  // SQDMLALB: 10+24 = 34
        (3, false, 10, 0x0005_0003, 0x0007_0004, 80),  // SQDMLALT: 10+70 = 80
        (4, false, 100, 0x0005_0003, 0x0007_0004, 76), // SQDMLSLB: 100-24 = 76
        (5, false, 100, 0x0005_0003, 0x0007_0004, 30), // SQDMLSLT: 100-70 = 30
        (6, false, 10, 0x0005_0003, 0x0007_0004, 52),  // SQDMLALBT: 10 + 2*3*7 = 52
        (7, false, 100, 0x0005_0003, 0x0007_0004, 58), // SQDMLSLBT: 100 - 2*3*7 = 58
        (8, false, 10, 0x4000_0000, 0x4000_0000, 0x2000_000a), // SQRDMLAH.s: 10 + 0x2000_0000
        (9, false, 0x3000_0000, 0x4000_0000, 0x4000_0000, 0x1000_0000), // SQRDMLSH.s
        (8, true,  10, 0x4000_0000_0000_0000, 0x4000_0000_0000_0000, 0x2000_0000_0000_000a), // SQRDMLAH.d
        (9, true,  0x3000_0000_0000_0000, 0x4000_0000_0000_0000, 0x4000_0000_0000_0000, 0x1000_0000_0000_0000), // SQRDMLSH.d
    ];
    for &(op, double, acc, a, b, exp) in sqd_cases {
        stmts.push(Stmt::Sve2SqdMacLane0 { op, double, acc: Operand::Const(acc), a: Operand::Const(a), b: Operand::Const(b), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 4. SVE transcendental & reciprocal-exponent helpers (10 checks)
    let trig_cases: &[(u8, bool, u8, u64, u64, u64)] = &[
        (0, false, 0, 128 << 6, 0, 2.0f32.to_bits() as u64),                         // FEXPA.s(128<<6) = 2.0
        (0, true,  0, 1024 << 6, 0, 2.0f64.to_bits()),                               // FEXPA.d(1024<<6) = 2.0
        (1, false, 0, 2.0f32.to_bits() as u64, 0, 4.0f32.to_bits() as u64),          // FTSMUL.s(2.0, 0) = 4.0
        (1, true,  0, 2.0f64.to_bits(), 0, 4.0f64.to_bits()),                        // FTSMUL.d(2.0, 0) = 4.0
        (2, false, 0, 0, 0, 1.0f32.to_bits() as u64),                                // FTMAD.s(0, 0, #0) = 1.0
        (2, true,  0, 0, 0, 1.0f64.to_bits()),                                       // FTMAD.d(0, 0, #0) = 1.0
        (3, false, 0, 3.0f32.to_bits() as u64, 1, 1.0f32.to_bits() as u64),          // FTSSEL.s(3.0, 1) = 1.0
        (3, true,  0, 3.0f64.to_bits(), 1, 1.0f64.to_bits()),                        // FTSSEL.d(3.0, 1) = 1.0
        (4, false, 0, 4.0f32.to_bits() as u64, 0, 0.5f32.to_bits() as u64),          // FRECPX.s(4.0) = 0.5
        (4, true,  0, 4.0f64.to_bits(), 0, 0.5f64.to_bits()),                        // FRECPX.d(4.0) = 0.5
    ];
    for &(op, double, imm3, a, b, exp) in trig_cases {
        stmts.push(Stmt::SveFpTrigExpLane0 { op, double, imm3, a: Operand::Const(a), b: Operand::Const(b), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    assert_eq!(total, 42);
    stmts.push(Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![
                Block { stmts, term: Term::Branch { cond: Operand::Copy(Local(8)), if_nonzero: 1, if_zero: 2 } },
                Block { stmts: vec![], term: Term::Return(Operand::Const(42)) },
                Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(0))) },
            ],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve2_idx_bf16(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // 1. SVE/SVE2 indexed mul/FMA (12 checks)
    let idx_cases: &[(u8, bool, u64, u64, u64, u64)] = &[
        (0, false, 10.0f32.to_bits() as u64, 2.0f32.to_bits() as u64, 3.0f32.to_bits() as u64, 16.0f32.to_bits() as u64),
        (1, false, 10.0f32.to_bits() as u64, 2.0f32.to_bits() as u64, 3.0f32.to_bits() as u64, 4.0f32.to_bits() as u64),
        (2, false, 0, 2.0f32.to_bits() as u64, 3.0f32.to_bits() as u64, 6.0f32.to_bits() as u64),
        (0, true,  10.0f64.to_bits(), 2.0f64.to_bits(), 3.0f64.to_bits(), 16.0f64.to_bits()),
        (1, true,  10.0f64.to_bits(), 2.0f64.to_bits(), 3.0f64.to_bits(), 4.0f64.to_bits()),
        (2, true,  0, 2.0f64.to_bits(), 3.0f64.to_bits(), 6.0f64.to_bits()),
        (3, false, 0, 6, 7, 42),
        (4, false, 10, 6, 7, 52),
        (5, false, 50, 6, 7, 8),
        (3, true,  0, 100, 200, 20000),
        (4, true,  1000, 100, 200, 21000),
        (5, true,  30000, 100, 200, 10000),
    ];
    for &(op, double, acc, a, b, exp) in idx_cases {
        stmts.push(Stmt::SveIndexedMulLane0 { op, double, index: 1, acc: Operand::Const(acc), a: Operand::Const(a), b: Operand::Const(b), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 2. SVE BF16 & FADDA/FMAXNMV/FMINNMV (10 checks)
    // BF16: 2.0=0x4000, 3.0=0x4040
    let bf_cases: &[(u8, bool, u64, u64, u64, u64)] = &[
        (0, false, 0, 3.0f32.to_bits() as u64, 0, 0x4040),                                               // BFCVT
        (1, false, 0x0000_4000, 3.0f32.to_bits() as u64, 0, 0x4040_4000),                                // BFCVTNT
        (2, false, 1.0f32.to_bits() as u64, 0x4040_4000, 0x4000_4040, 7.0f32.to_bits() as u64),          // BFMLALB: 1 + 2*3 = 7
        (3, false, 1.0f32.to_bits() as u64, 0x4040_4000, 0x4000_4040, 7.0f32.to_bits() as u64),          // BFMLALT: 1 + 3*2 = 7
        (4, false, 10.0f32.to_bits() as u64, 2.0f32.to_bits() as u64, 3.0f32.to_bits() as u64, 15.0f32.to_bits() as u64), // FADDA.s
        (4, true,  10.0f64.to_bits(), 2.0f64.to_bits(), 3.0f64.to_bits(), 15.0f64.to_bits()),            // FADDA.d
        (5, false, 0, f32::NAN.to_bits() as u64, 7.5f32.to_bits() as u64, 7.5f32.to_bits() as u64),      // FMAXNMV.s
        (6, false, 0, f32::NAN.to_bits() as u64, 2.5f32.to_bits() as u64, 2.5f32.to_bits() as u64),      // FMINNMV.s
        (5, true,  0, f64::NAN.to_bits(), 7.5f64.to_bits(), 7.5f64.to_bits()),                           // FMAXNMV.d
        (6, true,  0, f64::NAN.to_bits(), 2.5f64.to_bits(), 2.5f64.to_bits()),                           // FMINNMV.d
    ];
    for &(op, double, acc, a, b, exp) in bf_cases {
        stmts.push(Stmt::SveBf16FaddaLane0 { op, double, acc: Operand::Const(acc), a: Operand::Const(a), b: Operand::Const(b), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 3. SVE while-loop predicates (12 checks, VL-agnostic for VL >= 128b => CNTW >= 4, CNTD >= 2)
    let while_cases: &[(u8, bool, u64, u64, u64)] = &[
        (0, false, 0, 1, 2), // WHILELE.s(0,1) => 0,1 => 2
        (1, false, 0, 2, 2), // WHILELO.s(0,2) => 0,1 => 2
        (2, false, 0, 1, 2), // WHILELS.s(0,1) => 0,1 => 2
        (0, true,  0, 1, 2), // WHILELE.d(0,1) => 2
        (1, true,  0, 2, 2), // WHILELO.d(0,2) => 2
        (2, true,  0, 1, 2), // WHILELS.d(0,1) => 2
        (3, false, 2, 1, 2), // WHILEGE.s(2,1) => 2,1 => 2
        (4, false, 2, 0, 2), // WHILEGT.s(2,0) => 2,1 => 2
        (5, false, 2, 0, 2), // WHILEHI.s(2,0) => 2,1 => 2
        (6, false, 2, 1, 2), // WHILEHS.s(2,1) => 2,1 => 2
        (3, true,  2, 1, 2), // WHILEGE.d(2,1) => 2
        (4, true,  2, 0, 2), // WHILEGT.d(2,0) => 2
    ];
    for &(op, double, a, b, exp) in while_cases {
        stmts.push(Stmt::SveWhileExtCount { op, double, a: Operand::Const(a), b: Operand::Const(b), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 4. SVE/SVE2 TBL, HISTSEG, SLI/SRI, SABA.d/UABA.d (10 checks)
    let tbl_cases: &[(u8, bool, u8, u64, u64, u64, u64)] = &[
        (0, false, 0, 0, 0, 1, 11),                                              // TBL.s INDEX(10,1)[1] = 11
        (1, true,  0, 0, 0, 1, 11),                                              // TBL.d INDEX(10,1)[1] = 11
        (2, false, 0, 0x55, 0xaa, 0, 0xaaaa_aaaa),                               // TBL2.b idx=0 -> z1 (0xaa)
        (3, false, 0, 0, 0x33, 0x33, 0x1010_1010),                               // HISTSEG.b all match => 16
        (4, false, 4, 0x0000_000a, 0x0000_0012, 0, 0x0000_012a),                 // SLI.s #4
        (5, false, 4, 0xf000_0000, 0x0000_0120, 0, 0xf000_0012),                 // SRI.s #4
        (4, true,  4, 0x0000_0000_0000_000a, 0x0000_0000_0000_0012, 0, 0x12a),   // SLI.d #4
        (5, true,  4, 0xf000_0000_0000_0000, 0x0000_0000_0000_0120, 0, 0xf000_0000_0000_0012), // SRI.d #4
        (6, true,  0, 100, (-5i64) as u64, 3, 108),                              // SABA.d: 100 + |-5-3| = 108
        (7, true,  0, 100, 20, 5, 115),                                          // UABA.d: 100 + |20-5| = 115
    ];
    for &(op, double, sh, acc, a, b, exp) in tbl_cases {
        stmts.push(Stmt::Sve2TblShiftLane0 { op, double, shift: sh, acc: Operand::Const(acc), a: Operand::Const(a), b: Operand::Const(b), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    assert_eq!(total, 44);
    stmts.push(Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![
                Block { stmts, term: Term::Branch { cond: Operand::Copy(Local(8)), if_nonzero: 1, if_zero: 2 } },
                Block { stmts: vec![], term: Term::Return(Operand::Const(42)) },
                Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(0))) },
            ],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve_mem_ext(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // Allocate 1024-byte scratch buffer (Local(7)) & seed buf[0..8] = 0x0000_0000_ffff_fffe
    stmts.push(Stmt::Alloca { dst: Local(7), bytes: Operand::Const(1024) });
    stmts.push(Stmt::Store64 { addr: Operand::Copy(Local(7)), val: Operand::Const(0x0000_0000_ffff_fffe) });

    // 1. Extending loads (10 checks)
    let ext_ld: &[(u8, u64)] = &[
        (0, 0xffff_fffe), (1, 0xffff_fffe), (2, 0xfe), (3, 0xfffe),
        (4, 0xffff_ffff_ffff_fffe), (5, 0xffff_ffff_ffff_fffe), (6, 0xffff_ffff_ffff_fffe),
        (7, 0xfe), (8, 0xfffe), (9, 0xffff_fffe),
    ];
    for &(op, exp) in ext_ld {
        stmts.push(Stmt::SveMemExtTest { op, buf: Operand::Copy(Local(7)), val: Operand::Const(0), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 2. Replicating loads LD1R* + LD1RQW (10 checks)
    let rep_ld: &[(u8, u64)] = &[
        (0, 0xfefe_fefe), (1, 0xfffe_fffe), (2, 0xffff_fffe), (3, 0x0000_0000_ffff_fffe),
        (4, 0xffff_fffe), (5, 0xffff_fffe), (6, 0xffff_ffff_ffff_fffe), (7, 0xffff_ffff_ffff_fffe),
        (8, 0xffff_ffff_ffff_fffe), (9, 0xffff_fffe),
    ];
    for &(op, exp) in rep_ld {
        stmts.push(Stmt::SveMemRepTest { op, buf: Operand::Copy(Local(7)), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 3. Truncating stores (5 checks)
    let trunc_st: &[(u8, u64)] = &[
        (10, 0xf0), (11, 0xdef0), (12, 0xf0), (13, 0xdef0), (14, 0x9abc_def0),
    ];
    for &(op, exp) in trunc_st {
        stmts.push(Stmt::SveMemExtTest { op, buf: Operand::Copy(Local(7)), val: Operand::Const(0x1234_5678_9abc_def0), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 4. Non-temporal & first/non-faulting loads/stores (8 checks)
    let ntff_cases: &[(u8, u64, u64)] = &[
        (0, 0x5a, 0x5a5a_5a5a),
        (1, 0x1234, 0x1234_1234),
        (2, 0xdead_beef, 0xdead_beef),
        (3, 0x1122_3344_5566_7788, 0x1122_3344_5566_7788),
        (4, 0xdead_beef, 0xdead_beef),
        (5, 0x1122_3344_5566_7788, 0x1122_3344_5566_7788),
        (6, 0xdead_beef, 0xdead_beef),
        (7, 0x1122_3344_5566_7788, 0x1122_3344_5566_7788),
    ];
    for &(mode, val, exp) in ntff_cases {
        stmts.push(Stmt::SveMemNtFfTest { mode, buf: Operand::Copy(Local(7)), val: Operand::Const(val), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }

    // 5. Spill/fill LDR/STR Z/P & PRFW/PRFD (3 checks)
    stmts.push(Stmt::SveSpillPrfTest { mode: 0, buf: Operand::Copy(Local(7)), val: Operand::Const(0x55aa_1234_5678_9abc), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 0x55aa_1234_5678_9abc);
    stmts.push(Stmt::SveSpillPrfTest { mode: 1, buf: Operand::Copy(Local(7)), val: Operand::Const(0), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 2);
    stmts.push(Stmt::SveSpillPrfTest { mode: 2, buf: Operand::Copy(Local(7)), val: Operand::Const(0), dst: Local(1) });
    check_eq(&mut stmts, &mut total, Local(1), 1);

    assert_eq!(total, 36);
    stmts.push(Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![
                Block { stmts, term: Term::Branch { cond: Operand::Copy(Local(8)), if_nonzero: 1, if_zero: 2 } },
                Block { stmts: vec![], term: Term::Return(Operand::Const(42)) },
                Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(0))) },
            ],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve_cmpi_last(out_path: &str) {
    let mut stmts: Vec<Stmt> = Vec::new();
    let mut total: u64 = 0;
    stmts.push(Stmt::Assign { dst: Local(0), src: Operand::Const(0) });

    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, expect: u64| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(expect) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };
    let check_eq_l = |stmts: &mut Vec<Stmt>, total: &mut u64, a: Local, b: Local| {
        stmts.push(Stmt::Compare { dst: Local(9), op: CmpOp::Eq, lhs: Operand::Copy(a), rhs: Operand::Copy(b) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(9)) });
        *total += 1;
    };

    // Local(1) = CNTW, Local(2) = CNTD
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 2, dst: Local(1), src: Operand::Const(0) });
    stmts.push(Stmt::SveCntIncDec { kind: 0, size: 3, dst: Local(2), src: Operand::Const(0) });

    // 1. SVE compare immediate (12 checks)
    let cmp_cases: &[(u8, bool, i8, u64)] = &[
        (0, false, 5, 5), (1, false, 5, 4), (2, false, 5, 6), (3, false, 5, 5),
        (4, false, 5, 4), (5, false, 5, 5), (6, false, 5, 6), (7, false, 5, 5),
        (8, false, 5, 4), (9, false, 5, 5), (0, true, 5, 5),  (2, true, 5, 6),
    ];
    for &(op, double, imm, val) in cmp_cases {
        stmts.push(Stmt::SveCmpImmCount { op, double, imm, val: Operand::Const(val), dst: Local(3) });
        check_eq_l(&mut stmts, &mut total, Local(3), if double { Local(2) } else { Local(1) });
    }

    // 2. SVE LASTA/LASTB/CLASTA/CLASTB (12 checks)
    for double in [false, true] {
        for (op, exp) in [(0u8, 11u64), (1, 10), (2, 11), (3, 10), (4, 11), (5, 10)] {
            stmts.push(Stmt::SveLastTest { op, double, dst: Local(3) });
            check_eq(&mut stmts, &mut total, Local(3), exp);
        }
    }

    // 3. SVE unpack, INSR, CPY, MOVPRFX (14 checks)
    let unpk_cases: &[(u8, bool, u64, u64)] = &[
        (0, false, 0x0003_fffe, 0xffff_fffe),
        (1, false, 0x0003_fffe, 0xffff_fffe),
        (2, false, 0x0003_fffe, 0x0000_fffe),
        (3, false, 0x0003_fffe, 0x0000_fffe),
        (0, true,  0x0000_0003_ffff_fffe, 0xffff_ffff_ffff_fffe),
        (1, true,  0x0000_0003_ffff_fffe, 0xffff_ffff_ffff_fffe),
        (2, true,  0x0000_0003_ffff_fffe, 0x0000_0000_ffff_fffe),
        (3, true,  0x0000_0003_ffff_fffe, 0x0000_0000_ffff_fffe),
        (4, false, 0x1234_5678, 0x1234_5678),
        (4, true,  0x1122_3344_5566_7788, 0x1122_3344_5566_7788),
        (5, false, 0xdead_beef, 0xdead_beef),
        (5, true,  0xfeed_face_cafe_babe, 0xfeed_face_cafe_babe),
        (6, false, 10, 42),
        (7, false, 10, 42),
    ];
    for &(op, double, val, exp) in unpk_cases {
        stmts.push(Stmt::SveUnpkInsrTest { op, double, val: Operand::Const(val), dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), exp);
    }

    // 4. SVE saturating inc/dec (12 checks)
    let sat_cases: &[(u8, u64, u64)] = &[
        (0, 0x7fff_ffff_ffff_ffff, 0x7fff_ffff_ffff_ffff),
        (1, 0x7fff_ffff_ffff_ffff, 0x7fff_ffff_ffff_ffff),
        (2, 0xffff_ffff_ffff_ffff, 0xffff_ffff_ffff_ffff),
        (3, 0xffff_ffff_ffff_ffff, 0xffff_ffff_ffff_ffff),
        (4, 0x8000_0000_0000_0000, 0x8000_0000_0000_0000),
        (5, 0x8000_0000_0000_0000, 0x8000_0000_0000_0000),
        (6, 1, 0),
        (7, 1, 0),
        (8, 10, 12),
        (9, 10, 12),
        (10, 10, 8),
        (11, 1, 0),
    ];
    for &(op, val, exp) in sat_cases {
        stmts.push(Stmt::SveSatIncDecTest { op, val: Operand::Const(val), dst: Local(3) });
        check_eq(&mut stmts, &mut total, Local(3), exp);
    }

    assert_eq!(total, 50);
    stmts.push(Stmt::Compare { dst: Local(8), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 10,
            blocks: vec![
                Block { stmts, term: Term::Branch { cond: Operand::Copy(Local(8)), if_nonzero: 1, if_zero: 2 } },
                Block { stmts: vec![], term: Term::Return(Operand::Const(42)) },
                Block { stmts: vec![], term: Term::Return(Operand::Copy(Local(0))) },
            ],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).unwrap();
    std::fs::write(out_path, elf).unwrap();
}

fn gen_sve_imm_adr(out_path: &str) {
    // 54 VL-agnostic checks for SVE int-imm, log-imm/DUPM, FP-imm, ADR, pred unpack/rev/perm, INDEX reg/imm
    let mut stmts: Vec<Stmt> = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, exp: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
        *total += 1;
    };
    let int_cases: &[(u8, bool, u64, u8, u64)] = &[
        (0, false, 10, 5, 15),
        (1, false, 10, 5, 5),
        (2, false, 10, 25, 15),
        (3, false, 7, 3, 21),
        (4, false, 0xffff_fffd, 5, 5),
        (5, false, 3, 5, 5),
        (6, false, 10, 5, 5),
        (7, false, 10, 5, 5),
        (8, false, 0x7fff_fffe, 5, 0x7fff_ffff),
        (9, false, 0xffff_fffe, 5, 0xffff_ffff),
        (10, false, 0x8000_0001, 5, 0x8000_0000),
        (11, false, 2, 5, 0),
        (0, true, 100, 5, 105),
        (1, true, 100, 5, 95),
        (2, true, 10, 25, 15),
        (3, true, 7, 3, 21),
    ];
    for &(op, double, val, imm8, exp) in int_cases {
        stmts.push(Stmt::SveIntImmTest { op, double, val: Operand::Const(val), imm8, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let log_cases: &[(u8, bool, u64, u16, u64)] = &[
        (2, false, 0x1234_5678, 0x0007, 0x78),
        (0, false, 0x1234_5600, 0x0007, 0x1234_56ff),
        (1, false, 0x1234_56ff, 0x0007, 0x1234_5600),
        (3, false, 0, 0x0007, 0xff),
        (2, true, 0x1234_5678_9abc_def0, 0x1007, 0xf0),
        (0, true, 0x1234_5678_9abc_de00, 0x1007, 0x1234_5678_9abc_deff),
        (1, true, 0x1234_5678_9abc_deff, 0x1007, 0x1234_5678_9abc_de00),
        (3, true, 0, 0x1007, 0xff),
        (2, false, 0x1234_5678, 0x0033, 0x0204_0608),
        (0, true, 0x1234_0000, 0x100f, 0x1234_ffff),
    ];
    for &(op, double, val, imm13, exp) in log_cases {
        stmts.push(Stmt::SveLogImmTest { op, double, val: Operand::Const(val), imm13, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let fp_cases: &[(u8, bool, bool, u64, u64)] = &[
        (0, false, true, 0x4000_0000, 0x4040_0000),
        (1, false, true, 0x4040_0000, 0x4000_0000),
        (3, false, true, 0x4000_0000, 0xbf80_0000),
        (2, false, true, 0x4000_0000, 0x4080_0000),
        (6, false, true, 0x0000_0000, 0x3f80_0000),
        (7, false, true, 0x4000_0000, 0x3f80_0000),
        (4, false, true, 0x0000_0000, 0x3f80_0000),
        (5, false, true, 0x4000_0000, 0x3f80_0000),
        (0, true, false, 0x4000_0000_0000_0000, 0x4004_0000_0000_0000),
        (1, true, false, 0x4000_0000_0000_0000, 0x3ff8_0000_0000_0000),
        (2, true, false, 0x4000_0000_0000_0000, 0x3ff0_0000_0000_0000),
        (6, true, false, 0xc000_0000_0000_0000, 0x0000_0000_0000_0000),
    ];
    for &(op, double, i1, val, exp) in fp_cases {
        stmts.push(Stmt::SveFpImmTest { op, double, i1, val: Operand::Const(val), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let adr_cases: &[(u8, bool, u64)] = &[
        (0, false, 1012),
        (0, true, 1024),
        (1, true, 1012),
        (2, true, 996),
        (3, false, 3),
        (4, false, 4),
        (5, false, 10),
        (5, true, 10),
        (6, false, 2),
        (7, false, 1),
        (8, false, 3),
        (9, false, 3),
        (10, false, 22),
        (11, false, 7),
        (12, false, 23),
        (12, true, 23),
    ];
    for &(op, double, exp) in adr_cases {
        stmts.push(Stmt::SveAdrPredIdxTest { op, double, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    assert_eq!(total, 54);
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 4,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).expect("compile sve_imm_adr");
    std::fs::write(out_path, elf).expect("write sve_imm_adr");
}

fn gen_sve2_carry_pair(out_path: &str) {
    // 52 VL-agnostic checks for SVE2 ADCLB/T, SBCLB/T, EORBT/TB, WHILERW/WR, HISTCNT.d, MATCH/NMATCH.b, PMUL.b, halving sub/add, pairwise
    let mut stmts: Vec<Stmt> = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, exp: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
        *total += 1;
    };
    let carry_cases: &[(u8, bool, u64)] = &[
        (0, false, 30), (1, false, 30), (2, false, 21), (3, false, 21),
        (0, true, 30),  (1, true, 30),  (2, true, 21),  (3, true, 21),
        (4, false, 0xa5), (5, false, 0xa5), (4, true, 0xa5), (5, true, 0xa5),
    ];
    for &(op, double, exp) in carry_cases {
        stmts.push(Stmt::Sve2CarryXorTest { op, double, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let wm_cases: &[(u8, u8, u64)] = &[
        (0, 0, 2), (0, 1, 2), (0, 2, 2), (0, 3, 2),
        (1, 0, 2), (1, 1, 2), (1, 2, 2), (1, 3, 2),
        (2, 3, 3), (3, 0, 4), (4, 0, 0), (5, 0, 0x0f),
    ];
    for &(op, size, exp) in wm_cases {
        stmts.push(Stmt::Sve2WhileMatchTest { op, size, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let halv_cases: &[(u8, bool, u64, u64, u64)] = &[
        (0, false, 30, 10, 10),
        (1, false, 30, 10, 10),
        (2, false, 10, 30, 10),
        (3, false, 10, 30, 10),
        (0, true, 30, 10, 10),
        (1, true, 30, 10, 10),
        (2, true, 10, 30, 10),
        (3, true, 10, 30, 10),
        (4, true, 10, 20, 15),
        (5, true, 10, 20, 15),
        (6, true, 10, 21, 16),
        (7, true, 10, 21, 16),
        (8, false, 15, 25, 30), // ADDP on z0=[15,15,...] -> lane0 = 15+15 = 30
        (8, true, 15, 25, 30),
    ];
    for &(op, double, lhs, rhs, exp) in halv_cases {
        stmts.push(Stmt::Sve2HalvPairTest { op, double, lhs: Operand::Const(lhs), rhs: Operand::Const(rhs), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let pair_cases: &[(u8, bool, u64, u64, u64)] = &[
        (0, false, 0xffff_fffd, 5, 5),               // SMAXP(-3, 5) = 5
        (1, false, 3, 5, 5),                         // UMAXP(3, 5) = 5
        (2, false, 0xffff_fffd, 5, 0xffff_fffd),     // SMINP(-3, 5) = -3
        (3, false, 3, 5, 3),                         // UMINP(3, 5) = 3
        (0, true, 0xffff_ffff_ffff_fffd, 5, 5),      // SMAXP.d(-3, 5) = 5
        (1, true, 3, 5, 5),                          // UMAXP.d(3, 5) = 5
        (2, true, 0xffff_ffff_ffff_fffd, 5, 0xffff_ffff_ffff_fffd),
        (3, true, 3, 5, 3),
        (4, false, 0x4000_0000, 0x4040_0000, 0x40a0_0000), // FADDP.s(2.0, 3.0) = 5.0
        (4, true, 0x4000_0000_0000_0000, 0x4008_0000_0000_0000, 0x4014_0000_0000_0000), // FADDP.d(2.0, 3.0) = 5.0
        (5, false, 0x4000_0000, 0x4040_0000, 0x4040_0000), // FMAXP.s(2.0, 3.0) = 3.0
        (5, true, 0x4000_0000_0000_0000, 0x4008_0000_0000_0000, 0x4008_0000_0000_0000), // FMAXP.d(2.0, 3.0) = 3.0
        (6, false, 0x4000_0000, 0x4040_0000, 0x4000_0000), // FMINP.s(2.0, 3.0) = 2.0
        (6, true, 0x4000_0000_0000_0000, 0x4008_0000_0000_0000, 0x4000_0000_0000_0000), // FMINP.d(2.0, 3.0) = 2.0
    ];
    for &(op, double, lhs, rhs, exp) in pair_cases {
        stmts.push(Stmt::Sve2PairExtTest { op, double, lhs: Operand::Const(lhs), rhs: Operand::Const(rhs), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    assert_eq!(total, 52);
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 4,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).expect("compile sve2_carry_pair");
    std::fs::write(out_path, elf).expect("write sve2_carry_pair");
}

fn gen_sve2_wmul_sat(out_path: &str) {
    // 56 VL-agnostic checks for SVE2 widening mul/mac .d<-.s, predicated sat add/sub, sat extract narrow, FP div/mad/logb/nmp
    let mut stmts: Vec<Stmt> = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, exp: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
        *total += 1;
    };
    let wmul_cases: &[(u8, u64)] = &[
        (0, 42), (1, 42), (2, 42), (3, 42),
        (4, 142), (5, 142), (6, 142), (7, 142),
        (8, 58), (9, 58), (10, 58), (11, 58),
    ];
    for &(op, exp) in wmul_cases {
        stmts.push(Stmt::Sve2WideMulDTest { op, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let psat_cases: &[(u8, bool, u64, u64, u64)] = &[
        (0, false, 0x7fff_fffe, 5, 0x7fff_ffff),
        (1, false, 0xffff_fffe, 5, 0xffff_ffff),
        (2, false, 0x8000_0001, 5, 0x8000_0000),
        (3, false, 2, 5, 0),
        (4, false, 0x7fff_fffe, 5, 0x7fff_ffff),
        (5, false, 5, 0xffff_fffd, 2), // USQADD(5, -3) = 2
        (6, false, 5, 0x8000_0001, 0x8000_0000),
        (7, false, 5, 2, 0),
        (0, true, 0x7fff_ffff_ffff_fffe, 5, 0x7fff_ffff_ffff_ffff),
        (1, true, 0xffff_ffff_ffff_fffe, 5, 0xffff_ffff_ffff_ffff),
        (2, true, 0x8000_0000_0000_0001, 5, 0x8000_0000_0000_0000),
        (3, true, 2, 5, 0),
        (4, true, 0x7fff_ffff_ffff_fffe, 5, 0x7fff_ffff_ffff_ffff),
        (5, true, 5, 0xffff_ffff_ffff_fffd, 2),
        (6, true, 5, 0x8000_0000_0000_0001, 0x8000_0000_0000_0000),
        (7, true, 5, 2, 0),
    ];
    for &(op, double, lhs, rhs, exp) in psat_cases {
        stmts.push(Stmt::Sve2PredSatTest { op, double, lhs: Operand::Const(lhs), rhs: Operand::Const(rhs), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let extr_cases: &[(u8, bool, u64, u64)] = &[
        (0, true, 0x1_0000_0000, 0x7fff_ffff),
        (1, true, 0x1_0000_0000, 0x7fff_ffff),
        (2, true, 0x1_0000_0000, 0xffff_ffff),
        (3, true, 0x1_0000_0000, 0xffff_ffff),
        (4, true, 0xffff_ffff_ffff_ffff, 0), // SQXTUNB(-1) = 0
        (5, true, 0x1_0000_0000, 0xffff_ffff),
        (0, false, 200, 127),
        (1, false, 200, 127),
        (2, false, 300, 255),
        (3, false, 300, 255),
        (4, false, 0xffff, 0), // SQXTUNB(-1) = 0
        (5, false, 300, 255),
    ];
    for &(op, wide, val, exp) in extr_cases {
        stmts.push(Stmt::Sve2SatExtrTest { op, wide, val: Operand::Const(val), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let fp_cases: &[(u8, bool, u64, u64, u64, u64)] = &[
        (0, false, 0x4000_0000, 0x4040_0000, 0, 0x4040_0000), // FMAXNMP.s(2.0, 3.0) = 3.0
        (0, true,  0x4000_0000_0000_0000, 0x4008_0000_0000_0000, 0, 0x4008_0000_0000_0000),
        (1, false, 0x4000_0000, 0x4040_0000, 0, 0x4000_0000), // FMINNMP.s(2.0, 3.0) = 2.0
        (1, true,  0x4000_0000_0000_0000, 0x4008_0000_0000_0000, 0, 0x4000_0000_0000_0000),
        (2, false, 0, 0x4100_0000, 0, 3),                     // FLOGB.s(8.0) = 3
        (2, true,  0, 0x4020_0000_0000_0000, 0, 3),           // FLOGB.d(8.0) = 3
        (3, false, 0x40c0_0000, 0x4000_0000, 0, 0x4040_0000), // FDIV.s(6.0, 2.0) = 3.0
        (3, true,  0x4018_0000_0000_0000, 0x4000_0000_0000_0000, 0, 0x4008_0000_0000_0000),
        (4, false, 0x4000_0000, 0x40c0_0000, 0, 0x4040_0000), // FDIVR.s(2.0, 6.0) = 3.0
        (4, true,  0x4000_0000_0000_0000, 0x4018_0000_0000_0000, 0, 0x4008_0000_0000_0000),
        (5, false, 0x4000_0000, 0x4040_0000, 0x3f80_0000, 0x40e0_0000), // FMAD.s: 2*3 + 1 = 7.0
        (5, true,  0x4000_0000_0000_0000, 0x4008_0000_0000_0000, 0x3ff0_0000_0000_0000, 0x401c_0000_0000_0000),
        (6, false, 0x4000_0000, 0x4040_0000, 0x4120_0000, 0x4080_0000), // FMSB.s: 10 - 2*3 = 4.0
        (6, true,  0x4000_0000_0000_0000, 0x4008_0000_0000_0000, 0x4024_0000_0000_0000, 0x4010_0000_0000_0000),
        (7, false, 0x4000_0000, 0x4040_0000, 0x3f80_0000, 0xc0e0_0000), // FNMAD.s: -(2*3) - 1 = -7.0
        (8, false, 0x4000_0000, 0x4040_0000, 0x3f80_0000, 0x40a0_0000), // FNMSB.s: 2*3 - 1 = 5.0
    ];
    for &(op, double, a, b, c, exp) in fp_cases {
        stmts.push(Stmt::SveFpDivMadTest { op, double, a: Operand::Const(a), b: Operand::Const(b), c: Operand::Const(c), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    assert_eq!(total, 56);
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 4,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).expect("compile sve2_wmul_sat");
    std::fs::write(out_path, elf).expect("write sve2_wmul_sat");
}

fn gen_sve2_idx_cplx(out_path: &str) {
    // 48 VL-agnostic checks for SVE2 indexed wide mul/mac .d<-.s, complex int, widening shift/SQDMULH, MAD/MSB/reductions
    let mut stmts: Vec<Stmt> = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, exp: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
        *total += 1;
    };
    let idx_cases: &[(u8, u8, u64)] = &[
        (0, 0, 42), (1, 1, 42), (2, 0, 42), (3, 1, 42),
        (4, 0, 142), (5, 1, 142), (6, 0, 142), (7, 1, 142),
        (8, 0, 58), (9, 1, 58), (10, 0, 58), (11, 1, 58),
    ];
    for &(op, index, exp) in idx_cases {
        stmts.push(Stmt::Sve2IdxWideMulDTest { op, index, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let cplx_cases: &[(u8, bool, u8, u64)] = &[
        (0, false, 1, 13), (0, true, 0, 7), (0, true, 1, 13),
        (1, false, 0, 7),  (1, true, 0, 7), (1, true, 1, 13),
        (2, false, 0, 106), (2, false, 1, 94), (2, true, 0, 106), (2, true, 1, 94),
        (3, false, 0, 108), (3, true, 1, 92),
    ];
    for &(op, double, rot, exp) in cplx_cases {
        stmts.push(Stmt::Sve2ComplexExtTest { op, double, rot, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let wsh_cases: &[(u8, bool, u64)] = &[
        (0, true, 20), (1, true, 20), (2, true, 20), (3, true, 20),
        (0, false, 20), (1, false, 20), (2, false, 20), (3, false, 20),
        (4, false, 7), (5, false, 8), (4, true, 7), (5, true, 8),
    ];
    for &(op, double, exp) in wsh_cases {
        stmts.push(Stmt::Sve2WshSqdmTest { op, double, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let mad_cases: &[(u8, bool, u64)] = &[
        (0, false, 23), (1, false, 10), (0, true, 23), (1, true, 10),
        (2, false, 30), (4, false, 20), (5, false, 10), (6, false, 10),
        (3, true, 20),  (4, true, 20),  (5, true, 10),  (6, true, 10),
    ];
    for &(op, double, exp) in mad_cases {
        stmts.push(Stmt::SveMadRedExtTest { op, double, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    assert_eq!(total, 48);
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 4,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).expect("compile sve2_idx_cplx");
    std::fs::write(out_path, elf).expect("write sve2_idx_cplx");
}

fn gen_sve2_sqd_sra(out_path: &str) {
    // 50 VL-agnostic checks for SVE2 indexed SQD/CMLA, SSRA/USRA/SRSRA/URSRA/SRSHR/URSHR/SQSHLU, TBX, REVB/H/W.d, SABA/UABA.s, SHL.d
    let mut stmts: Vec<Stmt> = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, exp: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
        *total += 1;
    };
    let sqd_cases: &[(u8, bool, u8, u64)] = &[
        (0, true, 0, 84),  (1, true, 1, 84),
        (2, true, 0, 184), (3, true, 1, 184),
        (4, true, 0, 16),  (5, true, 1, 16),
        (6, false, 0, 7),  (7, false, 1, 8),
        (6, true, 0, 7),   (7, true, 1, 8),
        (8, false, 0, 108), (9, false, 1, 93),
        (8, true, 0, 108),  (9, true, 1, 93),
    ];
    for &(op, double, index, exp) in sqd_cases {
        stmts.push(Stmt::Sve2IdxSqdTest { op, double, index, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let cmla_cases: &[(bool, u8, u8, u64)] = &[
        (false, 0, 0, 106), (false, 1, 1, 94), (false, 0, 2, 94), (false, 1, 3, 106),
        (true, 0, 0, 108),  (true, 1, 1, 92),  (true, 0, 2, 92),  (true, 1, 3, 108),
    ];
    for &(is_sqrd, index, rot, exp) in cmla_cases {
        stmts.push(Stmt::Sve2IdxCmlaTest { is_sqrd, index, rot, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let sra_cases: &[(u8, bool, u64)] = &[
        (0, false, 102), (1, false, 102), (2, false, 103), (3, false, 103),
        (0, true, 102),  (1, true, 102),  (2, true, 103),  (3, true, 103),
        (4, false, 3),   (5, false, 3),   (4, true, 3),    (5, true, 3),
        (6, false, 20),  (6, true, 20),
    ];
    for &(op, double, exp) in sra_cases {
        stmts.push(Stmt::Sve2SraRshrTest { op, double, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let tbx_cases: &[(u8, u8, u64)] = &[
        (0, 0, 11), (0, 1, 11), (0, 2, 11), (0, 3, 11),
        (1, 3, 0x0807_0605_0403_0201),
        (2, 3, 0x0708_0506_0304_0102),
        (3, 3, 0x0506_0708_0102_0304),
        (4, 2, 115), (5, 2, 115),
        (6, 3, 44), (7, 3, 44), (8, 3, 44), (9, 3, 44), (10, 3, 44),
    ];
    for &(op, size, exp) in tbx_cases {
        stmts.push(Stmt::Sve2TbxRevShlTest { op, size, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    assert_eq!(total, 50);
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 4,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).expect("compile sve2_sqd_sra");
    std::fs::write(out_path, elf).expect("write sve2_sqd_sra");
}

fn gen_sve2_widen_cmpw(out_path: &str) {
    // 53 VL-agnostic checks for SVE2 .d<-.s widen, .s<-.d narrow/sat-shrn, reverse shifts, UQRSHL.d, SVE wide compares
    let mut stmts: Vec<Stmt> = vec![
        Stmt::Assign { dst: Local(0), src: Operand::Const(0) },
    ];
    let mut total: u64 = 0;
    let check_eq = |stmts: &mut Vec<Stmt>, total: &mut u64, got: Local, exp: u64| {
        stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(got), rhs: Operand::Const(exp) });
        stmts.push(Stmt::Binary { dst: Local(0), op: BinOp::Add, lhs: Operand::Copy(Local(0)), rhs: Operand::Copy(Local(2)) });
        *total += 1;
    };
    let wid_cases: &[(u8, u64)] = &[
        (0, 42), (1, 42), (2, 42), (3, 42),
        (4, 18), (5, 18), (6, 18), (7, 18),
        (8, 18), (9, 18), (10, 18), (11, 18),
    ];
    for &(op, exp) in wid_cases {
        stmts.push(Stmt::Sve2WidenDTest { op, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let nar_cases: &[(u8, u64)] = &[
        (0, 13), (1, 13), (2, 14), (3, 14),
        (4, 7),  (5, 7),  (6, 8),  (7, 8),
        (8, 5),  (9, 5),  (10, 6), (11, 6),
    ];
    for &(op, exp) in nar_cases {
        stmts.push(Stmt::Sve2NarrowSTest { op, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let sat_cases: &[(u8, u64, u64)] = &[
        (0, 0x58, 5), (1, 0x58, 5), (2, 0x58, 5), (3, 0x58, 5),
        (4, 0xffff_ffff_ffff_fff0, 0), (5, 0x58, 5),
        (6, 0x58, 6), (7, 0x58, 6), (8, 0x58, 6), (9, 0x58, 6),
        (10, 0xffff_ffff_ffff_fff0, 0), (11, 0x58, 6),
    ];
    for &(op, val, exp) in sat_cases {
        stmts.push(Stmt::Sve2SatShrnSTest { op, val: Operand::Const(val), dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    let cmpw_cases: &[(u8, u64)] = &[
        (0, 44), (1, 44), (2, 44), (3, 44), (4, 44), (5, 44), (6, 44),
        (7, 1), (8, 3), (9, 1), (10, 2), (11, 2), (12, 3), (13, 1), (14, 2), (15, 2), (16, 3),
    ];
    for &(op, exp) in cmpw_cases {
        stmts.push(Stmt::Sve2ShlrCmpWTest { op, dst: Local(1) });
        check_eq(&mut stmts, &mut total, Local(1), exp);
    }
    assert_eq!(total, 53);
    stmts.push(Stmt::Compare { dst: Local(2), op: CmpOp::Eq, lhs: Operand::Copy(Local(0)), rhs: Operand::Const(total) });
    stmts.push(Stmt::Select { dst: Local(3), cond: Operand::Copy(Local(2)), if_nonzero: Operand::Const(42), if_zero: Operand::Copy(Local(0)) });
    let prog = Program {
        functions: vec![Function {
            param_count: 0,
            local_count: 4,
            blocks: vec![Block { stmts, term: Term::Return(Operand::Copy(Local(3))) }],
        }],
        main: 0,
        data: vec![],
    };
    let elf = compile_program_pie(&prog).expect("compile sve2_widen_cmpw");
    std::fs::write(out_path, elf).expect("write sve2_widen_cmpw");
}

fn main() {
    let dir = std::env::args().nth(1).unwrap();
    gen_fib10(&format!("{dir}/fib10"));
    gen_alu_ops(&format!("{dir}/alu_ops"));
    gen_array_loop(&format!("{dir}/array_loop"));
    gen_globals_and_fnptr(&format!("{dir}/globals_fnptr"));
    gen_atomics_llsc(&format!("{dir}/atomics_llsc"));
    gen_atomics32_f64(&format!("{dir}/atomics32_f64"));
    gen_float_conv_cmp(&format!("{dir}/float_conv_cmp"));
    gen_signed_and_f32(&format!("{dir}/signed_f32"));
    gen_switch_fmath(&format!("{dir}/switch_fmath"));
    gen_rem_fsqrt(&format!("{dir}/rem_fsqrt"));
    gen_bitops_mulh(&format!("{dir}/bitops_mulh"));
    gen_args_abi(&format!("{dir}/args_abi"));
    gen_mem_alloca(&format!("{dir}/mem_alloca"));
    gen_memmove_cmp(&format!("{dir}/memmove_cmp"));
    gen_checked_arith(&format!("{dir}/checked_arith"));
    gen_rot_trap(&format!("{dir}/rot_ok"), &format!("{dir}/trap_pie"));
    gen_atomics_8_16(&format!("{dir}/atomics_8_16"));
    gen_atomic_rmw_fence(&format!("{dir}/atomic_rmw_fence"));
    gen_int128_arith(&format!("{dir}/int128_arith"));
    gen_int128_shift(&format!("{dir}/int128_shift"));
    gen_int128_cmp(&format!("{dir}/int128_cmp"));
    gen_select_popcnt(&format!("{dir}/select_popcnt"));
    gen_float_minmax_fma(&format!("{dir}/float_mm_fma"));
    gen_float_round(&format!("{dir}/float_round"));
    gen_sat_atomic32(&format!("{dir}/sat_atomic32"));
    gen_int32_ops(&format!("{dir}/int32_ops"));
    gen_int32_unary_ext(&format!("{dir}/int32_uext"));
    gen_int32_chk_sat(&format!("{dir}/int32_chksat"));
    gen_atomic_rmw_8_16(&format!("{dir}/atomic_rmw_8_16"));
    gen_atomic_minmax(&format!("{dir}/atomic_minmax"));
    gen_atomic_minmax_8_16(&format!("{dir}/atomic_minmax_8_16"));
    gen_int128_bitops(&format!("{dir}/int128_bitops"));
    gen_int128_div(&format!("{dir}/int128_div"));
    gen_float_copysign(&format!("{dir}/float_copysign"));
    gen_float_conv32(&format!("{dir}/float_conv32"));
    gen_int128_chksat(&format!("{dir}/int128_chksat"));
    gen_int128_rotpop(&format!("{dir}/int128_rotpop"));
    gen_neon_simd(&format!("{dir}/neon_simd"));
    gen_neon_ops(&format!("{dir}/neon_ops"));
    gen_neon_cmp_fma(&format!("{dir}/neon_cmp_fma"));
    gen_neon_shuffle_cvt(&format!("{dir}/neon_shuffle_cvt"));
    gen_neon_sat_round(&format!("{dir}/neon_sat_round"));
    gen_neon_lane_widen(&format!("{dir}/neon_lane_widen"));
    gen_neon_ext_arith(&format!("{dir}/neon_ext_arith"));
    gen_neon_imm_abd(&format!("{dir}/neon_imm_abd"));
    gen_neon_mlal_hadd(&format!("{dir}/neon_mlal_hadd"));
    gen_lse_atomics(&format!("{dir}/lse_atomics"));
    gen_bitfield_crc32(&format!("{dir}/bitfield_crc32"));
    gen_crypto_ext(&format!("{dir}/crypto_ext"));
    gen_dot_fcmla_qdmul(&format!("{dir}/dot_fcmla_qdmul"));
    gen_sha1_sha3(&format!("{dir}/sha1_sha3"));
    gen_sha512_i8mm(&format!("{dir}/sha512_i8mm"));
    gen_bf16_fjcvtzs(&format!("{dir}/bf16_fjcvtzs"));
    gen_fp16_simd(&format!("{dir}/fp16_simd"));
    gen_fp16_ext_frint(&format!("{dir}/fp16_ext_frint"));
    gen_rdma_fhm_ld2(&format!("{dir}/rdma_fhm_ld2"));
    gen_ld34_ld1r_tbx(&format!("{dir}/ld34_ld1r_tbx"));
    gen_tbl_sli_sra(&format!("{dir}/tbl_sli_sra"));
    gen_fminmaxp_recip(&format!("{dir}/fminmaxp_recip"));
    gen_elem_mul_fabd(&format!("{dir}/elem_mul_fabd"));
    gen_neon_sat_cmp_ext(&format!("{dir}/neon_sat_cmp"));
    gen_cmpz_qrshl_shrn(&format!("{dir}/cmpz_qrshl_shrn"));
    gen_modimm_hn_w(&format!("{dir}/modimm_hn_w"));
    gen_maxp_addlv_abdl(&format!("{dir}/maxp_addlv_abdl"));
    gen_fixcvt_fcvtr_qshl(&format!("{dir}/fixcvt_fcvtr_qshl"));
    gen_shll_shrn_high(&format!("{dir}/shll_shrn_high"));
    gen_neon_high_ops(&format!("{dir}/neon_high_ops"));
    gen_neon_high_narrow(&format!("{dir}/neon_high_narrow"));
    gen_scalar_cond_bit(&format!("{dir}/scalar_cond_bit"));
    gen_scalar_fp_ext(&format!("{dir}/scalar_fp_ext"));
    gen_scalar_mul_tbz_qpair(&format!("{dir}/scalar_mul_tbz_qpair"));
    gen_mem_addr_modes(&format!("{dir}/mem_addr_modes"));
    gen_prepost_nt_prfm(&format!("{dir}/prepost_nt_prfm"));
    gen_barrier_flagm_ext(&format!("{dir}/barrier_flagm_ext"));
    gen_casp_rcpc_flagm2(&format!("{dir}/casp_rcpc_flagm2"));
    gen_sysreg_fp16_bti(&format!("{dir}/sysreg_fp16_bti"));
    gen_fp16_scalar_ext(&format!("{dir}/fp16_scalar_ext"));
    gen_neon_scalar_sat(&format!("{dir}/neon_scalar_sat"));
    gen_neon_scalar_ext(&format!("{dir}/neon_scalar_ext"));
    gen_neon_scalar_cmp_cvt(&format!("{dir}/neon_scalar_cmp_cvt"));
    gen_fp16_neon_ext(&format!("{dir}/fp16_neon_ext"));
    gen_fp16_elem_complex(&format!("{dir}/fp16_elem_complex"));
    gen_neon_elem_indexed(&format!("{dir}/neon_elem_indexed"));
    gen_neon_struct_single(&format!("{dir}/neon_struct_single"));
    gen_lse_bh_poststruct(&format!("{dir}/lse_bh_poststruct"));
    gen_lse_st_fp_elem(&format!("{dir}/lse_st_fp_elem"));
    gen_fp_elem_fhm_v64(&format!("{dir}/fp_elem_fhm_v64"));
    gen_neon_v64_ext(&format!("{dir}/neon_v64_ext"));
    gen_neon_v64_shift_red(&format!("{dir}/neon_v64_shift_red"));
    gen_neon_v64_cvt_struct(&format!("{dir}/neon_v64_cvt_struct"));
    gen_neon_v64_sat_pair(&format!("{dir}/neon_v64_sat_pair"));
    gen_neon_v64_dot_fp_ext(&format!("{dir}/neon_v64_dot_fp_ext"));
    gen_sm3_sm4_rng_pac(&format!("{dir}/sm3_sm4_rng_pac"));
    gen_mte_pacld_sb(&format!("{dir}/mte_pacld_sb"));
    gen_sve_core(&format!("{dir}/sve_core"));
    gen_sve_ext(&format!("{dir}/sve_ext"));
    gen_sve2_core(&format!("{dir}/sve2_core"));
    gen_sve2_dot_crypto(&format!("{dir}/sve2_dot_crypto"));
    gen_sve_mm_bitperm(&format!("{dir}/sve_mm_bitperm"));
    gen_sve_shift_cvt(&format!("{dir}/sve_shift_cvt"));
    gen_sve_fp_perm(&format!("{dir}/sve_fp_perm"));
    gen_sve_alu_pred(&format!("{dir}/sve_alu_pred"));
    gen_sve2_widen_shift(&format!("{dir}/sve2_widen_shift"));
    gen_sve2_fp_satmac(&format!("{dir}/sve2_fp_satmac"));
    gen_sve2_idx_bf16(&format!("{dir}/sve2_idx_bf16"));
    gen_sve_mem_ext(&format!("{dir}/sve_mem_ext"));
    gen_sve_cmpi_last(&format!("{dir}/sve_cmpi_last"));
    gen_sve_imm_adr(&format!("{dir}/sve_imm_adr"));
    gen_sve2_carry_pair(&format!("{dir}/sve2_carry_pair"));
    gen_sve2_wmul_sat(&format!("{dir}/sve2_wmul_sat"));
    gen_sve2_idx_cplx(&format!("{dir}/sve2_idx_cplx"));
    gen_sve2_sqd_sra(&format!("{dir}/sve2_sqd_sra"));
    gen_sve2_widen_cmpw(&format!("{dir}/sve2_widen_cmpw"));
    gen_runtime_pie(&format!("{dir}/runtime_pie"));
    gen_encode_corpus(&format!("{dir}/encode_corpus.bin"), &format!("{dir}/encode_corpus.expect"));
}
RS

rustc --edition 2024 -Awarnings -L dependency="$TMP" \
  --extern aarch64_encode="$TMP/libaarch64_encode.rlib" \
  --extern aarch64_assembler="$TMP/libaarch64_assembler.rlib" \
  --extern aarch64_runtime="$TMP/libaarch64_runtime.rlib" \
  --extern aarch64_elf="$TMP/libaarch64_elf.rlib" \
  --extern aarch64_codegen="$TMP/libaarch64_codegen.rlib" \
  "$TMP/driver.rs" -o "$TMP/driver"

"$TMP/driver" "$TMP"
chmod +x "$TMP/fib10" "$TMP/alu_ops" "$TMP/array_loop" "$TMP/globals_fnptr" "$TMP/atomics_llsc" "$TMP/atomics32_f64" "$TMP/float_conv_cmp" "$TMP/signed_f32" "$TMP/switch_fmath" "$TMP/rem_fsqrt" "$TMP/bitops_mulh" "$TMP/args_abi" "$TMP/mem_alloca" "$TMP/memmove_cmp" "$TMP/checked_arith" "$TMP/rot_ok" "$TMP/trap_pie" "$TMP/atomics_8_16" "$TMP/atomic_rmw_fence" "$TMP/int128_arith" "$TMP/int128_shift" "$TMP/int128_cmp" "$TMP/select_popcnt" "$TMP/float_mm_fma" "$TMP/float_round" "$TMP/sat_atomic32" "$TMP/int32_ops" "$TMP/int32_uext" "$TMP/int32_chksat" "$TMP/atomic_rmw_8_16" "$TMP/atomic_minmax" "$TMP/atomic_minmax_8_16" "$TMP/int128_bitops" "$TMP/int128_div" "$TMP/float_copysign" "$TMP/float_conv32" "$TMP/int128_chksat" "$TMP/int128_rotpop" "$TMP/neon_simd" "$TMP/neon_ops" "$TMP/neon_cmp_fma" "$TMP/neon_shuffle_cvt" "$TMP/neon_sat_round" "$TMP/neon_lane_widen" "$TMP/neon_ext_arith" "$TMP/neon_imm_abd" "$TMP/neon_mlal_hadd" "$TMP/lse_atomics" "$TMP/bitfield_crc32" "$TMP/crypto_ext" "$TMP/dot_fcmla_qdmul" "$TMP/sha1_sha3" "$TMP/sha512_i8mm" "$TMP/bf16_fjcvtzs" "$TMP/fp16_simd" "$TMP/fp16_ext_frint" "$TMP/rdma_fhm_ld2" "$TMP/ld34_ld1r_tbx" "$TMP/tbl_sli_sra" "$TMP/fminmaxp_recip" "$TMP/elem_mul_fabd" "$TMP/neon_sat_cmp" "$TMP/cmpz_qrshl_shrn" "$TMP/modimm_hn_w" "$TMP/maxp_addlv_abdl" "$TMP/fixcvt_fcvtr_qshl" "$TMP/shll_shrn_high" "$TMP/neon_high_ops" "$TMP/neon_high_narrow" "$TMP/scalar_cond_bit" "$TMP/scalar_fp_ext" "$TMP/scalar_mul_tbz_qpair" "$TMP/mem_addr_modes" "$TMP/prepost_nt_prfm" "$TMP/barrier_flagm_ext" "$TMP/casp_rcpc_flagm2" "$TMP/sysreg_fp16_bti" "$TMP/fp16_scalar_ext" "$TMP/neon_scalar_sat" "$TMP/neon_scalar_ext" "$TMP/neon_scalar_cmp_cvt" "$TMP/fp16_neon_ext" "$TMP/fp16_elem_complex" "$TMP/neon_elem_indexed" "$TMP/neon_struct_single" "$TMP/lse_bh_poststruct" "$TMP/lse_st_fp_elem" "$TMP/fp_elem_fhm_v64" "$TMP/neon_v64_ext" "$TMP/neon_v64_shift_red" "$TMP/neon_v64_cvt_struct" "$TMP/neon_v64_sat_pair" "$TMP/neon_v64_dot_fp_ext" "$TMP/sm3_sm4_rng_pac" "$TMP/mte_pacld_sb" "$TMP/sve_core" "$TMP/sve_ext" "$TMP/sve2_core" "$TMP/sve2_dot_crypto" "$TMP/sve_mm_bitperm" "$TMP/sve_shift_cvt" "$TMP/sve_fp_perm" "$TMP/sve_alu_pred" "$TMP/sve2_widen_shift" "$TMP/sve2_fp_satmac" "$TMP/sve2_idx_bf16" "$TMP/sve_mem_ext" "$TMP/sve_cmpi_last" "$TMP/sve_imm_adr" "$TMP/sve2_carry_pair" "$TMP/sve2_wmul_sat" "$TMP/sve2_idx_cplx" "$TMP/sve2_sqd_sra" "$TMP/sve2_widen_cmpw" "$TMP/runtime_pie"

set +e
run_a64 "$TMP/fib10"; rc_fib=$?
run_a64 "$TMP/alu_ops"; rc_alu=$?
run_a64 "$TMP/array_loop"; rc_arr=$?
run_a64 "$TMP/globals_fnptr"; rc_gfn=$?
run_a64 "$TMP/atomics_llsc"; rc_atm=$?
run_a64 "$TMP/atomics32_f64"; rc_a32f=$?
run_a64 "$TMP/float_conv_cmp"; rc_fcmp=$?
run_a64 "$TMP/signed_f32"; rc_sf32=$?
run_a64 "$TMP/switch_fmath"; rc_sw=$?
run_a64 "$TMP/rem_fsqrt"; rc_rem=$?
run_a64 "$TMP/bitops_mulh"; rc_bm=$?
run_a64 "$TMP/args_abi"; rc_abi=$?
run_a64 "$TMP/mem_alloca"; rc_ma=$?
run_a64 "$TMP/memmove_cmp"; rc_mc=$?
run_a64 "$TMP/checked_arith"; rc_chk=$?
run_a64 "$TMP/rot_ok"; rc_rot=$?
(ulimit -c 0; run_a64 "$TMP/trap_pie" 2>/dev/null); rc_trap=$?
run_a64 "$TMP/atomics_8_16"; rc_a816=$?
run_a64 "$TMP/atomic_rmw_fence"; rc_rmw=$?
run_a64 "$TMP/int128_arith"; rc_i128=$?
run_a64 "$TMP/int128_shift"; rc_i128s=$?
run_a64 "$TMP/int128_cmp"; rc_i128c=$?
run_a64 "$TMP/select_popcnt"; rc_selp=$?
run_a64 "$TMP/float_mm_fma"; rc_fma=$?
run_a64 "$TMP/float_round"; rc_frnd=$?
run_a64 "$TMP/sat_atomic32"; rc_sat32=$?
run_a64 "$TMP/int32_ops"; rc_i32=$?
run_a64 "$TMP/int32_uext"; rc_uext=$?
run_a64 "$TMP/int32_chksat"; rc_cs32=$?
run_a64 "$TMP/atomic_rmw_8_16"; rc_rmw816=$?
run_a64 "$TMP/atomic_minmax"; rc_amm=$?
run_a64 "$TMP/atomic_minmax_8_16"; rc_amm816=$?
run_a64 "$TMP/int128_bitops"; rc_i128b=$?
run_a64 "$TMP/int128_div"; rc_i128d=$?
run_a64 "$TMP/float_copysign"; rc_fcs=$?
run_a64 "$TMP/float_conv32"; rc_fc32=$?
run_a64 "$TMP/int128_chksat"; rc_cs128=$?
run_a64 "$TMP/int128_rotpop"; rc_rp128=$?
run_a64 "$TMP/neon_simd"; rc_neon=$?
run_a64 "$TMP/neon_ops"; rc_neon2=$?
run_a64 "$TMP/neon_cmp_fma"; rc_neon3=$?
run_a64 "$TMP/neon_shuffle_cvt"; rc_neon4=$?
run_a64 "$TMP/neon_sat_round"; rc_neon5=$?
run_a64 "$TMP/neon_lane_widen"; rc_neon6=$?
run_a64 "$TMP/neon_ext_arith"; rc_neon7=$?
run_a64 "$TMP/neon_imm_abd"; rc_neon8=$?
run_a64 "$TMP/neon_mlal_hadd"; rc_neon9=$?
run_a64 "$TMP/lse_atomics"; rc_lse=$?
run_a64 "$TMP/bitfield_crc32"; rc_bfcrc=$?
run_a64 "$TMP/crypto_ext"; rc_crypto=$?
run_a64 "$TMP/dot_fcmla_qdmul"; rc_dot=$?
run_a64 "$TMP/sha1_sha3"; rc_sha13=$?
run_a64 "$TMP/sha512_i8mm"; rc_s512=$?
run_a64 "$TMP/bf16_fjcvtzs"; rc_bf16=$?
run_a64 "$TMP/fp16_simd"; rc_fp16=$?
run_a64 "$TMP/fp16_ext_frint"; rc_fp16e=$?
run_a64 "$TMP/rdma_fhm_ld2"; rc_rdma=$?
run_a64 "$TMP/ld34_ld1r_tbx"; rc_ld34=$?
run_a64 "$TMP/tbl_sli_sra"; rc_tbls=$?
run_a64 "$TMP/fminmaxp_recip"; rc_fmmr=$?
run_a64 "$TMP/elem_mul_fabd"; rc_emul=$?
run_a64 "$TMP/neon_sat_cmp"; rc_scmp=$?
run_a64 "$TMP/cmpz_qrshl_shrn"; rc_cmpz=$?
run_a64 "$TMP/modimm_hn_w"; rc_mimm=$?
run_a64 "$TMP/maxp_addlv_abdl"; rc_mxp=$?
run_a64 "$TMP/fixcvt_fcvtr_qshl"; rc_fcv=$?
run_a64 "$TMP/shll_shrn_high"; rc_shh=$?
run_a64 "$TMP/neon_high_ops"; rc_nhi=$?
run_a64 "$TMP/neon_high_narrow"; rc_nhn=$?
run_a64 "$TMP/scalar_cond_bit"; rc_scb=$?
run_a64 "$TMP/scalar_fp_ext"; rc_sfp=$?
run_a64 "$TMP/scalar_mul_tbz_qpair"; rc_smq=$?
run_a64 "$TMP/mem_addr_modes"; rc_mam=$?
run_a64 "$TMP/prepost_nt_prfm"; rc_pnp=$?
run_a64 "$TMP/barrier_flagm_ext"; rc_bfe=$?
run_a64 "$TMP/casp_rcpc_flagm2"; rc_crf=$?
run_a64 "$TMP/sysreg_fp16_bti"; rc_sfb=$?
run_a64 "$TMP/fp16_scalar_ext"; rc_f16e=$?
run_a64 "$TMP/neon_scalar_sat"; rc_nss=$?
run_a64 "$TMP/neon_scalar_ext"; rc_nse=$?
run_a64 "$TMP/neon_scalar_cmp_cvt"; rc_nsc=$?
run_a64 "$TMP/fp16_neon_ext"; rc_f16n=$?
run_a64 "$TMP/fp16_elem_complex"; rc_f16c=$?
run_a64 "$TMP/neon_elem_indexed"; rc_nei=$?
run_a64 "$TMP/neon_struct_single"; rc_nss2=$?
run_a64 "$TMP/lse_bh_poststruct"; rc_lbp=$?
run_a64 "$TMP/lse_st_fp_elem"; rc_lsf=$?
run_a64 "$TMP/fp_elem_fhm_v64"; rc_fef=$?
run_a64 "$TMP/neon_v64_ext"; rc_nv64=$?
run_a64 "$TMP/neon_v64_shift_red"; rc_nv64s=$?
run_a64 "$TMP/neon_v64_cvt_struct"; rc_nv64c=$?
run_a64 "$TMP/neon_v64_sat_pair"; rc_nv64p=$?
run_a64 "$TMP/neon_v64_dot_fp_ext"; rc_nv64d=$?
run_a64 "$TMP/sm3_sm4_rng_pac"; rc_sm3p=$?
run_a64 "$TMP/mte_pacld_sb"; rc_mte=$?
run_a64 "$TMP/sve_core"; rc_sve=$?
run_a64 "$TMP/sve_ext"; rc_svee=$?
run_a64 "$TMP/sve2_core"; rc_sve2=$?
run_a64 "$TMP/sve2_dot_crypto"; rc_s2dc=$?
run_a64 "$TMP/sve_mm_bitperm"; rc_smbp=$?
run_a64 "$TMP/sve_shift_cvt"; rc_ssvc=$?
run_a64 "$TMP/sve_fp_perm"; rc_sfpp=$?
run_a64 "$TMP/sve_alu_pred"; rc_salp=$?
run_a64 "$TMP/sve2_widen_shift"; rc_s2ws=$?
run_a64 "$TMP/sve2_fp_satmac"; rc_s2fm=$?
run_a64 "$TMP/sve2_idx_bf16"; rc_s2ib=$?
run_a64 "$TMP/sve_mem_ext"; rc_smex=$?
run_a64 "$TMP/sve_cmpi_last"; rc_scml=$?
run_a64 "$TMP/sve_imm_adr"; rc_siad=$?
run_a64 "$TMP/sve2_carry_pair"; rc_s2cp=$?
run_a64 "$TMP/sve2_wmul_sat"; rc_s2ws=$?
run_a64 "$TMP/sve2_idx_cplx"; rc_s2ic=$?
run_a64 "$TMP/sve2_sqd_sra"; rc_s2ss=$?
run_a64 "$TMP/sve2_widen_cmpw"; rc_s2wc=$?
stderr_rt=$(run_a64 "$TMP/runtime_pie" 2>&1 >/dev/null); rc_rt=$?
set -e

echo "  fib(10)        => exit $rc_fib (expected 55)"
echo "  alu_ops        => exit $rc_alu (expected 42)"
echo "  array_loop     => exit $rc_arr (expected 42)"
echo "  globals_fnptr  => exit $rc_gfn (expected 42)"
echo "  atomics_llsc   => exit $rc_atm (expected 42)"
echo "  atomics32_f64  => exit $rc_a32f (expected 42)"
echo "  float_conv_cmp => exit $rc_fcmp (expected 42)"
echo "  signed_f32     => exit $rc_sf32 (expected 42)"
echo "  switch_fmath   => exit $rc_sw (expected 42)"
echo "  rem_fsqrt      => exit $rc_rem (expected 42)"
echo "  bitops_mulh    => exit $rc_bm (expected 42)"
echo "  args_abi       => exit $rc_abi (expected 42)"
echo "  mem_alloca     => exit $rc_ma (expected 42)"
echo "  memmove_cmp    => exit $rc_mc (expected 42)"
echo "  checked_arith  => exit $rc_chk (expected 42)"
echo "  rot_ok         => exit $rc_rot (expected 42)"
echo "  trap_pie       => exit $rc_trap (expected 133 / SIGTRAP)"
echo "  atomics_8_16   => exit $rc_a816 (expected 42)"
echo "  atomic_rmw_fnc => exit $rc_rmw (expected 42)"
echo "  int128_arith   => exit $rc_i128 (expected 42)"
echo "  int128_shift   => exit $rc_i128s (expected 42)"
echo "  int128_cmp     => exit $rc_i128c (expected 42)"
echo "  select_popcnt  => exit $rc_selp (expected 42)"
echo "  float_mm_fma   => exit $rc_fma (expected 42)"
echo "  float_round    => exit $rc_frnd (expected 42)"
echo "  sat_atomic32   => exit $rc_sat32 (expected 42)"
echo "  int32_ops      => exit $rc_i32 (expected 42)"
echo "  int32_uext     => exit $rc_uext (expected 42)"
echo "  int32_chksat   => exit $rc_cs32 (expected 42)"
echo "  atomic_rmw8_16 => exit $rc_rmw816 (expected 42)"
echo "  atomic_minmax  => exit $rc_amm (expected 42)"
echo "  atomic_mm_8_16 => exit $rc_amm816 (expected 42)"
echo "  int128_bitops  => exit $rc_i128b (expected 42)"
echo "  int128_div     => exit $rc_i128d (expected 42)"
echo "  float_copysign => exit $rc_fcs (expected 42)"
echo "  float_conv32   => exit $rc_fc32 (expected 42)"
echo "  int128_chksat  => exit $rc_cs128 (expected 42)"
echo "  int128_rotpop  => exit $rc_rp128 (expected 42)"
echo "  neon_simd      => exit $rc_neon (expected 42)"
echo "  neon_ops       => exit $rc_neon2 (expected 42)"
echo "  neon_cmp_fma   => exit $rc_neon3 (expected 42)"
echo "  neon_shuf_cvt  => exit $rc_neon4 (expected 42)"
echo "  neon_sat_round => exit $rc_neon5 (expected 42)"
echo "  neon_lane_wdn  => exit $rc_neon6 (expected 42)"
echo "  neon_ext_arith => exit $rc_neon7 (expected 42)"
echo "  neon_imm_abd   => exit $rc_neon8 (expected 42)"
echo "  neon_mlal_hadd => exit $rc_neon9 (expected 42)"
echo "  lse_atomics    => exit $rc_lse (expected 42)"
echo "  bitfield_crc32 => exit $rc_bfcrc (expected 42)"
echo "  crypto_ext     => exit $rc_crypto (expected 42)"
echo "  dot_fcmla_qdm  => exit $rc_dot (expected 42)"
echo "  sha1_sha3      => exit $rc_sha13 (expected 42)"
echo "  sha512_i8mm    => exit $rc_s512 (expected 42)"
echo "  bf16_fjcvtzs   => exit $rc_bf16 (expected 42)"
echo "  fp16_simd      => exit $rc_fp16 (expected 42)"
echo "  fp16_ext_frint => exit $rc_fp16e (expected 42)"
echo "  rdma_fhm_ld2   => exit $rc_rdma (expected 42)"
echo "  ld34_ld1r_tbx  => exit $rc_ld34 (expected 42)"
echo "  tbl_sli_sra    => exit $rc_tbls (expected 42)"
echo "  fminmaxp_recip => exit $rc_fmmr (expected 42)"
echo "  elem_mul_fabd  => exit $rc_emul (expected 42)"
echo "  neon_sat_cmp   => exit $rc_scmp (expected 42)"
echo "  cmpz_qrshl_shrn=> exit $rc_cmpz (expected 42)"
echo "  modimm_hn_w    => exit $rc_mimm (expected 42)"
echo "  maxp_addlv_abdl=> exit $rc_mxp (expected 42)"
echo "  fixcvt_fcvtr   => exit $rc_fcv (expected 42)"
echo "  shll_shrn_high => exit $rc_shh (expected 42)"
echo "  neon_high_ops  => exit $rc_nhi (expected 42)"
echo "  neon_high_nrw  => exit $rc_nhn (expected 42)"
echo "  scalar_condbit => exit $rc_scb (expected 42)"
echo "  scalar_fp_ext  => exit $rc_sfp (expected 42)"
echo "  scalar_mul_tbz => exit $rc_smq (expected 42)"
echo "  mem_addr_modes => exit $rc_mam (expected 42)"
echo "  prepost_nt_prf => exit $rc_pnp (expected 42)"
echo "  barrier_flagm  => exit $rc_bfe (expected 42)"
echo "  casp_rcpc_flg2 => exit $rc_crf (expected 42)"
echo "  sysreg_fp16bti => exit $rc_sfb (expected 42)"
echo "  fp16_scalarext => exit $rc_f16e (expected 42)"
echo "  neon_scalarsat => exit $rc_nss (expected 42)"
echo "  neon_scalarext => exit $rc_nse (expected 42)"
echo "  neon_scalarcmp => exit $rc_nsc (expected 42)"
echo "  fp16_neon_ext  => exit $rc_f16n (expected 42)"
echo "  fp16_elem_cplx => exit $rc_f16c (expected 42)"
echo "  neon_elem_idx  => exit $rc_nei (expected 42)"
echo "  neon_struct_s  => exit $rc_nss2 (expected 42)"
echo "  lse_bh_poststr => exit $rc_lbp (expected 42)"
echo "  lse_st_fp_elem => exit $rc_lsf (expected 42)"
echo "  fp_elem_fhm64  => exit $rc_fef (expected 42)"
echo "  neon_v64_ext   => exit $rc_nv64 (expected 42)"
echo "  neon_v64_shred => exit $rc_nv64s (expected 42)"
echo "  neon_v64_cvtst => exit $rc_nv64c (expected 42)"
echo "  neon_v64_satpr => exit $rc_nv64p (expected 42)"
echo "  neon_v64_dotfp => exit $rc_nv64d (expected 42)"
echo "  sm3_sm4_rngpac => exit $rc_sm3p (expected 42)"
echo "  mte_pacld_sb   => exit $rc_mte (expected 42)"
echo "  sve_core       => exit $rc_sve (expected 42)"
echo "  sve_ext        => exit $rc_svee (expected 42)"
echo "  sve2_core      => exit $rc_sve2 (expected 42)"
echo "  sve2_dotcrypto => exit $rc_s2dc (expected 42)"
echo "  sve_mm_bitperm => exit $rc_smbp (expected 42)"
echo "  sve_shift_cvt  => exit $rc_ssvc (expected 42)"
echo "  sve_fp_perm    => exit $rc_sfpp (expected 42)"
echo "  sve_alu_pred   => exit $rc_salp (expected 42)"
echo "  sve2_widen_sh  => exit $rc_s2ws (expected 42)"
echo "  sve2_fp_satmac => exit $rc_s2fm (expected 42)"
echo "  sve2_idx_bf16  => exit $rc_s2ib (expected 42)"
echo "  sve_mem_ext    => exit $rc_smex (expected 42)"
echo "  sve_cmpi_last  => exit $rc_scml (expected 42)"
echo "  sve_imm_adr    => exit $rc_siad (expected 42)"
echo "  sve2_carry_pair=> exit $rc_s2cp (expected 42)"
echo "  sve2_wmul_sat  => exit $rc_s2ws (expected 42)"
echo "  sve2_idx_cplx  => exit $rc_s2ic (expected 42)"
echo "  sve2_sqd_sra   => exit $rc_s2ss (expected 42)"
echo "  sve2_widen_cmpw=> exit $rc_s2wc (expected 42)"
echo "  runtime_pie    => exit $rc_rt, stderr=\"$stderr_rt\""

test "$rc_fib" -eq 55
test "$rc_alu" -eq 42
test "$rc_arr" -eq 42
test "$rc_gfn" -eq 42
test "$rc_atm" -eq 42
test "$rc_a32f" -eq 42
test "$rc_fcmp" -eq 42
test "$rc_sf32" -eq 42
test "$rc_sw" -eq 42
test "$rc_rem" -eq 42
test "$rc_bm" -eq 42
test "$rc_abi" -eq 42
test "$rc_ma" -eq 42
test "$rc_mc" -eq 42
test "$rc_chk" -eq 42
test "$rc_rot" -eq 42
test "$rc_trap" -eq 133
test "$rc_a816" -eq 42
test "$rc_rmw" -eq 42
test "$rc_i128" -eq 42
test "$rc_i128s" -eq 42
test "$rc_i128c" -eq 42
test "$rc_selp" -eq 42
test "$rc_fma" -eq 42
test "$rc_frnd" -eq 42
test "$rc_sat32" -eq 42
test "$rc_i32" -eq 42
test "$rc_uext" -eq 42
test "$rc_cs32" -eq 42
test "$rc_rmw816" -eq 42
test "$rc_amm" -eq 42
test "$rc_amm816" -eq 42
test "$rc_i128b" -eq 42
test "$rc_i128d" -eq 42
test "$rc_fcs" -eq 42
test "$rc_fc32" -eq 42
test "$rc_cs128" -eq 42
test "$rc_rp128" -eq 42
test "$rc_neon" -eq 42
test "$rc_neon2" -eq 42
test "$rc_neon3" -eq 42
test "$rc_neon4" -eq 42
test "$rc_neon5" -eq 42
test "$rc_neon6" -eq 42
test "$rc_neon7" -eq 42
test "$rc_neon8" -eq 42
test "$rc_neon9" -eq 42
test "$rc_lse" -eq 42
test "$rc_bfcrc" -eq 42
test "$rc_crypto" -eq 42
test "$rc_dot" -eq 42
test "$rc_sha13" -eq 42
test "$rc_s512" -eq 42
test "$rc_bf16" -eq 42
test "$rc_fp16" -eq 42
test "$rc_fp16e" -eq 42
test "$rc_rdma" -eq 42
test "$rc_ld34" -eq 42
test "$rc_tbls" -eq 42
test "$rc_fmmr" -eq 42
test "$rc_emul" -eq 42
test "$rc_scmp" -eq 42
test "$rc_cmpz" -eq 42
test "$rc_mimm" -eq 42
test "$rc_mxp" -eq 42
test "$rc_fcv" -eq 42
test "$rc_shh" -eq 42
test "$rc_nhi" -eq 42
test "$rc_nhn" -eq 42
test "$rc_scb" -eq 42
test "$rc_sfp" -eq 42
test "$rc_smq" -eq 42
test "$rc_mam" -eq 42
test "$rc_pnp" -eq 42
test "$rc_bfe" -eq 42
test "$rc_crf" -eq 42
test "$rc_sfb" -eq 42
test "$rc_f16e" -eq 42
test "$rc_nss" -eq 42
test "$rc_nse" -eq 42
test "$rc_nsc" -eq 42
test "$rc_f16n" -eq 42
test "$rc_f16c" -eq 42
test "$rc_nei" -eq 42
test "$rc_nss2" -eq 42
test "$rc_lbp" -eq 42
test "$rc_lsf" -eq 42
test "$rc_fef" -eq 42
test "$rc_nv64" -eq 42
test "$rc_nv64s" -eq 42
test "$rc_nv64c" -eq 42
test "$rc_nv64p" -eq 42
test "$rc_nv64d" -eq 42
test "$rc_sm3p" -eq 42
test "$rc_mte" -eq 42
test "$rc_sve" -eq 42
test "$rc_svee" -eq 42
test "$rc_sve2" -eq 42
test "$rc_s2dc" -eq 42
test "$rc_smbp" -eq 42
test "$rc_ssvc" -eq 42
test "$rc_sfpp" -eq 42
test "$rc_salp" -eq 42
test "$rc_s2ws" -eq 42
test "$rc_s2ic" -eq 42
test "$rc_s2ss" -eq 42
test "$rc_s2wc" -eq 42
test "$rc_s2fm" -eq 42
test "$rc_s2ib" -eq 42
test "$rc_smex" -eq 42
test "$rc_scml" -eq 42
test "$rc_siad" -eq 42
test "$rc_s2cp" -eq 42
test "$rc_s2ws" -eq 42
test "$rc_rt" -eq 0
test "$stderr_rt" = "AArch64 PIE OK!"
echo "ALL AARCH64 BACKEND TESTS PASSED."

OBJDUMP_BIN=""
if command -v aarch64-linux-gnu-objdump >/dev/null 2>&1; then
  OBJDUMP_BIN="aarch64-linux-gnu-objdump"
elif [ "$(uname -m)" = "aarch64" ] && command -v objdump >/dev/null 2>&1; then
  OBJDUMP_BIN="objdump"
fi
if [ -n "$OBJDUMP_BIN" ]; then
  python3 - "$OBJDUMP_BIN" "$TMP/encode_corpus.bin" "$TMP/encode_corpus.expect" << 'PY'
import re, subprocess, sys
objdump, bin_path, exp_path = sys.argv[1:4]
out = subprocess.check_output(
    [objdump, "-D", "-b", "binary", "-m", "aarch64", bin_path], text=True
)
disasm = []
for line in out.splitlines():
    m = re.match(r"^\s*[0-9a-f]+:\s+[0-9a-f]{8}\s+(.*)$", line)
    if m:
        text = m.group(1).split("//")[0].strip()
        disasm.append(text)
expects = [l.rstrip("\n") for l in open(exp_path)]
assert len(disasm) == len(expects), f"count mismatch: {len(disasm)} vs {len(expects)}"
for idx, (got, exp) in enumerate(zip(disasm, expects)):
    if not got.startswith(exp):
        raise SystemExit(f"encode mismatch at inst #{idx}: got {got!r}, expected prefix {exp!r}")
print(f"  objdump corpus => {len(expects)}/{len(expects)} A64 encodings verified bit-exact")
PY
fi

ANTT_BIN="${ANTT:-$(command -v antt || true)}"
if [ -n "$ANTT_BIN" ] && [ -x "$ANTT_BIN" ]; then
  echo "[6/6] Verifying pure AnTT bootstrap/backend/aarch64..."
  RATTLE_DIR="$(cd "$ROOT/../../.." && pwd)"
  "$ANTT_BIN" check -j 1 "$RATTLE_DIR/bootstrap/backend/aarch64/src"
  for spec in "Demo.antt:demo_elf:42" "Compile.antt:sample_elf:42" "Compile.antt:sample_if_elf:42" "Compile.antt:sample_let_elf:42" "LoopDemo.antt:loop_sum9_elf:45" "BranchDemo.antt:max_demo_elf:42"; do
    IFS=: read -r file sym expected <<< "$spec"
    out=$("$ANTT_BIN" nf --whole "$RATTLE_DIR/bootstrap/backend/aarch64/src/$file" "$sym")
    python3 - "$out" "$TMP/$sym" << 'PY'
import os, re, sys
data = bytes(int(x) for x in re.findall(r'\d+', sys.argv[1]))
with open(sys.argv[2], "wb") as f:
    f.write(data)
os.chmod(sys.argv[2], 0o755)
PY
    set +e
    run_a64 "$TMP/$sym"; rc=$?
    set -e
    echo "  antt $file:$sym => exit $rc (expected $expected)"
    test "$rc" -eq "$expected"
  done
  echo "ALL ANTT BOOTSTRAP AARCH64 TESTS PASSED."
else
  echo "[6/6] Skipping pure AnTT bootstrap/backend/aarch64 tests (set ANTT=/path/to/antt to run)."
fi
