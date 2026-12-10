//! mini-loader: loads plugin.so the way glibc's ld.so would, one visible step at a time.
//! Tested with Zig 0.17.1 on x86-64 Linux. Build the plugin first:
//!
//!   gcc -shared -fPIC -O1 -nostdlib -o plugin.so plugin.c
//!
//!   zig run loader.zig                full load
//!   zig run loader.zig -- nozero      skip zeroing .bss: a global starts as garbage
//!   zig run loader.zig -- norelocs    skip relocations: the first pointer used crashes
//!
//! Only uses raw Linux syscalls (std.os.linux), no libc, so nothing is hidden.

const std = @import("std");
const linux = std.os.linux;
const print = std.debug.print;

// ---------------------------------------------------------------------------
// ELF64 structures, straight from the spec (elf.h). `extern struct` gives C
// layout, so these can be laid directly over raw file or memory bytes.
// ---------------------------------------------------------------------------
const Ehdr = extern struct {
    ident: [16]u8,
    type: u16,
    machine: u16,
    version: u32,
    entry: u64,
    phoff: u64, // where the program headers start in the file
    shoff: u64,
    flags: u32,
    ehsize: u16,
    phentsize: u16,
    phnum: u16, // how many program headers
    shentsize: u16,
    shnum: u16,
    shstrndx: u16,
};

// One program header = one instruction to the loader ("map this", "here's the
// dynamic table", "make this read-only after relocating"...).
const Phdr = extern struct {
    type: u32,
    flags: u32, // PF_R | PF_W | PF_X
    offset: u64, // where the bytes are in the file
    vaddr: u64, // where they go in memory (relative to the load base)
    paddr: u64,
    filesz: u64, // bytes stored in the file
    memsz: u64, // bytes needed in memory (memsz > filesz means .bss)
    @"align": u64,
};

const Dyn = extern struct { tag: i64, val: u64 }; // .dynamic: a key/value list
const Sym = extern struct { name: u32, info: u8, other: u8, shndx: u16, value: u64, size: u64 };
const Rela = extern struct { offset: u64, info: u64, addend: i64 }; // "patch this slot"

const PT_LOAD = 1;
const PT_DYNAMIC = 2;
const PT_GNU_RELRO = 0x6474e552;
const PF_X = 1;
const PF_W = 2;
const PF_R = 4;

const DT_NULL = 0;
const DT_PLTRELSZ = 2;
const DT_STRTAB = 5;
const DT_SYMTAB = 6;
const DT_RELA = 7;
const DT_RELASZ = 8;
const DT_JMPREL = 23;
const DT_INIT_ARRAY = 25;
const DT_INIT_ARRAYSZ = 27;
const DT_GNU_HASH = 0x6ffffef5;

const R_X86_64_64 = 1; // slot = symbol + addend
const R_X86_64_GLOB_DAT = 6; // GOT slot = symbol (address of imported data/function)
const R_X86_64_JUMP_SLOT = 7; // PLT's GOT slot = symbol (target of a call)
const R_X86_64_RELATIVE = 8; // slot = load base + addend (no symbol at all)

const SHN_UNDEF = 0;
const STB_WEAK = 2;

// Page math is pure bit masking: a page is 4096 = 0x1000 bytes, so clearing
// the low 12 bits rounds down to a page boundary.
const PAGE: usize = 4096;
fn pageDown(x: usize) usize {
    return x & ~(PAGE - 1);
}
fn pageUp(x: usize) usize {
    return (x + PAGE - 1) & ~(PAGE - 1);
}

// ---------------------------------------------------------------------------
// The "host": symbols we offer to the plugin. In a real process these would
// be exports of the main executable or of libraries loaded earlier.
// ---------------------------------------------------------------------------
var host_calls: c_int = 0;

fn host_log(msg: [*:0]const u8) callconv(.c) void {
    print("        [host_log] {s}\n", .{msg});
}

const Export = struct { name: []const u8, addr: usize };

// Everything the loader learns about the library once it's mapped.
const Lib = struct {
    bias: usize = 0, // add this to any address in the file to get the real address
    symtab: usize = 0,
    strtab: usize = 0,
    gnu_hash: usize = 0,
    rela: usize = 0,
    relasz: usize = 0,
    jmprel: usize = 0,
    pltrelsz: usize = 0,
    init_array: usize = 0,
    init_arraysz: usize = 0,

    fn sym(self: *const Lib, i: usize) Sym {
        return @as([*]const Sym, @ptrFromInt(self.symtab))[i];
    }
    fn str(self: *const Lib, off: u32) []const u8 {
        return std.mem.span(@as([*:0]const u8, @ptrFromInt(self.strtab + off)));
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    var args = init.args.iterate();
    _ = args.next();
    const mode: []const u8 = args.next() orelse "";

    const host = [_]Export{
        .{ .name = "host_log", .addr = @intFromPtr(&host_log) },
        .{ .name = "host_calls", .addr = @intFromPtr(&host_calls) },
    };

    // ---- 0. Read the headers ----------------------------------------------
    const fd_rc = linux.open("plugin.so", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    try check(fd_rc, "open plugin.so");
    const fd: i32 = @intCast(fd_rc);

    var ehdr: Ehdr = undefined;
    try preadAll(fd, std.mem.asBytes(&ehdr), 0);
    if (!std.mem.eql(u8, ehdr.ident[0..4], "\x7fELF")) return error.NotAnElfFile;
    // class 2 = 64-bit, machine 62 = x86-64, type 3 = ET_DYN (shared object / PIE)
    if (ehdr.ident[4] != 2 or ehdr.machine != 62 or ehdr.type != 3) return error.WrongKindOfElf;

    var phdr_buf: [16]Phdr = undefined;
    if (ehdr.phnum > phdr_buf.len) return error.TooManyProgramHeaders;
    const phdrs = phdr_buf[0..ehdr.phnum];
    try preadAll(fd, std.mem.sliceAsBytes(phdrs), ehdr.phoff);

    // ---- 1. Reserve -------------------------------------------------------
    // Segments must keep their distances from each other (code finds data by
    // fixed RIP-relative offsets), so first grab ONE region big enough for
    // all of them, with no permissions at all. Nothing can use it yet.
    var lo: usize = std.math.maxInt(usize);
    var hi: usize = 0;
    for (phdrs) |p| {
        if (p.type != PT_LOAD) continue;
        lo = @min(lo, pageDown(p.vaddr));
        hi = @max(hi, pageUp(p.vaddr + p.memsz));
    }
    const reserved = linux.mmap(null, hi - lo, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    try check(reserved, "reserve");
    var lib = Lib{ .bias = reserved - lo };
    print("\n[1] reserve: {d} KiB of PROT_NONE at 0x{x}  (load bias = 0x{x})\n", .{ (hi - lo) / 1024, reserved, lib.bias });

    // ---- 2. Map segments straight from the file ---------------------------
    // No read()+copy: each segment is mmap'd from plugin.so with MAP_FIXED on
    // top of the reservation. That only works because the linker made
    // offset % 4096 == vaddr % 4096 for every segment.
    print("\n[2] map segments from the file\n", .{});
    for (phdrs) |p| {
        if (p.type != PT_LOAD) continue;
        const start = pageDown(lib.bias + p.vaddr);
        const file_end = lib.bias + p.vaddr + p.filesz;
        const mem_end = lib.bias + p.vaddr + p.memsz;

        if (p.filesz > 0) {
            const rc = linux.mmap(@ptrFromInt(start), pageUp(file_end) - start, protFrom(p.flags), .{ .TYPE = .PRIVATE, .FIXED = true }, fd, @intCast(pageDown(p.offset)));
            try check(rc, "map segment");
        }
        print("    {s}  vaddr 0x{x:0>5}  file 0x{x:0>5}  filesz 0x{x:0>4}  memsz 0x{x:0>4}\n", .{ permStr(p.flags), p.vaddr, p.offset, p.filesz, p.memsz });

        // .bss: memory the program expects to be zero but the file doesn't store.
        if (p.memsz > p.filesz) {
            // The last file page we mapped also contains whatever comes next in
            // the FILE. Those bytes now sit exactly where .bss starts.
            const bss: [*]u8 = @ptrFromInt(file_end);
            print("    .bss is 0x{x} bytes; before zeroing it holds file bytes: \"{s}\"\n", .{ mem_end - file_end, printable(bss[0..@min(8, mem_end - file_end)]) });
            if (!std.mem.eql(u8, mode, "nozero")) {
                // Writing to a MAP_PRIVATE file page triggers copy-on-write:
                // this page stops being shared with the file cache.
                @memset(bss[0 .. pageUp(file_end) - file_end], 0);
            } else print("    (nozero: skipping!)\n", .{});
            // .bss bigger than the rest of that page gets fresh anonymous zero pages.
            if (pageUp(mem_end) > pageUp(file_end)) {
                const rc = linux.mmap(@ptrFromInt(pageUp(file_end)), pageUp(mem_end) - pageUp(file_end), protFrom(p.flags), .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true }, -1, 0);
                try check(rc, "map bss");
            }
        }
    }
    _ = linux.close(fd); // mappings keep the file alive on their own
    showMaps(reserved, reserved + (hi - lo));

    // ---- 3. Read the .dynamic table ---------------------------------------
    // .dynamic is the loader's table of contents: where the symbols, strings,
    // relocations, hash table and constructors are.
    var relro: ?Phdr = null;
    var dyn_addr: usize = 0;
    for (phdrs) |p| {
        if (p.type == PT_DYNAMIC) dyn_addr = lib.bias + p.vaddr;
        if (p.type == PT_GNU_RELRO) relro = p;
    }
    if (dyn_addr == 0) return error.NoDynamicSection;
    const dyn: [*]const Dyn = @ptrFromInt(dyn_addr);
    var i: usize = 0;
    while (dyn[i].tag != DT_NULL) : (i += 1) {
        const v = dyn[i].val;
        switch (dyn[i].tag) {
            DT_SYMTAB => lib.symtab = lib.bias + v,
            DT_STRTAB => lib.strtab = lib.bias + v,
            DT_GNU_HASH => lib.gnu_hash = lib.bias + v,
            DT_RELA => lib.rela = lib.bias + v,
            DT_RELASZ => lib.relasz = v,
            DT_JMPREL => lib.jmprel = lib.bias + v,
            DT_PLTRELSZ => lib.pltrelsz = v,
            DT_INIT_ARRAY => lib.init_array = lib.bias + v,
            DT_INIT_ARRAYSZ => lib.init_arraysz = v,
            else => {},
        }
    }
    print("\n[3] .dynamic: {d} relocations, {d} PLT relocations, {d} constructor(s)\n", .{ lib.relasz / @sizeOf(Rela), lib.pltrelsz / @sizeOf(Rela), lib.init_arraysz / 8 });

    // ---- 4. Relocate and resolve imports ----------------------------------
    if (!std.mem.eql(u8, mode, "norelocs")) {
        print("\n[4] relocate + resolve imports\n", .{});
        try relocate(&lib, relaSlice(lib.rela, lib.relasz), &host);
        try relocate(&lib, relaSlice(lib.jmprel, lib.pltrelsz), &host);
    } else print("\n[4] (norelocs: skipping!)\n", .{});

    // ---- 5. Protect: RELRO ------------------------------------------------
    // The relocated pointers (constructor table, GOT, pointer arrays) are
    // done changing, so lock their pages read-only. Rounds the END down,
    // like ld.so: a page shared with still-writable data stays writable.
    if (relro) |r| {
        const s = pageDown(lib.bias + r.vaddr);
        const e = pageDown(lib.bias + r.vaddr + r.memsz);
        if (e > s) {
            try check(linux.mprotect(@ptrFromInt(s), e - s, .{ .READ = true }), "relro");
            print("\n[5] RELRO: 0x{x}-0x{x} is now read-only\n", .{ s, e });
            showMaps(reserved, reserved + (hi - lo));
        }
    }

    // ---- 6. Run constructors ----------------------------------------------
    print("\n[6] run .init_array\n", .{});
    const inits: [*]const usize = @ptrFromInt(lib.init_array);
    for (0..lib.init_arraysz / 8) |k| {
        print("    calling constructor at 0x{x}\n", .{inits[k]});
        const ctor: *const fn () callconv(.c) void = @ptrFromInt(inits[k]);
        ctor();
    }

    // ---- 7. Look up exports by name and call them --------------------------
    print("\n[7] look up exports (GNU hash table) and call them\n", .{});
    _ = lookup(&lib, "plugin_missing");
    const count_fn: *const fn () callconv(.c) c_int = @ptrFromInt(lookup(&lib, "plugin_init_count") orelse return error.MissingExport);
    const add_fn: *const fn (c_int, c_int) callconv(.c) c_int = @ptrFromInt(lookup(&lib, "plugin_add") orelse return error.MissingExport);
    const greet_fn: *const fn (c_int) callconv(.c) [*:0]const u8 = @ptrFromInt(lookup(&lib, "plugin_greeting") orelse return error.MissingExport);

    print("\n    plugin_init_count() = {d}\n", .{count_fn()});
    print("    plugin_add(40, 2)   = {d}\n", .{add_fn(40, 2)});
    print("    plugin_add(1, 1)    = {d}\n", .{add_fn(1, 1)});
    print("    host_calls (host's own variable, bumped by the plugin) = {d}\n", .{host_calls});
    print("    plugin_greeting(1)  = {s}\n", .{greet_fn(1)});
}

fn relocate(lib: *const Lib, table: []const Rela, host: []const Export) !void {
    for (table) |r| {
        const typ: u32 = @truncate(r.info); // low 32 bits: relocation type
        const sym_idx: u32 = @intCast(r.info >> 32); // high 32 bits: symbol index
        const slot: *usize = @ptrFromInt(lib.bias + r.offset);
        const addend: usize = @bitCast(r.addend);

        switch (typ) {
            R_X86_64_RELATIVE => {
                slot.* = lib.bias +% addend;
                print("    RELATIVE   slot +0x{x}  = base + 0x{x}\n", .{ r.offset, addend });
            },
            R_X86_64_GLOB_DAT, R_X86_64_JUMP_SLOT, R_X86_64_64 => {
                const s = lib.sym(sym_idx);
                const name = lib.str(s.name);
                const target = try resolve(lib, s, name, host);
                slot.* = target +% addend;
                const kind = switch (typ) {
                    R_X86_64_GLOB_DAT => "GLOB_DAT ",
                    R_X86_64_JUMP_SLOT => "JUMP_SLOT",
                    else => "64       ",
                };
                print("    {s}  slot +0x{x}  = {s} (0x{x})\n", .{ kind, r.offset, name, target });
            },
            else => {
                print("    unsupported relocation type {d}\n", .{typ});
                return error.UnsupportedRelocation;
            },
        }
    }
}

// Symbol resolution. Real ld.so walks every loaded object in load order,
// executable first, and the FIRST definition wins, even over the library's
// own copy. That rule is "symbol interposition", and it's what LD_PRELOAD uses.
fn resolve(lib: *const Lib, s: Sym, name: []const u8, host: []const Export) !usize {
    for (host) |e| {
        if (std.mem.eql(u8, e.name, name)) return e.addr;
    }
    if (s.shndx != SHN_UNDEF) return lib.bias + s.value; // defined in the plugin itself
    if (s.info >> 4 == STB_WEAK) return 0; // missing weak symbol: allowed, becomes NULL
    print("    symbol lookup error: undefined symbol: {s}\n", .{name});
    return error.UndefinedSymbol;
}

// GNU hash lookup, the way ld.so answers dlsym(). Layout of .gnu.hash:
//   u32 nbuckets, symoffset, bloom_size, bloom_shift
//   u64 bloom[bloom_size]     bit filter: "definitely absent" in a few instructions
//   u32 buckets[nbuckets]     first symbol index for each hash bucket
//   u32 chain[]               hash of each symbol, low bit = "last in bucket"
fn gnuHash(name: []const u8) u32 {
    var h: u32 = 5381;
    for (name) |c| h = h *% 33 +% c; // djb2: h*33 + c, wrapping at 32 bits
    return h;
}

fn lookup(lib: *const Lib, name: []const u8) ?usize {
    const t: [*]const u32 = @ptrFromInt(lib.gnu_hash);
    const nbuckets = t[0];
    const symoffset = t[1];
    const bloom_size = t[2];
    const bloom_shift: u5 = @intCast(t[3]);
    const bloom: [*]const u64 = @ptrCast(@alignCast(t + 4));
    const buckets = t + 4 + bloom_size * 2;
    const chain = buckets + nbuckets;

    const h = gnuHash(name);
    print("    {s}: hash 0x{x:0>8}", .{ name, h });

    // Bloom filter: two bits picked from the hash must both be set.
    const word = bloom[(h / 64) % bloom_size];
    const bit1: u6 = @intCast(h % 64);
    const bit2: u6 = @intCast((h >> bloom_shift) % 64);
    const mask = (@as(u64, 1) << bit1) | (@as(u64, 1) << bit2);
    if (word & mask != mask) {
        print(" -> bloom filter: definitely not here (no string compares)\n", .{});
        return null;
    }

    var idx = buckets[h % nbuckets];
    if (idx < symoffset) {
        print(" -> empty bucket\n", .{});
        return null;
    }
    while (true) : (idx += 1) {
        const h2 = chain[idx - symoffset];
        // Compare hashes first (cheap), strings only on a match.
        if (h | 1 == h2 | 1 and std.mem.eql(u8, lib.str(lib.sym(idx).name), name)) {
            const addr = lib.bias + lib.sym(idx).value;
            print(" -> bucket {d}, symbol #{d}, at 0x{x}\n", .{ h % nbuckets, idx, addr });
            return addr;
        }
        if (h2 & 1 != 0) break; // end of this bucket's chain
    }
    print(" -> passed bloom filter, but not in chain\n", .{});
    return null;
}

// --- helpers ----------------------------------------------------------------

fn protFrom(flags: u32) linux.PROT {
    return .{ .READ = flags & PF_R != 0, .WRITE = flags & PF_W != 0, .EXEC = flags & PF_X != 0 };
}

fn permStr(flags: u32) [3]u8 {
    return .{
        if (flags & PF_R != 0) 'r' else '-',
        if (flags & PF_W != 0) 'w' else '-',
        if (flags & PF_X != 0) 'x' else '-',
    };
}

fn relaSlice(addr: usize, size: usize) []const Rela {
    if (addr == 0) return &.{};
    return @as([*]const Rela, @ptrFromInt(addr))[0 .. size / @sizeOf(Rela)];
}

fn check(rc: usize, what: []const u8) !void {
    const e = linux.errno(rc);
    if (e != .SUCCESS) {
        print("{s} failed: errno {d}\n", .{ what, @backingInt(e) });
        return error.SyscallFailed;
    }
}

fn preadAll(fd: i32, buf: []u8, off: u64) !void {
    const rc = linux.pread(fd, buf.ptr, buf.len, @intCast(off));
    try check(rc, "pread");
    if (rc != buf.len) return error.ShortRead;
}

var printable_buf: [64]u8 = undefined;
fn printable(bytes: []const u8) []const u8 {
    for (bytes, 0..) |b, k| printable_buf[k] = if (b >= 0x20 and b < 0x7f) b else '.';
    return printable_buf[0..bytes.len];
}

// Print the /proc/self/maps lines inside [lo, hi): the kernel's view.
fn showMaps(lo: usize, hi: usize) void {
    var buf: [1 << 16]u8 = undefined;
    const rc = linux.open("/proc/self/maps", .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const r = linux.read(fd, buf[n..].ptr, buf.len - n);
        if (linux.errno(r) != .SUCCESS or r == 0) break;
        n += r;
    }
    print("    kernel's view (/proc/self/maps):\n", .{});
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        const dash = std.mem.indexOfScalar(u8, line, '-') orelse continue;
        const start = std.fmt.parseInt(usize, line[0..dash], 16) catch continue;
        if (start < lo or start >= hi) continue;
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const range = f.next() orelse "";
        const perms = f.next() orelse "";
        const off = f.next() orelse "";
        _ = f.next();
        _ = f.next();
        const path = f.rest();
        print("      {s}  {s}  file+{s}  {s}\n", .{ range, perms, off, if (path.len == 0) "(anonymous)" else std.fs.path.basename(path) });
    }
}
