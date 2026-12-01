using System.Globalization;
using System.Text.Json;

namespace Aurora.Core.Shared;

/* UPDATE WRITE PAUSE — release gate (a), built 2026-12-01.

   The problem it closes (02_PROJECT_STATUS.md, the 2026-09-30 correction and
   the 2026-10-16 note): aurora-update.ps1 starts the NEW build and only then
   polls /healthz for its build stamp. Until this change nothing stopped that
   new build from accepting documentation in the meantime, and when the
   update carries a migration a failed-health rollback restores the
   pre-update database — so a dose, a nursing completion or an I&O entry
   recorded in that window would silently disappear. A recorded dose that
   disappears is a double-dose hazard.

   The mechanism: before starting the new build, the updater writes the file
   `update-validation.pause` INTO THE NEW BUILD'S OWN FOLDER (beside the exe,
   AppContext.BaseDirectory). While it is there, every request that could
   change the database — any non-GET/HEAD/OPTIONS request under /api — is
   answered 503 with nothing done, before authentication and before any
   endpoint runs. Reads keep working. /healthz reports `writesPaused`.
     - Healthy → the updater deletes the file and writes resume at once.
     - Rollback → the new build is stopped and its whole folder (pause file
       included) is replaced by the old one, so nothing was ever written by
       the build being discarded.
     - The updater dies mid-way → nobody will roll back, so the build that is
       running IS the live one: the file carries an `until` time and the pause
       lifts by itself once it passes. A file that cannot be read pauses for
       at most FallbackHold after it was written — bounded either way, so a
       stray file can never stop documentation for good.

   The check is one file-existence test per write request (a stat call), read
   fresh every time — the updater's delete must take effect on the very next
   request, so there is deliberately no cache. */
static class UpdateWritePause
{
    public const string FileName = "update-validation.pause";

    /** how long a pause file whose `until` cannot be read may hold writes,
        counted from the file's last write */
    public static readonly TimeSpan FallbackHold = TimeSpan.FromMinutes(15);

    public const string Message =
        "Aurora is finishing an update and is not saving changes for a moment. Nothing was saved — try again in a minute.";

    static readonly string PausePath = Path.Combine(AppContext.BaseDirectory, FileName);

    /** true while a pause file sits beside this build and has not expired */
    public static bool IsActive()
    {
        try
        {
            var info = new FileInfo(PausePath);
            if (!info.Exists) return false;
            string? content = null;
            try { content = File.ReadAllText(PausePath); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            return IsActive(content, info.LastWriteTimeUtc, DateTime.UtcNow);
        }
        catch (Exception)
        {
            // the file vanished between the two calls (the updater deleting it) — not paused
            return false;
        }
    }

    /** PURE: is a pause file with this content, last written at
        `writtenUtc`, still in force at `nowUtc`? */
    public static bool IsActive(string? content, DateTime writtenUtc, DateTime nowUtc)
    {
        var until = ReadUntil(content);
        return until is DateTime u ? nowUtc < u : nowUtc < writtenUtc + FallbackHold;
    }

    static DateTime? ReadUntil(string? content)
    {
        if (string.IsNullOrWhiteSpace(content)) return null;
        try
        {
            using var doc = JsonDocument.Parse(content);
            if (doc.RootElement.ValueKind == JsonValueKind.Object
                && doc.RootElement.TryGetProperty("until", out var u)
                && u.ValueKind == JsonValueKind.String
                && DateTime.TryParse(u.GetString(), CultureInfo.InvariantCulture,
                    DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out var parsed))
                return parsed;
        }
        catch (JsonException) { }
        return null;
    }

    /** the request kinds the pause refuses: anything under /api that is not a read */
    public static bool IsWrite(HttpRequest req) =>
        req.Path.StartsWithSegments("/api")
        && !HttpMethods.IsGet(req.Method)
        && !HttpMethods.IsHead(req.Method)
        && !HttpMethods.IsOptions(req.Method);
}
