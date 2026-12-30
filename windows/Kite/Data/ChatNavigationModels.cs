using System.Text;
using System.Text.Json;

namespace Kite;

internal sealed record ChatTurnStop(
    string Id,
    int Ordinal,
    string QuestionPreview,
    string AnswerPreview);

/// <summary>Shared §4.1.4 chronological turn index over ConversationMirror items.</summary>
internal static class ChatTurnIndex
{
    public const int MaxQuestionPreviewLength = 80;
    public const int MaxAnswerPreviewLength = 96;
    public const int MaxVisibleStops = 24;

    public static bool IsSkillContextOnly(JsonElement item)
    {
        var blocks = item.Field("blocks");
        if (blocks.ValueKind != JsonValueKind.Array) return false;
        int count = 0;
        foreach (var block in blocks.EnumerateArray())
        {
            count++;
            if (block.Field("SkillContext").ValueKind != JsonValueKind.Object) return false;
        }
        return count > 0;
    }

    public static bool IsGlobalChatInstructions(JsonElement item)
    {
        if (item.Text("role") != "User") return false;
        var blocks = item.Field("blocks");
        if (blocks.ValueKind != JsonValueKind.Array) return false;
        var textBuilder = new StringBuilder();
        int count = 0;
        foreach (var block in blocks.EnumerateArray())
        {
            count++;
            var textObj = block.Field("Text");
            if (textObj.ValueKind != JsonValueKind.Object) return false;
            if (textBuilder.Length > 0) textBuilder.Append('\n');
            textBuilder.Append(textObj.Text("text"));
        }
        if (count == 0) return false;
        string trimmed = textBuilder.ToString().Trim();
        int nl = trimmed.IndexOfAny(['\r', '\n']);
        if (nl < 0) return false;
        string firstLine = trimmed[..nl].Trim();
        if (firstLine != "# AGENTS.md instructions") return false;
        string body = trimmed[(nl + 1)..].Trim();
        if (!body.StartsWith("<INSTRUCTIONS>", StringComparison.Ordinal)) return false;
        int endIdx = body.IndexOf("</INSTRUCTIONS>", StringComparison.Ordinal);
        if (endIdx < 0) return false;
        string suffix = body[(endIdx + "</INSTRUCTIONS>".Length)..].Trim();
        if (suffix.Length == 0) return true;
        return suffix.StartsWith("<environment_context>", StringComparison.Ordinal)
            && suffix.EndsWith("</environment_context>", StringComparison.Ordinal);
    }

    public static IReadOnlyList<ChatTurnStop> Build(IReadOnlyList<JsonElement> items)
    {
        var stops = new List<ChatTurnStop>();
        string? currentFinalAnswer = null;
        string? currentAnyAnswer = null;

        void FinalizeCurrentTurn()
        {
            if (stops.Count == 0) return;
            string answer = currentFinalAnswer ?? currentAnyAnswer ?? "";
            if (answer.Length > 0)
            {
                var prev = stops[^1];
                stops[^1] = prev with { AnswerPreview = answer };
            }
            currentFinalAnswer = null;
            currentAnyAnswer = null;
        }

        foreach (var item in items)
        {
            string role = item.Text("role");
            if (role == "User")
            {
                if (!IsSubstantiveUserTurn(item)) continue;
                string preview = UserQuestionPreview(item);
                FinalizeCurrentTurn();
                stops.Add(new ChatTurnStop(item.Text("id"), stops.Count + 1, preview, ""));
            }
            else if (role == "Assistant")
            {
                if (stops.Count == 0 || IsSkillContextOnly(item)) continue;
                string preview = AssistantAnswerPreview(item);
                if (preview.Length == 0) continue;
                currentAnyAnswer = preview;
                if (!item.Flag("intermediate"))
                {
                    currentFinalAnswer = preview;
                }
            }
        }

        FinalizeCurrentTurn();
        return stops;
    }

    public static string? TurnIdContaining(
        string itemId,
        IReadOnlyList<JsonElement> items,
        IReadOnlyList<ChatTurnStop> stops)
    {
        if (stops.Count == 0 || string.IsNullOrEmpty(itemId)) return null;
        var stopIds = stops.Select(s => s.Id).ToHashSet(StringComparer.Ordinal);
        string? activeTurn = null;
        foreach (var item in items)
        {
            string id = item.Text("id");
            if (stopIds.Contains(id)) activeTurn = id;
            if (id == itemId) return activeTurn;
        }
        return null;
    }

    public static IReadOnlyList<ChatTurnStop> SampleStops(
        IReadOnlyList<ChatTurnStop> stops,
        int limit = MaxVisibleStops,
        IReadOnlySet<string>? pinnedIds = null)
    {
        if (limit <= 0 || stops.Count == 0) return Array.Empty<ChatTurnStop>();
        if (stops.Count <= limit) return stops;
        if (limit == 1) return [stops[^1]];

        int lastIndex = stops.Count - 1;
        var selectedIndices = new int[limit];
        for (int slot = 0; slot < limit; slot++)
        {
            double scaled = (double)slot * lastIndex / (limit - 1);
            selectedIndices[slot] = (int)Math.Round(scaled, MidpointRounding.AwayFromZero);
        }

        if (pinnedIds is { Count: > 0 })
        {
            var selectedSet = new HashSet<int>(selectedIndices);
            var pinnedIndices = new List<int>();
            for (int i = 0; i < stops.Count; i++)
            {
                if (pinnedIds.Contains(stops[i].Id)) pinnedIndices.Add(i);
            }
            var pinnedSet = new HashSet<int>(pinnedIndices);

            foreach (int pinned in pinnedIndices)
            {
                if (selectedSet.Contains(pinned)) continue;
                int replacementPos = BestReplacementSlot(selectedIndices, pinned, pinnedSet, lastIndex, protectEndpoints: true);
                if (replacementPos < 0)
                {
                    replacementPos = BestReplacementSlot(selectedIndices, pinned, pinnedSet, lastIndex, protectEndpoints: false);
                }
                if (replacementPos < 0) break;
                selectedSet.Remove(selectedIndices[replacementPos]);
                selectedIndices[replacementPos] = pinned;
                selectedSet.Add(pinned);
            }
        }

        Array.Sort(selectedIndices);
        var result = new List<ChatTurnStop>(limit);
        for (int i = 0; i < selectedIndices.Length; i++)
        {
            if (i > 0 && selectedIndices[i] == selectedIndices[i - 1]) continue;
            result.Add(stops[selectedIndices[i]]);
        }
        return result;
    }

    private static int BestReplacementSlot(
        int[] selectedIndices,
        int target,
        HashSet<int> pinned,
        int lastIndex,
        bool protectEndpoints)
    {
        int bestPos = -1;
        int bestDistance = int.MaxValue;
        for (int pos = 0; pos < selectedIndices.Length; pos++)
        {
            int candidate = selectedIndices[pos];
            if (pinned.Contains(candidate)) continue;
            if (protectEndpoints && (candidate == 0 || candidate == lastIndex)) continue;
            int distance = Math.Abs(candidate - target);
            if (distance < bestDistance)
            {
                bestDistance = distance;
                bestPos = pos;
            }
        }
        return bestPos;
    }

    /// <summary>§4.4 Strips Markdown syntax into plain text in strictly linear O(maxSourceCharacters) time.</summary>
    public static string StripMarkdown(string text, int maxSourceCharacters = 1024)
    {
        if (string.IsNullOrEmpty(text) || maxSourceCharacters <= 0) return "";
        string slice = text.Length > maxSourceCharacters ? text[..maxSourceCharacters] : text;

        var outputSegments = new List<string>();
        var proseBuffer = new List<string>();
        (char FenceChar, int MinLength)? openFence = null;

        void FlushProse()
        {
            if (proseBuffer.Count == 0) return;
            string joined = string.Join(" ", proseBuffer);
            proseBuffer.Clear();
            string stripped = StripInlineMarkdown(joined);
            if (stripped.Length > 0) outputSegments.Add(stripped);
        }

        int pos = 0;
        int len = slice.Length;
        while (pos <= len)
        {
            int lineStart = pos;
            while (pos < len && slice[pos] != '\n' && slice[pos] != '\r') pos++;
            ReadOnlySpan<char> rawLine = slice.AsSpan(lineStart, pos - lineStart);
            if (pos < len)
            {
                if (slice[pos] == '\r' && pos + 1 < len && slice[pos + 1] == '\n') pos += 2;
                else pos += 1;
            }
            else
            {
                pos = len + 1;
            }

            ReadOnlySpan<char> trimmed = TrimLeadingHorizontalWhitespace(rawLine);
            if (openFence is { } fence)
            {
                if (IsClosingCodeFence(trimmed, fence.FenceChar, fence.MinLength))
                {
                    openFence = null;
                }
                else
                {
                    string codeLine = trimmed.Trim().ToString();
                    if (codeLine.Length > 0) outputSegments.Add(codeLine);
                }
                continue;
            }

            if (TryOpeningCodeFence(trimmed, out char fChar, out int fLen))
            {
                FlushProse();
                openFence = (fChar, fLen);
                continue;
            }

            if (trimmed.IsEmpty)
            {
                FlushProse();
                continue;
            }

            if (IsHorizontalRule(trimmed) || IsReferenceLinkDefinition(trimmed))
            {
                FlushProse();
                continue;
            }

            ReadOnlySpan<char> blockStripped = StripBlockPrefixes(trimmed);
            if (!blockStripped.IsEmpty)
            {
                proseBuffer.Add(blockStripped.ToString());
            }
        }

        FlushProse();
        return string.Join(" ", outputSegments);
    }

    /// <summary>CommonMark §4.5 opening fence: 3+ `` ` `` with NO backtick in info string, or 3+ `~`.</summary>
    private static bool TryOpeningCodeFence(ReadOnlySpan<char> line, out char fenceChar, out int length)
    {
        fenceChar = '\0';
        length = 0;
        if (line.IsEmpty) return false;
        char first = line[0];
        if (first != '`' && first != '~') return false;
        int run = 0;
        while (run < line.Length && line[run] == first) run++;
        if (run < 3) return false;
        ReadOnlySpan<char> rest = line[run..];
        if (first == '`' && rest.IndexOf('`') >= 0) return false;
        fenceChar = first;
        length = run;
        return true;
    }

    private static bool IsClosingCodeFence(ReadOnlySpan<char> line, char fenceChar, int minLength)
    {
        int run = 0;
        while (run < line.Length && line[run] == fenceChar) run++;
        if (run < minLength) return false;
        for (int i = run; i < line.Length; i++)
        {
            if (line[i] != ' ' && line[i] != '\t') return false;
        }
        return true;
    }

    /// <summary>CommonMark §4.7 reference link definition: `[label]: destination [optional-title]`.</summary>
    private static bool IsReferenceLinkDefinition(ReadOnlySpan<char> line)
    {
        if (line.Length < 4 || line[0] != '[') return false;
        int idx = 1;
        bool hasLabelChar = false;
        int closeBracket = -1;
        while (idx < line.Length)
        {
            char ch = line[idx];
            if (ch == '\\')
            {
                if (idx + 1 < line.Length) { hasLabelChar = true; idx += 2; continue; }
                return false;
            }
            if (ch == '[') return false;
            if (ch == ']') { closeBracket = idx; break; }
            if (!char.IsWhiteSpace(ch)) hasLabelChar = true;
            idx++;
        }
        if (!hasLabelChar || closeBracket < 0) return false;
        int afterBracket = closeBracket + 1;
        if (afterBracket >= line.Length || line[afterBracket] != ':') return false;

        ReadOnlySpan<char> dest = TrimLeadingHorizontalWhitespace(line[(afterBracket + 1)..]);
        if (dest.IsEmpty) return false;

        if (dest[0] == '<')
        {
            int closeAngle = dest[1..].IndexOf('>');
            if (closeAngle < 0) return false;
            dest = dest[(closeAngle + 2)..];
        }
        else
        {
            int tok = 0;
            while (tok < dest.Length && !char.IsWhiteSpace(dest[tok])) tok++;
            if (tok == 0) return false;
            dest = dest[tok..];
        }

        ReadOnlySpan<char> trailing = TrimLeadingHorizontalWhitespace(dest).TrimEnd();
        if (trailing.IsEmpty) return true;
        char quote = trailing[0];
        if (quote is '"' or '\'' or '(')
        {
            char closing = quote == '(' ? ')' : quote;
            return trailing.Length >= 2 && trailing[^1] == closing;
        }
        return false;
    }

    private static bool IsHorizontalRule(ReadOnlySpan<char> line)
    {
        char marker = '\0';
        int count = 0;
        for (int i = 0; i < line.Length; i++)
        {
            char c = line[i];
            if (c is ' ' or '\t') continue;
            if (marker == '\0')
            {
                if (c is not ('-' or '*' or '_')) return false;
                marker = c;
            }
            else if (c != marker)
            {
                return false;
            }
            count++;
        }
        return count >= 3;
    }

    private static ReadOnlySpan<char> TrimLeadingHorizontalWhitespace(ReadOnlySpan<char> s)
    {
        int i = 0;
        while (i < s.Length && (s[i] == ' ' || s[i] == '\t')) i++;
        return s[i..];
    }

    private static ReadOnlySpan<char> StripBlockPrefixes(ReadOnlySpan<char> line)
    {
        ReadOnlySpan<char> s = line;
        while (true)
        {
            s = TrimLeadingHorizontalWhitespace(s);
            if (s.IsEmpty) break;

            // Blockquote prefix: `> ` or `>`
            if (s[0] == '>')
            {
                s = s[1..];
                if (!s.IsEmpty && s[0] == ' ') s = s[1..];
                continue;
            }

            // ATX heading prefix: `### `
            if (s[0] == '#')
            {
                int hashes = 0;
                while (hashes < s.Length && s[hashes] == '#') hashes++;
                if (hashes <= 6 && (hashes == s.Length || s[hashes] == ' ' || s[hashes] == '\t'))
                {
                    s = TrimLeadingHorizontalWhitespace(s[hashes..]);
                    while (!s.IsEmpty && (s[^1] == ' ' || s[^1] == '\t')) s = s[..^1];
                    if (!s.IsEmpty && s[^1] == '#')
                    {
                        int end = s.Length;
                        while (end > 0 && s[end - 1] == '#') end--;
                        if (end == 0 || s[end - 1] == ' ') s = s[..end];
                    }
                    continue;
                }
            }

            // Unordered list bullet: `- `, `* `, `+ `, `• ` + optional task checkbox
            if (s[0] is '-' or '*' or '+' or '•' && s.Length >= 2 && (s[1] == ' ' || s[1] == '\t'))
            {
                s = TrimLeadingHorizontalWhitespace(s[1..]);
                if (s.Length >= 4 && s[0] == '[' && (s[1] is ' ' or 'x' or 'X') && s[2] == ']' && s[3] == ' ')
                {
                    s = s[4..];
                }
                continue;
            }

            // Ordered list prefix: `1. ` or `1) `
            int digits = 0;
            while (digits < s.Length && digits < 4 && s[digits] is >= '0' and <= '9') digits++;
            if (digits > 0 && digits + 1 < s.Length && (s[digits] is '.' or ')') && s[digits + 1] == ' ')
            {
                s = s[(digits + 2)..];
                continue;
            }

            break;
        }
        return s;
    }

    private struct DelimRun
    {
        public char Marker;
        public int Start;
        public int End;
        public int Remaining;
        public bool CanOpen;
        public bool CanClose;
    }

    private static string StripInlineMarkdown(string line)
    {
        int n = line.Length;
        if (n == 0) return "";

        // Precompute backtick runs by length for strictly linear O(n) code-span matching.
        var backtickRunsByLength = new Dictionary<int, List<int>>();
        for (int k = 0; k < n;)
        {
            if (line[k] == '`')
            {
                int run = 0;
                while (k + run < n && line[k + run] == '`') run++;
                if (!backtickRunsByLength.TryGetValue(run, out var positions))
                {
                    positions = [];
                    backtickRunsByLength[run] = positions;
                }
                positions.Add(k);
                k += run;
            }
            else
            {
                k++;
            }
        }

        var codeSpanEnd = new int[n];
        Array.Fill(codeSpanEnd, -1);
        var runCursorByLength = new Dictionary<int, int>();
        var matchingBracket = new int[n];
        Array.Fill(matchingBracket, -1);
        var bracketStack = new Stack<int>();

        for (int k = 0; k < n;)
        {
            char ch = line[k];
            if (ch == '\\' && k + 1 < n)
            {
                k += 2;
                continue;
            }
            if (ch == '`')
            {
                int run = 0;
                while (k + run < n && line[k + run] == '`') run++;
                if (backtickRunsByLength.TryGetValue(run, out var positions))
                {
                    int cursor = runCursorByLength.GetValueOrDefault(run, 0);
                    while (cursor < positions.Count && positions[cursor] <= k) cursor++;
                    runCursorByLength[run] = cursor;
                    if (cursor < positions.Count)
                    {
                        int closeStart = positions[cursor];
                        codeSpanEnd[k] = closeStart + run;
                        k = closeStart + run;
                        continue;
                    }
                }
                k += run;
                continue;
            }
            if (ch == '[')
            {
                bracketStack.Push(k);
            }
            else if (ch == ']' && bracketStack.Count > 0)
            {
                matchingBracket[bracketStack.Pop()] = k;
            }
            k++;
        }

        int FindBalancedClosingParen(int start)
        {
            int depth = 1;
            for (int j = start; j < n;)
            {
                char ch = line[j];
                if (ch == '\\' && j + 1 < n) { j += 2; continue; }
                if (ch == '(') depth++;
                else if (ch == ')')
                {
                    depth--;
                    if (depth == 0) return j;
                }
                j++;
            }
            return -1;
        }

        // Pass 1: escapes, inline code spans (marked literal so Pass 2 never corrupts `__init__.py` or `a * b * c`),
        // and links/images with nested labels, balanced URL parentheses, and truncated destinations.
        var tokens = new List<(char Ch, bool Literal)>(n);
        for (int i = 0; i < n;)
        {
            char c = line[i];
            if (c == '\\' && i + 1 < n && "*_`~#[]()!>\\-".IndexOf(line[i + 1]) >= 0)
            {
                tokens.Add((line[i + 1], true));
                i += 2;
                continue;
            }

            if (c == '`')
            {
                int ticks = 0;
                while (i + ticks < n && line[i + ticks] == '`') ticks++;
                int endAfterTicks = codeSpanEnd[i];
                if (endAfterTicks > i + ticks)
                {
                    int innerStart = i + ticks;
                    int innerLen = (endAfterTicks - ticks) - innerStart;
                    string inner = line.Substring(innerStart, innerLen).Trim();
                    foreach (char ch in inner) tokens.Add((ch, true));
                    i = endAfterTicks;
                }
                else
                {
                    // Unclosed backtick run (e.g. truncated span): strip only the backticks.
                    i += ticks;
                }
                continue;
            }

            if (c == '[' || (c == '!' && i + 1 < n && line[i + 1] == '['))
            {
                int openBracket = c == '!' ? i + 1 : i;
                int labelStart = openBracket + 1;
                int closeBracket = matchingBracket[openBracket];
                if (closeBracket >= labelStart)
                {
                    int afterBracket = closeBracket + 1;
                    if (afterBracket < n && line[afterBracket] == '(')
                    {
                        string labelSub = line.Substring(labelStart, closeBracket - labelStart);
                        string strippedLabel = StripInlineMarkdown(labelSub);
                        foreach (char ch in strippedLabel) tokens.Add((ch, true));
                        int closeParen = FindBalancedClosingParen(afterBracket + 1);
                        i = closeParen >= 0 ? closeParen + 1 : n;
                        continue;
                    }
                    if (afterBracket < n && line[afterBracket] == '[')
                    {
                        string labelSub = line.Substring(labelStart, closeBracket - labelStart);
                        string strippedLabel = StripInlineMarkdown(labelSub);
                        foreach (char ch in strippedLabel) tokens.Add((ch, true));
                        int closeRef = matchingBracket[afterBracket];
                        i = closeRef > afterBracket ? closeRef + 1 : n;
                        continue;
                    }
                }
            }

            tokens.Add((c, false));
            i++;
        }

        // Pass 2: CommonMark-style paired emphasis (`*`, `_`) and strikethrough (`~~`).
        // Unpaired/isolated markers (e.g. `2 * 3`, `a * b * c`, intraword `snake_case_id`) remain intact.
        int count = tokens.Count;
        var removed = new bool[count];
        var runs = new List<DelimRun>();

        static bool IsMarkdownPunct(char ch) => char.IsPunctuation(ch) || char.IsSymbol(ch);

        for (int idx = 0; idx < count;)
        {
            var tok = tokens[idx];
            if (!tok.Literal && (tok.Ch is '*' or '_' or '~'))
            {
                char marker = tok.Ch;
                int end = idx + 1;
                while (end < count && !tokens[end].Literal && tokens[end].Ch == marker) end++;
                int runLen = end - idx;
                if (marker == '~' && runLen != 2) { idx = end; continue; }

                bool prevWS = idx == 0 || char.IsWhiteSpace(tokens[idx - 1].Ch);
                bool nextWS = end == count || char.IsWhiteSpace(tokens[end].Ch);
                bool prevPunct = idx > 0 && IsMarkdownPunct(tokens[idx - 1].Ch);
                bool nextPunct = end < count && IsMarkdownPunct(tokens[end].Ch);

                bool leftFlanking = !nextWS && (!nextPunct || prevWS || prevPunct);
                bool rightFlanking = !prevWS && (!prevPunct || nextWS || nextPunct);
                bool canOpen;
                bool canClose;
                if (marker == '*')
                {
                    canOpen = leftFlanking;
                    canClose = rightFlanking;
                }
                else if (marker == '_')
                {
                    canOpen = leftFlanking && (!rightFlanking || prevPunct);
                    canClose = rightFlanking && (!leftFlanking || nextPunct);
                }
                else
                {
                    canOpen = !nextWS;
                    canClose = !prevWS;
                }

                if (canOpen || canClose)
                {
                    runs.Add(new DelimRun
                    {
                        Marker = marker,
                        Start = idx,
                        End = end,
                        Remaining = runLen,
                        CanOpen = canOpen,
                        CanClose = canClose,
                    });
                }
                idx = end;
            }
            else
            {
                idx++;
            }
        }

        var openStack = new List<int>();
        for (int rIdx = 0; rIdx < runs.Count; rIdx++)
        {
            if (runs[rIdx].CanClose)
            {
                while (runs[rIdx].Remaining > 0)
                {
                    int stackPos = -1;
                    for (int s = openStack.Count - 1; s >= 0; s--)
                    {
                        int cand = openStack[s];
                        if (runs[cand].Marker == runs[rIdx].Marker && runs[cand].Remaining > 0)
                        {
                            stackPos = s;
                            break;
                        }
                    }
                    if (stackPos < 0) break;

                    int openIdx = openStack[stackPos];
                    var openRun = runs[openIdx];
                    var closeRun = runs[rIdx];
                    int take = closeRun.Marker == '~' ? 2 : (openRun.Remaining >= 2 && closeRun.Remaining >= 2 ? 2 : 1);

                    int openRemoveStart = openRun.Start + (openRun.Remaining - take);
                    for (int p = openRemoveStart; p < openRemoveStart + take; p++) removed[p] = true;

                    int closeAlreadyRemoved = (closeRun.End - closeRun.Start) - closeRun.Remaining;
                    int closeRemoveStart = closeRun.Start + closeAlreadyRemoved;
                    for (int p = closeRemoveStart; p < closeRemoveStart + take; p++) removed[p] = true;

                    openRun.Remaining -= take;
                    closeRun.Remaining -= take;
                    runs[openIdx] = openRun;
                    runs[rIdx] = closeRun;

                    if (stackPos + 1 < openStack.Count)
                    {
                        openStack.RemoveRange(stackPos + 1, openStack.Count - (stackPos + 1));
                    }
                    if (openRun.Remaining == 0)
                    {
                        openStack.RemoveAt(stackPos);
                    }
                }
            }
            if (runs[rIdx].CanOpen && runs[rIdx].Remaining > 0)
            {
                openStack.Add(rIdx);
            }
        }

        var sb = new StringBuilder(count);
        for (int p = 0; p < count; p++)
        {
            if (!removed[p]) sb.Append(tokens[p].Ch);
        }
        return sb.ToString();
    }

    /// <summary>Strips Markdown syntax from a bounded prefix and collapses whitespace to `maxLength` plain-text chars.</summary>
    public static string CollapsedPreview(string text, int maxLength)
    {
        if (maxLength <= 0 || string.IsNullOrEmpty(text)) return "";
        string plain = StripMarkdown(text, Math.Max(256, maxLength * 6));
        return CollapsePlainText(plain, maxLength);
    }

    /// <summary>Collapses whitespace to `maxLength` chars WITHOUT stripping Markdown (for literal filenames, skills, and search snippets).</summary>
    public static string CollapsePlainText(string text, int maxLength)
    {
        if (maxLength <= 0 || string.IsNullOrEmpty(text)) return "";
        var sb = new StringBuilder(Math.Min(text.Length, maxLength + 1));
        int count = 0;
        bool pendingSpace = false;
        bool truncated = false;

        foreach (char ch in text)
        {
            if (char.IsWhiteSpace(ch))
            {
                if (count > 0) pendingSpace = true;
                continue;
            }
            if (count >= maxLength)
            {
                truncated = true;
                break;
            }
            if (pendingSpace)
            {
                if (count + 1 >= maxLength)
                {
                    truncated = true;
                    break;
                }
                sb.Append(' ');
                count++;
                pendingSpace = false;
            }
            sb.Append(ch);
            count++;
        }

        if (truncated)
        {
            while (sb.Length > 0 && sb[^1] == ' ') sb.Length--;
            sb.Append('…');
        }
        return sb.ToString();
    }

    /// <summary>Preserves turn boundaries from raw substantive user content even if Markdown strips to empty (e.g. `![](img.png)`).</summary>
    private static bool IsSubstantiveUserTurn(JsonElement item)
    {
        if (IsGlobalChatInstructions(item) || IsSkillContextOnly(item)) return false;
        return HasSubstantiveUserContent(item.Array("blocks"));
    }

    private static bool HasSubstantiveUserContent(IEnumerable<JsonElement> blocks)
    {
        foreach (var block in blocks)
        {
            var textObj = block.Field("Text");
            if (textObj.ValueKind == JsonValueKind.Object && !string.IsNullOrWhiteSpace(textObj.Text("text")))
                return true;

            var reply = block.Field("QuestionReply").Field("reply");
            if (reply.ValueKind == JsonValueKind.Object
                && (!string.IsNullOrWhiteSpace(reply.Text("answer")) || !string.IsNullOrWhiteSpace(reply.Text("question"))))
                return true;

            var file = block.Field("Attachment").Field("file");
            if (file.ValueKind == JsonValueKind.Object && !string.IsNullOrWhiteSpace(file.Text("name")))
                return true;

            var skills = block.Field("SkillSelection");
            if (skills.ValueKind == JsonValueKind.Object && skills.Array("names").Any(n => !string.IsNullOrWhiteSpace(n.Text())))
                return true;

            var snapshot = block.Field("Embed").Field("reference").Field("Snapshot");
            if (snapshot.ValueKind == JsonValueKind.Object && HasSubstantiveUserContent(snapshot.Array("blocks")))
                return true;
        }
        return false;
    }

    private static string UserQuestionPreview(JsonElement item)
    {
        string prose = ExtractProsePreview(item.Array("blocks"), MaxQuestionPreviewLength);
        if (prose.Length > 0) return prose;

        foreach (var block in item.Array("blocks"))
        {
            var reply = block.Field("QuestionReply").Field("reply");
            if (reply.ValueKind == JsonValueKind.Object)
            {
                string answer = CollapsedPreview(reply.Text("answer"), MaxQuestionPreviewLength);
                if (answer.Length > 0) return answer;
                string question = CollapsedPreview(reply.Text("question"), MaxQuestionPreviewLength);
                if (question.Length > 0) return question;
            }
        }

        // Literal attachment filenames (e.g. `__init__.py`, `a*b.txt`) must never have Markdown stripped.
        var attachments = item.Array("blocks")
            .Select(b => b.Field("Attachment").Field("file").Text("name").Trim())
            .Where(name => name.Length > 0)
            .ToArray();
        if (attachments.Length > 0)
        {
            return CollapsePlainText(string.Join(", ", attachments), MaxQuestionPreviewLength);
        }

        var skills = item.Array("blocks")
            .SelectMany(b => b.Field("SkillSelection").Array("names"))
            .Select(n => n.Text().Trim())
            .Where(n => n.Length > 0)
            .ToArray();
        if (skills.Length > 0)
        {
            return CollapsePlainText(string.Join(", ", skills), MaxQuestionPreviewLength);
        }

        return "";
    }

    private static string AssistantAnswerPreview(JsonElement item)
    {
        string prose = ExtractProsePreview(item.Array("blocks"), MaxAnswerPreviewLength);
        if (prose.Length > 0) return prose;

        foreach (var block in item.Array("blocks"))
        {
            var reply = block.Field("QuestionReply").Field("reply");
            if (reply.ValueKind == JsonValueKind.Object)
            {
                string answer = CollapsedPreview(reply.Text("answer"), MaxAnswerPreviewLength);
                if (answer.Length > 0) return answer;
            }
        }

        var attachments = item.Array("blocks")
            .Select(b => b.Field("Attachment").Field("file").Text("name").Trim())
            .Where(name => name.Length > 0)
            .ToArray();
        if (attachments.Length > 0)
        {
            return CollapsePlainText(string.Join(", ", attachments), MaxAnswerPreviewLength);
        }

        return "";
    }

    private static string ExtractProsePreview(IEnumerable<JsonElement> blocks, int maxLength)
    {
        if (maxLength <= 0) return "";
        int sourceBudget = Math.Max(256, maxLength * 6);
        var sb = new StringBuilder(Math.Min(sourceBudget, 512));
        CollectBoundedRawText(blocks, sb, sourceBudget);
        if (sb.Length == 0) return "";
        return CollapsePlainText(StripMarkdown(sb.ToString(), sourceBudget), maxLength);
    }

    private static void CollectBoundedRawText(IEnumerable<JsonElement> blocks, StringBuilder sb, int sourceBudget)
    {
        foreach (var block in blocks)
        {
            if (sb.Length >= sourceBudget) return;
            var textObj = block.Field("Text");
            if (textObj.ValueKind == JsonValueKind.Object)
            {
                string value = textObj.Text("text");
                if (value.Length > 0)
                {
                    if (sb.Length > 0) sb.Append('\n');
                    int remaining = sourceBudget - sb.Length;
                    if (remaining <= 0) return;
                    if (value.Length <= remaining) sb.Append(value);
                    else sb.Append(value, 0, remaining);
                }
            }
            var snapshot = block.Field("Embed").Field("reference").Field("Snapshot");
            if (snapshot.ValueKind == JsonValueKind.Object)
            {
                CollectBoundedRawText(snapshot.Array("blocks"), sb, sourceBudget);
            }
        }
    }
}

/// <summary>Device-local bounded bookmark storage keyed by (conversationContext, turnItemId) per §4.1.4.</summary>
internal sealed class ChatBookmarkStore
{
    public const int MaxContexts = 200;
    public const int MaxBookmarksPerContext = 100;

    private readonly string? storagePath;
    private readonly Dictionary<string, List<string>> bookmarksByContext = new(StringComparer.Ordinal);
    private readonly List<string> contextOrder = [];

    public ChatBookmarkStore(string? storagePath = null)
    {
        this.storagePath = storagePath;
        Load();
    }

    public IReadOnlySet<string> GetBookmarks(string conversationContext)
    {
        if (string.IsNullOrEmpty(conversationContext)
            || !bookmarksByContext.TryGetValue(conversationContext, out var list)
            || list.Count == 0)
        {
            return new HashSet<string>(StringComparer.Ordinal);
        }
        return new HashSet<string>(list, StringComparer.Ordinal);
    }

    public bool IsBookmarked(string conversationContext, string turnItemId) =>
        !string.IsNullOrEmpty(conversationContext)
        && !string.IsNullOrEmpty(turnItemId)
        && bookmarksByContext.TryGetValue(conversationContext, out var list)
        && list.Contains(turnItemId);

    public bool Toggle(string conversationContext, string turnItemId)
    {
        if (string.IsNullOrEmpty(conversationContext) || string.IsNullOrEmpty(turnItemId)) return false;
        if (!bookmarksByContext.TryGetValue(conversationContext, out var list))
        {
            list = [];
            bookmarksByContext[conversationContext] = list;
        }
        contextOrder.Remove(conversationContext);
        contextOrder.Add(conversationContext);

        bool nowBookmarked;
        if (list.Remove(turnItemId))
        {
            nowBookmarked = false;
            if (list.Count == 0)
            {
                bookmarksByContext.Remove(conversationContext);
                contextOrder.Remove(conversationContext);
            }
        }
        else
        {
            list.Add(turnItemId);
            while (list.Count > MaxBookmarksPerContext) list.RemoveAt(0);
            nowBookmarked = true;
        }

        while (contextOrder.Count > MaxContexts)
        {
            string oldest = contextOrder[0];
            contextOrder.RemoveAt(0);
            bookmarksByContext.Remove(oldest);
        }

        Save();
        return nowBookmarked;
    }

    private void Load()
    {
        if (string.IsNullOrEmpty(storagePath) || !File.Exists(storagePath)) return;
        try
        {
            string json = File.ReadAllText(storagePath);
            using var doc = JsonDocument.Parse(json);
            if (doc.RootElement.ValueKind != JsonValueKind.Object) return;
            foreach (var prop in doc.RootElement.EnumerateObject())
            {
                if (prop.Value.ValueKind != JsonValueKind.Array) continue;
                var ids = prop.Value.EnumerateArray()
                    .Where(e => e.ValueKind == JsonValueKind.String)
                    .Select(e => e.GetString() ?? "")
                    .Where(id => id.Length > 0)
                    .Distinct(StringComparer.Ordinal)
                    .Take(MaxBookmarksPerContext)
                    .ToList();
                if (ids.Count > 0)
                {
                    bookmarksByContext[prop.Name] = ids;
                    contextOrder.Add(prop.Name);
                }
                if (contextOrder.Count >= MaxContexts) break;
            }
        }
        catch
        {
            // Ignore malformed local bookmark file; never crash startup.
        }
    }

    private void Save()
    {
        if (string.IsNullOrEmpty(storagePath)) return;
        try
        {
            string? dir = Path.GetDirectoryName(storagePath);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            string json = JsonSerializer.Serialize(bookmarksByContext);
            File.WriteAllText(storagePath, json);
        }
        catch
        {
            // Local bookmark persistence failure is non-fatal.
        }
    }
}

internal enum TurnTickColorRole
{
    Outline,
    Muted,
    Link,
    Text,
}

internal readonly record struct TurnTickSpec(
    double Width,
    double Height,
    double CornerRadius,
    TurnTickColorRole ColorRole);

internal readonly record struct PreviewCardRect(
    double Left,
    double Top,
    double Width,
    double Height,
    bool IsClamped)
{
    public double Right => Left + Width;
    public double Bottom => Top + Height;
    public double CenterY => Top + Height / 2.0;
}

/// <summary>§4.1–§4.4 &amp; §5.1 deterministic zero-overlap turn rail and bubble geometry engine.</summary>
internal readonly record struct TurnRailGeometry(
    bool RailVisible,
    double ViewportWidth,
    double ViewportHeight,
    double LeadingPadding,
    double TrailingPadding,
    double ContentMinX,
    double ContentMaxX,
    double ContentWidth,
    double AssistantBubbleMaxWidth,
    double UserBubbleMaxWidth,
    double RailMinX,
    double RailMaxX,
    double RailTop,
    double RailBottom,
    double TickPitch,
    int MaxVisibleTicks)
{
    public const double LeadingInset = 16.0;
    public const double TrailingInsetHidden = 16.0;
    public const double RailGap = 12.0;
    public const double RailWidth = 18.0;
    public const double ScrollbarSafeZone = 14.0;
    public const double TrailingInsetVisible = RailGap + RailWidth + ScrollbarSafeZone; // 44.0

    public const double RailTopInset = 12.0;
    public const double RailBottomInset = 48.0; // Leaves room for "回到最新" pill

    public const double ShowWidthThreshold = 420.0;
    public const double HideWidthThreshold = 400.0;
    public const double MinViewportHeight = 240.0;
    public const int MinTurns = 3;

    public const int RegularPitchTurnThreshold = 14;
    public const double RegularPitch = 10.0;
    public const double CompactPitch = 7.0;

    public const double MaxContentColumnWidth = 820.0;
    public const double MaxAssistantBubbleWidth = 640.0;
    public const double MaxUserBubbleWidth = 340.0;
    public const double UserBubbleLeadingClearanceRatio = 0.15;

    public const int PreviewOpenDelayMs = 120;
    public const int PreviewCloseDelayMs = 200;
    public const double PreviewCardMaxWidth = 280.0;
    public const double PreviewCardMinWidth = 160.0;
    public const double PreviewCardPadding = 12.0;
    public const double PreviewCardCornerRadius = 10.0;
    public const double PreviewCardViewportMargin = 8.0;
    public const double PreviewCardRailGap = 8.0;

    public double RailClearance => RailMinX - ContentMaxX;

    public static int ComputeMaxVisibleTicks(double availableHeight)
    {
        if (availableHeight < CompactPitch * MinTurns) return 0;
        int regularFit = (int)Math.Floor(availableHeight / RegularPitch);
        if (regularFit >= RegularPitchTurnThreshold)
        {
            int compactFit = (int)Math.Floor(availableHeight / CompactPitch);
            return Math.Min(ChatTurnIndex.MaxVisibleStops, Math.Max(regularFit, compactFit));
        }
        int fitCompact = (int)Math.Floor(availableHeight / CompactPitch);
        return Math.Min(ChatTurnIndex.MaxVisibleStops, fitCompact);
    }

    public static double ResolveTickPitch(int visibleStopCount, double availableHeight)
    {
        if (visibleStopCount <= 0) return RegularPitch;
        if (visibleStopCount <= RegularPitchTurnThreshold
            && visibleStopCount * RegularPitch <= availableHeight)
        {
            return RegularPitch;
        }
        return CompactPitch;
    }

    public static TurnRailGeometry Compute(
        double viewportWidth,
        double viewportHeight,
        int turnCount,
        bool previouslyVisible)
    {
        double w = Math.Max(0.0, viewportWidth);
        double h = Math.Max(0.0, viewportHeight);
        double railTop = RailTopInset;
        double railBottom = Math.Max(railTop, h - RailBottomInset);
        double availableRailHeight = Math.Max(0.0, railBottom - railTop);
        int maxTicks = ComputeMaxVisibleTicks(availableRailHeight);

        double widthThreshold = previouslyVisible ? HideWidthThreshold : ShowWidthThreshold;
        bool railVisible = turnCount >= MinTurns
            && w >= widthThreshold
            && h >= MinViewportHeight
            && maxTicks >= MinTurns;

        double trailing = railVisible ? TrailingInsetVisible : TrailingInsetHidden;
        double availableContentWidth = Math.Max(0.0, w - LeadingInset - trailing);
        double contentWidth = Math.Min(MaxContentColumnWidth, availableContentWidth);
        double extra = Math.Max(0.0, availableContentWidth - contentWidth);
        double contentMinX = LeadingInset + extra / 2.0;
        double contentMaxX = contentMinX + contentWidth;

        double railMaxX = Math.Max(0.0, w - ScrollbarSafeZone);
        double railMinX = Math.Max(0.0, railMaxX - RailWidth);

        int visibleStopCount = Math.Min(turnCount, maxTicks);
        double pitch = ResolveTickPitch(visibleStopCount, availableRailHeight);

        double assistantBubbleMax = Math.Min(MaxAssistantBubbleWidth, contentWidth);
        double userBubbleMax = Math.Min(MaxUserBubbleWidth, contentWidth * (1.0 - UserBubbleLeadingClearanceRatio));

        return new TurnRailGeometry(
            RailVisible: railVisible,
            ViewportWidth: w,
            ViewportHeight: h,
            LeadingPadding: LeadingInset,
            TrailingPadding: trailing,
            ContentMinX: contentMinX,
            ContentMaxX: contentMaxX,
            ContentWidth: contentWidth,
            AssistantBubbleMaxWidth: assistantBubbleMax,
            UserBubbleMaxWidth: userBubbleMax,
            RailMinX: railMinX,
            RailMaxX: railMaxX,
            RailTop: railTop,
            RailBottom: railBottom,
            TickPitch: pitch,
            MaxVisibleTicks: maxTicks);
    }

    /// <summary>§4.1 vertical center of tick at index within the centered rail band [RailTop, RailBottom].</summary>
    public static double ComputeTickCenterY(
        int index,
        int visibleCount,
        double railTop,
        double railBottom,
        double pitch)
    {
        if (visibleCount <= 0) return (railTop + railBottom) / 2.0;
        double totalStackHeight = visibleCount * pitch;
        double available = Math.Max(0.0, railBottom - railTop);
        double stackStartY = railTop + Math.Max(0.0, (available - totalStackHeight) / 2.0);
        return stackStartY + (index + 0.5) * pitch;
    }

    /// <summary>§4.4 hover preview card placement centered on hovered tick and clamped inside viewport.</summary>
    public static PreviewCardRect ComputePreviewCardRect(
        double viewportWidth,
        double viewportHeight,
        double railMinX,
        double hoveredTickCenterY,
        double cardHeight)
    {
        double cardWidth = Math.Min(PreviewCardMaxWidth, Math.Max(PreviewCardMinWidth, viewportWidth - 80.0));
        double maxWidthInViewport = Math.Max(0.0, viewportWidth - PreviewCardViewportMargin * 2.0);
        cardWidth = Math.Min(cardWidth, maxWidthInViewport);

        double idealLeft = railMinX - PreviewCardRailGap - cardWidth;
        double left = Math.Clamp(idealLeft, PreviewCardViewportMargin, Math.Max(PreviewCardViewportMargin, viewportWidth - PreviewCardViewportMargin - cardWidth));

        double maxCardHeight = Math.Max(0.0, viewportHeight - PreviewCardViewportMargin * 2.0);
        double clampedHeight = Math.Min(Math.Max(0.0, cardHeight), maxCardHeight);

        double idealTop = hoveredTickCenterY - clampedHeight / 2.0;
        double minTop = PreviewCardViewportMargin;
        double maxTop = Math.Max(minTop, viewportHeight - PreviewCardViewportMargin - clampedHeight);
        double top = Math.Clamp(idealTop, minTop, maxTop);
        bool isClamped = Math.Abs(top - idealTop) > 0.001;

        return new PreviewCardRect(left, top, cardWidth, clampedHeight, isClamped);
    }

    /// <summary>§4.3 tick visual table (bookmark uses Link, never Action orange).</summary>
    public static TurnTickSpec ResolveTickVisual(
        bool isCurrent,
        bool isBookmarked,
        bool isHovered,
        bool isRailHovered)
    {
        if (isHovered)
        {
            return new(16.0, 2.0, 1.0, TurnTickColorRole.Text);
        }
        if (isCurrent && isBookmarked)
        {
            return new(16.0, 2.0, 1.0, TurnTickColorRole.Link);
        }
        if (isCurrent)
        {
            return new(16.0, 2.0, 1.0, TurnTickColorRole.Text);
        }
        if (isBookmarked)
        {
            return new(12.0, 2.0, 1.0, TurnTickColorRole.Link);
        }
        return new(8.0, 2.0, 1.0, isRailHovered ? TurnTickColorRole.Muted : TurnTickColorRole.Outline);
    }
}

internal sealed record ChatFindMatch(
    string ItemId,
    int ItemIndex,
    int MatchCount,
    string Preview);

/// <summary>§4.1.4 &amp; §5.4 literal case-insensitive in-session find engine (newest-to-oldest order, cancellable).</summary>
internal static class ChatFindEngine
{
    public const int DesktopFindBarRowCount = 1;

    public static IReadOnlyList<ChatFindMatch> Search(
        IReadOnlyList<JsonElement> items,
        string query,
        bool includeTools,
        CancellationToken cancellationToken = default)
    {
        string needle = query.Trim();
        if (needle.Length == 0 || items.Count == 0) return Array.Empty<ChatFindMatch>();

        var matches = new List<ChatFindMatch>();
        // Newest-to-oldest order per §4.1.4
        for (int i = items.Count - 1; i >= 0; i--)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var item = items[i];
            if (ChatTurnIndex.IsGlobalChatInstructions(item)) continue;
            int count = 0;
            string? firstSnippet = null;
            ScanBlocks(item.Array("blocks"), needle, includeTools, ref count, ref firstSnippet, cancellationToken);
            if (count > 0)
            {
                matches.Add(new ChatFindMatch(item.Text("id"), i, count, firstSnippet ?? ""));
            }
        }
        return matches;
    }

    /// <summary>§4.1.4 "Load older and continue": returns the newest match strictly inside newly prepended items.</summary>
    public static ChatFindMatch? FindNewestPrependedMatch(
        IReadOnlyList<JsonElement> items,
        IReadOnlySet<string> prependedItemIds,
        string query,
        bool includeTools,
        CancellationToken cancellationToken = default)
    {
        if (prependedItemIds.Count == 0) return null;
        var allMatches = Search(items, query, includeTools, cancellationToken);
        return allMatches.FirstOrDefault(m => prependedItemIds.Contains(m.ItemId));
    }

    public static int StepMatch(int currentIndex, int totalMatches, int delta)
    {
        if (totalMatches <= 0) return -1;
        int baseIndex = currentIndex >= 0 && currentIndex < totalMatches ? currentIndex : 0;
        int next = (baseIndex + delta) % totalMatches;
        return next < 0 ? next + totalMatches : next;
    }

    private static void ScanBlocks(
        IEnumerable<JsonElement> blocks,
        string needle,
        bool includeTools,
        ref int totalMatches,
        ref string? firstSnippet,
        CancellationToken cancellationToken)
    {
        foreach (var block in blocks)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var textObj = block.Field("Text");
            if (textObj.ValueKind == JsonValueKind.Object)
            {
                ScanString(textObj.Text("text"), needle, ref totalMatches, ref firstSnippet);
            }

            var reply = block.Field("QuestionReply").Field("reply");
            if (reply.ValueKind == JsonValueKind.Object)
            {
                ScanString(reply.Text("question"), needle, ref totalMatches, ref firstSnippet);
                ScanString(reply.Text("answer"), needle, ref totalMatches, ref firstSnippet);
            }

            var skills = block.Field("SkillSelection");
            if (skills.ValueKind == JsonValueKind.Object)
            {
                foreach (var name in skills.Array("names"))
                {
                    ScanString(name.Text(), needle, ref totalMatches, ref firstSnippet);
                }
            }

            var file = block.Field("Attachment").Field("file");
            if (file.ValueKind == JsonValueKind.Object)
            {
                ScanString(file.Text("name"), needle, ref totalMatches, ref firstSnippet);
            }

            if (includeTools)
            {
                var tool = block.Field("Tool").Field("tool");
                if (tool.ValueKind == JsonValueKind.Object)
                {
                    var activity = ToolActivityInfoModel.FromJson(tool);
                    if (!activity.Hidden)
                    {
                        string callTitle = ToolActivityPresenter.FormatCallTitle(activity);
                        ScanString(callTitle, needle, ref totalMatches, ref firstSnippet);
                        if (activity.Intent is not null && activity.Target is { Length: > 0 } target)
                        {
                            ScanString(target, needle, ref totalMatches, ref firstSnippet);
                        }
                        if (activity.ExtraTarget is { Length: > 0 } extraTarget)
                        {
                            ScanString(extraTarget, needle, ref totalMatches, ref firstSnippet);
                        }
                        if (activity.Detail?.FormatDisplay() is { Length: > 0 } detail)
                        {
                            ScanString(detail, needle, ref totalMatches, ref firstSnippet);
                        }
                        ScanString(tool.Text("name"), needle, ref totalMatches, ref firstSnippet);
                        ScanString(tool.Text("arguments"), needle, ref totalMatches, ref firstSnippet);
                        ScanString(tool.Text("output"), needle, ref totalMatches, ref firstSnippet);
                    }
                }

                var skillCtx = block.Field("SkillContext");
                if (skillCtx.ValueKind == JsonValueKind.Object)
                {
                    ScanString(skillCtx.Text("name"), needle, ref totalMatches, ref firstSnippet);
                    ScanString(skillCtx.Text("path"), needle, ref totalMatches, ref firstSnippet);
                    ScanString(skillCtx.Text("content"), needle, ref totalMatches, ref firstSnippet);
                }
            }

            var snapshot = block.Field("Embed").Field("reference").Field("Snapshot");
            if (snapshot.ValueKind == JsonValueKind.Object)
            {
                ScanBlocks(snapshot.Array("blocks"), needle, includeTools, ref totalMatches, ref firstSnippet, cancellationToken);
            }
        }
    }

    private static void ScanString(string source, string needle, ref int totalMatches, ref string? firstSnippet)
    {
        if (string.IsNullOrEmpty(source) || string.IsNullOrEmpty(needle)) return;
        int searchStart = 0;
        while (searchStart < source.Length)
        {
            int idx = source.IndexOf(needle, searchStart, StringComparison.OrdinalIgnoreCase);
            if (idx < 0) break;
            totalMatches++;
            if (firstSnippet is null)
            {
                int lead = Math.Max(0, idx - 24);
                int len = Math.Min(source.Length - lead, 80);
                string snippet = ChatTurnIndex.CollapsePlainText(source.Substring(lead, len), 80);
                firstSnippet = lead > 0 && !snippet.StartsWith('…') ? "…" + snippet : snippet;
            }
            searchStart = idx + needle.Length;
        }
    }
}

/// <summary>§4.1.4 immutable result emitted by <see cref="ChatFindController"/> after background search.</summary>
internal sealed record ChatFindSearchResult(
    long Generation,
    string Context,
    long Revision,
    string Query,
    bool IncludeTools,
    bool NavigateToFirst,
    long UserNavigationGeneration,
    IReadOnlyList<ChatFindMatch> Matches,
    FindPendingPrependJump? PendingPrependJump = null,
    ChatFindMatch? PrependedMatch = null);

/// <summary>
/// §4.1.4 debounced, cancellable, coalescing background Find controller operating strictly over
/// immutable transcript snapshots with generation/context/query staleness guards.
/// Preserves an in-flight explicit head-prepend jump across concurrent passive tail streaming updates
/// by deferring and coalescing passive refreshes until the prepend search completes.
/// </summary>
internal sealed class ChatFindController : IDisposable
{
    public const int DefaultInputDebounceMs = 120;
    public const int DefaultPassiveCoalesceMs = 150;

    private sealed record DeferredPassiveSearch(
        string Context,
        long Revision,
        IReadOnlyList<JsonElement> Snapshot,
        string Query,
        bool IncludeTools,
        long UserNavigationGeneration,
        Action<ChatFindSearchResult> OnCompleted);

    private readonly int inputDebounceMs;
    private readonly int passiveCoalesceMs;
    private readonly object gate = new();
    private CancellationTokenSource? activeCts;
    private long currentGeneration;
    private string currentContext = "";
    private string currentQuery = "";
    private bool currentIncludeTools;
    private bool activeHasPrependJump;
    private DeferredPassiveSearch? deferredPassive;
    private bool disposed;

    public ChatFindController(int inputDebounceMs = DefaultInputDebounceMs, int passiveCoalesceMs = DefaultPassiveCoalesceMs)
    {
        this.inputDebounceMs = Math.Max(0, inputDebounceMs);
        this.passiveCoalesceMs = Math.Max(0, passiveCoalesceMs);
    }

    public long CurrentGeneration
    {
        get { lock (gate) return currentGeneration; }
    }

    public void ResetContext(string nextContext)
    {
        CancellationTokenSource? prior;
        lock (gate)
        {
            currentGeneration++;
            currentContext = nextContext;
            activeHasPrependJump = false;
            deferredPassive = null;
            prior = activeCts;
            activeCts = null;
        }
        CancelQuietly(prior);
    }

    public void CancelPending()
    {
        CancellationTokenSource? prior;
        lock (gate)
        {
            currentGeneration++;
            activeHasPrependJump = false;
            deferredPassive = null;
            prior = activeCts;
            activeCts = null;
        }
        CancelQuietly(prior);
    }

    /// <summary>
    /// Schedules a cancellable background search against an immutable item snapshot.
    /// Typing debounces; streaming refreshes coalesce; an active explicit head-prepend jump search
    /// is NEVER cancelled by passive tail streaming updates (passive updates coalesce and run immediately after
    /// unless superseded by any newer search, option toggle, cancellation, or context switch).
    /// </summary>
    public Task ScheduleSearchAsync(
        string context,
        long revision,
        IReadOnlyList<JsonElement> immutableSnapshot,
        string query,
        bool includeTools,
        bool navigateToFirst,
        bool immediate,
        bool passiveCoalesced,
        Action<ChatFindSearchResult> onCompleted,
        long userNavigationGeneration = 0,
        FindPendingPrependJump? pendingPrependJump = null,
        int? overrideDelayMs = null) =>
        ScheduleSearchCoreAsync(
            context,
            revision,
            immutableSnapshot,
            query,
            includeTools,
            navigateToFirst,
            immediate,
            passiveCoalesced,
            onCompleted,
            userNavigationGeneration,
            pendingPrependJump,
            overrideDelayMs,
            requiredCurrentGeneration: null);

    private Task ScheduleSearchCoreAsync(
        string context,
        long revision,
        IReadOnlyList<JsonElement> immutableSnapshot,
        string query,
        bool includeTools,
        bool navigateToFirst,
        bool immediate,
        bool passiveCoalesced,
        Action<ChatFindSearchResult> onCompleted,
        long userNavigationGeneration,
        FindPendingPrependJump? pendingPrependJump,
        int? overrideDelayMs,
        long? requiredCurrentGeneration)
    {
        long gen;
        CancellationTokenSource? prior;
        CancellationTokenSource cts;
        CancellationToken token;

        lock (gate)
        {
            if (disposed) return Task.CompletedTask;

            // §4.1.4 B-8: When claiming a deferred passive refresh after a prepend completion callback,
            // validate atomically under the same lock that nothing superseded the original prepend generation.
            if (requiredCurrentGeneration is { } expectedGen
                && (currentGeneration != expectedGen
                    || context != currentContext
                    || query != currentQuery
                    || includeTools != currentIncludeTools))
            {
                return Task.CompletedTask;
            }

            // §4.1.4 B-8: A passive tail/streaming refresh arriving while an explicit head-prepend search
            // is in flight must NEVER cancel or drop the prepend jump. Coalesce and defer it until after.
            if (passiveCoalesced
                && pendingPrependJump is null
                && activeHasPrependJump
                && context == currentContext
                && query == currentQuery
                && includeTools == currentIncludeTools)
            {
                if (deferredPassive is null || revision >= deferredPassive.Revision)
                {
                    deferredPassive = new DeferredPassiveSearch(
                        context,
                        revision,
                        immutableSnapshot,
                        query,
                        includeTools,
                        userNavigationGeneration,
                        onCompleted);
                }
                return Task.CompletedTask;
            }

            currentGeneration++;
            gen = currentGeneration;
            currentContext = context;
            currentQuery = query;
            currentIncludeTools = includeTools;
            activeHasPrependJump = pendingPrependJump is not null;
            deferredPassive = null;
            prior = activeCts;
            cts = new CancellationTokenSource();
            token = cts.Token;
            activeCts = cts;
        }

        CancelQuietly(prior);

        if (string.IsNullOrWhiteSpace(query) || immutableSnapshot.Count == 0)
        {
            bool deliverEmpty;
            lock (gate)
            {
                if (gen == currentGeneration)
                {
                    activeHasPrependJump = false;
                    if (ReferenceEquals(activeCts, cts)) activeCts = null;
                }
                deliverEmpty = !disposed
                    && !token.IsCancellationRequested
                    && gen == currentGeneration
                    && context == currentContext
                    && query == currentQuery
                    && includeTools == currentIncludeTools;
            }
            cts.Dispose();
            if (deliverEmpty)
            {
                onCompleted(new ChatFindSearchResult(
                    gen,
                    context,
                    revision,
                    query,
                    includeTools,
                    navigateToFirst,
                    userNavigationGeneration,
                    Array.Empty<ChatFindMatch>(),
                    pendingPrependJump,
                    PrependedMatch: null));
            }
            return Task.CompletedTask;
        }

        int delayMs = overrideDelayMs ?? (pendingPrependJump is not null || immediate ? 0 : (passiveCoalesced ? passiveCoalesceMs : inputDebounceMs));

        return Task.Run(async () =>
        {
            DeferredPassiveSearch? nextPassive = null;
            try
            {
                if (delayMs > 0)
                {
                    await Task.Delay(delayMs, token).ConfigureAwait(false);
                }
                token.ThrowIfCancellationRequested();
                var matches = ChatFindEngine.Search(immutableSnapshot, query, includeTools, token);
                ChatFindMatch? prependedMatch = pendingPrependJump is not null
                    ? matches.FirstOrDefault(m => pendingPrependJump.PrependedItemIds.Contains(m.ItemId))
                    : null;

                bool deliver;
                lock (gate)
                {
                    deliver = !disposed
                        && !token.IsCancellationRequested
                        && gen == currentGeneration
                        && context == currentContext
                        && query == currentQuery
                        && includeTools == currentIncludeTools;
                    if (gen == currentGeneration)
                    {
                        activeHasPrependJump = false;
                        if (ReferenceEquals(activeCts, cts)) activeCts = null;
                        if (deliver)
                        {
                            nextPassive = deferredPassive;
                            deferredPassive = null;
                        }
                    }
                }

                if (deliver)
                {
                    onCompleted(new ChatFindSearchResult(
                        gen,
                        context,
                        revision,
                        query,
                        includeTools,
                        navigateToFirst,
                        userNavigationGeneration,
                        matches,
                        pendingPrependJump,
                        prependedMatch));
                }

                if (nextPassive is not null)
                {
                    // Atomically verify gen is STILL currentGeneration under gate before claiming deferred work;
                    // if a new query, passive refresh, cancellation, or context switch arrived during/after
                    // onCompleted, ScheduleSearchCoreAsync drops nextPassive without touching active state.
                    await ScheduleSearchCoreAsync(
                        nextPassive.Context,
                        nextPassive.Revision,
                        nextPassive.Snapshot,
                        nextPassive.Query,
                        nextPassive.IncludeTools,
                        navigateToFirst: false,
                        immediate: false,
                        passiveCoalesced: true,
                        nextPassive.OnCompleted,
                        userNavigationGeneration: nextPassive.UserNavigationGeneration,
                        pendingPrependJump: null,
                        overrideDelayMs: null,
                        requiredCurrentGeneration: gen).ConfigureAwait(false);
                }
            }
            catch (OperationCanceledException)
            {
                lock (gate)
                {
                    if (gen == currentGeneration)
                    {
                        activeHasPrependJump = false;
                        if (ReferenceEquals(activeCts, cts)) activeCts = null;
                    }
                }
            }
            finally
            {
                cts.Dispose();
            }
        }, CancellationToken.None);
    }

    private static void CancelQuietly(CancellationTokenSource? cts)
    {
        if (cts is null) return;
        try { cts.Cancel(); } catch (ObjectDisposedException) { }
    }

    public void Dispose()
    {
        CancellationTokenSource? prior;
        lock (gate)
        {
            if (disposed) return;
            disposed = true;
            currentGeneration++;
            activeHasPrependJump = false;
            deferredPassive = null;
            prior = activeCts;
            activeCts = null;
        }
        CancelQuietly(prior);
    }
}

/// <summary>§4.1.4 "Load older and continue" request bound to generation, navigation generation, and starting revision.</summary>
internal sealed record FindLoadOlderIntent(
    long RequestGeneration,
    string Context,
    string Query,
    bool IncludeTools,
    long StartConversationRevision,
    long BoundUserNavigationGeneration,
    bool ObservedLoading);

/// <summary>§4.1.4 one-shot head-prepend jump state preserved across passive tail updates until background search completes.</summary>
internal sealed record FindPendingPrependJump(
    long RequestGeneration,
    string Context,
    string Query,
    bool IncludeTools,
    long BoundUserNavigationGeneration,
    IReadOnlySet<string> PrependedItemIds);

internal readonly record struct FindLoadOlderDeltaOutcome(
    bool Consumed,
    FindLoadOlderIntent? MatchedIntent,
    FindPendingPrependJump? PendingPrependJump,
    IReadOnlySet<string>? PrependedItemIds);

/// <summary>
/// Tracks one explicit "load older and continue" operation per §4.1.4 together with an independent
/// <see cref="UserNavigationGeneration"/> and one-shot <see cref="PendingPrependJump"/>:
/// - Any newer user navigation (Next/Prev match, JumpToTurn, ScrollToLatest, ordinary scroll-up,
///   retry_history, Find close/query/option change, session switch) increments <see cref="UserNavigationGeneration"/>
///   and immediately invalidates both in-flight RPC intent and any pending prepend jump.
/// - Passive tail/streaming updates arriving after head-prepend preserve <see cref="PendingPrependJump"/>
///   so the explicit jump is never silently dropped.
/// </summary>
internal sealed class FindLoadOlderTracker
{
    private long nextGeneration;
    public long UserNavigationGeneration { get; private set; }
    public FindLoadOlderIntent? ActiveIntent { get; private set; }
    public FindPendingPrependJump? PendingPrependJump { get; private set; }
    public bool IsPending => ActiveIntent is not null;

    /// <summary>
    /// Records an explicit user navigation or invalidating action, invalidating any in-flight
    /// load-older request and any unconsumed head-prepend jump.
    /// </summary>
    public long RecordUserNavigation()
    {
        UserNavigationGeneration++;
        ActiveIntent = null;
        PendingPrependJump = null;
        return UserNavigationGeneration;
    }

    public long Begin(string context, string query, bool includeTools, long startConversationRevision)
    {
        long gen = ++nextGeneration;
        PendingPrependJump = null;
        ActiveIntent = new FindLoadOlderIntent(
            gen,
            context,
            query.Trim(),
            includeTools,
            startConversationRevision,
            UserNavigationGeneration,
            ObservedLoading: false);
        return gen;
    }

    public void Cancel()
    {
        RecordUserNavigation();
    }

    public void OnRpcCompleted(long requestGeneration, bool historyLoading, bool historyFailed, long snapshotConversationRevision)
    {
        if (ActiveIntent is not { } intent || intent.RequestGeneration != requestGeneration) return;
        if (intent.BoundUserNavigationGeneration != UserNavigationGeneration || historyFailed || !historyLoading)
        {
            // Either superseded by newer user navigation, failed, was a no-op, or already finished
            // (any prepended delta was already applied during the post-RPC refresh). Clear intent immediately.
            ActiveIntent = null;
            return;
        }
        ActiveIntent = intent with { ObservedLoading = true };
    }

    /// <summary>
    /// Reconciles pending intent against snapshot history state AFTER any conversation delta for this
    /// snapshot has already been applied. Clears stale intent when async pagination fails or completes
    /// an empty page (loading true -&gt; false without a head prepend, even if tail streaming bumped revision).
    /// </summary>
    public void OnSnapshotState(
        string currentContext,
        long snapshotConversationRevision,
        bool historyLoading,
        bool historyFailed,
        bool hasOlder)
    {
        if (PendingPrependJump is { } pendingJump
            && (currentContext != pendingJump.Context || pendingJump.BoundUserNavigationGeneration != UserNavigationGeneration))
        {
            PendingPrependJump = null;
        }

        if (ActiveIntent is not { } intent) return;
        if (currentContext != intent.Context
            || intent.BoundUserNavigationGeneration != UserNavigationGeneration
            || historyFailed)
        {
            ActiveIntent = null;
            return;
        }
        if (historyLoading)
        {
            if (!intent.ObservedLoading)
            {
                ActiveIntent = intent with { ObservedLoading = true };
            }
            return;
        }
        // Loading transitioned true -> false after all deltas for this snapshot were processed,
        // without producing a head prepend (empty page / no-op), or no older history remains.
        if (intent.ObservedLoading || !hasOlder)
        {
            ActiveIntent = null;
        }
    }

    /// <summary>
    /// Evaluates an applied conversation delta. Returns a non-null <see cref="FindLoadOlderDeltaOutcome.PendingPrependJump"/>
    /// ONLY when a genuine head prepend (<c>at == 0 &amp;&amp; remove == 0</c>) arrives for the bound intent
    /// and no newer user navigation occurred while in flight. Preserves an active <see cref="PendingPrependJump"/>
    /// across passive tail/streaming deltas.
    /// </summary>
    public FindLoadOlderDeltaOutcome OnConversationDelta(
        string currentContext,
        long newConversationRevision,
        bool wasReset,
        IReadOnlySet<string> prependedItemIds,
        bool historyStillLoading)
    {
        if (PendingPrependJump is { } existingJump)
        {
            if (wasReset
                || currentContext != existingJump.Context
                || existingJump.BoundUserNavigationGeneration != UserNavigationGeneration)
            {
                PendingPrependJump = null;
            }
        }

        if (ActiveIntent is not { } intent) return new(false, null, null, null);
        if (wasReset
            || currentContext != intent.Context
            || intent.BoundUserNavigationGeneration != UserNavigationGeneration)
        {
            ActiveIntent = null;
            return new(true, null, null, null);
        }
        if (newConversationRevision <= intent.StartConversationRevision)
        {
            return new(false, null, null, null);
        }
        if (prependedItemIds.Count > 0)
        {
            var frozenIds = new HashSet<string>(prependedItemIds, StringComparer.Ordinal);
            var jump = new FindPendingPrependJump(
                intent.RequestGeneration,
                intent.Context,
                intent.Query,
                intent.IncludeTools,
                intent.BoundUserNavigationGeneration,
                frozenIds);
            ActiveIntent = null;
            PendingPrependJump = jump;
            return new(true, intent, jump, frozenIds);
        }
        // Concurrent tail stream/append without prepend: clear if loading already completed, else wait for prepend.
        if (!historyStillLoading && intent.ObservedLoading)
        {
            ActiveIntent = null;
            return new(true, null, null, null);
        }
        return new(false, null, null, null);
    }

    /// <summary>
    /// Atomically validates and consumes the one-shot <see cref="PendingPrependJump"/> when its
    /// background search delivers results on the UI thread.
    /// </summary>
    public bool TryConsumePendingPrependJump(
        long requestGeneration,
        string currentContext,
        string currentQuery,
        bool currentIncludeTools)
    {
        if (PendingPrependJump is not { } jump) return false;
        if (jump.RequestGeneration != requestGeneration
            || jump.BoundUserNavigationGeneration != UserNavigationGeneration
            || jump.Context != currentContext
            || jump.Query != currentQuery.Trim()
            || jump.IncludeTools != currentIncludeTools)
        {
            return false;
        }
        PendingPrependJump = null;
        return true;
    }
}

/// <summary>§6.1 classification of chat transcript items (including folded global-instructions notice &amp; SkillContext).</summary>
internal enum ChatItemRenderKind
{
    GlobalInstructionsNotice,
    SkillContextCard,
    ToolGroup,
    UserBubble,
    AssistantBubble,
    ErrorBubble,
}

internal readonly record struct ChatItemClassification(
    ChatItemRenderKind Kind,
    string? NoticeText = null);

internal static class ChatItemPresentation
{
    public static ChatItemClassification Classify(JsonElement item)
    {
        if (ChatTurnIndex.IsGlobalChatInstructions(item))
        {
            return new(ChatItemRenderKind.GlobalInstructionsNotice, Strings.GlobalInstructionsLoaded);
        }
        if (ChatTurnIndex.IsSkillContextOnly(item))
        {
            return new(ChatItemRenderKind.SkillContextCard, Strings.SkillContextTitle);
        }

        string role = item.Text("role");
        var blocks = item.Field("blocks");
        bool allTools = blocks.ValueKind == JsonValueKind.Array && blocks.GetArrayLength() > 0;
        if (allTools)
        {
            foreach (var b in blocks.EnumerateArray())
            {
                if (b.Field("Tool").Field("tool").ValueKind != JsonValueKind.Object)
                {
                    allTools = false;
                    break;
                }
            }
        }
        if (role == "Tool" || allTools) return new(ChatItemRenderKind.ToolGroup);
        if (role == "User") return new(ChatItemRenderKind.UserBubble);
        if (role == "Error") return new(ChatItemRenderKind.ErrorBubble);
        return new(ChatItemRenderKind.AssistantBubble);
    }
}

internal enum ToolGroupPhase
{
    Running,
    Completed,
    Failed,
    Interrupted,
}

/// <summary>§5.2 / B-13 structured tool detail enum (externally tagged JSON from Rust ToolDetailInfo).</summary>
internal sealed record ToolDetailModel(
    int? DiffAdded,
    int? DiffRemoved,
    string? DirectoryPath,
    string? FilterPattern)
{
    public static ToolDetailModel? FromJson(JsonElement e)
    {
        if (e.ValueKind != JsonValueKind.Object) return null;

        var diff = e.Field("DiffStat");
        if (diff.ValueKind == JsonValueKind.Object)
        {
            int added = (int)Math.Clamp(diff.Number("added"), 0, int.MaxValue);
            int removed = (int)Math.Clamp(diff.Number("removed"), 0, int.MaxValue);
            return new ToolDetailModel(added, removed, null, null);
        }

        var dir = e.Field("Directory");
        if (dir.ValueKind == JsonValueKind.Object)
        {
            string path = dir.Text("path").Trim();
            return path.Length > 0 ? new ToolDetailModel(null, null, path, null) : null;
        }

        var flt = e.Field("Filter");
        if (flt.ValueKind == JsonValueKind.Object)
        {
            string pattern = flt.Text("pattern").Trim();
            return pattern.Length > 0 ? new ToolDetailModel(null, null, null, pattern) : null;
        }

        return null;
    }

    public string? FormatDisplay()
    {
        if (DiffAdded.HasValue || DiffRemoved.HasValue)
        {
            return Strings.ToolDetailDiffStat(DiffAdded ?? 0, DiffRemoved ?? 0);
        }
        if (DirectoryPath is { Length: > 0 } dir)
        {
            return Strings.ToolDetailDirectory(dir);
        }
        if (FilterPattern is { Length: > 0 } pat)
        {
            return Strings.ToolDetailFilter(pat);
        }
        return null;
    }
}

/// <summary>§1.2 / §5.2 / B-13 Rust-authoritative structured tool activity projection (zero Rust-composed prose).</summary>
internal sealed record ToolActivityInfoModel(
    string Kind,
    string? Intent,
    string? Target,
    string? ExtraTarget,
    int TargetTotal,
    ToolDetailModel? Detail,
    string Phase,
    string? WaitsFor,
    string? OriginKind,
    int StepTotal,
    bool Hidden)
{
    public bool IsWaitKind => Kind is "WaitCommand" or "SubagentWait";

    private static string? NonEmpty(string raw)
    {
        string trimmed = raw.Trim();
        return trimmed.Length > 0 ? trimmed : null;
    }

    public static ToolActivityInfoModel FromJson(JsonElement e)
    {
        if (e.ValueKind != JsonValueKind.Object)
        {
            return new("Other", null, null, null, 0, null, "Completed", null, null, 0, false);
        }
        string kind = e.Text("kind");
        if (kind.Length == 0) kind = "Other";
        string phase = e.Text("phase");
        if (phase is not ("Running" or "Completed" or "Failed" or "Interrupted"))
        {
            phase = "Completed";
        }
        return new ToolActivityInfoModel(
            Kind: kind,
            Intent: NonEmpty(e.Text("intent")),
            Target: NonEmpty(e.Text("target")),
            ExtraTarget: NonEmpty(e.Text("extra_target")),
            TargetTotal: (int)Math.Clamp(e.Number("target_total"), 0, int.MaxValue),
            Detail: ToolDetailModel.FromJson(e.Field("detail")),
            Phase: phase,
            WaitsFor: NonEmpty(e.Text("waits_for")),
            OriginKind: NonEmpty(e.Text("origin_kind")),
            StepTotal: (int)Math.Clamp(e.Number("step_total"), 0, int.MaxValue),
            Hidden: e.Flag("hidden"));
    }
}

internal sealed record ToolCallPresentation(
    string ItemId,
    JsonElement RawTool,
    ToolActivityInfoModel Activity,
    string EffectivePhase,
    string Title,
    string? Subtitle,
    string LiveTitle);

internal sealed record ToolGroupPresentation(
    ToolGroupPhase Phase,
    string Headline,
    string? MutedSuffix,
    string StatusText,
    int CallCount,
    int FailedCount,
    IReadOnlyList<ToolCallPresentation> VisibleCalls,
    IReadOnlyList<JsonElement> NonToolBlocks)
{
    public bool IsEmpty => VisibleCalls.Count == 0 && NonToolBlocks.Count == 0;
}

/// <summary>
/// §5.2 Cross-platform canonical tool activity &amp; ToolGroup presenter.
/// Strictly consumes Rust ToolInfo/ToolActivityInfo fields (never guesses working state from
/// agent.status or streaming, filters hidden calls, folds waits_for into origin rows, and formats
/// collapsed 1-line headlines + expanded 2-line rows matching macOS/Android verbatim).
/// </summary>
internal static class ToolActivityPresenter
{
    /// <summary>
    /// §5.2 / B-18 canonical ActivityKind significance (matches Rust ActivityKind::significance()
    /// and macOS/Android verbatim, highest first).
    /// </summary>
    public static int Significance(string kind) => kind switch
    {
        "DeleteClean" => 100,
        "GitWrite" => 95,
        "Test" => 90,
        "Build" => 85,
        "Install" => 80,
        "Create" => 78,
        "Edit" => 75,
        "SubagentSpawn" => 72,
        "Logs" => 70,
        "Request" => 65,
        "Browser" => 62,
        "Desktop" => 60,
        "Screenshot" => 58,
        "Process" => 55,
        "WebSearch" => 52,
        "WebRead" => 50,
        "Search" => 45,
        "Read" => 40,
        "Image" => 38,
        "List" => 35,
        "GitInspect" => 30,
        "Plan" => 28,
        "Mcp" => 25,
        "Run" => 20,
        "SendInput" => 19,
        "Script" => 15,
        "Other" => 10,
        "SubagentWait" => 5,
        "WaitCommand" => 1,
        "SwitchMode" => 0,
        _ => 10,
    };

    /// <summary>§5.2 / B-13 localized target expression composed strictly on the client from structured FFI fields.</summary>
    public static string? FormatTargetDisplay(ToolActivityInfoModel activity)
    {
        if (activity.Kind is "WaitCommand" or "SendInput"
            && activity.OriginKind is { Length: > 0 } originKind)
        {
            return Strings.ToolTemplate(originKind, activity.Target);
        }
        if (activity.Target is { Length: > 0 } t)
        {
            if (activity.TargetTotal >= 2)
            {
                if (activity.Kind is "Read" or "Edit" or "Create")
                {
                    return Strings.ToolMultiFileTarget(t, activity.TargetTotal);
                }
                if (activity.TargetTotal == 2 && activity.ExtraTarget is { Length: > 0 } pairExtra)
                {
                    return Strings.ToolPairTarget(t, pairExtra);
                }
                return Strings.ToolMultiItemTarget(t, activity.ExtraTarget, activity.TargetTotal);
            }
            return t;
        }
        return null;
    }

    public static string FormatTemplateTitle(ToolActivityInfoModel activity)
    {
        string? displayTarget = FormatTargetDisplay(activity);
        if (displayTarget is null && activity.TargetTotal >= 2)
        {
            return Strings.ToolKindCounted(activity.Kind, activity.TargetTotal);
        }
        return Strings.ToolTemplate(activity.Kind, displayTarget);
    }

    public static string FormatLiveTitle(ToolActivityInfoModel activity)
    {
        if (activity.Intent is { Length: > 0 } intent) return intent;
        string? displayTarget = FormatTargetDisplay(activity);
        if (displayTarget is null && activity.TargetTotal >= 2)
        {
            return "正在" + Strings.ToolKindCounted(activity.Kind, activity.TargetTotal);
        }
        return Strings.ToolLiveTitle(activity.Kind, null, displayTarget);
    }

    public static string FormatCallTitle(ToolActivityInfoModel activity) =>
        activity.Intent ?? FormatTemplateTitle(activity);

    /// <summary>
    /// §5.2 / B-13 Expanded row line 2 (muted, shown ONLY when adding new information):
    /// template (when line 1 is an intent and template != intent) · detail · 共 N 步, joined with " · ".
    /// </summary>
    public static string? FormatCallSubtitle(ToolActivityInfoModel activity)
    {
        var parts = new List<string>(3);
        if (activity.Intent is not null)
        {
            string template = FormatTemplateTitle(activity);
            if (!string.Equals(template, activity.Intent, StringComparison.Ordinal))
            {
                parts.Add(template);
            }
        }
        if (activity.Detail?.FormatDisplay() is { Length: > 0 } detail)
        {
            parts.Add(detail);
        }
        if (activity.StepTotal >= 2)
        {
            parts.Add(Strings.ToolStepTotal(activity.StepTotal));
        }
        return parts.Count > 0 ? string.Join(" · ", parts) : null;
    }

    /// <summary>§5.2 / B-13 Single-line activity description for Swarm members &amp; compact non-transcript surfaces.</summary>
    public static string FormatSingleLine(ToolActivityInfoModel activity)
    {
        if (activity.Hidden) return "";
        var parts = new List<string>(3) { FormatCallTitle(activity) };
        if (activity.Detail?.FormatDisplay() is { Length: > 0 } detail)
        {
            parts.Add(detail);
        }
        if (activity.StepTotal >= 2)
        {
            parts.Add(Strings.ToolStepTotal(activity.StepTotal));
        }
        return string.Join(" · ", parts);
    }

    public static ToolGroupPresentation BuildGroup(IReadOnlyList<JsonElement> items, string? turnIntent = null)
    {
        var rawCalls = new List<(string ItemId, JsonElement Tool, ToolActivityInfoModel Activity)>();
        var nonToolBlocks = new List<JsonElement>();

        foreach (var item in items)
        {
            string itemId = item.Text("id");
            foreach (var block in item.Array("blocks"))
            {
                var tool = block.Field("Tool").Field("tool");
                if (tool.ValueKind == JsonValueKind.Object)
                {
                    var act = ToolActivityInfoModel.FromJson(tool);
                    if (!act.Hidden)
                    {
                        rawCalls.Add((itemId, tool, act));
                    }
                }
                else
                {
                    nonToolBlocks.Add(block);
                }
            }
        }

        // Fold waits_for wait/poll calls into their originating call within the same group.
        var originIndexByItemId = new Dictionary<string, int>(StringComparer.Ordinal);
        var visibleEntries = new List<(string ItemId, JsonElement Tool, ToolActivityInfoModel Activity, string EffectivePhase)>();

        foreach (var call in rawCalls)
        {
            if (call.Activity.WaitsFor is { Length: > 0 } waitsForId
                && originIndexByItemId.TryGetValue(waitsForId, out int originIdx))
            {
                var origin = visibleEntries[originIdx];
                string mergedPhase = MergeOriginPhaseWithWait(origin.EffectivePhase, call.Activity.Phase);
                visibleEntries[originIdx] = (origin.ItemId, origin.Tool, origin.Activity, mergedPhase);
                continue;
            }

            int idx = visibleEntries.Count;
            visibleEntries.Add((call.ItemId, call.Tool, call.Activity, call.Activity.Phase));
            if (call.ItemId.Length > 0 && !originIndexByItemId.ContainsKey(call.ItemId))
            {
                originIndexByItemId[call.ItemId] = idx;
            }
        }

        var visibleCalls = visibleEntries
            .Select(e => new ToolCallPresentation(
                ItemId: e.ItemId,
                RawTool: e.Tool,
                Activity: e.Activity,
                EffectivePhase: e.EffectivePhase,
                Title: FormatCallTitle(e.Activity),
                Subtitle: FormatCallSubtitle(e.Activity),
                LiveTitle: FormatLiveTitle(e.Activity)))
            .ToArray();

        if (visibleCalls.Length == 0)
        {
            return new ToolGroupPresentation(
                Phase: ToolGroupPhase.Completed,
                Headline: "",
                MutedSuffix: null,
                StatusText: "",
                CallCount: 0,
                FailedCount: 0,
                VisibleCalls: visibleCalls,
                NonToolBlocks: nonToolBlocks);
        }

        bool anyRunning = visibleCalls.Any(c => c.EffectivePhase == "Running");
        int failedCount = visibleCalls.Count(c => c.EffectivePhase == "Failed");
        bool anyInterrupted = visibleCalls.Any(c => c.EffectivePhase == "Interrupted");

        var groupPhase = anyRunning
            ? ToolGroupPhase.Running
            : failedCount > 0
                ? ToolGroupPhase.Failed
                : anyInterrupted
                    ? ToolGroupPhase.Interrupted
                    : ToolGroupPhase.Completed;

        string headline;
        string? mutedSuffix = null;
        string statusText;

        switch (groupPhase)
        {
            case ToolGroupPhase.Running:
            {
                var runningCalls = visibleCalls.Where(c => c.EffectivePhase == "Running").ToArray();
                var lead = runningCalls.LastOrDefault(c => !c.Activity.IsWaitKind) ?? runningCalls[^1];
                bool anyCallHasIntent = visibleCalls.Any(c => c.Activity.Intent is not null);
                if (lead.Activity.Intent is not null)
                {
                    headline = lead.Activity.Intent;
                }
                else if (!anyCallHasIntent && !string.IsNullOrWhiteSpace(turnIntent))
                {
                    headline = turnIntent.Trim();
                }
                else
                {
                    headline = lead.LiveTitle;
                }
                statusText = Strings.ToolStatusRunning;
                break;
            }
            case ToolGroupPhase.Failed:
            {
                var failedCalls = visibleCalls.Where(c => c.EffectivePhase == "Failed").ToArray();
                var lead = failedCalls.LastOrDefault(c => !c.Activity.IsWaitKind) ?? failedCalls[^1];
                headline = lead.Title;
                statusText = Strings.ToolStatusFailedCount(failedCount);
                break;
            }
            default:
            {
                (headline, mutedSuffix) = BuildCompletedHeadline(visibleCalls);
                statusText = groupPhase == ToolGroupPhase.Interrupted ? Strings.ToolStatusInterrupted : "";
                break;
            }
        }

        return new ToolGroupPresentation(
            Phase: groupPhase,
            Headline: headline,
            MutedSuffix: mutedSuffix,
            StatusText: statusText,
            CallCount: visibleCalls.Length,
            FailedCount: failedCount,
            VisibleCalls: visibleCalls,
            NonToolBlocks: nonToolBlocks);
    }

    private static string MergeOriginPhaseWithWait(string originPhase, string waitPhase)
    {
        if (waitPhase == "Running") return "Running";
        if (waitPhase == "Failed") return "Failed";
        if (originPhase == "Failed") return "Failed";
        if (waitPhase == "Interrupted") return "Interrupted";
        if (waitPhase == "Completed" && originPhase == "Running") return "Completed";
        return originPhase;
    }

    private static (string Headline, string? MutedSuffix) BuildCompletedHeadline(ToolCallPresentation[] visibleCalls)
    {
        if (visibleCalls.Length == 1)
        {
            return (visibleCalls[0].Title, null);
        }

        var substantive = visibleCalls.Where(c => !c.Activity.IsWaitKind).ToArray();
        var source = substantive.Length > 0 ? substantive : visibleCalls;

        // §5.2: If exactly one substantive call has an explicit model intent, that intent leads
        // and the muted suffix is built strictly from templates/counted forms (never duplicating intent).
        var intentCalls = source.Where(c => c.Activity.Intent is not null).ToArray();
        if (intentCalls.Length == 1)
        {
            string intentLead = intentCalls[0].Activity.Intent!;
            string templateAggregate = BuildAggregateSummary(source, useTemplatesOnly: true);
            return !string.Equals(intentLead, templateAggregate, StringComparison.Ordinal)
                ? (intentLead, templateAggregate)
                : (intentLead, null);
        }

        return (BuildAggregateSummary(source, useTemplatesOnly: false), null);
    }

    private static string BuildAggregateSummary(ToolCallPresentation[] source, bool useTemplatesOnly)
    {
        // Group by ActivityKind, ordered by Significance descending, tie-breaking by first appearance.
        var byKind = new Dictionary<string, (int FirstIndex, List<ToolCallPresentation> Calls)>(StringComparer.Ordinal);
        for (int i = 0; i < source.Length; i++)
        {
            string kind = source[i].Activity.Kind;
            if (!byKind.TryGetValue(kind, out var bucket))
            {
                bucket = (i, new List<ToolCallPresentation>());
                byKind[kind] = bucket;
            }
            bucket.Calls.Add(source[i]);
        }

        var orderedBuckets = byKind
            .OrderByDescending(kv => Significance(kv.Key))
            .ThenBy(kv => kv.Value.FirstIndex)
            .ToArray();

        var segments = new List<string>(3);
        int take = Math.Min(3, orderedBuckets.Length);
        for (int i = 0; i < take; i++)
        {
            var (kind, (_, calls)) = orderedBuckets[i];
            if (calls.Count == 1)
            {
                segments.Add(useTemplatesOnly
                    ? FormatTemplateTitle(calls[0].Activity)
                    : calls[0].Title);
            }
            else
            {
                segments.Add(Strings.ToolKindCounted(kind, calls.Count));
            }
        }

        string aggregate = string.Join(" · ", segments);
        if (orderedBuckets.Length > 3)
        {
            // §5.2 (#52): N = total distinct activity kinds (summary segments) including the 3 shown.
            aggregate += Strings.ToolSummaryMore(orderedBuckets.Length);
        }
        return aggregate;
    }
}

/// <summary>§5.2 Live bottom response status indicator driven strictly by Core snapshot.active_tool and snapshot.turn_intent.</summary>
internal static class ResponseStatusPresenter
{
    public static string? FormatLiveStatus(string responsePhase, JsonElement activeTool, string? turnIntent)
    {
        if (!SessionStatusPresenter.IsActiveResponsePhase(responsePhase))
        {
            return null;
        }
        if (activeTool.ValueKind == JsonValueKind.Object)
        {
            var act = ToolActivityInfoModel.FromJson(activeTool);
            if (!act.Hidden)
            {
                return ToolActivityPresenter.FormatLiveTitle(act);
            }
        }
        string cleanIntent = (turnIntent ?? "").Trim();
        return responsePhase switch
        {
            "Tool" => cleanIntent.Length > 0 ? cleanIntent : Strings.ResponsePhaseToolFallback,
            "Thinking" => cleanIntent.Length > 0 ? cleanIntent : Strings.ResponsePhaseThinking,
            "Sending" => Strings.ResponsePhaseSending,
            "Responding" => Strings.ResponsePhaseResponding,
            _ => null,
        };
    }
}

/// <summary>§1.5 / #28 Swarm member activity formatter consuming Rust SwarmMemberInfo.activity_tool.</summary>
internal static class SwarmActivityPresenter
{
    public static string FormatMemberActivity(JsonElement member)
    {
        if (member.ValueKind != JsonValueKind.Object) return "";
        var activityTool = member.Field("activity_tool");
        if (activityTool.ValueKind == JsonValueKind.Object)
        {
            var model = ToolActivityInfoModel.FromJson(activityTool);
            string formatted = ToolActivityPresenter.FormatSingleLine(model);
            if (formatted.Length > 0) return formatted;
        }
        return member.Text("activity").Trim();
    }
}

internal sealed record TranscriptDisplayEntry(
    string Id,
    bool IsToolGroup,
    bool IsInteriorGap,
    IReadOnlyList<JsonElement> Items)
{
    public const string InteriorGapId = "__kite_interior_gap__";
}

/// <summary>
/// §5.2 Windows ToolGroup parity + M2 interior gap divider projection:
/// collapses consecutive Role::Tool items into a single ToolGroup row (filtering hidden-only groups)
/// and inserts an inline "部分消息未加载 · 重试" divider at interior_gap_index when interior_gap_failed == true.
/// </summary>
internal static class TranscriptEntryGrouper
{
    public static IReadOnlyList<TranscriptDisplayEntry> Group(
        IReadOnlyList<JsonElement> items,
        bool interiorGapFailed = false,
        long? interiorGapIndex = null)
    {
        var result = new List<TranscriptDisplayEntry>(items.Count + (interiorGapFailed ? 1 : 0));
        int? gapAt = null;
        if (interiorGapFailed)
        {
            int rawIdx = interiorGapIndex.HasValue
                ? (int)Math.Clamp(interiorGapIndex.Value, 0, items.Count)
                : 0;
            gapAt = rawIdx;
        }

        var pendingToolItems = new List<JsonElement>();

        void FlushPendingTools()
        {
            if (pendingToolItems.Count == 0) return;
            var snapshot = pendingToolItems.ToArray();
            pendingToolItems.Clear();
            var groupPresentation = ToolActivityPresenter.BuildGroup(snapshot);
            if (groupPresentation.IsEmpty)
            {
                return;
            }
            string groupId = snapshot[0].Text("id");
            result.Add(new TranscriptDisplayEntry(groupId, IsToolGroup: true, IsInteriorGap: false, Items: snapshot));
        }

        for (int i = 0; i < items.Count; i++)
        {
            if (gapAt == i)
            {
                FlushPendingTools();
                result.Add(new TranscriptDisplayEntry(TranscriptDisplayEntry.InteriorGapId, IsToolGroup: false, IsInteriorGap: true, Items: Array.Empty<JsonElement>()));
            }

            var item = items[i];
            var classification = ChatItemPresentation.Classify(item);
            if (classification.Kind == ChatItemRenderKind.ToolGroup)
            {
                pendingToolItems.Add(item);
            }
            else
            {
                FlushPendingTools();
                result.Add(new TranscriptDisplayEntry(item.Text("id"), IsToolGroup: false, IsInteriorGap: false, Items: [item]));
            }
        }

        FlushPendingTools();

        if (gapAt == items.Count)
        {
            result.Add(new TranscriptDisplayEntry(TranscriptDisplayEntry.InteriorGapId, IsToolGroup: false, IsInteriorGap: true, Items: Array.Empty<JsonElement>()));
        }

        return result;
    }
}

internal readonly record struct ToolDetailLoadResult(bool Succeeded, string Text);

/// <summary>
/// §6.1 / §5.2 lazy tool-call detail loader: decouples tool-group default expansion from per-call
/// detail/attachment fetching so rendering/scrolling never triggers remote attachment fetches.
/// </summary>
internal sealed class ToolCallDetailLoader
{
    private bool loading;
    private bool loaded;
    private string cachedText = "";

    public static bool ShouldToolGroupExpandByDefault(bool anyRunning, bool anyFailed) => anyRunning || anyFailed;
    public const bool ShouldToolCallExpandByDefault = false;

    public bool IsLoaded => loaded;
    public bool IsLoading => loading;

    public async Task<ToolDetailLoadResult> ExpandAndLoadAsync(
        JsonElement tool,
        Func<string, Task<string>>? loadAttachment)
    {
        if (loaded) return new(true, cachedText);
        if (loading) return new(false, Strings.ToolDetailsLoading);
        loading = true;
        try
        {
            string inputId = tool.Text("arguments_file_id");
            string outputId = tool.Text("output_file_id");
            Task<string> Load(string id) =>
                loadAttachment?.Invoke(id) ?? Task.FromException<string>(new InvalidOperationException(Strings.ToolDetailsUnavailable));

            string input = inputId.Length == 0 ? tool.Text("arguments") : await Load(inputId).ConfigureAwait(false);
            string output = outputId.Length == 0 ? tool.Text("output") : await Load(outputId).ConfigureAwait(false);
            cachedText = string.IsNullOrEmpty(output) ? input : string.IsNullOrEmpty(input) ? output : input + "\n" + output;
            loaded = true;
            return new(true, cachedText);
        }
        catch
        {
            return new(false, Strings.ToolDetailsLoadFailed);
        }
        finally
        {
            loading = false;
        }
    }
}

internal enum PreviewTimerDirective
{
    Keep,
    Start,
    Stop,
}

internal enum PreviewVisualAction
{
    None,
    ShowInitial,
    SwitchTick,
    CancelFade,
    StartFadeOut,
    HideImmediate,
}

internal readonly record struct TurnPreviewTransition(
    PreviewTimerDirective OpenTimer,
    PreviewTimerDirective CloseTimer,
    PreviewVisualAction Visual,
    string? TargetStopId,
    bool UseEntryHorizontalSlide,
    bool UseVerticalYSlide);

/// <summary>
/// §4.4 &amp; §8 deterministic hover-preview state machine (120ms open delay, 200ms close delay,
/// instant tick-to-tick switching while open, mid-fade re-entry recovery, and reduced-motion suppression).
/// </summary>
internal sealed class TurnPreviewStateMachine
{
    public bool IsOpen { get; private set; }
    public bool IsFadingOut { get; private set; }
    public bool IsRailHovered { get; private set; }
    public bool IsCardHovered { get; private set; }
    public string? HoveredStopId { get; private set; }
    public string? PreviewStopId { get; private set; }
    public string? PendingOpenStopId { get; private set; }
    public bool OpenTimerArmed { get; private set; }
    public bool CloseTimerArmed { get; private set; }

    public TurnPreviewTransition OnRailEnter()
    {
        IsRailHovered = true;
        CloseTimerArmed = false;
        if (IsFadingOut && !string.IsNullOrEmpty(PreviewStopId))
        {
            IsFadingOut = false;
            IsOpen = true;
            return new(PreviewTimerDirective.Keep, PreviewTimerDirective.Stop, PreviewVisualAction.CancelFade, PreviewStopId, false, false);
        }
        return new(PreviewTimerDirective.Keep, PreviewTimerDirective.Stop, PreviewVisualAction.None, PreviewStopId, false, false);
    }

    public TurnPreviewTransition OnTickEnter(string stopId, bool reducedMotion)
    {
        IsRailHovered = true;
        HoveredStopId = stopId;
        CloseTimerArmed = false;
        if (IsFadingOut && !string.IsNullOrEmpty(PreviewStopId))
        {
            IsFadingOut = false;
            IsOpen = true;
        }

        if (IsOpen)
        {
            // §4.4: Once preview is open, moving to an adjacent tick switches immediately with no delay.
            OpenTimerArmed = false;
            PendingOpenStopId = null;
            PreviewStopId = stopId;
            return new(
                PreviewTimerDirective.Stop,
                PreviewTimerDirective.Stop,
                PreviewVisualAction.SwitchTick,
                stopId,
                UseEntryHorizontalSlide: false,
                UseVerticalYSlide: !reducedMotion);
        }

        PendingOpenStopId = stopId;
        OpenTimerArmed = true;
        return new(
            PreviewTimerDirective.Start,
            PreviewTimerDirective.Stop,
            PreviewVisualAction.None,
            null,
            UseEntryHorizontalSlide: false,
            UseVerticalYSlide: false);
    }

    public TurnPreviewTransition OnOpenTimerElapsed(bool reducedMotion)
    {
        OpenTimerArmed = false;
        if (!IsRailHovered || string.IsNullOrEmpty(PendingOpenStopId))
        {
            PendingOpenStopId = null;
            return new(PreviewTimerDirective.Stop, PreviewTimerDirective.Keep, PreviewVisualAction.None, null, false, false);
        }

        string target = PendingOpenStopId;
        PendingOpenStopId = null;
        bool wasOpen = IsOpen;
        IsOpen = true;
        IsFadingOut = false;
        PreviewStopId = target;

        if (!wasOpen)
        {
            return new(
                PreviewTimerDirective.Stop,
                PreviewTimerDirective.Stop,
                PreviewVisualAction.ShowInitial,
                target,
                UseEntryHorizontalSlide: !reducedMotion,
                UseVerticalYSlide: false);
        }

        return new(
            PreviewTimerDirective.Stop,
            PreviewTimerDirective.Stop,
            PreviewVisualAction.SwitchTick,
            target,
            UseEntryHorizontalSlide: false,
            UseVerticalYSlide: !reducedMotion);
    }

    public TurnPreviewTransition OnRailLeave()
    {
        IsRailHovered = false;
        HoveredStopId = null;
        PendingOpenStopId = null;
        OpenTimerArmed = false;

        if (IsOpen && !IsCardHovered)
        {
            CloseTimerArmed = true;
            return new(PreviewTimerDirective.Stop, PreviewTimerDirective.Start, PreviewVisualAction.None, PreviewStopId, false, false);
        }
        return new(PreviewTimerDirective.Stop, PreviewTimerDirective.Keep, PreviewVisualAction.None, PreviewStopId, false, false);
    }

    public TurnPreviewTransition OnCardEnter()
    {
        IsCardHovered = true;
        CloseTimerArmed = false;
        if (IsFadingOut && !string.IsNullOrEmpty(PreviewStopId))
        {
            IsFadingOut = false;
            IsOpen = true;
            return new(PreviewTimerDirective.Keep, PreviewTimerDirective.Stop, PreviewVisualAction.CancelFade, PreviewStopId, false, false);
        }
        return new(PreviewTimerDirective.Keep, PreviewTimerDirective.Stop, PreviewVisualAction.None, PreviewStopId, false, false);
    }

    public TurnPreviewTransition OnCardLeave()
    {
        IsCardHovered = false;
        if (IsOpen && !IsRailHovered)
        {
            CloseTimerArmed = true;
            return new(PreviewTimerDirective.Keep, PreviewTimerDirective.Start, PreviewVisualAction.None, PreviewStopId, false, false);
        }
        return new(PreviewTimerDirective.Keep, PreviewTimerDirective.Keep, PreviewVisualAction.None, PreviewStopId, false, false);
    }

    public TurnPreviewTransition OnCloseTimerElapsed()
    {
        CloseTimerArmed = false;
        if (!IsOpen || IsRailHovered || IsCardHovered || IsFadingOut)
        {
            return new(PreviewTimerDirective.Keep, PreviewTimerDirective.Stop, PreviewVisualAction.None, PreviewStopId, false, false);
        }
        IsFadingOut = true;
        return new(PreviewTimerDirective.Keep, PreviewTimerDirective.Stop, PreviewVisualAction.StartFadeOut, PreviewStopId, false, false);
    }

    public bool OnFadeOutCompleted()
    {
        if (!IsFadingOut) return false;
        IsFadingOut = false;
        IsOpen = false;
        PreviewStopId = null;
        return true;
    }

    public TurnPreviewTransition DismissImmediate()
    {
        OpenTimerArmed = false;
        CloseTimerArmed = false;
        PendingOpenStopId = null;
        PreviewStopId = null;
        IsOpen = false;
        IsFadingOut = false;
        IsCardHovered = false;
        return new(PreviewTimerDirective.Stop, PreviewTimerDirective.Stop, PreviewVisualAction.HideImmediate, null, false, false);
    }
}
