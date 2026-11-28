using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public sealed class RivetWorkload : IDisposable
{
    public const int MaxVectorTransactions = 320;
    public const int MaxTraceBytes = 768 * 1024;
    public const int MaxStagedInputBytes = 768 * 1024;
    private const int ChunkBytes = 1024;
    private const int SampleFirst = 4;
    private const int SampleStride = 1024;
    private const int SampleThrough = 16384;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(string path, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeviceIoControl(SafeFileHandle h, uint ioctl, IntPtr input,
        uint inputBytes, [Out] byte[] output, uint outputBytes, out uint returned, IntPtr overlapped);

    public sealed class Access
    {
        public string Utc { get; set; }
        public string Operation { get; set; }
        public int Index { get; set; }
        public string ValueHex { get; set; }
    }

    public sealed class Result
    {
        public ulong Cycles { get; set; }
        public double WallTimeMilliseconds { get; set; }
        public long StatusReads { get; set; }
        public long IngressWrites { get; set; }
        public DigestScope[] DigestScopes { get; set; }
        public string OutputHex { get; set; }
        public Access[] Transactions { get; set; }
    }

    public sealed class DigestScope
    {
        public ulong Cycles { get; set; }
        public ulong AcceptedBytes { get; set; }
        public int RestoredPrefixBytes { get; set; }
    }

    public sealed class Job
    {
        internal readonly byte[] Message;
        internal readonly byte[] Key;
        internal readonly int FirstSave;
        internal readonly int SecondSave;

        public Job(string messageHex, bool keyed, string keyHex, int firstSave, int secondSave)
        {
            Message = Decode(messageHex, 65536);
            Key = keyed ? Decode(keyHex, 131) : null;
            if (firstSave < 0 || secondSave < 0 ||
                (firstSave != 0 && (firstSave >= Message.Length || firstSave % 4 != 0)) ||
                (secondSave != 0 && (firstSave == 0 || secondSave <= firstSave ||
                                     secondSave >= Message.Length || secondSave % 4 != 0)))
                throw new ArgumentException("Invalid context split");
            FirstSave = firstSave;
            SecondSave = secondSave;
        }
    }

    private readonly SafeFileHandle handle;
    private readonly IntPtr bar;
    private readonly List<Access> trace = new List<Access>();
    private long statusReads;
    private long ingressWrites;
    public string ObservedMagic { get; private set; }
    public string ObservedRoleId { get; private set; }
    public string ObservedRoleVersion { get; private set; }
    public Access[] Observations { get; private set; }

    public RivetWorkload(string devicePath, string expectedMagic)
    {
        if (String.IsNullOrEmpty(devicePath) ||
            !devicePath.StartsWith(@"\\?\PCI#", StringComparison.OrdinalIgnoreCase))
            throw new ArgumentException("Managed PCI device path is invalid");
        handle = CreateFileW(devicePath, 0xC0000000U, 3U, IntPtr.Zero, 3U, 0U, IntPtr.Zero);
        if (handle.IsInvalid)
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Opening the managed PCI device failed");
        try
        {
            byte[] response = new byte[16];
            uint returned;
            if (!DeviceIoControl(handle, 0xB0B28004U, IntPtr.Zero, 0, response, 16, out returned, IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Mapping managed BAR0 failed");
            if (IntPtr.Size != 8 || returned != 16 || BitConverter.ToInt64(response, 0) == 0)
                throw new InvalidOperationException("Invalid BAR0 response");
            bar = new IntPtr(BitConverter.ToInt64(response, 0));
            VerifyIdentity(expectedMagic);
        }
        catch
        {
            handle.Dispose();
            throw;
        }
    }

    private static string Hex(ulong value) { return "0x" + value.ToString("x16", CultureInfo.InvariantCulture); }

    private void VerifyIdentity(string expectedMagic)
    {
        ulong magic = Read(0), roleId = Read(1), roleVersion = Read(2);
        ObservedMagic = Hex(magic);
        ObservedRoleId = Hex(roleId);
        ObservedRoleVersion = Hex(roleVersion);
        if (ObservedMagic != expectedMagic || roleId != 0x00025249UL || roleVersion != 0x00020000UL)
            throw new InvalidOperationException("Rivet-H2 identity mismatch: " +
                ObservedMagic + "/" + ObservedRoleId + "/" + ObservedRoleVersion);
        Observations = trace.ToArray();
    }

    private static bool Sample(long count)
    {
        return count <= SampleFirst || (count <= SampleThrough && count % SampleStride == 0);
    }

    private void Record(string op, int reg, ulong value)
    {
        if (trace.Count >= MaxVectorTransactions)
            throw new InvalidOperationException("SoftReg transaction capture exceeded its bound");
        trace.Add(new Access { Utc = DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture),
                               Operation = op, Index = reg, ValueHex = Hex(value) });
    }

    private ulong Read(int reg)
    {
        Thread.MemoryBarrier();
        ulong value = unchecked((ulong)Marshal.ReadInt64(IntPtr.Add(bar, 0x800000 + 8 * reg)));
        Thread.MemoryBarrier();
        if (reg != 3 || Sample(++statusReads))
            Record("read", reg, value);
        return value;
    }

    private void Write(int reg, ulong value)
    {
        Thread.MemoryBarrier();
        Marshal.WriteInt64(IntPtr.Add(bar, 0x800000 + 8 * reg), unchecked((long)value));
        Thread.MemoryBarrier();
        if (reg != 5 || Sample(++ingressWrites) || (value & (1UL << 36)) != 0)
            Record("write", reg, value);
    }

    private void Wait(int mask, string phase)
    {
        long start = Stopwatch.GetTimestamp();
        int polls = 0;
        do
        {
            ulong status = Read(3);
            if ((status & 0x48UL) != 0)
                throw new InvalidOperationException(phase + ": status=" + Hex(status) + " transport=" + Hex(Read(14)));
            if ((status & (uint)mask) == (uint)mask)
                return;
            if ((++polls & 63) == 0)
                Thread.Yield();
            else
                Thread.SpinWait(32);
        } while (Stopwatch.GetTimestamp() - start < 3 * Stopwatch.Frequency);
        throw new TimeoutException("Timed out waiting for FPGA " + phase);
    }

    private void Command(uint op)
    {
        Wait(0x20, "command ready");
        Write(4, op);
    }

    private void WriteBeat(byte[] bytes, int p, int n, bool last, bool key)
    {
        ulong word = 0;
        for (int i = 0; i < n; ++i)
            word |= (ulong)bytes[p + i] << (24 - 8 * i);
        ulong keep = (15UL << (4 - n)) & 15UL;
        Wait(0x10, "ingress ready");
        Write(5, word | (keep << 32) | (last ? 1UL << 36 : 0UL) | (key ? 1UL << 37 : 0UL));
    }

    private void Stream(byte[] bytes, int first, int end, bool final, bool key)
    {
        if (!final && (end - first) % 4 != 0)
            throw new ArgumentException("A non-final programmed prefix must contain whole beats");
        if (final && first == end)
            WriteBeat(bytes, first, 0, true, key);
        for (int chunk = first; chunk < end; chunk += ChunkBytes)
        {
            int limit = Math.Min(end, chunk + ChunkBytes);
            for (int p = chunk; p < limit; p += 4)
            {
                int n = Math.Min(4, limit - p);
                WriteBeat(bytes, p, n, final && p + n == end, key);
            }
        }
    }

    private static int Nibble(char digit)
    {
        if (digit >= '0' && digit <= '9')
            return digit - '0';
        if (digit >= 'a' && digit <= 'f')
            return digit - 'a' + 10;
        throw new ArgumentException("Expected lowercase hexadecimal");
    }

    private static byte[] Decode(string hex, int maxBytes)
    {
        if (hex == null || hex.Length % 2 != 0 || hex.Length > 2 * maxBytes)
            throw new ArgumentException("Invalid SoftReg vector byte string");
        byte[] bytes = new byte[hex.Length / 2];
        for (int i = 0; i < bytes.Length; ++i)
            bytes[i] = (byte)((Nibble(hex[2 * i]) << 4) | Nibble(hex[2 * i + 1]));
        return bytes;
    }

    private void Cancel()
    {
        Write(4, 5);
        Wait(0x20, "cancel ready");
    }

    private void Begin(Job job)
    {
        if (job.Key != null)
        {
            Command(1);
            Stream(job.Key, 0, job.Key.Length, true, true);
            Command(2);
        }
        else
            Command(0);
    }

    private ulong[] Park(Job job, int first, int split)
    {
        Stream(job.Message, first, split, false, false);
        Wait(0x30, "prefix retired");
        Command(3);
        Wait(0x04, "context valid");
        ulong[] context = new ulong[24];
        for (int i = 0; i < context.Length; ++i)
            context[i] = Read(0x40 + i);
        ulong count = (context[23] >> 48) | ((context[22] & 0x0000ffffffffffffUL) << 16);
        ulong format = job.Key == null ? 0x000152485632UL : 0x030152485632UL;
        int used = split % 64;
        if ((context[23] & 0x0000ffffffffffffUL) != format || count != (ulong)split ||
            ((context[22] >> 48) & 0xffUL) != (ulong)used)
            throw new InvalidOperationException("Saved context format, mode or count differs");
        for (int i = 0; i < 81; ++i)
        {
            byte value = (byte)(context[i / 8] >> (56 - 8 * (i % 8)));
            byte expected = i >= 17 && i < 17 + used ? job.Message[split - used + i - 17] : (byte)0;
            if (value != expected)
                throw new InvalidOperationException("Saved context tail or reserved bytes differ");
        }
        Write(6, 2);
        Wait(0x20, "context acknowledgement");
        Cancel();
        return context;
    }

    private void Restore(ulong[] context)
    {
        for (int i = 0; i < context.Length; ++i)
            Write(0x40 + i, context[i]);
        Command(4);
        Wait(0x30, "context restored");
    }

    private void Finish(Job job, int split, StringBuilder digests, List<DigestScope> scopes)
    {
        Stream(job.Message, split, job.Message.Length, true, false);
        Wait(0x82, "digest and elapsed counter retired");
        ulong cycles = Read(12);
        ulong accepted = Read(13);
        if (cycles == 0 || accepted != (ulong)(job.Message.Length - split) || Read(14) != 0)
            throw new InvalidOperationException("Invalid observed cycle, byte or error counter");
        for (int i = 0; i < 4; ++i)
            digests.Append(Read(0x10 + i).ToString("x16", CultureInfo.InvariantCulture));
        Write(6, 1);
        Wait(0x20, "digest acknowledgement");
        scopes.Add(new DigestScope { Cycles = cycles, AcceptedBytes = accepted, RestoredPrefixBytes = split });
    }

    private void Interleave(Job a, Job b, StringBuilder digests, List<DigestScope> scopes)
    {
        Begin(a);
        ulong[] contextA = Park(a, 0, a.FirstSave);
        Begin(b);
        ulong[] contextB = Park(b, 0, b.FirstSave);
        Restore(contextA);
        contextA = Park(a, a.FirstSave, a.SecondSave);
        Restore(contextB);
        contextB = Park(b, b.FirstSave, b.SecondSave);
        Restore(contextA);
        Finish(a, a.SecondSave, digests, scopes);
        Cancel();
        Restore(contextB);
        Finish(b, b.SecondSave, digests, scopes);
    }

    public Result Run(Job[] jobs)
    {
        trace.Clear();
        statusReads = ingressWrites = 0;
        Stopwatch wall = Stopwatch.StartNew();
        StringBuilder digests = new StringBuilder(64 * jobs.Length);
        List<DigestScope> scopes = new List<DigestScope>(jobs.Length);
        Cancel();
        if (jobs.Length == 2)
            Interleave(jobs[0], jobs[1], digests, scopes);
        else
        {
            foreach (Job job in jobs)
            {
                Begin(job);
                if (job.FirstSave != 0)
                    Restore(Park(job, 0, job.FirstSave));
                Finish(job, job.FirstSave, digests, scopes);
            }
        }
        ulong totalCycles = 0;
        foreach (DigestScope scope in scopes)
            totalCycles = checked(totalCycles + scope.Cycles);
        return new Result {
            Cycles = totalCycles, WallTimeMilliseconds = wall.Elapsed.TotalMilliseconds,
            StatusReads = statusReads, IngressWrites = ingressWrites, DigestScopes = scopes.ToArray(),
            OutputHex = digests.ToString(), Transactions = trace.ToArray()
        };
    }

    public void Dispose() { handle.Dispose(); }
}
