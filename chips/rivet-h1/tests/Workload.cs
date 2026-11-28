using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public sealed class RivetH1BoardWorkload : IDisposable
{
    private const uint MapBar0 = 0xB0B28004U;
    private const int Base = 0x800000;
    private const ulong Magic = 0x52495645545f4831UL;
    private const ulong Identity = 0x0002000000025248UL;
    private const int StreamRegister = 0x14;
    private const int MaxPayloadBytes = 65536;
    private const int NoProgressMilliseconds = 3000;
    // Attempt 28's cold 1024-byte row took 68.611 us/word, including host overhead.
    private const double AbsoluteMillisecondsPerWord = 0.150;
    private readonly SafeFileHandle handle;
    private readonly IntPtr bar;
    public readonly List<Transfer> IdentityObservations = new List<Transfer>();

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(string path, uint access, uint share,
        IntPtr attributes, uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeviceIoControl(SafeFileHandle target, uint ioctl, IntPtr input,
        uint inputSize, [Out] byte[] output, uint outputSize, out uint returned, IntPtr overlapped);

    public sealed class Transfer
    {
        public string Utc { get; set; }
        public string Operation { get; set; }
        public int Word { get; set; }
        public string ValueHex { get; set; }
        public int PollAttempts { get; set; }
    }

    public sealed class Observation
    {
        public string id { get; set; }
        public ulong cycles { get; set; }
        public long mmio_wall_ns { get; set; }
        public List<object> transactions { get; set; }
        public string output_hex { get; set; }
    }

    public sealed class StreamTransfer
    {
        public string Operation { get { return "ready-write-packed/v1"; } }
        public int Word { get { return StreamRegister; } }
        public int FirstBeat { get; set; }
        public int BeatCount { get; set; }
        public string DataBase64 { get; set; }
    }

    private sealed class StreamCapture
    {
        private const int BeatsPerRecord = 1024;
        // Each entry contains the actual 32-bit write, then the positive ready-read count, both big-endian.
        private readonly byte[] buffer = new byte[8 * BeatsPerRecord];
        private readonly List<object> log;
        private int flushed;
        private int pending;

        public StreamCapture(List<object> log) { this.log = log; }

        private void Store(int offset, uint value)
        {
            for (int i = 0; i < 4; i++)
                buffer[offset + i] = (byte)((value >> (24 - 8 * i)) & 0xFFU);
        }

        public void Add(uint written, int polls)
        {
            if (polls <= 0)
                throw new InvalidOperationException("Input write without a ready read");
            Store(8 * pending, written);
            Store(8 * pending + 4, (uint)polls);
            if (++pending == BeatsPerRecord)
                Flush();
        }

        private void Flush()
        {
            if (pending == 0)
                return;
            int bytes = 8 * pending;
            string encoded = Convert.ToBase64String(buffer, 0, bytes);
            byte[] decoded = Convert.FromBase64String(encoded);
            if (decoded.Length != bytes)
                throw new InvalidOperationException("Packed input record length mismatch");
            for (int i = 0; i < bytes; i++)
                if (decoded[i] != buffer[i])
                    throw new InvalidOperationException("Packed input record round-trip mismatch");
            log.Add(new StreamTransfer {
                FirstBeat = flushed, BeatCount = pending, DataBase64 = encoded,
            });
            flushed += pending;
            pending = 0;
        }

        public void Finish(int expectedBeats)
        {
            Flush();
            if (flushed != expectedBeats)
                throw new InvalidOperationException("Packed input write count mismatch");
        }
    }

    private sealed class VectorDeadline
    {
        public readonly Stopwatch Clock = Stopwatch.StartNew();
        private readonly string vector;
        private readonly double absoluteMilliseconds;
        private double progressMilliseconds;

        public VectorDeadline(string vector, int beats)
        {
            this.vector = vector;
            absoluteMilliseconds = NoProgressMilliseconds + beats * AbsoluteMillisecondsPerWord;
        }

        public void Check(string operation, int register = -1, ulong last = 0, int beat = -1)
        {
            double elapsed = Clock.Elapsed.TotalMilliseconds;
            string limit = elapsed >= absoluteMilliseconds ? "absolute" :
                           elapsed - progressMilliseconds >= NoProgressMilliseconds ? "no-progress" : null;
            if (limit != null)
                throw new TimeoutException(String.Format(CultureInfo.InvariantCulture,
                    "{0}: {1} deadline at {2} (reg {3}, last 0x{4:x16}, beat {5}, elapsed {6:F1} ms)",
                    vector, limit, operation, register, last, beat, elapsed));
        }

        public void Progress() { progressMilliseconds = Clock.Elapsed.TotalMilliseconds; }
    }

    public RivetH1BoardWorkload(string devicePath)
    {
        if (IntPtr.Size != 8 || String.IsNullOrEmpty(devicePath) ||
            !devicePath.StartsWith(@"\\?\PCI#", StringComparison.OrdinalIgnoreCase))
            throw new ArgumentException("Expected 64-bit PCIe device interface");
        handle = CreateFileW(devicePath, 0xC0000000U, 3U, IntPtr.Zero, 3U, 0U, IntPtr.Zero);
        if (handle.IsInvalid)
        {
            int error = Marshal.GetLastWin32Error();
            handle.Dispose();
            throw new Win32Exception(error, "CreateFileW failed");
        }
        try
        {
            byte[] response = new byte[16];
            uint returned;
            if (!DeviceIoControl(handle, MapBar0, IntPtr.Zero, 0, response, (uint)response.Length,
                out returned, IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "BAR0 mapping failed");
            if (returned < 8 || returned > response.Length || BitConverter.ToInt64(response, 0) == 0)
                throw new InvalidOperationException("Invalid BAR0 pointer response");
            bar = new IntPtr(BitConverter.ToInt64(response, 0));
        }
        catch
        {
            handle.Dispose();
            throw;
        }
    }

    private static Transfer Record(string op, int word, ulong value, int attempts)
    {
        return new Transfer {
            Utc = DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture), Operation = op,
            Word = word, ValueHex = String.Format(CultureInfo.InvariantCulture, "0x{0:x16}", value),
            PollAttempts = attempts,
        };
    }

    private ulong Read(int index)
    {
        Thread.MemoryBarrier();
        ulong value = unchecked((ulong)Marshal.ReadInt64(IntPtr.Add(bar, Base + 8 * index)));
        Thread.MemoryBarrier();
        return value;
    }

    private ulong Read(int index, List<object> log)
    {
        ulong value = Read(index);
        log.Add(Record("read", index, value, 1));
        return value;
    }

    private ulong Write(int index, ulong value)
    {
        Thread.MemoryBarrier();
        Marshal.WriteInt64(IntPtr.Add(bar, Base + 8 * index), unchecked((long)value));
        Thread.MemoryBarrier();
        return value;
    }

    private void Write(int index, ulong value, List<object> log)
    {
        log.Add(Record("write", index, Write(index, value), 0));
    }

    public string VerifyIdentity()
    {
        ulong magic = Read(0);
        ulong identity = Read(1);
        IdentityObservations.Add(Record("read", 0, magic, 1));
        IdentityObservations.Add(Record("read", 1, identity, 1));
        if (magic != Magic || identity != Identity)
            throw new InvalidOperationException("Rivet-H1 register MAGIC/ID/version mismatch");
        return String.Format(CultureInfo.InvariantCulture, "0x{0:x16}", magic);
    }

    private int Poll(int index, ulong expected, VectorDeadline deadline, List<object> log, int beat = -1)
    {
        int attempts = 0;
        ulong observed = 0;
        while (true)
        {
            deadline.Check("poll", index, observed, beat);
            attempts = checked(attempts + 1);
            observed = Read(index);
            if (observed == expected)
            {
                deadline.Check("poll acknowledgement", index, observed, beat);
                if (index != StreamRegister)
                    log.Add(Record("read", index, observed, attempts));
                return attempts;
            }
            if (index == 2 && (observed & 4) != 0)
                throw new InvalidOperationException("FPGA reported error " + Read(0xB, log));
            Thread.SpinWait(40);
        }
    }

    private static byte[] ParseHex(string hex)
    {
        if (hex == null || hex.Length % 2 != 0 || hex.Length > 2 * MaxPayloadBytes)
            throw new ArgumentException("Invalid hex payload size");
        byte[] bytes = new byte[hex.Length / 2];
        for (int i = 0; i < bytes.Length; i++)
            bytes[i] = Byte.Parse(hex.Substring(2*i, 2), NumberStyles.AllowHexSpecifier,
                                  CultureInfo.InvariantCulture);
        return bytes;
    }

    public Observation Execute(string vector, string payloadHex)
    {
        byte[] payload = ParseHex(payloadHex);
        var log = new List<object>();
        var stream = new StreamCapture(log);
        int beats = (payload.Length + 3) / 4;
        var deadline = new VectorDeadline(vector, beats);
        if ((Read(2, log) & 1) != 0)
            throw new InvalidOperationException("Unexpected busy role");
        Write(3, 4, log);
        Poll(2, 0, deadline, log);
        deadline.Progress();
        Write(4, (ulong)payload.Length, log);
        Write(8, 3, log);
        Write(3, 1, log);
        for (int i = 0; i < payload.Length; i += 4)
        {
            uint word = 0;
            for (int j = 0; j < 4 && i+j < payload.Length; j++)
                word |= (uint)payload[i+j] << (24 - 8*j);
            int polls = Poll(StreamRegister, 1, deadline, log, i / 4);
            uint written = checked((uint)Write(StreamRegister, word));
            deadline.Check("stream write", StreamRegister, written, i / 4);
            deadline.Progress();
            stream.Add(written, polls);
        }
        stream.Finish(beats);
        Poll(2, 2, deadline, log);
        ulong cycles = Read(0xA, log);
        if (cycles == 0 || Read(9, log) != (ulong)payload.Length ||
            Read(0xB, log) != 0 || Read(0xC, log) != 0 || Read(0xD, log) != 0 || Read(0xE, log) != 0)
            throw new InvalidOperationException("Mode-3 completion telemetry mismatch");
        var output = new StringBuilder(64);
        for (int i = 0; i < 4; i++)
            output.Append(Read(0x10+i, log).ToString("x16", CultureInfo.InvariantCulture));
        deadline.Check("digest readback");
        long nanoseconds = (long)(deadline.Clock.ElapsedTicks * (1000000000.0 / Stopwatch.Frequency));
        string actual = output.ToString();
        using (SHA256 sha = SHA256.Create())
        {
            string expected = BitConverter.ToString(sha.ComputeHash(payload)).Replace("-", "").ToLowerInvariant();
            if (!String.Equals(actual, expected, StringComparison.Ordinal))
                throw new InvalidOperationException("Digest mismatch " + vector + ": " + actual + " != " + expected);
        }
        return new Observation {
            id = vector, cycles = cycles, mmio_wall_ns = nanoseconds, transactions = log, output_hex = actual,
        };
    }

    public static Observation MeasureCapture(string vector, int payloadBytes)
    {
        if (payloadBytes < 0 || payloadBytes > MaxPayloadBytes)
            throw new ArgumentOutOfRangeException("payloadBytes");
        var log = new List<object>();
        for (int i = 0; i < 6; i++)
            log.Add(Record("write", StreamRegister, UInt64.MaxValue, Int32.MaxValue));
        var stream = new StreamCapture(log);
        int beats = (payloadBytes + 3) / 4;
        for (int i = 0; i < beats; i++)
            stream.Add(0x12345678U ^ (uint)i, Int32.MaxValue);
        stream.Finish(beats);
        if (beats > 0)
        {
            var first = (StreamTransfer)log[6];
            byte[] decoded = Convert.FromBase64String(first.DataBase64);
            if (BitConverter.ToString(decoded, 0, 8) != "12-34-56-78-7F-FF-FF-FF")
                throw new InvalidOperationException("Packed stream ABI endian witness mismatch");
        }
        for (int i = 0; i < 11; i++)
            log.Add(Record("write", StreamRegister, UInt64.MaxValue, Int32.MaxValue));
        return new Observation {
            id = vector, cycles = UInt64.MaxValue, mmio_wall_ns = Int64.MaxValue,
            transactions = log, output_hex = new string('b', 64),
        };
    }

    public void Dispose()
    {
        handle.Dispose();
    }
}
