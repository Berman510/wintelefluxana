// Streaming CSV transform and leak scan for Export-Diagnostics.ps1 (compiled by Diagnostics.psm1 with Add-Type).
// C# 5 only: Windows PowerShell 5.1 compiles it with the .NET Framework compiler.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace Wtf
{
    public class DiagCsvResult
    {
        public long Rows;
        public long Series;
        public bool RowLimitReached;
        public string FirstTime;
        public string LastTime;
        public string[] MissingColumns;
    }

    public static class DiagCsv
    {
        static readonly Regex DriveSerial = new Regex(@"^((?:Drive|S\.M\.A\.R\.T\.): .*)\(([^()]{4,64})\)(\s*\[[^\]]*\])?\s*$", RegexOptions.Compiled);
        static readonly Regex GpuUuid = new Regex(@"(?i)\bGPU-[0-9a-f]{8}-[0-9a-f-]{27}\b", RegexOptions.Compiled);

        // One RFC 4180 record: commas, quotes ("" inside quotes), line breaks inside quotes. Null at the end.
        // Complete is false when the input ended inside a quoted value (a cut-off download).
        public static List<string> ReadRecord(TextReader r, out bool complete)
        {
            complete = true;
            int c = r.Read();
            if (c == -1) return null;
            var fields = new List<string>();
            var sb = new StringBuilder();
            bool quoted = false, inQuotes = false;
            while (true)
            {
                if (c == -1)
                {
                    if (inQuotes) complete = false;
                    fields.Add(sb.ToString());
                    return fields;
                }
                char ch = (char)c;
                if (inQuotes)
                {
                    if (ch == '"')
                    {
                        if (r.Peek() == '"') { r.Read(); sb.Append('"'); }
                        else inQuotes = false;
                    }
                    else sb.Append(ch);
                }
                else if (ch == '"' && sb.Length == 0 && !quoted) { quoted = true; inQuotes = true; }
                else if (ch == ',') { fields.Add(sb.ToString()); sb.Length = 0; quoted = false; }
                else if (ch == '\r') { if (r.Peek() == '\n') r.Read(); fields.Add(sb.ToString()); return fields; }
                else if (ch == '\n') { fields.Add(sb.ToString()); return fields; }
                else sb.Append(ch);
                c = r.Read();
            }
        }

        public static string Quote(string v)
        {
            if (v == null) return "";
            if (v.IndexOfAny(new char[] { ',', '"', '\r', '\n' }) >= 0 || (v.Length > 0 && (v[0] == ' ' || v[v.Length - 1] == ' ')))
                return "\"" + v.Replace("\"", "\"\"") + "\"";
            return v;
        }

        // A text value that a spreadsheet would run as a formula gets a leading apostrophe. Numbers (also negative) stay as they are.
        public static string NoFormula(string v)
        {
            if (string.IsNullOrEmpty(v)) return v;
            char f = v[0];
            if (f != '=' && f != '+' && f != '-' && f != '@' && f != '\t' && f != '\r') return v;
            double d;
            if (double.TryParse(v, NumberStyles.Float, CultureInfo.InvariantCulture, out d)) return v;
            return "'" + v;
        }

        // Tags as InfluxDB 1.x/2.x write them in the CSV "tags" column: k=v,k=v with line-protocol escapes (\, \= \space \\).
        public static Dictionary<string, string> ParseTags(string s)
        {
            var d = new Dictionary<string, string>(StringComparer.Ordinal);
            if (string.IsNullOrEmpty(s)) return d;
            var key = new StringBuilder(); var val = new StringBuilder();
            bool inValue = false;
            for (int i = 0; i < s.Length; i++)
            {
                char ch = s[i];
                if (ch == '\\' && i + 1 < s.Length) { (inValue ? val : key).Append(s[++i]); continue; }
                if (ch == '=' && !inValue) { inValue = true; continue; }
                if (ch == ',') { if (key.Length > 0) d[key.ToString()] = val.ToString(); key.Length = 0; val.Length = 0; inValue = false; continue; }
                (inValue ? val : key).Append(ch);
            }
            if (key.Length > 0) d[key.ToString()] = val.ToString();
            return d;
        }

        public static string NormalizeTime(string v)
        {
            if (string.IsNullOrEmpty(v)) return v;
            long ms;
            if (long.TryParse(v, NumberStyles.Integer, CultureInfo.InvariantCulture, out ms))
            {
                // 1.x/2.x with epoch=ms. Nanoseconds (19 digits) are recognized too.
                if (v.Length >= 18) ms = ms / 1000000;
                return new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc).AddMilliseconds(ms).ToString("yyyy-MM-ddTHH:mm:ss.fffZ", CultureInfo.InvariantCulture);
            }
            DateTime t;
            if (DateTime.TryParse(v, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out t))
                return t.ToString("yyyy-MM-ddTHH:mm:ss.fffZ", CultureInfo.InvariantCulture);
            throw new InvalidDataException("unexpected response: a time that is not one");
        }

        // A hardware label or text value for a shareable export: drive serials in HWiNFO drive sensor names, GPU UUIDs,
        // and any of this PC's known identifiers are removed.
        public static string Sanitize(string v, Regex known)
        {
            if (string.IsNullOrEmpty(v)) return v;
            Match m = DriveSerial.Match(v);
            if (m.Success) v = m.Groups[1].Value + "(serial removed)" + m.Groups[3].Value;
            v = GpuUuid.Replace(v, "GPU-<removed>");
            if (known != null) v = known.Replace(v, "<removed>");
            return v;
        }

        // The form a name has inside a 2.0 sensor's identity (HwinfoMapper.NormalizeName): lower case, everything but
        // letters and digits as one underscore. DESK-TOP is desk_top there.
        public static string NormalForm(string v)
        {
            if (string.IsNullOrEmpty(v)) return "";
            var sb = new StringBuilder(v.Length);
            foreach (char c in v.ToLowerInvariant())
            {
                if (char.IsLetterOrDigit(c)) sb.Append(c);
                else if (sb.Length > 0 && sb[sb.Length - 1] != '_') sb.Append('_');
            }
            return sb.ToString().TrimEnd('_');
        }

        // The values, then the normal form of each that has another one.
        public static string[] WithNormalForms(string[] values)
        {
            var all = new List<string>();
            if (values == null) return all.ToArray();
            all.AddRange(values);
            foreach (string v in values)
            {
                string n = NormalForm(v);
                if (n.Length >= 3 && !string.Equals(n, v, StringComparison.OrdinalIgnoreCase) && !all.Contains(n)) all.Add(n);
            }
            return all.ToArray();
        }

        public static Regex KnownRegex(string[] values)
        {
            values = WithNormalForms(values);
            var parts = new List<string>();
            var list = new List<string>();
            if (values != null) foreach (string x in values) if (!string.IsNullOrEmpty(x) && x.Length >= 3 && !list.Contains(x)) list.Add(x);
            list.Sort(delegate (string a, string b) { return b.Length.CompareTo(a.Length); });
            foreach (string x in list)
            {
                string e = Regex.Escape(x);
                // An address or number-like value only as a whole: 10.0.0.1 is not part of 10.0.0.15.
                if (Regex.IsMatch(x, @"^[0-9.:_]+$")) e = @"(?<![0-9.])" + e + @"(?![0-9])";
                parts.Add(e);
            }
            if (parts.Count == 0) return null;
            return new Regex("(?:" + string.Join("|", parts.ToArray()) + ")", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
        }

        // Rules per output column: time (normalized to UTC ISO 8601), num (as returned), text (sanitized when shareable),
        // adapter (text, with 2.0 network adapter names numbered when shareable),
        // raw (as returned). Text values are protected against spreadsheet formulas. An output column is read from the
        // input column of the same name, else from the InfluxDB "tags" column. maxRows caps the rows written;
        // dropLastRecord drops a record that a byte limit may have cut off.
        public static DiagCsvResult Transform(string inPath, string outPath, string[] columns, string[] rules, string[] tagColumns,
            string[] knownValues, bool shareable, long maxRows, bool dropLastRecord)
        {
            var res = new DiagCsvResult();
            Regex known = shareable ? KnownRegex(knownValues) : null;
            var series = new HashSet<string>(StringComparer.Ordinal);
            var adapters = new Dictionary<string, string>(StringComparer.Ordinal);
            var enc = new UTF8Encoding(false);
            using (var r = new StreamReader(inPath, enc, true, 1 << 16))
            using (var w = new StreamWriter(outPath, false, enc, 1 << 16))
            {
                w.NewLine = "\n";
                bool complete;
                List<string> header = ReadRecord(r, out complete);
                if (header == null || (header.Count == 1 && header[0].Length == 0))
                {
                    w.WriteLine(string.Join(",", Array.ConvertAll(columns, Quote)));
                    return res;
                }
                var index = new Dictionary<string, int>(StringComparer.Ordinal);
                // InfluxDB 1.x/2.x CSV starts with "name,tags": that "name" is the measurement, not a tag or field called name.
                bool measurementFirst = header.Count > 1 && header[0] == "name" && header[1] == "tags";
                for (int i = measurementFirst ? 1 : 0; i < header.Count; i++) if (!index.ContainsKey(header[i])) index[header[i]] = i;
                if (!index.ContainsKey("time")) throw new InvalidDataException("unexpected response: no time column");
                int tagsAt = index.ContainsKey("tags") ? index["tags"] : -1;
                var missing = new List<string>();
                var src = new int[columns.Length];
                for (int i = 0; i < columns.Length; i++)
                {
                    src[i] = index.ContainsKey(columns[i]) ? index[columns[i]] : -1;
                    if (src[i] < 0 && tagsAt < 0) missing.Add(columns[i]);
                }
                res.MissingColumns = missing.ToArray();
                var tagIdx = new List<int>();
                if (tagColumns != null) foreach (string t in tagColumns) { int k = Array.IndexOf(columns, t); if (k >= 0) tagIdx.Add(k); }
                w.WriteLine(string.Join(",", Array.ConvertAll(columns, Quote)));

                List<string> rec = ReadRecord(r, out complete);
                var outv = new string[columns.Length];
                while (rec != null)
                {
                    List<string> next = ReadRecord(r, out complete);
                    bool last = next == null;
                    if (last && dropLastRecord) break;
                    bool repeatedHeader = rec.Count == header.Count && rec[index["time"]] == "time";
                    if (!(rec.Count == 1 && rec[0].Length == 0) && !repeatedHeader)
                    {
                        if (rec.Count != header.Count) throw new InvalidDataException("unexpected response: a row with " + rec.Count + " values for " + header.Count + " columns");
                        if (res.Rows >= maxRows) { res.RowLimitReached = true; break; }
                        Dictionary<string, string> tags = tagsAt >= 0 ? ParseTags(rec[tagsAt]) : null;
                        for (int i = 0; i < columns.Length; i++)
                        {
                            string v = "";
                            if (src[i] >= 0) v = rec[src[i]];
                            else if (tags != null && tags.ContainsKey(columns[i])) v = tags[columns[i]];
                            switch (rules[i])
                            {
                                case "time": v = NormalizeTime(v); break;
                                case "num": break;
                                case "text": v = NoFormula(shareable ? Sanitize(v, known) : v); break;
                                case "adapter": v = NoFormula(shareable ? Pseudonym(v, adapters, known) : v); break;
                                default: v = NoFormula(v); break;
                            }
                            outv[i] = v;
                        }
                        if (tagIdx.Count > 0)
                        {
                            var key = new StringBuilder();
                            foreach (int k in tagIdx) key.Append(outv[k]).Append('\u0001');
                            series.Add(key.ToString());
                        }
                        string t0 = outv[Array.IndexOf(rules, "time")];
                        if (res.FirstTime == null || string.CompareOrdinal(t0, res.FirstTime) < 0) res.FirstTime = t0;
                        if (res.LastTime == null || string.CompareOrdinal(t0, res.LastTime) > 0) res.LastTime = t0;
                        w.WriteLine(string.Join(",", Array.ConvertAll(outv, Quote)));
                        res.Rows++;
                    }
                    rec = next;
                }
            }
            res.Series = series.Count;
            return res;
        }

        // A 2.0 sensor identity in a shareable export: a network adapter's name (the connection's, which the user can
        // choose) is replaced by a number, the same one for the same adapter within a file. Others are sanitized.
        public static string Pseudonym(string v, Dictionary<string, string> seen, Regex known)
        {
            if (string.IsNullOrEmpty(v) || !v.StartsWith("nic[", StringComparison.Ordinal)) return Sanitize(v, known);
            string alias;
            if (!seen.TryGetValue(v, out alias)) { alias = "nic[adapter " + (seen.Count + 1) + "]"; seen[v] = alias; }
            return alias;
        }

        // The first leak in a text stream, or null: what kind (never the value) and on which line.
        // secrets: always checked, exact; known: this PC's identifiers (case-insensitive); patterns: generic formats.
        public static string FindLeak(TextReader r, string[] secrets, string[] secretKinds, string[] known, string[] knownKinds, string[] patterns, string[] patternKinds)
        {
            var kr = new List<Regex>();
            if (known != null) for (int i = 0; i < known.Length; i++) kr.Add(KnownRegex(new string[] { known[i] }));
            var pr = new List<Regex>();
            if (patterns != null) foreach (string p in patterns) pr.Add(new Regex(p, RegexOptions.CultureInvariant));
            string line; long n = 0;
            while ((line = r.ReadLine()) != null)
            {
                n++;
                if (secrets != null) for (int i = 0; i < secrets.Length; i++)
                    if (!string.IsNullOrEmpty(secrets[i]) && line.IndexOf(secrets[i], StringComparison.Ordinal) >= 0) return secretKinds[i] + " on line " + n;
                for (int i = 0; i < kr.Count; i++) if (kr[i] != null && kr[i].IsMatch(line)) return knownKinds[i] + " on line " + n;
                for (int i = 0; i < pr.Count; i++) if (pr[i].IsMatch(line)) return patternKinds[i] + " on line " + n;
            }
            return null;
        }
    }
}
