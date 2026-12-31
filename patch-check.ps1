# patch-check.ps1
# Reads the security patch level of an OTA package and, optionally, compares it
# with a recovery image. Works in Windows PowerShell 5.1+ and PowerShell 7.
#
# Recovery images:
#   - recovery.img / boot.img (header "ANDROID!", e.g. tucana): Android version and
#     patch level are read from the image header.
#     Samsung images built with "mkbootimg --dt" (e.g. jackpotlte) keep the DT size where
#     newer headers keep the header version; they are read as header v0.
#   - vendor_boot.img (header "VNDRBOOT", e.g. bramble): the kernel modules in the
#     ramdisk are compared with the ROM kernel, because vendor_boot is used for the
#     normal Android boot as well; this comparison gives the verdict. The clang version
#     of the modules is compared with the kernel banner too: the same release string
#     built with another compiler is a rebuilt kernel. Android version and patch level
#     from prop.default decide the DECRYPT line.
#     With an A/B package (-Zip), the script also reads the payload.bin manifest and says
#     what a ROM install leaves in vendor_boot (ROM INSTALL line): the LineageOS Updater
#     and OrangeFox both write the package to the inactive slot.
#
# Supported inputs:
#   - A-only OTA zip with boot.img at its root (tucana, most retrofit devices)
#   - A/B OTA zip with payload.bin (full packages; read directly, no payload tool and no
#     temporary space needed)
#   - A bare payload.bin
#   - A boot.img you extracted yourself (e.g. with Multi Image Kitchen) via -BootImg
#
# fstab (boot and recovery images with header v0-v2): the /data line is read from the ROM
# boot ramdisk (first stage fstab) and from the recovery ramdisk (recovery.fstab). The
# ROM fstab line and the Recovery fstab line show the fscrypt policy and whether metadata
# encryption is used. A different policy means the recovery cannot decrypt /data. Without
# metadata encryption, placeholder patch values in the recovery (2099-12, as in many
# TWRP/OrangeFox trees, e.g. beryllium) are reported as intentional instead of as a rebuild.
# With metadata encryption, placeholder values are reported as a match only for devices
# where that was measured ($PlaceholderMetadataMeasured, e.g. gts7xlwifi on LineageOS 24).

# Device: the OTA metadata (pre-device) is compared with the recovery. A bare boot.img or
# payload.bin names no device; then the script says that the device was not compared and does
# not print a plain match, because another device's recovery can have the same values.
#
# Recovery images that do not decrypt /data (listed in $NoDecrypt below, e.g. jackpotlte) do
# not depend on the ROM's patch level or kernel. For them -RecoveryImg alone is enough.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File patch-check.ps1 -Zip <ota.zip> [-RecoveryImg <recovery.img>]
#   powershell -ExecutionPolicy Bypass -File patch-check.ps1 -BootImg <boot.img> [-RecoveryImg <recovery.img>]
#   powershell -ExecutionPolicy Bypass -File patch-check.ps1 -RecoveryImg <recovery.img>
# -RecoveryImg also accepts an OrangeFox installer zip; the image inside it is checked.
# Optional: -SaveTo <folder>: also writes the package's unpatched boot.img, init_boot.img,
#           vendor_boot.img and dtbo.img (those it has) to that folder. Each is checked
#           against the SHA-256 in the package. Existing files are not overwritten.
# -PayloadTool, -GoDumper, -MikDir and -WorkDir of earlier versions are accepted and ignored.

param(
  [string]$Zip,
  [string]$BootImg,
  [string]$RecoveryImg,
  [string]$SaveTo,
  [string]$PayloadTool, [string]$GoDumper, [string]$MikDir, [string]$WorkDir   # no longer used
)

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# Devices whose released recovery images do not decrypt /data (ro.product.device in the
# recovery ramdisk). Their images do not depend on the ROM's security patch or kernel.
$NoDecrypt = @{
  'jackpotlte' = 'Samsung Galaxy A8 2018 (SM-A530F), built for the Treble partition layout (physical SYSTEM, VENDOR, PRODUCT, ODM)'
}

if (-not ([System.Management.Automation.PSTypeName]'FoxUnpack3').Type) {
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.IO.Compression;
public static class FoxUnpack3 {
  static void Grow(ref byte[] b, int need) {
    if (need <= b.Length) return;
    int n = b.Length * 2; while (n < need) n *= 2;
    Array.Resize(ref b, n);
  }
  static int Block(byte[] src, int ip, int end, ref byte[] dst, int op) {
    while (ip < end) {
      int token = src[ip++];
      int lit = token >> 4;
      if (lit == 15) { int b; do { b = src[ip++]; lit += b; } while (b == 255); }
      Grow(ref dst, op + lit);
      Buffer.BlockCopy(src, ip, dst, op, lit); ip += lit; op += lit;
      if (ip >= end) break;
      int off = src[ip] | (src[ip + 1] << 8); ip += 2;
      if (off == 0) throw new Exception("LZ4: zero offset");
      int ml = token & 15;
      if (ml == 15) { int b; do { b = src[ip++]; ml += b; } while (b == 255); }
      ml += 4;
      Grow(ref dst, op + ml);
      int m = op - off;
      if (off >= ml) { Buffer.BlockCopy(dst, m, dst, op, ml); op += ml; }
      else { for (int i = 0; i < ml; i++) dst[op++] = dst[m + i]; }
    }
    return op;
  }
  // LZ4 legacy, LZ4 frame, LZMA (.lzma), gzip or uncompressed data.
  public static byte[] Decompress(byte[] src, int start, int len) {
    int end = start + len;
    if (len >= 4 && src[start] == 0x02 && src[start + 1] == 0x21 && src[start + 2] == 0x4C && src[start + 3] == 0x18) {
      byte[] dst = new byte[Math.Max(len * 3, 1 << 20)]; int op = 0; int ip = start + 4;
      while (ip + 4 <= end) {
        uint n = BitConverter.ToUInt32(src, ip);
        if (n == 0x184C2102) { ip += 4; continue; }
        if (n == 0 || ip + 4 + n > end) break;
        op = Block(src, ip + 4, ip + 4 + (int)n, ref dst, op);
        ip += 4 + (int)n;
      }
      Array.Resize(ref dst, op); return dst;
    }
    if (len >= 4 && src[start] == 0x04 && src[start + 1] == 0x22 && src[start + 2] == 0x4D && src[start + 3] == 0x18) {
      int ip = start + 4; int flg = src[ip]; ip += 2;
      if ((flg & 0x08) != 0) ip += 8;
      if ((flg & 0x01) != 0) ip += 4;
      ip += 1;
      bool bsum = (flg & 0x10) != 0;
      byte[] dst = new byte[Math.Max(len * 3, 1 << 20)]; int op = 0;
      while (ip + 4 <= end) {
        uint n = BitConverter.ToUInt32(src, ip); ip += 4;
        if (n == 0) break;
        int sz = (int)(n & 0x7FFFFFFF);
        if ((n & 0x80000000u) != 0) { Grow(ref dst, op + sz); Buffer.BlockCopy(src, ip, dst, op, sz); op += sz; }
        else op = Block(src, ip, ip + sz, ref dst, op);
        ip += sz; if (bsum) ip += 4;
      }
      Array.Resize(ref dst, op); return dst;
    }
    if (FoxLzma.IsLzma(src, start, len)) return FoxLzma.Decode(src, start, len);
    if (len >= 2 && src[start] == 0x1F && src[start + 1] == 0x8B) {
      using (var ms = new MemoryStream(src, start, len))
      using (var gz = new GZipStream(ms, CompressionMode.Decompress))
      using (var o = new MemoryStream()) { gz.CopyTo(o); return o.ToArray(); }
    }
    byte[] r = new byte[len]; Buffer.BlockCopy(src, start, r, 0, len); return r;
  }
  // Returns the release from the kernel banner ("Linux version <release> (").
  public static string KernelRelease(byte[] k) {
    byte[] pat = System.Text.Encoding.ASCII.GetBytes("Linux version ");
    for (int i = 0; i + pat.Length + 2 < k.Length; i++) {
      int j = 0; while (j < pat.Length && k[i + j] == pat[j]) j++;
      if (j < pat.Length) continue;
      int s = i + pat.Length;
      if (k[s] < (byte)'0' || k[s] > (byte)'9') continue;
      int e = s; while (e < k.Length && k[e] != (byte)' ' && k[e] != 0) e++;
      if (e + 1 < k.Length && k[e] == (byte)' ' && k[e + 1] == (byte)'(')
        return System.Text.Encoding.ASCII.GetString(k, s, e - s);
    }
    return null;
  }
  // Returns the clang version named in the kernel banner, or null.
  public static string KernelCompiler(byte[] k) {
    byte[] pat = System.Text.Encoding.ASCII.GetBytes("Linux version ");
    byte[] cv = System.Text.Encoding.ASCII.GetBytes("clang version ");
    for (int i = 0; i + pat.Length + 2 < k.Length; i++) {
      int j = 0; while (j < pat.Length && k[i + j] == pat[j]) j++;
      if (j < pat.Length) continue;
      int s = i + pat.Length;
      if (k[s] < (byte)'0' || k[s] > (byte)'9') continue;
      int end = Math.Min(k.Length - cv.Length, s + 400);
      for (int q = s; q < end; q++) {
        int t = 0; while (t < cv.Length && k[q + t] == cv[t]) t++;
        if (t < cv.Length) continue;
        int a = q + cv.Length, b = a;
        while (b < k.Length && ((k[b] >= (byte)'0' && k[b] <= (byte)'9') || k[b] == (byte)'.')) b++;
        return b > a ? System.Text.Encoding.ASCII.GetString(k, a, b - a) : null;
      }
      return null;
    }
    return null;
  }
  public static bool Contains(byte[] data, int start, int len, byte[] pat) {
    int last = start + len - pat.Length;
    for (int i = start; i <= last; i++) {
      int j = 0; while (j < pat.Length && data[i + j] == pat[j]) j++;
      if (j == pat.Length) return true;
    }
    return false;
  }
}
// LZMA ("alone" / .lzma) decoder, ported from the public domain LzmaSpec.cpp
// reference decoder by Igor Pavlov. C# 5 compatible (Windows PowerShell 5.1 Add-Type).
public static class FoxLzma {
  sealed class Dec {
    byte[] src; int ip, end;
    uint range, code;
    byte[] outb; int op;
    public Dec(byte[] s, int start, int len) { src = s; ip = start; end = start + len; }
    byte Next() { if (ip >= end) throw new Exception("LZMA: unexpected end of input"); return src[ip++]; }
    void InitRange() {
      if (Next() != 0) throw new Exception("LZMA: bad range coder start");
      code = 0; range = 0xFFFFFFFF;
      for (int i = 0; i < 4; i++) code = (code << 8) | Next();
      if (code == range) throw new Exception("LZMA: bad range coder start");
    }
    void Normalize() { if (range < (1u << 24)) { range <<= 8; code = (code << 8) | Next(); } }
    int Bit(ushort[] p, int i) {
      uint v = p[i];
      uint bound = (range >> 11) * v;
      int symbol;
      if (code < bound) { v += ((1u << 11) - v) >> 5; range = bound; symbol = 0; }
      else { v -= v >> 5; code -= bound; range -= bound; symbol = 1; }
      p[i] = (ushort)v;
      Normalize();
      return symbol;
    }
    uint Direct(int numBits) {
      uint res = 0;
      do {
        range >>= 1; code -= range;
        uint t = 0 - (code >> 31);
        code += range & t;
        if (code == range) throw new Exception("LZMA: corrupted data");
        Normalize();
        res <<= 1; res += t + 1;
      } while (--numBits > 0);
      return res;
    }
    int Tree(ushort[] p, int b, int numBits) {
      int m = 1;
      for (int i = 0; i < numBits; i++) m = (m << 1) + Bit(p, b + m);
      return m - (1 << numBits);
    }
    int TreeRev(ushort[] p, int b, int numBits) {
      int m = 1, sym = 0;
      for (int i = 0; i < numBits; i++) { int bit = Bit(p, b + m); m <<= 1; m += bit; sym |= bit << i; }
      return sym;
    }
    static ushort[] Probs(int n) { ushort[] p = new ushort[n]; for (int i = 0; i < n; i++) p[i] = 1024; return p; }

    // length decoder: [0] choice, [1] choice2, [2..] low (16 x 8), mid (16 x 8), high (256)
    int Len(ushort[] p, int posState) {
      if (Bit(p, 0) == 0) return Tree(p, 2 + posState * 8, 3);
      if (Bit(p, 1) == 0) return 8 + Tree(p, 2 + 128 + posState * 8, 3);
      return 16 + Tree(p, 2 + 256, 8);
    }
    void Put(byte b) {
      if (op == outb.Length) Array.Resize(ref outb, outb.Length * 2);
      outb[op++] = b;
    }

    public byte[] Run() {
      int d = Next();
      if (d >= 9 * 5 * 5) throw new Exception("LZMA: bad properties");
      int lc = d % 9; d /= 9; int lp = d % 5; int pb = d / 5;
      uint dictSize = 0;
      for (int i = 0; i < 4; i++) dictSize |= (uint)Next() << (8 * i);
      if (dictSize < 4096) dictSize = 4096;
      ulong unpackSize = 0; bool sizeKnown = false;
      for (int i = 0; i < 8; i++) { byte b = Next(); if (b != 0xFF) sizeKnown = true; unpackSize |= (ulong)b << (8 * i); }
      outb = new byte[sizeKnown ? (int)unpackSize : Math.Max((end - ip) * 3, 1 << 20)];
      InitRange();

      ushort[] lit = Probs(0x300 << (lc + lp));
      ushort[] isMatch = Probs(12 << 4), isRep = Probs(12), isRepG0 = Probs(12), isRepG1 = Probs(12), isRepG2 = Probs(12), isRep0Long = Probs(12 << 4);
      ushort[] posSlot = Probs(4 << 6), posDec = Probs(1 + 128 - 14), align = Probs(1 << 4);
      ushort[] lenDec = Probs(2 + 256 + 256), repLenDec = Probs(2 + 256 + 256);
      uint rep0 = 0, rep1 = 0, rep2 = 0, rep3 = 0;
      int state = 0;
      int pbMask = (1 << pb) - 1, lpMask = (1 << lp) - 1;

      for (;;) {
        if (sizeKnown && (ulong)op == unpackSize && code == 0) break;
        int posState = op & pbMask;
        if (Bit(isMatch, (state << 4) + posState) == 0) {
          if (sizeKnown && (ulong)op == unpackSize) throw new Exception("LZMA: data after end");
          int prev = op > 0 ? outb[op - 1] : 0;
          int b0 = 0x300 * (((op & lpMask) << lc) + (prev >> (8 - lc)));
          int sym = 1;
          if (state >= 7) {
            int matchByte = outb[op - (int)rep0 - 1];
            do {
              int matchBit = (matchByte >> 7) & 1; matchByte <<= 1;
              int bit = Bit(lit, b0 + ((1 + matchBit) << 8) + sym);
              sym = (sym << 1) | bit;
              if (matchBit != bit) break;
            } while (sym < 0x100);
          }
          while (sym < 0x100) sym = (sym << 1) | Bit(lit, b0 + sym);
          Put((byte)(sym - 0x100));
          state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6);
          continue;
        }
        int len;
        if (Bit(isRep, state) != 0) {
          if (op == 0) throw new Exception("LZMA: rep at start");
          if (Bit(isRepG0, state) == 0) {
            if (Bit(isRep0Long, (state << 4) + posState) == 0) {
              state = state < 7 ? 9 : 11;
              Put(outb[op - (int)rep0 - 1]);
              continue;
            }
          } else {
            uint dist;
            if (Bit(isRepG1, state) == 0) dist = rep1;
            else {
              if (Bit(isRepG2, state) == 0) dist = rep2;
              else { dist = rep3; rep3 = rep2; }
              rep2 = rep1;
            }
            rep1 = rep0; rep0 = dist;
          }
          len = Len(repLenDec, posState);
          state = state < 7 ? 8 : 11;
        } else {
          rep3 = rep2; rep2 = rep1; rep1 = rep0;
          len = Len(lenDec, posState);
          state = state < 7 ? 7 : 10;
          int lenState = len > 3 ? 3 : len;
          int slot = Tree(posSlot, lenState << 6, 6);
          if (slot < 4) rep0 = (uint)slot;
          else {
            int nd = (slot >> 1) - 1;
            uint dist = (uint)((2 | (slot & 1)) << nd);
            if (slot < 14) dist += (uint)TreeRev(posDec, (int)dist - slot, nd);
            else { dist += Direct(nd - 4) << 4; dist += (uint)TreeRev(align, 0, 4); }
            rep0 = dist;
          }
          if (rep0 == 0xFFFFFFFF) {
            if (code != 0) throw new Exception("LZMA: bad end marker");
            break;
          }
          if (sizeKnown && (ulong)op == unpackSize) throw new Exception("LZMA: data after end");
          if (rep0 >= dictSize || rep0 >= (uint)op) throw new Exception("LZMA: bad distance");
        }
        len += 2;
        int from = op - (int)rep0 - 1;
        for (int i = 0; i < len; i++) {
          if (sizeKnown && (ulong)op == unpackSize) throw new Exception("LZMA: match past end");
          Put(outb[from + i]);
        }
      }
      Array.Resize(ref outb, op);
      return outb;
    }
  }

  // .lzma "alone" header: properties byte (lc/lp/pb) followed by the dictionary size.
  public static bool IsLzma(byte[] s, int start, int len) {
    return len >= 13 && s[start] == 0x5D && s[start + 1] == 0x00 && s[start + 2] == 0x00;
  }
  public static byte[] Decode(byte[] s, int start, int len) { return new Dec(s, start, len).Run(); }
}
'@
}

if (-not ([System.Management.Automation.PSTypeName]'FoxPayload2').Type) {
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Collections.Generic;
using System.Security.Cryptography;
using System.Text;

// Reader for A/B payload.bin (update_engine format): partition names from the manifest, and
// whole partition images, without an external payload tool. The stream is only read forward,
// so payload.bin can be read inside the OTA zip and needs no temporary space.
// Handles full packages: REPLACE (0), REPLACE_BZ (1), ZERO (6), DISCARD (7), REPLACE_XZ (8).
// C# 5 compatible (Windows PowerShell 5.1 Add-Type).
public sealed class FoxPartition {
  public string Name; public long Size; public byte[] Hash; public byte[] Data;
  internal List<FoxOp> Ops = new List<FoxOp>();
}
public sealed class FoxOp {
  internal FoxPartition Part; internal int Type; internal long Off, Len; internal List<long> Ext = new List<long>();
}
public static class FoxPayload2 {
  static byte[] ReadN(Stream s, long n) {
    byte[] b = new byte[n]; long r = 0;
    while (r < n) { int k = s.Read(b, (int)r, (int)Math.Min(n - r, 1 << 20)); if (k <= 0) throw new EndOfStreamException("payload.bin is incomplete"); r += k; }
    return b;
  }
  static ulong BE(byte[] b, int o, int n) { ulong v = 0; for (int i = 0; i < n; i++) v = (v << 8) | b[o + i]; return v; }
  static ulong Var(byte[] b, ref int p) {
    ulong v = 0; int sh = 0;
    while (true) { byte x = b[p++]; v |= (ulong)(x & 0x7F) << sh; if ((x & 0x80) == 0) return v; sh += 7; }
  }
  // Next protobuf field in m[p..end): field number, varint value, or start/length of the bytes.
  static bool Field(byte[] m, ref int p, int end, out int field, out ulong val, out int st, out int len) {
    field = 0; val = 0; st = 0; len = 0;
    if (p >= end) return false;
    ulong key = Var(m, ref p); field = (int)(key >> 3);
    switch ((int)(key & 7)) {
      case 0: val = Var(m, ref p); break;
      case 1: p += 8; break;
      case 5: p += 4; break;
      case 2: len = (int)Var(m, ref p); st = p; p += len; break;
      default: throw new InvalidDataException("payload manifest: wire type " + (key & 7));
    }
    return true;
  }
  static List<FoxPartition> Manifest(Stream s, out long blockSize) {
    byte[] h = ReadN(s, 20);
    if (Encoding.ASCII.GetString(h, 0, 4) != "CrAU") throw new InvalidDataException("not a payload.bin");
    ulong ver = BE(h, 4, 8), msize = BE(h, 12, 8);
    if (msize == 0 || msize > (64UL << 20)) throw new InvalidDataException("payload manifest size " + msize);
    long sig = ver >= 2 ? (long)BE(ReadN(s, 4), 0, 4) : 0;
    byte[] m = ReadN(s, (long)msize);
    ReadN(s, sig);
    blockSize = 4096;
    List<FoxPartition> parts = new List<FoxPartition>();
    int p = 0, f, st, len; ulong v;
    while (Field(m, ref p, m.Length, out f, out v, out st, out len)) {
      if (f == 3) blockSize = (long)v;
      if (f != 13) continue;
      FoxPartition part = new FoxPartition();
      int q = st, qe = st + len, f2, s2, l2; ulong v2;
      while (Field(m, ref q, qe, out f2, out v2, out s2, out l2)) {
        int r = s2, re = s2 + l2, f3, s3, l3; ulong v3;
        if (f2 == 1) part.Name = Encoding.UTF8.GetString(m, s2, l2);
        else if (f2 == 7) {
          while (Field(m, ref r, re, out f3, out v3, out s3, out l3)) {
            if (f3 == 1) part.Size = (long)v3;
            else if (f3 == 2) { part.Hash = new byte[l3]; Array.Copy(m, s3, part.Hash, 0, l3); }
          }
        }
        else if (f2 == 8) {
          FoxOp op = new FoxOp(); op.Part = part;
          while (Field(m, ref r, re, out f3, out v3, out s3, out l3)) {
            if (f3 == 1) op.Type = (int)v3;
            else if (f3 == 2) op.Off = (long)v3;
            else if (f3 == 3) op.Len = (long)v3;
            else if (f3 == 6) {
              int e = s3, ee = s3 + l3, f4, s4, l4; ulong v4; long eb = 0, en = 0;
              while (Field(m, ref e, ee, out f4, out v4, out s4, out l4)) { if (f4 == 1) eb = (long)v4; else if (f4 == 2) en = (long)v4; }
              op.Ext.Add(eb); op.Ext.Add(en);
            }
          }
          part.Ops.Add(op);
        }
      }
      parts.Add(part);
    }
    return parts;
  }

  public static string[] Partitions(Stream s) {
    long bs; List<string> n = new List<string>();
    foreach (FoxPartition p in Manifest(s, out bs)) n.Add(p.Name);
    return n.ToArray();
  }

  // All partitions of the package; Data is filled for the wanted names. Every image is
  // checked against the SHA-256 in the manifest.
  public static FoxPartition[] Extract(Stream s, string[] want) {
    long bs; List<FoxPartition> parts = Manifest(s, out bs);
    List<FoxOp> ops = new List<FoxOp>();
    foreach (FoxPartition p in parts) {
      if (Array.IndexOf(want, p.Name) < 0) continue;
      if (p.Size <= 0 || p.Size > (1L << 30)) throw new InvalidDataException(p.Name + ": size " + p.Size);
      p.Data = new byte[p.Size];
      foreach (FoxOp o in p.Ops) {
        if (o.Type == 6 || o.Type == 7) continue;
        if (o.Type != 0 && o.Type != 1 && o.Type != 8)
          throw new InvalidDataException("this is an incremental package (operation type " + o.Type + " in " + p.Name + "); it holds only the differences to another build. Use the full package");
        ops.Add(o);
      }
    }
    ops.Sort(delegate(FoxOp a, FoxOp b) { return a.Off.CompareTo(b.Off); });
    long pos = 0; byte[] skip = new byte[1 << 20];
    foreach (FoxOp o in ops) {
      if (o.Off < pos) throw new InvalidDataException("payload data is not in order");
      while (pos < o.Off) { int k = s.Read(skip, 0, (int)Math.Min(skip.Length, o.Off - pos)); if (k <= 0) throw new EndOfStreamException("payload.bin is incomplete"); pos += k; }
      byte[] d = ReadN(s, o.Len); pos += o.Len;
      long total = 0; for (int i = 1; i < o.Ext.Count; i += 2) total += o.Ext[i] * bs;
      byte[] raw = o.Type == 0 ? d : (o.Type == 1 ? FoxBz2.Decode(d, (int)total) : FoxXz.Decode(d, (int)total));
      long from = 0;
      for (int i = 0; i < o.Ext.Count; i += 2) {
        long to = o.Ext[i] * bs, n = Math.Min(o.Ext[i + 1] * bs, raw.Length - from);
        if (n > 0) Array.Copy(raw, from, o.Part.Data, to, Math.Min(n, o.Part.Data.Length - to));
        from += o.Ext[i + 1] * bs;
      }
    }
    using (SHA256 sha = SHA256.Create())
      foreach (FoxPartition p in parts) {
        if (p.Data == null || p.Hash == null) continue;
        byte[] h = sha.ComputeHash(p.Data);
        for (int i = 0; i < h.Length; i++) if (h[i] != p.Hash[i]) throw new InvalidDataException(p.Name + ": SHA-256 differs from the manifest, the package is damaged");
      }
    return parts.ToArray();
  }
}

// .xz container with one LZMA2 filter, as update_engine writes it.
static class FoxXz {
  public static byte[] Decode(byte[] s, int size) {
    if (s.Length < 24 || s[0] != 0xFD || s[1] != 0x37 || s[2] != 0x7A) throw new InvalidDataException("xz: bad header");
    int check = s[7] & 15;
    int checkLen = check == 0 ? 0 : (check <= 3 ? 4 : (check <= 6 ? 8 : (check <= 9 ? 16 : (check <= 12 ? 32 : 64))));
    byte[] o = new byte[size]; int op = 0, p = 12;
    while (s[p] != 0) {
      int start = p, hs = (s[p] + 1) * 4, q = p + 2, fl = s[p + 1];
      if ((fl & 3) != 0) throw new InvalidDataException("xz: more than one filter");
      if ((fl & 0x40) != 0) while ((s[q++] & 0x80) != 0) { }
      if ((fl & 0x80) != 0) while ((s[q++] & 0x80) != 0) { }
      if (s[q] != 0x21) throw new InvalidDataException("xz: filter " + s[q]);
      p = start + hs;
      Lzma2 z = new Lzma2(s, p, o, op);
      z.Run(); p = z.ip; op = z.op;
      while (((p - start) & 3) != 0) p++;
      p += checkLen;
    }
    return o;
  }
  sealed class Lzma2 {
    byte[] s, o; public int ip, op; int dict; uint range, code;
    int lc, lp, pb, state; uint rep0, rep1, rep2, rep3;
    ushort[] lit, isMatch, isRep, g0, g1, g2, r0l, posSlot, posDec, align, lenD, repD;
    public Lzma2(byte[] src, int i, byte[] dst, int d) { s = src; ip = i; o = dst; op = d; dict = d; }
    static ushort[] P(int n) { ushort[] p = new ushort[n]; for (int i = 0; i < n; i++) p[i] = 1024; return p; }
    void Reset() {
      lit = P(0x300 << (lc + lp)); isMatch = P(192); isRep = P(12); g0 = P(12); g1 = P(12); g2 = P(12); r0l = P(192);
      posSlot = P(256); posDec = P(115); align = P(16); lenD = P(514); repD = P(514);
      state = 0; rep0 = rep1 = rep2 = rep3 = 0;
    }
    public void Run() {
      while (true) {
        int c = s[ip++];
        if (c == 0) return;
        if (c == 1) dict = op;
        if (c < 0x80) {
          if (c > 2) throw new InvalidDataException("xz: bad chunk");
          int n = ((s[ip] << 8) | s[ip + 1]) + 1; ip += 2;
          Array.Copy(s, ip, o, op, n); ip += n; op += n;
          continue;
        }
        int un = (((c & 31) << 16) | (s[ip] << 8) | s[ip + 1]) + 1;
        int pn = ((s[ip + 2] << 8) | s[ip + 3]) + 1; ip += 4;
        int mode = (c >> 5) & 3;
        if (mode == 3) dict = op;
        if (mode >= 2) { int d = s[ip++]; lc = d % 9; d /= 9; lp = d % 5; pb = d / 5; }
        if (mode >= 1) Reset();
        int next = ip + pn;
        Chunk(op + un);
        ip = next;
      }
    }
    void Norm() { if (range < (1u << 24)) { range <<= 8; code = (code << 8) | s[ip++]; } }
    int Bit(ushort[] p, int i) {
      Norm();
      uint v = p[i], b = (range >> 11) * v;
      if (code < b) { range = b; p[i] = (ushort)(v + ((2048 - v) >> 5)); return 0; }
      range -= b; code -= b; p[i] = (ushort)(v - (v >> 5)); return 1;
    }
    int Tree(ushort[] p, int b, int n) { int m = 1; for (int i = 0; i < n; i++) m = (m << 1) + Bit(p, b + m); return m - (1 << n); }
    int Rev(ushort[] p, int b, int n) { int m = 1, r = 0; for (int i = 0; i < n; i++) { int x = Bit(p, b + m); m = (m << 1) + x; r |= x << i; } return r; }
    int Len(ushort[] p, int ps) {
      if (Bit(p, 0) == 0) return Tree(p, 2 + ps * 8, 3);
      if (Bit(p, 1) == 0) return 8 + Tree(p, 130 + ps * 8, 3);
      return 16 + Tree(p, 258, 8);
    }
    void Chunk(int end) {
      ip++; code = 0; range = 0xFFFFFFFF;
      for (int i = 0; i < 4; i++) code = (code << 8) | s[ip++];
      int pbm = (1 << pb) - 1, lpm = (1 << lp) - 1;
      while (op < end) {
        int pos = op - dict, ps = pos & pbm, len;
        if (Bit(isMatch, (state << 4) + ps) == 0) {
          int prev = pos > 0 ? o[op - 1] : 0, b0 = 0x300 * (((pos & lpm) << lc) + (prev >> (8 - lc))), y = 1;
          if (state >= 7) {
            int mb = o[op - (int)rep0 - 1];
            do { int x = (mb >> 7) & 1; mb <<= 1; int b = Bit(lit, b0 + ((1 + x) << 8) + y); y = (y << 1) | b; if (x != b) break; } while (y < 0x100);
          }
          while (y < 0x100) y = (y << 1) | Bit(lit, b0 + y);
          o[op++] = (byte)y;
          state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6);
          continue;
        }
        if (Bit(isRep, state) != 0) {
          if (Bit(g0, state) == 0) {
            if (Bit(r0l, (state << 4) + ps) == 0) { state = state < 7 ? 9 : 11; o[op] = o[op - (int)rep0 - 1]; op++; continue; }
          } else {
            uint d;
            if (Bit(g1, state) == 0) d = rep1;
            else { if (Bit(g2, state) == 0) d = rep2; else { d = rep3; rep3 = rep2; } rep2 = rep1; }
            rep1 = rep0; rep0 = d;
          }
          len = Len(repD, ps); state = state < 7 ? 8 : 11;
        } else {
          rep3 = rep2; rep2 = rep1; rep1 = rep0;
          len = Len(lenD, ps); state = state < 7 ? 7 : 10;
          int slot = Tree(posSlot, (len > 3 ? 3 : len) << 6, 6);
          if (slot < 4) rep0 = (uint)slot;
          else {
            int nd = (slot >> 1) - 1; uint d = (uint)((2 | (slot & 1)) << nd);
            if (slot < 14) d += (uint)Rev(posDec, (int)d - slot, nd);
            else {
              uint r = 0;
              for (int i = nd - 4; i > 0; i--) { Norm(); range >>= 1; uint t = (code - range) >> 31; code -= range & (t - 1); r = (r << 1) | (1 - t); }
              d += r << 4; d += (uint)Rev(align, 0, 4);
            }
            rep0 = d;
          }
        }
        len += 2;
        if (rep0 >= (uint)pos || len > end - op) throw new InvalidDataException("xz: corrupted data");
        int from = op - (int)rep0 - 1;
        for (int i = 0; i < len; i++) o[op++] = o[from++];
      }
    }
  }
}

// bzip2 decoder (single thread, one stream after another).
static class FoxBz2 {
  sealed class R {
    byte[] s; int p; uint buf; int n;
    public R(byte[] d) { s = d; }
    public int Bit() { if (n == 0) { if (p >= s.Length) throw new InvalidDataException("bzip2: unexpected end"); buf = s[p++]; n = 8; } n--; return (int)(buf >> n) & 1; }
    public int Bits(int k) { int v = 0; while (k-- > 0) v = (v << 1) | Bit(); return v; }
    public bool NextStream() { n = 0; return p + 4 <= s.Length && s[p] == 'B' && s[p + 1] == 'Z'; }
  }
  public static byte[] Decode(byte[] s, int size) {
    byte[] o = new byte[size]; int op = 0; R r = new R(s);
    while (r.NextStream()) {
      r.Bits(24); int max = (r.Bits(8) - '0') * 100000;
      int[] tt = new int[max];
      while (true) {
        int m1 = r.Bits(24), m2 = r.Bits(24);
        r.Bits(16); r.Bits(16);
        if (m1 == 0x177245 && m2 == 0x385090) break;
        if (m1 != 0x314159 || m2 != 0x265359) throw new InvalidDataException("bzip2: bad block");
        if (r.Bit() != 0) throw new InvalidDataException("bzip2: randomised block");
        int orig = r.Bits(24), used = r.Bits(16), nSym = 0; byte[] mtf = new byte[256];
        for (int i = 0; i < 16; i++) if ((used & (0x8000 >> i)) != 0) { int u = r.Bits(16); for (int j = 0; j < 16; j++) if ((u & (0x8000 >> j)) != 0) mtf[nSym++] = (byte)(i * 16 + j); }
        int alpha = nSym + 2, groups = r.Bits(3), nSel = r.Bits(15);
        byte[] sel = new byte[nSel], gm = new byte[6]; for (int i = 0; i < 6; i++) gm[i] = (byte)i;
        for (int i = 0; i < nSel; i++) { int j = 0; while (r.Bit() != 0) j++; byte t = gm[j]; for (; j > 0; j--) gm[j] = gm[j - 1]; gm[0] = t; sel[i] = t; }
        int[][] limit = new int[groups][], bas = new int[groups][], perm = new int[groups][];
        for (int g = 0; g < groups; g++) {
          int[] ln = new int[alpha]; int c = r.Bits(5);
          for (int i = 0; i < alpha; i++) { while (r.Bit() != 0) c += r.Bit() == 0 ? 1 : -1; ln[i] = c; }
          int[] cnt = new int[22]; for (int i = 0; i < alpha; i++) cnt[ln[i]]++;
          limit[g] = new int[22]; bas[g] = new int[22]; perm[g] = new int[alpha];
          int k = 0; for (int l = 1; l <= 20; l++) for (int i = 0; i < alpha; i++) if (ln[i] == l) perm[g][k++] = i;
          int code = 0, idx = 0;
          for (int l = 1; l <= 20; l++) { bas[g][l] = idx - code; code += cnt[l]; idx += cnt[l]; limit[g][l] = code; code <<= 1; }
        }
        int nb = 0, gi = -1, left = 0, run = 0, inc = 1; int[] cf = new int[257]; int[] li = null, bs = null, pe = null;
        while (true) {
          if (left == 0) { gi++; left = 50; li = limit[sel[gi]]; bs = bas[sel[gi]]; pe = perm[sel[gi]]; }
          left--;
          int l = 1, v = r.Bit();
          while (v >= li[l]) { l++; if (l > 20) throw new InvalidDataException("bzip2: bad code"); v = (v << 1) | r.Bit(); }
          int sym = pe[v + bs[l]];
          if (sym <= 1) { run += inc << sym; inc <<= 1; continue; }
          if (run > 0) { byte b = mtf[0]; cf[b + 1] += run; while (run-- > 0) tt[nb++] = b; run = 0; inc = 1; }
          if (sym == alpha - 1) break;
          int mi = sym - 1; byte x = mtf[mi]; for (; mi > 0; mi--) mtf[mi] = mtf[mi - 1]; mtf[0] = x;
          cf[x + 1]++; tt[nb++] = x;
        }
        for (int i = 1; i <= 256; i++) cf[i] += cf[i - 1];
        for (int i = 0; i < nb; i++) { int b = tt[i] & 0xFF; tt[cf[b]++] |= i << 8; }
        int tp = tt[orig] >> 8, same = 0, last = -1;
        for (int i = 0; i < nb; i++) {
          tp = tt[tp]; int b = tp & 0xFF; tp >>= 8;
          if (same == 4) { for (int j = 0; j < b; j++) o[op++] = (byte)last; same = 0; last = -1; continue; }
          if (b == last) same++; else { same = 1; last = b; }
          o[op++] = (byte)b;
        }
      }
    }
    return o;
  }
}
'@
}


if (-not $Zip -and -not $BootImg -and -not $RecoveryImg) { throw 'Give -Zip <ota.zip | payload.bin> or -BootImg <boot.img>, and optionally -RecoveryImg <recovery.img>' }

function Read-Head([IO.Stream]$s, [int]$n) {
  $buf = New-Object byte[] $n
  $read = 0
  while ($read -lt $n) {
    $k = $s.Read($buf, $read, $n - $read)
    if ($k -le 0) { break }
    $read += $k
  }
  return ,$buf
}

function Read-OsVersion([byte[]]$h) {
  $magic = [Text.Encoding]::ASCII.GetString($h, 0, 8)
  if ($magic -ne 'ANDROID!') { throw "Not an Android boot image (magic: $magic)" }
  $hv  = [BitConverter]::ToUInt32($h, 40)
  if ($hv -gt 4) { $hv = 0 }  # Samsung "mkbootimg --dt": DT size at this offset, header v0
  $off = if ($hv -ge 3) { 16 } else { 44 }
  $v   = [BitConverter]::ToUInt32($h, $off)
  $lvl = $v -band 0x7FF
  $y   = ($lvl -shr 4) + 2000
  $m   = $lvl -band 0xF
  $a   = ($v -shr 25) -band 0x7F
  $b   = ($v -shr 18) -band 0x7F
  $c   = ($v -shr 11) -band 0x7F
  [pscustomobject]@{
    HeaderVersion = $hv
    OsVersion     = "$a.$b.$c"
    PatchLevel    = ('{0:D4}-{1:D2}' -f $y, $m)
  }
}

# Release and compiler (clang version) from the kernel banner of a boot image.
function Get-BootKernelInfo([byte[]]$d) {
  $none = [pscustomobject]@{ Release = $null; Compiler = $null }
  $hv = [BitConverter]::ToUInt32($d, 40)
  if ($hv -gt 4) { $hv = 0 }
  $kSize = [BitConverter]::ToUInt32($d, 8)
  $page = if ($hv -ge 3) { 4096 } else { [BitConverter]::ToUInt32($d, 36) }
  if ($kSize -eq 0 -or $page + $kSize -gt $d.Length) { return $none }
  try {
    $k = [FoxUnpack3]::Decompress($d, [int]$page, [int]$kSize)
    return [pscustomobject]@{ Release = [FoxUnpack3]::KernelRelease($k); Compiler = [FoxUnpack3]::KernelCompiler($k) }
  } catch { return $none }
}

# First real device name among the ro.product.*.device properties. "generic" is not a device
# name: LineageOS' own vendor_boot has ro.product.system.device=generic, and the device in
# ro.product.vendor.device.
function Get-PropDevice([string]$prop) {
  foreach ($k in 'ro.product.device', 'ro.product.system.device', 'ro.product.vendor.device') {
    $m = [regex]::Match($prop, '(?m)^' + [regex]::Escape($k) + '=(.*)$')
    if ($m.Success) {
      $v = $m.Groups[1].Value.Trim()
      if ($v -and $v -notlike 'generic*') { return $v }
    }
  }
  return $null
}

function Read-VendorBoot([byte[]]$d) {
  $hv = [BitConverter]::ToUInt32($d, 8)
  if ($hv -ne 3) { throw "vendor_boot header v$hv is not supported (v3 expected)" }
  $page = [BitConverter]::ToUInt32($d, 12)
  $rSize = [BitConverter]::ToUInt32($d, 24)
  $hSize = [BitConverter]::ToUInt32($d, 2096)
  $rOff = [int]([math]::Ceiling($hSize / $page) * $page)
  $raw = [FoxUnpack3]::Decompress($d, $rOff, [int]$rSize)
  $prop = $null; $vermagic = $null; $kmodCompiler = $null
  $p = 0
  while ($p -lt $raw.Length -and ($null -eq $prop -or $null -eq $vermagic -or $null -eq $kmodCompiler)) {
    $hdr = [Text.Encoding]::ASCII.GetString($raw, $p, 110)
    if (-not $hdr.StartsWith('07070')) { break }
    $fsize = [Convert]::ToInt32($hdr.Substring(54, 8), 16)
    $nsize = [Convert]::ToInt32($hdr.Substring(94, 8), 16)
    $p += 110
    $name = [Text.Encoding]::ASCII.GetString($raw, $p, $nsize - 1).TrimStart('/')
    $p = ($p + $nsize + 3) -band -bnot 3
    if ($name -eq 'TRAILER!!!') { break }
    if ($name -eq 'prop.default') { $prop = [Text.Encoding]::ASCII.GetString($raw, $p, $fsize) }
    elseif (($null -eq $vermagic -or $null -eq $kmodCompiler) -and $name -like 'lib/modules/*.ko') {
      $koText = [Text.Encoding]::ASCII.GetString($raw, $p, $fsize)
      $m = [regex]::Match($koText, 'vermagic=([^\x00 ]+)')
      if ($m.Success -and $null -eq $vermagic) { $vermagic = $m.Groups[1].Value }
      $c = [regex]::Match($koText, 'clang version ([0-9.]+)')
      if ($c.Success -and $null -eq $kmodCompiler) { $kmodCompiler = $c.Groups[1].Value }
    }
    $p = ($p + $fsize + 3) -band -bnot 3
  }
  if (-not $prop) { throw 'prop.default not found in the vendor_boot ramdisk' }
  $rel = ([regex]::Match($prop, '(?m)^ro\.build\.version\.release=(.*)$')).Groups[1].Value.Trim()
  $spl = ([regex]::Match($prop, '(?m)^ro\.build\.version\.security_patch=(.*)$')).Groups[1].Value.Trim()
  $parts = @($rel.Split('.')) + @('0', '0')
  $dev = Get-PropDevice $prop
  [pscustomobject]@{
    Kind          = 'vendor_boot'
    Device        = $dev
    HeaderVersion = $hv
    OsVersion     = '{0}.{1}.{2}' -f $parts[0], $parts[1], $parts[2]
    PatchLevel    = if ($spl.Length -ge 7) { $spl.Substring(0, 7) } else { $spl }
    PatchDate     = $spl
    Vermagic      = $vermagic
    KmodCompiler  = $kmodCompiler
  }
}

# ro.product.device from the ramdisk of a boot or recovery image (header v0-v2).
# Returns $null when the ramdisk cannot be read.
function Get-RamdiskDevice([byte[]]$d) {
  try {
    $hv = [BitConverter]::ToUInt32($d, 40)
    if ($hv -gt 4) { $hv = 0 }
    if ($hv -ge 3) { return $null }
    $kSize = [BitConverter]::ToUInt32($d, 8)
    $rSize = [BitConverter]::ToUInt32($d, 16)
    $page = [BitConverter]::ToUInt32($d, 36)
    $rOff = [int]($page + [math]::Ceiling($kSize / $page) * $page)
    if ($rSize -eq 0 -or $rOff + $rSize -gt $d.Length) { return $null }
    $raw = [FoxUnpack3]::Decompress($d, $rOff, [int]$rSize)
    $p = 0
    while ($p + 110 -le $raw.Length) {
      $hdr = [Text.Encoding]::ASCII.GetString($raw, $p, 110)
      if (-not $hdr.StartsWith('07070')) { break }
      $mode  = [Convert]::ToInt32($hdr.Substring(14, 8), 16)
      $fsize = [Convert]::ToInt32($hdr.Substring(54, 8), 16)
      $nsize = [Convert]::ToInt32($hdr.Substring(94, 8), 16)
      $p += 110
      $name = [Text.Encoding]::ASCII.GetString($raw, $p, $nsize - 1).TrimStart('/')
      $p = ($p + $nsize + 3) -band -bnot 3
      if ($name -eq 'TRAILER!!!') { break }
      if (($name -eq 'prop.default' -or $name -eq 'default.prop') -and ($mode -band 0xF000) -eq 0x8000) {
        return Get-PropDevice ([Text.Encoding]::ASCII.GetString($raw, $p, $fsize))
      }
      $p = ($p + $fsize + 3) -band -bnot 3
    }
  } catch { }
  return $null
}

# Text of the first regular file in a boot or recovery ramdisk (header v0-v2) whose path
# matches $pattern. Returns $null when the ramdisk cannot be read or has no such file.
function Get-RamdiskText([byte[]]$d, [string]$pattern) {
  try {
    $hv = [BitConverter]::ToUInt32($d, 40)
    if ($hv -gt 4) { $hv = 0 }
    if ($hv -ge 3) { return $null }
    $kSize = [BitConverter]::ToUInt32($d, 8)
    $rSize = [BitConverter]::ToUInt32($d, 16)
    $page = [BitConverter]::ToUInt32($d, 36)
    $rOff = [int]($page + [math]::Ceiling($kSize / $page) * $page)
    if ($rSize -eq 0 -or $rOff + $rSize -gt $d.Length) { return $null }
    $raw = [FoxUnpack3]::Decompress($d, $rOff, [int]$rSize)
    $p = 0
    while ($p + 110 -le $raw.Length) {
      $hdr = [Text.Encoding]::ASCII.GetString($raw, $p, 110)
      if (-not $hdr.StartsWith('07070')) { break }
      $mode  = [Convert]::ToInt32($hdr.Substring(14, 8), 16)
      $fsize = [Convert]::ToInt32($hdr.Substring(54, 8), 16)
      $nsize = [Convert]::ToInt32($hdr.Substring(94, 8), 16)
      $p += 110
      $name = [Text.Encoding]::ASCII.GetString($raw, $p, $nsize - 1).TrimStart('/')
      $p = ($p + $nsize + 3) -band -bnot 3
      if ($name -eq 'TRAILER!!!') { break }
      if (($mode -band 0xF000) -eq 0x8000 -and $name -match $pattern) {
        return [pscustomobject]@{ Name = $name; Text = [Text.Encoding]::ASCII.GetString($raw, $p, $fsize) }
      }
      $p = ($p + $fsize + 3) -band -bnot 3
    }
  } catch { }
  return $null
}

# Devices where a recovery with placeholder patch values (2099-12) was measured against a
# ROM without metadata encryption: decrypted /data in the recovery, then Android booted and
# unlocked /data again.
$PlaceholderMeasured = @{
  'beryllium' = 'measured 2026-10-30: OrangeFox fox_12.0_5 Enjoy (ThRE-Team/sdm845_fox) on BaikalOS 17 DEV-20261029-05'
}

# Devices where a recovery with placeholder values was measured against a ROM WITH metadata
# encryption: /data decrypted in the recovery (metadata and the lock screen credential), then
# Android booted and unlocked /data again, repeatedly. On these devices the rebuild rule
# measured on tucana and bramble does not apply.
$PlaceholderMetadataMeasured = @{
  'gts7xlwifi' = 'measured 2026-11-02 to 2026-11-09 on LineageOS 24.0-20261029-nightly (Samsung QSEE keymaster and MDFPP gatekeeper), recovery reporting Android 99.87.36, patch 2127-12-31; Android unlocked /data after every decrypting session'
}

# fstab in a ROM boot ramdisk (first stage mount) and in a TWRP/OrangeFox recovery ramdisk.
$RomFstabPattern = '^(first_stage_ramdisk/|system/etc/|etc/|vendor/etc/)?fstab\.[^/]+$'
$RecFstabPattern = '^(system/etc/|etc/)?recovery\.fstab$'

# /data encryption settings from an fstab: file systems, fileencryption values, fscrypt
# policy version, and whether metadata encryption (the key keymaster binds to the patch
# level on tucana and bramble) is used.
function Get-FstabCrypto($found) {
  if (-not $found -or -not $found.Text) { return $null }
  $fs = @(); $fe = @(); $metaEnc = $false
  foreach ($line in ($found.Text -split "`r?`n")) {
    $t = $line.Trim()
    if (-not $t -or $t.StartsWith('#')) { continue }
    $c = @($t -split '\s+')
    if ($c.Count -lt 5 -or $c[1] -ne '/data') { continue }
    $fs += $c[2]
    foreach ($o in $c[4].Split(',')) {
      if ($o -like 'fileencryption=*') { $fe += $o.Substring(15) }
      elseif ($o -like 'metadata_encryption*' -or $o -like 'keydirectory=*') { $metaEnc = $true }
    }
  }
  if ($fs.Count -eq 0) { return $null }
  $fe = @($fe | Select-Object -Unique)
  $v2 = @($fe | Where-Object { $_ -match ':v2' }).Count
  $policy = if ($fe.Count -eq 0) { 'none' } elseif ($v2 -eq $fe.Count) { 'v2' } elseif ($v2 -eq 0) { 'v1' } else { 'mixed' }
  $feText = if ($fe.Count) { 'fileencryption=' + ($fe -join ' | ') } else { 'no fileencryption' }
  [pscustomobject]@{
    File               = $found.Name
    Policy             = $policy
    MetadataEncryption = $metaEnc
    Summary            = '/data {0}, {1} (fscrypt {2}), metadata encryption: {3} [{4}]' -f (($fs | Select-Object -Unique) -join '+'), $feText, $policy, $(if ($metaEnc) { 'yes' } else { 'no' }), $found.Name
  }
}

function Read-ImgBytes([byte[]]$d) {
  $script:LastImgBytes = $d
  $magic = [Text.Encoding]::ASCII.GetString($d, 0, 8)
  if ($magic -eq 'VNDRBOOT') { return Read-VendorBoot $d }
  $info = Read-OsVersion $d
  $info | Add-Member -NotePropertyName Kind -NotePropertyValue 'boot'
  $ki = Get-BootKernelInfo $d
  $info | Add-Member -NotePropertyName KernelRelease -NotePropertyValue $ki.Release
  $info | Add-Member -NotePropertyName KernelCompiler -NotePropertyValue $ki.Compiler
  return $info
}

function Read-ImgFile([string]$path) {
  return Read-ImgBytes ([IO.File]::ReadAllBytes($path))
}

# Bytes of a recovery image, or of the image inside an OrangeFox installer zip
# (recovery.img, or the first .img entry with an ANDROID! or VNDRBOOT header).
function Read-RecoveryBytes([string]$path) {
  $full = (Resolve-Path $path).Path
  $b = [IO.File]::ReadAllBytes($full)
  if ($b.Length -lt 4 -or $b[0] -ne 0x50 -or $b[1] -ne 0x4B) { return ,$b }
  $zf = [IO.Compression.ZipFile]::OpenRead($full)
  try {
    $entries = @($zf.Entries | Where-Object { $_.FullName -ieq 'recovery.img' }) + @($zf.Entries | Where-Object { $_.FullName -like '*.img' -and $_.FullName -ine 'recovery.img' })
    foreach ($e in $entries) {
      $ms = New-Object IO.MemoryStream
      $s = $e.Open()
      try { $s.CopyTo($ms) } finally { $s.Close() }
      $d = $ms.ToArray()
      if ($d.Length -ge 8) {
        $magic = [Text.Encoding]::ASCII.GetString($d, 0, 8)
        if ($magic -eq 'ANDROID!' -or $magic -eq 'VNDRBOOT') {
          Write-Host "Recovery zip   : using $($e.FullName) from $(Split-Path $full -Leaf)"
          return ,$d
        }
      }
    }
  } finally { $zf.Dispose() }
  throw "No recovery image (ANDROID! or VNDRBOOT header) found in $full"
}

# Reads boot (and, for -SaveTo, the other boot partitions) from payload.bin, given the opened
# stream. Sets $script:payloadParts to the partition names and returns the boot image info.
function Read-Payload([IO.Stream]$s) {
  $want = if ($SaveTo) { @('boot', 'init_boot', 'vendor_boot', 'dtbo') } else { @('boot') }
  Write-Host 'Reading boot from payload.bin...'
  try { $all = [FoxPayload2]::Extract($s, [string[]]$want) }
  catch {
    $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
    Write-Host "ERROR: boot could not be read from payload.bin: $($e.Message)." -ForegroundColor Red
    exit 1
  }
  $script:payloadParts = @($all | ForEach-Object { $_.Name })
  $bootPart = $all | Where-Object { $_.Name -eq 'boot' } | Select-Object -First 1
  if (-not $bootPart) { throw 'payload.bin has no boot partition' }
  foreach ($p in $all) { if ($SaveTo -and $p.Data) { Save-Img $p.Name $p.Data } }
  return Read-ImgBytes $bootPart.Data
}

# Prints a RESULT that allows flashing. Without a device name from the ROM it is not a match:
# measured with bramble boot_20261010.img and the tucana recovery v2026.11.09, same values.
function Write-Match([string]$text) {
  if ($metaDevice) { Write-Host "RESULT: $text" -ForegroundColor Green; return }
  $src = Split-Path $(if ($BootImg) { $BootImg } else { $Zip }) -Leaf
  Write-Host "RESULT: device not compared: $src does not say which device it is for. The values allow this recovery only if both files are for the same device; check that yourself, or give the whole ROM zip with -Zip. Values: $text" -ForegroundColor Yellow
}

function Save-Img([string]$name, [byte[]]$data) {
  if (-not (Test-Path $SaveTo)) { New-Item -ItemType Directory -Path $SaveTo -Force | Out-Null }
  $f = Join-Path (Resolve-Path $SaveTo).ProviderPath "$name.img"
  if (Test-Path $f) { Write-Host "Not saved      : $f exists already" -ForegroundColor Yellow; return }
  [IO.File]::WriteAllBytes($f, $data)
  Write-Host "Saved          : $f"
}

if (-not $Zip -and -not $BootImg) {
  $rbytes = Read-RecoveryBytes $RecoveryImg
  $rinfo = Read-ImgBytes $rbytes
  $rdev = if ($rinfo.Kind -eq 'boot') { Get-RamdiskDevice $rbytes } else { $null }
  Write-Host "Recovery header: Android $($rinfo.OsVersion), patch $($rinfo.PatchLevel)"
  if ($rdev) { Write-Host "Recovery device: $rdev" }
  if ($rdev -and $NoDecrypt.ContainsKey($rdev)) {
    Write-Host "RESULT: this $rdev recovery does not decrypt /data, so it does not depend on the ROM's security patch or kernel. $($NoDecrypt[$rdev]). On a ROM that encrypts /data, the data partition stays unreadable in this recovery." -ForegroundColor Green
    exit 0
  }
  throw 'This recovery depends on the ROM build. Give -Zip <ota.zip | payload.bin> or -BootImg <boot.img> as well.'
}

$metaPatch = $null
$metaDevice = $null
$boot = $null
$payloadParts = $null

if ($BootImg) {
  $boot = Read-ImgFile (Resolve-Path $BootImg).Path
}
else {
  $zipFull = (Resolve-Path $Zip).Path
  if ([IO.Path]::GetFileName($zipFull) -ieq 'payload.bin') {
    $s = [IO.File]::OpenRead($zipFull)
    try { $boot = Read-Payload $s } finally { $s.Close() }
  }
  else {
    $zf = [IO.Compression.ZipFile]::OpenRead($zipFull)
    try {
      $meta = $zf.GetEntry('META-INF/com/android/metadata')
      if ($meta) {
        $sr = New-Object IO.StreamReader($meta.Open())
        $text = $sr.ReadToEnd()
        $sr.Close()
        $line = ($text -split "`r?`n") | Where-Object { $_ -like 'post-security-patch-level=*' } | Select-Object -First 1
        if ($line) { $metaPatch = $line.Split('=')[1].Trim() }
        $dline = ($text -split "`r?`n") | Where-Object { $_ -like 'pre-device=*' } | Select-Object -First 1
        if ($dline) { $metaDevice = $dline.Split('=')[1].Split(',')[0].Trim() }
      }
      $bootEntry = $zf.GetEntry('boot.img')
      if ($bootEntry) {
        $ms = New-Object IO.MemoryStream
        $s = $bootEntry.Open()
        try { $s.CopyTo($ms) } finally { $s.Close() }
        $boot = Read-ImgBytes $ms.ToArray()
        if ($SaveTo) { Save-Img 'boot' $ms.ToArray() }
      }
      elseif ($zf.GetEntry('payload.bin')) {
        $s = $zf.GetEntry('payload.bin').Open()
        try { $boot = Read-Payload $s } finally { $s.Close() }
      }
      else { throw 'Neither boot.img nor payload.bin found in the zip' }
    }
    finally { $zf.Dispose() }
  }
}

if ($metaDevice) { Write-Host "OTA device     : $metaDevice" }
if ($metaPatch) { Write-Host "OTA metadata   : security patch $metaPatch" }
Write-Host "Boot header    : Android $($boot.OsVersion), patch $($boot.PatchLevel) (header v$($boot.HeaderVersion))"
if ($boot.KernelRelease) { Write-Host "Boot kernel    : $($boot.KernelRelease)$(if ($boot.KernelCompiler) { ", clang $($boot.KernelCompiler)" })" }
$romFs = $null
if ($boot.Kind -eq 'boot' -and $script:LastImgBytes) { $romFs = Get-FstabCrypto (Get-RamdiskText $script:LastImgBytes $RomFstabPattern) }
if ($romFs) { Write-Host "ROM fstab      : $($romFs.Summary)" }
if ($payloadParts) {
  $bootParts = @($payloadParts | Where-Object { $_ -in 'boot', 'init_boot', 'vendor_boot', 'dtbo', 'recovery' })
  Write-Host ("OTA writes     : {0} partitions, including {1}" -f $payloadParts.Count, ($bootParts -join ', '))
}

if ($RecoveryImg) {
  $recBytes = Read-RecoveryBytes $RecoveryImg
  $rec = Read-ImgBytes $recBytes
  $kernelProblem = $null
  $kernelUnsure = $null
  if ($rec.Kind -eq 'vendor_boot') {
    Write-Host "Recovery props : Android $($rec.OsVersion), patch $($rec.PatchDate) (vendor_boot v$($rec.HeaderVersion))"
    Write-Host "Recovery kmods : $(if ($rec.Vermagic) { $rec.Vermagic } else { '(no modules found)' })$(if ($rec.KmodCompiler) { ", clang $($rec.KmodCompiler)" })"
    if (-not $boot.KernelRelease) {
      $kernelProblem = 'the ROM kernel release could not be read from boot.img; compare the module version by hand'
    }
    elseif (-not $rec.Vermagic) {
      $kernelUnsure = 'no kernel module was found in this vendor_boot, so it cannot be compared with the ROM kernel'
    }
    elseif ($rec.Vermagic -ne $boot.KernelRelease) {
      $kernelProblem = "the kernel modules in this vendor_boot were built for $($rec.Vermagic), the ROM kernel is $($boot.KernelRelease). vendor_boot is also used for the normal Android boot, so flashing it can stop Android from booting"
    }
    # Same release string, different compiler: the kernel was rebuilt (bramble: LineageOS 23.2
    # with clang 21.0.0, 24.0 with clang 22.0.2, both 4.19.325-cip136-st20-g2af5306961ae, all
    # 221 modules differ).
    $kernelRebuilt = (-not $kernelProblem) -and $rec.KmodCompiler -and $boot.KernelCompiler -and ($rec.KmodCompiler -ne $boot.KernelCompiler)
    if (-not $kernelProblem -and -not $kernelUnsure -and (-not $rec.KmodCompiler -or -not $boot.KernelCompiler)) {
      $kernelUnsure = 'the version strings match, but the clang version could not be read on both sides, so a rebuilt kernel with the same version cannot be ruled out'
    }
  }
  else {
    Write-Host "Recovery header: Android $($rec.OsVersion), patch $($rec.PatchLevel)"
    $recFs = Get-FstabCrypto (Get-RamdiskText $recBytes $RecFstabPattern)
    if ($recFs) { Write-Host "Recovery fstab : $($recFs.Summary)" }
  }
  $recDevice = $null
  if ($rec.Kind -eq 'boot') {
    $recDevice = Get-RamdiskDevice $recBytes
  }
  elseif ($rec.Device) { $recDevice = $rec.Device }
  if ($recDevice) { Write-Host "Recovery device: $recDevice" }
  $skipPatchCheck = $recDevice -and $NoDecrypt.ContainsKey($recDevice)
  $recName = Split-Path $RecoveryImg -Leaf
  $deviceMismatch = $metaDevice -and $(if ($recDevice) { $recDevice -ne $metaDevice } else { $recName -notmatch [regex]::Escape($metaDevice) })
  $patchMatch = ($rec.OsVersion -eq $boot.OsVersion -and $rec.PatchLevel -eq $boot.PatchLevel)
  $target = if ($metaPatch) { $metaPatch } else { "$($boot.PatchLevel)-01 (check the exact day)" }
  if ($deviceMismatch) {
    if ($recDevice) { Write-Host "WARNING: the recovery is built for '$recDevice', the OTA for '$metaDevice'." -ForegroundColor Red }
    else { Write-Host "WARNING: the recovery file name does not mention '$metaDevice'." -ForegroundColor Red }
    if ($patchMatch) {
      Write-Host "RESULT: patch levels match, but the files appear to belong to different devices. Do not flash this recovery for $metaDevice." -ForegroundColor Red
    }
    else {
      Write-Host "RESULT: patch levels differ and the files appear to belong to different devices. A $metaDevice recovery needs PLATFORM_SECURITY_PATCH := $target" -ForegroundColor Red
    }
  }
  elseif ($skipPatchCheck) {
    Write-Match "this $recDevice recovery does not decrypt /data, so the ROM's security patch and kernel do not have to match. $($NoDecrypt[$recDevice]). On a ROM that encrypts /data, the data partition stays unreadable in this recovery."
  }
  elseif ($rec.Kind -eq 'vendor_boot') {
    # vendor_boot recovery: the boot verdict comes from the kernel modules. The patch level in
    # prop.default decides decryption: the QTI keymaster binds the metadata key to the patch
    # level of the system that last used it. Tested on bramble (LineageOS 23.2-20261010, key
    # upgraded to 2026-10 by Android; recovery 2026-09-01): begin returned -62
    # (KEY_REQUIRES_UPGRADE), upgradeKey -38, /data stayed encrypted, the key was not changed.
    if (-not $boot.KernelRelease) {
      Write-Host "RESULT: $kernelProblem." -ForegroundColor Yellow
    }
    elseif ($kernelProblem) {
      Write-Host "RESULT: do not flash: $kernelProblem." -ForegroundColor Red
    }
    elseif ($kernelRebuilt) {
      Write-Host "RESULT: do not flash: the version strings match, but the ROM kernel was built with clang $($boot.KernelCompiler) and the modules in this vendor_boot with clang $($rec.KmodCompiler). The kernel was rebuilt; these modules have not been tested with it. Use an image built from this ROM's vendor_boot." -ForegroundColor Red
    }
    elseif ($kernelUnsure) {
      Write-Host "RESULT: no verdict: $kernelUnsure. Do not flash until this is cleared up." -ForegroundColor Yellow
    }
    else {
      Write-Match 'match, the kernel modules fit this ROM kernel'
    }
    if (-not $patchMatch) {
      $recMonth = if ($rec.PatchDate.Length -ge 7) { $rec.PatchDate.Substring(0, 7) } else { $rec.PatchDate }
      $recOs = [int]($rec.OsVersion.Split('.')[0]); $romOs = [int]($boot.OsVersion.Split('.')[0])
      if ($recOs -lt $romOs -and [string]::CompareOrdinal($recMonth, $boot.PatchLevel) -le 0) {
        Write-Host "DECRYPT: no. The recovery reports Android $recOs, the ROM Android $romOs. Keymaster binds the metadata key to the Android version as well as the patch level; once the ROM has started, a recovery with a lower value is expected to fail as it does with a lower patch (error -38, measured), and /data stays encrypted. Build the recovery with PLATFORM_VERSION := $romOs." -ForegroundColor Yellow
      }
      elseif ($recOs -gt $romOs) {
        Write-Host "DECRYPT: do not decrypt with this image. The recovery reports Android $recOs, higher than the ROM's Android $romOs; keymaster can upgrade the metadata key, and the ROM can then no longer unlock /data." -ForegroundColor Red
      }
      elseif ([string]::CompareOrdinal($recMonth, $boot.PatchLevel) -lt 0) {
        Write-Host "DECRYPT: no. The recovery reports patch $($rec.PatchDate), the ROM $($boot.PatchLevel). Once the ROM has started, keymaster refuses the metadata key in this recovery (error -38) and /data stays encrypted; the key is not changed. Android still starts if RESULT is a match. Decryption needs a recovery built with PLATFORM_SECURITY_PATCH := $target." -ForegroundColor Yellow
      }
      elseif ([string]::CompareOrdinal($recMonth, $boot.PatchLevel) -gt 0) {
        Write-Host "DECRYPT: do not decrypt with this image. The recovery reports patch $($rec.PatchDate), higher than the ROM's $($boot.PatchLevel); keymaster can upgrade the metadata key to that level, and the ROM can then no longer unlock /data." -ForegroundColor Red
      }
      else {
        Write-Host "NOTE: the recovery reports Android $($rec.OsVersion), the ROM boot header Android $($boot.OsVersion); the patch level matches." -ForegroundColor Yellow
      }
    }
    # In one sentence: what to do with this image and this ROM.
    if ($boot.KernelRelease) {
      if ($kernelProblem -or $kernelRebuilt) { $next = 'do not flash this image on this ROM. Keep the vendor_boot of the ROM package until there is an image built for this ROM.' }
      elseif ($kernelUnsure) { $next = 'do not flash this image yet, see RESULT. Keep the vendor_boot of the ROM package.' }
      elseif ($patchMatch -and -not $metaDevice) { $next = 'if both files are for the same device, this image can be used. Install the ROM, let Android start once, then flash this image to the new slot.' }
      elseif ($patchMatch) { $next = 'this image can be used. Install the ROM, let Android start once, then flash this image to the new slot.' }
      else { $next = 'Android starts with this image, but see DECRYPT: use an image built for this ROM. Until there is one, keep the vendor_boot of the ROM package in the new slot.' }
      Write-Host "NEXT: $next"
    }
    # What a ROM install leaves in vendor_boot. An A/B package (LineageOS Updater, or
    # installing the zip in OrangeFox) writes the inactive slot. For FOX_VENDOR_BOOT_RECOVERY
    # with BOARD_BOOT_HEADER_VERSION 3, fox_12.1 orangefox.mk sets
    # OF_NO_REFLASH_CURRENT_ORANGEFOX, so tw_auto_reflashtwrp defaults to 0 and is hidden, and
    # orangefox.cpp does not call Flash_Current_Twrp() after the ROM install.
    if ($payloadParts -and ($payloadParts -contains 'vendor_boot')) {
      Write-Host 'ROM INSTALL: Android starts. The package writes its own vendor_boot to the inactive slot, whether the LineageOS Updater or OrangeFox installs it, and OrangeFox does not write itself back there. OrangeFox is gone from that slot until it is installed again; RESULT above says whether this image may be.' -ForegroundColor Green
    }
    elseif ($payloadParts) {
      if ($kernelProblem -or $kernelRebuilt) {
        Write-Host 'ROM INSTALL: the package does not write vendor_boot, so the new slot keeps the vendor_boot it has. If that slot holds this image, its modules do not fit and Android may not start (see RESULT). Flash a vendor_boot that matches the ROM kernel to that slot first.' -ForegroundColor Red
      }
      elseif ($kernelUnsure) {
        Write-Host 'ROM INSTALL: the package does not write vendor_boot, so the new slot keeps the vendor_boot it has. Whether this image fits is not known (see RESULT); check the image in that slot with this script.' -ForegroundColor Yellow
      }
      else {
        Write-Host 'ROM INSTALL: the package does not write vendor_boot, so the new slot keeps the vendor_boot it has. With this image there, the modules fit and Android starts; check any other image in that slot with this script.' -ForegroundColor Yellow
      }
    }
    elseif (-not $Zip) {
      Write-Host 'ROM INSTALL: not checked. Give the ROM package with -Zip to see whether it writes vendor_boot.'
    }
  }
  elseif ($romFs -and $recFs -and $romFs.Policy -ne $recFs.Policy) {
    Write-Host "RESULT: this recovery cannot decrypt /data on this ROM: the ROM uses fscrypt $($romFs.Policy), the recovery fstab $($recFs.Policy). Use a recovery whose fstab matches the ROM's /data line." -ForegroundColor Red
  }
  elseif ($kernelProblem -and $boot.KernelRelease) {
    Write-Host "RESULT: do not flash: $kernelProblem." -ForegroundColor Red
    if (-not $patchMatch) { Write-Host "The patch level also differs; a rebuild needs PLATFORM_SECURITY_PATCH := $target" -ForegroundColor Red }
  }
  elseif ($patchMatch) {
    if ($kernelProblem) {
      Write-Host "RESULT: patch levels match, but $kernelProblem." -ForegroundColor Yellow
    } else {
      Write-Match 'match, no rebuild needed'
    }
  }
  elseif ($recDevice -and $PlaceholderMetadataMeasured.ContainsKey($recDevice) -and [int]$rec.PatchLevel.Substring(0, 4) -ge 2099) {
    Write-Match "match: the recovery reports placeholder values (Android $($rec.OsVersion), patch $($rec.PatchLevel)) on purpose. Decrypting in this recovery and booting Android afterwards was $($PlaceholderMetadataMeasured[$recDevice]). Other ROM builds have not been measured."
  }
  elseif ($romFs -and -not $romFs.MetadataEncryption -and [int]$rec.PatchLevel.Substring(0, 4) -ge 2099) {
    # Placeholder values (PLATFORM_VERSION 99.87.36, PLATFORM_SECURITY_PATCH 2099-12-31) are
    # set on purpose in many TWRP/OrangeFox trees (beryllium: ThRE-Team/sdm845_fox). The
    # rebuild rule above was measured on devices whose ROM uses metadata encryption
    # (tucana, bramble: -38 lower, -62 higher). This ROM's fstab has none.
    if ($recDevice -and $PlaceholderMeasured.ContainsKey($recDevice)) {
      Write-Match "match: the recovery reports placeholder values (Android $($rec.OsVersion), patch $($rec.PatchLevel)) on purpose and the ROM has no metadata encryption. Decrypting in this recovery and booting Android afterwards was $($PlaceholderMeasured[$recDevice])."
    } else {
    Write-Host "RESULT: patch differs on purpose: the recovery reports placeholder values (Android $($rec.OsVersion), patch $($rec.PatchLevel)) and the ROM has no metadata encryption, so the rebuild rule measured on tucana and bramble does not apply as is. Not measured on this ROM yet: decrypt once in the recovery, then boot Android and check that it still unlocks /data." -ForegroundColor Yellow
    }
  }
  else {
    Write-Host "RESULT: mismatch, rebuild with PLATFORM_SECURITY_PATCH := $target" -ForegroundColor Yellow
  }
}
