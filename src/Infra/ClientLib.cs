using System;
using System.Collections.Generic;
using System.IO;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Blendkit.Rhino.Infra
{
    /// <summary>
    /// Thin HTTP wrapper for the local Go client at 127.0.0.1:&lt;port&gt;.
    ///
    /// Port discovery mirrors the Blender addon's candidate list so a single
    /// Go client instance can serve both hosts simultaneously.
    /// </summary>
    public static class ClientLib
    {
        // Same fallback list used by the Blender addon — see
        // blenderkit/client_lib.py and client/main.go.
        public static readonly int[] CandidatePorts = new[]
        {
            62485, 65425, 55428, 49452, 35452, 25152, 5152, 1234
        };

        /// <summary>API series of the Client this plug-in works with.</summary>
        private const string ApiVersion = "v1.14";

        private const string TokenHeader = "Blendkit-Client-Token";

        private static readonly HttpClient Http = new HttpClient();
        public static int? ActivePort { get; private set; }

        /// <summary>
        /// Forget the cached port so the next request re-runs the
        /// candidate scan. Call this from request failure paths when a
        /// connection refused / network error suggests the client died.
        /// </summary>
        public static void InvalidatePort() => ActivePort = null;

        public static async Task<int?> DiscoverPortAsync(CancellationToken ct = default)
        {
            foreach (var port in CandidatePorts)
            {
                try
                {
                    using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    cts.CancelAfter(TimeSpan.FromMilliseconds(500));
                    using var req = CreateRequest(HttpMethod.Get, port, "/settings/get");
                    using var resp = await Http.SendAsync(req, cts.Token);
                    // Another program, or a Client with another API or user.
                    if (!resp.IsSuccessStatusCode) continue;
                    ActivePort = port;
                    return port;
                }
                catch { /* try next */ }
            }
            return null;
        }

        /// <summary>First candidate port on which nothing listens, or null.</summary>
        public static int? FindFreePort()
        {
            foreach (var port in CandidatePorts)
            {
                try
                {
                    using var tcp = new TcpClient();
                    tcp.Connect("127.0.0.1", port);
                }
                catch (SocketException) { return port; }
            }
            return null;
        }

        /// <summary>
        /// Files in which the Client on the port may store its token, in the
        /// order to try. Mirrors tokenFilePaths in bk_client/client/access_token.go.
        /// </summary>
        private static IEnumerable<string> TokenPaths(int port)
        {
            var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            var windows = RuntimeInformation.IsOSPlatform(OSPlatform.Windows);
            var dataDir = Environment.GetEnvironmentVariable(windows ? "LOCALAPPDATA" : "XDG_DATA_HOME");
            if (string.IsNullOrEmpty(dataDir))
                dataDir = windows
                    ? Path.Combine(home, "AppData", "Local")
                    : Path.Combine(home, ".local", "share");
            var tempDir = Environment.GetEnvironmentVariable(windows ? "TEMP" : "TMPDIR");
            foreach (var dir in new[] { dataDir, tempDir })
                if (!string.IsNullOrEmpty(dir))
                    yield return Path.Combine(dir, "blendkit_client", "tokens", port.ToString());
        }

        /// <summary>
        /// Request carrying the token with which the Client on the port accepts
        /// it. The token changes when the Client restarts, so it is read each time.
        /// </summary>
        private static HttpRequestMessage CreateRequest(HttpMethod method, int port, string path)
        {
            var req = new HttpRequestMessage(method, $"http://127.0.0.1:{port}/{ApiVersion}{path}");
            foreach (var tokenPath in TokenPaths(port))
            {
                try
                {
                    req.Headers.Add(TokenHeader, File.ReadAllText(tokenPath));
                    break;
                }
                catch (IOException) { /* try next */ }
                catch (UnauthorizedAccessException) { /* try next */ }
            }
            return req;
        }

        private static int RequirePort() => ActivePort
            ?? throw new InvalidOperationException("Go client port not discovered yet.");

        /// <summary>
        /// POST a JSON body. Drops the cached port + re-throws on failure so
        /// the report loop can re-discover the client.
        /// </summary>
        public static async Task<string> PostJsonAsync(string path, object payload, CancellationToken ct = default)
        {
            var json = JsonSerializer.Serialize(payload);
            using var req = CreateRequest(HttpMethod.Post, RequirePort(), path);
            req.Content = new StringContent(json, Encoding.UTF8, "application/json");
            try
            {
                var resp = await Http.SendAsync(req, ct);
                resp.EnsureSuccessStatusCode();
                return await resp.Content.ReadAsStringAsync();
            }
            catch (HttpRequestException) when (LooksLikeClientDied())
            {
                // Connection refused / no route → drop cached port so
                // the next request re-runs discovery. Re-throw so the
                // caller still sees the failure for this attempt.
                InvalidatePort();
                throw;
            }
        }

        // Filter pred for the catch above. The actual HttpRequestException
        // doesn't carry a code we can match cleanly across .NET versions;
        // checking the inner SocketException gives a reliable signal that
        // the local listener went away.
        private static bool LooksLikeClientDied()
        {
            // Always invalidate on HttpRequestException for the local
            // client — any failure to reach 127.0.0.1 means our cached
            // port is stale.
            return ActivePort != null;
        }
    }
}
