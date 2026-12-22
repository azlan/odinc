package spike

// Temporary bring-up image: writes "ok\n" to stdout and exits 0 using raw
// Linux x86-64 syscalls. This exists only to prove the encoder + ELF writer path;
// it is replaced by the real driver once the frontend and emitter exist.

import x64 "../backend/x64"
import elf "../object/elf"

SPIKE_CODE_VADDR :: u64(0x400000)
SPIKE_DATA_VADDR :: u64(0x401000)

build_ok_and_exit :: proc() -> (file: []u8, err: elf.Error) {
	e: x64.Emitter
	x64.emitter_init(&e, 64)
	defer x64.emitter_destroy(&e)

	msg := "ok\n"

	x64.mov_r32_imm32(&e, .RAX, 1) // SYS_write
	x64.mov_r32_imm32(&e, .RDI, 1) // stdout
	// The message lives at the start of the data segment, whose address is
	// fixed (non-PIE image). Emitted directly: no patching of an immediate
	// that a shorter encoding may have moved.
	x64.mov_r32_imm32(&e, .RSI, u32(SPIKE_DATA_VADDR))
	x64.mov_r32_imm32(&e, .RDX, u32(len(msg)))
	x64.syscall(&e)

	x64.mov_r32_imm32(&e, .RAX, 60) // SYS_exit
	x64.mov_r32_imm32(&e, .RDI, 0)
	x64.syscall(&e)

	msg_bytes := transmute([]u8)msg
	segments := []elf.Executable_Segment{
		{vaddr = SPIKE_CODE_VADDR, data = e.code[:], flags = elf.PF_Read | elf.PF_Execute},
		{vaddr = SPIKE_DATA_VADDR, data = msg_bytes, flags = elf.PF_Read},
	}
	return elf.build_executable(SPIKE_CODE_VADDR, segments)
}
