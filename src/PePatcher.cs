using System;
using System.Collections.Generic;
using System.IO;
using System.Security.Cryptography;
using System.Text;

namespace AppleMusicTrackFix
{
    public enum PatchStatus
    {
        Patched,
        AlreadyPatched,
        UpstreamFixedOrChanged
    }

    public class PatchResult
    {
        public PatchStatus Status { get; set; }
        public string Message { get; set; }
        public uint SeekBeforeStartRva { get; set; }
        public uint AfterResolvedCallsiteRva { get; set; }
        public uint StubRva { get; set; }
        public string OriginalSha256 { get; set; }
        public string PatchedSha256 { get; set; }
        public uint NewCheckSum { get; set; }
    }

    public static class PePatcher
    {
        private const int SeekPatternLength = 0x2C; // 44 bytes

        // SeekBeforeStartItem: push rbx; sub rsp, 20h; call GetStartItemIndex; if != -1 call SetBeforeStartIndex
        private static readonly int[] SeekBeforeStartPattern = new int[]
        {
            0x40, 0x53, 0x48, 0x83, 0xEC, 0x20, 0x48, 0x8B, 0x01, 0x48, 0x8B, 0xD9,
            0xFF, 0x90, -1,   -1,   0x00, 0x00, 0x83, 0xF8, 0xFF, 0x74, -1,   0x4C,
            0x8B, 0x03, 0x8B, 0xD0, 0x48, 0x8B, 0xCB, 0x41, 0xFF, 0x90, -1,   -1,
            0x00, 0x00, 0x48, 0x83, 0xC4, 0x20, 0x5B, 0xC3
        };

        // StoreFeedTrackList::AfterResolved: IsPlaceholder check, GetCount > 1, clear flag, load this, [call SeekBeforeStartItem]
        private static readonly int[] AfterResolvedPrefixPattern = new int[]
        {
            0x48, 0x8B, 0x01, 0xFF, 0x90, -1,   -1,   0x00, 0x00, 0x84, 0xC0, 0x74, -1,
            0x48, 0x8B, 0x07, 0x48, 0x8B, 0xCF, 0xFF, 0x50, -1,   0x48, 0x83, 0xF8, 0x01,
            0x76, -1,   0xC6, 0x87, -1,   -1,   0x00, 0x00, 0x00, 0x48, 0x8B, 0x07, 0x48,
            0x8B, 0xCF
        };

        private struct SectionHeader
        {
            public string Name;
            public int HeaderOffset;
            public uint VirtualSize;
            public uint VirtualAddress;
            public uint SizeOfRawData;
            public uint PointerToRawData;
        }

        private struct RuntimeFunction
        {
            public uint BeginAddress;
            public uint EndAddress;
            public uint UnwindInfoAddress;
        }

        public static int Main(string[] args)
        {
            if (args == null || args.Length != 2)
            {
                Console.Error.WriteLine("Usage: PePatcher.exe <input-AMPLibraryAgent.exe> <output-AMPLibraryAgent.exe>");
                return 2;
            }

            try
            {
                PatchResult result = PatchFile(args[0], args[1]);
                Console.WriteLine("Status: " + result.Status);
                Console.WriteLine("Message: " + result.Message);
                Console.WriteLine("SeekBeforeStartRva: 0x" + result.SeekBeforeStartRva.ToString("X"));
                Console.WriteLine("AfterResolvedCallsiteRva: 0x" + result.AfterResolvedCallsiteRva.ToString("X"));
                Console.WriteLine("StubRva: 0x" + result.StubRva.ToString("X"));
                Console.WriteLine("OriginalSha256: " + result.OriginalSha256);
                Console.WriteLine("PatchedSha256: " + result.PatchedSha256);
                Console.WriteLine("NewCheckSum: 0x" + result.NewCheckSum.ToString("X"));

                if (result.Status == PatchStatus.UpstreamFixedOrChanged)
                {
                    return 3;
                }
                return 0;
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("Error: " + ex.Message);
                return 1;
            }
        }

        public static PatchResult PatchFile(string inputPath, string outputPath)
        {
            byte[] data = File.ReadAllBytes(inputPath);
            string origHash = ComputeSha256(data);

            if (data.Length < 0x100 || data[0] != (byte)'M' || data[1] != (byte)'Z')
            {
                throw new InvalidDataException("Not a valid PE file (missing MZ header).");
            }

            int peOff = BitConverter.ToInt32(data, 0x3C);
            if (peOff < 0 || peOff + 24 > data.Length ||
                data[peOff] != (byte)'P' || data[peOff + 1] != (byte)'E' ||
                data[peOff + 2] != 0 || data[peOff + 3] != 0)
            {
                throw new InvalidDataException("Not a valid PE file (missing PE signature).");
            }

            ushort machine = BitConverter.ToUInt16(data, peOff + 4);
            ushort numSections = BitConverter.ToUInt16(data, peOff + 6);
            ushort optHeaderSize = BitConverter.ToUInt16(data, peOff + 20);
            if (machine != 0x8664)
            {
                throw new InvalidDataException("Unsupported PE architecture (expected x64, got 0x" + machine.ToString("X4") + ").");
            }

            int optOff = peOff + 24;
            ushort magic = BitConverter.ToUInt16(data, optOff);
            if (magic != 0x020B)
            {
                throw new InvalidDataException("Unsupported PE optional header magic (expected PE32+, got 0x" + magic.ToString("X4") + ").");
            }

            ulong imageBase = BitConverter.ToUInt64(data, optOff + 24);
            int numRvaAndSizes = BitConverter.ToInt32(data, optOff + 108);
            if (numRvaAndSizes < 5)
            {
                throw new InvalidDataException("PE optional header has fewer than 5 data directories.");
            }

            int dataDirOff = optOff + 112;
            int excDirOff = dataDirOff + (3 * 8);
            int secDirOff = dataDirOff + (4 * 8);

            int secTableOff = optOff + optHeaderSize;
            SectionHeader textSec = FindSection(data, secTableOff, numSections, ".text");
            SectionHeader rdataSec = FindSection(data, secTableOff, numSections, ".rdata");
            SectionHeader pdataSec = FindSection(data, secTableOff, numSections, ".pdata");

            List<uint> seekMatches = FindPattern(data, textSec, SeekBeforeStartPattern);
            List<uint> verifiedSeekMatches = new List<uint>();
            for (int i = 0; i < seekMatches.Count; i++)
            {
                if (VerifyVtableLayout(data, imageBase, textSec, rdataSec, seekMatches[i]))
                {
                    verifiedSeekMatches.Add(seekMatches[i]);
                }
            }
            if (verifiedSeekMatches.Count != 1)
            {
                return new PatchResult
                {
                    Status = PatchStatus.UpstreamFixedOrChanged,
                    Message = string.Format(
                        "Expected 1 vtable-backed SeekBeforeStartItem match, found {0} (raw pattern matches: {1}).",
                        verifiedSeekMatches.Count, seekMatches.Count),
                    OriginalSha256 = origHash
                };
            }

            uint seekRva = verifiedSeekMatches[0];
            int seekOff = RvaToOffset(textSec, seekRva);
            uint offBefore = BitConverter.ToUInt32(data, seekOff + 0x22);
            if (offBefore < 16)
            {
                return new PatchResult
                {
                    Status = PatchStatus.UpstreamFixedOrChanged,
                    Message = "Unexpected SetBeforeStartIndex vtable offset: 0x" + offBefore.ToString("X"),
                    SeekBeforeStartRva = seekRva,
                    OriginalSha256 = origHash
                };
            }

            uint offCurrent = offBefore - 8;
            uint offSeek = offBefore - 16;

            List<uint> afterMatches = FindPattern(data, textSec, AfterResolvedPrefixPattern);
            if (afterMatches.Count != 1)
            {
                return new PatchResult
                {
                    Status = PatchStatus.UpstreamFixedOrChanged,
                    Message = string.Format("Expected 1 StoreFeedTrackList::AfterResolved signature match, found {0}.", afterMatches.Count),
                    SeekBeforeStartRva = seekRva,
                    OriginalSha256 = origHash
                };
            }

            uint afterRva = afterMatches[0];
            uint callsiteRva = afterRva + (uint)AfterResolvedPrefixPattern.Length;
            int callsiteOff = RvaToOffset(textSec, callsiteRva);

            byte b0 = data[callsiteOff];
            byte b1 = data[callsiteOff + 1];
            uint callOff = BitConverter.ToUInt32(data, callsiteOff + 2);

            if (b0 == 0xE8 && data[callsiteOff + 5] == 0x90)
            {
                int rel = BitConverter.ToInt32(data, callsiteOff + 1);
                long targetLong = (long)callsiteRva + 5L + rel;
                if (targetLong >= textSec.VirtualAddress && targetLong + SeekPatternLength <= textSec.VirtualAddress + textSec.SizeOfRawData)
                {
                    uint targetRva = (uint)targetLong;
                    int targetOff = RvaToOffset(textSec, targetRva);
                    if (MatchesRelocatedStub(data, seekOff, targetOff, offCurrent))
                    {
                        return new PatchResult
                        {
                            Status = PatchStatus.AlreadyPatched,
                            Message = "Binary is already patched (AfterResolved calls SeekToStartItem at 0x" + targetRva.ToString("X") + ").",
                            SeekBeforeStartRva = seekRva,
                            AfterResolvedCallsiteRva = callsiteRva,
                            StubRva = targetRva,
                            OriginalSha256 = origHash,
                            PatchedSha256 = origHash,
                            NewCheckSum = BitConverter.ToUInt32(data, optOff + 64)
                        };
                    }
                }
            }

            if (b0 != 0xFF || b1 != 0x90 || callOff != offSeek)
            {
                return new PatchResult
                {
                    Status = PatchStatus.UpstreamFixedOrChanged,
                    Message = string.Format(
                        "StoreFeedTrackList::AfterResolved at 0x{0:X} no longer calls SeekBeforeStartItem (vtable+0x{1:X}). Apple may have fixed or refactored this code.",
                        callsiteRva, offSeek),
                    SeekBeforeStartRva = seekRva,
                    AfterResolvedCallsiteRva = callsiteRva,
                    OriginalSha256 = origHash
                };
            }

            // 1. Place SeekToStartItem stub in 16-byte aligned zero slack at end of .text
            uint stubRva = (textSec.VirtualAddress + textSec.VirtualSize + 15u) & ~15u;
            if (stubRva + SeekPatternLength > textSec.VirtualAddress + textSec.SizeOfRawData)
            {
                throw new InvalidOperationException("Not enough slack space at the end of .text for SeekToStartItem stub.");
            }

            int stubOff = RvaToOffset(textSec, stubRva);
            for (int i = 0; i < SeekPatternLength; i++)
            {
                if (data[stubOff + i] != 0)
                {
                    throw new InvalidOperationException("Expected zero slack at .text RVA 0x" + stubRva.ToString("X") + ".");
                }
            }

            Buffer.BlockCopy(data, seekOff, data, stubOff, SeekPatternLength);
            WriteUInt32(data, stubOff + 0x22, offCurrent);

            uint newTextVSize = (stubRva + SeekPatternLength) - textSec.VirtualAddress;
            WriteUInt32(data, textSec.HeaderOffset + 8, newTextVSize);

            // 2. Redirect AfterResolved call site: call stubRva; nop
            int newRel = (int)((long)stubRva - ((long)callsiteRva + 5L));
            data[callsiteOff] = 0xE8;
            WriteInt32(data, callsiteOff + 1, newRel);
            data[callsiteOff + 5] = 0x90;

            // 3. Register RUNTIME_FUNCTION for the stub in .pdata (sorted by BeginAddress)
            uint pdataVSize = pdataSec.VirtualSize;
            uint excDirVa = BitConverter.ToUInt32(data, excDirOff);
            uint excDirSize = BitConverter.ToUInt32(data, excDirOff + 4);
            if (excDirVa != pdataSec.VirtualAddress || excDirSize != pdataVSize)
            {
                throw new InvalidOperationException("Exception directory does not match .pdata section bounds.");
            }
            if (pdataVSize % 12 != 0 || pdataVSize + 12 > pdataSec.SizeOfRawData)
            {
                throw new InvalidOperationException("Not enough slack space in .pdata for new unwind entry.");
            }

            int pdataRaw = (int)pdataSec.PointerToRawData;
            for (int i = 0; i < 12; i++)
            {
                if (data[pdataRaw + (int)pdataVSize + i] != 0)
                {
                    throw new InvalidOperationException("Expected zero slack at end of .pdata.");
                }
            }

            int entryCount = (int)(pdataVSize / 12);
            List<RuntimeFunction> funcs = new List<RuntimeFunction>(entryCount + 1);
            uint unwindRva = 0;
            bool foundSeek = false;
            for (int i = 0; i < entryCount; i++)
            {
                int off = pdataRaw + (i * 12);
                RuntimeFunction rf = new RuntimeFunction
                {
                    BeginAddress = BitConverter.ToUInt32(data, off),
                    EndAddress = BitConverter.ToUInt32(data, off + 4),
                    UnwindInfoAddress = BitConverter.ToUInt32(data, off + 8)
                };
                if (rf.BeginAddress == seekRva)
                {
                    unwindRva = rf.UnwindInfoAddress;
                    foundSeek = true;
                }
                funcs.Add(rf);
            }

            if (!foundSeek)
            {
                throw new InvalidOperationException("Could not find SeekBeforeStartItem unwind entry in .pdata.");
            }

            RuntimeFunction newRf = new RuntimeFunction
            {
                BeginAddress = stubRva,
                EndAddress = stubRva + SeekPatternLength,
                UnwindInfoAddress = unwindRva
            };

            int insertIdx = funcs.Count;
            for (int i = 0; i < funcs.Count; i++)
            {
                if (funcs[i].BeginAddress > stubRva)
                {
                    insertIdx = i;
                    break;
                }
            }
            funcs.Insert(insertIdx, newRf);

            for (int i = 0; i < funcs.Count - 1; i++)
            {
                if (funcs[i].EndAddress > funcs[i + 1].BeginAddress)
                {
                    throw new InvalidOperationException(".pdata entries would overlap or become unsorted.");
                }
            }

            for (int i = 0; i < funcs.Count; i++)
            {
                int off = pdataRaw + (i * 12);
                WriteUInt32(data, off, funcs[i].BeginAddress);
                WriteUInt32(data, off + 4, funcs[i].EndAddress);
                WriteUInt32(data, off + 8, funcs[i].UnwindInfoAddress);
            }

            uint newPdataVSize = pdataVSize + 12;
            WriteUInt32(data, pdataSec.HeaderOffset + 8, newPdataVSize);
            WriteUInt32(data, excDirOff + 4, newPdataVSize);

            // 4. Clear invalidated Authenticode security directory and truncate trailing signature
            uint secVa = BitConverter.ToUInt32(data, secDirOff);
            uint secSize = BitConverter.ToUInt32(data, secDirOff + 4);
            if (secVa != 0 && secSize != 0)
            {
                if ((long)secVa + secSize != data.Length)
                {
                    throw new InvalidOperationException("Security directory does not end at EOF; refusing to truncate.");
                }
                WriteUInt32(data, secDirOff, 0);
                WriteUInt32(data, secDirOff + 4, 0);
                byte[] trimmed = new byte[secVa];
                Buffer.BlockCopy(data, 0, trimmed, 0, (int)secVa);
                data = trimmed;
            }

            // 5. Recompute PE optional header CheckSum
            int checksumOff = optOff + 64;
            WriteUInt32(data, checksumOff, 0);
            uint checksum = ComputePeChecksum(data, checksumOff);
            WriteUInt32(data, checksumOff, checksum);

            string outDir = Path.GetDirectoryName(Path.GetFullPath(outputPath));
            if (!string.IsNullOrEmpty(outDir) && !Directory.Exists(outDir))
            {
                Directory.CreateDirectory(outDir);
            }
            File.WriteAllBytes(outputPath, data);

            return new PatchResult
            {
                Status = PatchStatus.Patched,
                Message = string.Format("Patched AfterResolved (0x{0:X}) -> SeekToStartItem (0x{1:X}).", callsiteRva, stubRva),
                SeekBeforeStartRva = seekRva,
                AfterResolvedCallsiteRva = callsiteRva,
                StubRva = stubRva,
                OriginalSha256 = origHash,
                PatchedSha256 = ComputeSha256(data),
                NewCheckSum = checksum
            };
        }

        private static bool VerifyVtableLayout(byte[] data, ulong imageBase, SectionHeader textSec, SectionHeader rdataSec, uint seekRva)
        {
            ulong targetPtr = imageBase + seekRva;
            int start = (int)rdataSec.PointerToRawData;
            int end = start + (int)rdataSec.VirtualSize - 24;

            for (int off = start; off <= end; off += 8)
            {
                if (BitConverter.ToUInt64(data, off) != targetPtr)
                {
                    continue;
                }

                ulong currentPtr = BitConverter.ToUInt64(data, off + 8);
                ulong beforePtr = BitConverter.ToUInt64(data, off + 16);
                if (currentPtr < imageBase || beforePtr < imageBase)
                {
                    continue;
                }

                ulong currentRvaL = currentPtr - imageBase;
                ulong beforeRvaL = beforePtr - imageBase;
                if (!IsInSection(textSec, currentRvaL, 0x20) || !IsInSection(textSec, beforeRvaL, 0x30))
                {
                    continue;
                }

                int curOff = RvaToOffset(textSec, (uint)currentRvaL);
                int befOff = RvaToOffset(textSec, (uint)beforeRvaL);
                // SetBeforeStartIndex decrements the mapped index via `lea edx, [rax - 1]` (8d 50 ff); SetCurrentIndex does not.
                if (ContainsBytes(data, befOff, 0x30, 0x8D, 0x50, 0xFF) &&
                    !ContainsBytes(data, curOff, 0x20, 0x8D, 0x50, 0xFF))
                {
                    return true;
                }
            }

            return false;
        }

        private static bool MatchesRelocatedStub(byte[] data, int seekOff, int stubOff, uint offCurrent)
        {
            for (int i = 0; i < SeekPatternLength; i++)
            {
                if (i >= 0x22 && i < 0x26)
                {
                    continue;
                }
                if (data[seekOff + i] != data[stubOff + i])
                {
                    return false;
                }
            }
            return BitConverter.ToUInt32(data, stubOff + 0x22) == offCurrent;
        }

        private static bool IsInSection(SectionHeader sec, ulong rva, uint size)
        {
            return rva >= sec.VirtualAddress && rva + size <= sec.VirtualAddress + sec.VirtualSize;
        }

        private static bool ContainsBytes(byte[] data, int offset, int length, byte b0, byte b1, byte b2)
        {
            int limit = offset + length - 2;
            for (int i = offset; i < limit; i++)
            {
                if (data[i] == b0 && data[i + 1] == b1 && data[i + 2] == b2)
                {
                    return true;
                }
            }
            return false;
        }

        private static SectionHeader FindSection(byte[] data, int secTableOff, int numSections, string name)
        {
            for (int i = 0; i < numSections; i++)
            {
                int off = secTableOff + (i * 40);
                string sName = Encoding.ASCII.GetString(data, off, 8).TrimEnd('\0');
                if (sName == name)
                {
                    return new SectionHeader
                    {
                        Name = sName,
                        HeaderOffset = off,
                        VirtualSize = BitConverter.ToUInt32(data, off + 8),
                        VirtualAddress = BitConverter.ToUInt32(data, off + 12),
                        SizeOfRawData = BitConverter.ToUInt32(data, off + 16),
                        PointerToRawData = BitConverter.ToUInt32(data, off + 20)
                    };
                }
            }
            throw new InvalidDataException("Missing required PE section: " + name);
        }

        private static int RvaToOffset(SectionHeader sec, uint rva)
        {
            return (int)(sec.PointerToRawData + (rva - sec.VirtualAddress));
        }

        private static List<uint> FindPattern(byte[] data, SectionHeader sec, int[] pattern)
        {
            List<uint> matches = new List<uint>();
            int start = (int)sec.PointerToRawData;
            int length = (int)sec.VirtualSize;
            int plen = pattern.Length;
            int limit = start + length - plen;

            int firstFixed = 0;
            for (int i = 0; i < plen; i++)
            {
                if (pattern[i] >= 0)
                {
                    firstFixed = i;
                    break;
                }
            }
            byte fb = (byte)pattern[firstFixed];

            for (int pos = start; pos <= limit; pos++)
            {
                if (data[pos + firstFixed] != fb)
                {
                    continue;
                }
                bool ok = true;
                for (int k = 0; k < plen; k++)
                {
                    if (pattern[k] >= 0 && data[pos + k] != pattern[k])
                    {
                        ok = false;
                        break;
                    }
                }
                if (ok)
                {
                    matches.Add(sec.VirtualAddress + (uint)(pos - start));
                }
            }
            return matches;
        }

        private static uint ComputePeChecksum(byte[] data, int checksumOff)
        {
            ulong sum = 0;
            int len = data.Length;
            int i = 0;
            while (i + 1 < len)
            {
                if (i == checksumOff || i == checksumOff + 2)
                {
                    i += 2;
                    continue;
                }
                uint word = (uint)(data[i] | (data[i + 1] << 8));
                sum += word;
                sum = (sum & 0xFFFFFFFFUL) + (sum >> 32);
                i += 2;
            }
            if (i < len)
            {
                sum += data[i];
                sum = (sum & 0xFFFFFFFFUL) + (sum >> 32);
            }
            while ((sum >> 16) != 0)
            {
                sum = (sum & 0xFFFFUL) + (sum >> 16);
            }
            return (uint)(sum + (ulong)len);
        }

        private static void WriteUInt32(byte[] data, int offset, uint value)
        {
            byte[] b = BitConverter.GetBytes(value);
            Buffer.BlockCopy(b, 0, data, offset, 4);
        }

        private static void WriteInt32(byte[] data, int offset, int value)
        {
            byte[] b = BitConverter.GetBytes(value);
            Buffer.BlockCopy(b, 0, data, offset, 4);
        }

        private static string ComputeSha256(byte[] data)
        {
            using (SHA256 sha = SHA256.Create())
            {
                byte[] hash = sha.ComputeHash(data);
                StringBuilder sb = new StringBuilder(hash.Length * 2);
                for (int i = 0; i < hash.Length; i++)
                {
                    sb.Append(hash[i].ToString("X2"));
                }
                return sb.ToString();
            }
        }
    }
}
