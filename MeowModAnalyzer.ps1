[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::InputEncoding  = [System.Text.Encoding]::UTF8
$OutputEncoding           = [System.Text.Encoding]::UTF8
chcp 65001 | Out-Null
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
Clear-Host

if (-not ('ConsoleMode' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class ConsoleMode
{
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll")]
    private static extern bool GetConsoleMode(IntPtr h, out uint m);
    [DllImport("kernel32.dll")]
    private static extern bool SetConsoleMode(IntPtr h, uint m);

    public static uint Get()
    {
        uint m;
        return GetConsoleMode(GetStdHandle(-10), out m) ? m : 0;
    }
    public static void Set(uint m)
    {
        if (m != 0) SetConsoleMode(GetStdHandle(-10), m);
    }
    public static void DisableQuickEdit()
    {
        uint m = Get();
        if (m == 0) return;
        m &= ~0x0040u;
        m &= ~0x0020u;
        m |= 0x0080u;
        Set(m);
    }
}
"@
}
$script:OrigConsoleMode = [ConsoleMode]::Get()
try { [ConsoleMode]::DisableQuickEdit() } catch { }

$EngineSource = @'
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Text;
using System.Text.RegularExpressions;

// ──────────────────────────── ZipTree ────────────────────────────
// Opens a jar and every archive nested inside it (any name, any depth <= maxDepth), detected by name or by magic bytes.
public class ZipTree : IDisposable
{
    public const int KDir = 0, KClass = 1, KText = 2, KOther = 3, KArchive = 4;
    public List<string> Paths = new List<string>();
    public List<int> Kinds = new List<int>();
    public List<long> Sizes = new List<long>();
    public List<int> Depths = new List<int>();
    public List<string> ReadErrorNames = new List<string>();
    public List<string> Oversized = new List<string>();
    public List<string> NestedFailed = new List<string>();
    public List<string> NestedNames = new List<string>();
    public List<string> DuplicateNames = new List<string>();
    public int RootEntryCount;
    public int StoredHeaders;
    public int ReadErrors;
    public bool BudgetExceeded;
    public long MaxEntry = 64L * 1024 * 1024;
    public long Budget = 1500L * 1024 * 1024;

    private List<ZipArchiveEntry> entries = new List<ZipArchiveEntry>();
    private List<IDisposable> keep = new List<IDisposable>();
    private long used;

    private static readonly Regex TextExt = new Regex(@"\.(json|mf|sf|txt|properties|toml|cfg|conf|ya?ml|xml|js|mcmeta|lang|csv|ini|bat|cmd|ps1|vbs|sh|md|html?|mixins\.json)$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

    public int Count { get { return Paths.Count; } }

    public static ZipTree Open(string path, long maxEntry, int maxDepth, long budget)
    {
        ZipTree t = new ZipTree();
        if (maxEntry > 0) t.MaxEntry = maxEntry;
        if (budget > 0) t.Budget = budget;
        ZipArchive z = ZipFile.OpenRead(path);          // throws when .NET cannot open the file: the caller reports SCAN FAILED
        t.keep.Add(z);
        t.RootEntryCount = z.Entries.Count;
        Dictionary<string, bool> seen = new Dictionary<string, bool>(StringComparer.Ordinal);
        foreach (ZipArchiveEntry e in z.Entries)
        {
            if (seen.ContainsKey(e.FullName)) t.DuplicateNames.Add(e.FullName); else seen[e.FullName] = true;
        }
        t.AddArchive(z, "", 0, maxDepth);
        return t;
    }

    private void AddArchive(ZipArchive z, string prefix, int depth, int maxDepth)
    {
        foreach (ZipArchiveEntry e in z.Entries)
        {
            string full = e.FullName;
            string path = prefix + full;
            if (full.EndsWith("/") || full.EndsWith("\\"))
            {
                Add(path, KDir, 0, depth, e);
                continue;
            }
            long len = 0;
            try { len = e.Length; } catch (Exception) { len = 0; }
            int kind = KOther;
            bool isClassExt = full.EndsWith(".class", StringComparison.OrdinalIgnoreCase);
            if (isClassExt) kind = KClass; else if (TextExt.IsMatch(full)) kind = KText;

            bool nested = full.EndsWith(".jar", StringComparison.OrdinalIgnoreCase) || full.EndsWith(".zip", StringComparison.OrdinalIgnoreCase);
            if (!isClassExt && len >= 4 && len <= MaxEntry)
            {
                // magic probe: a class or an archive hidden behind any extension (.png, .dat, no extension ...)
                try
                {
                    using (Stream s = e.Open())
                    {
                        byte[] h = new byte[4];
                        int n = 0;
                        while (n < 4) { int r = s.Read(h, n, 4 - n); if (r <= 0) break; n += r; }
                        if (n == 4)
                        {
                            if (h[0] == 0xCA && h[1] == 0xFE && h[2] == 0xBA && h[3] == 0xBE) kind = KClass;
                            else if (h[0] == 0x50 && h[1] == 0x4B && h[2] == 0x03 && h[3] == 0x04) nested = true;
                        }
                    }
                }
                catch (Exception) { ReadErrors++; ReadErrorNames.Add(path); }
            }
            if (len > MaxEntry) { Oversized.Add(path); Add(path, kind, len, depth, e); continue; }

            if (nested && depth < maxDepth)
            {
                if (used + len > Budget) { BudgetExceeded = true; Add(path, kind, len, depth, e); continue; }
                try
                {
                    MemoryStream ms = new MemoryStream();
                    using (Stream s = e.Open()) { s.CopyTo(ms); }
                    ms.Position = 0;
                    used += ms.Length;
                    ZipArchive inner = new ZipArchive(ms, ZipArchiveMode.Read);
                    keep.Add(inner); keep.Add(ms);
                    NestedNames.Add(path);
                    long clen = 0;
                    try { clen = e.CompressedLength; } catch (Exception) { clen = -1; }
                    if (clen == len) StoredHeaders += inner.Entries.Count;
                    Add(path, KArchive, len, depth, e);
                    AddArchive(inner, path + "!/", depth + 1, maxDepth);
                    continue;
                }
                catch (Exception) { NestedFailed.Add(path); }
            }
            else if (nested) { NestedFailed.Add(path + " (nesting deeper than " + maxDepth + ")"); }
            Add(path, kind, len, depth, e);
        }
    }

    private void Add(string path, int kind, long size, int depth, ZipArchiveEntry e)
    {
        Paths.Add(path); Kinds.Add(kind); Sizes.Add(size); Depths.Add(depth); entries.Add(e);
    }

    public string AllPaths() { return string.Join("\n", Paths.ToArray()); }

    // Returns null (and counts a read error) when the entry cannot be read or is larger than maxBytes.
    public byte[] Read(int i, long maxBytes)
    {
        try
        {
            ZipArchiveEntry e = entries[i];
            long len = e.Length;
            if (len > maxBytes) return null;
            using (Stream s = e.Open())
            {
                MemoryStream ms = new MemoryStream((int)Math.Min(len, 1L << 20));
                byte[] buf = new byte[81920];
                int r;
                long total = 0;
                while ((r = s.Read(buf, 0, buf.Length)) > 0)
                {
                    total += r;
                    if (total > maxBytes) return null;
                    ms.Write(buf, 0, r);
                }
                return ms.ToArray();
            }
        }
        catch (Exception)
        {
            ReadErrors++; ReadErrorNames.Add(Paths[i]);
            return null;
        }
    }

    public int IndexOf(string exactPath)
    {
        for (int i = 0; i < Paths.Count; i++) if (Paths[i] == exactPath) return i;
        return -1;
    }

    public void Dispose()
    {
        for (int i = keep.Count - 1; i >= 0; i--) { try { keep[i].Dispose(); } catch (Exception) { } }
        keep.Clear();
    }

    // Number of "PK\3\4" local headers physically present in the file: more than the central directory lists = hidden entries.
    public static int CountLocalHeaders(string path)
    {
        int count = 0;
        byte[] buf = new byte[1 << 20];
        using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
        {
            int carry = 0;
            int r;
            while ((r = fs.Read(buf, carry, buf.Length - carry)) > 0)
            {
                int end = carry + r;
                for (int i = 0; i + 3 < end; i++)
                    if (buf[i] == 0x50 && buf[i + 1] == 0x4B && buf[i + 2] == 3 && buf[i + 3] == 4) count++;
                carry = Math.Min(3, end);
                for (int k = 0; k < carry; k++) buf[k] = buf[end - carry + k];
            }
        }
        return count;
    }
}

// ──────────────────────────── ClassFile ────────────────────────────
public static class ClassFile
{
    // Constant-pool UTF-8 strings (modified UTF-8 decoded); null when the bytes are not a well-formed class file.
    public static List<string> Utf8(byte[] b)
    {
        if (b == null || b.Length < 10) return null;
        if (b[0] != 0xCA || b[1] != 0xFE || b[2] != 0xBA || b[3] != 0xBE) return null;
        int count = (b[8] << 8) | b[9];
        List<string> res = new List<string>();
        int p = 10;
        for (int i = 1; i < count; i++)
        {
            if (p >= b.Length) return res;
            int tag = b[p++];
            switch (tag)
            {
                case 1:
                    if (p + 2 > b.Length) return res;
                    int len = (b[p] << 8) | b[p + 1];
                    p += 2;
                    if (p + len > b.Length) return res;
                    res.Add(Mutf8(b, p, len));
                    p += len;
                    break;
                case 3: case 4: case 9: case 10: case 11: case 12: case 17: case 18: p += 4; break;
                case 5: case 6: p += 8; i++; break;
                case 7: case 8: case 16: case 19: case 20: p += 2; break;
                case 15: p += 3; break;
                default: return res;      // unknown tag: keep what we have
            }
        }
        return res;
    }

    public static string Strings(byte[] b)
    {
        List<string> l = Utf8(b);
        if (l == null) return null;
        return string.Join("\n", l.ToArray());
    }

    public static string Mutf8(byte[] b, int off, int len)
    {
        StringBuilder sb = new StringBuilder(len);
        int end = off + len;
        int i = off;
        while (i < end)
        {
            int c = b[i];
            if (c < 0x80) { sb.Append((char)c); i++; }
            else if ((c & 0xE0) == 0xC0 && i + 1 < end) { sb.Append((char)(((c & 0x1F) << 6) | (b[i + 1] & 0x3F))); i += 2; }
            else if ((c & 0xF0) == 0xE0 && i + 2 < end) { sb.Append((char)(((c & 0x0F) << 12) | ((b[i + 1] & 0x3F) << 6) | (b[i + 2] & 0x3F))); i += 3; }
            else { sb.Append('\u0001'); i++; }
        }
        return sb.ToString();
    }
}

// ──────────────────────────── TextFold ────────────────────────────
// Folds look-alike text to plain ASCII: fullwidth / math / circled letters (NFKD), accents, zero-width and bidi characters, Cyrillic/Greek homoglyphs.
public static class TextFold
{
    private static readonly Dictionary<char, char> Conf = Build();

    private static Dictionary<char, char> Build()
    {
        Dictionary<char, char> d = new Dictionary<char, char>();
        string pairs =
            "0430a 0435e 043Eo 0440p 0441c 0445x 0443y 0456i 0458j 0455s 0501d 051Bq 051Dw 04BBh 04CFl 0261g 0131i " +
            "0410A 0412B 0415E 041AK 041CM 041DH 041EO 0420P 0421C 0422T 0425X 0406I 0408J 0405S 0423Y " +
            "0391A 0392B 0395E 0396Z 0397H 0399I 039AK 039CM 039DN 039FO 03A1P 03A4T 03A5Y 03A7X 03BFo 03BDv 03B9i 03B1a 03C1p 03C5u";
        foreach (string p in pairs.Split(' '))
        {
            if (p.Length != 5) continue;
            d[(char)Convert.ToInt32(p.Substring(0, 4), 16)] = p[4];
        }
        return d;
    }

    private static bool Invisible(char c)
    {
        return c == 0x00AD || c == 0x034F || c == 0x061C || c == 0x115F || c == 0x1160 || c == 0x17B4 || c == 0x17B5
            || (c >= 0x180B && c <= 0x180E) || (c >= 0x200B && c <= 0x200F) || (c >= 0x202A && c <= 0x202E)
            || (c >= 0x2060 && c <= 0x206F) || c == 0x3164 || (c >= 0xFE00 && c <= 0xFE0F) || c == 0xFEFF || c == 0xFFA0
            || (c >= 0xFFF9 && c <= 0xFFFB);
    }

    private static string FixSurrogates(string s)
    {
        bool bad = false;
        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            if (char.IsHighSurrogate(c)) { if (i + 1 < s.Length && char.IsLowSurrogate(s[i + 1])) i++; else { bad = true; break; } }
            else if (char.IsLowSurrogate(c)) { bad = true; break; }
        }
        if (!bad) return s;
        StringBuilder sb = new StringBuilder(s.Length);
        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            if (char.IsHighSurrogate(c) && i + 1 < s.Length && char.IsLowSurrogate(s[i + 1])) { sb.Append(c); sb.Append(s[i + 1]); i++; }
            else if (char.IsSurrogate(c)) sb.Append('\u0001');
            else sb.Append(c);
        }
        return sb.ToString();
    }

    public static string Fold(string s)
    {
        if (string.IsNullOrEmpty(s)) return s;
        bool plain = true;
        for (int q = 0; q < s.Length; q++)
        {
            char pc = s[q];
            if (pc > 0x7E || (pc < 0x20 && pc != '\n' && pc != '\r' && pc != '\t') || pc == 0x7F) { plain = false; break; }
        }
        if (plain) return s;
        s = FixSurrogates(s);
        string n;
        try { n = s.Normalize(NormalizationForm.FormKD); } catch (ArgumentException) { n = s; }
        StringBuilder sb = new StringBuilder(n.Length);
        for (int i = 0; i < n.Length; i++)
        {
            char c = n[i];
            if (c < 0x80)
            {
                if (c < 0x20 && c != '\n' && c != '\r' && c != '\t') continue;   // control characters glued into a name
                if (c == 0x7F) continue;
                sb.Append(c);
                continue;
            }
            if (Invisible(c)) continue;
            if (c == '\uDB40' && i + 1 < n.Length) { i++; continue; }            // tag characters (U+E00xx)
            UnicodeCategory cat = char.GetUnicodeCategory(c);
            if (cat == UnicodeCategory.NonSpacingMark || cat == UnicodeCategory.EnclosingMark) continue;
            char m;
            if (Conf.TryGetValue(c, out m)) sb.Append(m); else sb.Append(c);
        }
        return sb.ToString();
    }

    public static string FoldLower(string s) { string f = Fold(s); return f == null ? null : f.ToLowerInvariant(); }
}

public static class FoldMatch
{
    public static void FindAll(string foldedLower, string[] needles, string[] originals, ICollection<string> found)
    {
        if (string.IsNullOrEmpty(foldedLower)) return;
        for (int i = 0; i < needles.Length; i++)
            if (foldedLower.IndexOf(needles[i], StringComparison.Ordinal) >= 0) found.Add(originals[i]);
    }
}

// ──────────────────────────── ModScan ────────────────────────────
public class ModScanResult
{
    public List<string> Patterns = new List<string>();
    public List<string> Strings = new List<string>();
    public List<string> Fullwidth = new List<string>();
}

public static class ModScan
{
    public static ModScanResult Run(ZipTree t, Regex pattern, string[] ascii, string[] wide, string[] foldNeedles, string[] foldOriginals, Regex fullwidth, Regex patternCI)
    {
        Dictionary<string, bool> pats = new Dictionary<string, bool>(StringComparer.Ordinal);
        Dictionary<string, bool> strs = new Dictionary<string, bool>(StringComparer.Ordinal);
        Dictionary<string, bool> fws = new Dictionary<string, bool>(StringComparer.Ordinal);
        List<string> tmp = new List<string>();

        // entry names (also folded, so a homoglyph in a package name does not hide it)
        string all = t.AllPaths();
        foreach (Match m in pattern.Matches(all)) pats[m.Value] = true;
        string foldedNames = TextFold.Fold(all);
        if (foldedNames != all) foreach (Match m in pattern.Matches(foldedNames)) pats[m.Value] = true;
        if (patternCI != null) foreach (Match m in patternCI.Matches(foldedNames)) pats[m.Value] = true;

        for (int i = 0; i < t.Count; i++)
        {
            int k = t.Kinds[i];
            if (k == ZipTree.KDir || k == ZipTree.KArchive) continue;
            if (k == ZipTree.KOther && t.Sizes[i] > 2L * 1024 * 1024) continue;    // big opaque blobs (textures, sounds ...)
            byte[] b = t.Read(i, t.MaxEntry);
            if (b == null) continue;

            string asc = Encoding.ASCII.GetString(b);
            foreach (Match m in pattern.Matches(asc)) pats[m.Value] = true;
            for (int a = 0; a < ascii.Length; a++)
                if (asc.IndexOf(ascii[a], StringComparison.Ordinal) >= 0) strs[ascii[a]] = true;

            string utf8 = null;
            if (Encoding.UTF8.GetCharCount(b) != b.Length)
            {
                utf8 = Encoding.UTF8.GetString(b);
                for (int w = 0; w < wide.Length; w++)
                    if (utf8.IndexOf(wide[w], StringComparison.Ordinal) >= 0) strs[wide[w]] = true;
                foreach (Match m in fullwidth.Matches(utf8)) fws[m.Value] = true;
            }

            string cp = null;
            if (k == ZipTree.KClass) cp = ClassFile.Strings(b);
            if (cp == null) cp = utf8 != null ? utf8 : Encoding.UTF8.GetString(b);
            if (cp.Length == 0) continue;
            string fc = TextFold.Fold(cp);
            foreach (Match m in pattern.Matches(fc)) pats[m.Value] = true;
            if (patternCI != null) foreach (Match m in patternCI.Matches(fc)) pats[m.Value] = true;
            tmp.Clear();
            FoldMatch.FindAll(fc, foldNeedles, foldOriginals, tmp);
            foreach (string s in tmp) strs[s] = true;
            if (fc != cp) foreach (Match m in fullwidth.Matches(cp)) fws[m.Value] = true;
        }
        ModScanResult r = new ModScanResult();
        r.Patterns.AddRange(pats.Keys);
        r.Strings.AddRange(strs.Keys);
        r.Fullwidth.AddRange(fws.Keys);
        return r;
    }
}

// ──────────────────────────── JarAnalysis ────────────────────────────
public class JarStats
{
    public int TotalClass, Numeric, Unicode, Fullwidth, Japanese, SingleLetter, TwoLetter, Gibberish, NoVowel, Confusion, SingleCharPkg, ObfClasses;
    public int FwStrings;
    public List<string> FwExamples = new List<string>();
    public List<string> Obfuscators = new List<string>();
    public int Behaviors;                      // bit field, see JarAnalysis.B*
    public List<string> BehaviorNotes = new List<string>();
    public List<string> Executables = new List<string>();
    public List<string> ModIds = new List<string>();
    public List<string> JdkSquat = new List<string>();
    public int OuterClasses;                   // classes that are not inside a nested archive
    public int Malformed;                      // class files whose constant pool cannot be parsed
    public List<string> UndeclaredNested = new List<string>();
    public List<string> DeclaredNested = new List<string>();
}

public static class JarAnalysis
{
    public const int BExec = 1, BProcess = 2, BDownload = 4, BExfil = 8, BWebhook = 16, BShell = 32, BDefine = 64, BAttach = 128;

    private static readonly Regex Single = new Regex(@"^[a-zA-Z]$", RegexOptions.CultureInvariant);
    private static readonly Regex Two = new Regex(@"^[a-zA-Z]{2}$", RegexOptions.CultureInvariant);
    private static readonly Regex Alpha = new Regex(@"^[a-zA-Z]+$", RegexOptions.CultureInvariant);
    private static readonly Regex Digits = new Regex(@"^[0-9]+$", RegexOptions.CultureInvariant);
    private static readonly Regex Conf = new Regex(@"^[Il1O0]+$|^_+$", RegexOptions.CultureInvariant);
    private static readonly Regex Cluster = new Regex(@"[bcdfghjklmnpqrstvwxyzBCDFGHJKLMNPQRSTVWXYZ]{3,}", RegexOptions.CultureInvariant);
    private static readonly Regex Fw = new Regex("[\uFF21-\uFF3A\uFF41-\uFF5A\uFF10-\uFF19]", RegexOptions.CultureInvariant);
    private static readonly Regex FwRun = new Regex("[\uFF21-\uFF3A\uFF41-\uFF5A\uFF10-\uFF19]{2,}", RegexOptions.CultureInvariant);
    private static readonly Regex Jp = new Regex("[\u3040-\u309F\u30A0-\u30FF]", RegexOptions.CultureInvariant);
    private static readonly Regex ExeExt = new Regex(@"\.(exe|bat|cmd|ps1|vbs|vbe|scr|msi|hta|lnk|com|pif|jse|wsf)$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Regex ModIdJson = new Regex("\"id\"\\s*:\\s*\"([^\"]+)\"", RegexOptions.CultureInvariant);
    private static readonly Regex ModIdToml = new Regex("modId\\s*=\\s*\"([^\"]+)\"", RegexOptions.CultureInvariant);
    private static readonly Regex ModIdMcmod = new Regex("\"modid\"\\s*:\\s*\"([^\"]+)\"", RegexOptions.CultureInvariant);

    private static readonly string[] Shell = new string[] { "cmd.exe", "powershell", "-encodedcommand", "mshta", "certutil", "bitsadmin", "regsvr32", "wscript.shell", "cscript", "rundll32", "invoke-webrequest", "downloadstring", "downloadfile", "start-process", "/bin/sh", "bash -c" };
    private static readonly string[] Hooks = new string[] { "discord.com/api/webhooks", "discordapp.com/api/webhooks", "api.telegram.org/bot", "hooks.slack.com/services" };
    private static readonly string[] RealSun = new string[] { "com/sun/jna", "com/sun/mail", "com/sun/jdi", "com/sun/istack", "com/sun/xml", "com/sun/activation", "com/sun/crypto", "com/sun/org", "com/sun/net", "com/sun/management", "com/sun/security", "com/sun/jndi", "com/sun/tools", "com/sun/nio", "com/sun/image", "com/sun/media", "com/sun/awt", "com/sun/swing", "com/sun/accessibility", "com/sun/beans", "com/sun/java", "com/sun/rowset", "com/sun/script", "com/sun/naming", "com/sun/jarsigner", "com/sun/glass", "com/sun/javafx", "com/sun/prism", "com/sun/scenario", "com/sun/openpisces", "com/sun/marlin", "com/sun/pisces", "com/sun/webkit", "com/sun/jmx", "com/sun/imageio", "com/sun/corba", "com/sun/codemodel", "com/sun/jna" };

    // obfuscator signatures: name -> needles
    public static string[] ObfNames = new string[] { "Skidfuscator", "Paramorphism", "Radon", "Caesium", "Bozar", "Branchlock", "Binscure", "SuperBlaubeere", "Qprotect", "Zelix", "Stringer", "JNIC", "Scuti", "Smoke" };
    public static string[][] ObfNeedles = new string[][] {
        new string[] { "dev/skidfuscator", "Skidfuscator", "skidfuscator.dev" },
        new string[] { "Paramorphism", "paramorphism-", "dev/paramorphism" },
        new string[] { "ItzSomebody/Radon", "me/itzsomebody/radon", "Radon Obfuscator" },
        new string[] { "sim0n/Caesium", "Caesium Obfuscator", "dev/sim0n/caesium" },
        new string[] { "vimasig/Bozar", "Bozar Obfuscator", "com/bozar" },
        new string[] { "Branchlock", "branchlock.dev" },
        new string[] { "Binscure", "com/binscure" },
        new string[] { "superblaubeere", "superblaubeere27" },
        new string[] { "Qprotect", "QProtect", "mdma.dev/qprotect" },
        new string[] { "ZKMFLOW", "ZKM", "ZelixKlassMaster", "com/zelix" },
        new string[] { "StringerJavaObfuscator", "com/licel/stringer" },
        new string[] { "JNIC", "jnic.obf", "jnic-obfuscator" },
        new string[] { "ScutiObf", "scuti.obf" },
        new string[] { "SmokeObf", "smoke.obf" } };

    private static bool Has(Dictionary<string, bool> set, string s) { return set.ContainsKey(s); }

    private static string ClassLeaf(string path)
    {
        string p = path;
        int bang = p.LastIndexOf("!/", StringComparison.Ordinal);
        if (bang >= 0) p = p.Substring(bang + 2);
        return p;
    }

    public static JarStats Run(ZipTree t, long maxClassBytes)
    {
        JarStats s = new JarStats();
        Dictionary<string, bool> obfFound = new Dictionary<string, bool>(StringComparer.Ordinal);
        StringBuilder fwSample = new StringBuilder();
        Dictionary<string, bool> squat = new Dictionary<string, bool>(StringComparer.Ordinal);
        Dictionary<string, int> squatCount = new Dictionary<string, int>(StringComparer.Ordinal);
        Dictionary<string, bool> declared = new Dictionary<string, bool>(StringComparer.Ordinal);
        Dictionary<string, int> nestedClasses = new Dictionary<string, int>(StringComparer.Ordinal);

        for (int i = 0; i < t.Count; i++)
        {
            string path = t.Paths[i];
            int kind = t.Kinds[i];
            string inner = ClassLeaf(path);

            if (kind != ZipTree.KDir && ExeExt.IsMatch(inner)) s.Executables.Add(path);

            if (t.Depths[i] == 0)
            {
                if (inner == "fabric.mod.json" || inner == "quilt.mod.json" || inner == "META-INF/jarjar/metadata.json" || inner == "META-INF/mods.toml" || inner == "META-INF/neoforge.mods.toml")
                {
                    byte[] db = t.Read(i, 2L * 1024 * 1024);
                    if (db != null)
                        foreach (Match dm in Regex.Matches(Encoding.UTF8.GetString(db), "\"([^\"]+?\\.jar)\"", RegexOptions.IgnoreCase))
                            declared[dm.Groups[1].Value.Replace('\\', '/').TrimStart('/')] = true;
                }
                if (inner == "fabric.mod.json" || inner == "quilt.mod.json" || inner == "META-INF/mods.toml" || inner == "META-INF/neoforge.mods.toml" || inner == "mcmod.info")
                {
                    byte[] mb = t.Read(i, 2L * 1024 * 1024);
                    if (mb != null)
                    {
                        string txt = Encoding.UTF8.GetString(mb);
                        Regex rx = inner.EndsWith(".toml") ? ModIdToml : (inner == "mcmod.info" ? ModIdMcmod : ModIdJson);
                        Match mm = rx.Match(txt);
                        if (mm.Success) s.ModIds.Add(mm.Groups[1].Value);
                        if (inner == "quilt.mod.json")
                        {
                            Match q = Regex.Match(txt, "\"quilt_loader\"[\\s\\S]*?\"id\"\\s*:\\s*\"([^\"]+)\"");
                            if (q.Success) s.ModIds.Add(q.Groups[1].Value);
                        }
                    }
                }
            }

            if (kind != ZipTree.KClass) continue;
            s.TotalClass++;
            if (t.Depths[i] == 0) s.OuterClasses++;
            else
            {
                int nb = path.IndexOf("!/", StringComparison.Ordinal);
                if (nb > 0) { string np = path.Substring(0, nb); int nc; nestedClasses.TryGetValue(np, out nc); nestedClasses[np] = nc + 1; }
            }

            // ── class-name statistics ──
            string noExt = inner;
            if (noExt.EndsWith(".class", StringComparison.OrdinalIgnoreCase)) noExt = noExt.Substring(0, noExt.Length - 6);
            string[] segs = noExt.Split('/');
            string cn = segs[segs.Length - 1];
            if (Digits.IsMatch(cn)) s.Numeric++;
            bool nonAscii = false;
            for (int c = 0; c < cn.Length; c++) if (cn[c] > 0x7F) { nonAscii = true; break; }
            if (nonAscii) s.Unicode++;
            if (Fw.IsMatch(cn)) s.Fullwidth++;
            if (Jp.IsMatch(cn)) s.Japanese++;
            if (Single.IsMatch(cn)) s.SingleLetter++;
            if (Two.IsMatch(cn)) s.TwoLetter++;
            if (Conf.IsMatch(cn)) s.Confusion++;
            if (cn.Length >= 3 && cn.Length <= 8 && Alpha.IsMatch(cn))
            {
                int vowels = 0;
                for (int c = 0; c < cn.Length; c++) if ("aeiouAEIOU".IndexOf(cn[c]) >= 0) vowels++;
                if (vowels == 0) s.NoVowel++;
                if (Cluster.IsMatch(cn) && ((double)vowels / cn.Length) < 0.3) s.Gibberish++;
            }
            int run = 0, max = 0;
            for (int c = 0; c < segs.Length; c++)
            {
                if (segs[c].Length == 1) { run++; if (run > max) max = run; } else run = 0;
                if (c < segs.Length - 1 && segs[c].Length == 1) s.SingleCharPkg++;
            }
            if (max >= 3) s.ObfClasses++;
            if (inner.StartsWith("com/sun/", StringComparison.Ordinal) && segs.Length > 3)
            {
                bool real = false;
                for (int r = 0; r < RealSun.Length; r++) if (inner.StartsWith(RealSun[r] + "/", StringComparison.Ordinal)) { real = true; break; }
                if (!real)
                {
                    string key = string.Join(".", segs, 0, Math.Min(3, segs.Length - 1));
                    int cnt; squatCount.TryGetValue(key, out cnt); squatCount[key] = cnt + 1; squat[key] = true;
                }
            }

            // ── class content ──
            byte[] b = t.Read(i, maxClassBytes);
            if (b == null) continue;
            List<string> u = ClassFile.Utf8(b);
            if (u == null) { s.Malformed++; continue; }
            Dictionary<string, bool> set = new Dictionary<string, bool>(StringComparer.Ordinal);
            for (int x = 0; x < u.Count; x++) set[u[x]] = true;

            if (Has(set, "java/lang/Runtime") && Has(set, "getRuntime") && Has(set, "exec")) s.Behaviors |= BExec;
            if (Has(set, "java/lang/ProcessBuilder") && Has(set, "start")) s.Behaviors |= BProcess;
            bool httpLit = false;
            for (int x = 0; x < u.Count && !httpLit; x++) if (u[x].StartsWith("http://", StringComparison.Ordinal) || u[x].StartsWith("https://", StringComparison.Ordinal)) httpLit = true;
            bool net = (Has(set, "openConnection") && Has(set, "java/net/HttpURLConnection")) || (Has(set, "openStream") && httpLit) || Has(set, "java/net/http/HttpClient");
            bool write = Has(set, "java/io/FileOutputStream") || Has(set, "transferFrom") || (Has(set, "java/nio/file/Files") && (Has(set, "copy") || Has(set, "write") || Has(set, "newOutputStream") || Has(set, "writeString")));
            if (net && write) s.Behaviors |= BDownload;
            bool post = (Has(set, "openConnection") && Has(set, "setDoOutput") && Has(set, "getOutputStream")) || (Has(set, "java/net/http/HttpClient") && (Has(set, "POST") || Has(set, "ofString") || Has(set, "ofByteArray")));
            if (post && (Has(set, "getProperty") || Has(set, "getenv"))) s.Behaviors |= BExfil;
            if (Has(set, "defineClass") || Has(set, "defineHiddenClass")) s.Behaviors |= BDefine;
            if (Has(set, "com/sun/tools/attach/VirtualMachine") || Has(set, "sun/tools/attach/HotSpotVirtualMachine") || (Has(set, "loadAgent") && Has(set, "attach"))) s.Behaviors |= BAttach;

            for (int x = 0; x < u.Count; x++)
            {
                string str = u[x];
                if (str.Length < 8) continue;
                string low = str.ToLowerInvariant();
                for (int h = 0; h < Hooks.Length; h++)
                    if (low.IndexOf(Hooks[h], StringComparison.Ordinal) >= 0 && (s.Behaviors & BWebhook) == 0) { s.Behaviors |= BWebhook; s.BehaviorNotes.Add("webhook: " + Hooks[h]); }
                for (int h = 0; h < Shell.Length; h++)
                    if (low.IndexOf(Shell[h], StringComparison.Ordinal) >= 0 && (s.Behaviors & BShell) == 0) { s.Behaviors |= BShell; s.BehaviorNotes.Add("shell: " + Shell[h]); }
                if (fwSample.Length < 4000000)
                {
                    foreach (Match m in FwRun.Matches(str))
                    {
                        s.FwStrings++;
                        if (s.FwExamples.Count < 3 && !s.FwExamples.Contains(m.Value)) s.FwExamples.Add(m.Value);
                    }
                    fwSample.Append(str.Length);
                }
                for (int o = 0; o < ObfNames.Length; o++)
                {
                    if (obfFound.ContainsKey(ObfNames[o])) continue;
                    for (int n = 0; n < ObfNeedles[o].Length; n++)
                        if (str.IndexOf(ObfNeedles[o][n], StringComparison.Ordinal) >= 0) { obfFound[ObfNames[o]] = true; s.Obfuscators.Add(ObfNames[o] + " (matched: " + ObfNeedles[o][n] + ")"); break; }
                }
            }
        }
        for (int i = 0; i < t.Count; i++)
        {
            if (t.Kinds[i] != ZipTree.KArchive || t.Depths[i] != 0) continue;
            int cc; nestedClasses.TryGetValue(t.Paths[i], out cc);
            if (cc == 0) continue;
            if (declared.ContainsKey(t.Paths[i])) s.DeclaredNested.Add(t.Paths[i]); else s.UndeclaredNested.Add(t.Paths[i]);
        }
        foreach (KeyValuePair<string, int> kv in squatCount) if (kv.Value >= 3) s.JdkSquat.Add(kv.Value + " classes under " + kv.Key.Replace('/', '.'));
        return s;
    }
}

'@
if (-not ('ZipTree' -as [type])) {
    try {
        Add-Type -TypeDefinition $EngineSource -ReferencedAssemblies 'System.IO.Compression','System.IO.Compression.FileSystem' -ErrorAction Stop
    } catch {
        Write-Host "  Scan engine could not be compiled: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "  Refusing to run with a degraded scanner." -ForegroundColor Red
        Write-Host "Press any key to exit..." -ForegroundColor Gray
        $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
        exit 1
    }
}

$ModrinthMethodThreshold = 2000
# jars whose SHA-1 AND SHA-256 both match are treated as trusted (SHA-1 => SHA-256)
$WhitelistedJars = @{
    '096b185fa8c11ec9d3cd177c06a36de02acd5275' = '0b4ed33ee20440042c772ffb37f1a815c2cd7d0ec3e8287dd07209b170f48f42'
}
$AutoTrustDownloads     = 100000  # published mods (hash-matched) with >= this many downloads are whitelisted: no scan at all
$ScanTimeoutSec         = 900     # a scan batch that runs longer is aborted and reported as SCAN FAILED
$HandleSkipLibraries     = $true   # handle scan: don't deep-scan jars under libraries/runtime/jre/jdk

$currentFont = (Get-ItemProperty "HKCU:\Console" -ErrorAction SilentlyContinue).FaceName
if ($currentFont -notmatch "NSimSun|Gothic|Noto") {
    Write-Host "  Tip: To see all Unicode characters, set the terminal font to 'NSimSun'" -ForegroundColor DarkYellow
    Write-Host
}

if (-not ('ProcessHelper' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class ProcessHelper
{
    [DllImport("ntdll.dll")]
    private static extern int NtQueryInformationProcess(IntPtr ProcessHandle, int ProcessInformationClass, IntPtr ProcessInformation, int ProcessInformationLength, out int ReturnLength);
    [DllImport("ntdll.dll")]
    private static extern int RtlAdjustPrivilege(int Privilege, bool Enable, bool CurrentThread, out bool Previous);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ReadProcessMemory(IntPtr hProcess, IntPtr lpBaseAddress, IntPtr lpBuffer, IntPtr dwSize, out IntPtr lpNumberOfBytesRead);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(int dwDesiredAccess, bool bInheritHandle, int dwProcessId);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool IsWow64Process(IntPtr hProcess, out bool wow64Process);

    public static string Diag = "";
    public static void EnableDebug() { try { bool prev; RtlAdjustPrivilege(20, true, false, out prev); } catch { } }

    private static bool Read(IntPtr h, IntPtr addr, IntPtr buf, int size)
    {
        IntPtr br;
        return ReadProcessMemory(h, addr, buf, (IntPtr)size, out br);
    }
    private static string ReadStr(IntPtr h, IntPtr addr, bool is32)
    {
        int usSize = is32 ? 8 : 16;
        IntPtr us = Marshal.AllocHGlobal(16);
        try
        {
            if (!Read(h, addr, us, usSize)) { Diag += "read UNICODE_STRING failed (err " + Marshal.GetLastWin32Error() + "); "; return null; }
            int length = (ushort)Marshal.ReadInt16(us, 0);
            if (length <= 0 || length > 65534) { Diag += "PEB string length " + length + " = EMPTY; "; return null; }
            IntPtr bufPtr = is32 ? (IntPtr)(long)(uint)Marshal.ReadInt32(us, 4) : Marshal.ReadIntPtr(us, 8);
            if (bufPtr == IntPtr.Zero) { Diag += "PEB string pointer null = EMPTY; "; return null; }
            IntPtr sb = Marshal.AllocHGlobal(length);
            try
            {
                if (!Read(h, bufPtr, sb, length)) { Diag += "read string data failed (err " + Marshal.GetLastWin32Error() + "); "; return null; }
                return Marshal.PtrToStringUni(sb, length / 2);
            }
            finally { Marshal.FreeHGlobal(sb); }
        }
        finally { Marshal.FreeHGlobal(us); }
    }
    private static string ReadParam(int pid, bool cmdLine)
    {
        if (IntPtr.Size != 8) { Diag += "PowerShell host is 32-bit; "; return null; }
        IntPtr h = OpenProcess(0x0410, false, pid);
        if (h == IntPtr.Zero) h = OpenProcess(0x1010, false, pid);
        if (h == IntPtr.Zero) { Diag += "OpenProcess(read) failed (err " + Marshal.GetLastWin32Error() + "); "; return null; }
        IntPtr pbi = IntPtr.Zero; IntPtr pp = IntPtr.Zero;
        try
        {
            bool wow64;
            if (!IsWow64Process(h, out wow64)) { Diag += "IsWow64Process failed; "; return null; }
            pbi = Marshal.AllocHGlobal(48);
            pp = Marshal.AllocHGlobal(8);
            int ret;
            if (wow64)
            {
                int st = NtQueryInformationProcess(h, 26, pbi, 8, out ret);
                if (st != 0) { Diag += "wow64 PEB query 0x" + st.ToString("X8") + "; "; return null; }
                IntPtr peb32 = Marshal.ReadIntPtr(pbi, 0);
                if (peb32 == IntPtr.Zero) { Diag += "wow64 PEB null; "; return null; }
                if (!Read(h, (IntPtr)((long)peb32 + 0x10), pp, 4)) { Diag += "read PEB32 params failed (err " + Marshal.GetLastWin32Error() + "); "; return null; }
                long pars = (uint)Marshal.ReadInt32(pp, 0);
                if (pars == 0) { Diag += "PEB32 ProcessParameters null; "; return null; }
                return ReadStr(h, (IntPtr)(pars + (cmdLine ? 0x40 : 0x24)), true);
            }
            else
            {
                int st = NtQueryInformationProcess(h, 0, pbi, 48, out ret);
                if (st != 0) { Diag += "PEB query 0x" + st.ToString("X8") + "; "; return null; }
                IntPtr peb = Marshal.ReadIntPtr(pbi, 8);
                if (peb == IntPtr.Zero) { Diag += "PEB null; "; return null; }
                if (!Read(h, (IntPtr)((long)peb + 0x20), pp, 8)) { Diag += "read PEB params failed (err " + Marshal.GetLastWin32Error() + "); "; return null; }
                IntPtr pars = Marshal.ReadIntPtr(pp, 0);
                if (pars == IntPtr.Zero) { Diag += "ProcessParameters null; "; return null; }
                return ReadStr(h, (IntPtr)((long)pars + (cmdLine ? 0x70 : 0x38)), false);
            }
        }
        catch (Exception ex) { Diag += "PEB read exception: " + ex.Message + "; "; return null; }
        finally
        {
            if (pbi != IntPtr.Zero) Marshal.FreeHGlobal(pbi);
            if (pp != IntPtr.Zero) Marshal.FreeHGlobal(pp);
            CloseHandle(h);
        }
    }
    public static string GetCurrentDirectory(int pid) { return ReadParam(pid, false); }
    private static string CmdLine60(int pid)
    {
        IntPtr h = OpenProcess(0x1000, false, pid);
        if (h == IntPtr.Zero) { Diag += "OpenProcess(query) failed (err " + Marshal.GetLastWin32Error() + "); "; return null; }
        try
        {
            int need = 0;
            int st0 = NtQueryInformationProcess(h, 60, IntPtr.Zero, 0, out need);
            if (need <= 0 || need > 1048576) { Diag += "cmdline query status 0x" + st0.ToString("X8") + ", size " + need + "; "; return null; }
            IntPtr buf = Marshal.AllocHGlobal(need);
            try
            {
                int ret;
                int st1 = NtQueryInformationProcess(h, 60, buf, need, out ret);
                if (st1 != 0) { Diag += "cmdline query status 0x" + st1.ToString("X8") + "; "; return null; }
                int len = (ushort)Marshal.ReadInt16(buf, 0);
                if (len <= 0) { Diag += "Windows returned an EMPTY command line (length 0); "; return null; }
                IntPtr sp = Marshal.ReadIntPtr(buf, IntPtr.Size == 8 ? 8 : 4);
                if (sp == IntPtr.Zero) { Diag += "cmdline pointer null; "; return null; }
                return Marshal.PtrToStringUni(sp, len / 2);
            }
            finally { Marshal.FreeHGlobal(buf); }
        }
        catch (Exception ex) { Diag += "cmdline exception: " + ex.Message + "; "; return null; }
        finally { CloseHandle(h); }
    }
    public static string GetCommandLine(int pid)
    {
        Diag = "";
        string s = CmdLine60(pid);
        if (!string.IsNullOrEmpty(s)) return s;
        return ReadParam(pid, true);
    }
}
"@
}

function Initialize-HandleHelper {
if (-not ('HandleHelper' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public class HandleHelper
{
    [DllImport("ntdll.dll")]
    private static extern int NtQuerySystemInformation(int cls, IntPtr buf, int len, out int ret);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(int access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DuplicateHandle(IntPtr srcProc, IntPtr srcHandle, IntPtr dstProc, out IntPtr dstHandle, int access, bool inherit, int options);
    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")]
    private static extern int GetFileType(IntPtr h);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern int GetFinalPathNameByHandleW(IntPtr h, StringBuilder sb, int len, int flags);

    public static string Diag = "";
    private const int STATUS_INFO_LENGTH_MISMATCH = unchecked((int)0xC0000004);

    private static void Collect(int pid, List<string> results)
    {
        if (IntPtr.Size != 8) { Diag += "PowerShell host is 32-bit; "; return; }
        int myPid = System.Diagnostics.Process.GetCurrentProcess().Id;
        IntPtr hProc = OpenProcess(0x0040, false, pid);
        if (hProc == IntPtr.Zero) { Diag += "OpenProcess(dup) failed (err " + Marshal.GetLastWin32Error() + "); "; return; }
        IntPtr buf = IntPtr.Zero;
        try
        {
            ushort fileType = 0;
            bool haveType = false;
            long count = 0;
            using (FileStream probe = new FileStream(Path.Combine(Environment.SystemDirectory, "kernel32.dll"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                long probeValue = (long)probe.SafeFileHandle.DangerousGetHandle();
                int size = 0x400000;
                int status;
                while (true)
                {
                    buf = Marshal.AllocHGlobal(size);
                    int ret;
                    status = NtQuerySystemInformation(64, buf, size, out ret);
                    if (status == STATUS_INFO_LENGTH_MISMATCH)
                    {
                        Marshal.FreeHGlobal(buf);
                        buf = IntPtr.Zero;
                        size = Math.Max(size * 2, ret + 0x100000);
                        if (size > 0x30000000) { Diag += "handle table too large; "; return; }
                        continue;
                    }
                    break;
                }
                if (status != 0) { Diag += "NtQuerySystemInformation 0x" + status.ToString("X8") + "; "; return; }
                count = Marshal.ReadInt64(buf, 0);
                for (long i = 0; i < count; i++)
                {
                    int off = (int)(16 + i * 40);
                    if (Marshal.ReadInt64(buf, off + 8) != myPid) continue;
                    if (Marshal.ReadInt64(buf, off + 16) == probeValue)
                    {
                        fileType = (ushort)Marshal.ReadInt16(buf, off + 30);
                        haveType = true;
                        break;
                    }
                }
            }
            if (!haveType) { Diag += "could not resolve File object type; "; return; }

            Dictionary<string, bool> seen = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
            for (long i = 0; i < count; i++)
            {
                int off = (int)(16 + i * 40);
                if (Marshal.ReadInt64(buf, off + 8) != pid) continue;
                if ((ushort)Marshal.ReadInt16(buf, off + 30) != fileType) continue;
                uint access = (uint)Marshal.ReadInt32(buf, off + 24);
                if (access == 0x0012019f || access == 0x001a019f || access == 0x00120189 || access == 0x00100000) continue;

                IntPtr dup;
                if (!DuplicateHandle(hProc, (IntPtr)Marshal.ReadInt64(buf, off + 16), GetCurrentProcess(), out dup, 0, false, 2)) continue;
                try
                {
                    if (GetFileType(dup) != 1) continue;
                    StringBuilder sb = new StringBuilder(1024);
                    int n = GetFinalPathNameByHandleW(dup, sb, sb.Capacity, 0);
                    if (n > sb.Capacity) { sb = new StringBuilder(n + 2); n = GetFinalPathNameByHandleW(dup, sb, sb.Capacity, 0); }
                    if (n <= 0) continue;
                    string p = sb.ToString();
                    if (p.StartsWith(@"\\?\UNC\")) p = @"\\" + p.Substring(8);
                    else if (p.StartsWith(@"\\?\")) p = p.Substring(4);
                    if (!seen.ContainsKey(p))
                    {
                        seen[p] = true;
                        lock (results) { results.Add(p); }
                    }
                }
                finally { CloseHandle(dup); }
            }
        }
        finally
        {
            if (buf != IntPtr.Zero) Marshal.FreeHGlobal(buf);
            CloseHandle(hProc);
        }
    }

    public static string[] GetFilePaths(int pid, int timeoutMs)
    {
        List<string> results = new List<string>();
        Thread t = new Thread(delegate ()
        {
            try { Collect(pid, results); }
            catch (Exception ex) { Diag += "handle scan exception: " + ex.Message + "; "; }
        });
        t.IsBackground = true;
        t.Start();
        if (!t.Join(timeoutMs)) { Diag += "timed out, results may be partial; "; }
        lock (results) { return results.ToArray(); }
    }
}
"@
}
}

if (-not ('FastScan' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
public static class FastScan
{
    public static void FindAll(string text, IList<string> needles, ICollection<string> found)
    {
        for (int i = 0; i < needles.Count; i++)
        {
            string s = needles[i];
            if (text.IndexOf(s, StringComparison.Ordinal) >= 0) found.Add(s);
        }
    }
}
"@
}

try { [ProcessHelper]::EnableDebug() } catch { }
if (-not [Environment]::Is64BitProcess -and [Environment]::Is64BitOperatingSystem) {
    Write-Host "  32-bit PowerShell: cannot read the command line of 64-bit Minecraft. Use 64-bit PowerShell." -ForegroundColor DarkYellow
}

$script:WmiCmdByPid = $null
function Get-WmiCommandLineByName {
    param([int]$ProcId)
    if ($null -eq $script:WmiCmdByPid) {
        $script:WmiCmdByPid = @{}
        foreach ($name in @('javaw.exe', 'java.exe')) {
            try {
                foreach ($w in @(Get-WmiObject Win32_Process -Filter "Name = '$name'" -ErrorAction SilentlyContinue)) {
                    if ($w.ProcessId -and $w.CommandLine) { $script:WmiCmdByPid[[int]$w.ProcessId] = [string]$w.CommandLine }
                }
            } catch { }
            try {
                foreach ($w in @(Get-CimInstance Win32_Process -Filter "Name = '$name'" -ErrorAction SilentlyContinue)) {
                    if ($w.ProcessId -and $w.CommandLine -and -not $script:WmiCmdByPid.ContainsKey([int]$w.ProcessId)) {
                        $script:WmiCmdByPid[[int]$w.ProcessId] = [string]$w.CommandLine
                    }
                }
            } catch { }
        }
    }
    if ($script:WmiCmdByPid.ContainsKey($ProcId)) { return $script:WmiCmdByPid[$ProcId] }
    return $null
}

function Get-ProcessCommandLine {
    param([int]$ProcId, [string]$Known)
    if (-not [string]::IsNullOrWhiteSpace($Known)) { return $Known }
    $c = Get-WmiCommandLineByName -ProcId $ProcId
    if ($c) { return $c }
    try {
        $i = Get-CimInstance Win32_Process -Filter "ProcessId = $ProcId" -ErrorAction Stop
        if ($i -and -not [string]::IsNullOrWhiteSpace($i.CommandLine)) { return [string]$i.CommandLine }
    } catch { }
    try {
        $w = Get-WmiObject Win32_Process -Filter "ProcessId = $ProcId" -ErrorAction Stop
        if ($w -and -not [string]::IsNullOrWhiteSpace($w.CommandLine)) { return [string]$w.CommandLine }
    } catch { }
    try {
        $n = [ProcessHelper]::GetCommandLine($ProcId)
        if ($n) { return [string]$n }
    } catch { }
    return $null
}

function Get-ProcessCwd {
    param([int]$ProcId)
    try { return [ProcessHelper]::GetCurrentDirectory($ProcId) } catch { return $null }
}

function Get-JavaProcesses {
    try {
        $flt = "Name LIKE 'java%.exe' OR CommandLine LIKE '%--gameDir%' OR CommandLine LIKE '%net.minecraft%'"
        return @(Get-CimInstance Win32_Process -Filter $flt -ErrorAction Stop | Where-Object { $_.ProcessId -ne $PID })
    } catch {
        Write-Host "  Could not query running processes: $($_.Exception.Message)" -ForegroundColor DarkYellow
        return @()
    }
}

function Get-ArgValue {
    param([string]$Cmd, [string]$Name)
    $pattern = [regex]::Escape($Name) + '[\s=]+(?:"([^"]+)"|(.+?))(?=\s+-{1,2}[A-Za-z]|\s*$)'
    $m = [regex]::Match($Cmd, $pattern)
    if (-not $m.Success) { return $null }
    $v = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
    return $v.Trim().Trim('"').TrimEnd('\','/')
}

function Test-RootedPath {
    param([string]$Path)
    try { return [System.IO.Path]::IsPathRooted($Path) } catch { return $false }
}

function Expand-ArgFiles {
    param([string]$Cmd)
    $extra = [System.Collections.Generic.List[string]]::new()
    foreach ($m in [regex]::Matches($Cmd, '(?:^|\s)@(?:"([^"]+)"|(\S+))')) {
        $f = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
        try {
            if ((Test-RootedPath $f) -and (Test-Path -LiteralPath $f -PathType Leaf)) {
                $txt = Get-Content -LiteralPath $f -Raw -ErrorAction Stop
                $extra.Add(($txt -replace '\\\\', '\' -replace '\r?\n', ' '))
            }
        } catch { }
    }
    if ($extra.Count -eq 0) { return $Cmd }
    return "$Cmd " + ($extra -join ' ')
}

function Get-NativesBases {
    param([string]$Cmd)
    $lib = Get-ArgValue -Cmd $Cmd -Name '-Djava.library.path'
    if (-not $lib) { return @() }
    $lib = ($lib -split ';')[0].Trim().Trim('"').TrimEnd('\','/')
    $bases = [System.Collections.Generic.List[string]]::new()
    try {
        if (-not (Test-RootedPath $lib)) { return @() }
        $p1 = [System.IO.Path]::GetDirectoryName($lib)
        if ($p1) {
            $bases.Add($p1)
            $p2 = [System.IO.Path]::GetDirectoryName($p1)
            if ($p2) { $bases.Add($p2) }
        }
    } catch { }
    return @($bases)
}

function Get-GameDirHints {
    param([string]$Cmd, [string[]]$Bases, [string]$Cwd)
    $h = [System.Collections.Generic.List[object]]::new()

    $gd = Get-ArgValue -Cmd $Cmd -Name '--gameDir'
    if ($gd) { $h.Add([PSCustomObject]@{ Dir = $gd; Source = '--gameDir'; Rank = 1 }) }

    $td = Get-ArgValue -Cmd $Cmd -Name '-Dminecraft.applet.TargetDirectory'
    if ($td) { $h.Add([PSCustomObject]@{ Dir = $td; Source = 'applet target dir'; Rank = 2 }) }

    $lib = Get-ArgValue -Cmd $Cmd -Name '-Djava.library.path'
    if ($lib) {
        $first = ($lib -split ';')[0].Trim().Trim('"').TrimEnd('\','/')
        if ($first -match '^(.+?)[\\/]bin[\\/][^\\/]+$') {
            $h.Add([PSCustomObject]@{ Dir = $matches[1]; Source = 'natives path'; Rank = 3 })
        }
    }

    foreach ($b in $Bases) {
        foreach ($sub in '', '.minecraft', 'game', 'minecraft') {
            $h.Add([PSCustomObject]@{ Dir = $(if ($sub) { Join-Path $b $sub } else { $b }); Source = 'instance layout'; Rank = 3 })
        }
    }

    if ($Cwd -and (Test-RootedPath $Cwd)) {
        foreach ($sub in '', '.minecraft', 'game', 'minecraft') {
            $h.Add([PSCustomObject]@{ Dir = $(if ($sub) { Join-Path $Cwd $sub } else { $Cwd }); Source = 'process CWD'; Rank = 3 })
        }
    }

    foreach ($an in '-Dfabric.addMods', '-Dloader.addMods') {
        $v = Get-ArgValue -Cmd $Cmd -Name $an
        if (-not $v) { continue }
        foreach ($part in ($v -split ';')) {
            $pp = $part.Trim().Trim('"').TrimEnd('\','/')
            if (-not $pp -or -not (Test-RootedPath $pp)) { continue }
            if ($pp -match '\.jar$') { $pp = [System.IO.Path]::GetDirectoryName($pp) }
            if ((Split-Path -Leaf $pp) -ieq 'mods') { $pp = [System.IO.Path]::GetDirectoryName($pp) }
            $h.Add([PSCustomObject]@{ Dir = $pp; Source = $an; Rank = 2 })
        }
    }

    $up = $env:USERPROFILE
    $ap = $env:APPDATA
    $knownGlobs = @(
        "$up\.lunarclient\profiles\*\*",
        "$up\.lunarclient\offline\*",
        "$up\.lunarclient\*",
        "$ap\.minecraft",
        "$ap\ModrinthApp\profiles\*",
        "$ap\PrismLauncher\instances\*\minecraft",
        "$ap\PrismLauncher\instances\*\.minecraft",
        "$ap\MultiMC\instances\*\.minecraft",
        "$up\curseforge\minecraft\Instances\*",
        "$ap\gdlauncher_next\instances\*",
        "$ap\.tlauncher\*",
        "$ap\.dawn*",
        "$ap\.dawnclient*",
        "$up\.dawn*"
    )
    foreach ($g in $knownGlobs) {
        foreach ($d in @(Get-Item -Path $g -ErrorAction SilentlyContinue | Where-Object { $_.PSIsContainer })) {
            $h.Add([PSCustomObject]@{ Dir = $d.FullName; Source = 'known launcher folder'; Rank = 4 })
        }
    }
    return @($h)
}

function Get-FullDirs {
    param([string]$Dir, [string[]]$Bases)
    $out = [System.Collections.Generic.List[string]]::new()
    try {
        if (Test-RootedPath $Dir) {
            $out.Add([System.IO.Path]::GetFullPath($Dir).TrimEnd('\'))
        } else {
            foreach ($b in $Bases) {
                $out.Add([System.IO.Path]::GetFullPath((Join-Path $b $Dir)).TrimEnd('\'))
            }
        }
    } catch { }
    return @($out | Select-Object -Unique)
}

function Test-JarLocked {
    param([string]$Path)
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
        $fs.Dispose()
        return $false
    } catch [System.IO.IOException] {
        return $true
    } catch {
        return $false
    }
}

function Get-InstanceEvidence {
    param([string]$GameDir, $Start)
    $r = [PSCustomObject]@{ LogFresh = $false; JarCount = 0; Locked = 0 }
    try {
        $log = Join-Path $GameDir 'logs\latest.log'
        if ($Start -and (Test-Path -LiteralPath $log -PathType Leaf)) {
            $r.LogFresh = ((Get-Item -LiteralPath $log).LastWriteTime -ge ([datetime]$Start).AddMinutes(-1))
        }
        $jars = @(Get-ChildItem -LiteralPath (Join-Path $GameDir 'mods') -Filter *.jar -ErrorAction SilentlyContinue)
        $r.JarCount = $jars.Count
        foreach ($j in ($jars | Select-Object -First 60)) {
            if (Test-JarLocked -Path $j.FullName) { $r.Locked = 1; break }
        }
    } catch { }
    return $r
}

$script:McMarkers = '--gameDir|--assetsDir|--accessToken|--username|net\.minecraft\.client|net\.minecraft\.launchwrapper|net\.minecraftforge|net\.fabricmc|KnotClient|bootstraplauncher|cpw\.mods|org\.quiltmc|com\.moonsworth|lunarclient|\.lunarclient|dawn'

function Resolve-ModsFolder {
    $mcMarkers  = $script:McMarkers
    $procs      = Get-JavaProcesses
    $cands      = [System.Collections.Generic.List[object]]::new()
    $unreadable = 0
    $seenMc     = 0

    if ($procs.Count -eq 0) {
        Write-Host "  No javaw/java process running." -ForegroundColor DarkYellow
        return $null
    }

    foreach ($p in $procs) {
        $rawCmd = Get-ProcessCommandLine -ProcId $p.ProcessId -Known $p.CommandLine
        $cwd    = Get-ProcessCwd -ProcId $p.ProcessId

        if ($rawCmd) {
            $cmd = Expand-ArgFiles -Cmd $rawCmd
            if ($cmd -notmatch $mcMarkers) { continue }
        } else {
            $cmd = ''
            if (-not $cwd) { $unreadable++; continue }
        }
        if ($cmd) { $seenMc++ }
        $added = $false

        $bases = if ($cmd) { Get-NativesBases -Cmd $cmd } else { @() }
        $hints = @(Get-GameDirHints -Cmd $cmd -Bases $bases -Cwd $cwd | Sort-Object Rank)

        foreach ($h in $hints) {
            $dirs = @(Get-FullDirs -Dir $h.Dir -Bases $bases | Where-Object {
                Test-Path -LiteralPath (Join-Path $_ 'mods') -PathType Container
            })
            if ($dirs.Count -ne 1) { continue }

            $gd  = $dirs[0]
            $ev  = Get-InstanceEvidence -GameDir $gd -Start $p.CreationDate
            $derived = ($h.Rank -ge 3) -or (-not (Test-RootedPath $h.Dir))
            if ($h.Rank -ge 4) {
                if ($ev.Locked -eq 0) { continue }
            } elseif ($derived -and -not ($ev.LogFresh -or $ev.Locked -gt 0)) {
                continue
            }

            $cands.Add([PSCustomObject]@{
                Pid      = $p.ProcessId
                Start    = $p.CreationDate
                GameDir  = $gd
                ModsDir  = (Join-Path $gd 'mods')
                Version  = $(if ($cmd) { Get-ArgValue -Cmd $cmd -Name '--version' })
                Source   = $h.Source
                LogFresh = $ev.LogFresh
                Locked   = $ev.Locked
            })
            $added = $true
            break
        }
        if (-not $cmd -and -not $added) { $unreadable++ }
    }

    if ($cands.Count -eq 0) {
        if ($unreadable -gt 0) {
            Write-Host "  CommandLine not readable — run PowerShell as Administrator." -ForegroundColor DarkYellow
        } elseif ($seenMc -gt 0) {
            Write-Host "  Minecraft is running but its game folder could not be confirmed, so nothing was guessed." -ForegroundColor DarkYellow
        } else {
            Write-Host "  No Minecraft instance with a valid mods folder found." -ForegroundColor DarkYellow
        }
        return $null
    }

    if ($unreadable -gt 0) {
        Write-Host "  $unreadable Java process(es) could not be read — run as Administrator to include them." -ForegroundColor DarkYellow
    }

    $unique = @($cands | Group-Object ModsDir | ForEach-Object {
        $_.Group | Sort-Object Start -Descending | Select-Object -First 1
    } | Sort-Object Start -Descending)

    if ($unique.Count -eq 1) {
        $u = $unique[0]
        $proof = if ($u.LogFresh) { "latest.log active since launch" }
                 elseif ($u.Locked) { "mod jars in use by the process" }
                 else { "from $($u.Source)" }
        Write-Host "  Auto-detected from PID $($u.Pid) ($proof)" -ForegroundColor Green
        return $u.ModsDir
    }

    Write-Host "  Multiple Minecraft instances found:" -ForegroundColor Yellow
    for ($i = 0; $i -lt $unique.Count; $i++) {
        $u   = $unique[$i]
        $ver = if ($u.Version) { ", version $($u.Version)" } else { "" }
        Write-Host "    [$($i + 1)] $($u.ModsDir)" -ForegroundColor White -NoNewline
        Write-Host "  (PID $($u.Pid), started $($u.Start)$ver)" -ForegroundColor DarkGray
    }
    $sel = Read-Host "  Select [1-$($unique.Count)] (Enter = most recent)"
    $n = 0
    if ([int]::TryParse($sel, [ref]$n) -and $n -ge 1 -and $n -le $unique.Count) {
        return $unique[$n - 1].ModsDir
    }
    return $unique[0].ModsDir
}

$Banner = @"

  ███╗   ███╗███████╗ ██████╗ ██╗    ██╗  ███╗   ███╗ ██████╗ ██████╗
  ████╗ ████║██╔════╝██╔═══██╗██║    ██║  ████╗ ████║██╔═══██╗██╔══██╗
  ██╔████╔██║█████╗  ██║   ██║██║ █╗ ██║  ██╔████╔██║██║   ██║██║  ██║
  ██║╚██╔╝██║██╔══╝  ██║   ██║██║███╗██║  ██║╚██╔╝██║██║   ██║██║  ██║
  ██║ ╚═╝ ██║███████╗╚██████╔╝╚███╔███╔╝  ██║ ╚═╝ ██║╚██████╔╝██████╔╝
  ╚═╝     ╚═╝╚══════╝ ╚═════╝  ╚══╝╚══╝   ╚═╝     ╚═╝ ╚═════╝ ╚═════╝

   █████╗ ███╗   ██╗ █████╗ ██╗   ██╗   ██╗███████╗███████╗██████╗
  ██╔══██╗████╗  ██║██╔══██╗██║   ╚██╗ ██╔╝╚══███╔╝██╔════╝██╔══██╗
  ███████║██╔██╗ ██║███████║██║    ╚████╔╝   ███╔╝ █████╗  ██████╔╝
  ██╔══██║██║╚██╗██║██╔══██║██║     ╚██╔╝   ███╔╝  ██╔══╝  ██╔══██╗
  ██║  ██║██║ ╚████║██║  ██║███████╗ ██║   ███████╗███████╗██║  ██║
  ╚═╝  ╚═╝╚═╝  ╚═══╝╚═╝  ╚═╝╚══════╝ ╚═╝   ╚══════╝╚══════╝╚═╝  ╚═╝

                         \    /\
                          )  ( ')
                         (  /  )
                          \(__)|

"@

Write-Host $Banner -ForegroundColor Cyan
Write-Host ""
Write-Host "                Made with " -ForegroundColor Gray -NoNewline
Write-Host "♥ " -ForegroundColor Red -NoNewline
Write-Host "by " -ForegroundColor Gray -NoNewline
Write-Host "MeowTonynoh" -ForegroundColor Cyan
Write-Host ""
Write-Host ("━" * 76) -ForegroundColor DarkCyan
Write-Host

Write-Host "Enter path to the mods folder: " -NoNewline
Write-Host "(press Enter to auto-detect)" -ForegroundColor DarkGray
$modsPath = (Read-Host "PATH").Trim().Trim('"')
Write-Host

if ([string]::IsNullOrWhiteSpace($modsPath)) {
    Write-Host "🔎 Auto-detecting mods folder from running Minecraft..." -ForegroundColor Cyan
    $modsPath = Resolve-ModsFolder
    Write-Host

    if ($modsPath) {
        $jc = @(Get-ChildItem -LiteralPath $modsPath -Force -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -match '^\.(jar|zip)$' }).Count
        Write-Host "Continuing with " -NoNewline
        Write-Host $modsPath -ForegroundColor White -NoNewline
        Write-Host "  ($jc jar)" -ForegroundColor DarkGray
        Write-Host
    } else {
        Write-Host "Auto mod folder detect not possible, enter the path manually:" -ForegroundColor Yellow
        $modsPath = (Read-Host "PATH").Trim().Trim('"')
        if ([string]::IsNullOrWhiteSpace($modsPath)) {
            $modsPath = "$env:APPDATA\.minecraft\mods"
            Write-Host "Using default " -NoNewline
            Write-Host $modsPath -ForegroundColor White
        }
        Write-Host
    }
}

if (-not (Test-Path $modsPath -PathType Container)) {
    Write-Host "❌ Invalid Path!" -ForegroundColor Red
    Write-Host "The directory does not exist or is not accessible." -ForegroundColor Yellow
    Write-Host
    Write-Host "Tried to access: $modsPath" -ForegroundColor Gray
    Write-Host
    Write-Host "Press any key to exit..." -ForegroundColor Gray
    $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
    exit 1
}

Write-Host "📁 Scanning directory: $modsPath" -ForegroundColor Green
Write-Host

$mcProcess = Get-Process javaw -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $mcProcess) {
    $mcProcess = Get-Process java -ErrorAction SilentlyContinue | Select-Object -First 1
}

if ($mcProcess) {
    try {
        $startTime = $mcProcess.StartTime
        $uptime = (Get-Date) - $startTime
        Write-Host "🕒 { Minecraft Uptime }" -ForegroundColor DarkCyan
        Write-Host "   $($mcProcess.Name) PID $($mcProcess.Id) started at $startTime" -ForegroundColor Gray
        Write-Host "   Running for: $($uptime.Hours)h $($uptime.Minutes)m $($uptime.Seconds)s" -ForegroundColor Gray
        Write-Host ""
    } catch { }
}

Add-Type -AssemblyName System.IO.Compression.FileSystem

$suspiciousPatterns = @(
    "AimAssist", "AnchorTweaks", "AutoAnchor", "AutoCrystal", "AutoDoubleHand", "JDWP.VirtualMachine.AllModules",
    "AutoHitCrystal", "AutoPot", "AutoTotem", "AutoArmor", "InventoryTotem",
    "LegitTotem", "PingSpoof", "SelfDestruct",
    "ShieldBreaker", "TriggerBot", "AxeSpam", "WebMacro",
    "FastPlace", "WalskyOptimizer", "WalksyOptimizer", "walsky.optimizer",
    "WalksyCrystalOptimizerMod", "Donut", "Replace Mod",
    "ShieldDisabler", "SilentAim", "Totem Hit", "Wtap", "FakeLag", "dev.virel",
    "BlockESP", "dev.krypton", "dev/krypton", "skid.krypton", "skid/krypton",  "AntiMissClick",
    "LagReach", "PopSwitch", "SprintReset", "ChestSteal", "AntiBot",
    "ElytraSwap", "FastXP", "FastExp", "Refill",  "AirAnchor",
    "jnativehook", "FakeInv", "HoverTotem", "AutoClicker", "AutoFirework",
    "PackSpoof", "Antiknockback", "catlean", 
    "AuthBypass", "Asteria", "Prestige", "AutoEat", "AutoMine",
    "MaceSwap",  "Macro198", "StunSlam", "SafeAnchor", "DoubleAnchor", "AutoTPA", "BaseFinder", "Xenon", "gypsy",
    "AutoPotRefill", "WalksyOptimizer", "KeyPearl", "AimAssist", "AutoNethPot", "AutoDtap",
    "TriggerBot", "AutoWeb", "AnchorAction",
    
    "org.chainlibs.module.impl.modules.Crystal.Y",
    "org.chainlibs.module.impl.modules.Crystal.bF",
    "org.chainlibs.module.impl.modules.Crystal.bM",
    "org.chainlibs.module.impl.modules.Crystal.bY",
    "org.chainlibs.module.impl.modules.Crystal.bq",
    "org.chainlibs.module.impl.modules.Crystal.cv",
    "org.chainlibs.module.impl.modules.Crystal.o",
    "org.chainlibs.module.impl.modules.Blatant.I",
    "org.chainlibs.module.impl.modules.Blatant.bR",
    "org.chainlibs.module.impl.modules.Blatant.bx",
    "org.chainlibs.module.impl.modules.Blatant.cj",
    "org.chainlibs.module.impl.modules.Blatant.dk",
    "imgui.gl3", "imgui.glfw",
    "BowAim", "Criticals", "Fakenick", "FakeItem",
    "invsee", "ItemExploit", "Hellion", "hellion",
    "LicenseCheckMixin", "ClientPlayerInteractionManagerAccessor",
    "ClientPlayerEntityMixim", "dev.gambleclient", "obfuscatedAuth",
    "phantom-refmap.json", "xyz.greaj",
    "じ.class", "ふ.class", "ぶ.class", "ぷ.class", "た.class",
    "ね.class", "そ.class", "な.class", "ど.class", "ぐ.class",
    "ず.class", "で.class", "つ.class", "べ.class", "せ.class",
    "と.class", "み.class", "び.class", "す.class", "の.class"
)

$cheatStrings = @(
    "AutoCrystal", "autocrystal", "auto crystal", "cw crystal", "JDWP.VirtualMachine.AllModules",
    "dontPlaceCrystal", "dontBreakCrystal", "dev.virel",
    "AutoHitCrystal", "autohitcrystal", "canPlaceCrystalServer", "healPotSlot",
    "ＡｕｔｏＣｒｙｓｔａｌ", "Ａｕｔｏ Ｃｒｙｓｔａｌ",
    "ＡｕｔｏＨｉｔＣｒｙｓｔａｌ",
    "AutoAnchor", "autoanchor", "auto anchor", "DoubleAnchor",
     "HasAnchor", "anchortweaks", "anchor macro", "safe anchor", "safeanchor",
    "SafeAnchor", "AirAnchor",
    "ＡｕｔｏＡｎｃｈｏｒ", "Ａｕｔｏ Ａｎｃｈｏｒ",
    "ＤｏｕｂｌｅＡｎｃｈｏｒ", "Ｄｏｕｂｌｅ Ａｎｃｈｏｒ",
    "ＳａｆｅＡｎｃｈｏｒ", "Ｓａｆｅ Ａｎｃｈｏｒ",
    "Ａｎｃｈｏｒ Ｍａｃｒｏ", "anchorMacro",
    "AutoTotem", "autototem", "auto totem", "InventoryTotem",
    "inventorytotem", "HoverTotem", "hover totem", "legittotem",
    "ＡｕｔｏＴｏｔｅｍ", "Ａｕｔｏ Ｔｏｔｅｍ",
    "ＨｏｖｅｒＴｏｔｅｍ", "Ｈｏｖｅｒ Ｔｏｔｅｍ",
    "ＩｎｖｅｎｔｏｒｙＴｏｔｅｍ", "Ａｕｔｏ Ｉｎｖｅｎｔｏｒｙ Ｔｏｔｅｍ",
    "Ａｕｔｏ Ｔｏｔｅｍ Ｈｉｔ",
    "AutoPot", "autopot", "auto pot", "speedPotSlot", "strengthPotSlot",
    "AutoArmor", "autoarmor", "auto armor",
    "ＡｕｔｏＰｏｔ", "Ａｕｔｏ Ｐｏｔ",
    "Ａｕｔｏ Ｐｏｔ Ｒｅｆｉｌｌ", "AutoPotRefill",
    "ＡｕｔｏＡｒｍｏｒ", "Ａｕｔｏ Ａｒｍｏｒ",
    "preventSwordBlockBreaking", "preventSwordBlockAttack",
    "ShieldDisabler", "ShieldBreaker",
    "ＳｈｉｅｌｄＤｉｓａｂｌｅｒ", "Ｓｈｉｅｌｄ Ｄｉｓａｂｌｅｒ",
    "Breaking shield with axe...",
    "AutoDoubleHand", "autodoublehand", "auto double hand",
    "ＡｕｔｏＤｏｕｂｌｅＨａｎｄ", "Ａｕｔｏ Ｄｏｕｂｌｅ Ｈａｎｄ",
    "AutoClicker",
    "ＡｕｔｏＣｌｉｃｋｅｒ",
    "Failed to switch to mace after axe!",
    "AutoMace", "MaceSwap", "SpearSwap",
    "ＡｕｔｏＭａｃｅ", "Ａｕｔｏ Ｍａｃｅ",
    "ＭａｃｅＳｗａｐ", "Ｍａｃｅ Ｓｗａｐ",
    "Ｓｐｅａｒ Ｓｗａｐ", "Ａｕｔｏｍａｔｉｃａｌｌｙ ａｘｅ ａｎｄ ｍａｃｅ ｓｈｉｅｌｄｅｄ ｐｌａｙｅｒｓ",
    "Ｓｔｕｎ Ｓｌａｍ", "StunSlam",
    "Donut", "JumpReset", "axespam", "axe spam",
    
    "findKnockbackSword", "attackRegisteredThisClick",
    "AimAssist", "aimassist", "aim assist",
    "triggerbot", "trigger bot",
    "ＡｉｍＡｓｓｉｓｔ", "Ａｉｍ Ａｓｓｉｓｔ",
    "ＴｒｉｇｇｅｒＢｏｔ", "Ｔｒｉｇｇｅｒ Ｂｏｔ",
    "Silent Rotations", "SilentRotations",
    "Ｓｉｌｅｎｔ Ｒｏｔａｔｉｏｎｓ",
    "FakeInv", "swapBackToOriginalSlot",
    "FakeLag", "pingspoof", "ping spoof",
    "ＦａｋｅＬａｇ", "Ｆａｋｅ Ｌａｇ",
    "fakePunch", "Fake Punch",
    "Ｆａｋｅ Ｐｕｎｃｈ",
    "mace_swap", "quick_strike", "macro_198", "stun_slam",
    "safe_anchor", "double_anchor", "auto_pot_refill",
    "walksy_optimizer", "key_pearl", "aim_assist",
    "auto_neth_pot", "auto_dtap", "trigger_bot", "auto_web",
    "DOUBLE_ESCAPE", "DOUBLE_RIGHTCLICK_FIRST", "DOUBLE_RIGHTCLICK_SECOND",
    "POST_CYCLE_DELAY", "PLACE_OBI", "WAIT_OBI", "PLACE_CRYSTAL", "BREAK_CRYSTAL",
    "ROTATING_DOWN", "ROTATING_BACK", "REFILLING", "PLANTING", "BONEMEALING",
    "AnchorAction", "Places two anchors for massive damage",
    "REOFFHAND_TOTEM",
    "webmacro", "web macro",
    "AntiWeb", "AutoWeb",
    "Ａｎｔｉ Ｗｅｂ", "ＡｕｔｏＷｅｂ",
    "Ｐｌａｃｅｓ Ｗｅｂｓ Ｏｎ Ｅｎｅｍｉｅｓ",
    "lvstrng", "dqrkis", "selfdestruct", "self destruct",
    "WalksyCrystalOptimizerMod", "WalksyOptimizer", "WalskyOptimizer",
    "Ｗａｌｋｓｙ Ｏｐｔｉｍｉｚｅｒ",
    "autoCrystalPlaceClock",
    "AutoFirework", "ElytraSwap", "FastXP", "FastExp", "NoJumpDelay",
    "ＥｌｙｔｒａＳｗａｐ", "Ｅｌｙｔｒａ Ｓｗａｐ",
    "PackSpoof", "Antiknockback", "catlean",
    "AuthBypass", "obfuscatedAuth", "LicenseCheckMixin",
    "BaseFinder", "invsee", "ItemExploit",
    "FreezePlayer",
    "Ｆｒｅｅｃａｍ", "Ｍｏｖｅ ｆｒｅｅｌｙ ｔｈｒｏｕｇｈ ｗａｌｌｓ",
    "Ｎｏ Ｃｌｉｐ", "Ｆｒｅｅｚｅ Ｐｌａｙｅｒ",
    "LWFH Crystal", "JDWP.VirtualMachine.AllModules",
    "ＬＷＦＨ Ｃｒｙｓｔａｌ",
    "KeyPearl", "LootYeeter",
    "ＫｅｙＰｅａｒｌ", "Ｋｅｙ Ｐｅａｒｌ",
    "Ｌｏｏｔ Ｙｅｅｔｅｒ",
    "FastPlace",
    "Ｆａｓｔ Ｐｌａｃｅ", "Ｐｌａｃｅ ｂｌｏｃｋｓ ｆａｓｔｅｒ",
    "AutoBreach",
    "Ａｕｔｏ Ｂｒｅａｃｈ",
    "setBlockBreakingCooldown", "getBlockBreakingCooldown", "blockBreakingCooldown",
    "onBlockBreaking", "setItemUseCooldown",
    "invokeDoAttack", "invokeDoItemUse", "invokeOnMouseButton",
    "onPushOutOfBlocks", "onIsGlowing",
    "Automatically switches to sword when hitting with totem",
    "arrayOfString", "POT_CHEATS",
    "Dqrkis Client", "Entity.isGlowing",
    "Activate Key", "Ａｃｔｉｖａｔｅ Ｋｅｙ",
    "Click Simulation", "Ｃｌｉｃｋ Ｓｉｍｕｌａｔｉｏｎ",
    "On RMB", "Ｏｎ ＲＭＢ",
    "No Count Glitch", "Ｎｏ Ｃｏｕｎｔ Ｇｌｉｔｃｈ",
    "No Bounce", "NoBounce", "Ｎｏ Ｂｏｕｎｃｅ", "ＮｏＢｏｕｎｃｅ",
    "Ｒｅｍｏｖｅｓ ｔｈｅ ｃｒｙｓｔａｌ ｂｏｕｎｃｅ ａｎｉｍａｔｉｏｎ",
    "Place Delay", "Ｐｌａｃｅ Ｄｅｌａｙ",
    "Break Delay", "Ｂｒｅａｋ Ｄｅｌａｙ",
     "Ｆａｓｔ Ｍｏｄｅ",
    "Place Chance", "Ｐｌａｃｅ Ｃｈａｎｃｅ",
    "Break Chance", "Ｂｒｅａｋ Ｃｈａｎｃｅ",
    "Stop On Kill", "Ｓｔｏｐ Ｏｎ Ｋｉｌｌ",
    "Ｄａｍａｇｅ Ｔｉｃｋ", "damagetick",
    "Anti Weakness", "Ａｎｔｉ Ｗｅａｋｎｅｓｓ",
    "Particle Chance", "Ｐａｒｔｉｃｌｅ Ｃｈａｎｃｅ",
    "Trigger Key", "Ｔｒｉｇｇｅｒ Ｋｅｙ",
    "Switch Delay", "Ｓｗｉｔｃｈ Ｄｅｌａｙ",
    "Totem Slot", "Ｔｏｔｅｍ Ｓｌｏｔ",
    "Silent Rotations", "Ｓｉｌｅｎｔ Ｒｏｔａｔｉｏｎｓ",
    "Smooth Rotations", "Ｓｍｏｏｔｈ Ｒｏｔａｔｉｏｎｓ",
    "Rotation Speed", "Ｒｏｔａｔｉｏｎ Ｓｐｅｅｄ",
    "Use Easing", "Ｕｓｅ Ｅａｓｉｎｇ",
    "Easing Strength", "Ｅａｓｉｎｇ Ｓｔｒｅｎｇｔｈ",
    "While Use", "Ｗｈｉｌｅ Ｕｓｅ",
    "Stop on Kill", "Ｓｔｏｐ ｏｎ Ｋｉｌｌ",
    "Click Simulation", "Ｃｌｉｃｋ Ｓｉｍｕｌａｔｉｏｎ",
    "Glowstone Delay", "Ｇｌｏｗｓｔｏｎｅ Ｄｅｌａｙ",
    "Glowstone Chance", "Ｇｌｏｗｓｔｏｎｅ Ｃｈａｎｃｅ",
    "Explode Delay", "Ｅｘｐｌｏｄｅ Ｄｅｌａｙ",
    "Explode Chance", "Ｅｘｐｌｏｄｅ Ｃｈａｎｃｅ",
    "Explode Slot", "Ｅｘｐｌｏｄｅ Ｓｌｏｔ",
    "Only Charge", "Ｏｎｌｙ Ｃｈａｒｇｅ",
    "Anchor Macro", "Ａｎｃｈｏｒ Ｍａｃｒｏ",
    "Reach Distance", "Ｒｅａｃｈ Ｄｉｓｔａｎｃｅ",
    "Min Height", "Ｍｉｎ Ｈｅｉｇｈｔ",
    "Min Fall Speed", "Ｍｉｎ Ｆａｌｌ Ｓｐｅｅｄ",
    "Attack Delay", "Ａｔｔａｃｋ Ｄｅｌａｙ",
    "Breach Delay", "Ｂｒｅａｃｈ Ｄｅｌａｙ",
    "Require Elytra", "Ｒｅｑｕｉｒｅ Ｅｌｙｔｒａ",
    "Auto Switch Back", "Ａｕｔｏ Ｓｗｉｔｃｈ Ｂａｃｋ",
    "Check Line of Sight", "Ｃｈｅｃｋ Ｌｉｎｅ ｏｆ Ｓｉｇｈｔ",
    "Only When Falling", "Ｏｎｌｙ Ｗｈｅｎ Ｆａｌｌｉｎｇ",
    "Require Crit", "Ｒｅｑｕｉｒｅ Ｃｒｉｔ",
    "Show Status Display", "Ｓｈｏｗ Ｓｔａｔｕｓ Ｄｉｓｐｌａｙ",
    "Stop On Crystal", "Ｓｔｏｐ Ｏｎ Ｃｒｙｓｔａｌ",
    "Check Shield", "Ｃｈｅｃｋ Ｓｈｉｅｌｄ",
    "On Pop", "Ｏｎ Ｐｏｐ",
    "Predict Damage", "Ｐｒｅｄｉｃｔ Ｄａｍａｇｅ",
    "On Ground", "Ｏｎ Ｇｒｏｕｎｄ",
    "Check Players", "Ｃｈｅｃｋ Ｐｌａｙｅｒｓ",
    "Predict Crystals", "Ｐｒｅｄｉｃｔ Ｃｒｙｓｔａｌｓ",
    "Check Aim", "Ｃｈｅｃｋ Ａｉｍ",
    "Check Items", "Ｃｈｅｃｋ Ｉｔｅｍｓ",
    "Activates Above", "Ａｃｔｉｖａｔｅｓ Ａｂｏｖｅ",
    "Blatant", "Ｂｌａｔａｎｔ",
    "Force Totem", "Ｆｏｒｃｅ Ｔｏｔｅｍ",
    "Stay Open For", "Ｓｔａｙ Ｏｐｅｎ Ｆｏｒ",
    "Auto Inventory Totem", "Ａｕｔｏ Ｉｎｖｅｎｔｏｒｙ Ｔｏｔｅｍ",
    "Only On Pop", "Ｏｎｌｙ Ｏｎ Ｐｏｐ",
    "Vertical Speed", "Ｖｅｒｔｉｃａｌ Ｓｐｅｅｄ",
    "Hover Totem", "Ｈｏｖｅｒ Ｔｏｔｅｍ",
    "Swap Speed", "Ｓｗａｐ Ｓｐｅｅｄ",
    "Strict One-Tick", "Ｓｔｒｉｃｔ Ｏｎｅ－Ｔｉｃｋ",
    "Mace Priority", "Ｍａｃｅ Ｐｒｉｏｒｉｔｙ",
    "Min Totems", "Ｍｉｎ Ｔｏｔｅｍｓ",
    "Min Pearls", "Ｍｉｎ Ｐｅａｒｌｓ",
    "Totem First", "Ｔｏｔｅｍ Ｆｉｒｓｔ",
    "Drop Interval", "Ｄｒｏｐ Ｉｎｔｅｒｖａｌ",
    "Random Pattern", "Ｒａｎｄｏｍ Ｐａｔｔｅｒｎ",
    "Loot Yeeter", "Ｌｏｏｔ Ｙｅｅｔｅｒ",
    "Horizontal Aim Speed", "Ｈｏｒｉｚｏｎｔａｌ Ａｉｍ Ｓｐｅｅｄ",
    "Vertical Aim Speed", "Ｖｅｒｔｉｃａｌ Ａｉｍ Ｓｐｅｅｄ",
    "Include Head", "Ｉｎｃｌｕｄｅ Ｈｅａｄ",
    "Web Delay", "Ｗｅｂ Ｄｅｌａｙ",
    "Holding Web", "Ｈｏｌｄｉｎｇ Ｗｅｂ",
    "Not When Affects Player", "Ｎｏｔ Ｗｈｅｎ Ａｆｆｅｃｔｓ Ｐｌａｙｅｒ",
    "Hit Delay", "Ｈｉｔ Ｄｅｌａｙ",
    "Ｓｗｉｔｃｈ Ｂａｃｋ",
    "Require Hold Axe", "Ｒｅｑｕｉｒｅ Ｈｏｌｄ Ａｘｅ",
    "Fake Punch", "Ｆａｋｅ Ｐｕｎｃｈ",
    "placeInterval", "breakInterval", "stopOnKill",
    "activateOnRightClick", "holdCrystal",
    "ｐｌａｃｅＩｎｔｅｒｖａｌ", "ｂｒｅａｋＩｎｔｅｒｖａｌ",
    "ｓｔｏｐＯｎＫｉｌｌ", "ａｃｔｉｖａｔｅＯｎＲｉｇｈｔＣｌｉｃｋ",
    "ｄａｍａｇｅｔｉｃｋ", "ｈｏｌｄＣｒｙｓｔａｌ",
    "ｆａｋｅＰｕｎｃｈ",
    "Ｒｅｆｉｌｌｓ ｙｏｕｒ ｈｏｔｂａｒ ｗｉｔｈ ｐｏｔｉｏｎｓ",
    "Ｋｅｐｓ ｙｏｕ ｓｐｒｉｎｔｉｎｇ ａｔ ａｌｌ ｔｉｍｅｓ",
    "Ｐｌａｃｅｓ ａｎｃｈｏｒ， ｃｈａｒｇｅｓ ｉｔ， ｐｒｏｔｅｃｔｓ ｙｏｕ， ａｎｄ ｅｘｐｌｏｄｅｓ",
    "Ａｕｔｏ ｓｗａｐ ｔｏ ｓｐｅａｒ ｏｎ ａｔｔａｃｋ",
    "Macro Key", "Ａｕｔｏ Ｐｏｔ", "Ｍａｃｒｏ Ｋｅｙ",
    "KillAura", "ClickAura", "MultiAura", "ForceField", "LegitAura",
    "AimBot", "AutoAim", "SilentAim", "AimLock", "HeadSnap",
    "CrystalAura",
    "AnchorAura", "AnchorFill", "AnchorPlace",
    "BedAura", "AutoBed", "BedBomb", "BedPlace",
    "BowAimbot", "BowSpam", "AutoBow",
    "AutoCrit", "CritBypass", "AlwaysCrit", "CriticalHit",
    "ReachHack", "ExtendReach", "LongReach", "HitboxExpand",
    "AntiKB", "NoKnockback", "GrimVelocity", "GrimDisabler", "VelocitySpoof", "KBReduce",
    "OffhandTotem", "TotemSwitch",
    "AutoWeapon", "AutoSword", "AutoCity", "Burrow", "SelfTrap",
    "HoleFiller", "AntiSurround", "AntiBurrow",
    "WTap", "TargetStrafe", "AutoGap", "AutoPearl",
    "FlyHack", "CreativeFlight", "BoatFly", "PacketFly", "AirJump",
    "SpeedHack", "BHop", "BunnyHop",
    "AntiFall", "NoFallDamage", "SafeFall",
    "StepHack", "FastClimb", "AutoStep", "HighStep",
    "WaterWalk", "LiquidWalk", "LavaWalk",
    "NoSlow", "NoSlowdown", "NoWeb", "NoSoulSand",
    "WallHack",
    "ElytraSpeed", "InstantElytra",
    "ScaffoldWalk", "FastBridge", "BuildHelper", "AutoBridge",
    "Nuker", "NukerLegit", "InstantBreak",
    "GhostHand", "NoSwing",
    "PlaceAssist", "AirPlace", "AutoPlace", "InstantPlace",
    "PlayerESP", "MobESP", "ItemESP", "StorageESP", "ChestESP",
    "NameTagsHack",
    "XRayHack", "OreFinder", "CaveFinder", "OreESP",
    "NewChunks", "TunnelFinder",
    "TargetHUD", "ReachDisplay",
    "DoubleClicker", "JitterClick", "ButterflyClick", "CPSBoost",
    "ChestStealer", "InvManager", "InvMovebypass",
    "AutoSprint", "AntiAFK", "AutoRespawn",
    "PopSwitch",
    "FakeLatency", "FakePing", "SpoofRotation", "PositionSpoof",
    "GameSpeed", "SpeedTimer",
     "GrimBypass", "VulcanBypass", "MatrixBypass",
    "AACBypass", "VerusDisabler", "IntaveBypass", "WatchdogBypass",
    "PacketMine", "PacketWalk", "PacketSneak", "PacketCancel", "PacketDupe", "PacketSpam",
    "SelfDestruct", "HideClient",
    "SessionStealer", "TokenLogger", "TokenGrabber", "DiscordToken",
    "RemoteAccess", "ReverseShell", "C2Server", "KeyLogger",
    "StashFinder", "TrailFinder",
    "imgui.binding",
    "JNativeHook", "GlobalScreen", "NativeKeyListener",
    "client-refmap.json", "cheat-refmap.json",
    "aHR0cDovL2FwaS5ub3ZhY2xpZW50LmxvbC93ZWJob29rLnR4dA==",
    "meteordevelopment", "cc/novoline",
    "com/alan/clients", "club/maxstats", "wtf/moonlight",
    "me/zeroeightsix/kami", "net/ccbluex", "today/opai",
    "net/minecraft/injection", "org/chainlibs/module/impl/modules",
    "xyz/greaj", "com/cheatbreaker", "com/moonsworth",
    "doomsdayclient", "DoomsdayClient", "doomsday.jar",
    "novaclient", "api.novaclient.lol",
    "WalksyOptimizer", "LWFH Crystal",
    "vape.gg", "vapeclient", "VapeClient", "VapeLite",
    "intent.store", "IntentClient",
    "rise.today", "riseclient.com",
    "meteor-client", "meteorclient", "meteordevelopment.meteorclient",
    "liquidbounce", "fdp-client", "net.ccbluex",
    "novoware", "novoclient",
    "aristois", "impactclient", "azura",
    "pandaware", "skilled", "moonClient", "astolfo",
    "futureClient", "konas", "rusherhack", "exhibition",
    "dev.krypton", "dev/krypton", "skid.krypton", "skid/krypton",
     "VirginClient", "virgin client",
    "catlean", "CatleanClient", "catlean client",
     "ArgonClient", "argon client",
    "Asteria", "AsteriaClient", "asteria client",
    "Prestige", "PrestigeClient", "prestige client", "prestigeclient.vip",
    "gypsy", "GypsyClient", "gypsy client",
    "Xenon", "XenonClient", "xenon client",
     "GrimClient", "grim client",
    "phantom-refmap.json",
     "dqrkis.xyz", "Dqrkis Client"
)

$patternRegex = [regex]::new(
    '(?<![A-Za-z])(' + ($suspiciousPatterns -join '|') + ')(?![A-Za-z])',
    [System.Text.RegularExpressions.RegexOptions]::Compiled
)

$cheatStringSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
foreach ($s in $cheatStrings) { [void]$cheatStringSet.Add($s) }

$cheatAscii = [System.Collections.Generic.List[string]]::new()
$cheatWide  = [System.Collections.Generic.List[string]]::new()
foreach ($s in $cheatStringSet) {
    if ($s -cmatch '[^\x00-\x7F]') { $cheatWide.Add($s) } else { $cheatAscii.Add($s) }
}

$fullwidthRegex = [regex]::new(
    "[\uFF21-\uFF3A\uFF41-\uFF5A\uFF10-\uFF19]{2,}",
    [System.Text.RegularExpressions.RegexOptions]::Compiled
)

$fwCheatPool = @($cheatStrings | Where-Object {
    $_ -cmatch "[\uFF21-\uFF3A\uFF41-\uFF5A\uFF10-\uFF19]"
})

$foldNeedleMap = [ordered]@{}
foreach ($s in @($cheatAscii) + @($cheatWide)) {
    $f = [TextFold]::Fold($s)
    if ($f.Length -ge 3 -and -not $foldNeedleMap.Contains($f)) { $foldNeedleMap[$f] = $s }
}
[string[]]$foldNeedles   = @($foldNeedleMap.Keys)
[string[]]$foldOriginals = @($foldNeedleMap.Values)

$ciWords = @($suspiciousPatterns | Where-Object { $_.Length -ge 9 -and $_ -cmatch '^[A-Za-z]+$' -and $_ -cmatch '[a-z][A-Z]' })
$patternRegexCI = $null
if ($ciWords.Count -gt 0) {
    $patternRegexCI = [regex]::new('(?<![A-Za-z])(' + ($ciWords -join '|') + ')(?![A-Za-z])', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

$ScanCode = @'
function Format-Pct {
    param($Count, $Total)
    if ($Total -le 0) { return 0 }
    return [int][math]::Round(($Count / $Total) * 100)
}

function Join-First {
    param($List, [int]$N = 3)
    $a = @($List)
    $s = (@($a | Select-Object -First $N) -join ', ')
    if ($a.Count -gt $N) { $s += " (+$($a.Count - $N) more)" }
    return $s
}

function Test-SuspiciousJarName {
    param([string]$JarName)
    $mavenPrefixes = @("com_","org_","net_","io_","dev_","gs_","xyz_","app_","me_","tv_","uk_","be_","fr_","de_")
    $base = [System.IO.Path]::GetFileNameWithoutExtension($JarName)
    if ($base -match '\d') { return $false }
    foreach ($pfx in $mavenPrefixes) { if ($base.ToLower().StartsWith($pfx)) { return $false } }
    if ($base.Length -gt 20) { return $false }
    return $true
}

function Get-ModResult {
    param($Tree)

    $r = [ModScan]::Run($Tree, $patternRegex, $cheatAscii.ToArray(), $cheatWide.ToArray(), $foldNeedles, $foldOriginals, $fullwidthRegex, $patternRegexCI)

    $foundPatterns  = [System.Collections.Generic.HashSet[string]]::new()
    $foundStrings   = [System.Collections.Generic.HashSet[string]]::new()
    $foundFullwidth = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($x in $r.Patterns)  { [void]$foundPatterns.Add($x) }
    foreach ($x in $r.Strings)   { [void]$foundStrings.Add($x) }
    foreach ($x in $r.Fullwidth) { [void]$foundFullwidth.Add($x) }

    $resolvedFullwidth = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($fw in @($foundFullwidth)) {
        if ($fw.Length -lt 3) { continue }
        $bestMatch = $null
        foreach ($cs in $fwCheatPool) {
            if ($cs.Contains($fw)) {
                if ($null -eq $bestMatch -or $cs.Length -lt $bestMatch.Length) { $bestMatch = $cs }
            }
        }
        if ($null -ne $bestMatch) {
            [void]$resolvedFullwidth.Add($bestMatch)
        } elseif ($fw.Length -ge 6) {
            [void]$resolvedFullwidth.Add($fw)
        }
    }
    $resolved = @($resolvedFullwidth)
    $finalFullwidth = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($fw in $resolved) {
        $isRedundant = $false
        foreach ($other in $resolved) {
            if ($fw.Length -lt $other.Length -and $other.Contains($fw)) { $isRedundant = $true; break }
        }
        if (-not $isRedundant) { [void]$finalFullwidth.Add($fw) }
    }
    return @{ Patterns = $foundPatterns; Strings = $foundStrings; Fullwidth = $finalFullwidth }
}

function Get-BypassFlags {
    param($Tree, $Stats, [string]$FilePath)

    $flags = [System.Collections.Generic.List[string]]::new()
    $B     = [int]$Stats.Behaviors
    $total = [int]$Stats.TotalClass
    $obfPct = if ($total -ge 10) { Format-Pct $Stats.ObfClasses $total } else { 0 }
    $numPct = if ($total -ge 5)  { Format-Pct $Stats.Numeric $total }    else { 0 }
    $uniPct = if ($total -ge 5)  { Format-Pct $Stats.Unicode $total }    else { 0 }
    $execish = (($B -band ([JarAnalysis]::BExec -bor [JarAnalysis]::BProcess)) -ne 0)

    # ── integrity: anything the scanner could not read must never look clean ──
    if ($Tree.ReadErrors -gt 0) {
        $flags.Add("Unreadable entries — $($Tree.ReadErrors) zip entries could not be read, their content was NOT analyzed (can hide code): $(Join-First $Tree.ReadErrorNames)")
    }
    if ($Tree.NestedFailed.Count -gt 0) {
        $flags.Add("Unreadable nested archive — could not be opened, NOT analyzed: $(Join-First $Tree.NestedFailed)")
    }
    if ($Tree.Oversized.Count -gt 0) {
        $flags.Add("Oversized entry — larger than 64 MB, NOT analyzed (can hide a payload): $(Join-First $Tree.Oversized)")
    }
    if ($Tree.BudgetExceeded) {
        $flags.Add("Nested archives too large — analysis budget exceeded, part of the jar was NOT analyzed")
    }
    if ($Tree.DuplicateNames.Count -gt 0) {
        $flags.Add("Duplicate zip entries — the same path exists twice (scanner and JVM may read different copies): $(Join-First $Tree.DuplicateNames)")
    }
    try {
        $hdr = [ZipTree]::CountLocalHeaders($FilePath)
        $expected = $Tree.RootEntryCount + $Tree.StoredHeaders
        if ($hdr -ge ($expected + 2)) {
            $flags.Add("Hidden zip data — the file physically holds $($hdr - $expected) more entries than its directory lists")
        }
    } catch { }
    if ($Stats.Malformed -gt 0) {
        $flags.Add("Malformed class files — $($Stats.Malformed) class(es) have a broken constant pool (anti-analysis trick)")
    }

    # ── nested archives ──
    if ($Stats.UndeclaredNested.Count -gt 0) {
        $flags.Add("Undeclared nested JAR — contains classes but the mod metadata does not declare it (hidden payload): $(Join-First $Stats.UndeclaredNested)")
    }
    $topNested = @($Tree.NestedNames | Where-Object { $_ -notmatch '!/' })
    foreach ($nn in $topNested) {
        $leaf = [System.IO.Path]::GetFileName($nn)
        if ($leaf -match '\.jar$' -and (Test-SuspiciousJarName -JarName $leaf)) {
            $flags.Add("Suspicious nested JAR — no version, unknown dependency: $leaf")
        }
    }
    if ($topNested.Count -eq 1 -and $Stats.OuterClasses -lt 3) {
        $flags.Add("Hollow shell — only $($Stats.OuterClasses) own class(es), wraps: $([System.IO.Path]::GetFileName($topNested[0]))")
    }

    # ── behaviour ──
    if ($execish -and $obfPct -ge 25) {
        $flags.Add("Runtime.exec() in obfuscated code — can run arbitrary OS commands")
    }
    if (($B -band [JarAnalysis]::BShell) -and $execish) {
        $sn = @($Stats.BehaviorNotes | Where-Object { $_ -like 'shell:*' })
        $flags.Add("Shell command execution — spawns system shells/downloaders ($(Join-First $sn 2))")
    }
    if ($B -band [JarAnalysis]::BDownload) {
        $flags.Add("HTTP file download — fetches and writes files from a remote server at runtime")
    }
    if ($B -band [JarAnalysis]::BExfil) {
        $flags.Add("HTTP POST exfiltration — sends system data to an external server")
    }
    if ($B -band [JarAnalysis]::BWebhook) {
        $wn = @($Stats.BehaviorNotes | Where-Object { $_ -like 'webhook:*' })
        $flags.Add("Webhook URL embedded — can report data to Discord/Telegram/Slack ($(Join-First $wn 2))")
    }
    if ($B -band [JarAnalysis]::BAttach) {
        $flags.Add("Attach API / agent loading — can inject code into a running JVM")
    }
    if (($B -band [JarAnalysis]::BDefine) -and $obfPct -ge 25) {
        $flags.Add("Dynamic class definition in obfuscated code — loads hidden classes at runtime")
    }
    if ($Stats.Executables.Count -gt 0) {
        $flags.Add("Embedded executable — $(Join-First $Stats.Executables)")
    }
    if ($Stats.JdkSquat.Count -gt 0) {
        $flags.Add("JDK namespace squatting — classes hidden under com.sun.* ($(Join-First $Stats.JdkSquat 2))")
    }

    # ── structure ──
    if ($total -ge 10 -and $obfPct -ge 25) {
        $flags.Add("Heavy obfuscation — $obfPct% of classes use single-letter path segments (a/b/c style)")
    }
    if ($numPct -ge 20) {
        $flags.Add("Numeric class names — $numPct% of classes have numeric-only names (e.g. 1234.class)")
    }
    if ($uniPct -ge 10) {
        $flags.Add("Unicode class names — $uniPct% of classes use non-ASCII characters")
    }

    $knownLegitModIds = @(
        "vmp-fabric","vmp","lithium","sodium","iris","fabric-api",
        "modmenu","ferrite-core","lazydfu","starlight","entityculling",
        "memoryleakfix","krypton","c2me-fabric","smoothboot-fabric",
        "immediatelyfast","noisium","threadtweak"
    )
    $dangerCount = @($flags | Where-Object {
        $_ -match "Runtime\.exec|HTTP file download|HTTP POST|Heavy obfuscation|Undeclared nested|Suspicious nested|Shell command|Webhook URL|Attach API"
    }).Count
    $outerModId = if ($Stats.ModIds.Count -gt 0) { [string]$Stats.ModIds[0] } else { "" }
    if ($outerModId -and ($knownLegitModIds -contains $outerModId) -and $dangerCount -gt 0) {
        $flags.Add("Fake mod identity — claims to be '$outerModId' but contains dangerous code")
    }
    return @($flags)
}

function Get-ObfFlags {
    param($Stats)
    $flags = [System.Collections.Generic.List[string]]::new()
    $t = [int]$Stats.TotalClass
    if ($t -lt 5) { return @() }

    $numPct  = Format-Pct $Stats.Numeric $t
    $uniPct  = Format-Pct $Stats.Unicode $t
    $fwPct   = Format-Pct $Stats.Fullwidth $t
    $jpPct   = Format-Pct $Stats.Japanese $t
    $s1Pct   = Format-Pct $Stats.SingleLetter $t
    $s2Pct   = Format-Pct $Stats.TwoLetter $t
    $gibPct  = Format-Pct $Stats.Gibberish $t
    $novPct  = Format-Pct $Stats.NoVowel $t
    $confPct = Format-Pct $Stats.Confusion $t

    if ($numPct -ge 20) { $flags.Add("Numeric class names — $numPct% of classes have numeric-only names") }
    if ($uniPct -ge 10) { $flags.Add("Unicode class names — $uniPct% of classes use non-ASCII characters") }
    if ($fwPct  -gt  0) { $flags.Add("Fullwidth Unicode class names — $fwPct% use ａｂｃ/ＡＢＣ/０１２ chars ($($Stats.Fullwidth) classes)") }
    if ($jpPct  -gt  0) { $flags.Add("Japanese obfuscation — $jpPct% use hiragana/katakana class names ($($Stats.Japanese) classes)") }
    if ($s1Pct  -ge 15) { $flags.Add("Single-letter class names — $s1Pct% ($($Stats.SingleLetter) classes)") }
    if ($s2Pct  -ge 20) { $flags.Add("Two-letter class names — $s2Pct% ($($Stats.TwoLetter) classes)") }
    if ($gibPct -ge  5 -and $Stats.Gibberish -ge 4) { $flags.Add("Gibberish class names — $gibPct% have no vowels / consonant clusters ($($Stats.Gibberish) classes)") }
    if ($novPct -ge  8) { $flags.Add("No-vowel class names — $novPct% ($($Stats.NoVowel) classes)") }
    if ($confPct -ge 3) { $flags.Add("Confusion-char names (Il1O0/_) — $confPct% ($($Stats.Confusion) classes)") }
    if ($Stats.SingleCharPkg -ge 6) { $flags.Add("Single-char package paths — $($Stats.SingleCharPkg) path segments like a/b/c") }
    if ($Stats.FwStrings -gt 0) {
        $flags.Add("Fullwidth strings in class content — $($Stats.FwStrings) occurrences (e.g. $(($Stats.FwExamples) -join ', '))")
    }
    foreach ($o in $Stats.Obfuscators) { $flags.Add("Known cheat obfuscator detected — $o") }
    return @($flags)
}

# One pass over one jar (and everything nested in it). Throws when the jar cannot be opened -> reported as SCAN FAILED, never as clean.
function Invoke-FullScan {
    param([string]$FilePath, [bool]$SkipDeep, [bool]$SkipObf)

    $tree = [ZipTree]::Open($FilePath, 67108864, 4, 536870912)
    try {
        $stats  = [JarAnalysis]::Run($tree, 67108864)
        $mod = $null; $bypass = @(); $obf = @()
        if (-not $SkipDeep) {
            $mod    = Get-ModResult -Tree $tree
            $bypass = @(Get-BypassFlags -Tree $tree -Stats $stats -FilePath $FilePath)
        }
        if (-not $SkipObf) { $obf = @(Get-ObfFlags -Stats $stats) }
        return [PSCustomObject]@{ Mod = $mod; Bypass = $bypass; Obf = $obf }
    } finally {
        $tree.Dispose()
    }
}
'@

$spinnerFrames = @("⣾","⣽","⣻","⢿","⡿","⣟","⣯","⣷")

function Invoke-Parallel {
    param(
        [object[]]$Items,
        [scriptblock]$Worker,
        $Shared,
        [string]$Label = "Working"
    )

    $results = New-Object object[] $Items.Count
    if ($Items.Count -eq 0) { return ,$results }

    $threads = [Math]::Max(2, [Math]::Min(16, [Environment]::ProcessorCount))
    $pool = [runspacefactory]::CreateRunspacePool(1, $threads)
    $pool.Open()

    $jobs = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($Worker).AddArgument($Items[$i]).AddArgument($Shared)
        $jobs.Add(@{ PS = $ps; Handle = $ps.BeginInvoke(); Index = $i })
    }

    $startTime = [DateTime]::UtcNow
    $timedOut  = $false
    $tick = 0
    while ($true) {
        $done = 0
        foreach ($j in $jobs) { if ($j.Handle.IsCompleted) { $done++ } }
        $spinner = $spinnerFrames[$tick % $spinnerFrames.Length]
        Write-Host "`r[$spinner] $($Label): $done/$($Items.Count)" -ForegroundColor Yellow -NoNewline
        if ($done -ge $jobs.Count) { break }
        if (([DateTime]::UtcNow - $startTime).TotalSeconds -gt $ScanTimeoutSec) { $timedOut = $true; break }
        $tick++
        Start-Sleep -Milliseconds 60
    }

    foreach ($j in $jobs) {
        if (-not $j.Handle.IsCompleted) {
            try { [void]$j.PS.BeginStop($null, $null) } catch { }
            $results[$j.Index] = [PSCustomObject]@{ Failed = $true; Error = "analysis timed out after $ScanTimeoutSec s (zip bomb or oversized jar?)" }
            continue
        }
        $failMsg = $null
        try {
            $out = $j.PS.EndInvoke($j.Handle)
            $results[$j.Index] = $out | Select-Object -Last 1
        } catch {
            $failMsg = $_.Exception.Message
            if ($_.Exception.InnerException) { $failMsg = $_.Exception.InnerException.Message }
        }
        if (-not $failMsg -and $null -eq $results[$j.Index] -and $j.PS.Streams.Error.Count -gt 0) {
            $failMsg = $j.PS.Streams.Error[0].ToString()
        }
        if ($failMsg) {
            $results[$j.Index] = [PSCustomObject]@{ Failed = $true; Error = $failMsg }
        }
        try { $j.PS.Dispose() } catch { }
    }
    if (-not $timedOut) { try { $pool.Close(); $pool.Dispose() } catch { } }

    Write-Host "`r$(' ' * 100)`r" -NoNewline
    return ,$results
}

$scanWorker = {
    param($item, $shared)
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        . ([scriptblock]::Create($shared.Code))

        $patternRegex   = $shared.PatternRegex
        $patternRegexCI = $shared.PatternRegexCI
        $fullwidthRegex = $shared.FullwidthRegex
        $cheatAscii     = $shared.CheatAscii
        $cheatWide      = $shared.CheatWide
        $fwCheatPool    = $shared.FwPool
        $foldNeedles    = $shared.FoldNeedles
        $foldOriginals  = $shared.FoldOriginals

        $r = Invoke-FullScan -FilePath $item.Path -SkipDeep ([bool]$item.SkipDeep) -SkipObf ([bool]$item.SkipObf)
        [PSCustomObject]@{ Name = $item.Name; Mod = $r.Mod; Bypass = @($r.Bypass); Obf = @($r.Obf) }
    } catch {
        [PSCustomObject]@{ Name = $item.Name; Failed = $true; Error = $_.Exception.Message }
    }
}

# One parallel job per jar (biggest files first); every job analyses the jar and all nested archives in a single pass
function Invoke-ScanParallel {
    param([object[]]$Items, [string]$Label = "Scanning (parallel)")
    $results = New-Object object[] $Items.Count
    if ($Items.Count -eq 0) { return ,$results }

    $order = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $size = 0
        try { $size = (Get-Item -LiteralPath $Items[$i].Path -ErrorAction Stop).Length } catch { }
        $order.Add(@{ Idx = $i; Size = $size })
    }
    $ordered = @($order | Sort-Object { $_.Size } -Descending)
    $jobs = @(foreach ($o in $ordered) {
        $it = $Items[$o.Idx]
        @{ Path = $it.Path; Name = $it.Name; SkipDeep = [bool]$it.SkipDeep; SkipObf = [bool]$it.SkipObf }
    })
    $jr = Invoke-Parallel -Items $jobs -Worker $scanWorker -Shared $shared -Label $Label

    for ($k = 0; $k -lt $ordered.Count; $k++) {
        $i = $ordered[$k].Idx
        $r = $jr[$k]
        if (-not $r -or $r.Failed) {
            $msg = if ($r -and $r.Error) { $r.Error } else { "no result returned" }
            $results[$i] = [PSCustomObject]@{ Name = $Items[$i].Name; Failed = $true; Error = $msg }
            continue
        }
        $results[$i] = [PSCustomObject]@{ Name = $Items[$i].Name; Mod = $r.Mod; Bypass = @($r.Bypass); Obf = @($r.Obf) }
    }
    return ,$results
}

$megaWorker = {
    param($item, $shared)
    try {
        $r = Invoke-RestMethod -Uri "https://megabase.vercel.app/api/query?hash=$($item.Hash)" -Method Get -UseBasicParsing -TimeoutSec 10 -ErrorAction Stop
        if (-not $r.error) { return $r.data }
    } catch { }
    return $null
}

function Get-FileSHA1 {
    param([string]$Path)
    try {
        $sha = [System.Security.Cryptography.SHA1]::Create()
        $fs  = [System.IO.File]::OpenRead($Path)
        try { $bytes = $sha.ComputeHash($fs) } finally { $fs.Dispose(); $sha.Dispose() }
        return ([BitConverter]::ToString($bytes) -replace '-', '').ToLower()
    } catch { return $null }
}

function Get-HostFromUrl {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
    $Url = $Url.Trim()
    try {
        $u = [System.Uri]$Url
        if ($u.Host) { return ($u.Host -replace '^www\.', '') }
    } catch { }
    if ($Url -match '^(?:[a-zA-Z][a-zA-Z0-9+.\-]*://)?(?:www\.)?([^/:?#\s]+\.[^/:?#\s]+)') { return $matches[1] }
    return $null
}

$SourceSites = @{
    "mediafire.com"           = "MediaFire"
    "discord.com"             = "Discord"
    "discordapp.com"          = "Discord"
    "discordapp.net"          = "Discord"
    "discord.gg"              = "Discord"
    "dropbox.com"             = "Dropbox"
    "dropboxusercontent.com"  = "Dropbox"
    "drive.google.com"        = "Google Drive"
    "drive.usercontent.google.com" = "Google Drive"
    "docs.google.com"         = "Google Drive"
    "mega.nz"                 = "MEGA"
    "mega.co.nz"              = "MEGA"
    "mega.io"                 = "MEGA"
    "github.com"              = "GitHub"
    "githubusercontent.com"   = "GitHub"
    "gitlab.com"              = "GitLab"
    "modrinth.com"            = "Modrinth"
    "curseforge.com"          = "CurseForge"
    "forgecdn.net"            = "CurseForge"
    "planetminecraft.com"     = "Planet Minecraft"
    "sourceforge.net"         = "SourceForge"
    "gofile.io"               = "GoFile"
    "pixeldrain.com"          = "Pixeldrain"
    "catbox.moe"              = "Catbox"
    "workupload.com"          = "Workupload"
    "sendspace.com"           = "Sendspace"
    "transfer.sh"             = "transfer.sh"
    "file.io"                 = "file.io"
    "1drv.ms"                 = "OneDrive"
    "onedrive.live.com"       = "OneDrive"
    "sharepoint.com"          = "OneDrive"
    "telegram.org"            = "Telegram"
    "telegram.me"             = "Telegram"
    "t.me"                    = "Telegram"
    "telesco.pe"              = "Telegram"
    "youtube.com"             = "YouTube"
    "youtu.be"                = "YouTube"
    "vk.com"                  = "VK"
    "reddit.com"              = "Reddit"
    "archive.org"             = "Internet Archive"
    "anydesk.com"             = "AnyDesk"
    "doomsdayclient.com"      = "DoomsdayClient"
    "prestigeclient.vip"      = "PrestigeClient"
    "198macros.com"           = "198Macros"
    "dqrkis.xyz"              = "Dqrkis"
    "baulooprac.xyz"          = "BauloopRac"
}

function Get-SiteLabel {
    param([string]$HostName)
    if ([string]::IsNullOrWhiteSpace($HostName)) { return $null }
    $h = $HostName.ToLower()
    foreach ($k in $SourceSites.Keys) {
        if ($h -eq $k -or $h.EndsWith(".$k")) { return $SourceSites[$k] }
    }
    return $null
}

function Limit-Text {
    param([string]$Text, [int]$Max = 90)
    if ($Text.Length -gt $Max) { return $Text.Substring(0, $Max - 3) + "..." }
    return $Text
}

function Get-DownloadInfo {
    param([string]$Path)

    $zoneData = $null
    try { $zoneData = Get-Content -Raw -Stream Zone.Identifier -LiteralPath $Path -ErrorAction Stop } catch { }
    if (-not $zoneData) { return $null }

    $zoneId = $null; $hostUrl = $null; $refUrl = $null
    if ($zoneData -match "(?m)^ZoneId=(\d+)")     { $zoneId  = [int]$matches[1] }
    if ($zoneData -match "(?m)^HostUrl=(.+)$")     { $hostUrl = $matches[1].Trim() }
    if ($zoneData -match "(?m)^ReferrerUrl=(.+)$") { $refUrl  = $matches[1].Trim() }

    $hostName = Get-HostFromUrl $hostUrl
    $refName  = Get-HostFromUrl $refUrl

    $label = Get-SiteLabel $hostName
    if (-not $label) { $label = Get-SiteLabel $refName }
    if (-not $label) {
        if     ($hostName)      { $label = $hostName }
        elseif ($refName)       { $label = $refName }
        elseif ($zoneId -eq 3)  { $label = "Internet (URL not saved)" }
        else                    { $label = "Unknown origin" }
    }

    $via = $null
    if ($refName -and $refName -ne $hostName) {
        $refLabel = Get-SiteLabel $refName
        if (-not $refLabel) { $refLabel = $refName }
        if ($refLabel -ne $label) { $via = $refLabel }
    }
    $display = if ($via) { "$label (via $via)" } else { $label }

    return [PSCustomObject]@{
        Display     = $display
        Label       = $label
        HostUrl     = $hostUrl
        ReferrerUrl = $refUrl
        ZoneId      = $zoneId
        Method      = "Zone.Identifier"
        MoreUrls    = @()
    }
}

$trustedSourceDomains = @("baulooprac.xyz")

function Test-TrustedSource {
    param([string]$Path)
    $info = Get-DownloadInfo -Path $Path
    if (-not $info) { return $false }
    foreach ($u in @($info.HostUrl, $info.ReferrerUrl)) {
        $hn = Get-HostFromUrl $u
        if (-not $hn) { continue }
        $hn = $hn.ToLower()
        foreach ($d in $trustedSourceDomains) {
            if ($hn -eq $d -or $hn.EndsWith(".$d")) { return $true }
        }
    }
    return $false
}

function New-SourceInfo {
    param([string[]]$Urls, [string]$Method)
    $labels = [System.Collections.Generic.List[string]]::new()
    $clean  = @($Urls | Where-Object { $_ })
    foreach ($u in $clean) {
        $h = Get-HostFromUrl $u
        $l = Get-SiteLabel $h
        if (-not $l) { $l = $h }
        if ($l -and -not $labels.Contains($l)) { $labels.Add($l) }
    }
    $display = if ($labels.Count -gt 0) { (@($labels) | Select-Object -First 3) -join ", " } else { "Unknown origin" }
    return [PSCustomObject]@{
        Display     = $display
        Method      = $Method
        HostUrl     = ($clean | Select-Object -First 1)
        ReferrerUrl = $null
        MoreUrls    = @($clean | Select-Object -Skip 1 -First 2)
    }
}

function Read-FileShared {
    param([string]$Path)
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        try {
            $ms = New-Object System.IO.MemoryStream
            $fs.CopyTo($ms)
            return $ms.ToArray()
        } finally { $fs.Dispose() }
    } catch { return $null }
}

function Get-BrowserHistoryFiles {
    $local = $env:LOCALAPPDATA
    $roam  = $env:APPDATA
    $roots = @(
        @{ Name = "Chrome";   Path = "$local\Google\Chrome\User Data" },
        @{ Name = "Edge";     Path = "$local\Microsoft\Edge\User Data" },
        @{ Name = "Brave";    Path = "$local\BraveSoftware\Brave-Browser\User Data" },
        @{ Name = "Vivaldi";  Path = "$local\Vivaldi\User Data" },
        @{ Name = "Opera";    Path = "$roam\Opera Software\Opera Stable" },
        @{ Name = "Opera GX"; Path = "$roam\Opera Software\Opera GX Stable" }
    )
    $files = [System.Collections.Generic.List[object]]::new()
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r.Path -PathType Container)) { continue }
        $direct = Join-Path $r.Path "History"
        if (Test-Path -LiteralPath $direct -PathType Leaf) {
            $files.Add([PSCustomObject]@{ Browser = $r.Name; Path = $direct })
        }
        foreach ($d in @(Get-ChildItem -LiteralPath $r.Path -Directory -ErrorAction SilentlyContinue |
                         Where-Object { $_.Name -eq "Default" -or $_.Name -like "Profile *" })) {
            $h = Join-Path $d.FullName "History"
            if (Test-Path -LiteralPath $h -PathType Leaf) {
                $files.Add([PSCustomObject]@{ Browser = $r.Name; Path = $h })
            }
        }
    }
    $ffRoot = "$roam\Mozilla\Firefox\Profiles"
    if (Test-Path -LiteralPath $ffRoot -PathType Container) {
        foreach ($d in @(Get-ChildItem -LiteralPath $ffRoot -Directory -ErrorAction SilentlyContinue)) {
            $pl = Join-Path $d.FullName "places.sqlite"
            if (Test-Path -LiteralPath $pl -PathType Leaf) {
                $files.Add([PSCustomObject]@{ Browser = "Firefox"; Path = $pl })
            }
        }
    }
    return $files
}

function Find-UrlsForFile {
    param([string]$Text, [string]$FileName, [int]$Max = 5)

    $urls    = [System.Collections.Generic.List[string]]::new()
    $needles = @($FileName)
    $esc = [uri]::EscapeDataString($FileName)
    if ($esc -ne $FileName) { $needles += $esc }

    foreach ($needle in $needles) {
        $pos = 0
        while ($urls.Count -lt $Max) {
            $i = $Text.IndexOf($needle, $pos, [System.StringComparison]::OrdinalIgnoreCase)
            if ($i -lt 1) { break }
            $pos = $i + $needle.Length

            if ($Text[$i - 1] -ne '/') { continue }

            $endPos = $i + $needle.Length
            if ($endPos -lt $Text.Length) {
                $nx = [int]$Text[$endPos]
                if ($nx -ge 33 -and $nx -le 126 -and $nx -ne 63 -and $nx -ne 35 -and $nx -ne 38) { continue }
            }

            $startLimit = [Math]::Max(0, $i - 600)
            $seg = $Text.Substring($startLimit, $i - $startLimit)
            $hs  = [Math]::Max($seg.LastIndexOf("https://"), $seg.LastIndexOf("http://"))
            if ($hs -lt 0) { continue }

            $urlStart = $startLimit + $hs
            $mid = $Text.Substring($urlStart, $i - $urlStart)
            if ($mid -match '[^\x21-\x7E]') { continue }

            $j = $endPos
            $limit = [Math]::Min($Text.Length, $endPos + 300)
            while ($j -lt $limit) {
                $c = [int]$Text[$j]
                if ($c -lt 33 -or $c -gt 126) { break }
                $j++
            }
            $url = $Text.Substring($urlStart, $j - $urlStart)
            if (-not $urls.Contains($url)) { $urls.Add($url) }
        }
    }
    return @($urls)
}

function Find-BrowserHistoryUrls {
    param([string[]]$Names)

    $found = @{}
    foreach ($n in $Names) { $found[$n] = [System.Collections.Generic.List[object]]::new() }
    if ($Names.Count -eq 0) { return $found }

    $enc = [System.Text.Encoding]::GetEncoding(28591)
    foreach ($h in (Get-BrowserHistoryFiles)) {
        $paths = @($h.Path)
        if ($h.Path -like "*places.sqlite") { $paths += ($h.Path + "-wal") }
        foreach ($pth in $paths) {
            if (-not (Test-Path -LiteralPath $pth -PathType Leaf)) { continue }
            $bytes = Read-FileShared -Path $pth
            if (-not $bytes) { continue }
            $text  = $enc.GetString($bytes)
            $bytes = $null
            foreach ($n in $Names) {
                foreach ($u in (Find-UrlsForFile -Text $text -FileName $n)) {
                    $found[$n].Add([PSCustomObject]@{ Browser = $h.Browser; Url = $u })
                }
            }
            $text = $null
        }
    }
    return $found
}

function Get-LauncherSources {
    param([string]$ModsPath)

    $map    = @{}
    $parent = $null
    try { $parent = [System.IO.Path]::GetDirectoryName($ModsPath.TrimEnd('\','/')) } catch { }

    if ($parent) {
        $cf = Join-Path $parent "minecraftinstance.json"
        if (Test-Path -LiteralPath $cf -PathType Leaf) {
            try {
                Add-Type -AssemblyName System.Web.Extensions
                $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
                $ser.MaxJsonLength = [int]::MaxValue
                $j = $ser.DeserializeObject([System.IO.File]::ReadAllText($cf))
                foreach ($a in @($j["installedAddons"])) {
                    $fn  = $a["fileNameOnDisk"]
                    $url = $null
                    $f   = $a["installedFile"]
                    if ($f) {
                        if (-not $fn) { $fn = $f["fileName"] }
                        $url = $f["downloadUrl"]
                    }
                    $id = $a["addonID"]
                    if (-not $url -and $id) { $url = "https://www.curseforge.com/projects/$id" }
                    if ($fn -and $url) {
                        $map[([string]$fn).ToLower()] = @{ Url = [string]$url; Method = "CurseForge instance data" }
                    }
                }
            } catch { }
        }
    }

    $dirs = @((Join-Path $ModsPath ".index"))
    if ($parent) { $dirs += (Join-Path $parent ".index") }
    foreach ($dir in $dirs) {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter *.pw.toml -ErrorAction SilentlyContinue)) {
            try {
                $t = [System.IO.File]::ReadAllText($f.FullName)
                if ($t -match '(?m)^\s*filename\s*=\s*"([^"]+)"') { $fn = $matches[1] } else { continue }
                $url = $null
                if     ($t -match '(?s)\[download\].*?\burl\s*=\s*"([^"]+)"') { $url = $matches[1] }
                elseif ($t -match '(?m)^\s*mod-id\s*=\s*"([^"]+)"')           { $url = "https://modrinth.com/mod/$($matches[1])" }
                elseif ($t -match '(?m)^\s*project-id\s*=\s*(\d+)')           { $url = "https://www.curseforge.com/projects/$($matches[1])" }
                if ($url) { $map[$fn.ToLower()] = @{ Url = $url; Method = "Launcher index (.pw.toml)" } }
            } catch { }
        }
    }
    return $map
}

function Resolve-UnknownSources {
    param($Unknown, [string]$ModsPath)

    $result  = @{}
    $pending = [System.Collections.Generic.List[string]]::new()

    foreach ($mod in $Unknown) {
        $info = Get-DownloadInfo -Path $mod.FilePath
        if ($info) { $result[$mod.FileName] = $info } else { $pending.Add($mod.FileName) }
    }

    if ($pending.Count -gt 0) {
        $lm = Get-LauncherSources -ModsPath $ModsPath
        foreach ($n in @($pending)) {
            $k = $n.ToLower()
            if ($lm.ContainsKey($k)) {
                $result[$n] = New-SourceInfo -Urls @($lm[$k].Url) -Method $lm[$k].Method
                [void]$pending.Remove($n)
            }
        }
    }

    if ($pending.Count -gt 0) {
        $hist = Find-BrowserHistoryUrls -Names @($pending)
        foreach ($n in @($pending)) {
            $hits = @($hist[$n])
            if ($hits.Count -gt 0) {
                $urls     = @($hits | ForEach-Object { $_.Url } | Select-Object -Unique)
                $browsers = (@($hits | ForEach-Object { $_.Browser } | Select-Object -Unique)) -join ", "
                $result[$n] = New-SourceInfo -Urls $urls -Method "Browser history ($browsers)"
            }
        }
    }
    return $result
}

function Expand-Members {
    param($Node)
    foreach ($e in @($Node)) {
        if ($null -eq $e) { continue }
        if ($e -is [System.Array]) { Expand-Members -Node $e }
        elseif ($e.PSObject.Properties['team_id']) { $e }
    }
}

function Get-ModrinthBulk {
    param([string[]]$Hashes)

    $map = @{}
    if (-not $Hashes -or $Hashes.Count -eq 0) { return $map }
    $headers = @{ "User-Agent" = "MeowModAnalyzer/3.0" }

    try {
        $body = '{"hashes":[' + (($Hashes | ForEach-Object { '"' + $_ + '"' }) -join ',') + '],"algorithm":"sha1"}'
        $versions = Invoke-RestMethod -Uri "https://api.modrinth.com/v2/version_files" -Method Post -Body $body `
            -ContentType "application/json" -Headers $headers -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
    } catch {
        Write-Host "   ⚠️  Modrinth unreachable — no database info, every jar is scanned in full" -ForegroundColor DarkYellow
        return $map
    }

    $hashToVersion = @{}
    foreach ($p in $versions.PSObject.Properties) {
        if ($p.Value.project_id) { $hashToVersion[$p.Name.ToLower()] = $p.Value }
    }
    if ($hashToVersion.Count -eq 0) { return $map }

    $projectIds = @($hashToVersion.Values | ForEach-Object { $_.project_id } | Select-Object -Unique)
    $projects = @{}
    for ($i = 0; $i -lt $projectIds.Count; $i += 100) {
        $chunk = $projectIds[$i..([Math]::Min($i + 99, $projectIds.Count - 1))]
        $idsJson = '[' + (($chunk | ForEach-Object { '"' + $_ + '"' }) -join ',') + ']'
        try {
            $resp = Invoke-RestMethod -Uri ("https://api.modrinth.com/v2/projects?ids=" + [uri]::EscapeDataString($idsJson)) `
                -Method Get -Headers $headers -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
            foreach ($pr in @($resp)) { $projects[$pr.id] = $pr }
        } catch { }
    }

    # authors (best effort): project team -> owner username
    $teamText = @{}
    try {
        $teamIds = @($projects.Values | ForEach-Object { $_.team } | Where-Object { $_ } | Select-Object -Unique)
        for ($i = 0; $i -lt $teamIds.Count; $i += 50) {
            $chunk = $teamIds[$i..([Math]::Min($i + 49, $teamIds.Count - 1))]
            $idsJson = '[' + (($chunk | ForEach-Object { '"' + $_ + '"' }) -join ',') + ']'
            $resp = Invoke-RestMethod -Uri ("https://api.modrinth.com/v2/teams?ids=" + [uri]::EscapeDataString($idsJson)) `
                -Method Get -Headers $headers -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
            $members = @(Expand-Members -Node $resp)
            foreach ($grp in ($members | Group-Object team_id)) {
                $owner = $grp.Group | Where-Object { $_.role -eq 'Owner' } | Select-Object -First 1
                if (-not $owner) { $owner = $grp.Group | Select-Object -First 1 }
                $name = [string]$owner.user.username
                if ($name) {
                    if ($grp.Count -gt 1) { $name += " (+$($grp.Count - 1))" }
                    $teamText[$grp.Name] = $name
                }
            }
        }
    } catch { }

    foreach ($h in $hashToVersion.Keys) {
        $ver  = $hashToVersion[$h]
        $pid2 = $ver.project_id
        if ($projects.ContainsKey($pid2)) {
            $pr = $projects[$pid2]
            $sha512 = @($ver.files | ForEach-Object { $_.hashes.sha512 } | Where-Object { $_ } | ForEach-Object { ([string]$_).ToLower() })
            $authors = $teamText[[string]$pr.team]
            $info = [PSCustomObject]@{
                Source = "Modrinth"; Downloads = $pr.downloads; Followers = $pr.followers
                Published = $pr.published; Updated = $pr.updated
                Version = $ver.version_number; VersionDate = $ver.date_published
                Authors = $authors; Url = "https://modrinth.com/project/$($pr.slug)"
            }
            $map[$h] = @{ Id = $pr.id; Name = $pr.title; Slug = $pr.slug; Downloads = $pr.downloads; Sha512 = $sha512; Info = $info }
        }
    }
    return $map
}

function Get-ModrinthUserProjectIds {
    param([string]$User)
    $ids = [System.Collections.Generic.HashSet[string]]::new()
    try {
        $resp = Invoke-RestMethod -Uri "https://api.modrinth.com/v2/user/$User/projects" -Method Get `
            -Headers @{ "User-Agent" = "MeowModAnalyzer/2.0" } -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
        foreach ($pr in @($resp)) { if ($pr.id) { [void]$ids.Add([string]$pr.id) } }
    } catch { }
    return ,$ids
}

function Split-JvmArgs {
    param([string]$Cmd)
    $out = [System.Collections.Generic.List[string]]::new()
    $cur = $null
    foreach ($tm in [regex]::Matches($Cmd, '(?:[^\s"]+|"[^"]*")+')) {
        $t = $tm.Value
        if ($t.StartsWith('-')) {
            if ($null -ne $cur) { $out.Add($cur) }
            $cur = $t
        } elseif ($null -ne $cur -and $cur -match '^(--[A-Za-z][\w.\-]*|-cp|-classpath|-jar|-p)$') {
            $out.Add("$cur $t")
            $cur = $null
        } else {
            if ($null -ne $cur) { $out.Add($cur); $cur = $null }
            $out.Add($t)
        }
    }
    if ($null -ne $cur) { $out.Add($cur) }
    return @($out)
}

function Write-Wrapped {
    param([string]$Text, [int]$Indent = 6, [ConsoleColor]$Color = 'White', [switch]$Inline)
    $Text = Format-Safe $Text
    $w = 120
    try { $w = $Host.UI.RawUI.WindowSize.Width } catch { }
    if ($w -lt 40) { $w = 120 }
    $chunk = [Math]::Max(20, $w - $Indent - 2)
    $pad = ' ' * $Indent
    for ($i = 0; $i -lt $Text.Length; $i += $chunk) {
        $len = [Math]::Min($chunk, $Text.Length - $i)
        $line = $Text.Substring($i, $len)
        if ($i -eq 0 -and $Inline) { Write-Host $line -ForegroundColor $Color }
        else { Write-Host ($pad + $line) -ForegroundColor $Color }
    }
    if ($Text.Length -eq 0) { Write-Host "" }
}

function Read-YesNo {
    param([string]$Question)
    while ($true) {
        $a = (Read-Host $Question).Trim()
        if ($a -match '^(y|yes|s|si|sì)$') { return $true }
        if ($a -match '^(n|no)$')          { return $false }
        Write-Host "  Please answer Y or N." -ForegroundColor DarkYellow
    }
}

function Get-TextHits {
    param([string]$Text)
    $hits = [System.Collections.Generic.HashSet[string]]::new()
    $folded = [TextFold]::Fold($Text)
    foreach ($src in @($Text, $folded)) {
        foreach ($m in $patternRegex.Matches($src)) { [void]$hits.Add($m.Value) }
        if ($patternRegexCI) { foreach ($m in $patternRegexCI.Matches($src)) { [void]$hits.Add($m.Value) } }
    }
    foreach ($s in $cheatAscii) { if ($Text.Contains($s)) { [void]$hits.Add($s) } }
    foreach ($s in $cheatWide)  { if ($Text.Contains($s)) { [void]$hits.Add($s) } }
    for ($fi = 0; $fi -lt $foldNeedles.Length; $fi++) { if ($folded.Contains($foldNeedles[$fi])) { [void]$hits.Add($foldOriginals[$fi]) } }
    return @($hits | Sort-Object)
}

function Get-MinecraftJavaTargets {
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($p in (Get-JavaProcesses)) {
        $raw = Get-ProcessCommandLine -ProcId $p.ProcessId -Known $p.CommandLine
        $cmd = $null
        if ($raw) {
            $cmd = Expand-ArgFiles -Cmd $raw
            if ($cmd -notmatch $script:McMarkers) { continue }
        }
        $list.Add([PSCustomObject]@{
            Pid     = [int]$p.ProcessId
            Name    = $p.Name
            Start   = $p.CreationDate
            Cmd     = $cmd
            Version = $(if ($cmd) { Get-ArgValue -Cmd $cmd -Name '--version' })
            GameDir = $(if ($cmd) { Get-ArgValue -Cmd $cmd -Name '--gameDir' })
        })
    }
    return @($list | Sort-Object Start -Descending)
}

function Select-JavaTargets {
    $t = @(Get-MinecraftJavaTargets)
    if ($t.Count -eq 0) {
        Write-Host "  No running Minecraft/Java process found." -ForegroundColor DarkYellow
        return @()
    }
    if ($t.Count -eq 1) {
        Write-Host "  Using $($t[0].Name) PID $($t[0].Pid)" -ForegroundColor Green
        return $t
    }
    Write-Host "  Multiple Minecraft instances found:" -ForegroundColor Yellow
    for ($i = 0; $i -lt $t.Count; $i++) {
        $x   = $t[$i]
        $ver = if ($x.Version) { ", version $($x.Version)" } else { "" }
        Write-Host "    [$($i + 1)] PID $($x.Pid)" -ForegroundColor White -NoNewline
        Write-Host "  (started $($x.Start)$ver)" -ForegroundColor DarkGray
        if ($x.GameDir) { Write-Host "        $($x.GameDir)" -ForegroundColor DarkGray }
    }
    $sel = (Read-Host "  Select [1-$($t.Count)] (comma separated), A = all (Enter = all)").Trim()
    if (-not $sel -or $sel -match '^(a|all)$') { return $t }
    $picked = [System.Collections.Generic.List[object]]::new()
    foreach ($part in ($sel -split '[,\s]+')) {
        $n = 0
        if ([int]::TryParse($part, [ref]$n) -and $n -ge 1 -and $n -le $t.Count -and -not $picked.Contains($t[$n - 1])) {
            $picked.Add($t[$n - 1])
        }
    }
    if ($picked.Count -eq 0) {
        Write-Host "  Invalid selection, using all instances." -ForegroundColor DarkYellow
        return $t
    }
    return @($picked)
}

function Invoke-JvmScan {
    param($Targets)
    $results = [System.Collections.Generic.List[object]]::new()

    $relevantPatterns = @(
        "-javaagent*", "-agentpath*", "-agentlib*", "-Xbootclasspath*",
        "-Dfabric.addMods*", "-Dloader.addMods*",
        "-Dfabric.gameJarPath*", "-Dloader.gameJarPath*",
        "-Djava.library.path*", "-Djna.boot.library.path*",
        "-Djdk.attach.allowAttachSelf*", "--tweakClass*", "--launchTarget*"
    )

    # JVM options can also arrive through environment variables: they apply to every Java process and never show up on the command line
    $seenEnv = @{}
    foreach ($scope in 'Process', 'User', 'Machine') {
        foreach ($vn in 'JAVA_TOOL_OPTIONS', '_JAVA_OPTIONS', 'JDK_JAVA_OPTIONS', 'JAVA_OPTIONS') {
            $val = $null
            try { $val = [Environment]::GetEnvironmentVariable($vn, $scope) } catch { }
            if (-not $val -or $seenEnv.ContainsKey("$vn=$val")) { continue }
            $seenEnv["$vn=$val"] = $true
            $evil = [bool]($val -match '-javaagent|-agentpath|-agentlib|-Xbootclasspath|allowAttachSelf')
            $eh = @(Get-TextHits -Text $val)
            $col = if ($evil -or $eh.Count -gt 0) { "Red" } else { "Yellow" }
            $dsc = "JVM options injected through the $scope environment variable $vn (applies to every Java process)"
            if ($eh.Count -gt 0) { $dsc += "; matches known cheat patterns: $($eh -join ', ')" }
            $results.Add([PSCustomObject]@{ Pid = "env"; Name = "Environment variables"; Arg = "$vn=$val"; Color = $col; Issue = $true; Desc = $dsc })
        }
    }

    foreach ($proc in $Targets) {
        if (-not $proc.Cmd) {
            $results.Add([PSCustomObject]@{
                Pid = $proc.Pid; Name = $proc.Name; Arg = $null
                Color = "DarkYellow"; Issue = $false; Desc = "CommandLine not accessible (run PowerShell as admin)"
            })
            continue
        }

        foreach ($arg in (Split-JvmArgs -Cmd $proc.Cmd)) {
            if (-not $arg) { continue }
            # never scan or print credentials
            if ($arg -match '^--(accessToken|clientId|xuid|uuid|session)\b') { continue }

            if ($arg -match '^(-cp|-classpath|--class-path)\s+(.*)$') {
                foreach ($seg in ($matches[2] -split ';')) {
                    $seg = $seg.Trim().Trim('"')
                    if (-not $seg) { continue }
                    $h = @(Get-TextHits -Text $seg)
                    if ($h.Count -gt 0) {
                        $results.Add([PSCustomObject]@{
                            Pid = $proc.Pid; Name = $proc.Name; Arg = "[classpath] $seg"
                            Color = "Red"; Issue = $true; Desc = "matches known cheat patterns: $($h -join ', ')"
                        })
                    }
                }
                continue
            }

            $isRelevant = [bool]($relevantPatterns | Where-Object { $arg -like $_ })
            $color = "Gray"; $desc = ""
            if ($isRelevant) {
                switch -Wildcard ($arg) {
                    "-javaagent*"                   { $color = "Red";    $desc = "agent injected at JVM level"; break }
                    "-agentpath*"                   { $color = "Red";    $desc = "native agent loaded at JVM level"; break }
                    "-agentlib*"                    { $color = "Red";    $desc = "native agent library loaded at JVM level"; break }
                    "-Djdk.attach.allowAttachSelf*" { $color = "Red";    $desc = "allows runtime self-attach injection"; break }
                    "-Xbootclasspath*"              { $color = "Yellow"; $desc = "modifies the JVM boot classpath"; break }
                    "-Dfabric.addMods*"             { $color = "Yellow"; $desc = "loads mods from outside the mods folder"; break }
                    "-Dloader.addMods*"             { $color = "Yellow"; $desc = "loads mods from outside the mods folder"; break }
                    "-Dfabric.gameJarPath*"         { $color = "Yellow"; $desc = "custom game jar path"; break }
                    "-Dloader.gameJarPath*"         { $color = "Yellow"; $desc = "custom game jar path"; break }
                    "-Djava.library.path*"          { $color = "Cyan";   $desc = "native libraries path"; break }
                    "-Djna.boot.library.path*"      { $color = "Cyan";   $desc = "native libraries path"; break }
                }
            }

            $hits = @(Get-TextHits -Text $arg)
            if ($hits.Count -gt 0) {
                $color = "Red"
                $m = "matches known cheat patterns: $($hits -join ', ')"
                $desc = if ($desc) { "$desc; $m" } else { $m }
            }

            if (-not $isRelevant -and $hits.Count -eq 0) { continue }

            $results.Add([PSCustomObject]@{
                Pid = $proc.Pid; Name = $proc.Name; Arg = $arg
                Color = $color; Issue = ($color -in @("Red", "Yellow")); Desc = $desc
            })
        }
    }
    return $results
}

function Invoke-HandleScan {
    param($Targets)
    $helperOk = $true
    try { Initialize-HandleHelper } catch { $helperOk = $false }
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($t in $Targets) {
        Write-Host "   Reading handles of $($t.Name) PID $($t.Pid)..." -ForegroundColor DarkGray
        if (-not $helperOk) {
            $out.Add([PSCustomObject]@{ Pid = $t.Pid; Name = $t.Name; Paths = @(); Diag = "handle helper could not be compiled" })
            continue
        }
        [HandleHelper]::Diag = ''
        $paths = @()
        try { $paths = @([HandleHelper]::GetFilePaths([int]$t.Pid, 120000)) } catch { }
        $out.Add([PSCustomObject]@{
            Pid   = $t.Pid
            Name  = $t.Name
            Paths = @($paths | Where-Object { $_ })
            Diag  = [HandleHelper]::Diag
        })
    }
    return $out
}

function Test-WhitelistedHash {
    param([string]$Path, [string]$Sha1)
    if (-not $Sha1 -or -not $WhitelistedJars.ContainsKey($Sha1.ToLower())) { return $false }
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $fs  = [System.IO.File]::OpenRead($Path)
        try { $b = $sha.ComputeHash($fs) } finally { $fs.Dispose(); $sha.Dispose() }
        $h256 = ([BitConverter]::ToString($b) -replace '-', '').ToLower()
        return ($h256 -eq $WhitelistedJars[$Sha1.ToLower()])
    } catch { return $false }
}

# Strips control / bidi / zero-width characters so a crafted file name or path cannot rewrite the console output
function Format-Safe {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $sb = [System.Text.StringBuilder]::new($Text.Length)
    foreach ($ch in $Text.ToCharArray()) {
        $c = [int]$ch
        if ($c -lt 0x20 -or $c -eq 0x7F -or ($c -ge 0x80 -and $c -le 0x9F) -or ($c -ge 0x200B -and $c -le 0x200F) -or
            ($c -ge 0x202A -and $c -le 0x202E) -or ($c -ge 0x2066 -and $c -le 0x2069) -or $c -eq 0xFEFF) {
            [void]$sb.Append(('<U+{0:X4}>' -f $c))
        } else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}

function Get-RelName {
    param([string]$Path, [string]$Root)
    if ($Root -and $Path.StartsWith($Root, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $Path.Substring($Root.Length).TrimStart('\', '/')
    }
    return $Path
}

function ConvertTo-DateText {
    param($Value)
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    try {
        if ($Value -is [datetime]) { return $Value.ToString('yyyy-MM-dd') }
        if ($Value -is [ValueType] -and $Value -isnot [bool]) {
            $n = [double]$Value
            if ($n -gt 1e11) { return ([datetime]'1970-01-01').AddMilliseconds($n).ToString('yyyy-MM-dd') }
            if ($n -gt 1e8)  { return ([datetime]'1970-01-01').AddSeconds($n).ToString('yyyy-MM-dd') }
        }
        $d = [datetime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
        return $d.ToString('yyyy-MM-dd')
    } catch {
        $s = [string]$Value
        if ($s.Length -ge 10) { return $s.Substring(0, 10) }
        return $s
    }
}

function ConvertTo-Int64Safe {
    param($Value)
    if ($null -eq $Value) { return $null }
    try { return [int64]([string]$Value -replace '[,\s]', '') } catch { return $null }
}

function Get-InfoLine {
    param($Info)
    if (-not $Info) { return $null }
    $p = [System.Collections.Generic.List[string]]::new()
    if ($Info.Source) { $p.Add([string]$Info.Source) }
    if ($null -ne $Info.Downloads) { $p.Add(('{0:N0} downloads' -f [int64]$Info.Downloads)) }
    if ($null -ne $Info.Followers) { $p.Add(('{0:N0} followers' -f [int64]$Info.Followers)) }
    if ($Info.Version) {
        $v = "v$($Info.Version)"
        $vd = ConvertTo-DateText $Info.VersionDate
        if ($vd) { $v += " ($vd)" }
        $p.Add($v)
    }
    $pub = ConvertTo-DateText $Info.Published
    if ($pub) { $p.Add("published $pub") }
    $upd = ConvertTo-DateText $Info.Updated
    if ($upd) { $p.Add("updated $upd") }
    if ($Info.Authors) { $p.Add("by $($Info.Authors)") }
    return (Format-Safe ($p -join '  ·  '))
}

function Find-InfoProp {
    param($Props, [string]$Regex)
    foreach ($k in $Props.Keys) {
        if ($k -match $Regex) {
            $v = $Props[$k]
            if ($null -eq $v) { continue }
            if ($v -is [System.Array]) {
                $j = (@($v | Where-Object { $_ -is [string] -or $_ -is [ValueType] }) -join ', ')
                if ($j) { return $j }
            } elseif (($v -is [string] -or $v -is [ValueType]) -and "$v" -ne '') { return $v }
        }
    }
    return $null
}

# Megabase's response fields are not documented: read whatever matches, show nothing that is missing
function New-MegabaseInfo {
    param($Mb)
    $props = @{}
    foreach ($pr in $Mb.PSObject.Properties) { $props[$pr.Name.ToLower()] = $pr.Value }
    return [PSCustomObject]@{
        Source      = "Megabase"
        Downloads   = ConvertTo-Int64Safe (Find-InfoProp $props 'download')
        Followers   = ConvertTo-Int64Safe (Find-InfoProp $props 'follow|likes?$')
        Published   = Find-InfoProp $props 'publish|created|release'
        Updated     = Find-InfoProp $props 'updated|modified'
        Version     = Find-InfoProp $props '^(version|version_number)$'
        VersionDate = $null
        Authors     = Find-InfoProp $props '^(authors?|owner|creator|user|username)$'
        Url         = $null
    }
}

# $true = file matches the published SHA-512, $false = SHA-1 matches but SHA-512 does not (forgery), $null = could not compare
function Test-PublishedFile {
    param([string]$Path, $Mr)
    if (-not $Mr -or -not $Mr.Sha512 -or @($Mr.Sha512).Count -eq 0) { return $null }
    try {
        $sha = [System.Security.Cryptography.SHA512]::Create()
        $fs  = [System.IO.File]::OpenRead($Path)
        try { $b = $sha.ComputeHash($fs) } finally { $fs.Dispose(); $sha.Dispose() }
        $h = ([BitConverter]::ToString($b) -replace '-', '').ToLower()
        return (@($Mr.Sha512) -contains $h)
    } catch { return $null }
}

# Decides how a jar is treated: Trusted (no scan) / Verified / Chance / Unknown
function Resolve-JarTrust {
    param([string]$Path, [string]$Sha1, $Mr, $Mb)

    $leaf = [System.IO.Path]::GetFileNameWithoutExtension($Path)
    $res = [PSCustomObject]@{
        Class = 'Unknown'; ModName = $leaf; Slug = $null; Downloads = $null; Info = $null
        Auto = $false; SkipDeep = $false; SkipObf = $false; Note = $null; ExtraFlags = $null
    }

    # The Zone.Identifier stream is a plain text file anyone can write: it is shown as a note, it never skips the scan.
    if (Test-TrustedSource -Path $Path) {
        $res.Note = "download origin claims a trusted domain (forgeable stream — file was still scanned)"
    }

    if (Test-WhitelistedHash -Path $Path -Sha1 $Sha1) {
        $res.Class = 'Trusted'; $res.Note = "hash whitelist (SHA-1 + SHA-256)"
        return $res
    }

    if ($Mr) {
        $res.ModName = $Mr.Name; $res.Slug = $Mr.Slug; $res.Info = $Mr.Info
        if ($null -ne $Mr.Downloads) { $res.Downloads = [int64]$Mr.Downloads }

        $pub = Test-PublishedFile -Path $Path -Mr $Mr
        if ($pub -eq $false) {
            $res.Class = 'Unknown'; $res.Info = $null; $res.ModName = $leaf
            $res.ExtraFlags = @("Hash mismatch — SHA-1 matches Modrinth project '$($Mr.Name)' but SHA-512 does not (forged / collision file)")
            return $res
        }

        $isTrusted = $trustedProjectIds.Contains([string]$Mr.Id) -or ($trustedFallbackSlugs -contains ([string]$Mr.Slug).ToLower())
        if ($isTrusted) { $res.Class = 'Trusted'; return $res }

        if ($null -ne $res.Downloads -and $res.Downloads -ge $AutoTrustDownloads) {
            $res.Class = 'Trusted'; $res.Auto = $true
            return $res
        }

        $isWl = $modrinthWhitelistedSlugs -contains ([string]$Mr.Slug).ToLower()
        if ($isWl) { $res.SkipDeep = $true }
        if (-not $isWl -and $null -ne $res.Downloads -and $res.Downloads -lt $ModrinthMethodThreshold) {
            $res.Class = 'Chance'; return $res
        }
        $res.Class = 'Verified'
        return $res
    }

    if ($Mb -and $Mb.name) {
        $res.ModName = [string]$Mb.name
        $res.Info = New-MegabaseInfo -Mb $Mb
        if ($null -ne $res.Info.Downloads -and $res.Info.Downloads -ge $AutoTrustDownloads) {
            $res.Class = 'Trusted'; $res.Auto = $true; $res.Downloads = $res.Info.Downloads
            return $res
        }
        $res.Class = 'Verified'
        return $res
    }

    # vanilla/loader version jar: path based, so it is not hash verified (still deep-scanned, no obfuscation check)
    if ($Path -match '[\\/]versions[\\/]([^\\/]+)[\\/]\1\.jar$') {
        $res.Class = 'Verified'; $res.ModName = "Minecraft version jar"; $res.SkipObf = $true
        $res.Note = "recognised by path only, not hash-verified"
        return $res
    }
    return $res
}

function Format-Short {
    param($Value)
    if ($null -eq $Value) { return "" }
    $n = [double]$Value
    if ($n -ge 1e9) { return ('{0:0.#}B' -f ($n / 1e9)) }
    if ($n -ge 1e6) { return ('{0:0.#}M' -f ($n / 1e6)) }
    if ($n -ge 1e3) { return ('{0:0.#}k' -f ($n / 1e3)) }
    return ('{0:0}' -f $n)
}

function Format-Cell {
    param([string]$Text, [int]$Width)
    $t = Format-Safe $Text
    if ($null -eq $t) { $t = "" }
    if ($t.Length -gt $Width) { $t = $t.Substring(0, $Width - 1) + "…" }
    return $t.PadRight($Width)
}

function Format-CellRight {
    param([string]$Text, [int]$Width)
    if ($null -eq $Text) { $Text = "" }
    if ($Text.Length -gt $Width) { $Text = $Text.Substring(0, $Width) }
    return $Text.PadLeft($Width)
}

function Write-InfoRow {
    param([string]$Label, [string]$Value, $Color = "Gray")
    if (-not $Value) { return }
    Write-Host "    " -NoNewline
    Write-Host ($Label.PadRight(11)) -ForegroundColor DarkGray -NoNewline
    Write-Host (Format-Safe $Value) -ForegroundColor $Color
}

function Write-VerifiedHeader { }

function Write-VerifiedLine {
    param($Mod, [string]$FileText)
    Write-Host "  [" -ForegroundColor DarkGray -NoNewline
    Write-Host "VERIFIED" -ForegroundColor Green -NoNewline
    Write-Host "]" -ForegroundColor DarkGray -NoNewline
    Write-Host "  " -NoNewline
    Write-Host (Format-Safe $FileText) -ForegroundColor White
    Write-Host ""
    $i = $Mod.Info
    Write-InfoRow "Mod" ([string]$Mod.ModName) White
    if ($i) {
        if ($null -ne $i.Downloads) { Write-InfoRow "Downloads" ('{0:N0}' -f [int64]$i.Downloads) Cyan }
        if ($null -ne $i.Followers) { Write-InfoRow "Followers" ('{0:N0}' -f [int64]$i.Followers) DarkCyan }
        if ($i.Version) {
            $v = [string]$i.Version
            $vd = ConvertTo-DateText $i.VersionDate
            if ($vd) { $v += "   ($vd)" }
            Write-InfoRow "Version" $v
        }
        Write-InfoRow "Published" (ConvertTo-DateText $i.Published)
        Write-InfoRow "Updated" (ConvertTo-DateText $i.Updated)
        Write-InfoRow "Author" ([string]$i.Authors)
        Write-InfoRow "Source" ([string]$i.Source) DarkGray
    }
    if ($Mod.Note) { Write-InfoRow "Note" ([string]$Mod.Note) DarkYellow }
    Write-Host ""
    Write-Divider
}
function New-JarResultSet {
    [PSCustomObject]@{
        Verified = [System.Collections.Generic.List[object]]::new()
        Unknown  = [System.Collections.Generic.List[object]]::new()
        Chance   = [System.Collections.Generic.List[object]]::new()
        Susp     = [System.Collections.Generic.List[object]]::new()
        Bypass   = [System.Collections.Generic.List[object]]::new()
        Obf      = [System.Collections.Generic.List[object]]::new()
        Failed   = [System.Collections.Generic.List[object]]::new()
        Sources  = @{}
    }
}

function Get-JarResultIssues {
    param($R)
    return ($R.Susp.Count + $R.Bypass.Count + $R.Obf.Count + $R.Failed.Count)
}

# Same pipeline as the mods folder: hash -> Modrinth/Megabase -> deep/bypass/obfuscation scan
function Invoke-JarPipeline {
    param([string[]]$Paths)
    $Set = New-JarResultSet
    $files = @($Paths | Select-Object -Unique | ForEach-Object { Get-Item -LiteralPath $_ -ErrorAction SilentlyContinue } | Where-Object { $_ })
    if ($files.Count -eq 0) { return $Set }

    $hashes = @{}
    $idx = 0
    foreach ($jar in $files) {
        $idx++
        $spinner = $spinnerFrames[$idx % $spinnerFrames.Length]
        Write-Host "`r[$spinner] Hashing: $idx/$($files.Count)" -ForegroundColor Yellow -NoNewline
        $hashes[$jar.FullName] = Get-FileSHA1 -Path $jar.FullName
    }
    Write-Host "`r$(' ' * 100)`r" -NoNewline

    $mrMap = Get-ModrinthBulk -Hashes @($hashes.Values | Where-Object { $_ })

    $megaItems = [System.Collections.Generic.List[object]]::new()
    foreach ($jar in $files) {
        $h = $hashes[$jar.FullName]
        if ($h -and -not $mrMap.ContainsKey($h)) { $megaItems.Add(@{ Hash = $h.ToUpper(); Path = $jar.FullName }) }
    }
    $megaResults = Invoke-Parallel -Items @($megaItems) -Worker $megaWorker -Shared $null -Label "Megabase lookup"
    $megaByPath = @{}
    for ($i = 0; $i -lt $megaItems.Count; $i++) { $megaByPath[$megaItems[$i].Path] = $megaResults[$i] }

    $trusted = @{}; $skipDeep = @{}; $skipObf = @{}; $extra = @{}
    foreach ($jar in $files) {
        $h = $hashes[$jar.FullName]
        $full = $jar.FullName
        $mr = $null
        if ($h -and $mrMap.ContainsKey($h)) { $mr = $mrMap[$h] }
        $d = Resolve-JarTrust -Path $full -Sha1 $h -Mr $mr -Mb $megaByPath[$full]
        $entry = [PSCustomObject]@{ ModName = $d.ModName; FileName = $full; FilePath = $full; Info = $d.Info; AutoWhitelist = $d.Auto; Note = $d.Note }
        if ($d.ExtraFlags) { $extra[$full] = @($d.ExtraFlags) }
        switch ($d.Class) {
            'Trusted'  { $trusted[$full] = $true; $Set.Verified.Add($entry) }
            'Chance'   { $Set.Chance.Add([PSCustomObject]@{ ModName = $d.ModName; Slug = $d.Slug; Downloads = $d.Downloads; FileName = $full; FilePath = $full; Info = $d.Info }) }
            'Verified' {
                if ($d.SkipDeep) { $skipDeep[$full] = $true }
                if ($d.SkipObf)  { $skipObf[$full]  = $true }
                $Set.Verified.Add($entry)
            }
            default    { $Set.Unknown.Add([PSCustomObject]@{ FileName = $full; FilePath = $full }) }
        }
    }

    if ($Set.Unknown.Count -gt 0) {
        Write-Host "   🧭 Tracing download source of $($Set.Unknown.Count) unknown jar(s)..." -ForegroundColor DarkCyan
        foreach ($grp in @($Set.Unknown | Group-Object { [System.IO.Path]::GetDirectoryName($_.FilePath) })) {
            $objs = @($grp.Group | ForEach-Object { [PSCustomObject]@{ FileName = [System.IO.Path]::GetFileName($_.FilePath); FilePath = $_.FilePath } })
            $src  = Resolve-UnknownSources -Unknown $objs -ModsPath ([string]$grp.Name)
            foreach ($o in $objs) { if ($src.ContainsKey($o.FileName)) { $Set.Sources[$o.FilePath] = $src[$o.FileName] } }
        }
    }

    $items = @()
    foreach ($jar in $files) {
        if ($trusted.ContainsKey($jar.FullName)) { continue }
        $items += @{ Path = $jar.FullName; Name = $jar.FullName; SkipDeep = [bool]$skipDeep.ContainsKey($jar.FullName); SkipObf = [bool]$skipObf.ContainsKey($jar.FullName) }
    }
    $res = Invoke-ScanParallel -Items $items

    for ($ri = 0; $ri -lt $items.Count; $ri++) {
        $r = $res[$ri]
        $name = $items[$ri].Path
        if (-not $r -or $r.Failed) {
            $msg = if ($r -and $r.Error) { $r.Error } else { "no result returned" }
            $Set.Failed.Add([PSCustomObject]@{ FileName = $name; Flags = @("Scan failed — file was NOT analyzed: $msg") })
            $Set.Verified = [System.Collections.Generic.List[object]]@($Set.Verified | Where-Object { $_.FileName -ne $name })
            continue
        }
        $flagged = $false
        $m = $r.Mod
        if ($m -and ($m.Patterns.Count -gt 0 -or $m.Strings.Count -gt 0 -or $m.Fullwidth.Count -gt 0)) {
            $Set.Susp.Add([PSCustomObject]@{ FileName = $name; Patterns = $m.Patterns; Strings = $m.Strings; Fullwidth = $m.Fullwidth })
            $flagged = $true
        }
        $bf = @($r.Bypass)
        if ($extra.ContainsKey($name)) { $bf += $extra[$name] }
        if ($bf.Count -gt 0) { $Set.Bypass.Add([PSCustomObject]@{ FileName = $name; Flags = $bf }); $flagged = $true }
        $of = @($r.Obf)
        if ($of.Count -gt 0 -and -not $flagged) { $Set.Obf.Add([PSCustomObject]@{ FileName = $name; Flags = $of }); $flagged = $true }
        if ($flagged) { $Set.Verified = [System.Collections.Generic.List[object]]@($Set.Verified | Where-Object { $_.FileName -ne $name }) }
    }
    return $Set
}

function Get-JvmJarPaths {
    param($Targets)
    $found = [ordered]@{}
    foreach ($t in $Targets) {
        if (-not $t.Cmd) { continue }
        $cands = [System.Collections.Generic.List[object]]::new()
        foreach ($arg in (Split-JvmArgs -Cmd $t.Cmd)) {
            if ($arg -match '^-(?:javaagent|agentpath):(.+?)(?:=.*)?$') { $cands.Add(@{ P = $matches[1].Trim('"'); Cp = $false }) }
            elseif ($arg -match '^-D(?:fabric|loader)\.(?:addMods|gameJarPath)[=\s]+(.+)$') { foreach ($p in ($matches[1] -split ';')) { $cands.Add(@{ P = $p.Trim().Trim('"'); Cp = $false }) } }
            elseif ($arg -match '^(?:-cp|-classpath|--class-path)\s+(.+)$') { foreach ($p in ($matches[1] -split ';')) { $cands.Add(@{ P = $p.Trim().Trim('"'); Cp = $true }) } }
        }
        foreach ($cd in $cands) {
            $c = $cd.P
            if (-not $c -or -not (Test-RootedPath $c)) { continue }
            try {
                if (Test-Path -LiteralPath $c -PathType Container) {
                    foreach ($f in @(Get-ChildItem -LiteralPath $c -Filter *.jar -ErrorAction SilentlyContinue)) { $found[$f.FullName] = $true }
                } elseif ($c -match '\.jar$' -and (Test-Path -LiteralPath $c -PathType Leaf)) {
                    if ($cd.Cp -and $HandleSkipLibraries -and $c -match '[\\/](libraries|runtime|jre|jdk)[\\/]') { continue }
                    $found[$c] = $true
                }
            } catch { }
        }
    }
    return @($found.Keys)
}

function Write-UnknownBoxes {
    param($Mods, $Sources, [switch]$ShowPath)
    foreach ($mod in $Mods) {
        $name = if ($ShowPath) { [System.IO.Path]::GetFileName($mod.FileName) } else { $mod.FileName }
        if ($name.Length -gt 50) { $name = $name.Substring(0,47) + "..." }

        $si = $Sources[$mod.FileName]
        $sourceText = if ($si) { "→ Source: $($si.Display)" } else { "→ Source: ? (no download trace)" }
        if ($sourceText.Length -gt 58) { $sourceText = $sourceText.Substring(0,55) + "..." }

        $topLine    = "  ╔═ ? " + $name + " " + ("═" * [Math]::Max(1, 60 - $name.Length)) + "╗"
        $bottomLine = "  ╚═ " + $sourceText + " " + ("═" * [Math]::Max(1, 62 - $sourceText.Length)) + "╝"
        Write-Host $topLine    -ForegroundColor Yellow
        Write-Host $bottomLine -ForegroundColor Yellow
        if ($ShowPath) { Write-Wrapped -Text $mod.FileName -Indent 5 -Color DarkGray }
        Write-Host ""
    }
}

function Get-JarInfoCount {
    param($R)
    $flagged = @{}
    foreach ($x in (@($R.Susp) + @($R.Bypass) + @($R.Obf) + @($R.Failed))) { $flagged[$x.FileName] = $true }
    return @($R.Unknown | Where-Object { -not $flagged.ContainsKey($_.FileName) }).Count
}

function Write-JarResultSections {
    param($R, [string]$Prefix, [switch]$InfoForClean)

    $flagged = @{}
    foreach ($x in (@($R.Susp) + @($R.Bypass) + @($R.Obf) + @($R.Failed))) { $flagged[$x.FileName] = $true }
    $cleanUnknown = @()
    $otherUnknown = @($R.Unknown)
    if ($InfoForClean) {
        $cleanUnknown = @($R.Unknown | Where-Object { -not $flagged.ContainsKey($_.FileName) })
        $otherUnknown = @($R.Unknown | Where-Object { $flagged.ContainsKey($_.FileName) })
    }

    if ($R.Verified.Count -gt 0) {
        Write-SectionHeader -Title "$Prefix — VERIFIED" -Count $R.Verified.Count -DotColor Green -CountColor Green
        Write-VerifiedHeader
        foreach ($mod in $R.Verified) { Write-VerifiedLine -Mod $mod -FileText ([System.IO.Path]::GetFileName($mod.FileName)) }
        Write-Host ""
    }
    if ($cleanUnknown.Count -gt 0) {
        Write-SectionHeader -Title "$Prefix — INFO" -Count $cleanUnknown.Count -DotColor Cyan -CountColor Cyan
        Write-Host "    Not 100% clean — but no detections were found inside these jars." -ForegroundColor Gray
        Write-Host "    They are not in Modrinth / Megabase, so they cannot be called verified." -ForegroundColor DarkGray
        Write-Host ""
        foreach ($mod in $cleanUnknown) {
            $si = $R.Sources[$mod.FileName]
            Write-Host "  " -NoNewline
            Write-Host "[INFO]" -ForegroundColor Cyan -NoNewline
            Write-Host "  " -NoNewline
            Write-Host (Format-Safe ([System.IO.Path]::GetFileName($mod.FileName))) -ForegroundColor White -NoNewline
            Write-Host "   no detections found" -ForegroundColor DarkGray
            Write-Wrapped -Text $mod.FileName -Indent 10 -Color DarkGray
            if ($si) { Write-Host "          source: $(Format-Safe $si.Display)" -ForegroundColor DarkGray }
            Write-Host ""
        }
        Write-Divider
    }
    if ($R.Chance.Count -gt 0) {
        Write-SectionHeader -Title "$Prefix — MODRINTH METHOD CHANCE" -Count $R.Chance.Count -DotColor Cyan -CountColor Cyan
        Write-Host ""
        foreach ($mod in $R.Chance) { Write-ChanceCard -Mod $mod }
    }
    if ($otherUnknown.Count -gt 0) {
        Write-SectionHeader -Title "$Prefix — UNKNOWN" -Count $otherUnknown.Count -DotColor Yellow -CountColor Yellow
        Write-UnknownBoxes -Mods $otherUnknown -Sources $R.Sources -ShowPath
    }
    if ($R.Susp.Count -gt 0) {
        Write-SectionHeader -Title "$Prefix — SUSPICIOUS" -Count $R.Susp.Count -DotColor Red -CountColor Red
        Write-Host ""
        foreach ($mod in $R.Susp) { Write-SuspiciousCard -Mod $mod }
    }
    if ($R.Bypass.Count -gt 0) {
        Write-SectionHeader -Title "$Prefix — BYPASS / INJECTION" -Count $R.Bypass.Count -DotColor Magenta -CountColor Magenta
        Write-Host ""
        foreach ($mod in $R.Bypass) { Write-InjectionCard -Mod $mod }
    }
    if ($R.Obf.Count -gt 0) {
        Write-SectionHeader -Title "$Prefix — OBFUSCATED" -Count $R.Obf.Count -DotColor DarkYellow -CountColor Yellow
        Write-Host ""
        foreach ($mod in $R.Obf) { Write-ObfuscationCard -Mod $mod }
    }
    if ($R.Failed.Count -gt 0) {
        Write-SectionHeader -Title "$Prefix — SCAN FAILED" -Count $R.Failed.Count -DotColor Red -CountColor Red
        Write-Host ""
        foreach ($mod in $R.Failed) {
            Write-CardHeader -Badge "SCAN FAILED" -FileName $mod.FileName -Fg White -Bg DarkRed
            Write-FlagList -Flags $mod.Flags -Dot Red
        }
    }
}

function Write-Rule {
    param([string]$Char = "─", [int]$Width = 76, [ConsoleColor]$Color = "DarkGray")
    Write-Host ($Char * $Width) -ForegroundColor $Color
}

function Write-SectionHeader {
    param(
        [string]$Title,
        [int]$Count,
        [ConsoleColor]$DotColor,
        [ConsoleColor]$CountColor
    )
    Write-Host ""
    Write-Host "  " -NoNewline
    Write-Host "●" -ForegroundColor $DotColor -NoNewline
    Write-Host "  $Title  " -ForegroundColor White -NoNewline
    Write-Host "($Count)" -ForegroundColor $CountColor
    Write-Host ""
}

function Write-Divider {
    Write-Host ("  " + ("· " * 34)) -ForegroundColor DarkGray
    Write-Host ""
}

function Write-CardHeader {
    param([string]$Badge, [string]$FileName, [ConsoleColor]$Fg, [ConsoleColor]$Bg)
    $color = switch ($Bg) {
        "DarkRed"     { "Red" }
        "DarkMagenta" { "Magenta" }
        "DarkYellow"  { "Yellow" }
        default       { $Bg }
    }
    Write-Host "  [" -ForegroundColor DarkGray -NoNewline
    Write-Host $Badge -ForegroundColor $color -NoNewline
    Write-Host "]" -ForegroundColor DarkGray -NoNewline
    Write-Host "  " -NoNewline
    Write-Host (Format-Safe $FileName) -ForegroundColor White
    Write-Host ""
}

function Write-FlagList {
    param($Flags, [ConsoleColor]$Dot, [string]$Glyph = "●")
    foreach ($flag in $Flags) {
        if ($flag -match "^(.+?) — (.+)$") { $t = $matches[1]; $d = $matches[2] } else { $t = $flag; $d = "" }
        Write-Host "    " -NoNewline
        Write-Host "$Glyph " -ForegroundColor $Dot -NoNewline
        Write-Host $t -ForegroundColor White
        if ($d -ne "") {
            Write-Host "      $d" -ForegroundColor Gray
        }
    }
    Write-Host ""
    Write-Divider
}

function Write-SuspiciousCard {
    param($Mod)

    Write-CardHeader -Badge "FLAGGED" -FileName $Mod.FileName -Fg White -Bg DarkRed

    if ($Mod.Patterns.Count -gt 0) {
        Write-Host "    PATTERNS" -ForegroundColor DarkGray
        foreach ($p in ($Mod.Patterns | Sort-Object)) {
            Write-Host "      $p" -ForegroundColor Red
        }
        Write-Host ""
    }

    $uniqueStrings = $Mod.Strings | Where-Object { $Mod.Patterns -notcontains $_ } | Sort-Object
    if ($uniqueStrings.Count -gt 0) {
        Write-Host "    STRINGS" -ForegroundColor DarkGray
        foreach ($s in $uniqueStrings) {
            Write-Host "      $s" -ForegroundColor DarkYellow
        }
        Write-Host ""
    }

    if ($Mod.Fullwidth -and $Mod.Fullwidth.Count -gt 0) {
        Write-Host "    FULLWIDTH UNICODE" -ForegroundColor DarkGray
        foreach ($fw in ($Mod.Fullwidth | Sort-Object)) {
            Write-Host "      FULLWIDTH: $fw" -ForegroundColor Cyan
        }
        Write-Host ""
    }
    Write-Divider
}

function Write-InjectionCard {
    param($Mod)
    Write-CardHeader -Badge "INJECTION" -FileName $Mod.FileName -Fg White -Bg DarkMagenta
    Write-FlagList -Flags $Mod.Flags -Dot Magenta
}

function Write-ObfuscationCard {
    param($Mod)
    Write-CardHeader -Badge "OBFUSCATED" -FileName $Mod.FileName -Fg Black -Bg DarkYellow
    Write-FlagList -Flags $Mod.Flags -Dot Yellow
}

function Write-ChanceCard {
    param($Mod)

    Write-CardHeader -Badge "MODRINTH METHOD CHANCE" -FileName $Mod.FileName -Fg Black -Bg Cyan

    $i = $Mod.Info
    $row = {
        param([string]$Label, [string]$Value, $Color = "Gray")
        if (-not $Value) { return }
        Write-Host "    " -NoNewline
        Write-Host ($Label.PadRight(11)) -ForegroundColor DarkGray -NoNewline
        Write-Host (Format-Safe $Value) -ForegroundColor $Color
    }
    & $row "Mod" ([string]$Mod.ModName) White
    & $row "Downloads" ("{0:N0}   (threshold {1:N0})" -f [int64]$Mod.Downloads, $ModrinthMethodThreshold) Cyan
    if ($i) {
        if ($null -ne $i.Followers) { & $row "Followers" ('{0:N0}' -f [int64]$i.Followers) DarkCyan }
        if ($i.Version) {
            $v = [string]$i.Version
            $vd = ConvertTo-DateText $i.VersionDate
            if ($vd) { $v += "   ($vd)" }
            & $row "Version" $v
        }
        & $row "Published" (ConvertTo-DateText $i.Published)
        & $row "Updated" (ConvertTo-DateText $i.Updated)
        & $row "Author" ([string]$i.Authors)
    }
    & $row "Link" "https://modrinth.com/mod/$($Mod.Slug)" DarkGray
    Write-Host ""
    Write-Host "    Barely downloaded — a cheat client could be hidden inside a published mod." -ForegroundColor DarkYellow
    Write-Host ""
    Write-Divider
}

$SummaryWidth = 65

function Write-BoxTop    { Write-Host ("  ╭" + ("─" * $SummaryWidth) + "╮") -ForegroundColor DarkCyan }
function Write-BoxMid    { Write-Host ("  ├" + ("─" * $SummaryWidth) + "┤") -ForegroundColor DarkCyan }
function Write-BoxBottom { Write-Host ("  ╰" + ("─" * $SummaryWidth) + "╯") -ForegroundColor DarkCyan }

function Write-BoxTitle {
    param([string]$Text)
    $pad = [Math]::Max(0, $SummaryWidth - 3 - $Text.Length)
    Write-Host "  │" -ForegroundColor DarkCyan -NoNewline
    Write-Host "   $Text" -ForegroundColor White -NoNewline
    Write-Host (" " * $pad) -NoNewline
    Write-Host "│" -ForegroundColor DarkCyan
}

function Write-SummaryRow {
    param([string]$Label, $Value, [ConsoleColor]$Color, [switch]$DimZero)
    $val = [string]$Value
    $lbl = $Label.PadRight(24)
    if ($DimZero -and $val -eq "0") { $Color = [ConsoleColor]::DarkGray }
    $pad = [Math]::Max(0, $SummaryWidth - 5 - $lbl.Length - $val.Length)
    Write-Host "  │" -ForegroundColor DarkCyan -NoNewline
    Write-Host "   " -NoNewline
    Write-Host "●" -ForegroundColor $Color -NoNewline
    Write-Host " " -NoNewline
    Write-Host $lbl -ForegroundColor Gray -NoNewline
    Write-Host $val -ForegroundColor $Color -NoNewline
    Write-Host (" " * $pad) -NoNewline
    Write-Host "│" -ForegroundColor DarkCyan
}

$verifiedMods    = [System.Collections.Generic.List[object]]::new()
$unknownMods     = [System.Collections.Generic.List[object]]::new()
$suspiciousMods  = [System.Collections.Generic.List[object]]::new()
$bypassMods      = [System.Collections.Generic.List[object]]::new()
$obfuscatedMods  = [System.Collections.Generic.List[object]]::new()
$chanceMods      = [System.Collections.Generic.List[object]]::new()
$failedMods      = [System.Collections.Generic.List[object]]::new()
$whitelistedFiles = @{}
$highDlFiles = @{}
$modrinthWhitelistedSlugs = @("viafabricplus", "viafabricversion", "flashback", "visiblebarriers")
$trustedAuthors           = @("thexaero")
$trustedFallbackSlugs     = @("xaeros-minimap", "xaeros-world-map")
$trustedProjectIds        = [System.Collections.Generic.HashSet[string]]::new()
$trustedFiles             = @{}
foreach ($author in $trustedAuthors) {
    foreach ($id in (Get-ModrinthUserProjectIds -User $author)) { [void]$trustedProjectIds.Add($id) }
}

try {
    $gciErr = $null
    $jarFiles = @(Get-ChildItem -LiteralPath $modsPath -Force -Recurse -File -ErrorAction SilentlyContinue -ErrorVariable gciErr | Where-Object { $_.Extension -match '^\.(jar|zip)$' })
    if ($gciErr -and $gciErr.Count -gt 0) { Write-Host "⚠️  $($gciErr.Count) path(s) inside the folder could not be read" -ForegroundColor Yellow }
    if (-not (Test-Path -LiteralPath $modsPath -PathType Container)) { throw "folder not accessible" }
} catch {
    Write-Host "❌ Error accessing directory: $_" -ForegroundColor Red
    Write-Host "Press any key to exit..." -ForegroundColor Gray
    $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
    exit 1
}

if ($jarFiles.Count -eq 0) {
    Write-Host "⚠️  No JAR files found in: $modsPath" -ForegroundColor Yellow
    Write-Host "Press any key to exit..." -ForegroundColor Gray
    $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
    exit 0
}

$fileWord    = if ($jarFiles.Count -eq 1) { "file" } else { "files" }
Write-Host "🔍 Found $($jarFiles.Count) JAR $fileWord to analyze" -ForegroundColor Green
Write-Host

$totalFiles = $jarFiles.Count
$modWord    = if ($totalFiles -eq 1) { "mod" } else { "mods" }

Write-Host "🔍 Pass 1 — Hash verification (Modrinth + Megabase)..." -ForegroundColor Cyan

$hashes = @{}
$idx = 0
foreach ($jar in $jarFiles) {
    $idx++
    $spinner = $spinnerFrames[$idx % $spinnerFrames.Length]
    Write-Host "`r[$spinner] Hashing: $idx/$totalFiles - $($jar.Name)" -ForegroundColor Yellow -NoNewline
    $hashes[$jar.FullName] = Get-FileSHA1 -Path $jar.FullName
}
Write-Host "`r$(' ' * 100)`r" -NoNewline

Write-Host "`r[⣾] Querying Modrinth (bulk)..." -ForegroundColor Yellow -NoNewline
$mrMap = Get-ModrinthBulk -Hashes @($hashes.Values | Where-Object { $_ })
Write-Host "`r$(' ' * 100)`r" -NoNewline

$megaItems = [System.Collections.Generic.List[object]]::new()
foreach ($jar in $jarFiles) {
    $h = $hashes[$jar.FullName]
    if ($h -and -not $mrMap.ContainsKey($h)) {
        $megaItems.Add(@{ Hash = $h.ToUpper(); Path = $jar.FullName })
    }
}
$megaResults = Invoke-Parallel -Items @($megaItems) -Worker $megaWorker -Shared $null -Label "Megabase lookup"
$megaByPath = @{}
for ($i = 0; $i -lt $megaItems.Count; $i++) { $megaByPath[$megaItems[$i].Path] = $megaResults[$i] }

$extraFlags = @{}
$relByPath  = @{}
foreach ($jar in $jarFiles) {
    $h = $hashes[$jar.FullName]
    $rel = Get-RelName -Path $jar.FullName -Root $modsPath
    $relByPath[$jar.FullName] = $rel

    $mr = $null
    if ($h -and $mrMap.ContainsKey($h)) { $mr = $mrMap[$h] }
    $d = Resolve-JarTrust -Path $jar.FullName -Sha1 $h -Mr $mr -Mb $megaByPath[$jar.FullName]
    if ($d.ExtraFlags) { $extraFlags[$jar.FullName] = @($d.ExtraFlags) }

    $entry = [PSCustomObject]@{
        ModName       = $d.ModName
        FileName      = $rel
        FilePath      = $jar.FullName
        Info          = $d.Info
        AutoWhitelist = $d.Auto
        Note          = $d.Note
    }
    switch ($d.Class) {
        'Trusted' {
            $trustedFiles[$jar.FullName] = $true
            $verifiedMods.Add($entry)
        }
        'Chance' {
            $chanceMods.Add([PSCustomObject]@{
                ModName = $d.ModName; Slug = $d.Slug; Downloads = $d.Downloads
                FileName = $rel; FilePath = $jar.FullName; Info = $d.Info
            })
        }
        'Verified' {
            if ($d.SkipDeep) { $whitelistedFiles[$jar.FullName] = $true }
            if ($d.SkipObf)  { $highDlFiles[$jar.FullName] = $true }
            $verifiedMods.Add($entry)
        }
        default {
            $unknownMods.Add([PSCustomObject]@{ FileName = $rel; FilePath = $jar.FullName })
        }
    }
}

Write-Host "🔬 Pass 2 — Deep-scanning all $totalFiles $modWord (incl. every nested archive)..." -ForegroundColor Cyan
Write-Host "🛡️  Pass 3 — Bypass/injection scan on all $totalFiles $modWord..." -ForegroundColor Magenta
Write-Host "🔎 Pass 4 — Obfuscation analysis on all $totalFiles $modWord..." -ForegroundColor DarkCyan

$shared = @{
    Code           = $ScanCode
    PatternRegex   = $patternRegex
    PatternRegexCI = $patternRegexCI
    FullwidthRegex = $fullwidthRegex
    CheatAscii     = $cheatAscii
    CheatWide      = $cheatWide
    FwPool         = $fwCheatPool
    FoldNeedles    = $foldNeedles
    FoldOriginals  = $foldOriginals
}

$scanItems = @()
foreach ($jar in $jarFiles) {
    if ($trustedFiles.ContainsKey($jar.FullName)) { continue }
    $scanItems += @{ Path = $jar.FullName; Name = $jar.FullName; SkipDeep = [bool]$whitelistedFiles.ContainsKey($jar.FullName); SkipObf = [bool]$highDlFiles.ContainsKey($jar.FullName) }
}

$scanResults = Invoke-ScanParallel -Items $scanItems

for ($ri = 0; $ri -lt $scanItems.Count; $ri++) {
    $r    = $scanResults[$ri]
    $path = $scanItems[$ri].Path
    $rel  = $relByPath[$path]

    if (-not $r -or $r.Failed) {
        $failMsg = if ($r -and $r.Error) { $r.Error } else { "no result returned" }
        $failedMods.Add([PSCustomObject]@{
            FileName = $rel
            Flags    = @("Scan failed — file was NOT analyzed: $failMsg")
        })
        $verifiedMods = [System.Collections.Generic.List[object]]@($verifiedMods | Where-Object { $_.FilePath -ne $path })
        continue
    }

    $flaggedNow = $false

    $result = $r.Mod
    if ($result -and ($result.Patterns.Count -gt 0 -or $result.Strings.Count -gt 0 -or $result.Fullwidth.Count -gt 0)) {
        $suspiciousMods.Add([PSCustomObject]@{
            FileName  = $rel
            Patterns  = $result.Patterns
            Strings   = $result.Strings
            Fullwidth = $result.Fullwidth
        })
        $flaggedNow = $true
    }

    $bypassFlags = @($r.Bypass)
    if ($extraFlags.ContainsKey($path)) { $bypassFlags += $extraFlags[$path] }
    if ($bypassFlags.Count -gt 0) {
        $bypassMods.Add([PSCustomObject]@{ FileName = $rel; Flags = $bypassFlags })
        $flaggedNow = $true
    }

    $obfFlags = @($r.Obf)
    if ($obfFlags.Count -gt 0 -and -not $flaggedNow) {
        $obfuscatedMods.Add([PSCustomObject]@{ FileName = $rel; Flags = $obfFlags })
        $flaggedNow = $true
    }

    if ($flaggedNow) {
        $verifiedMods = [System.Collections.Generic.List[object]]@($verifiedMods | Where-Object { $_.FilePath -ne $path })
    }
}

Write-Host "`r$(' ' * 100)`r" -NoNewline
Write-Host

$alreadyScannedMods = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($j in $jarFiles) { [void]$alreadyScannedMods.Add($j.FullName) }
$jvmJarRes = New-JarResultSet
$jvmFlags  = @()
$jvmIssues = 0
$jvmRan    = $false

if (Read-YesNo "Do u wanna analyze the jvm flags? Y/N") {
    $jvmTargets = @(Select-JavaTargets)
    if ($jvmTargets.Count -gt 0) {
        $jvmRan = $true
        Write-Host "⚡ Pass 5 — Scanning JVM arguments (agents, injections, cheat patterns)..." -ForegroundColor DarkYellow
        $jvmFlags  = @(Invoke-JvmScan -Targets $jvmTargets)
        $jvmIssues = @($jvmFlags | Where-Object { $_.Issue }).Count
        if ($jvmIssues -gt 0) {
            Write-Host "   ⚠️  JVM issues found!" -ForegroundColor Yellow
        } else {
            Write-Host "   ✓  JVM looks clean" -ForegroundColor DarkGray
        }
        $jvmJarPaths = @(Get-JvmJarPaths -Targets $jvmTargets | Where-Object { -not $alreadyScannedMods.Contains($_) })
        if ($jvmJarPaths.Count -gt 0) {
            Write-Host "   Verifying $($jvmJarPaths.Count) jar(s) referenced by the JVM arguments..." -ForegroundColor DarkGray
            $jvmJarRes = Invoke-JarPipeline -Paths $jvmJarPaths
            $jvmIssues += (Get-JarResultIssues $jvmJarRes)
        }
    }
}
Write-Host

$handleRan      = $false
$handleOverview = [System.Collections.Generic.List[object]]::new()
$handleFlagged  = [System.Collections.Generic.List[object]]::new()
$handleRes      = New-JarResultSet

if (Read-YesNo "Do u wanna analyze the handles? Y/N") {
    $handleTargets = @(Select-JavaTargets)
    if ($handleTargets.Count -gt 0) {
        $handleRan = $true
        Write-Host "🧲 Pass 6 — Scanning process handles (loaded jars + same detection as mods)..." -ForegroundColor DarkYellow
        $handleData = @(Invoke-HandleScan -Targets $handleTargets)

        $extraJars = [ordered]@{}
        foreach ($hd in $handleData) {
            $jarPaths = @($hd.Paths | Where-Object { $_ -match '\.jar$' })
            $inMods = 0; $libSkipped = 0; $queued = 0

            foreach ($p in $hd.Paths) {
                $hits = @(Get-TextHits -Text $p)
                if ($hits.Count -gt 0) {
                    $handleFlagged.Add([PSCustomObject]@{ Pid = $hd.Pid; Name = $hd.Name; Path = $p; Hits = $hits })
                }
            }
            foreach ($jp in $jarPaths) {
                if ($alreadyScannedMods.Contains($jp)) { $inMods++; continue }
                if ($HandleSkipLibraries -and $jp -match '[\\/](libraries|runtime|jre|jdk)[\\/]') { $libSkipped++; continue }
                if (-not $extraJars.Contains($jp)) { $extraJars[$jp] = $true; $queued++ }
            }
            $handleOverview.Add([PSCustomObject]@{
                Pid = $hd.Pid; Name = $hd.Name; Total = $hd.Paths.Count; Jars = $jarPaths.Count
                InMods = $inMods; LibSkipped = $libSkipped; Queued = $queued; Diag = $hd.Diag
            })
        }

        if ($extraJars.Count -gt 0) {
            Write-Host "   Verifying $($extraJars.Count) jar(s) found in handles..." -ForegroundColor DarkGray
            $handleRes = Invoke-JarPipeline -Paths @($extraJars.Keys)
        }

        $hIssues = $handleFlagged.Count + (Get-JarResultIssues $handleRes)
        if ($hIssues -gt 0) {
            Write-Host "   ⚠️  Handle issues found!" -ForegroundColor Yellow
        } else {
            Write-Host "   ✓  Handles look clean" -ForegroundColor DarkGray
        }
    }
}
Write-Host

$sources = @{}
if ($unknownMods.Count -gt 0) {
    Write-Host "🧭 Pass 7 — Tracing download source of $($unknownMods.Count) unknown $(if ($unknownMods.Count -eq 1) { 'mod' } else { 'mods' })..." -ForegroundColor DarkCyan
    $sources = Resolve-UnknownSources -Unknown $unknownMods -ModsPath $modsPath
}

Write-Host "`r$(' ' * 100)`r" -NoNewline

if ($verifiedMods.Count -gt 0) {
    Write-SectionHeader -Title "VERIFIED MODS" -Count $verifiedMods.Count -DotColor Green -CountColor Green
    Write-VerifiedHeader
    foreach ($mod in $verifiedMods) { Write-VerifiedLine -Mod $mod -FileText $mod.FileName }
    Write-Host ""
}

if ($chanceMods.Count -gt 0) {
    Write-SectionHeader -Title "MODRINTH METHOD CHANCE" -Count $chanceMods.Count -DotColor Cyan -CountColor Cyan
    Write-Host ""
    foreach ($mod in $chanceMods) {
        Write-ChanceCard -Mod $mod
    }
}

if ($unknownMods.Count -gt 0) {
    Write-SectionHeader -Title "UNKNOWN MODS" -Count $unknownMods.Count -DotColor Yellow -CountColor Yellow
    Write-UnknownBoxes -Mods $unknownMods -Sources $sources
}

if ($suspiciousMods.Count -gt 0) {
    Write-SectionHeader -Title "SUSPICIOUS MODS" -Count $suspiciousMods.Count -DotColor Red -CountColor Red
    Write-Host ""
    foreach ($mod in $suspiciousMods) {
        Write-SuspiciousCard -Mod $mod
    }
}

if ($bypassMods.Count -gt 0) {
    Write-SectionHeader -Title "BYPASS / INJECTION DETECTED" -Count $bypassMods.Count -DotColor Magenta -CountColor Magenta
    Write-Host ""
    foreach ($mod in $bypassMods) {
        Write-InjectionCard -Mod $mod
    }
}

if ($obfuscatedMods.Count -gt 0) {
    Write-SectionHeader -Title "OBFUSCATED MODS" -Count $obfuscatedMods.Count -DotColor DarkYellow -CountColor Yellow
    Write-Host ""
    foreach ($mod in $obfuscatedMods) {
        Write-ObfuscationCard -Mod $mod
    }
}

if ($failedMods.Count -gt 0) {
    Write-SectionHeader -Title "SCAN FAILED" -Count $failedMods.Count -DotColor Red -CountColor Red
    Write-Host ""
    foreach ($mod in $failedMods) {
        Write-CardHeader -Badge "SCAN FAILED" -FileName $mod.FileName -Fg White -Bg DarkRed
        Write-FlagList -Flags $mod.Flags -Dot Red
    }
}

if ($jvmFlags.Count -gt 0) {
    Write-SectionHeader -Title "JVM / RUNTIME INJECTION" -Count $jvmFlags.Count -DotColor Yellow -CountColor Yellow
    Write-Host ""
    foreach ($grp in ($jvmFlags | Group-Object Pid)) {
        $first = $grp.Group[0]
        Write-CardHeader -Badge "JVM" -FileName "$($first.Name) (PID $($grp.Name))" -Fg Black -Bg Yellow
        foreach ($f in $grp.Group) {
            Write-Host "    " -NoNewline
            Write-Host "● " -ForegroundColor $f.Color -NoNewline
            if ($f.Arg) {
                Write-Wrapped -Text $f.Arg -Indent 6 -Color White -Inline
            } else {
                Write-Host "Process not inspectable" -ForegroundColor White
            }
            if ($f.Desc) { Write-Host "      $($f.Desc)" -ForegroundColor Gray }
        }
        Write-Host ""
        Write-Divider
    }
}

if ($jvmRan) { Write-JarResultSections -R $jvmJarRes -Prefix "JVM JARS" }

if ($handleRan) {
    Write-SectionHeader -Title "PROCESS HANDLES" -Count $handleOverview.Count -DotColor Cyan -CountColor Cyan
    foreach ($ov in $handleOverview) {
        Write-CardHeader -Badge "HANDLES" -FileName "$($ov.Name) (PID $($ov.Pid))" -Fg Black -Bg Cyan
        if ($ov.Total -eq 0) {
            Write-Host "    ● " -ForegroundColor DarkYellow -NoNewline
            Write-Host "No file handles could be read" -ForegroundColor White
            Write-Host "      run PowerShell as Administrator (64-bit)" -ForegroundColor Gray
        } else {
            Write-Host "    ● " -ForegroundColor Cyan -NoNewline
            Write-Host "$($ov.Total) file handles, $($ov.Jars) jar handles" -ForegroundColor White
            Write-Host "      $($ov.InMods) already covered by the mods scan, $($ov.LibSkipped) library jars skipped, $($ov.Queued) extra jars deep-scanned" -ForegroundColor Gray
        }
        if ($ov.Diag) { Write-Host "      note: $($ov.Diag)" -ForegroundColor DarkYellow }
        foreach ($hf in ($handleFlagged | Where-Object { $_.Pid -eq $ov.Pid })) {
            Write-Host "    " -NoNewline
            Write-Host "● " -ForegroundColor Red -NoNewline
            Write-Wrapped -Text $hf.Path -Indent 6 -Color White -Inline
            Write-Host "      matches: $($hf.Hits -join ', ')" -ForegroundColor Red
        }
        Write-Host ""
        Write-Divider
    }
    Write-JarResultSections -R $handleRes -Prefix "HANDLES" -InfoForClean
}

Write-Host ""
Write-BoxTop
Write-BoxTitle "SUMMARY"
Write-BoxMid
Write-SummaryRow "Total files scanned" $totalFiles White
Write-SummaryRow "Verified mods" ($verifiedMods.Count) Green
Write-SummaryRow "Modrinth chance" ($chanceMods.Count) Cyan -DimZero
Write-SummaryRow "Unknown mods" ($unknownMods.Count) Yellow -DimZero
Write-SummaryRow "Suspicious mods" ($suspiciousMods.Count) Red -DimZero
Write-SummaryRow "Bypass / injected" ($bypassMods.Count) Magenta -DimZero
Write-SummaryRow "Obfuscated mods" ($obfuscatedMods.Count) Yellow -DimZero
Write-SummaryRow "Scan failed" ($failedMods.Count) Red -DimZero
if ($jvmRan) { Write-SummaryRow "JVM issues" $jvmIssues Yellow -DimZero } else { Write-SummaryRow "JVM issues" "skipped" DarkGray }
if ($handleRan) { Write-SummaryRow "Handle issues" ($handleFlagged.Count + (Get-JarResultIssues $handleRes)) Yellow -DimZero; Write-SummaryRow "Handle info (no detections)" (Get-JarInfoCount $handleRes) Cyan -DimZero } else { Write-SummaryRow "Handle issues" "skipped" DarkGray }
Write-BoxBottom
Write-Host ""
Write-Host "  ✨ Analysis complete! Thanks for using Meow Mod Analyzer 🐱" -ForegroundColor Cyan
Write-Host ""
Write-Host "  👤 Created by: " -ForegroundColor White -NoNewline
Write-Host "🌟 " -ForegroundColor Cyan -NoNewline
Write-Host "Tonynoh" -ForegroundColor Cyan
Write-Host "  📱 My Socials: " -ForegroundColor White -NoNewline
Write-Host "💬 " -ForegroundColor Blue -NoNewline
Write-Host "Discord  : " -ForegroundColor Blue -NoNewline
Write-Host "tonyboy90_" -ForegroundColor Blue
Write-Host "                 " -NoNewline
Write-Host "🔗 " -ForegroundColor DarkGray -NoNewline
Write-Host "GitHub   : " -ForegroundColor DarkGray -NoNewline
Write-Host "https://github.com/MeowTonynoh" -ForegroundColor DarkGray
Write-Host "                 " -NoNewline
Write-Host "🎥 " -ForegroundColor Red -NoNewline
Write-Host "YouTube  : " -ForegroundColor Red -NoNewline
Write-Host "tonynoh-07" -ForegroundColor Red
Write-Host ""
Write-Host ("  " + ("─" * 67)) -ForegroundColor DarkCyan
Write-Host ""
try { [ConsoleMode]::Set($script:OrigConsoleMode) } catch { }
Write-Host "Press any key to exit..." -ForegroundColor DarkGray
$null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
