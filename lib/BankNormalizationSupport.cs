using System;
using System.IO;
using System.Text;

namespace SengledReclaim
{
    // Experimental helper for hubs that arrive with Bank2 active.
    // It preserves the target bank's first 0x30000 bytes, copies the known-good
    // running kernel area from the source bank, and advances the Realtek bank
    // mark by exactly one. The normal Bank1-active path remains unchanged.
    public static class BankNormalizationSupport
    {
        public const int KernelPartSize = 0x130000;
        public const int RootfsPartSize = 0x2D0000;
        public const int KernelHeaderOffset = 0x30000;

        private static UInt16 U16LE(byte[] b, int o) { return (UInt16)(b[o] | (b[o + 1] << 8)); }
        private static UInt32 U32LE(byte[] b, int o) { return (UInt32)(b[o] | (b[o+1]<<8) | (b[o+2]<<16) | (b[o+3]<<24)); }
        private static UInt64 U64LE(byte[] b, int o)
        {
            UInt64 v = 0;
            for (int i = 7; i >= 0; i--) v = (v << 8) | b[o + i];
            return v;
        }
        private static UInt32 U32BE(byte[] b, int o) { return ((UInt32)b[o]<<24) | ((UInt32)b[o+1]<<16) | ((UInt32)b[o+2]<<8) | b[o+3]; }
        private static void PutU32BE(byte[] b, int o, UInt32 v) { b[o]=(byte)(v>>24); b[o+1]=(byte)(v>>16); b[o+2]=(byte)(v>>8); b[o+3]=(byte)v; }
        private static UInt16 SumBE16(byte[] b, int off, int len)
        {
            UInt32 sum = 0;
            int end = off + len;
            int i = off;
            while (i < end)
            {
                UInt16 w = (UInt16)(b[i] << 8);
                if (i + 1 < end) w |= b[i + 1];
                sum = (sum + w) & 0xFFFFU;
                i += 2;
            }
            return (UInt16)sum;
        }
        private static bool Sig(byte[] b, int o, string s)
        {
            byte[] x = Encoding.ASCII.GetBytes(s);
            if (o + x.Length > b.Length) return false;
            for (int i=0;i<x.Length;i++) if (b[o+i]!=x[i]) return false;
            return true;
        }
        private static bool AllFF(byte[] b, int off)
        {
            for (int i = off; i < b.Length; i++) if (b[i] != 0xFF) return false;
            return true;
        }

        public static UInt32 ReadKernelMark(string path)
        {
            byte[] b = File.ReadAllBytes(path);
            if (b.Length != KernelPartSize || !Sig(b, KernelHeaderOffset, "cr6c"))
                throw new InvalidDataException("Kernel partition does not match the proven cr6c layout");
            return U32BE(b, KernelHeaderOffset + 8);
        }

        public static string BuildKernelFromSource(string sourceKernelPath, string targetKernelPath, string outputPath)
        {
            byte[] src = File.ReadAllBytes(sourceKernelPath);
            byte[] target = File.ReadAllBytes(targetKernelPath);
            if (src.Length != KernelPartSize || target.Length != KernelPartSize)
                throw new InvalidDataException("Both kernel partitions must be exactly 0x130000 bytes");
            if (!Sig(src, KernelHeaderOffset, "cr6c") || !Sig(target, KernelHeaderOffset, "cr6c"))
                throw new InvalidDataException("Expected cr6c headers at 0x30000 in both kernel partitions");

            UInt32 sourceMark = U32BE(src, KernelHeaderOffset + 8);
            UInt32 targetMark = U32BE(target, KernelHeaderOffset + 8);
            UInt32 len = U32BE(src, KernelHeaderOffset + 12);
            UInt32 load = U32BE(src, KernelHeaderOffset + 4);

            // Only advance marks from the stock/reclaim range proven on these hubs.
            if (sourceMark < 0xFFFFFFF0U || sourceMark >= 0xFFFFFFFEU)
                throw new InvalidDataException(String.Format("Unexpected source bank mark 0x{0:X8}; refusing experimental mark advance", sourceMark));
            UInt32 newMark = sourceMark + 1U;
            if (targetMark >= newMark)
                throw new InvalidDataException(String.Format("Target bank mark 0x{0:X8} is equal/newer than proposed 0x{1:X8}", targetMark, newMark));
            if ((UInt64)KernelHeaderOffset + 16U + len > (UInt64)src.Length)
                throw new InvalidDataException("Source kernel payload length is out of range");
            if (SumBE16(src, KernelHeaderOffset + 16, (int)len) != 0)
                throw new InvalidDataException("Source kernel payload checksum is not zero");

            byte[] output = new byte[KernelPartSize];
            Buffer.BlockCopy(target, 0, output, 0, KernelHeaderOffset);
            Buffer.BlockCopy(src, KernelHeaderOffset, output, KernelHeaderOffset, KernelPartSize - KernelHeaderOffset);
            PutU32BE(output, KernelHeaderOffset + 8, newMark);
            UInt32 outLen = U32BE(output, KernelHeaderOffset + 12);
            if (SumBE16(output, KernelHeaderOffset + 16, (int)outLen) != 0)
                throw new InvalidDataException("Output kernel checksum failed");
            File.WriteAllBytes(outputPath, output);
            return String.Format("Kernel OK: source mark=0x{0:X8}, target mark=0x{1:X8}, new mark=0x{2:X8}, load=0x{3:X8}, payload={4}", sourceMark, targetMark, newMark, load, outLen);
        }

        public static string Verify(string kernelPath, string rootfsPath)
        {
            byte[] k = File.ReadAllBytes(kernelPath), r = File.ReadAllBytes(rootfsPath);
            if (k.Length != KernelPartSize) throw new InvalidDataException("Kernel output size mismatch");
            if (r.Length != RootfsPartSize) throw new InvalidDataException("Rootfs output size mismatch");
            if (!Sig(k, KernelHeaderOffset, "cr6c")) throw new InvalidDataException("Bad output kernel signature");
            UInt32 mark = U32BE(k, KernelHeaderOffset + 8), len = U32BE(k, KernelHeaderOffset + 12);
            if (mark < 0xFFFFFFF1U || mark >= 0xFFFFFFFFU) throw new InvalidDataException("Bad output bank mark");
            if ((UInt64)KernelHeaderOffset + 16U + len > (UInt64)k.Length || SumBE16(k, KernelHeaderOffset + 16, (int)len) != 0)
                throw new InvalidDataException("Bad output kernel payload checksum");
            if (!Sig(r, 0, "hsqs") || U32LE(r, 12) != 131072U || U16LE(r, 20) != 2 || U16LE(r, 28) != 4 || U16LE(r, 30) != 0)
                throw new InvalidDataException("Bad output SquashFS header");
            UInt64 bytesUsed = U64LE(r, 40);
            UInt32 field = U32BE(r, 8);
            UInt64 checkLen64 = (UInt64)field + 640U + 2U;
            if (checkLen64 > (UInt64)r.Length || checkLen64 > Int32.MaxValue) throw new InvalidDataException("Realtek rootfs checked length out of range");
            int checkLen = (int)checkLen64;
            if (SumBE16(r, 0, checkLen) != 0) throw new InvalidDataException("Realtek rootfs checksum failed");
            if (!AllFF(r, checkLen)) throw new InvalidDataException("Rootfs partition tail is not all 0xFF");
            return String.Format("VERIFY PASS: kernel mark=0x{0:X8}, kernel checksum=0; SquashFS 4.0 LZMA block=131072 bytes_used={1}; Realtek checksum=0", mark, bytesUsed);
        }
    }
}
