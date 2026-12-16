using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace AIRobot.Core;

public sealed class SkillStep
{
    public string Tool { get; set; } = "";
    public JsonObject Arguments { get; set; } = new();
    public string? Description { get; set; }
}

public sealed class Skill
{
    public string Id { get; set; } = "";
    public string Name { get; set; } = "";
    public string Description { get; set; } = "";
    public List<string> TriggerPhrases { get; set; } = new();
    public List<SkillStep> Steps { get; set; } = new();
    /// <summary>candidate → active after two clean runs; deprecated after repeated failures.</summary>
    public string Status { get; set; } = "candidate";
    public int SuccessCount { get; set; }
    public int FailureCount { get; set; }
    public DateTimeOffset CreatedAt { get; set; } = DateTimeOffset.Now;
    public DateTimeOffset UpdatedAt { get; set; } = DateTimeOffset.Now;
}

/// <summary>Skills as one JSON file each under %LOCALAPPDATA%\AIRobot\skills — easy to read, edit, back up and share.</summary>
public sealed class SkillStore
{
    private static readonly JsonSerializerOptions Json = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };

    private readonly object _lock = new();
    public string Directory { get; }

    public SkillStore(string directory)
    {
        Directory = directory;
        System.IO.Directory.CreateDirectory(directory);
    }

    public List<Skill> List(string? status = null)
    {
        lock (_lock)
        {
            var skills = new List<Skill>();
            foreach (var file in System.IO.Directory.EnumerateFiles(Directory, "*.json"))
            {
                try
                {
                    var s = JsonSerializer.Deserialize<Skill>(File.ReadAllText(file), Json);
                    if (s is not null && (status is null || s.Status.Equals(status, StringComparison.OrdinalIgnoreCase))) skills.Add(s);
                }
                catch { /* a hand-edited file that no longer parses is skipped, not fatal */ }
            }
            return skills.OrderBy(s => s.Name, StringComparer.OrdinalIgnoreCase).ToList();
        }
    }

    public Skill? Get(string idOrName) =>
        List().FirstOrDefault(s => s.Id.Equals(idOrName, StringComparison.OrdinalIgnoreCase))
        ?? List().FirstOrDefault(s => s.Name.Equals(idOrName, StringComparison.OrdinalIgnoreCase));

    /// <summary>An active skill whose name or trigger phrase matches the goal.</summary>
    public Skill? FindActive(string goal)
    {
        var g = SemanticFinder.Normalize(goal);
        return List("active").FirstOrDefault(s =>
            SemanticFinder.Normalize(s.Name) == g || s.TriggerPhrases.Any(t => SemanticFinder.Normalize(t) == g));
    }

    public Skill Save(string name, string description, List<SkillStep> steps, List<string> triggers)
    {
        var slug = Regex.Replace(SemanticFinder.Normalize(name), @"\s+", "-");
        if (slug.Length == 0) slug = "skill";
        var skill = Get(slug) ?? new Skill { Id = slug };
        skill.Name = name;
        skill.Description = description;
        skill.Steps = steps;
        skill.TriggerPhrases = triggers;
        skill.Status = "candidate";
        skill.SuccessCount = 0;
        skill.FailureCount = 0;
        skill.UpdatedAt = DateTimeOffset.Now;
        Write(skill);
        return skill;
    }

    public void RecordRun(Skill skill, bool success)
    {
        if (success) skill.SuccessCount++; else skill.FailureCount++;
        if (success && skill.Status == "candidate" && skill.SuccessCount >= 2) skill.Status = "active";
        if (!success && skill.FailureCount >= 3 && skill.FailureCount > skill.SuccessCount) skill.Status = "deprecated";
        skill.UpdatedAt = DateTimeOffset.Now;
        Write(skill);
    }

    private void Write(Skill skill)
    {
        lock (_lock)
        {
            var path = Path.Combine(Directory, skill.Id + ".json");
            var tmp = path + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(skill, Json));
            File.Move(tmp, path, overwrite: true);
        }
    }
}
