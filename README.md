<div align="center">

<img src="docs/assets/octet.svg" alt="Octet — binary wire formats in Blood" width="100%">

**Zero-copy binary wire formats in [Blood](https://blood-lang.org).**

[Quick start](#quick-start) · [Guide](#guide) · [Examples](#examples) · [Development](#development)

</div>

Octet turns binary wire declarations into compile-time readers and writers with zero heap allocation and zero extra buffer copies:

- **Declare each frame once in wire order** as a Blood `service` (`@derive(octet.Layout)`) or tagged `enum` (`@derive(octet.Choice)`).
- **Borrow on read, check before write.** `@derive` generates borrowed `View` types, bounds-checked writers, and exact size calculators at compile time.
- **Let Octet maintain lengths and checksums.** Constants, length prefixes, and checksums fill automatically when you write and verify automatically when you read.
- **Stream untrusted network input safely.** Incomplete buffers fail with `octet.Error.NeedMore { at, missing }`, reporting the exact byte count to the next boundary.

## Quick start

Install [Blood 0.0.28](https://github.com/anomalyco/blood/releases/tag/v0.0.28), create a new project, and add `octet`:

```sh
blood new hello && cd hello
blood pkg add github:SilentBless/octet@v0.3.0 --path pkg/octet
```

Add this PNG `Chunk` definition and test to the end of `main.blood`, then run `blood test`:

```rust
@derive(octet.Layout)
@octet.be
service Chunk {
    @octet.length_of(data, limit: 2147483647) fn length() -> u32
    fn kind() -> [u8; 4]
    fn data() -> [u8]
    @octet.over(kind, data, using: octet.crc32) fn crc() -> u32
}

test "a one-letter edit breaks the CRC" {
    let buf = [0u8; 22]
    let _ = Chunk.write(mut buf, kind: b"tEXt", data: b"Title\x00Cats")?
    let chunk = Chunk.view(buf)?
    assert chunk.length() == 10
    assert std.slice.eq(chunk.data(), b"Title\x00Cats")

    buf[14] = 'B' // Cats -> Bats
    assert (try Chunk.view(buf)) is .Err(.Mismatch { at: 18, .. })
}
```

Here is what happened:

- **`Chunk.write` computes derived fields for you.** You supply `kind` and `data`. Octet checks `buf` capacity and the 2 GiB PNG `limit`, writes the big-endian `length` and CRC-32, and returns a borrowed `Chunk.View`.
- **Readers borrow `buf` without copying.** `Chunk.view` expects one exact chunk and rejects trailing bytes with `Error.Trailing`. For back-to-back frames, `Chunk.read` returns `(view, remaining)` and `Chunk.read_at` advances a `mut u64` offset.
- **`Error.Mismatch` points to the failing field.** Replacing `'C'` with `'B'` leaves the 10-byte length valid, so `Chunk.view` fails at byte `18` where the stored CRC no longer matches `octet.crc32` over `kind` and `data`.
- **Generated code is ordinary Blood.** Run `blood show --expanded hello.Chunk` to inspect `Chunk.Fields`, `Chunk.View`, and every reader and writer that `@derive(octet.Layout)` emitted.

## Guide

### Choosing an operation

`@derive(octet.Layout)` (and `@derive(octet.Embedded)`) generates these methods on a service `T`:

| Method | Signature | When to pick it |
|---|---|---|
| `T.view` | `(src: [u8]) -> T.View` | Parse one frame that must fill `src`. Fails with `Error.Trailing { at }` if extra bytes remain. |
| `T.read` | `(src: [u8]) -> (T.View, [u8])` | Parse the first frame from a stream buffer and return `(view, remaining)`. Fails with `Error.NeedMore { at, missing }` if truncated. |
| `T.read_at` | `(src: [u8], mut at: u64) -> T.View` | Step through frames inside a complete slice. Advances `at` on success and turns inner `NeedMore` into `Error.InvalidLength { at }`. |
| `T.write` | `(mut dst: [u8], fields: T.Fields) -> T.View` | Write a frame into `dst` and get back a borrowed `T.View` over the written bytes. |
| `T.encode` | `(mut dst: [u8], fields: T.Fields) -> u64` | Write a frame into `dst` when you only need the written byte count. |
| `T.append` | `(mut dst: Vec<u8>, fields: T.Fields) -> u64` | Append a frame to a `Vec<u8>`. Restores `dst` to its original length on error. |
| `T.write_with` | `(mut dst: [u8], fields: T.Header, fill: (mut [u8]) -> u64) -> u64` | *(Requires `@derive(octet.Fill)`)* Fill the final `[u8]` slice directly inside `dst`, then write headers and trailers around it. |
| `T.size` | `(fields: T.Fields) -> u64` | Measure the encoded byte count and check length limits without writing bytes or running `@octet.validate` callbacks. |

Every operation fails with `octet.Error` plus any custom `Codec`, validator, or `fill` closure errors. Writers accept named input fields directly (`Chunk.encode(mut dst, kind: b"IEND", data: b"")`) or a `T.Fields` struct literal. When a `Fill` layout has no other input fields, `T.write_with` omits `fields: T.Header`. Every `T.View` also provides `view.bytes() -> [u8]` for the full frame slice.

### Bit fields and 24/48-bit integers

Set `@octet.be` or `@octet.le` on the service (or override byte order on individual fields). Consecutive `@octet.bits(width: N)` fields on `u8`, `u16`, `u32`, or `u64` pack from the most significant bit down into a whole 1-to-8-byte integer group. `octet.U24` (`0..=0xff_ffff`) and `octet.U48` (`0..=0xffff_ffff_ffff`) encode 3-byte and 6-byte unsigned integers and return `u32` and `u64` from `View` getters.

```rust
@derive(octet.Layout)
@octet.be
service MuxFrame {
    @octet.length_of(payload) fn length() -> octet.U24
    fn kind() -> u8
    fn flags() -> u8
    @octet.bits(width: 1) @octet.constant(value: 0) fn reserved() -> u8
    @octet.bits(width: 31) fn stream_id() -> u32
    fn payload() -> [u8]
}
```

If a caller passes an out-of-range bit value or `U24`/`U48` integer (such as `stream_id: 0x8000_0000`), writing fails upfront with `Error.TooLong { length, limit }` before touching `dst`. When a header field counts scaled words instead of bytes (such as IPv4 `ihl`), use `@octet.count_of(options, unit: 4, bias: 5)`. Checksums can select ranges with `@octet.over(...)`, `@octet.before_self(...)`, or `@octet.except(self, payload, ...)` using `octet.crc32`, `octet.internet_checksum`, or your own function (`using:` or fallible `try_using:`).

### Trailing slices and in-place writes

Inside an already-delimited frame, mark the final variable `[u8]` field with `@octet.rest` (or `@octet.rest(limit: N)`) to claim every byte before a fixed-width trailer such as a 16-byte AEAD tag.

Add `@derive(octet.Fill)` alongside `octet.Layout` or `octet.Embedded` when you want to encrypt or compress directly into the destination buffer instead of allocating a temporary slice. The prefix before that slice must have fixed width. `write_with` hands your closure the writable window (reserving the header, any fixed suffix, and `limit`) and patches lengths and checksums once your closure returns how many bytes it wrote:

```rust
@derive(octet.Layout)
service SealedBody {
    @octet.rest(limit: 16384) fn ciphertext() -> [u8]
    fn tag() -> [u8; 16]
}

@derive(octet.Layout, octet.Fill)
@octet.be
service OuterRecord {
    fn kind() -> u8
    @octet.length_of(payload, limit: 16400) fn length() -> u16
    fn payload() -> [u8]
}

test "seal in place and split ciphertext from its 16-byte AEAD tag" {
    let dst = [0u8; 32]
    let n = OuterRecord.write_with(mut dst, kind: 23) { mut out =>
        let ct = std.slice.copy_bytes(mut out, b"ciphertext")
        let mac = std.slice.copy_bytes(mut out[ct..], b"0123456789abcdef")
        ct + mac
    }?
    let rec = OuterRecord.view(dst[..n])?
    let body = SealedBody.view(rec.payload())?
    assert std.slice.eq(body.ciphertext(), b"ciphertext")
    assert std.slice.eq(body.tag(), b"0123456789abcdef")
}
```

### Tagged enums and prefix trees

`@derive(octet.Choice)` encodes non-generic enums with explicit wire tags (`tag_bytes`: `1`, `2`, or `4`, default `1`) in `@octet.Choice(be)` or `@octet.Choice(le)` byte order. Variants can be unit cases or carry positional fixed-width fields: scalars, `octet.U24`, `octet.U48`, and non-empty `[u8; N]` arrays.

Add `framed` on the enum for a 1-byte payload length (`0..=255`) after the tag, or set `length_bytes` (`1`, `2`, `3`, or `4`) for wider length prefixes such as 16-bit extensions or 24-bit (`U24`) handshake frames. In a framed `Choice`, known variants may end with a trailing `[u8]` slice and one `@octet.Choice(unknown)` fallback `(Tag, [u8])` may borrow unrecognized tags without losing framing or allocating. Call `view`, `read`, `read_at`, `decode`, `write`, `append`, and `size` on the enum directly, or embed it inside a `Layout`:

```rust
@derive(Copy, octet.Choice)
@octet.Choice(be, tag_bytes: 2, length_bytes: 2)
enum Extension {
    @octet.Choice(tag: 0x002b) Cookie([u8; 8])
    @octet.Choice(tag: 0x0033) KeyShare(u16, [u8])
    @octet.Choice(unknown) Unknown(u16, [u8])
}
```

For prefix-encoded bytecode or expression trees, pass `decode` to `octet.choice.walk` with a caller-owned `[octet.choice.Frame<T>]` slice and a maximum depth. `walk` visits nodes in post-order without recursion or heap allocation, rebases decode offsets to `src`, and fails with `Error.TooDeep` if input exceeds `limit` or `stack.len`:

```rust
@derive(Copy, octet.Choice)
@octet.Choice(le)
enum Op {
    @octet.Choice(tag: 1) Lit(i32)
    @octet.Choice(tag: 2) Neg
    @octet.Choice(tag: 3) Add
}

fn arity(op: Op) -> u64 {
    match op { .Lit(_) => 0, .Neg => 1, .Add => 2 }
}

test "evaluate Add(Lit(10), Neg(Lit(3))) in bounded stack space" {
    let expr = b"\x03\x01\x0a\x00\x00\x00\x02\x01\x03\x00\x00\x00"
    let stack = [octet.choice.Frame.new(Op.Add); 8]
    let vals = [0i32; 8]
    let top = 0u64
    let used = octet.choice.walk(expr, mut stack, 8, Op.decode, arity) { op =>
        match op {
            .Lit(v) => { vals[top] = v; top += 1 }
            .Neg => vals[top - 1] = -vals[top - 1]
            .Add => { vals[top - 2] += vals[top - 1]; top -= 1 }
        }
    }?
    assert used == expr.len && vals[0] == 7
}
```

### Scalar slices, record sequences, varints, and nested layouts

- **Scalar slices and record sequences:** Write `fn words() -> [u16]` (or any multi-byte scalar `[i16]`, `[u32]`, `[i32]`, `[u64]`, `[i64]`, `[f32]`, `[f64]`) to read a zero-copy endian `octet.Slice<T>` (`len`, `get`, `at`, `contains`, `iter`, `to_vec`) and write from `[T]`. Write `fn items() -> [Child.View]` (for an `@derive(octet.Embedded)` child) or `fn ops() -> [MyChoice]` to validate every element on read into an allocation-free `octet.Seq<T>` (`len`, `for_each`, `Child.at(seq, i)`, `Child.next(mut iter)`) and write directly from `[Child.Fields]` or `[MyChoice]`. Both `@octet.length_of` (byte-bounded) and `@octet.count_of` (element-counted, even for variable-length records) accept `min:` and `limit:`, as does `@octet.rest`.
- **Built-in varints:** Use `octet.Uleb128` (`u64`), `octet.Sleb128` (`i64`), `octet.ZigZag` (`i64`), and `octet.Varint62` (`u64`, 2-bit MSB length prefix in `1`, `2`, `4`, or `8` big-endian bytes) directly as field types. Both `octet.Uleb128` and `octet.Varint62` can drive `@octet.length_of`.
- **Custom codecs:** Define a `@derive(Copy)` marker struct with `priv binding: octet.Binding<In, Out, E>` (where `E` is an error enum) and implement `octet.Codec<In, Out, E>`. `In` and `Out` may differ, and any `Codec<u64, u64, E>` works in `@octet.length_of`.
- **Nested layouts:** Derive `@derive(octet.Embedded)` on a child service when it fails only with `octet.Error`, then write `fn child() -> Child.View` in the parent. If a child can raise another error enum (from a custom `Codec` or `@octet.validate(using: fn)`), derive `@derive(octet.Layout)` on the child and bind it in the parent with `@octet.nested(read: Child.read, write: Child.encode, size: Child.size)`.

```rust
@derive(Copy)
struct PrefixVarint {
    priv binding: octet.Binding<u64, u64, octet.Error>
}

impl octet.Codec<u64, u64, octet.Error> for PrefixVarint {
    fn size(value: u64) -> Result<u64, octet.Error> {
        if value <= 63 { return .Ok(1) }
        if value <= 16383 { return .Ok(2) }
        if value <= 1073741823 { return .Ok(4) }
        if value <= 0x3fff_ffff_ffff_ffff { return .Ok(8) }
        .Err(.Overflow)
    }

    fn write(mut dst: [u8], value: u64) -> Result<u64, octet.Error> {
        let width = PrefixVarint.size(value)?
        if dst.len < width { return .Err(.NoSpace { required: width }) }
        match width {
            1 => dst[0] = value.to_u8()
            2 => std.bytes.store_u16_be_slice(mut dst, 0, (value | 0x4000).to_u16())
            4 => std.bytes.store_u32_be_slice(mut dst, 0, (value | 0x8000_0000).to_u32())
            _ => std.bytes.store_u64_be_slice(mut dst, 0, value | 0xc000_0000_0000_0000)
        }
        .Ok(width)
    }

    fn read(src: [u8]) -> Result<(u64, u64), octet.Error> {
        if src.len == 0 { return .Err(.NeedMore { at: 0, missing: 1 }) }
        let width = 1u64 << (src[0] >> 6).to_u64()
        if src.len < width { return .Err(.NeedMore { at: src.len, missing: width - src.len }) }
        let value = match width {
            1 => (src[0] & 0x3f).to_u64()
            2 => (std.bytes.load_u16_be(src, 0) & 0x3fff).to_u64()
            4 => (std.bytes.load_u32_be(src, 0) & 0x3fff_ffff).to_u64()
            _ => std.bytes.load_u64_be(src, 0) & 0x3fff_ffff_ffff_ffff
        }
        .Ok((value, width))
    }
}

@derive(octet.Embedded)
service StreamData {
    fn stream_id() -> octet.Uleb128
    @octet.length_of(data, limit: 4096) fn length() -> PrefixVarint
    fn data() -> [u8]
}

@derive(Copy)
enum PortError { Privileged }

fn non_privileged(port: u16) fails { PortError } {
    if port < 1024 { fail .Privileged }
}

@derive(octet.Layout)
@octet.be
service Endpoint {
    fn host() -> [u8; 4]
    @octet.validate(using: non_privileged) fn port() -> u16
}

@derive(octet.Layout)
service Packet {
    fn frame() -> StreamData.View
    @octet.nested(read: Endpoint.read, write: Endpoint.encode, size: Endpoint.size)
    fn origin() -> Endpoint.View
}
```

### Streaming I/O and bounded sub-slices

Separate **outer stream buffers** (where more bytes can still arrive from a socket) from **bounded inner payloads** (where the outer frame is already complete):

- **On the outer stream**, call `read` (or `view` when feeding exact `missing` chunks) and catch `octet.Error.NeedMore { missing, .. }`. `missing` advances one checked boundary at a time (first the length field, then any prelude CRC, then the body), so oversized lengths (`Error.TooLong`) or bad prelude checksums fail before you read a large payload.
- **Inside a complete payload**, use `Child.read_at(payload, mut at)` for repeated layouts or `Choice` values, and `octet.Cursor` (`Cursor.new`, `decode`, `take`, `skip`, `remaining`, `pos`, `rest`, `is_empty`) for varints and raw slices. Both rebase offsets to `payload` and convert inner `NeedMore` into `Error.InvalidLength { at }`, so a truncated inner item rejects the packet instead of stalling your socket loop.

```rust
@derive(octet.Layout)
@octet.be
service Envelope {
    @octet.total_length(limit: 65536) fn total() -> u32
    @octet.before_self(using: octet.crc32) fn prelude_crc() -> u32
    fn payload() -> [u8]
}

@derive(octet.Layout)
service HeaderEntry {
    @octet.length_of(name) fn name_len() -> u8
    fn name() -> [u8]
}

fn count_entries(payload: [u8]) -> u64 fails { octet.Error } {
    let at = 0u64
    let count = 0u64
    while at < payload.len {
        let _ = HeaderEntry.read_at(payload, mut at)?
        count += 1
    }
    count
}

fn next_blob(mut cur: octet.Cursor) -> [u8] from {cur} fails { octet.Error } {
    let len = cur.decode(octet.Uleb128.decode)?
    cur.take(len)?
}

fn next_envelope(mut buf: std.bytes.Bytes) -> Envelope.View from {buf} needs { std.sys.Stdio } fails { octet.Error, std.sys.IoError } {
    loop {
        return Envelope.view(buf) catch {
            octet.Error.NeedMore { missing, .. } => {
                if std.sys.Stdio.read_in_max(mut buf, missing)? == 0 {
                    fail .InvalidLength { at: buf.len() }
                }
                continue
            }
            _ => ?
        }
    }
}
```

## Examples

Run the included programs from the root of this repository:

- **[`examples/png.blood`](examples/png.blood)** writes an 8×8 indexed PNG of the letter *O* (109 bytes) to standard output using `@octet.constant` IHDR fields and `Chunk.append`:

  ```sh
  blood run examples.png.main > octet.png
  ```

- **[`examples/s3.blood`](examples/s3.blood)** streams an AWS S3 Select EventStream response from [`examples/select.events`](examples/select.events). It reads up to `NeedMore.missing` bytes per step, checks both prelude and message CRCs, parses headers with `StringHeader.read_at`, and prints the CSV payload intact even though the `í` in *Reykjavík* splits across two `Records` frames:

  ```sh
  blood run examples.s3.main < examples/select.events
  ```

  ```text
  city,temperature
  Reykjavík,4
  Kyoto,17
  ```

Browse [`tests/wire`](tests/wire) for more complete wire formats, including IPv4 headers with options and RFC 1071 checksums, DNS and gRPC frames, Telegram TL codecs, and MTProto nested messages.

## Development

Run the compiler check, linter, release test suite, and allocation-free property tests with:

```sh
make check
```

If `blood` is not on your `PATH`, pass `BLOOD=/path/to/blood make check`.

Octet is released under the [MIT License](LICENSE).
