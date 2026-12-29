import Foundation
import CZlib

// Bodies: each is kept once under its hash, as it is, deflated, or deflated against a shared dictionary, whichever is smallest.
// The file is the same one the Python `post` writes, byte for byte readable by both.

let hashBytes = 12
let dictMax = 32768
let ftsBodyMax = 8192

/// What the first messages are compressed against, until `post train` makes a better one from real mail. The most useful words come last.
let seed = Array((
    "\n- \n\n## \nBy reading only. Nothing built or run. No finding. Verdict Suggested fix: Test: Saved: answers/ "
    + "measured not measured from memory Compose Kotlin Android Linux Apple iPhone iPad Pixel modifier composition "
    + "recomposition LayoutNode Composer.swift .swift .kt Sources/ Tests/ func let var guard return private "
    + "branch commit worktree diff against passed failed suite checked: what I would like checked: "
    + "(low) (medium) (high) git: blob: QUICK: DEEP: please look over the "
).utf8)

func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
func unhex(_ s: String) -> [UInt8]? {
    let c = Array(s.utf8)
    if c.count % 2 != 0 || !c.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) || ($0 >= 65 && $0 <= 70) }) { return nil }
    return stride(from: 0, to: c.count, by: 2).map { UInt8(String(decoding: c[$0..<$0 + 2], as: UTF8.self), radix: 16)! }
}

// ---- BLAKE2b (RFC 7693), with no key

private let iv: [UInt64] = [0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
                            0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179]
private let sigma: [[Int]] = [
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15], [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
    [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4], [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
    [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13], [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
    [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11], [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
    [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5], [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15], [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
]

private func rotr(_ x: UInt64, _ n: UInt64) -> UInt64 { (x >> n) | (x << (64 - n)) }

private func compress(_ h: inout [UInt64], _ block: ArraySlice<UInt8>, _ count: UInt64, last: Bool) {
    var m = [UInt64](repeating: 0, count: 16)
    var i = 0
    for b in block { m[i / 8] |= UInt64(b) << UInt64(8 * (i % 8)); i += 1 }
    var v = h + iv
    v[12] ^= count          // the high half of the count stays 0: no body is that long
    if last { v[14] = ~v[14] }
    func mix(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
        v[a] = v[a] &+ v[b] &+ x; v[d] = rotr(v[d] ^ v[a], 32)
        v[c] = v[c] &+ v[d]; v[b] = rotr(v[b] ^ v[c], 24)
        v[a] = v[a] &+ v[b] &+ y; v[d] = rotr(v[d] ^ v[a], 16)
        v[c] = v[c] &+ v[d]; v[b] = rotr(v[b] ^ v[c], 63)
    }
    for r in 0..<12 {
        let s = sigma[r]
        mix(0, 4, 8, 12, m[s[0]], m[s[1]]); mix(1, 5, 9, 13, m[s[2]], m[s[3]])
        mix(2, 6, 10, 14, m[s[4]], m[s[5]]); mix(3, 7, 11, 15, m[s[6]], m[s[7]])
        mix(0, 5, 10, 15, m[s[8]], m[s[9]]); mix(1, 6, 11, 12, m[s[10]], m[s[11]])
        mix(2, 7, 8, 13, m[s[12]], m[s[13]]); mix(3, 4, 9, 14, m[s[14]], m[s[15]])
    }
    for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
}

func blake2b(_ data: [UInt8], size: Int = hashBytes) -> [UInt8] {
    var h = iv
    h[0] ^= 0x0101_0000 ^ UInt64(size)
    var at = 0
    while data.count - at > 128 {
        compress(&h, data[at..<at + 128], UInt64(at + 128), last: false)
        at += 128
    }
    compress(&h, data[at...], UInt64(data.count), last: true)
    var out: [UInt8] = []
    for word in h { for i in 0..<8 { out.append(UInt8(truncatingIfNeeded: word >> UInt64(8 * i))) } }
    return Array(out.prefix(size))
}

// ---- deflate without a header, as Python's zlib makes it with wbits -15

private func pump(_ z: inout z_stream, _ data: [UInt8], _ step: (inout z_stream) -> Int32) -> [UInt8]? {
    var out: [UInt8] = []
    var input = data
    var chunk = [UInt8](repeating: 0, count: 65536)
    return input.withUnsafeMutableBufferPointer { src -> [UInt8]? in
        z.next_in = src.baseAddress
        z.avail_in = UInt32(src.count)
        while true {
            let code: Int32 = chunk.withUnsafeMutableBufferPointer { dst in
                z.next_out = dst.baseAddress
                z.avail_out = UInt32(dst.count)
                return step(&z)
            }
            out.append(contentsOf: chunk[0..<(chunk.count - Int(z.avail_out))])
            if code == Z_STREAM_END { return out }
            if code != Z_OK && code != Z_BUF_ERROR { return nil }
            if code == Z_BUF_ERROR && z.avail_in == 0 && z.avail_out != 0 { return nil }     // cut short
        }
    }
}

func deflate(_ data: [UInt8], dict: [UInt8]? = nil) -> [UInt8] {
    var z = z_stream()
    guard deflateInit2_(&z, 9, Z_DEFLATED, -15, 9, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return data }
    defer { deflateEnd(&z) }
    if let dict, !dict.isEmpty { deflateSetDictionary(&z, dict, UInt32(dict.count)) }
    return pump(&z, data) { CZlib.deflate(&$0, Z_FINISH) } ?? data
}

func inflate(_ data: [UInt8], dict: [UInt8]? = nil) throws -> [UInt8] {
    var z = z_stream()
    guard inflateInit2_(&z, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Fail("a body can't be unpacked") }
    defer { inflateEnd(&z) }
    if let dict, !dict.isEmpty { inflateSetDictionary(&z, dict, UInt32(dict.count)) }
    guard let out = pump(&z, data, { CZlib.inflate(&$0, Z_NO_FLUSH) }) else { throw Fail("a body can't be unpacked: it is damaged") }
    return out
}

// ---- kept bodies

func newestDict(_ db: Db) throws -> (id: Int, data: [UInt8]) {
    let r = try db.one("select id, data from dicts order by id desc limit 1")!
    return (r[0].int, r[1].blob ?? Array(r[1].text.utf8))
}

/// For the tests: called each time a body is about to be packed.
var onEncode: (() -> Void)?

/// The smallest of: as it is, deflated, deflated against the newest dictionary. `d` is nil, 0 or the dictionary's number.
func encode(_ db: Db, _ data: [UInt8]) throws -> (d: Int?, z: [UInt8]) {
    onEncode?()
    var best: (Int?, [UInt8]) = (nil, data)
    let plain = deflate(data)
    if plain.count < best.1.count { best = (0, plain) }
    let dict = try newestDict(db)
    let with = deflate(data, dict: dict.data)
    if with.count < best.1.count { best = (dict.id, with) }
    return best
}

func putBlob(_ db: Db, _ data: [UInt8]) throws -> [UInt8] {
    let h = blake2b(data)
    try db.writing {        // `train` must not swap the dictionary between packing the body and keeping it
        if try db.one("select 1 from blobs where h = ?", [.blob(h)]) == nil {
            let (d, z) = try encode(db, data)
            try db.run("insert into blobs(h, d, n, z) values (?, ?, ?, ?)", [.blob(h), d.map { .int(Int64($0)) } ?? .null, .int(Int64(data.count)), .blob(z)])
        }
    }
    return h
}

func getBlob(_ db: Db, _ h: [UInt8]) throws -> [UInt8] {
    guard let row = try db.one("select d, z from blobs where h = ?", [.blob(h)]) else { throw Fail("no such body: " + hex(h)) }
    let z = row[1].blob ?? Array(row[1].text.utf8)
    if row[0].isNull { return z }
    if row[0].int == 0 { return try inflate(z) }
    guard let d = try db.one("select data from dicts where id = ?", [row[0]]) else { throw Fail("a body's dictionary is gone: " + hex(h)) }
    return try inflate(z, dict: d[0].blob ?? Array(d[0].text.utf8))
}

func findBlob(_ db: Db, _ prefix: String) throws -> [UInt8] {
    guard let lo = unhex(prefix.count % 2 == 0 ? prefix : String(prefix.dropLast())) else { throw Fail("not a key: " + prefix) }
    let rows = try db.run("select h from blobs where h >= ? order by h limit 50", [.blob(lo)]).compactMap { $0[0].blob }.filter { hex($0).hasPrefix(prefix) }
    if rows.isEmpty { throw Fail("no such key: " + prefix) }
    if rows.count > 1 { throw Fail("more than one key starts with " + prefix) }
    return rows[0]
}

/// Bytes as text, with a mark where they are not UTF-8.
func shown(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }
