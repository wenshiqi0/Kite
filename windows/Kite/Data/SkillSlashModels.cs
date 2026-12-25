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

    public static int? ReconcileDismissedSlashStart(
        int? dismissedStart,
        string previousText,
        int previousSelectionStart,
        int previousSelectionEnd,
        string newText)
    {
        if (dismissedStart is null) return null;
        if (newText == previousText) return dismissedStart;
        if (previousSelectionStart != previousSelectionEnd)
        {
            int selMin = Math.Min(previousSelectionStart, previousSelectionEnd);
            int selMax = Math.Max(previousSelectionStart, previousSelectionEnd);
            if (dismissedStart.Value >= selMin && dismissedStart.Value < selMax) return null;
        }
        return IsDismissedSlashStillPresent(newText, dismissedStart.Value) ? dismissedStart : null;
    }
}
