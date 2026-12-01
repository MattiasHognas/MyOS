// A .NET program for the "persist" scenario and its crash replay
// (tools/crash-replay --myfs): it saves the way .NET programs save, and
// what it may count on after a crash is checked in every state of the
// disk its writes went through (tests/kernel/myfs_persist.zig, which has
// the same bytes and the promises).
//
//   dotnet-persist write <directory>   the first boot
//   dotnet-persist read <directory>    the second: exits with 0, or the
//                                      number of the first thing wrong
//
// What it does, in <directory>:
//
// - settings.json saved three times: the new contents written to
//   settings.json.tmp and synced (FileStream.Flush(true)), then moved
//   over the old file: File.Move the first time (nothing there yet),
//   File.Move with overwrite the second, File.Replace with a backup
//   (settings.bak) the third.
// - log.txt appended to, a line at a time, each synced with Flush(true).
//   .NET has no call that syncs a directory, so a rename is known to be on
//   the disk only once something after it was synced: the log's line
//   after each save is that. The mark for a save is printed then.
// - cache.bin written and closed without a sync.
//
// After each sync returns it prints "MYOS_MYFS_REC S <mark>", as the
// kernel's own program does, so the replay knows from where on a promise
// holds.
using System;
using System.IO;

static class Persist
{
    const int Versions = 3;
    const int LogLines = 4;
    const int LineLength = 32;
    const int CacheLength = 20000;

    // The same in tests/kernel/myfs_persist.zig (`netByte`, `netStateLen`).
    static int StateLength(int version) => 5000 + 1000 * version;

    static byte ByteAt(int seed, int i) => (byte)((i * 31 + seed * 7) % 251 + 1);

    static byte[] Pattern(int seed, int length)
    {
        var bytes = new byte[length];
        for (int i = 0; i < length; i++) bytes[i] = ByteAt(seed, i);
        return bytes;
    }

    // Line `k` (from 1) of the log: 31 letters and a newline.
    static byte[] Line(int k)
    {
        var bytes = new byte[LineLength];
        for (int j = 0; j < LineLength - 1; j++) bytes[j] = (byte)('a' + (k + j) % 26);
        bytes[LineLength - 1] = (byte)'\n';
        return bytes;
    }

    static void Mark(string name)
    {
        Console.Out.Write($"MYOS_MYFS_REC S {name}\n");
        Console.Out.Flush();
    }

    static void AppendLine(string log, int k)
    {
        using var stream = new FileStream(log, FileMode.Append, FileAccess.Write);
        stream.Write(Line(k));
        stream.Flush(true);
    }

    static int Write(string dir)
    {
        Directory.CreateDirectory(dir);
        string settings = Path.Combine(dir, "settings.json");
        string tmp = settings + ".tmp";
        string backup = Path.Combine(dir, "settings.bak");
        string log = Path.Combine(dir, "log.txt");
        for (int version = 1; version <= Versions; version++)
        {
            using (var stream = new FileStream(tmp, FileMode.Create, FileAccess.Write))
            {
                stream.Write(Pattern(version, StateLength(version)));
                stream.Flush(true);
            }
            if (version == 1) File.Move(tmp, settings);
            else if (version == 2) File.Move(tmp, settings, overwrite: true);
            else File.Replace(tmp, settings, backup);
            AppendLine(log, version);
            Mark($"nlog{version}");
            Mark($"nstate{version}");
        }
        AppendLine(log, LogLines);
        Mark($"nlog{LogLines}");
        File.WriteAllBytes(Path.Combine(dir, "cache.bin"), Pattern(9, CacheLength));
        return 0;
    }

    static bool Same(byte[] data, int seed, int length)
    {
        if (data.Length != length) return false;
        for (int i = 0; i < length; i++) if (data[i] != ByteAt(seed, i)) return false;
        return true;
    }

    // The second boot: everything synced is there, whole.
    static int Read(string dir)
    {
        string settings = Path.Combine(dir, "settings.json");
        if (!File.Exists(settings)) return 1;
        if (!Same(File.ReadAllBytes(settings), Versions, StateLength(Versions))) return 2;
        string backup = Path.Combine(dir, "settings.bak");
        if (!File.Exists(backup)) return 3;
        if (!Same(File.ReadAllBytes(backup), Versions - 1, StateLength(Versions - 1))) return 4;
        byte[] log = File.ReadAllBytes(Path.Combine(dir, "log.txt"));
        if (log.Length != LogLines * LineLength) return 5;
        for (int k = 1; k <= LogLines; k++)
        {
            byte[] line = Line(k);
            for (int j = 0; j < LineLength; j++) if (log[(k - 1) * LineLength + j] != line[j]) return 6;
        }
        // Never synced: not there, or as far as it got.
        string cache = Path.Combine(dir, "cache.bin");
        if (File.Exists(cache))
        {
            byte[] data = File.ReadAllBytes(cache);
            if (data.Length > CacheLength) return 7;
            for (int i = 0; i < data.Length; i++) if (data[i] != ByteAt(9, i)) return 8;
        }
        if (File.Exists(settings + ".tmp")) return 9;
        return 0;
    }

    static int Main(string[] args)
    {
        if (args.Length != 2) return 100;
        try
        {
            if (args[0] == "write") return Write(args[1]);
            if (args[0] == "read") return Read(args[1]);
            return 100;
        }
        catch (Exception e)
        {
            Console.Out.Write($"dotnet-persist: {e.GetType().Name}: {e.Message}\n");
            return 101;
        }
    }
}
