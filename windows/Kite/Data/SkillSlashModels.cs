using System.Text.Json;

namespace Kite;

internal sealed record SkillItem(
    string Name,
    string Description,
    string Path,
    string? DisplayName,
    string? ShortDescription)
{
    public string PresentationName => !string.IsNullOrWhiteSpace(DisplayName) ? DisplayName! : Name;
    public string PresentationDescription => !string.IsNullOrWhiteSpace(ShortDescription) ? ShortDescription! : Description;

    public bool MatchesSearch(string query)
    {
        if (string.IsNullOrWhiteSpace(query)) return true;
        return Contains(DisplayName, query)
            || Contains(ShortDescription, query)
            || Contains(Name, query)
            || Contains(Description, query);
    }

    private static bool Contains(string? value, string query) =>
        !string.IsNullOrEmpty(value) && value.Contains(query, StringComparison.OrdinalIgnoreCase);

    public static SkillItem FromJson(JsonElement element)
    {
        string displayName = element.Text("display_name");
        string shortDescription = element.Text("short_description");
        return new SkillItem(
            Name: element.Text("name"),
            Description: element.Text("description"),
            Path: element.Text("path"),
            DisplayName: string.IsNullOrWhiteSpace(displayName) ? null : displayName,
            ShortDescription: string.IsNullOrWhiteSpace(shortDescription) ? null : shortDescription);
    }
}

internal sealed record SlashSkillTrigger(int Start, int End, string Query);

internal sealed record SlashRemovalResult(string Text, int Cursor);

internal static class SkillSlashHelper
{
    public static SlashSkillTrigger? FindTrigger(string text, int selectionStart, int selectionEnd)
    {
        if (selectionStart != selectionEnd) return null;
        int cursor = Math.Clamp(selectionStart, 0, text.Length);
        if (cursor == 0) return null;
        if (cursor < text.Length && !char.IsWhiteSpace(text[cursor])) return null;
        int tokenStart = cursor;
        while (tokenStart > 0 && !char.IsWhiteSpace(text[tokenStart - 1]))
        {
            tokenStart--;
        }
        if (tokenStart == cursor || text[tokenStart] != '/') return null;
        string query = text.Substring(tokenStart + 1, cursor - tokenStart - 1);
        if (query.Contains('/')) return null;
        return new SlashSkillTrigger(tokenStart, cursor, query);
    }

    public static SlashRemovalResult RemoveTrigger(string text, SlashSkillTrigger trigger)
    {
        int start = Math.Clamp(trigger.Start, 0, text.Length);
        int end = Math.Clamp(trigger.End, start, text.Length);
        string before = text.Substring(0, start);
        string after = text.Substring(end);
        if (before.Length == 0 && after.StartsWith(' '))
        {
            after = after.Substring(1);
        }
        else if (before.EndsWith(' ') && after.StartsWith(' '))
        {
            after = after.Substring(1);
        }
        return new SlashRemovalResult(before + after, before.Length);
    }

    public static IReadOnlyList<SkillItem> FilterSkills(IReadOnlyList<SkillItem> available, string query)
    {
        string search = query.Trim();
        if (search.Length == 0) return available;
        var prefixMatches = new List<SkillItem>();
        var nameMatches = new List<SkillItem>();
        var descriptionMatches = new List<SkillItem>();
        foreach (var skill in available)
        {
            bool displayStarts = !string.IsNullOrWhiteSpace(skill.DisplayName)
                && skill.DisplayName!.StartsWith(search, StringComparison.OrdinalIgnoreCase);
            bool nameStarts = skill.Name.StartsWith(search, StringComparison.OrdinalIgnoreCase);
            if (displayStarts || nameStarts)
            {
                prefixMatches.Add(skill);
                continue;
            }
            bool displayContains = !string.IsNullOrWhiteSpace(skill.DisplayName)
                && skill.DisplayName!.Contains(search, StringComparison.OrdinalIgnoreCase);
            bool nameContains = skill.Name.Contains(search, StringComparison.OrdinalIgnoreCase);
            if (displayContains || nameContains)
            {
                nameMatches.Add(skill);
                continue;
            }
            if (skill.MatchesSearch(search))
            {
                descriptionMatches.Add(skill);
            }
        }
        var combined = new List<SkillItem>(prefixMatches.Count + nameMatches.Count + descriptionMatches.Count);
        combined.AddRange(prefixMatches);
        combined.AddRange(nameMatches);
        combined.AddRange(descriptionMatches);
        return combined;
    }

    public static int StepIndex(int current, int count, int delta)
    {
        if (count <= 0) return -1;
        int baseIndex = current >= 0 && current < count ? current : 0;
        int next = (baseIndex + delta) % count;
        return next < 0 ? next + count : next;
    }

    public static bool IsDismissedSlashStillPresent(string text, int dismissedStart)
    {
        if (dismissedStart < 0 || dismissedStart >= text.Length) return false;
        if (text[dismissedStart] != '/') return false;
        return dismissedStart == 0 || char.IsWhiteSpace(text[dismissedStart - 1]);
    }

    private static bool RegionsEqual(string a, int aStart, string b, int bStart, int length)
    {
        if (length <= 0) return true;
        return a.AsSpan(aStart, length).SequenceEqual(b.AsSpan(bStart, length));
    }

    public static HashSet<int> ReconcileDismissedSlashStarts(
        IReadOnlyCollection<int> dismissedStarts,
        string previousText,
        int previousSelectionStart,
        int previousSelectionEnd,
        string newText,
        int newSelectionStart,
        int newSelectionEnd)
    {
        if (dismissedStarts.Count == 0) return [];
        if (newText == previousText) return [.. dismissedStarts];
        int oldLen = previousText.Length;
        int newLen = newText.Length;
        int prevMin = Math.Clamp(Math.Min(previousSelectionStart, previousSelectionEnd), 0, oldLen);
        int prevMax = Math.Clamp(Math.Max(previousSelectionStart, previousSelectionEnd), prevMin, oldLen);
        int newMin = Math.Clamp(Math.Min(newSelectionStart, newSelectionEnd), 0, newLen);
        int newMax = Math.Clamp(Math.Max(newSelectionStart, newSelectionEnd), newMin, newLen);

        int oldEditStart;
        int oldEditEnd;
        if (newMin == newMax && newMax >= prevMin &&
            oldLen - prevMax == newLen - newMax &&
            RegionsEqual(previousText, 0, newText, 0, prevMin) &&
            RegionsEqual(previousText, prevMax, newText, newMax, oldLen - prevMax))
        {
            oldEditStart = prevMin;
            oldEditEnd = prevMax;
        }
        else if (prevMin == prevMax && newMin == newMax && newMax < prevMin &&
            oldLen - prevMax == newLen - newMax &&
            RegionsEqual(previousText, 0, newText, 0, newMax) &&
            RegionsEqual(previousText, prevMax, newText, newMax, oldLen - prevMax))
        {
            oldEditStart = newMax;
            oldEditEnd = prevMax;
        }
        else if (prevMin == prevMax && newMin == newMax && newMax == prevMin && newLen < oldLen &&
            RegionsEqual(previousText, 0, newText, 0, prevMin) &&
            RegionsEqual(previousText, prevMin + (oldLen - newLen), newText, prevMin, newLen - prevMin))
        {
            oldEditStart = prevMin;
            oldEditEnd = prevMin + (oldLen - newLen);
        }
        else
        {
            int prefix = 0;
            int minLen = Math.Min(oldLen, newLen);
            while (prefix < minLen && previousText[prefix] == newText[prefix]) prefix++;
            int suffix = 0;
            int maxSuffix = Math.Min(oldLen - prefix, newLen - prefix);
            while (suffix < maxSuffix && previousText[oldLen - 1 - suffix] == newText[newLen - 1 - suffix]) suffix++;
            oldEditStart = prefix;
            oldEditEnd = oldLen - suffix;
        }

        int delta = newLen - oldLen;
        var next = new HashSet<int>(dismissedStarts.Count);
        foreach (int dismissedStart in dismissedStarts)
        {
            int mapped;
            if (dismissedStart < oldEditStart)
            {
                mapped = dismissedStart;
            }
            else if (dismissedStart >= oldEditEnd)
            {
                mapped = dismissedStart + delta;
            }
            else
            {
                continue;
            }
            if (IsDismissedSlashStillPresent(newText, mapped))
            {
                next.Add(mapped);
            }
        }
        return next;
    }
}
